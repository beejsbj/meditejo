import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/providers/audiobookshelf/abs_providers.dart';
import 'package:medito/services/audiobookshelf/abs_client.dart';

void main() {
  const creds = AbsCredentials(
    serverUrl: 'https://abs.example.test',
    apiKey: 'test-key',
  );

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('the address and key are kept as one value', () async {
    final store = SecureAbsCredentialStore();
    expect(await store.read(), isNull);
    await store.write(creds);
    // One entry: a failed replacement cannot pair one server's address with
    // another's key.
    expect(await const FlutterSecureStorage().readAll(), hasLength(1));
    final read = await store.read();
    expect(read?.serverUrl, creds.serverUrl);
    expect(read?.apiKey, creds.apiKey);
    await store.clear();
    expect(await store.read(), isNull);
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
  });

  test('an unreadable entry reads as not set', () async {
    FlutterSecureStorage.setMockInitialValues({'abs_credentials_v1': 'nope'});
    expect(await SecureAbsCredentialStore().read(), isNull);
  });
}
