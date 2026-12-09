import 'dart:convert';

import 'package:archive7/core/organization/organization_session.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/ui/views/organization_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';

const _tenant = '11111111-2222-3333-4444-555555555555';

void main() {
  testWidgets('organization login validates HTTPS and displays server results',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final session = OrganizationSession(
      preferences: PreferencesService.memory(),
      clientFactory: () => MockClient((request) async {
        if (request.url.path == '/v1/auth/ldap') {
          return http.Response(
              jsonEncode({
                'accessToken': 'access',
                'refreshToken': 'refresh',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 15))
                    .toIso8601String(),
                'identity': {
                  'tenantId': _tenant,
                  'organizationId': 'org',
                  'identityId': 'id',
                  'displayName': 'Alice',
                  'roles': ['archivist'],
                },
              }),
              200,
              headers: {'content-type': 'application/json'});
        }
        if (request.url.path == '/v1/archives') {
          return http.Response(
              jsonEncode({
                'items': [
                  {
                    'id': 'unit',
                    'repositoryId': 'repo',
                    'accessionId': 'acc',
                    'archiveNumber': 'A-001',
                    'title': 'Governed Contract',
                    'description': '',
                    'accessLevel': 'internal',
                    'createdAt': '2026-11-27T00:00:00Z',
                  }
                ],
              }),
              200,
              headers: {'content-type': 'application/json'});
        }
        return http.Response('', 404);
      }),
    );
    final state = AppState(organizationSession: session);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(state.theme(), isDark: true),
        home: const Scaffold(body: A7OrganizationView()),
      ),
    ));
    expect(find.text('组织中心'), findsOneWidget);
    expect(find.text('LDAP 登录'), findsOneWidget);

    await tester.enterText(
        find.byType(TextFormField).at(0), 'http://archive.example.com');
    await tester.enterText(find.byType(TextFormField).at(1), _tenant);
    await tester.enterText(find.byType(TextFormField).at(2), 'alice');
    await tester.enterText(find.byType(TextFormField).at(3), 'password');
    await tester.tap(find.text('LDAP 登录'));
    await tester.pumpAndSettle();
    expect(find.textContaining('必须使用 HTTPS'), findsWidgets);

    await tester.enterText(
        find.byType(TextFormField).at(0), 'https://archive.example.com');
    await tester.tap(find.text('LDAP 登录'));
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('Governed Contract'), findsOneWidget);
    expect(find.text('access'), findsNothing);
    expect(find.text('refresh'), findsNothing);
    state.dispose();
  });
}
