import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../auth/ldap_authenticator.dart';
import '../auth/oidc_authenticator.dart';
import '../auth/session_service.dart';
import '../auth/token_service.dart';
import '../authz/policy.dart';
import '../authz/repository.dart';
import '../storage/encrypted_object_service.dart';

class ApiContext {
  const ApiContext(this.identity, this.access);

  final AuthenticatedIdentity identity;
  final AccessContext access;
}

class ArchiveApi {
  ArchiveApi({
    required this.repository,
    required this.sessions,
    required this.authenticate,
    this.readiness,
    this.ldap,
    this.oidc,
    this.encryptedObjects,
    required this.tempDirectory,
    this.desktopCallback = 'archive7://auth/callback',
  });

  final OrganizationRepository repository;
  final SessionService sessions;
  final Future<AuthenticatedIdentity?> Function(String token) authenticate;
  final Future<bool> Function()? readiness;
  final LdapAuthenticator? ldap;
  final OidcAuthenticator? oidc;
  final EncryptedObjectService Function(String tenantId)? encryptedObjects;
  final Directory tempDirectory;
  final String desktopCallback;
  static final _uuid = Uuid();

  Handler get handler {
    final router = Router();
    router.get(
        '/healthz',
        (_) => Response.ok('{"status":"ok"}',
            headers: {'content-type': 'application/json'}));
    router.get('/readyz', _ready);
    router.get('/v1/auth/oidc/start', _oidcStart);
    router.get('/v1/auth/oidc/callback', _oidcCallback);
    router.post('/v1/auth/ldap', _ldapLogin);
    router.post('/v1/auth/refresh', _refresh);
    router.post('/v1/auth/logout', _logout);
    router.get('/v1/me', _me);
    router.get('/v1/archives', _search);
    router.post('/v1/archives', _createUnit);
    router.get('/v1/archives/<id>', _unit);
    router.post('/v1/archives/<id>/objects', _uploadObject);
    router.get('/v1/objects/<id>', _downloadObject);
    router.get('/v1/audit', _audit);
    router.get('/v1/members', _members);
    router.post('/v1/members', _assignMember);
    router.get('/v1/acl', _acl);
    router.put('/v1/acl', _setAcl);
    final secured = Pipeline()
        .addMiddleware((inner) => (request) async {
              final response = await inner(request);
              return response.change(headers: {
                ...response.headers,
                'cache-control': 'no-store',
                'x-content-type-options': 'nosniff',
                'referrer-policy': 'no-referrer',
              });
            })
        .addHandler(router.call);
    return _withErrors(secured);
  }

  Handler _withErrors(Handler handler) => (request) async {
        try {
          return await handler(request);
        } on FormatException catch (error) {
          return _json(400, {'error': error.message});
        } on StateError {
          return _json(403, {'error': 'forbidden'});
        } on Object {
          return _json(500, {'error': 'internal_error'});
        }
      };

  Future<Response> Function(Request) _protected(
          Future<Response> Function(Request) handler) =>
      (request) async {
        final authorization = request.headers['authorization'];
        if (authorization == null || !authorization.startsWith('Bearer ')) {
          return _json(401, {'error': 'unauthorized'});
        }
        final identity = await authenticate(authorization.substring(7).trim());
        if (identity == null) return _json(401, {'error': 'unauthorized'});
        final access = await repository.accessContext(identity);
        return await handler(request.change(
            context: {'archive7.apiContext': ApiContext(identity, access)}));
      };

  ApiContext _context(Request request) =>
      request.context['archive7.apiContext'] as ApiContext? ??
      (throw StateError('Missing request context'));

  void _require(AccessContext context, ArchivePermission permission,
      {String? repositoryId, String? unitId}) {
    if (!const ArchivePolicy().can(context, permission,
        resource: ResourceRef(
          tenantId: context.tenantId,
          organizationId: context.organizationId,
          repositoryId: repositoryId,
          unitId: unitId,
        ))) {
      throw StateError('Permission denied');
    }
  }

