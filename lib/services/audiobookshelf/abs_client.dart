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

  /// The server accepted the key but this device could not keep it.
  storage,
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

  /// Whether [input] is a plain `http://` address to a host outside the home
  /// network, where the key would cross the internet unencrypted. A `.local`
  /// or single-word host, a private range, a Tailscale (100.64/10) address
  /// and localhost are not flagged: that is a normal self-hosting setup. The
  /// same goes for IPv6 loopback, unique-local (fc00::/7, which holds
  /// Tailscale's too) and link-local addresses.
  static bool isOpenHttp(String input) {
    final uri = Uri.tryParse(input.trim());
    if (uri == null || uri.scheme.toLowerCase() != 'http') return false;
    final host = uri.host.toLowerCase();
    if (host.isEmpty || host == 'localhost') return false;
    if (host.contains(':')) return !_isHomeIpv6(host);
    if (!host.contains('.')) return false;
    if (host.endsWith('.local') || host.endsWith('.lan')) return false;
    if (host.endsWith('.ts.net')) return false;
    final octets = host.split('.').map(int.tryParse).toList();
    if (octets.length == 4 && octets.every((o) => o != null)) {
      return !_isHomeIpv4(octets.cast<int>());
    }
    return true;
  }

  static bool _isHomeIpv4(List<int> octets) {
    final [a, b, ...] = octets;
    if (a == 10 || a == 127) return true;
    if (a == 192 && b == 168) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 100 && b >= 64 && b <= 127) return true;
    return a == 169 && b == 254;
  }

  /// [host] is an IPv6 literal without its brackets.
  static bool _isHomeIpv6(String host) {
    if (host == '::1') return true;
    // An IPv4 address in IPv6 dress: judged as the IPv4 address.
    final mapped = RegExp(
      r'^::ffff:(\d+)\.(\d+)\.(\d+)\.(\d+)$',
    ).firstMatch(host);
    if (mapped != null) {
      return _isHomeIpv4([
        for (var i = 1; i <= 4; i++) int.parse(mapped.group(i)!),
      ]);
    }
    final first = int.tryParse(host.split(':').first, radix: 16);
    if (first == null) return false;
    // fc00::/7 unique-local, fe80::/10 link-local.
    return (first & 0xfe00) == 0xfc00 || (first & 0xffc0) == 0xfe80;
  }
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

  /// One item read is small, and opening a course waits on it before falling
  /// back to the copy on the device, so a server out of reach (a home server
  /// from mobile data) must not hold the screen for the full [_timeout].
  static const _itemTimeout = Duration(seconds: 6);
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
    Duration timeout = _timeout,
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
          .timeout(timeout);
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
      AbsItem.fromJson(
        await _get('/api/items/$itemId', {'expanded': '1'}, _itemTimeout),
      );

  /// The address that plays or downloads one audio file now.
  String streamUrl(String itemId, String ino) =>
      _uri('/api/items/$itemId/file/$ino', {
        'token': credentials.apiKey,
      }).toString();

  void close() => _client.close();
}
