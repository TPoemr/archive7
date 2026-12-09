import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'archive_audit_key_store.dart';
import 'archive_database.dart';
import 'archive_models.dart';
import 'archive_support.dart';

const _anchorSchemaVersion = 'archive7.audit-anchor/1';
const _maximumAnchorFileBytes = 16 * 1024 * 1024;
const _requestTimeout = Duration(seconds: 20);

/// Signs and independently verifies external anchors for an audit chain head.
///
/// HTTPS receipts may either be the signed payload itself or contain it under
/// `payload`. The exact canonical receipt is retained so later verification can
/// detect a changed receipt as well as a changed signature.
class ArchiveAuditAnchorService {
  ArchiveAuditAnchorService({
    required Directory root,
    required ArchiveDatabase database,
    required ArchiveAuditKeyStore keyStore,
    http.Client? client,
    this.allowInsecureHttpForTesting = false,
    Map<String, String>? environment,
  })  : _root = root,
        _database = database,
        _keyStore = keyStore,
        _client = client ?? http.Client(),
        _ownsClient = client == null,
        _environment = environment ?? Platform.environment;

  final Directory _root;
  final ArchiveDatabase _database;
  final ArchiveAuditKeyStore _keyStore;
  final http.Client _client;
  final bool _ownsClient;
  final Map<String, String> _environment;
  Future<void> _keyOperations = Future<void>.value();

  /// Explicit opt-in for loopback tests only. Production callers must use HTTPS.
  final bool allowInsecureHttpForTesting;

  Future<void> close() async {
    if (_ownsClient) _client.close();
  }

  /// Appends a new signed anchor. Calls are intentionally not deduplicated:
  /// every invocation has a fresh anchor id and represents a new observation.
  Future<AuditAnchorRecord> anchorFile({
    required String organizationId,
    required String chainHead,
    required int chainLength,
    required File anchorFile,
  }) async {
    _requireOrganization(organizationId);
    _requireChain(chainHead, chainLength);
    final file = await _externalFile(anchorFile, createParent: true);
    final signed = await _signedPayload(
      organizationId: organizationId,
      chainHead: chainHead,
      chainLength: chainLength,
    );
    final line = canonicalJson(signed);
    await _appendLine(file, line);
    final record = AuditAnchorRecord(
      id: signed['anchorId'] as String,
      targetType: AuditAnchorType.file,
      targetUri: file.absolute.path,
      chainHead: chainHead,
      chainLength: chainLength,
      anchoredAt: DateTime.parse(signed['anchoredAt'] as String),
      receiptJson: line,
      receiptSha256: _hash(line),
      signature: signed['signature'] as String,
      status: AuditRecordStatus.completed,
    );
    _database.insertAuditAnchor(record);
    return _database.auditAnchorById(record.id)!;
  }

  Future<AuditAnchorRecord> anchorHttps({
    required String organizationId,
    required String chainHead,
    required int chainLength,
    required String url,
    String? token,
  }) async {
    _requireOrganization(organizationId);
    _requireChain(chainHead, chainLength);
    final credential = token ?? _environment['ARCHIVE7_AUDIT_ANCHOR_TOKEN'];
    final uri = _secureUri(url);
    _rejectCredentialInUri(uri, credential);
    final signed = await _signedPayload(
      organizationId: organizationId,
      chainHead: chainHead,
      chainLength: chainLength,
    );
    final request = http.Request('POST', uri)
      ..followRedirects = false
      ..headers['content-type'] = 'application/json'
      ..headers['accept'] = 'application/json'
      ..body = canonicalJson(signed);
    if (credential != null && credential.isNotEmpty) {
      request.headers['authorization'] = 'Bearer $credential';
    }
    final response = await _client
        .send(request)
        .timeout(_requestTimeout)
        .then(http.Response.fromStream)
        .timeout(_requestTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw http.ClientException(
          'Anchor endpoint returned HTTP ${response.statusCode}', uri);
    }
    final receipt = _decodeReceipt(response.body, credential);
    _validateHttpsReceipt(receipt, signed);
    final receiptJson = canonicalJson(receipt);
    final record = AuditAnchorRecord(
      id: signed['anchorId'] as String,
      targetType: AuditAnchorType.https,
      targetUri: uri.toString(),
      chainHead: chainHead,
      chainLength: chainLength,
      anchoredAt: DateTime.parse(signed['anchoredAt'] as String),
      receiptJson: receiptJson,
      receiptSha256: _hash(receiptJson),
      signature: signed['signature'] as String,
      status: AuditRecordStatus.completed,
    );
    _database.insertAuditAnchor(record);
    return _database.auditAnchorById(record.id)!;
  }

