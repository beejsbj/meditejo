import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:medito/services/library/feed_identity.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/feed_refresher.dart';
import 'package:medito/services/library/import_service.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/library/import_models.dart';
import 'package:medito/services/library/import_http.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';

import '../../helpers/library_fixtures.dart';

const feedUrl = 'https://example.org/evening.rss';

String withExtraEpisode() => libraryFixture('rss_podcast.xml').replaceFirst(
  '<item>\n      <title>Third sit',
  '''<item>
      <title>Fourth sit: walking</title>
      <guid isPermaLink="false">ep-4</guid>
      <pubDate>Tue, 17 Jun 2025 04:00:00 +0000</pubDate>
      <enclosure url="https://cdn.example.org/ep4.mp3" length="1" type="audio/mpeg"/>
      <itunes:duration>600</itunes:duration>
    </item>
    <item>
      <title>Third sit''',
);

void main() {
  late LibraryHarness h;
  late FeedRefresher refresher;
  late FakeWeb web;
  var now = DateTime.utc(2026, 10, 17, 8);
  late http.Response Function(http.BaseRequest) respond;

  setUp(() async {
    now = DateTime.utc(2026, 10, 17, 8);
    h = LibraryHarness.create(
      routes: {
        feedUrl: xmlResponse(
          libraryFixture('rss_podcast.xml'),
          headers: {'etag': '"v1"'},
        ),
      },
    );
    final preview = await h.service.resolve(feedUrl);
    await h.service.add(
      preview,
      const ImportChoice(
        kind: LibraryKind.course,
        group: LibraryGroup.practice,
      ),
    );
    // From here the feed answers from [respond], recording requests.
    respond = (_) => xmlResponse(libraryFixture('rss_podcast.xml'));
    web = FakeWeb({});
    refresher = FeedRefresher(
      db: h.db,
      lib: h.lib,
      library: h.store,
      http: ImportHttp(client: web.clientWith((request) => respond(request))),
      clock: () => now,
    );
  });
  tearDown(() => h.dispose());

  const media = 'https://cdn.example.org/1.mp3';
  final canonical = libEpisodeId(feedUrl, 'café');
  final saved = libEpisodeId(feedUrl, 'caf�');
  final aliasKey = '${episodeAliasPrefix(feedUrl)}$canonical';

  // Model a mapping committed by another writer while the preview is open.
  // The mapping is fixture input, independent of any migration heuristic.
  Future<void> commitAlias() async {
    await h.db.transaction(() async {
      await h.db.upsertTrack(
        LibTracksCompanion.insert(
          id: saved,
          courseId: Value(libCourseIdFor(feedUrl)),
          title: 'Saved',
          audioUrl: media,
          guid: const Value('café'),
          createdAt: now,
        ),
      );
      await h.db.setMeta(aliasKey, saved);
      await h.db.savePosition(saved, 42000, 180000);
    });
  }

  for (final kind in [LibraryKind.single, LibraryKind.course]) {
    test(
      'a stale UTF-8 $kind preview follows a newly committed alias',
      () async {
        h.web.routes[feedUrl] = xmlResponse(
          '<rss><channel><title>Sits</title><item><title>Café</title>'
          '<guid>café</guid><enclosure type="audio/mpeg" url="$media"/>'
          '</item></channel></rss>',
        );
        final preview = await h.service.resolve(feedUrl);
        expect(
          ImportService.selectedId(preview, LibraryKind.single),
          canonical,
        );
        await commitAlias();

        final result = await h.service.add(
          preview,
          ImportChoice(kind: kind, group: LibraryGroup.practice),
        );

        expect(
          result.entryId,
          kind == LibraryKind.single ? saved : preview.entryId,
        );
        expect(await h.db.trackById(canonical), isNull);
        final row = (await h.db.trackById(saved))!;
        expect(row.title, 'Café');
        expect(row.courseId, preview.entryId);
        expect((await h.db.positionOf(saved))?.positionMs, 42000);
        expect(await h.db.metaValue(aliasKey), saved);
      },
    );

    test(
      'a stale $kind preview cannot overwrite a newly reserved ID',
      () async {
        h.web.routes[feedUrl] = xmlResponse(
          '<rss><channel><title>Changed</title><item><title>Different</title>'
          '<guid>caf�</guid><enclosure type="audio/mpeg" url="$media"/>'
          '</item><item><guid>extra</guid><enclosure type="audio/mpeg" '
          'url="https://cdn.example.org/2.mp3"/></item></channel></rss>',
        );
        final preview = await h.service.resolve(feedUrl);
        await commitAlias();
        final course = await h.db.courseById(preview.entryId);

        await expectLater(
          h.service.add(
            preview,
            ImportChoice(
              kind: kind,
              group: LibraryGroup.practice,
              episodeId: 'caf�',
            ),
          ),
          throwsA(isA<FeedFormatException>()),
        );

        expect(await h.db.courseById(preview.entryId), course);
        expect(await h.db.trackById(libEpisodeId(feedUrl, 'extra')), isNull);
        expect((await h.db.trackById(saved))?.guid, 'café');
        expect((await h.db.positionOf(saved))?.positionMs, 42000);
        expect(await h.db.metaValue(aliasKey), saved);
      },
    );
  }

  for (final (url, oldUrl, guid, oldGuid, tag) in [
    (
      'https://cdn.example.org/cafe.mp3',
      'https://cdn.example.org/cafe.mp3',
      'café-1',
      'caf�-1',
      '<guid>café-1</guid>',
    ),
    (
      'https://cdn.example.org/café.mp3',
      'https://cdn.example.org/caf�.mp3',
      'café-1',
      'caf�-1',
      '<guid>café-1</guid>',
    ),
    (
      'https://cdn.example.org/café.mp3',
      'https://cdn.example.org/caf�.mp3',
      'https://cdn.example.org/café.mp3',
      'https://cdn.example.org/caf�.mp3',
      '',
    ),
  ]) {
    test(
      'confirmed match keeps a legacy ID and fixes text across a UTF-8 switch for $guid at $url',
      () async {
        final course = (await h.store.entries()).single.sourceId;
        final id = await h.lib.storeEpisode(
          ParsedEpisode(
            guid: oldGuid,
            title: 'caf�',
            audioUrl: oldUrl,
            ordinal: 3,
          ),
          feedUrl: feedUrl,
          courseId: course,
        );
        final xml =
            '<?xml version="1.0" encoding="ISO-8859-1"?>'
            '<rss><channel><title>Sits</title><item><title>Café</title>'
            '$tag<enclosure type="audio/mpeg" url="$url"/>'
            '</item></channel></rss>';
        final before = await h.db.trackById(id);
        for (final round in [0, 1, 2]) {
          final response = round == 2
              ? xmlResponse(xml.replaceFirst('ISO-8859-1', 'UTF-8'))
              : http.Response.bytes(
                  latin1.encode(xml),
                  200,
                  headers: {'content-type': 'application/rss+xml'},
                );
          respond = (_) => response;
          final report = await refresher.refreshAll(force: true);
          expect(report.failed, 0);
          expect(report.newEpisodes, 0);
          h.web.routes[feedUrl] = response;
          if (round == 0) {
            // A single enclosure match can also be a replacement talk reusing
            // the old URL. Keep the row intact until the user confirms it.
            expect(report.deferredEpisodes, 1);
            expect(await h.db.trackById(id), before);
            final view = await h.service.resolve(feedUrl);
            expect(view.episodeChecks.single.saved.id, id);
            expect(view.episodeChecks.single.candidates.single.id, guid);
            final result = await h.service.add(
              view,
              ImportChoice(
                kind: LibraryKind.course,
                group: LibraryGroup.practice,
                episodeMatches: {id: guid},
              ),
            );
            expect(result.matchedEpisodes, 1);
            expect(result.deferredEpisodes, 0);
          } else {
            expect(report.deferredEpisodes, 0);
          }
          final rows = await h.db.tracksOfCourse(course);
          expect(rows, hasLength(4));
          final row = rows.singleWhere((r) => r.audioUrl == url);
          expect(row.id, id);
          expect(row.title, 'Café');
          expect(row.guid, guid);
          expect(row.ordinal, 3);
          final preview = await h.service.resolve(feedUrl);
          expect(ImportService.selectedId(preview, LibraryKind.single), id);
        }
      },
    );
  }

  test(
    'a mixed XML reference and literal byte survive a UTF-8 switch',
    () async {
      const xml =
          '<rss><channel><title>Sits</title><item>'
          '<guid>&#233;-café</guid><enclosure type="audio/mpeg" url="$media"/>'
          '</item></channel></rss>';
      final old = parseFeed(
        utf8.decode(latin1.encode(xml), allowMalformed: true),
      ).episodes.single;
      expect(old.guid, 'é-caf�');
      final id = await h.lib.storeEpisode(old, feedUrl: feedUrl);
      final savedRow = await h.db.trackById(id);
      respond = (_) => xmlResponse(xml.replaceFirst('&#233;', 'é'));
      final report = await refresher.refreshAll(force: true);
      expect(
        (report.failed, report.newEpisodes, report.deferredEpisodes),
        (0, 0, 1),
      );
      expect(await h.db.trackById(libEpisodeId(feedUrl, 'é-café')), isNull);
      expect(await h.db.trackById(id), savedRow);
    },
  );

  for (final legacy in [false, true]) {
    test(
      'a new UTF-8 GUID beside its Latin-1 projection (legacy: $legacy)',
      () async {
        const first = 'cafÃ©';
        final firstId = libEpisodeId(feedUrl, first);
        final course = libCourseIdFor(feedUrl);
        const second =
            '<item><guid>café</guid><title>Second</title>'
            '<enclosure type="audio/mpeg" url="https://cdn.example.org/2.mp3"/></item>';
        http.Response response(int revision) => xmlResponse(
          '<rss><channel><title>Sits</title>'
          '${revision == 1 ? '' : second}'
          '<item><guid>$first</guid><title>First $revision</title>'
          '<enclosure type="audio/mpeg" url="$media?v=$revision"/></item>'
          '</channel></rss>',
        );
        if (legacy) {
          // A prior decoder could have produced this row for café.
          await h.lib.storeEpisode(
            ParsedEpisode(
              guid: first,
              title: 'Legacy',
              audioUrl: media,
              ordinal: 3,
            ),
            feedUrl: feedUrl,
            courseId: course,
          );
        } else {
          respond = (_) => response(1);
          expect((await refresher.refreshAll(force: true)).newEpisodes, 1);
        }
        await h.db.savePosition(firstId, 42000, 900000);
        final old = await h.db.trackById(firstId);
        h.web.routes[feedUrl] = response(2);
        respond = (_) => response(2);
        final preview = await h.service.resolve(feedUrl);
        final report = await refresher.refreshAll(force: true);
        expect(report.failed, 0);
        expect((await h.db.positionOf(firstId))?.positionMs, 42000);
        expect(await h.db.positionOf(canonical), isNull);
        expect((await episodeAliases(h.db, feedUrl)).byId, isEmpty);
        if (legacy) {
          expect(preview.episodeChecks.single.blocked, contains('café'));
          expect(report.newEpisodes, 0);
          expect(await h.db.trackById(firstId), old);
          expect(await h.db.trackById(canonical), isNull);
        } else {
          expect(preview.episodeChecks, isEmpty);
          expect((report.newEpisodes, report.deferredEpisodes), (1, 0));
          expect((await h.db.trackById(firstId))?.title, 'First 2');
          expect((await h.db.trackById(canonical))?.title, 'Second');
          await h.lib.remove(course);
          expect(
            await h.db.metaValue(LibraryDatabase.decodedEpisodeKey(firstId)),
            isNull,
          );
        }
      },
    );
  }

  test(
    'two exact UTF-8 IDs refresh independently despite a Latin-1 projection',
    () async {
      const guids = ['café', 'cafÃ©'];
      var revision = 1;
      respond = (_) => xmlResponse(
        '<rss><channel><title>Sits</title>'
        '${guids.map((guid) => '<item><guid>$guid</guid><title>$guid $revision</title>'
            '<enclosure type="audio/mpeg" url="$media?v=$revision"/></item>').join()}'
        '</channel></rss>',
      );
      expect((await refresher.refreshAll(force: true)).newEpisodes, 2);
      for (final (i, guid) in guids.indexed) {
        await h.db.savePosition(libEpisodeId(feedUrl, guid), 42000 + i, 900000);
      }
      revision++;
      final report = await refresher.refreshAll(force: true);
      expect(
        (report.failed, report.newEpisodes, report.deferredEpisodes),
        (0, 0, 0),
      );
      for (final (i, guid) in guids.indexed) {
        final id = libEpisodeId(feedUrl, guid);
        expect((await h.db.trackById(id))?.title, '$guid 2');
        expect((await h.db.positionOf(id))?.positionMs, 42000 + i);
      }
    },
  );

  test('a new Latin-1 episode starts with its correct ID', () async {
    const text =
        '<?xml version="1.0" encoding="ISO-8859-1"?>'
        '<rss><channel><title>Sits</title><item><title>Café</title>'
        '<guid>café-1</guid><enclosure type="audio/mpeg" url="https://cdn.example.org/new.mp3"/>'
        '</item></channel></rss>';
    respond = (_) => http.Response.bytes(
      latin1.encode(text),
      200,
      headers: {'content-type': 'application/rss+xml'},
    );
    expect((await refresher.refreshAll(force: true)).newEpisodes, 1);
    expect(
      (await h.db.trackById(libEpisodeId(feedUrl, 'café-1')))?.title,
      'Café',
    );
    expect(await h.db.trackById(libEpisodeId(feedUrl, 'caf�-1')), isNull);
  });

  test('a conditional request, and a 304 changes nothing', () async {
    respond = (_) => http.Response('', 304, headers: {'etag': '"v1"'});
    now = DateTime.utc(2026, 10, 18, 9); // a day later: due
    final report = await refresher.refreshAll();

    expect(report.checked, 1);
    expect(report.newEpisodes, 0);
    expect(web.requests.single.headers['If-None-Match'], '"v1"');
    expect(await h.db.allTracks(), hasLength(3));
    final course = (await h.db.courseById(
      (await h.store.entries()).single.sourceId,
    ))!;
    expect(course.lastCheckedAt!.toUtc(), DateTime.utc(2026, 10, 18, 9));
  });

  test('a response after removal cannot recreate the feed', () async {
    final id = (await h.store.entries()).single.sourceId;
    final client = MockClient((request) async {
      await h.lib.remove(id);
      return xmlResponse(withExtraEpisode());
    });
    addTearDown(client.close);
    final refresh = FeedRefresher(
      db: h.db,
      lib: h.lib,
      library: h.store,
      http: ImportHttp(client: client),
    );

    final report = await refresh.refreshAll(force: true);

    expect(report.checked, 1);
    expect(report.failed, 0);
    expect(report.newEpisodes, 0);
    expect(await h.store.contains(id), isFalse);
    expect(await h.db.courseById(id), isNull);
    expect(await h.db.allTracks(), isEmpty);
  });

  test('new episodes are added and the library entry follows', () async {
    respond = (_) => xmlResponse(withExtraEpisode(), headers: {'etag': '"v2"'});
    now = DateTime.utc(2026, 10, 18, 9);
    final report = await refresher.refreshAll();

    expect(report.newEpisodes, 1);
    final entry = (await h.store.entries()).single;
    expect(entry.itemCount, 4);
    final pack = await h.lib.pack(entry.sourceId);
    expect(
      pack.items.map((i) => i.title).last,
      'Fourth sit: walking',
      reason: 'oldest first, so newest last',
    );
    expect((await h.db.courseById(entry.sourceId))!.etag, '"v2"');
  });

  test(
    'a renamed feed updates the library entry, a user rename is kept',
    () async {
      final id = (await h.store.entries()).single.sourceId;
      await h.store.setTitle(id, 'My name');
      respond = (_) => xmlResponse(
        libraryFixture('rss_podcast.xml').replaceFirst(
          '<title>Evening Sits</title>',
          '<title>Night Sits</title>',
        ),
      );
      now = DateTime.utc(2026, 10, 18, 9);
      final report = await refresher.refreshAll();

      expect(report.newEpisodes, 0, reason: 'metadata only');
      final entry = (await h.store.entries()).single;
      expect(entry.title, 'Night Sits');
      expect(entry.displayTitle, 'My name');
    },
  );

  test('a feed checked recently is left alone, unless forced', () async {
    now = DateTime.utc(2026, 10, 17, 9);
    expect((await refresher.refreshAll()).checked, 0);
    expect(web.requests, isEmpty);
    expect((await refresher.refreshAll(force: true)).checked, 1);
  });

  test(
    'a failure is remembered so a dead feed is not asked every launch',
    () async {
      respond = (_) => http.Response('oops', 500);
      now = DateTime.utc(2026, 10, 18, 9);
      final report = await refresher.refreshAll();
      expect(report.failed, 1);
      final id = (await h.store.entries()).single.sourceId;
      final course = (await h.db.courseById(id))!;
      expect(course.lastError, isNotNull);
      expect(course.lastCheckedAt!.toUtc(), DateTime.utc(2026, 10, 18, 9));
      expect(
        await h.db.allTracks(),
        hasLength(3),
        reason: 'what was there stays',
      );
      expect((await refresher.refreshAll()).checked, 0);
    },
  );

  test('feeds turned off, or no longer in the library, are skipped', () async {
    final id = (await h.store.entries()).single.sourceId;
    now = DateTime.utc(2026, 10, 18, 9);
    await h.lib.updateCourseSettings(id, autoRefresh: false);
    expect((await refresher.refreshAll()).checked, 0);
    await h.lib.updateCourseSettings(id, autoRefresh: true);
    await h.store.remove(id);
    expect((await refresher.refreshAll()).checked, 0);
  });
}