  Future<Response> _ready(Request request) async {
    final ready = await (readiness?.call() ?? Future.value(true));
    return _json(ready ? 200 : 503, {'status': ready ? 'ready' : 'not_ready'});
  }

  Future<Response> _oidcStart(Request request) async {
    if (oidc == null) throw StateError('OIDC is not configured');
    final tenantId = _tenantFromRequest(request);
    final start = await oidc!.start(tenantId: tenantId);
    return _json(200, {
      'state': start.state,
      'authorizationUri': start.authorizationUri.toString(),
      'tenantId': tenantId,
    });
  }

  Future<Response> _oidcCallback(Request request) async {
    if (oidc == null) throw StateError('OIDC is not configured');
    final tenantId = _tenantFromRequest(request);
    final error = request.url.queryParameters['error'];
    final state = request.url.queryParameters['state'];
    final code = request.url.queryParameters['code'];
    if (error != null || state == null || code == null) {
      return _authRedirect(error: 'authentication_failed');
    }
    try {
      final identity =
          await oidc!.callback(state: state, code: code, tenantId: tenantId);
      final resolved = await repository.resolveIdentity(
        tenantId: tenantId,
        issuer: identity.issuer,
        subject: identity.subject,
        displayName: identity.displayName,
        email: identity.email,
      );
      final issued = await sessions.create(resolved,
          userAgent: request.headers['user-agent']);
      return _authRedirect(issued: issued, state: state);
    } on Object {
      return _authRedirect(error: 'authentication_failed');
    }
  }

  Future<Response> _ldapLogin(Request request) async {
    if (ldap == null) throw StateError('LDAP is not configured');
    final body = await _jsonBody(request);
    final identity = await ldap!.authenticate(
      username: _field(body, 'username'),
      password: _field(body, 'password'),
    );
    final resolved = await repository.resolveIdentity(
      tenantId: _tenantFromBody(body),
      issuer: 'ldap:${ldap!.config.host}:${ldap!.config.port}',
      subject: identity.distinguishedName,
      displayName: identity.displayName,
      email: identity.email,
    );
    return _sessionJson(await sessions.create(resolved,
        userAgent: request.headers['user-agent']));
  }

  Future<Response> _refresh(Request request) async {
    final body = await _jsonBody(request);
    final issued = await sessions.refresh(
      tenantId: _tenantFromBody(body),
      refreshToken: _field(body, 'refreshToken'),
      userAgent: request.headers['user-agent'],
    );
    return issued == null
        ? _json(401, {'error': 'invalid_refresh_token'})
        : _sessionJson(issued);
  }

  Future<Response> _logout(Request request) => _protected((request) async {
        final context = _context(request);
        await sessions.logout(
          tenantId: context.identity.tenantId,
          sessionId: context.identity.sessionId!,
        );
        return _json(200, {'status': 'revoked'});
      })(request);

  Future<Response> _me(Request request) => _protected((request) async {
        final identity = _context(request).identity;
        return _json(200, {
          'tenantId': identity.tenantId,
          'organizationId': identity.organizationId,
          'identityId': identity.identityId,
          'issuer': identity.issuer,
          'subject': identity.subject,
          'displayName': identity.displayName,
          'email': identity.email,
          'roles': identity.roles.toList(),
        });
      })(request);

  Future<Response> _search(Request request) => _protected((request) async {
        final page = await repository.search(
          _context(request).access,
          query: request.url.queryParameters['q'] ?? '',
          limit: _intParameter(request, 'limit', 50),
          offset: _intParameter(request, 'offset', 0),
        );
        return _json(200, {
          'items': page.units.map(_unitJson).toList(),
          'nextOffset': page.nextOffset,
        });
      })(request);