  /// Re-reads the external evidence and records verified/failed in the DB.
  /// A token used for a protected POST must be supplied again for GET; it is
  /// deliberately not retained in the anchor record.
  Future<bool> verifyAnchor(AuditAnchorRecord record, {String? token}) async {
    var updated = record;
    var valid = false;
    try {
      final Map<String, dynamic> evidence;
      if (record.targetType == AuditAnchorType.file) {
        evidence = await _readFileLine(File(record.targetUri), record.id);
      } else if (record.targetType == AuditAnchorType.https) {
        evidence = await _getEvidence(record, token: token);
      } else {
        throw const FormatException('Unsupported anchor type');
      }
      final receiptJson = canonicalJson(evidence);
      valid = _hash(receiptJson) == record.receiptSha256 &&
          await _validateStoredEvidence(evidence, record);
      updated = _copy(record,
          status:
              valid ? AuditRecordStatus.verified : AuditRecordStatus.failed);
    } catch (_) {
      // A missing/unreadable anchor is a verification failure, not proof that
      // the original anchoring operation never happened.
      updated = _copy(updated, status: AuditRecordStatus.failed);
    }
    _database.updateAuditAnchor(updated);
    return valid;
  }

  Future<Map<String, Object?>> _signedPayload({
    required String organizationId,
    required String chainHead,
    required int chainLength,
  }) =>
      _serializeKeyOperation(() async {
        final publicKey = await _keyStore.publicKeyHex();
        final payload = <String, Object?>{
          'schemaVersion': _anchorSchemaVersion,
          'anchorId': newArchiveId('audit-anchor'),
          'organizationId': organizationId,
          'chainHead': chainHead,
          'chainLength': chainLength,
          'anchoredAt': DateTime.now().toUtc().toIso8601String(),
          'keyId': await _keyStore.keyId(),
          'publicKey': publicKey,
        };
        final signature =
            await _keyStore.sign(utf8.encode(canonicalJson(payload)));
        return {...payload, 'signature': signature};
      });

