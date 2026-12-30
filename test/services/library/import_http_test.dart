import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/import_http.dart';

void main() {
  final uri = Uri.parse('https://example.org/feed.xml');
  String decode(List<int> bytes, [String type = 'application/rss+xml']) =>
      FetchResult(
        status: 200,
        finalUri: uri,
        headers: {'content-type': type},
        bytes: Uint8List.fromList(bytes),
      ).text;

  test(
    'an XML declaration preserves RSS metadata without an HTTP charset',
    () async {
      const rss = '''<?xml version="1.0" encoding="ISO-8859-1"?>
<rss version="2.0"><channel>
  <title>Méditation</title><managingEditor>André</managingEditor>
  <description>Après l'été</description>
  <item><title>Détente</title>
    <enclosure url="https://example.org/1.mp3" type="audio/mpeg"/>
  </item>
</channel></rss>''';
      final client = ImportHttp(
        client: MockClient(
          (_) async => http.Response.bytes(
            latin1.encode(rss),
            200,
            headers: {'Content-Type': 'application/rss+xml'},
          ),
        ),
      );
      addTearDown(client.close);
      final response = await client.get(uri);
      final feed = parseFeed(response.text);
      expect(feed.title, 'Méditation');
      expect(feed.author, 'André');
      expect(feed.description, "Après l'été");
      expect(feed.episodes.single.title, 'Détente');
    },
  );

  test('the HTTP charset takes priority over the XML declaration', () {
    const xml = '<?xml version="1.0" encoding="UTF-8"?><feed>café</feed>';
    for (final type in [
      'text/xml; version=1; Charset = "ISO-8859-1"; x=2',
      "application/atom+xml; charset='latin1'",
      'application/xml;charset=iso-8859-1',
    ]) {
      expect(decode(latin1.encode(xml), type), xml, reason: type);
    }
  });

  test('Windows-1252 smart punctuation from the prolog or header', () {
    const prolog = "<?xml version='1.0' encoding = 'Windows-1252'?>";
    final bytes = [0x93, 0xe9, 0x94, 0x20, 0x96, 0x20, 0x80, 0x92, 0x9c];
    const expected = '“é” – €’œ';
    expect(decode([...ascii.encode(prolog), ...bytes]), prolog + expected);
    expect(decode(bytes, 'text/xml; charset="WINDOWS-1252"'), expected);
  });

  test('UTF-8 BOM is removed and wins over conflicting declarations', () {
    const xml = '<?xml version="1.0" encoding="ISO-8859-1"?><rss>静けさ</rss>';
    final bytes = [0xef, 0xbb, 0xbf, ...utf8.encode(xml)];
    expect(decode(bytes), xml);
    expect(decode(bytes, 'text/xml; charset=latin1'), xml);
  });

  for (final label in [
    'UTF-16',
    'UTF-16LE',
    'UTF-16BE',
    'UTF-32',
    'UTF-32LE',
    'UTF-32BE',
  ]) {
    test('keeps UTF-8 when an ASCII XML declaration claims $label', () {
      final xml =
          '<?xml version="1.0" encoding="$label"?>'
          '<rss><channel><title>Café 🌙</title></channel></rss>';
      final text = decode(utf8.encode(xml));
      expect(text, xml);
      expect(looksLikeFeed(text), isTrue);
      expect(parseFeed(text).title, 'Café 🌙');
    });
  }

  for (final endian in [Endian.big, Endian.little]) {
    final order = endian == Endian.little ? 'LE' : 'BE';
    test('decodes UTF-16$order with a BOM or explicit charset', () {
      final xml =
          '<?xml version="1.0" encoding="UTF-16$order"?><feed>静けさ 🌙</feed>';
      final body = ByteData(xml.length * 2);
      for (var i = 0; i < xml.length; i++) {
        body.setUint16(i * 2, xml.codeUnitAt(i), endian);
      }
      final bytes = body.buffer.asUint8List();
      final bom = endian == Endian.little ? [0xff, 0xfe] : [0xfe, 0xff];
      expect(decode([...bom, ...bytes]), xml);
      expect(decode(bytes), xml);
      expect(decode(bytes, 'application/xml; charset=UTF-16$order'), xml);
      expect(decode([...bom, ...bytes, 0]), '$xml\ufffd');
    });

    test('replaces isolated UTF-16$order surrogates but preserves pairs', () {
      final units = [0xfeff, 0xd800, 65, 0xdc00, 0xd83c, 0xdf19, 0xd800];
      final body = ByteData(units.length * 2);
      for (var i = 0; i < units.length; i++) {
        body.setUint16(i * 2, units[i], endian);
      }
      expect(decode(body.buffer.asUint8List()), '\ufffdA\ufffd🌙\ufffd');
    });

    test('decodes UTF-32$order BOM before checking for UTF-16', () {
      const xml = '\ufeff<rss>🌙</rss>';
      final body = ByteData(xml.runes.length * 4);
      var offset = 0;
      for (final rune in xml.runes) {
        body.setUint32(offset, rune, endian);
        offset += 4;
      }
      final bytes = body.buffer.asUint8List();
      expect(decode(bytes), '<rss>🌙</rss>');
      expect(decode(bytes.sublist(4)), '<rss>🌙</rss>');
    });
  }

  test('UTF-8 fallback ignores encoding references outside the prolog', () {
    const xml = '<feed><title encoding="latin1">静けさ 🌙</title></feed>';
    for (final type in [
      '',
      'application/atom+xml',
      'text/html; charset="utf-8"',
      'text/xml; charset=unknown',
      'text/xml; charset="broken',
    ]) {
      expect(decode(utf8.encode(xml), type), xml);
    }
    expect(decode([0x61, 0xc3]), 'a\ufffd');
    expect(decode([]), '');
    expect(FetchResult(status: 304, finalUri: uri).text, '');
  });
}
