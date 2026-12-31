import 'dart:async';
import 'dart:convert';
import 'dart:io' show ContentType, HttpException;
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:medito/services/dharma_seed/dharma_seed_client.dart';

/// What came back from one request.
class FetchResult {
  const FetchResult({
    required this.status,
    required this.finalUri,
    this.headers = const {},
    this.bytes,
    this.truncated = false,
  });

  final int status;

  /// The address after redirects; relative links resolve against it.
  final Uri finalUri;

  /// Response headers, lower-cased.
  final Map<String, String> headers;

  /// The body, or null when it was not read (audio, or a 304).
  final Uint8List? bytes;

  /// The body was longer than the limit and was cut off.
  final bool truncated;

  String get contentType => (headers['content-type'] ?? '').toLowerCase();

  bool get ok => status >= 200 && status < 300;
  bool get notModified => status == 304;

  /// Whether the server says this is audio, so the body is not worth reading.
  bool get isAudio =>
      contentType.startsWith('audio/') ||
      contentType.startsWith('application/ogg');

  String? get etag => headers['etag'];
  String? get lastModified => headers['last-modified'];

  /// A byte order mark takes precedence over the HTTP charset, followed
  /// by the XML declaration. Unlabelled pages and feeds default to UTF-8.
  String get text {
    final data = bytes;
    if (data == null || data.isEmpty) return '';
    // UTF-32LE starts with the same two bytes as UTF-16LE.
    switch (data) {
      case [0x00, 0x00, 0xfe, 0xff, ...]:
        return _decodeWide(Uint8List.sublistView(data, 4), Endian.big, 4);
      case [0xff, 0xfe, 0x00, 0x00, ...]:
        return _decodeWide(Uint8List.sublistView(data, 4), Endian.little, 4);
      case [0xfe, 0xff, ...]:
        return _decodeWide(Uint8List.sublistView(data, 2), Endian.big, 2);
      case [0xff, 0xfe, ...]:
        return _decodeWide(Uint8List.sublistView(data, 2), Endian.little, 2);
      case [0xef, 0xbb, 0xbf, ...]:
        return utf8.decode(data, allowMalformed: true); // Strips the BOM.
    }

    final charset = _httpCharset(contentType) ?? _xmlCharset(data);
    return switch (charset) {
      'iso-8859-1' || 'latin1' || 'us-ascii' => latin1.decode(data),
      'windows-1252' || 'cp1252' => _decodeWindows1252(data),
      'utf-16le' => _decodeWide(data, Endian.little, 2),
      'utf-16be' || 'utf-16' => _decodeWide(data, Endian.big, 2),
      'utf-32le' => _decodeWide(data, Endian.little, 4),
      'utf-32be' || 'utf-32' => _decodeWide(data, Endian.big, 4),
      _ => utf8.decode(data, allowMalformed: true),
    };
  }
}

String? _httpCharset(String type) {
  try {
    final charset = ContentType.parse(type).charset?.trim();
    if (charset == null || charset.isEmpty) return null;
    // ContentType already unquotes double-quoted HTTP parameters.
    if (charset.length >= 2 &&
        charset.startsWith("'") &&
        charset.endsWith("'")) {
      return charset.substring(1, charset.length - 1);
    }
    return charset;
  } on HttpException {
    return null;
  }
}

String? _xmlCharset(Uint8List data) {
  // A BOM-less XML declaration starts with "<?" in its own byte order.
  if (data case [0x00, 0x00, 0x00, 0x3c, ...]) return 'utf-32be';
  if (data case [0x3c, 0x00, 0x00, 0x00, ...]) return 'utf-32le';
  if (data case [0x00, 0x3c, 0x00, 0x3f, ...]) return 'utf-16be';
  if (data case [0x3c, 0x00, 0x3f, 0x00, ...]) return 'utf-16le';
  // The declaration is ASCII in all other supported encodings. Inspect
  // only the leading declaration, never encoding attributes in the body.
  final head = latin1.decoder.convert(data, 0, min(data.length, 1024));
  final label = RegExp(
    r'''^\s*<\?xml(?=\s)[^?>]*?\sencoding\s*=\s*(['"])([\w.-]+)\1''',
    caseSensitive: false,
  ).firstMatch(head)?.group(2)?.toLowerCase();
  // An ASCII-readable declaration cannot itself be UTF-16 or UTF-32.
  return switch (label) {
    'utf-16' || 'utf-16le' || 'utf-16be' => null,
    'utf-32' || 'utf-32le' || 'utf-32be' => null,
    _ => label,
  };
}

