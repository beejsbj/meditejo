import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/services/audiobookshelf/abs_client.dart';
import 'package:medito/services/audiobookshelf/abs_source.dart';
import 'package:medito/services/audiobookshelf/abs_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The server address and API key, in the platform's secure storage.
class SecureAbsCredentialStore implements AbsCredentialStore {
  SecureAbsCredentialStore([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const _url = 'abs_server_url_v1';
  static const _key = 'abs_api_key_v1';

  @override
  Future<AbsCredentials?> read() async {
    final url = await _storage.read(key: _url);
    final key = await _storage.read(key: _key);
    if (url == null || url.isEmpty || key == null || key.isEmpty) return null;
    return AbsCredentials(serverUrl: url, apiKey: key);
  }

  @override
  Future<void> write(AbsCredentials credentials) async {
    await _storage.write(key: _url, value: credentials.serverUrl);
    await _storage.write(key: _key, value: credentials.apiKey);
  }

  @override
  Future<void> clear() async {
    await _storage.delete(key: _url);
    await _storage.delete(key: _key);
  }
}

/// Course lists and sessions read from the server, in shared preferences
/// under one prefix. Holds no address or key.
class SharedPreferencesAbsContentCache implements AbsContentCache {
  static const _prefix = 'abs_cache_v1:';

  @override
  Future<String?> read(String key) async =>
      (await SharedPreferences.getInstance()).getString('$_prefix$key');

  @override
  Future<void> write(String key, String value) async =>
      (await SharedPreferences.getInstance()).setString('$_prefix$key', value);

  @override
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().where((k) => k.startsWith(_prefix))) {
      await prefs.remove(key);
    }
  }
}

/// The Audiobookshelf source. Always in the source list: with no server set
/// it answers every read empty and fetches nothing.
final absSourceProvider = Provider<AbsSource>(
  (ref) => AbsSource(
    credentials: SecureAbsCredentialStore(),
    cache: SharedPreferencesAbsContentCache(),
    library: ref.watch(libraryStoreProvider),
  ),
);

/// Whether a server is set, and as whom; re-read when the source changes.
final absStatusProvider = FutureProvider.autoDispose<AbsStatus>((ref) async {
  final source = ref.watch(absSourceProvider);
  void listener() => ref.invalidateSelf();
  source.revision.addListener(listener);
  ref.onDispose(() => source.revision.removeListener(listener));
  return source.status();
});
