import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:medito/services/audiobookshelf/abs_client.dart';
import 'package:medito/services/audiobookshelf/abs_ids.dart';
import 'package:medito/services/audiobookshelf/abs_models.dart';
import 'package:medito/services/audiobookshelf/abs_source.dart';
import 'package:medito/services/audiobookshelf/abs_store.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/local_catalogue.dart';

import '../../helpers/library_fixtures.dart';

// A made-up server: two libraries, of which the key may open one, holding a
// practice course, a talk series and a course with no labels. Every title is
// synthetic.
const _server = 'https://shelf.example.test';
const _key = 'test-key-123';
const _library = 'lib-1';

Map<String, dynamic> _summary(
  String id,
  String title,
  String author,
  int tracks, {
  List<String> tags = const [],
}) => {
  'id': id,
  'mediaType': 'book',
  'media': {
    'metadata': {'title': title, 'authorName': author, 'genres': <String>[]},
    'tags': tags,
    'numTracks': tracks,
    'duration': tracks * 600.0,
    'coverPath': null,
  },
};

Map<String, dynamic> _track(int index, String ino, String file) => {
  'index': index,
  'ino': ino,
  'title': file,
  'duration': 600.5,
  'mimeType': 'audio/mpeg',
  'contentUrl': '/api/items/x/file/$ino',
  'metadata': {'filename': file},
  'metaTags': <String, dynamic>{},
};

final _items = [
  _summary('item-a', 'Steady Breath', 'Practice_Courses', 2,
      tags: ['Practice']),
  _summary('item-b', 'Evening Lectures', 'Theory_Courses', 2, tags: ['Talk']),
  _summary('item-c', 'Unlabelled Set', '', 1),
];

Map<String, dynamic> _full(String id) {
  final summary = _items.firstWhere((i) => i['id'] == id);
  final media = Map<String, dynamic>.from(summary['media'] as Map);
  media['tracks'] = switch (id) {
    // Out of order on purpose: the index decides.
    'item-a' => [
      _track(2, '102', '02_Second Sit.mp3'),
      _track(1, '101', '01_First Sit.mp3'),
    ],
    'item-b' => [
      _track(1, '201', 'Day_01_Opening Talk.m4a'),
      _track(2, '202', 'Day_02_Closing Talk.m4a'),
    ],
    _ => [_track(1, '301', 'Only One.mp3')],
  };
  return {...summary, 'libraryId': _library, 'media': media};
}

class _FakeServer {
  bool offline = false;
  bool refuse = false;
  final requests = <http.Request>[];

  late final client = MockClient((request) async {
    requests.add(request);
    if (offline) throw http.ClientException('offline');
    if (refuse || request.headers['Authorization'] != 'Bearer $_key') {
      return http.Response('Unauthorized', 401);
    }
    final path = request.url.path;
    Object? body;
    if (path == '/api/me') {
      body = {
        'username': 'listener',
        'librariesAccessible': [_library],
      };
    } else if (path == '/api/libraries') {
      body = {
        'libraries': [
          {'id': _library, 'name': 'Private', 'mediaType': 'book'},
          {'id': 'lib-2', 'name': 'Other', 'mediaType': 'book'},
          {'id': 'lib-3', 'name': 'Shows', 'mediaType': 'podcast'},
        ],
      };
    } else if (path == '/api/libraries/$_library/items') {
      body = {'results': _items, 'total': _items.length};
    } else if (path.startsWith('/api/libraries/')) {
      return http.Response('Forbidden', 403);
    } else if (path.startsWith('/api/items/')) {
      final id = path.split('/')[3];
      if (!_items.any((i) => i['id'] == id)) {
        return http.Response('Not found', 404);
      }
      body = _full(id);
    }
    return body == null
        ? http.Response('Not found', 404)
        : http.Response(jsonEncode(body), 200,
            headers: {'content-type': 'application/json'});
  });
}

