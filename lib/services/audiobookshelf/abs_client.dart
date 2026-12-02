import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:medito/services/audiobookshelf/abs_models.dart';

/// Why a call to the server failed, in terms the settings screen can show.
enum AbsFailure {
  /// The address is not a server, or could not be reached.
  unreachable,

  /// The server refused the key (401 or 403).
  unauthorized,

  /// Anything else the server answered with.
  server,
}

class AbsException implements Exception {
  const AbsException(this.failure, [this.detail = '']);

  final AbsFailure failure;
  final String detail;

  @override
  String toString() => 'AbsException(${failure.name}) $detail';
}

/// The address and key the user entered, as one value.
class AbsCredentials {
  const AbsCredentials({required this.serverUrl, required this.apiKey});

  /// Normalised: scheme and host, any path, no trailing slash.
  final String serverUrl;
  final String apiKey;

  /// A typed address made usable: `https://` added when no scheme is given,
  /// the trailing slash dropped. Null when it is not an address.
  static String? normaliseUrl(String input) {
    var value = input.trim();
    if (value.isEmpty) return null;
    if (!value.contains('://')) value = 'https://$value';
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'https' && uri.scheme != 'http') return null;
    final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: path,
    ).toString();
  }

  String get host => Uri.tryParse(serverUrl)?.host ?? serverUrl;
}

/// The few Audiobookshelf API calls Meditejo makes, all as the key's user.
///
/// JSON calls send the key as a bearer token. Audio addresses carry it as the
/// `token` query parameter instead, because the native player and the
/// downloader fetch a plain URL; the server accepts both for file requests.
/// Those addresses are built fresh for each play and are kept out of logs by
/// `redactSignedUrls`.
class AbsClient {
  AbsClient(this.credentials, {http.Client? client})
    : _client = client ?? http.Client();

  final AbsCredentials credentials;
  final http.Client _client;

  static const _timeout = Duration(seconds: 20);
  static const _pageSize = 200;

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse(credentials.serverUrl);
    return base.replace(
      path: '${base.path}$path',
      queryParameters: query == null || query.isEmpty ? null : query,
    );
  }

  Future<Map<String, dynamic>> _get(
    String path, [
    Map<String, String>? query,
  ]) async {
    final http.Response response;
    try {
      response = await _client
          .get(
            _uri(path, query),
            headers: {
              'Authorization': 'Bearer ${credentials.apiKey}',
              'Accept': 'application/json',
            },
          )
          .timeout(_timeout);
    } catch (e) {
      throw AbsException(AbsFailure.unreachable, e.runtimeType.toString());
    }
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw AbsException(AbsFailure.unauthorized, '${response.statusCode}');
    }
    if (response.statusCode != 200) {
      throw AbsException(AbsFailure.server, '${response.statusCode}');
    }
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      // Not JSON: an address that is not an Audiobookshelf server.
    }
    throw const AbsException(AbsFailure.unreachable, 'not JSON');
  }

  Future<AbsUser> me() async => AbsUser.fromJson(await _get('/api/me'));

  /// The book libraries the key may open.
  Future<List<AbsLibrary>> libraries() async {
    final json = await _get('/api/libraries');
    return [
      for (final l in (json['libraries'] as List?) ?? const [])
        if (l is Map) AbsLibrary.fromJson(l.cast<String, dynamic>()),
    ].where((l) => l.isBooks).toList();
  }

  /// Every item of a library, without their sessions, by title.
  Future<List<AbsItem>> libraryItems(String libraryId) async {
    final items = <AbsItem>[];
    for (var page = 0; ; page++) {
      final json = await _get('/api/libraries/$libraryId/items', {
        'limit': '$_pageSize',
        'page': '$page',
        'minified': '1',
        'sort': 'media.metadata.title',
      });
      final results = (json['results'] as List?) ?? const [];
      for (final r in results) {
        if (r is Map) items.add(AbsItem.fromJson(r.cast<String, dynamic>()));
      }
      final total = (json['total'] as num?)?.toInt() ?? items.length;
      if (results.isEmpty || items.length >= total) break;
    }
    return items;
  }

  /// One item with its sessions.
  Future<AbsItem> item(String itemId) async =>
      AbsItem.fromJson(await _get('/api/items/$itemId', {'expanded': '1'}));

  /// The address that plays or downloads one audio file now.
  String streamUrl(String itemId, String ino) =>
      _uri('/api/items/$itemId/file/$ino', {
        'token': credentials.apiKey,
      }).toString();

  /// The item's cover; the server answers 404 when it has none.
  String coverUrl(String itemId) =>
      _uri('/api/items/$itemId/cover', {
        'token': credentials.apiKey,
      }).toString();

  void close() => _client.close();
}