  Future<Response> _createUnit(Request request) => _protected((request) async {
        final context = _context(request);
        final body = await _jsonBody(request);
        final repositoryId = _field(body, 'repositoryId');
        _require(context.access, ArchivePermission.createArchive,
            repositoryId: repositoryId);
        final unit = await repository.createUnit(
          context.access,
          repositoryId: repositoryId,
          accessionId: _field(body, 'accessionId'),
          archiveNumber: _field(body, 'archiveNumber'),
          title: _field(body, 'title'),
          description: body['description'] as String? ?? '',
          accessLevel:
              _accessLevel(body['accessLevel'] as String? ?? 'internal'),
        );
        await repository.appendAudit(context.access,
            action: 'archive.create',
            subjectType: 'archive',
            subjectId: unit.id);
        return _json(201, _unitJson(unit));
      })(request);

  Future<Response> _unit(Request request) => _protected((request) async {
        final unit = await repository.unit(
            _context(request).access, request.params['id']!);
        return unit == null
            ? _json(404, {'error': 'not_found'})
            : _json(200, _unitJson(unit));
      })(request);

  Future<Response> _uploadObject(Request request) =>
      _protected((request) async {
        final context = _context(request);
        final objects = encryptedObjects?.call(context.identity.tenantId);
        if (objects == null) {
          throw StateError('Object storage is not configured');
        }
        final unitId = request.params['id']!;
        final parent = await repository.unit(context.access, unitId);
        if (parent == null) return _json(404, {'error': 'not_found'});
        _require(context.access, ArchivePermission.createArchive,
            repositoryId: parent.repositoryId, unitId: parent.id);
        final name = request.url.queryParameters['name'] ?? 'object.bin';
        if (name.length > 512 || name.contains('/') || name.contains('\\')) {
          throw const FormatException('Invalid object name');
        }
        final mime =
            request.url.queryParameters['mime'] ?? 'application/octet-stream';
        final file = File('${tempDirectory.path}/upload-${_uuid.v4()}.tmp');
        final output = file.openWrite();
        await _secureFile(file);
        final collector = _DigestCollector();
        final digest = sha256.startChunkedConversion(collector);
        var size = 0;
        try {
          await for (final chunk in request.read()) {
            size += chunk.length;
            digest.add(chunk);
            output.add(chunk);
          }
          digest.close();
          await output.flush();
          await output.close();
          final objectId = _uuid.v4();
          final encrypted = await objects.upload(file, objectId: objectId);
          final stored = await repository.createObject(
            context.access,
            unitId: unitId,
            name: name,
            mime: mime,
            size: size,
            sha256: collector.value!.toString(),
            objectKey: encrypted.objectKey,
            wrappedDataKey: encrypted.wrappedDataKey,
            kmsKeyId: encrypted.keyId,
            segmentsJson: jsonEncode(encrypted.toJson()),
          );
          await repository.appendAudit(context.access,
              action: 'object.upload',
              subjectType: 'object',
              subjectId: stored.id,
              payload: {
                'unitId': unitId,
                'size': size,
                'sha256': stored.sha256
              });
          return _json(201, _objectJson(stored));
        } finally {
          try {
            await output.close();
          } finally {
            await file.delete();
          }
        }
      })(request);

