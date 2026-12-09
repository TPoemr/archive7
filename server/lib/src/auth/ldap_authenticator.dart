import 'package:dartdap/dartdap.dart';

class LdapAuthConfig {
  const LdapAuthConfig({
    required this.host,
    required this.baseDn,
    required this.bindDnTemplate,
    this.port = 389,
    this.useTls = true,
  });

  final String host;
  final int port;
  final String baseDn;
  final String bindDnTemplate;
  final bool useTls;
}

class LdapIdentity {
  const LdapIdentity({
    required this.distinguishedName,
    required this.username,
    required this.displayName,
    this.email,
  });

  final String distinguishedName;
  final String username;
  final String displayName;
  final String? email;
}

class LdapAuthenticator {
  const LdapAuthenticator(this.config);

  final LdapAuthConfig config;

  Future<LdapIdentity> authenticate({
    required String username,
    required String password,
  }) async {
    if (!RegExp(r'^[A-Za-z0-9._-]{1,128}$').hasMatch(username)) {
      throw const FormatException('Invalid LDAP username');
    }
    if (password.isEmpty) throw const FormatException('Password is required');
    final escaped = escapeRDNValue(username);
    if (!config.bindDnTemplate.contains('{uid}')) {
      throw StateError('LDAP bind DN template must contain {uid}');
    }
    final dn = DN(config.bindDnTemplate.replaceAll('{uid}', escaped));
    final connection = LdapConnection(
      host: config.host,
      port: config.port,
      ssl: config.useTls,
      bindDN: dn,
      password: password,
    );
    try {
      await connection.open();
      await connection.bind();
      final result = await connection.search(
        DN(config.baseDn),
        Filter.equals('uid', username),
        const ['cn', 'mail'],
      );
      final entries = await result.stream.toList();
      if (entries.length != 1) {
        throw StateError('LDAP identity is missing or ambiguous');
      }
      final entry = entries.single;
      return LdapIdentity(
        distinguishedName: dn.toString(),
        username: username,
        displayName:
            _value(entry, 'cn').isEmpty ? username : _value(entry, 'cn'),
        email: _value(entry, 'mail').isEmpty ? null : _value(entry, 'mail'),
      );
    } finally {
      await connection.close();
    }
  }

  String _value(SearchEntry entry, String name) {
    final values = entry.attributes[name]?.values;
    if (values == null || values.isEmpty) return '';
    return (values.first as dynamic).utf8StringValue as String;
  }
}
