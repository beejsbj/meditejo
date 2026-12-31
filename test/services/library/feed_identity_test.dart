import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:medito/services/library/feed_identity.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/feed_refresher.dart';
import 'package:medito/services/library/import_http.dart';
import 'package:medito/services/library/import_models.dart';
import 'package:medito/services/library/import_service.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/library/lib_source.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/utils/utils.dart' show audioFileName;

import '../../helpers/dharma_seed_fake_api.dart' show useSystemSqlite;

const url = 'https://example.invalid/series.xml';
const original = 'https://example.invalid/talk.mp3?v=1';
const rotated = 'https://example.invalid/talk.mp3?v=2';
const switched = 'https://example.invalid/talk.m4a';
final course = libCourseIdFor(url);
String id(String guid) => libEpisodeId(url, guid);
final saved = id('caf�');

String item(String guid, String title, String media) =>
    '<item><guid>$guid</guid><title>$title</title>'
    '<pubDate>Mon, 01 Jun 2026 08:00:00 -0400</pubDate>'
    '<itunes:duration>15:00</itunes:duration>'
    '<enclosure type="audio/mpeg" url="$media"/></item>';
String rss(String items) =>
    '<?xml version="1.0" encoding="ISO-8859-1"?>'
    '<rss xmlns:itunes="http://example.invalid"><channel>'
    '<title>Series</title>$items</channel></rss>';