  Future<Response> _downloadObject(Request request) =>
      _protected((request) async {
        final context = _context(request);
        final objects = encryptedObjects?.call(context.identity.tenantId);
        if (objects == null) {
          throw StateError('Object storage is not configured');
        }
        final stored =
            await repository.object(context.access, request.params['id']!);
        if (stored == null) return _json(404, {'error': 'not_found'});
        _require(context.access, ArchivePermission.viewArchive,
            unitId: stored.unitId);
        final encrypted = EncryptedObject.fromJson(
          objectKey: stored.objectKey!,
          keyId: stored.kmsKeyId!,
          wrappedDataKey: Uint8List.fromList(stored.wrappedDataKey!),
          size: stored.size,
          sha256: stored.sha256,
          segmentsJson: stored.segmentsJson,
        );
        final file = File('${tempDirectory.path}/download-${_uuid.v4()}.tmp');
        try {
          await objects.download(encrypted, file);
          await _secureFile(file);
          final encodedName = Uri.encodeComponent(stored.name);
          return Response.ok(
            _deleteAfter(file.openRead(), file),
            headers: {
              'content-type': stored.mime,
              'content-length': stored.size.toString(),
              'content-disposition':
                  'attachment; filename*=UTF-8\'\'$encodedName',
            },
          );
        } on Object {
          await file.delete();
          rethrow;
        }
      })(request);

  Future<Response> _audit(Request request) => _protected((request) async {
        final events = await repository.auditEvents(
          _context(request).access,
          limit: _intParameter(request, 'limit', 100),
          offset: _intParameter(request, 'offset', 0),
        );
        return _json(200, {
          'items': events
              .map((event) => {
                    'sequence': event.sequence,
                    'actorId': event.actorId,
                    'action': event.action,
                    'subjectType': event.subjectType,
                    'subjectId': event.subjectId,
                    'payload': event.payload,
                    'previousHash': event.previousHash,
                    'eventHash': event.eventHash,
                    'createdAt': event.createdAt.toIso8601String(),
                  })
              .toList(),
        });
      })(request);

  Future<Response> _members(Request request) => _protected((request) async {
        final context = _context(request);
        final members = await repository.members(context.access);
        return _json(200, {
          'items': members
              .map((member) => {
                    'identityId': member.identityId,
                    'issuer': member.issuer,
                    'subject': member.subject,
                    'displayName': member.displayName,
                    'email': member.email,
                    'role': member.role,
                    'status': member.status,
                  })
              .toList(),
        });
      })(request);

  Future<Response> _assignMember(Request request) =>
      _protected((request) async {
        final context = _context(request);
        final body = await _jsonBody(request);
        await repository.assignMember(
          context.access,
          issuer: _field(body, 'issuer'),
          subject: _field(body, 'subject'),
          displayName: _field(body, 'displayName'),
          email: body['email'] as String?,
          role: _field(body, 'role'),
        );
        return _json(204, null);
      })(request);

  Future<Response> _acl(Request request) => _protected((request) async {
        final entries = await repository.aclEntries(_context(request).access);
        return _json(200, {
          'items': entries
              .map((entry) => {
                    'resourceId': entry.resourceId,
                    'subjectType': entry.subjectType.name,
                    'subjectId': entry.subjectId,
                    'effect': entry.effect.name,
                    'permissions':
                        entry.permissions.map((value) => value.name).toList(),
                  })
              .toList(),
        });
      })(request);

  Future<Response> _setAcl(Request request) => _protected((request) async {
        final context = _context(request);
        final body = await _jsonBody(request);
        final rawPermissions = body['permissions'];
        if (rawPermissions is! List || rawPermissions.isEmpty) {
          throw const FormatException('permissions must be a non-empty list');
        }
        final permissions = rawPermissions.map((name) {
          final index = ArchivePermission.values
              .indexWhere((value) => value.name == name);
          if (index < 0) throw const FormatException('Unknown permission');
          return ArchivePermission.values[index];
        }).toSet();
        await repository.setAcl(
          context.access,
          resourceId: _field(body, 'resourceId'),
          subjectType: _field(body, 'subjectType'),
          subjectId: _field(body, 'subjectId'),
          effect: _field(body, 'effect'),
          permissions: permissions,
        );
        return _json(204, null);
      })(request);