  Future<T> _serializeKeyOperation<T>(Future<T> Function() operation) {
    final result = _keyOperations.then((_) => operation());
    _keyOperations =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<bool> _validateStoredEvidence(
    Map<String, dynamic> evidence,
    AuditAnchorRecord record,
  ) async {
    if (_hash(record.receiptJson) != record.receiptSha256) return false;
    final Map<String, dynamic> payload;
    if (record.targetType == AuditAnchorType.https) {
      final nested = evidence['payload'];
      payload = nested is Map<String, dynamic> ? nested : evidence;
      if (!_receiptEchoes(
          evidence, record.id, record.chainHead, record.chainLength)) {
        return false;
      }
    } else {
      payload = evidence;
    }
    return _serializeKeyOperation(() => _validatePayload(payload, record));
  }

  Future<bool> _validatePayload(
    Map<String, dynamic> payload,
    AuditAnchorRecord record,
  ) async {
    if (payload['schemaVersion'] != _anchorSchemaVersion ||
        payload['anchorId'] != record.id ||
        payload['organizationId'] != _database.organization.id ||
        payload['chainHead'] != record.chainHead ||
        payload['chainLength'] != record.chainLength ||
        payload['anchoredAt'] != record.anchoredAt.toUtc().toIso8601String() ||
        payload['signature'] != record.signature ||
        payload['publicKey'] is! String ||
        payload['keyId'] is! String ||
        payload['signature'] is! String) {
      return false;
    }
    final publicKey = payload['publicKey'] as String;
    final keyId = payload['keyId'] as String;
    if (publicKey != await _keyStore.publicKeyHex() ||
        keyId != await _keyStore.keyId()) {
      return false;
    }
    final material = Map<String, dynamic>.from(payload)..remove('signature');
    return _keyStore.verify(
      message: utf8.encode(canonicalJson(material)),
      signature: payload['signature'] as String,
      publicKey: publicKey,
    );
  }

  void _validateHttpsReceipt(
    Map<String, dynamic> receipt,
    Map<String, Object?> payload,
  ) {
    if (!_receiptEchoes(receipt, payload['anchorId'] as String,
        payload['chainHead'] as String, payload['chainLength'] as int)) {
      throw const FormatException('Anchor receipt does not match the request');
    }
    final nested = receipt['payload'];
    if (nested != null) {
      if (nested is! Map<String, dynamic> ||
          canonicalJson(nested) != canonicalJson(payload)) {
        throw const FormatException('Anchor receipt payload does not match');
      }
    } else if (canonicalJson(receipt) != canonicalJson(payload)) {
      throw const FormatException(
          'Anchor receipt does not match signed payload');
    }
  }

  bool _receiptEchoes(
    Map<String, dynamic> receipt,
    String anchorId,
    String chainHead,
    int chainLength,
  ) =>
      receipt['anchorId'] == anchorId &&
      receipt['chainHead'] == chainHead &&
      receipt['chainLength'] == chainLength;

  Future<Map<String, dynamic>> _getEvidence(
    AuditAnchorRecord record, {
    String? token,
  }) async {
    final original = _secureUri(record.targetUri);
    final query = Map<String, String>.from(original.queryParameters)
      ..['id'] = record.id;
    final uri = original.replace(queryParameters: query);
    final credential = token ?? _environment['ARCHIVE7_AUDIT_ANCHOR_TOKEN'];
    _rejectCredentialInUri(uri, credential);
    final request = http.Request('GET', uri)
      ..followRedirects = false
      ..headers['accept'] = 'application/json';
    if (credential != null && credential.isNotEmpty) {
      request.headers['authorization'] = 'Bearer $credential';
    }
    final response = await _client
        .send(request)
        .timeout(_requestTimeout)
        .then(http.Response.fromStream)
        .timeout(_requestTimeout);
    if (response.statusCode != 200) {
      throw http.ClientException(
          'Anchor endpoint returned HTTP ${response.statusCode}', uri);
    }
    return _decodeReceipt(response.body, credential);
  }

  Map<String, dynamic> _decodeReceipt(String body, String? credential) {
    if (utf8.encode(body).length > 64 * 1024) {
      throw const FormatException('Anchor receipt exceeds 64 KiB');
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Anchor receipt must be a JSON object');
    }
    final canonical = canonicalJson(decoded);
    if (credential != null &&
        credential.isNotEmpty &&
        canonical.contains(credential)) {
      throw const FormatException(
          'Anchor receipt must not contain credentials');
    }
    return decoded;
  }

  Uri _secureUri(String value) {
    final uri = Uri.parse(value);
    final permitted = uri.scheme == 'https' ||
        (allowInsecureHttpForTesting &&
            uri.scheme == 'http' &&
            _isLoopback(uri));
    if (!permitted ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw const FormatException('A secure anchor URL is required');
    }
    final query = Map<String, String>.from(uri.queryParameters);
    query.removeWhere((key, _) => const {
          'token',
          'access_token',
          'api_key',
          'authorization',
          'key'
        }.contains(key.toLowerCase()));
    return uri.replace(
      userInfo: '',
      fragment: null,
      queryParameters: query.isEmpty ? null : query,
    );
  }

  void _rejectCredentialInUri(Uri uri, String? credential) {
    if (credential != null &&
        credential.isNotEmpty &&
        uri.toString().contains(credential)) {
      throw const FormatException('Anchor URL must not contain credentials');
    }
  }

  bool _isLoopback(Uri uri) =>
      uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1';

  Future<File> _externalFile(File file, {required bool createParent}) async {
    final absolute = p.normalize(file.absolute.path);
    final root = p.normalize(_root.absolute.path);
    if (p.equals(root, absolute) || p.isWithin(root, absolute)) {
      throw const FormatException(
          'Anchor file must be outside the archive root');
    }
    if (createParent) await file.parent.create(recursive: true);
    final resolvedParent = await _resolveExisting(file.parent);
    final resolvedRoot = await _root.resolveSymbolicLinks();
    if (p.equals(resolvedRoot, resolvedParent) ||
        p.isWithin(resolvedRoot, resolvedParent)) {
      throw const FormatException(
          'Anchor file must be outside the archive root');
    }
    await _requireRegularFile(file, allowMissing: createParent);
    return File(absolute);
  }

  Future<String> _resolveExisting(Directory directory) async {
    var current = directory.absolute;
    final missing = <String>[];
    while (true) {
      if (await current.exists()) {
        final resolved = await current.resolveSymbolicLinks();
        return p.joinAll([resolved, ...missing.reversed]);
      }
      missing.add(p.basename(current.path));
      final parent = current.parent;
      if (p.equals(parent.path, current.path)) {
        throw const FileSystemException('Unable to resolve anchor parent');
      }
      current = parent;
    }
  }

  Future<void> _requireRegularFile(File file,
      {required bool allowMissing}) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound && allowMissing) return;
    if (type != FileSystemEntityType.file) {
      throw const FileSystemException(
          'Anchor must be a regular non-symlink file');
    }
  }

  Future<void> _appendLine(File file, String line) async {
    await file.parent.create(recursive: true);
    final handle = await file.open(mode: FileMode.append);
    try {
      await handle.lock(FileLock.blockingExclusive);
      final revalidated = await _externalFile(file, createParent: false);
      if (revalidated.absolute.path != file.absolute.path) {
        throw const FileSystemException('Anchor path changed during append');
      }
      await _requireRegularFile(file, allowMissing: false);
      final length = await handle.length();
      if (length > _maximumAnchorFileBytes) {
        throw const FileSystemException('Anchor file exceeds the safety limit');
      }
      var prefix = '';
      if (length > 0) {
        await handle.setPosition(length - 1);
        final last = await handle.read(1);
        if (last.single != 10) prefix = '\n';
      }
      final bytes = utf8.encode('$prefix$line\n');
      if (length + bytes.length > _maximumAnchorFileBytes) {
        throw const FileSystemException('Anchor file exceeds the safety limit');
      }
      await handle.writeFrom(bytes);
      await handle.flush();
      await handle.truncate(length + bytes.length);
    } finally {
      await handle.close();
    }
    await syncFile(file);
  }

  Future<Map<String, dynamic>> _readFileLine(File file, String anchorId) async {
    final external = await _externalFile(file, createParent: false);
    final handle = await external.open(mode: FileMode.read);
    try {
      await handle.lock(FileLock.blockingShared);
      await _externalFile(external, createParent: false);
      await _requireRegularFile(external, allowMissing: false);
      if (await handle.length() > _maximumAnchorFileBytes) {
        throw const FileSystemException('Anchor file exceeds the safety limit');
      }
      await handle.setPosition(0);
      final bytes = <int>[];
      while (true) {
        final chunk = await handle.read(64 * 1024);
        if (chunk.isEmpty) break;
        bytes.addAll(chunk);
      }
      final text = utf8.decode(bytes);
      final matches = <String>[];
      for (final line in const LineSplitter().convert(text)) {
        if (line.trim().isEmpty) continue;
        final decoded = jsonDecode(line);
        if (decoded is Map<String, dynamic> &&
            decoded['anchorId'] == anchorId) {
          matches.add(line);
        }
      }
      if (matches.length != 1) {
        throw const FormatException(
            'Expected exactly one matching anchor line');
      }
      final decoded = jsonDecode(matches.single);
      return decoded as Map<String, dynamic>;
    } finally {
      await handle.close();
    }
  }

  void _requireOrganization(String organizationId) {
    if (!_database.isOpen) throw StateError('Archive database is not open');
    if (organizationId.isEmpty || organizationId != _database.organization.id) {
      throw const FormatException('Organization does not match the archive');
    }
  }

  void _requireChain(String chainHead, int chainLength) {
    if (!isSha256(chainHead) || chainLength < 0) {
      throw const FormatException('Invalid audit chain head or length');
    }
  }

  String _hash(String value) => sha256.convert(utf8.encode(value)).toString();

  AuditAnchorRecord _copy(
    AuditAnchorRecord record, {
    String? receiptJson,
    String? receiptSha256,
    String? signature,
    AuditRecordStatus? status,
  }) =>
      AuditAnchorRecord(
        id: record.id,
        targetType: record.targetType,
        targetUri: record.targetUri,
        chainHead: record.chainHead,
        chainLength: record.chainLength,
        anchoredAt: record.anchoredAt,
        receiptJson: receiptJson ?? record.receiptJson,
        receiptSha256: receiptSha256 ?? record.receiptSha256,
        signature: signature ?? record.signature,
        status: status ?? record.status,
      );
}