void main() {
  late Directory dir;
  late LibraryDatabase db;
  late LibraryStore store;
  late LibSource source;
  late ImportHttp client;
  late ImportService service;
  late FeedRefresher refresh;
  late String body;
  List<int>? feedBytes;
  late LibTrackRow before;
  late PlaybackPositionRow position;
  late LibraryEntryRow entry;
  final external = <String>{};
  final responses = <int>[];
  var destination = url;
  var etag = '"v2"';
  final safe = item('plain', 'Other', 'https://example.invalid/other.mp3');
  final both =
      item('café', 'Seated', rotated) + item('cafè', 'Walking', original);

  void start() {
    db = LibraryDatabase(NativeDatabase(File('${dir.path}/library.sqlite')));
    store = LibraryStore(db);
    Future<bool> downloaded(String id, String url) =>
        File('${dir.path}/${audioFileName(id, id, url)}').exists();
    source = LibSource(
      db: db,
      library: store,
      hasEpisodeDownload: downloaded,
      downloadDirectory: () async => dir,
      episodeInUse: (id, url) async =>
          external.contains(id) || await downloaded(id, url),
    );
    client = ImportHttp(
      client: MockClient((request) async {
        expect(request.url.toString(), url);
        // Even a changed response can have a stale validator.
        final headers = {'content-type': 'application/rss+xml', 'etag': etag};
        if (request.headers['if-none-match'] == headers['etag']) {
          responses.add(304);
          return http.Response('', 304, headers: headers);
        }
        responses.add(200);
        return http.Response.bytes(
          feedBytes ?? latin1.encode(rss(body)),
          200,
          headers: headers,
          request: http.Request('GET', Uri.parse(destination)),
        );
      }),
    );
    service = ImportService(
      lib: source,
      library: store,
      http: client,
      storageDirectory: () async => dir,
      episodeInUse: (track, _) async => external.contains(track),
    );
    refresh = FeedRefresher(
      lib: source,
      library: store,
      db: db,
      http: client,
      minInterval: Duration.zero,
    );
  }

  Future<void> stop() async {
    client.close();
    source.dispose();
    await db.close();
  }

  setUp(() async {
    useSystemSqlite();
    external.clear();
    responses.clear();
    feedBytes = null;
    destination = url;
    etag = '"v2"';
    dir = await Directory.systemTemp.createTemp('feed_identity_');
    start();
    body = both + safe;
    // A real old decode loses the last GUID byte. The database has only
    // this surviving identity, even if other talks once collapsed into it.
    final legacy = utf8.decode(
      latin1.encode(rss(item('café', 'Seated', original))),
      allowMalformed: true,
    );
    await source.storeFeed(
      courseId: course,
      feedUrl: url,
      feed: parseFeed(legacy),
    );
    await store.add((await source.draftFor(course))!);
    await store.add((await source.draftFor(saved))!);
    await store.noteSessionContext(saved, course);
    await db.savePosition(saved, 42000, 900000, fileId: saved);
    before = (await db.trackById(saved))!;
    position = (await db.positionOf(saved))!;
    entry = (await db.entryById(saved))!;
    await File(
      '${dir.path}/${audioFileName(saved, saved, original)}',
    ).writeAsString('audio');
  });
  tearDown(() async {
    await stop();
    await dir.delete(recursive: true);
  });

  Future<ImportResult> add(ImportPreview view, [String? guid]) => service.add(
    view,
    ImportChoice(
      kind: LibraryKind.course,
      group: LibraryGroup.practice,
      episodeMatches: {saved: ?guid},
    ),
  );
  Future<void> intact({bool confirmed = false}) async {
    final row = (await db.trackById(saved))!;
    if (!confirmed) {
      expect(row, before);
      expect((await episodeAliases(db, url)).byId, isEmpty);
    }
    expect(await db.positionOf(saved), position);
    expect(await db.entryById(saved), entry);
    expect((await db.sessionContextOf(saved))?.courseId, course);
    final name = audioFileName(row.id, row.id, row.audioUrl);
    expect(await File('${dir.path}/$name').readAsString(), 'audio');
  }

  for (final (name, bodyCase) in [
    ('reused URL', item('cafè', 'Replacement', original)),
    ('rotated token', item('café', 'Seated', rotated)),
    ('colliding GUIDs', both),
  ]) {
    test('$name holds only ambiguous talks across refresh and skip', () async {
      body = bodyCase + safe;
      final first = await refresh.refreshAll();
      expect((first.failed, first.newEpisodes), (0, 1));
      expect(first.deferredEpisodes, bodyCase == both ? 2 : 1);
      expect(await db.trackById(id('café')), isNull);
      expect(await db.trackById(id('cafè')), isNull);
      await intact();
      body = body.replaceFirst('Other', 'Updated');
      final result = await add(await service.resolve(url));
      expect(result.deferredEpisodes, first.deferredEpisodes);
      expect((await db.trackById(id('plain')))?.title, 'Updated');
      await intact();
    });
  }

  test(
    'restart and 304 retain the hold; a fresh comparison resolves just one',
    () async {
      await refresh.refreshAll();
      await stop();
      start();
      final report = await refresh.refreshAll();
      expect(responses, [200, 304]);
      expect((report.newEpisodes, report.deferredEpisodes), (0, 2));
      await intact();
      final view = await service.previewCourse((await db.courseById(course))!);
      final check = view.episodeChecks.single;
      expect(check.saved.title, 'Seated');
      expect(check.saved.publishedAt, DateTime.utc(2026, 6, 1, 12));
      expect(check.saved.durationMs, 900000);
      expect(
        check.candidates.map((e) => e.title),
        unorderedEquals(['Seated', 'Walking']),
      );
      expect(check.blocked, isEmpty);
      final result = await add(view, 'café');
      expect((result.matchedEpisodes, result.deferredEpisodes), (1, 1));
      expect((await episodeAliases(db, url)).byId, {id('café'): saved});
      expect((await db.trackById(saved))?.audioUrl, rotated);
      expect(await db.trackById(id('cafè')), isNull);
      await intact(confirmed: true);
      body = item('café', 'Seated', switched) + safe;
      expect((await refresh.refreshAll(force: true)).failed, 0);
      expect((await db.trackById(saved))?.audioUrl, switched);
      final name = audioFileName(saved, saved, switched);
      final path = await previousEpisodeDownload(db, dir, name);
      expect(path, '${dir.path}/${audioFileName(saved, saved, rotated)}');
      expect(await File(path!).readAsBytes(), utf8.encode('audio'));
      expect(await db.positionOf(saved), position);
      expect(await db.entryById(saved), entry);
      expect((await db.sessionContextOf(saved))?.courseId, course);
      await File(path).delete();
      await stop();
      start();
      expect((await refresh.refreshAll()).failed, 0);
      expect(responses.last, 304);
      expect(await previousEpisodeDownload(db, dir, name), isNull);
      expect(await db.metaValue(LibraryDatabase.downloadKey(saved)), isNull);
      expect((await db.trackById(saved))?.audioUrl, switched);
      expect(await db.positionOf(saved), position);
    },
  );

  test(
    'a saved comparison follows only the reviewed redirect target',
    () async {
      const mirror = 'https://mirror.example.invalid/show/rss';
      destination = mirror;
      body = both.replaceFirst(rotated, 'seated.mp3') + safe;
      expect((await refresh.refreshAll(force: true)).deferredEpisodes, 2);
      final view = await service.previewCourse((await db.courseById(course))!);
      expect((view.entryId, view.feedUrl), (course, url));
      expect(view.episodeChecks.single.blocked, isEmpty);
      destination = 'https://elsewhere.example.invalid/show/rss';
      await expectLater(add(view, 'café'), throwsA(isA<EpisodeDeferred>()));
      await intact();
      destination = mirror;
      expect((await add(view, 'café')).matchedEpisodes, 1);
      expect((await db.courseById(course))?.feedUrl, url);
      expect(await db.courseById(libCourseIdFor(mirror)), isNull);
      expect(
        (await db.trackById(saved))?.audioUrl,
        'https://mirror.example.invalid/show/seated.mp3',
      );
      await intact(confirmed: true);
    },
  );

  test('a format switch can precede completion of the old download', () async {
    body = item('café', 'Seated', rotated);
    await add(await service.resolve(url), 'café');
    final mp3 = File('${dir.path}/${audioFileName(saved, saved, rotated)}');
    final m4a = audioFileName(saved, saved, switched);
    final partial = await mp3.rename('${mp3.path}.part');
    body = item('café', 'Updated', switched);
    expect((await refresh.refreshAll(force: true)).failed, 0);
    expect(await previousEpisodeDownload(db, dir, m4a), isNull);
    await partial.rename(mp3.path);
    await stop();
    start();
    final path = await previousEpisodeDownload(db, dir, m4a);
    expect(path, mp3.path);
    expect(await File(path!).readAsBytes(), utf8.encode('audio'));
    expect((await db.trackById(saved))?.audioUrl, switched);
    expect(await db.positionOf(saved), position);
  });

  Future<ImportResult> single(ImportPreview view, String guid) => service.add(
    view,
    ImportChoice(
      kind: LibraryKind.single,
      group: LibraryGroup.practice,
      episodeId: guid,
    ),
  );

  for (final removed in [null, LibraryKind.course, LibraryKind.single]) {
    final standalone = removed == LibraryKind.single;
    final context = removed == null ? 'track kept' : '${removed.name} removed';
    for (final viaOldName in [false, true]) {
      test(
        'remove both completed formats via old name = $viaOldName ($context)',
        () async {
          body = item('café', 'Seated', rotated);
          await add(await service.resolve(url), 'café');
          if (standalone) {
            await source.remove(course);
            await single(await service.resolve(url), 'café');
          }
          final updated = removed == null ? switched : '$switched#t=30';
          final mp3 = audioFileName(saved, saved, rotated);
          final m4a = audioFileName(saved, saved, updated);
          final old = File('${dir.path}/$mp3');
          final current = File('${dir.path}/$m4a');
          final partial = await old.rename('${old.path}.part');
          body = item('café', 'Updated', updated);
          if (standalone) {
            await single(await service.resolve(url), 'café');
          } else {
            expect((await refresh.refreshAll(force: true)).failed, 0);
          }
          expect(await previousEpisodeDownload(db, dir, m4a), isNull);
          await current.writeAsBytes([1, 2, 3]);
          await partial.rename(old.path);
          final otherId = id('other');
          final other = audioFileName(otherId, otherId, updated);
          final untouched = [
            File('${dir.path}/$saved-$saved.wav'),
            if (removed != null) File('${dir.path}/$saved-$saved.m4a'),
            File('${dir.path}/$other'),
            File('${old.path}.part'),
            File('${current.path}.part'),
          ];
          for (final file in untouched) {
            await file.writeAsBytes([4, 5]);
          }
          if (removed != null) {
            await source.remove(standalone ? saved : course);
            await stop();
            start();
            expect(await db.trackById(saved), isNull);
          }
          expect(await previousEpisodeDownload(db, dir, m4a), old.path);
          expect(await old.readAsString(), 'audio');
          expect(await current.readAsBytes(), [1, 2, 3]);
          await deleteEpisodeDownloads(db, dir, viaOldName ? mp3 : m4a);
          expect(
            await db.metaValue(LibraryDatabase.downloadKey(saved)),
            isNull,
          );
          await stop();
          start();
          expect(await old.exists(), isFalse);
          expect(await current.exists(), isFalse);
          for (final file in untouched) {
            expect(await file.readAsBytes(), [4, 5]);
          }
          expect(await previousEpisodeDownload(db, dir, m4a), isNull);
          expect((await episodeAliases(db, url)).byId, {id('café'): saved});
          if (removed == null) {
            expect((await db.trackById(saved))?.audioUrl, switched);
            expect(await db.positionOf(saved), position);
          }
        },
      );
    }
  }

  test(
    'removing a Single keeps the old transfer until Downloads removes it',
    () async {
      body = item('café', 'Seated', rotated);
      await add(await service.resolve(url), 'café');
      await source.remove(course);
      await single(await service.resolve(url), 'café');
      final old = File('${dir.path}/${audioFileName(saved, saved, rotated)}');
      final partial = await old.rename('${old.path}.part');
      body = item('café', 'Updated', switched);
      await single(await service.resolve(url), 'café');
      await source.remove(saved);
      await partial.rename(old.path);
      await stop();
      start();
      final current = audioFileName(saved, saved, switched);
      expect(await File('${dir.path}/$current').exists(), isFalse);
      final path = await previousEpisodeDownload(db, dir, current);
      expect(path, old.path);
      expect(await File(path!).readAsString(), 'audio');
      await deleteEpisodeDownloads(db, dir, current);
      expect(await old.exists(), isFalse);
      expect(await db.metaValue(LibraryDatabase.downloadKey(saved)), isNull);
    },
  );

  test('removal drops speculative filenames without following links', () async {
    body = item('café', 'Seated', rotated);
    await add(await service.resolve(url), 'café');
    final old = File('${dir.path}/${audioFileName(saved, saved, rotated)}');
    final other = await old.rename('${dir.path}/other.mp3');
    body = item('café', 'Updated', switched);
    await refresh.refreshAll(force: true);
    final key = LibraryDatabase.downloadKey(saved);
    expect(await db.metaValue(key), audioFileName(saved, saved, rotated));
    final link = await Link(old.path).create(other.path);
    await source.remove(course);
    expect(await db.metaValue(key), isNull);
    await deleteEpisodeDownloads(db, dir, audioFileName(saved, saved, rotated));
    expect(await link.exists(), isTrue);
    expect(await other.readAsString(), 'audio');
  });

  for (final (tail, suffix) in [
    ('mp3#t=30', 'mp3#t=30'),
    ('mp3;v=1', 'mp3;v=1'),
    ('mp3%20voice', 'mp3 voice'),
    ('mp3#t=30.5,60', '5,60'),
  ]) {
    test('removal uses the exact downloaded enclosure suffix $tail', () async {
      final media = 'https://example.invalid/talk.$tail';
      body = item('clip', 'Clip', media) + safe;
      await add(await service.resolve(url));
      final clip = id('clip');
      final row = (await db.trackById(clip))!;
      expect(row.audioUrl, media);
      final name = audioFileName(clip, clip, row.audioUrl);
      expect(name, '$clip-$clip.$suffix');
      final file = await File('${dir.path}/$name').writeAsBytes([1, 2]);
      final partial = await File('${file.path}.part').writeAsBytes([3]);
      final other = await File('${dir.path}/$clip-$clip.mp3').writeAsBytes([4]);
      for (final invalid in [
        '$name.part',
        '$name\n$name',
        '$name\x00',
        '$name\r',
        '$name/other',
        '$name\\other',
        '$clip-$saved.mp3#t=30',
      ]) {
        expect(episodeFileId(invalid), isNull);
      }
      await deleteEpisodeDownloads(db, dir, name);
      await stop();
      start();
      expect(await file.exists(), isFalse);
      expect(await partial.readAsBytes(), [3]);
      expect(await other.readAsBytes(), [4]);
      expect(await db.trackById(clip), row);
      await intact();
    });
  }

  const third = 'https://example.invalid/talk.ogg';
  for (final via in [rotated, switched, third]) {
    test(
      'a late MP3 survives two format switches until deletion via $via',
      () async {
        body = item('café', 'Seated', rotated);
        await add(await service.resolve(url), 'café');
        String name(String url) => audioFileName(saved, saved, url);
        File file(String url) => File('${dir.path}/${name(url)}');
        final old = file(rotated);
        final partial = await old.rename('${old.path}.part');
        body = item('café', 'Updated', switched);
        expect((await refresh.refreshAll(force: true)).failed, 0);
        await file(switched).writeAsBytes([1, 2]);
        body = item('café', 'Latest', third);
        expect((await refresh.refreshAll(force: true)).failed, 0);
        await partial.rename(old.path);
        await stop();
        start();
        expect(
          await previousEpisodeDownload(db, dir, name(third)),
          file(switched).path,
        );
        await file(third).writeAsBytes([3]);
        final unrelated = await File(
          '${dir.path}/$saved-$saved.wav',
        ).writeAsBytes([4]);
        final pending = await File('${old.path}.part').writeAsBytes([5]);
        await deleteEpisodeDownloads(db, dir, name(via));
        expect(await old.exists(), isFalse);
        expect(await file(switched).exists(), isFalse);
        expect(await file(third).exists(), isFalse);
        expect(await db.metaValue(LibraryDatabase.downloadKey(saved)), isNull);
        expect(await unrelated.readAsBytes(), [4]);
        expect(await pending.readAsBytes(), [5]);
        expect(await db.positionOf(saved), position);
        expect((await episodeAliases(db, url)).byId, {id('café'): saved});
      },
    );
  }

  test(
    'a second pending format does not retain a missing first transfer',
    () async {
      body = item('café', 'Seated', rotated);
      await add(await service.resolve(url), 'café');
      final old = File('${dir.path}/${audioFileName(saved, saved, rotated)}');
      await old.delete();
      body = item('café', 'Updated', switched);
      await refresh.refreshAll(force: true);
      final name = audioFileName(saved, saved, switched);
      final pending = await File('${dir.path}/$name.part').writeAsBytes([3]);
      body = item('café', 'Latest', third);
      await refresh.refreshAll(force: true);
      final completed = await pending.rename('${dir.path}/$name');
      await old.writeAsBytes([9]);
      final current = audioFileName(saved, saved, third);
      expect(await previousEpisodeDownload(db, dir, current), completed.path);
      await deleteEpisodeDownloads(db, dir, current);
      expect(await completed.exists(), isFalse);
      expect(await old.readAsBytes(), [9]);
    },
  );

  test('the local filename follows only the confirmed file', () async {
    body = item('café', 'Seated', rotated);
    await add(await service.resolve(url), 'café');
    final key = LibraryDatabase.downloadKey(saved);
    final mp3 = audioFileName(saved, saved, rotated);
    final m4a = audioFileName(saved, saved, switched);
    body = item('café', 'Updated', switched);
    await refresh.refreshAll(force: true);
    expect(await db.metaValue(key), mp3);
    final other = audioFileName(id('other'), id('other'), rotated);
    await File('${dir.path}/$other').writeAsBytes([9, 8]);
    for (final invalid in ['../$mp3', '$saved-$saved.else/../$mp3', other]) {
      await db.setMeta(key, invalid);
      expect(await previousEpisodeDownload(db, dir, m4a), isNull);
      await deleteEpisodeDownloads(db, dir, m4a);
      expect(await db.metaValue(key), isNull);
      expect(await File('${dir.path}/$other').readAsBytes(), [9, 8]);
      expect(await File('${dir.path}/$mp3').readAsString(), 'audio');
    }
    await File('${dir.path}/$mp3').delete();
    await File('${dir.path}/$m4a').writeAsBytes([1, 2, 3]);
    body = item('café', 'Back', rotated);
    await refresh.refreshAll(force: true);
    final path = await previousEpisodeDownload(db, dir, mp3);
    expect(await File(path!).readAsBytes(), [1, 2, 3]);
    await db.clearSessionContextOfTrack(saved);
    final replacement = item('café', 'Different', switched);
    body += replacement + safe;
    expect((await refresh.refreshAll(force: true)).deferredEpisodes, 1);
    await source.remove(course);
    await stop();
    start();
    expect(await db.metaValue(key), m4a);
    expect(await previousEpisodeDownload(db, dir, mp3), path);
    body = replacement + safe;
    expect((await add(await service.resolve(url))).deferredEpisodes, 1);
    expect(await db.trackById(saved), isNull);
    expect(await File(path).readAsBytes(), [1, 2, 3]);
    await deleteEpisodeDownloads(db, dir, mp3);
    expect(await db.metaValue(key), isNull);
    expect(await File(path).exists(), isFalse);
    expect(await File('${dir.path}/$other').readAsBytes(), [9, 8]);
  });

  test(
    'a corrected new GUID can refresh after duplicate entries and a 304',
    () async {
      final single = item('new', 'Talk', rotated);
      body = single + safe;
      final stale = await service.resolve(url);
      body = single + item('new', 'Different', original) + safe;
      var report = await refresh.refreshAll(force: true);
      expect(
        (report.failed, report.newEpisodes, report.deferredEpisodes),
        (0, 1, 1),
      );
      for (final kind in [LibraryKind.single, LibraryKind.course]) {
        await expectLater(
          service.add(
            stale,
            ImportChoice(
              kind: kind,
              group: LibraryGroup.practice,
              episodeId: 'new',
            ),
          ),
          throwsA(isA<EpisodeDeferred>()),
        );
      }
      expect(await db.trackById(id('new')), isNull);
      await stop();
      start();
      report = await refresh.refreshAll();
      expect(responses.last, 304);
      expect(report.deferredEpisodes, 1);
      body = single + safe;
      report = await refresh.refreshAll(force: true);
      expect(
        (report.failed, report.newEpisodes, report.deferredEpisodes),
        (0, 1, 0),
      );
      expect((await db.trackById(id('new')))?.title, 'Talk');
      expect((await refresh.refreshAll()).deferredEpisodes, 0);
      expect((await refresh.refreshAll(force: true)).newEpisodes, 0);
      await intact();
    },
  );

  for (final kind in [LibraryKind.single, LibraryKind.course]) {
    test('a $kind preview can only retry the duplicate it saw', () async {
      final first = item('new', 'First', original);
      final second = item('new', 'Second', switched);
      body = first + second + safe;
      expect((await refresh.refreshAll(force: true)).deferredEpisodes, 1);
      body = first + safe;
      final stale = await service.resolve(url);
      expect(stale.deferredEpisodes, 0);
      etag = '"v3"';
      body = second + item('new', 'Third', rotated) + safe;
      expect((await refresh.refreshAll()).deferredEpisodes, 1);
      final choice = ImportChoice(
        kind: kind,
        group: LibraryGroup.practice,
        episodeId: 'new',
      );
      await expectLater(
        service.add(stale, choice),
        throwsA(isA<EpisodeDeferred>()),
      );
      expect(await db.trackById(id('new')), isNull);
      expect((await refresh.refreshAll()).deferredEpisodes, 1);
      expect(responses.last, 304);
      body = second + safe;
      await service.add(await service.resolve(url), choice);
      expect((await db.trackById(id('new')))?.audioUrl, switched);
      expect((await PendingEpisodes.read(db, course)).count, 0);
    });
  }

  test('a trimmed feed keeps duplicate evidence for a saved episode', () async {
    body = item('key', 'Original', original) + safe;
    await refresh.refreshAll(force: true);
    final row = (await db.trackById(id('key')))!;
    final other = item('key', 'Different', switched);
    body += other;
    expect((await refresh.refreshAll(force: true)).deferredEpisodes, 1);
    await db.savePosition(row.id, 24000, 900000);
    body = safe;
    final trimmed = await refresh.refreshAll(force: true);
    await stop();
    start();
    body = other + safe.replaceFirst('Other', 'Updated');
    final report = await refresh.refreshAll(force: true);
    expect(await db.trackById(row.id), row);
    expect((await db.positionOf(row.id))?.positionMs, 24000);
    expect((await db.trackById(id('plain')))?.title, 'Updated');
    expect((trimmed.deferredEpisodes, report.deferredEpisodes), (1, 1));
  });

  test(
    'saving another Single keeps a conflict on a standalone episode',
    () async {
      await source.remove(course);
      body = item('key', 'Original', original);
      await single(await service.resolve(url), 'key');
      final row = (await db.trackById(id('key')))!;
      await db.savePosition(row.id, 24000, 900000);
      final other = item('key', 'Different', switched);
      body += other + safe;
      final view = await service.resolve(url);
      expect(view.deferredEpisodes, 1);
      await single(view, 'plain');
      expect(await db.courseById(course), isNull);
      await stop();
      start();
      body = other + safe.replaceFirst('Other', 'Revised');
      final fresh = await service.resolve(url);
      await expectLater(single(fresh, 'key'), throwsA(isA<EpisodeDeferred>()));
      expect((await add(fresh)).deferredEpisodes, 1);
      expect(await db.trackById(row.id), row);
      expect((await db.positionOf(row.id))?.positionMs, 24000);
      expect((await db.trackById(id('plain')))?.title, 'Revised');
    },
  );

  test(
    'a Single resolves only its own hold and keeps course validators',
    () async {
      final one = item('one', 'First', original);
      final two = item('two', 'Second', rotated);
      final three = item('three', 'Third', switched);
      body = one + one + two + two + three + safe;
      expect((await refresh.refreshAll(force: true)).deferredEpisodes, 2);
      final prior = await db.courseById(course);
      await db.savePosition(id('three'), 3000, 900000);
      etag = '"v3"';
      body = one + two + three + item('three', 'Different', original) + safe;
      await single(await service.resolve(url), 'one');
      expect(await db.courseById(course), prior);
      final holds = await PendingEpisodes.read(db, course);
      expect(holds.blocks(id('one')), isFalse);
      expect(holds.blocks(id('two')), isTrue);
      expect(holds.blocks(id('three')), isTrue);
      etag = '"v2"';
      expect((await refresh.refreshAll()).deferredEpisodes, 2);
      expect(responses.last, 304);
      body = one + two + item('three', 'Different', original) + safe;
      expect((await refresh.refreshAll(force: true)).deferredEpisodes, 1);
      expect((await db.trackById(id('three')))?.title, 'Third');
    },
  );

  for (final owner in [
    'personal course',
    'pin or history',
    'download',
    'none',
  ]) {
    test('removal checks surviving references ($owner)', () async {
      final key = id('key');
      final other = item('key', 'Different', switched);
      body = item('key', 'Original', original);
      await refresh.refreshAll(force: true);
      body += other + safe;
      expect((await refresh.refreshAll(force: true)).deferredEpisodes, 1);
      // A reference can appear after the last feed update.
      if (owner == 'personal course') {
        await db
            .into(db.myCourseItems)
            .insert(
              MyCourseItemsCompanion.insert(
                courseId: 'mine',
                position: 0,
                itemId: Value(key),
                title: const Value('Original'),
              ),
            );
      } else if (owner == 'pin or history') {
        external.add(key);
      } else if (owner == 'download') {
        await File(
          '${dir.path}/${audioFileName(key, key, original)}',
        ).writeAsString('original audio');
      }
      await source.remove(course);
      await stop();
      start();
      expect(await db.trackById(key), isNull);
      body = other + safe;
      final view = await service.resolve(url);
      if (owner != 'none') {
        await expectLater(single(view, 'key'), throwsA(isA<EpisodeDeferred>()));
      }
      final result = await add(view);
      expect(result.deferredEpisodes, owner == 'none' ? 0 : 1);
      expect(
        (await db.trackById(key))?.audioUrl,
        owner == 'none' ? switched : null,
      );
      expect((await db.trackById(id('plain')))?.title, 'Other');
      if (owner == 'personal course') {
        final reference = await db.select(db.myCourseItems).getSingle();
        expect((reference.itemId, reference.title), (key, 'Original'));
      }
    });
  }

  String utfXml(String items) => rss(items).replaceFirst('ISO-8859-1', 'UTF-8');

  test(
    'a literal UTF-8 replacement character can refresh its own new ID',
    () async {
      const literal = 'ordinary-�';
      final key = LibraryDatabase.decodedEpisodeKey(id(literal));
      feedBytes = utf8.encode(utfXml(item(literal, 'First', original) + safe));
      expect((await refresh.refreshAll(force: true)).newEpisodes, 2);
      await stop();
      start();
      feedBytes = utf8.encode(utfXml(item(literal, 'Updated', rotated) + safe));
      final report = await refresh.refreshAll(force: true);
      expect(responses, [200, 200]);
      final row = (await db.trackById(id(literal)))!;
      expect(
        (report.deferredEpisodes, row.title, row.audioUrl),
        (0, 'Updated', rotated),
      );
      expect(await db.metaValue(key), '1');
      feedBytes = utf8.encode(
        utfXml(item('ordinary-&#65533;', 'Third', switched) + safe),
      );
      expect((await refresh.refreshAll(force: true)).deferredEpisodes, 0);
      expect((await db.trackById(row.id))?.title, 'Third');
      await intact();
    },
  );

  test(
    'a lost byte cannot earn a literal replacement marker on reimport',
    () async {
      final damaged = id('ordinary-�');
      // The GUID ends in one invalid UTF-8 byte, despite a valid replacement
      // character elsewhere in the same response.
      final xml = utfXml(item('ordinary-!', 'First �', original) + safe);
      final bytes = utf8.encode(xml);
      bytes[bytes.indexOf('!'.codeUnitAt(0))] = 0xff;
      feedBytes = bytes;
      expect((await refresh.refreshAll(force: true)).newEpisodes, 2);
      final prior = await db.trackById(damaged);
      expect(prior, isNotNull);
      feedBytes = utf8.encode(
        utfXml(
          item('ordinary-�', 'Updated', rotated) +
              item('caf�', 'Legacy', switched) +
              safe,
        ),
      );
      expect((await refresh.refreshAll(force: true)).deferredEpisodes, 2);
      for (final track in [damaged, saved]) {
        expect(
          await db.metaValue(LibraryDatabase.decodedEpisodeKey(track)),
          isNull,
        );
      }
      expect(await db.trackById(damaged), prior);
      await intact();
    },
  );

  test('a numeric replacement reference can refresh its own new ID', () async {
    const guid = 'ordinary-&#65533;';
    body = item(guid, 'First', original) + safe;
    expect((await refresh.refreshAll(force: true)).newEpisodes, 2);
    body = item(guid, 'Updated', rotated) + safe;
    expect((await refresh.refreshAll(force: true)).deferredEpisodes, 0);
    expect((await service.resolve(url)).episodeChecks, isEmpty);
    final row = (await db.trackById(id('ordinary-�')))!;
    expect((row.title, row.audioUrl), ('Updated', rotated));
  });

  test('a new exact Latin-1 pair can coexist after decoding', () async {
    const first = 'pair-café';
    const second = 'pair-cafÃ©';
    body = item(first, 'First', original) + safe;
    expect((await refresh.refreshAll(force: true)).newEpisodes, 2);
    await db.savePosition(id(first), 1234, 900000);
    body =
        item(first, 'Revised', rotated) +
        item(second, 'Separate', switched) +
        safe;
    final report = await refresh.refreshAll(force: true);
    expect(
      (report.failed, report.newEpisodes, report.deferredEpisodes),
      (0, 1, 0),
    );
    expect((await service.resolve(url)).episodeChecks, isEmpty);
    expect((await db.trackById(id(first)))?.audioUrl, rotated);
    expect((await db.trackById(id(second)))?.audioUrl, switched);
    expect((await db.positionOf(id(first)))?.positionMs, 1234);
    expect(await db.positionOf(id(second)), isNull);
    await intact();
  });

  test(
    'duplicate exact GUIDs cannot overwrite an independent saved talk',
    () async {
      body = item('fixed', 'Single talk', original);
      await refresh.refreshAll(force: true);
      final old = await db.trackById(id('fixed'));
      expect(old, isNotNull);
      body = item('fixed', 'Different talk', rotated) + body + safe;
      final report = await refresh.refreshAll(force: true);
      expect(await db.trackById(id('fixed')), old);
      expect(report.newEpisodes, 1);
      expect(report.deferredEpisodes, 1);
      body = item('fixed', 'Revised', rotated) + safe;
      final repaired = await refresh.refreshAll(force: true);
      expect(
        (repaired.failed, repaired.newEpisodes, repaired.deferredEpisodes),
        (0, 0, 0),
      );
      final row = (await db.trackById(id('fixed')))!;
      expect((row.title, row.audioUrl), ('Revised', rotated));
    },
  );

  test('a repaired duplicate cannot inherit saved progress', () async {
    body = item('fixed', 'Single talk', original);
    await refresh.refreshAll(force: true);
    final old = await db.trackById(id('fixed'));
    await db.savePosition(id('fixed'), 1234, 900000);
    final replacement = item('fixed', 'Different talk', rotated);
    body += replacement + safe;
    expect((await refresh.refreshAll(force: true)).deferredEpisodes, 1);
    body = replacement + safe;
    expect((await refresh.refreshAll(force: true)).deferredEpisodes, 1);
    expect(await db.trackById(id('fixed')), old);
    expect((await db.positionOf(id('fixed')))?.positionMs, 1234);
  });

  for (final conflict in ['duplicate feed GUID', 'recreated canonical row']) {
    test(
      'a $conflict holds a confirmed match but allows other episodes',
      () async {
        body = item('café', 'Seated', rotated);
        await add(await service.resolve(url), 'café');
        final matched = await db.trackById(saved);
        final canonical = id('café');
        if (conflict == 'duplicate feed GUID') {
          body = item('café', 'Walking', original) + body;
        } else {
          await db.upsertTrack(
            LibTracksCompanion.insert(
              id: canonical,
              guid: const Value('café'),
              courseId: Value(course),
              title: 'Separate',
              audioUrl: original,
              ordinal: const Value(9),
              createdAt: DateTime.utc(2026),
            ),
          );
          await db.savePosition(canonical, 1234, 900000);
        }
        final separate = await db.trackById(canonical);
        final resume = await db.positionOf(canonical);
        body += safe;
        final view = await service.resolve(url);
        expect(view.deferredEpisodes, 1);
        await expectLater(
          service.add(
            view,
            const ImportChoice(
              kind: LibraryKind.single,
              group: LibraryGroup.practice,
              episodeId: 'café',
            ),
          ),
          throwsA(isA<EpisodeDeferred>()),
        );
        final report = await refresh.refreshAll(force: true);
        expect(
          (report.failed, report.newEpisodes, report.deferredEpisodes),
          (0, 1, 1),
        );
        expect(await db.trackById(saved), matched);
        expect(await db.trackById(canonical), separate);
        expect(await db.positionOf(canonical), resume);
        await intact(confirmed: true);
      },
    );
  }

  test(
    'a confirmed episode follows format changes without a download',
    () async {
      body = item('café', 'Seated', rotated);
      await add(await service.resolve(url), 'café');
      await File(
        '${dir.path}/${audioFileName(saved, saved, rotated)}',
      ).delete();
      body = item('café', 'Updated', switched);
      expect((await refresh.refreshAll(force: true)).failed, 0);
      expect((await db.trackById(saved))?.audioUrl, switched);
      expect(await db.positionOf(saved), position);
    },
  );

  test('a literal return of a reserved GUID holds only that item', () async {
    body = item('café', 'Seated', rotated);
    await add(await service.resolve(url), 'café');
    final matched = await db.trackById(saved);
    body = item('caf&#65533;', 'Different', original) + safe;
    final report = await refresh.refreshAll(force: true);
    expect(
      (report.failed, report.newEpisodes, report.deferredEpisodes),
      (0, 1, 1),
    );
    expect(await db.trackById(saved), matched);
    expect((await db.trackById(id('plain')))?.title, 'Other');
    await intact(confirmed: true);
  });

  test('stale or held Single cannot bypass the full-feed review', () async {
    final view = await service.resolve(url);
    await expectLater(
      service.add(
        view,
        const ImportChoice(
          kind: LibraryKind.single,
          group: LibraryGroup.practice,
          episodeId: 'café',
        ),
      ),
      throwsA(isA<EpisodeDeferred>()),
    );
    expect(await db.trackById(id('café')), isNull);
    await intact();
  });

  test('manual choice cannot override a newly committed reservation', () async {
    final view = await service.resolve(url);
    await db.setMeta('${episodeAliasPrefix(url)}${id("other")}', saved);
    await expectLater(add(view, 'café'), throwsA(isA<EpisodeDeferred>()));
    expect((await episodeAliases(db, url)).byId, {id('other'): saved});
    expect(await db.trackById(saved), before);
    expect(await db.positionOf(saved), position);
  });

  test(
    'trimmed feed retains pending IDs without inventing comparison details',
    () async {
      await refresh.refreshAll();
      body = safe;
      final view = await service.resolve(url);
      expect(view.episodeChecks, isEmpty);
      expect(view.deferredEpisodes, 2);
      await expectLater(add(view, 'café'), throwsA(isA<EpisodeDeferred>()));
      await intact();
    },
  );

  test('a generated saved label alone cannot establish identity', () async {
    await db.updateTrack(
      saved,
      const LibTracksCompanion(
        title: Value('Episode 1'),
        publishedAt: Value(''),
        durationMs: Value(0),
      ),
    );
    final view = await service.resolve(url);
    expect(view.episodeChecks.single.blocked, containsAll(['café', 'cafè']));
    await expectLater(add(view, 'café'), throwsA(isA<EpisodeDeferred>()));
    expect(await db.positionOf(saved), position);
    expect((await episodeAliases(db, url)).byId, isEmpty);
  });

  test(
    'missing or equal details and changed suffixes are comparison only',
    () async {
      for (final items in [
        '<item><guid>café</guid><enclosure type="audio/mpeg" '
            'url="$rotated"/></item>',
        item('café', 'Same', rotated) + item('cafè', 'Same', original),
        item('café', 'Seated', switched),
        item('café', 'One', original) + item('café', 'Two', rotated),
      ]) {
        body = items + safe;
        final view = await service.resolve(url);
        expect(view.episodeChecks.single.blocked, contains('café'));
        await expectLater(add(view, 'café'), throwsA(isA<EpisodeDeferred>()));
        await intact();
      }
    },
  );

  test(
    'a changed response, row, position, external reference or removal invalidates a choice',
    () async {
      final view = await service.resolve(url);
      Future<void> reject() =>
          expectLater(add(view, 'café'), throwsA(isA<EpisodeDeferred>()));
      body = both.replaceFirst(rotated, original) + safe;
      await reject();
      body = both + safe;
      external.add(id('café'));
      await reject();
      external.clear();
      await db.savePosition(id('café'), 999, 900000);
      await reject();
      await db.clearPosition(id('café'));
      await db.updateTrack(
        saved,
        const LibTracksCompanion(title: Value('Changed')),
      );
      await reject();
      await db.updateTrack(
        saved,
        LibTracksCompanion(title: Value(before.title)),
      );
      await store.remove(course);
      await reject();
      expect(await store.contains(course), isFalse);
      await intact();
    },
  );

  test(
    'independent histories survive refresh and cannot be combined',
    () async {
      final dest = id('café');
      final view = await service.resolve(url);
      await db.upsertTrack(
        LibTracksCompanion.insert(
          id: dest,
          courseId: Value(course),
          guid: const Value('café'),
          title: 'Separate',
          audioUrl: rotated,
          ordinal: const Value(9),
          createdAt: DateTime.utc(2026),
        ),
      );
      await db.savePosition(dest, 1234, 900000, fileId: dest);
      final separate = await db.trackById(dest);
      await expectLater(add(view, 'café'), throwsA(isA<EpisodeDeferred>()));
      expect((await refresh.refreshAll()).newEpisodes, 1);
      expect(
        (await service.resolve(url)).episodeChecks.single.blocked,
        contains('café'),
      );
      expect(await db.trackById(dest), separate);
      expect((await db.positionOf(dest))?.positionMs, 1234);
      await intact();
    },
  );

  test(
    'late snapshot failure rolls back alias, tracks, holds and validators',
    () async {
      final courseRow = await db.courseById(course);
      final revision = store.revision.value;
      body += item('résumé', 'Additional', rotated);
      final view = await service.resolve(url);
      await db.customStatement(
        "CREATE TRIGGER abort_entry BEFORE UPDATE ON library_entries WHEN NEW.source_id = '$course' BEGIN SELECT RAISE(ABORT,'snapshot failure'); END;",
      );
      for (final operation in [
        () => add(view, 'café'),
        () => refresh.refresh(courseRow!),
      ]) {
        await expectLater(
          operation(),
          throwsA(
            predicate<Object>((e) => e.toString().contains('snapshot failure')),
          ),
        );
        expect(store.revision.value, revision);
        expect(await db.courseById(course), courseRow);
        expect(await db.metaValue(PendingEpisodes.key(course)), isNull);
        expect(
          await db.metaValue(LibraryDatabase.decodedEpisodeKey(id('résumé'))),
          isNull,
        );
        expect(await db.trackById(id('plain')), isNull);
        await intact();
      }
    },
  );
}
