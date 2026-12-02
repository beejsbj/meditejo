import 'package:medito/services/audiobookshelf/abs_client.dart';

/// Where the server address and API key are kept. The app's implementation
/// is the platform's secure storage (Android Keystore); never shared
/// preferences, logs or the library database.
abstract interface class AbsCredentialStore {
  Future<AbsCredentials?> read();
  Future<void> write(AbsCredentials credentials);
  Future<void> clear();
}

class MemoryAbsCredentialStore implements AbsCredentialStore {
  MemoryAbsCredentialStore([this.value]);

  AbsCredentials? value;

  @override
  Future<AbsCredentials?> read() async => value;

  @override
  Future<void> write(AbsCredentials credentials) async => value = credentials;

  @override
  Future<void> clear() async => value = null;
}

/// What the device remembers of the server's content, so the courses and
/// saved sessions still open offline. Text in, text out; no secrets.
abstract interface class AbsContentCache {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> clear();
}

class MemoryAbsContentCache implements AbsContentCache {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> clear() async => values.clear();
}