void main() {
  late _FakeServer server;
  late MemoryAbsCredentialStore credentials;
  late MemoryAbsContentCache cache;
  late LibraryStore library;

  AbsSource source() => AbsSource(
    credentials: credentials,
    cache: cache,
    library: library,
    httpClient: () => server.client,
  );

  setUp(() {
    server = _FakeServer();
    credentials = MemoryAbsCredentialStore();
    cache = MemoryAbsContentCache();
    library = LibraryStore(memoryLibraryDb());
  });

  Future<AbsSource> connected() async {
    final s = source();
    await s.connect('shelf.example.test/', _key);
    return s;
  }

  group('before a server is set', () {
    test('every read is empty and nothing is fetched', () async {
      final s = source();
      expect(await s.browsePacks(), isEmpty);
      expect(await s.packTrackIds(), isEmpty);
      expect(await s.searchPacks('breath'), isEmpty);
      expect((await s.status()).connected, isFalse);
      await expectLater(
        s.pack(absCourseId('item-a')),
        throwsA(isA<CatalogueEntryUnavailable>()),
      );
      expect(server.requests, isEmpty);
    });

    test('an unreadable secure store leaves the source inert', () async {
      final s = AbsSource(
        credentials: _ThrowingStore(),
        cache: cache,
        httpClient: () => server.client,
      );
      expect(await s.browsePacks(), isEmpty);
      expect(server.requests, isEmpty);
    });

    test('one failed secure-storage read does not switch the source off',
        () async {
      await credentials.write(
        const AbsCredentials(serverUrl: _server, apiKey: _key),
      );
      final store = _FlakyStore(credentials);
      final s = AbsSource(
        credentials: store,
        cache: cache,
        httpClient: () => server.client,
      );
      expect((await s.status()).connected, isFalse);
      // The next access reads the store again, rather than keeping the miss.
      expect((await s.status()).connected, isTrue);
      expect(store.reads, 2);
      // And an answer, once had, is kept.
      await s.status();
      expect(store.reads, 2);
    });
  });

  group('connect', () {
    test('keeps the normalised address and key and reads the courses',
        () async {
      final s = await connected();
      expect(credentials.value?.serverUrl, _server);
      expect(credentials.value?.apiKey, _key);
      final status = await s.status();
      expect(status.host, 'shelf.example.test');
      expect(status.username, 'listener');
      expect(status.courseCount, 3);
      // Only the library the key may open was listed.
      expect(
        server.requests.map((r) => r.url.path),
        isNot(contains('/api/libraries/lib-2/items')),
      );
      expect(
        server.requests.every(
          (r) => r.headers['Authorization'] == 'Bearer $_key',
        ),
        isTrue,
      );
    });

    test('a refused key is reported and nothing is kept', () async {
      server.refuse = true;
      await expectLater(
        source().connect(_server, 'wrong'),
        throwsA(
          isA<AbsException>().having(
            (e) => e.failure,
            'failure',
            AbsFailure.unauthorized,
          ),
        ),
      );
      expect(credentials.value, isNull);
      expect(cache.values, isEmpty);
    });

    test('an unreachable server is reported', () async {
      server.offline = true;
      await expectLater(
        source().connect(_server, _key),
        throwsA(
          isA<AbsException>().having(
            (e) => e.failure,
            'failure',
            AbsFailure.unreachable,
          ),
        ),
      );
      expect(credentials.value, isNull);
    });

    test('a key revoked since connecting is raised by refresh', () async {
      final s = await connected();
      server.refuse = true;
      await expectLater(
        s.refresh(),
        throwsA(
          isA<AbsException>().having(
            (e) => e.failure,
            'failure',
            AbsFailure.unauthorized,
          ),
        ),
      );
      // What was read before stays.
      expect(await s.browsePacks(), hasLength(3));
    });

    test('a failed write of the key is reported as a storage failure',
        () async {
      final s = AbsSource(
        credentials: _WriteFailsStore(),
        cache: cache,
        httpClient: () => server.client,
      );
      await expectLater(
        s.connect(_server, _key),
        throwsA(
          isA<AbsException>().having(
            (e) => e.failure,
            'failure',
            AbsFailure.storage,
          ),
        ),
      );
      expect((await s.status()).connected, isFalse);
    });

    test('a refresh that finishes after disconnect writes nothing', () async {
      final s = await connected();
      final release = Completer<void>();
      var held = false;
      final slow = AbsSource(
        credentials: credentials,
        cache: cache,
        httpClient: () => MockClient((request) async {
          if (request.url.path == '/api/me' && !held) {
            held = true;
            await release.future;
          }
          return server.client.send(request).then(http.Response.fromStream);
        }),
      );
      final refreshing = slow.refresh();
      await Future<void>.delayed(Duration.zero);
      await slow.disconnect();
      release.complete();
      await refreshing;
      expect(cache.values, isEmpty);
      expect(await slow.browsePacks(), isEmpty);
      expect(s, isNotNull);
    });

    test('a course read that finishes after disconnect writes nothing',
        () async {
      await connected();
      final release = Completer<void>();
      final slow = AbsSource(
        credentials: credentials,
        cache: cache,
        httpClient: () => MockClient((request) async {
          if (request.url.path.startsWith('/api/items/')) {
            await release.future;
          }
          return server.client.get(request.url, headers: request.headers);
        }),
      );
      final opening = slow.pack(absCourseId('item-a'));
      await Future<void>.delayed(Duration.zero);
      await slow.disconnect();
      release.complete();
      await expectLater(opening, throwsA(isA<CatalogueEntryUnavailable>()));
      expect(cache.values, isEmpty);
      expect(await slow.browsePacks(), isEmpty);
    });

    test('a plain http address outside the home network is flagged', () {
      for (final open in [
        'http://abs.example.test',
        'HTTP://abs.example.test:13378/x',
        'http://203.0.113.9',
        'http://172.32.0.3', // just past the private 172.16/12 range
        'http://[2001:db8::1]', // a public IPv6 address
        'http://[2606:4700::1111]:13378',
        'http://[::ffff:203.0.113.9]',
      ]) {
        expect(AbsCredentials.isOpenHttp(open), isTrue, reason: open);
      }
      for (final fine in [
        'https://abs.example.test',
        'abs.example.test',
        '',
        'http://localhost:13378',
        'http://shelf',
        'http://shelf.local',
        'http://192.168.1.5:13378',
        'http://10.0.0.2',
        'http://172.16.0.3',
        'http://100.101.102.103',
        'http://box.tail1234.ts.net',
        'http://[::1]:13378',
        'http://[fd7a:115c:a1e0::1]', // unique-local, Tailscale's too
        'http://[fe80::1]',
        'http://[::ffff:192.168.1.5]',
      ]) {
        expect(AbsCredentials.isOpenHttp(fine), isFalse, reason: fine);
      }
    });

    test('disconnect forgets the key and the courses', () async {
      final s = await connected();
      await s.disconnect();
      expect(credentials.value, isNull);
      expect(cache.values, isEmpty);
      expect(await s.browsePacks(), isEmpty);
    });

    test('the key is not kept in the content cache', () async {
      final s = await connected();
      await s.pack(absCourseId('item-a'));
      for (final value in cache.values.values) {
        expect(value, isNot(contains(_key)));
      }
    });
  });

  group('courses and sessions', () {
    test('items are courses grouped by the folder above them', () async {
      final s = await connected();
      final sections = await s.sections();
      expect(sections.map((x) => x.heading), [
        '',
        'Practice Courses',
        'Theory Courses',
      ]);
      expect(sections[1].courses.single.pack.title, 'Steady Breath');
      // The count is data, worded where it is shown; no language is baked in.
      expect(sections[1].courses.single.pack.subtitle, 'Practice Courses');
      expect(sections[1].courses.single.sessions, 2);
    });

    test('a saved course keeps its count, not words for it', () async {
      final s = await connected();
      await s.setSaved(absCourseId('item-a'), saved: true);
      final draft = await s.draftFor(absCourseId('item-a'));
      expect(draft?.subtitle, 'Practice Courses');
      expect(draft?.itemCount, 2);
      expect(draft?.subtitle, isNot(contains('session')));
    });

    test('a course lists its files in track order, as sessions', () async {
      final s = await connected();
      final pack = await s.pack(absCourseId('item-a'));
      expect(pack.items.map((i) => i.title), ['First Sit', 'Second Sit']);
      expect(pack.items.map((i) => i.id), [
        absTrackId('item-a', '101'),
        absTrackId('item-a', '102'),
      ]);
      expect(pack.items.first.durationMs, 600500);
      expect(pack.items.first.path, '/tracks/abs-t-item-a-101');
    });

    test('a session streams from the server with the key', () async {
      final s = await connected();
      final track = await s.track(absTrackId('item-a', '101'));
      final url = Uri.parse(track.voices.single.audioFiles.single.path);
      expect(url.origin, _server);
      expect(url.path, '/api/items/item-a/file/101');
      expect(url.queryParameters['token'], _key);
      expect(track.title, 'First Sit');
      expect(track.subtitle, 'Steady Breath');
    });

    test('Practice and Talk labels set the session kind', () async {
      final s = await connected();
      expect(
        (await s.track(absTrackId('item-a', '101'))).hasBackgroundSound,
        isTrue,
      );
      expect(
        (await s.track(absTrackId('item-b', '201'))).hasBackgroundSound,
        isFalse,
      );
      // No label: practice, the app's default.
      expect(
        (await s.track(absTrackId('item-c', '301'))).hasBackgroundSound,
        isTrue,
      );
    });

    test("the user's choice in the library overrides the label", () async {
      final s = await connected();
      await s.setSaved(absCourseId('item-b'), saved: true);
      await library.setGroup(absCourseId('item-b'), LibraryGroup.practice);
      expect(
        (await s.track(absTrackId('item-b', '201'))).hasBackgroundSound,
        isTrue,
      );
    });

    test('saving a course stores it in its labelled group', () async {
      final s = await connected();
      await s.setSaved(absCourseId('item-b'), saved: true);
      final entry = await library.entry(absCourseId('item-b'));
      expect(entry?.kind, LibraryKind.course);
      expect(entry?.group, LibraryGroup.talks);
      expect(entry?.itemCount, 2);
      expect(await s.isSaved(absCourseId('item-b')), isTrue);
      await s.setSaved(absCourseId('item-b'), saved: false);
      expect(await s.isSaved(absCourseId('item-b')), isFalse);
    });

    test('a session knows its course', () async {
      final s = await connected();
      expect(
        await s.parentOf(absTrackId('item-a', '102')),
        absCourseId('item-a'),
      );
    });

    test('an unknown course or session is unavailable', () async {
      final s = await connected();
      await expectLater(
        s.pack(absCourseId('missing')),
        throwsA(isA<CatalogueEntryUnavailable>()),
      );
      await expectLater(
        s.track(absTrackId('item-a', '999')),
        throwsA(isA<CatalogueEntryUnavailable>()),
      );
    });

    test('search finds courses, and sessions of courses already read',
        () async {
      final s = await connected();
      expect((await s.searchPacks('lectures')).single.id,
          absCourseId('item-b'));
      expect(await s.searchTracks('closing'), isEmpty);
      await s.pack(absCourseId('item-b'));
      expect((await s.searchTracks('closing')).single.id,
          absTrackId('item-b', '202'));
    });
  });

  group('offline', () {
    test('courses and sessions read before still open', () async {
      final first = await connected();
      await first.pack(absCourseId('item-a'));
      server.offline = true;

      // A new launch: same stores, nothing in memory.
      final s = source();
      expect(await s.browsePacks(), hasLength(3));
      final pack = await s.pack(absCourseId('item-a'));
      expect(pack.items, hasLength(2));
      final track = await s.track(absTrackId('item-a', '102'));
      expect(track.title, 'Second Sit');
      expect(await s.packTrackIds(), {
        absCourseId('item-a'): [
          absTrackId('item-a', '101'),
          absTrackId('item-a', '102'),
        ],
      });
    });

    test('a refresh without a network keeps what is on the device',
        () async {
      final s = await connected();
      server.offline = true;
      await s.refresh();
      expect(await s.browsePacks(), hasLength(3));
    });

    test('completion ticks never wait on the server', () async {
      final s = await connected();
      final before = server.requests.length;
      await s.packTrackIds();
      expect(server.requests.length, before);
    });
  });

  group('models', () {
    test('file names become session titles', () {
      expect(sessionTitleFromFile('03_Some Title.mp3'), 'Some Title');
      expect(sessionTitleFromFile('12 - Another.m4a'), 'Another');
      expect(sessionTitleFromFile('Day_01_Opening.m4a'), 'Day 01 Opening');
      expect(sessionTitleFromFile('Plain Name.mp3'), 'Plain Name');
    });

    test('labels decide Practice or Talks', () {
      expect(absGroupOf(['Talk']), LibraryGroup.talks);
      expect(absGroupOf(['lectures']), LibraryGroup.talks);
      expect(absGroupOf(['Practice', 'Talk']), LibraryGroup.practice);
      expect(absGroupOf(['Blues']), LibraryGroup.practice);
      expect(absGroupOf(const []), LibraryGroup.practice);
    });

    test('addresses are normalised', () {
      expect(AbsCredentials.normaliseUrl('shelf.example.test/'), _server);
      expect(
        AbsCredentials.normaliseUrl('http://10.0.0.2:13378/abs/'),
        'http://10.0.0.2:13378/abs',
      );
      expect(AbsCredentials.normaliseUrl(''), isNull);
      expect(AbsCredentials.normaliseUrl('ftp://x.test'), isNull);
    });

    test('a server under a path keeps it in every address', () {
      final client = AbsClient(
        const AbsCredentials(
          serverUrl: 'https://x.test/abs',
          apiKey: 'k',
        ),
      );
      expect(
        client.streamUrl('i', '1'),
        'https://x.test/abs/api/items/i/file/1?token=k',
      );
      client.close();
    });

    test('ids round-trip', () {
      final id = absTrackId('3f2a-uuid-with-dashes', '4242');
      expect(absPartsOfTrack(id), (itemId: '3f2a-uuid-with-dashes', ino: '4242'));
      expect(absItemIdOfCourse(absCourseId('x-y')), 'x-y');
      expect(absPartsOfTrack('abs-t-nodash'), isNull);
    });
  });
}

class _ThrowingStore implements AbsCredentialStore {
  @override
  Future<AbsCredentials?> read() => throw StateError('no secure storage');

  @override
  Future<void> write(AbsCredentials credentials) async {}

  @override
  Future<void> clear() async {}
}

/// Fails its first read, then answers from [inner].
class _FlakyStore implements AbsCredentialStore {
  _FlakyStore(this.inner);

  final AbsCredentialStore inner;
  int reads = 0;

  @override
  Future<AbsCredentials?> read() async {
    if (reads++ == 0) throw StateError('keystore busy');
    return inner.read();
  }

  @override
  Future<void> write(AbsCredentials credentials) => inner.write(credentials);

  @override
  Future<void> clear() => inner.clear();
}

/// Reads nothing and cannot keep a key.
class _WriteFailsStore implements AbsCredentialStore {
  @override
  Future<AbsCredentials?> read() async => null;

  @override
  Future<void> write(AbsCredentials credentials) =>
      throw StateError('keystore full');

  @override
  Future<void> clear() async {}
}
