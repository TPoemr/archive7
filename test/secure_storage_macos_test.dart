import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('macOS credentials use native Keychain storage instead of CLI arguments',
      () async {
    FlutterSecureStorage.setMockInitialValues({});
    final previous = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = previous;
      FlutterSecureStorage.setMockInitialValues({});
    });
    const gateway = SystemSyncVaultGateway();
    expect(gateway.available, isTrue);
    expect(await gateway.save('organization-token', 'secret-value'), isTrue);
    expect(await gateway.lookup('organization-token'), 'secret-value');
    expect(await gateway.remove('organization-token'), isTrue);
    expect(await gateway.lookup('organization-token'), isNull);
  });
}