String _decodeWindows1252(Uint8List data) {
  // Only bytes 0x80–0x9f differ from Latin-1.
  const c1 =
      '€\u0081‚ƒ„…†‡ˆ‰Š‹Œ\u008dŽ\u008f'
      '\u0090‘’“”•–—˜™š›œ\u009džŸ';
  return String.fromCharCodes(
    data.map(
      (byte) => byte >= 0x80 && byte < 0xa0 ? c1.codeUnitAt(byte - 0x80) : byte,
    ),
  );
}

String _decodeWide(Uint8List data, Endian order, int width) {
  final bytes = ByteData.sublistView(data);
  final text = StringBuffer();
  final end = data.length - data.length % width;
  for (var i = 0; i < end; i += width) {
    final code = width == 2
        ? bytes.getUint16(i, order)
        : bytes.getUint32(i, order);
    if (code >= 0xd800 && code <= 0xdfff) {
      // Surrogates are valid only as a high/low pair in UTF-16.
      if (width == 2 && code < 0xdc00 && i + 2 < end) {
        final low = bytes.getUint16(i + 2, order);
        if (low >= 0xdc00 && low <= 0xdfff) {
          text.writeCharCode(code);
          text.writeCharCode(low);
          i += 2;
          continue;
        }
      }
      text.writeCharCode(0xfffd);
    } else {
      text.writeCharCode(code > 0x10ffff ? 0xfffd : code);
    }
  }
  if (end < data.length) text.writeCharCode(0xfffd);
  return text.toString();
}

/// A polite client for importing: one request per import, a clear
/// User-Agent, a timeout, and a cap on how much of a page it will read. It
/// follows redirects (the `http` package does, up to five) and never reads
/// the body of something that announces itself as audio.
class ImportHttp {
  ImportHttp({
    http.Client? client,
    this.userAgent = DharmaSeedClient.defaultUserAgent,
    this.timeout = const Duration(seconds: 20),
    this.maxBytes = 16 * 1024 * 1024,
  }) : _client = client ?? http.Client();

  final http.Client _client;
  final String userAgent;
  final Duration timeout;
  final int maxBytes;

  void close() => _client.close();

  /// GET [uri], optionally conditional on validators from an earlier fetch.
  Future<FetchResult> get(
    Uri uri, {
    String? etag,
    String? lastModified,
    bool headersOnly = false,
  }) async {
    final request = http.Request('GET', uri)
      ..headers['User-Agent'] = userAgent
      ..headers['Accept'] =
          'application/rss+xml, application/atom+xml, application/xml;q=0.9, '
          'text/xml;q=0.9, audio/*;q=0.8, text/html;q=0.5, */*;q=0.1'
      ..headers['Accept-Encoding'] = 'gzip';
    if (etag != null && etag.isNotEmpty) {
      request.headers['If-None-Match'] = etag;
    }
    if (lastModified != null && lastModified.isNotEmpty) {
      request.headers['If-Modified-Since'] = lastModified;
    }
    final response = await _client.send(request).timeout(timeout);
    final headers = {
      for (final entry in response.headers.entries)
        entry.key.toLowerCase(): entry.value,
    };
    final finalUri = response is http.BaseResponseWithUrl
        ? (response as http.BaseResponseWithUrl).url
        : (response.request?.url ?? uri);

    final type = (headers['content-type'] ?? '').toLowerCase();
    final audio =
        type.startsWith('audio/') || type.startsWith('application/ogg');
    if (response.statusCode == 304 || headersOnly || audio) {
      // Not read: stop the transfer rather than download an audio file.
      final subscription = response.stream.listen((_) {});
      await subscription.cancel();
      return FetchResult(
        status: response.statusCode,
        finalUri: finalUri,
        headers: headers,
      );
    }

    final builder = BytesBuilder(copy: false);
    var truncated = false;
    final done = Completer<void>();
    late StreamSubscription<List<int>> subscription;
    subscription = response.stream.listen(
      (chunk) {
        builder.add(chunk);
        if (builder.length > maxBytes) {
          truncated = true;
          subscription.cancel();
          if (!done.isCompleted) done.complete();
        }
      },
      onError: (Object e, StackTrace st) {
        if (!done.isCompleted) done.completeError(e, st);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    await done.future.timeout(
      timeout,
      onTimeout: () {
        subscription.cancel();
        throw TimeoutException('Reading $uri took too long');
      },
    );
    return FetchResult(
      status: response.statusCode,
      finalUri: finalUri,
      headers: headers,
      bytes: builder.takeBytes(),
      truncated: truncated,
    );
  }
}