  Response _authRedirect(
      {IssuedSession? issued, String? error, String? state}) {
    final callback = Uri.parse(desktopCallback);
    if (issued == null) {
      return Response.seeOther(
          callback.replace(queryParameters: {'error': error}));
    }
    final parameters = {
      'accessToken': issued.accessToken,
      'refreshToken': issued.refreshToken,
      'expiresAt': issued.accessExpiresAt.toIso8601String(),
      'refreshExpiresAt': issued.expiresAt.toIso8601String(),
      'tenantId': issued.identity.tenantId,
      if (state != null) 'state': state,
    };
    return Response.seeOther(
        callback.replace(fragment: Uri(queryParameters: parameters).query));
  }

  Response _sessionJson(IssuedSession issued) => _json(200, {
        'accessToken': issued.accessToken,
        'refreshToken': issued.refreshToken,
        'expiresAt': issued.accessExpiresAt.toIso8601String(),
        'refreshExpiresAt': issued.expiresAt.toIso8601String(),
        'identity': {
          'tenantId': issued.identity.tenantId,
          'organizationId': issued.identity.organizationId,
          'identityId': issued.identity.identityId,
          'displayName': issued.identity.displayName,
          'roles': issued.identity.roles.toList(),
        },
      });

  Map<String, Object?> _unitJson(OrganizationUnit unit) => {
        'id': unit.id,
        'repositoryId': unit.repositoryId,
        'accessionId': unit.accessionId,
        'archiveNumber': unit.archiveNumber,
        'title': unit.title,
        'description': unit.description,
        'accessLevel': unit.accessLevel,
        'createdAt': unit.createdAt.toIso8601String(),
      };

  Map<String, Object?> _objectJson(OrganizationObject object) => {
        'id': object.id,
        'unitId': object.unitId,
        'name': object.name,
        'mime': object.mime,
        'size': object.size,
        'sha256': object.sha256,
        'createdAt': object.createdAt.toIso8601String(),
      };

  Future<Map<String, dynamic>> _jsonBody(Request request) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request.read()) {
      builder.add(chunk);
      if (builder.length > 64 * 1024) {
        throw const FormatException('JSON body is too large');
      }
    }
    final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected a JSON object');
    }
    return decoded;
  }

  String _field(Map<String, dynamic> body, String name) {
    final value = body[name];
    if (value is! String || value.trim().isEmpty || value.length > 2048) {
      throw FormatException('Invalid $name');
    }
    return value.trim();
  }

  String _tenantFromRequest(Request request) =>
      _tenantValue(request.url.queryParameters);
  String _tenantFromBody(Map<String, dynamic> body) => _field(body, 'tenantId');
  String _tenantValue(Map<String, String?> parameters) {
    final value = parameters['tenantId'];
    if (value == null ||
        !RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
            .hasMatch(value)) {
      throw const FormatException('Invalid tenantId');
    }
    return value;
  }

  int _intParameter(Request request, String name, int fallback) {
    final value = request.url.queryParameters[name];
    if (value == null) return fallback;
    final parsed = int.tryParse(value);
    if (parsed == null) throw const FormatException('Invalid pagination');
    return parsed;
  }

  String _accessLevel(String value) {
    if (!const {'internal', 'public', 'confidential'}.contains(value)) {
      throw const FormatException('Invalid accessLevel');
    }
    return value;
  }

  Response _json(int status, Map<String, Object?>? body) => Response(
        status,
        body: body == null ? null : jsonEncode(body),
        headers: {
          'content-type': 'application/json; charset=utf-8',
          'cache-control': 'no-store',
          'x-content-type-options': 'nosniff',
          'referrer-policy': 'no-referrer',
        },
      );

  Future<void> _secureFile(File file) async {
    if (Platform.isWindows) return;
    final result = await Process.run('chmod', ['600', file.path]);
    if (result.exitCode != 0) {
      throw StateError('Unable to secure temporary file');
    }
  }

  Stream<List<int>> _deleteAfter(Stream<List<int>> source, File file) async* {
    try {
      yield* source;
    } finally {
      await file.delete();
    }
  }
}

class _DigestCollector implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
