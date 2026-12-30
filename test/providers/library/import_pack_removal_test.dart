import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/providers/dharma_seed/dharma_seed_providers.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/providers/pack/pack_provider.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/import_http.dart';
import 'package:medito/services/library/import_models.dart';
import 'package:medito/services/library/import_service.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/library/lib_source.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/local_catalogue.dart';

import '../../helpers/library_fixtures.dart';

const _url = 'https://example.org/feed';
final _course = libCourseIdFor(_url);
final _track = libEpisodeId(_url, 'one');

class _Stats extends StatsNotifier {
  @override
  Future<LocalAllStats> build() async =>
      LocalAllStats.empty().copyWith(tracksChecked: [_track]);
}

void main() {
  late ProviderContainer container;
  late LibSource source;
  final raw = packDataProvider(packId: _course);
  final page = packProvider(packId: _course);

  setUp(() async {
    final db = memoryLibraryDb();
    addTearDown(db.close);
    final store = LibraryStore(db);
    addTearDown(store.dispose);
    container = ProviderContainer(
      overrides: [
        libraryDatabaseProvider.overrideWithValue(db),
        libraryStoreProvider.overrideWithValue(store),
        contentSourcesProvider.overrideWith(
          (ref) => [ref.watch(libSourceProvider)],
        ),
        statsProvider.overrideWith(_Stats.new),
      ],
    );
    addTearDown(container.dispose);
    source = container.read(libSourceProvider);
    await source.storeFeed(
      courseId: _course,
      feedUrl: _url,
      feed: const ParsedFeed(
        title: 'Practice',
        episodes: [
          ParsedEpisode(
            guid: 'one',
            title: 'Breathing',
            audioUrl: 'https://example.org/one.mp3',
            ordinal: 0,
          ),
        ],
      ),
    );
    await source.setSaved(_course, saved: true);
    await container.read(statsProvider.future);
  });

  test('only a definitively missing local course skips retries', () {
    expect(
      retryPackLookup(0, CatalogueEntryUnavailable('pack', _course)),
      isNull,
    );
    for (final error in [
      CatalogueEntryUnreachable('pack', _course),
      const CatalogueEntryUnavailable('pack', 'yt-playlist-1'),
      Exception('transient'),
    ]) {
      expect(
        retryPackLookup(0, error),
        ProviderContainer.defaultRetry(0, error),
      );
    }
  });

  test(
    'a closed course cannot replay deleted sessions from Favorites',
    () async {
      final view = container.listen(page, (_, _) {});
      await container.read(raw.future);
      expect((await container.read(packTrackIdsProvider.future))[_course], [
        _track,
      ]);
      expect(container.read(completedPackIdsProvider), contains(_course));
      expect(view.read().requireValue.items.single.id, _track);
      view.close();

      await source.remove(_course);

      // Even the first frame of a reopened page must hide the old sessions.
      expect(container.read(page).hasValue, isFalse);
      await expectLater(
        container.read(raw.future),
        throwsA(isA<CatalogueEntryUnavailable>()),
      );
      expect(container.read(page).hasError, isTrue);
      expect(
        await container.read(packTrackIdsProvider.future),
        isNot(contains(_course)),
      );
      expect(
        container.read(completedPackIdsProvider),
        isNot(contains(_course)),
      );
    },
  );

  for (final retry in [false, true]) {
    test(
      'reimporting a missing feed replaces the cached error and membership (retry=$retry)',
      () async {
        expect((await container.read(raw.future)).items.single.id, _track);
        await source.remove(_course);
        await expectLater(
          container.read(raw.future),
          throwsA(isA<CatalogueEntryUnavailable>()),
        );
        expect(container.read(page).hasError, isTrue);
        expect(await container.read(packTrackIdsProvider.future), isEmpty);

        final web = FakeWeb({
          _url: xmlResponse(libraryFixture('rss_serial.xml')),
        });
        final http = ImportHttp(client: web.client);
        addTearDown(http.close);
        final service = ImportService(
          http: http,
          lib: source,
          library: source.library,
          storageDirectory: () => fail('A feed needs no file storage'),
        );
        final preview = await service.resolve(_url);
        const choice = ImportChoice(
          kind: LibraryKind.course,
          group: LibraryGroup.practice,
        );
        if (retry) {
          await source.db.customStatement('''
        CREATE TRIGGER fail_episode BEFORE INSERT ON lib_tracks
        BEGIN
          SELECT RAISE(ABORT, 'injected episode failure');
        END
      ''');
          await expectLater(
            service.add(preview, choice),
            throwsA(
              predicate((e) => '$e'.contains('injected episode failure')),
            ),
          );
          expect(await source.db.courseById(_course), isNull);
          await source.db.customStatement('DROP TRIGGER fail_episode');
          // A failed import on older builds could leave the course behind.
          // Retrying must still invalidate the cached error for that case.
          await source.db.upsertCourse(
            LibCoursesCompanion.insert(
              id: _course,
              origin: 'feed',
              title: 'Incomplete import',
              createdAt: DateTime.utc(2026),
            ),
          );
        }
        final restored = await service.add(preview, choice);

        expect(restored.entryId, _course);
        expect(restored.alreadyPresent, isFalse);
        final sessions = [
          for (final guid in ['s1', 's2', 's3']) libEpisodeId(_url, guid),
        ];
        expect(
          (await container.read(raw.future)).items.map((item) => item.id),
          sessions,
        );
        expect(
          (await container.read(packTrackIdsProvider.future))[_course],
          sessions,
        );
        expect(container.read(page).requireValue.title, 'Foundations Course');
      },
    );
  }

  test('unsaving an empty course refreshes only the removed pack', () async {
    const url = 'https://example.org/empty';
    final empty = libCourseIdFor(url);
    await source.storeFeed(
      courseId: empty,
      feedUrl: url,
      feed: const ParsedFeed(title: 'Empty', episodes: []),
    );
    await source.setSaved(empty, saved: true);
    final other = await container.read(raw.future);
    final removed = packDataProvider(packId: empty);
    await container.read(removed.future);
    expect(await container.read(packTrackIdsProvider.future), contains(empty));

    await source.setSaved(empty, saved: false);

    expect(await container.read(raw.future), same(other));
    await expectLater(
      container.read(removed.future),
      throwsA(isA<CatalogueEntryUnavailable>()),
    );
    expect(await container.read(packTrackIdsProvider.future), {
      _course: [_track],
    });
  });

  test(
    'removing a child entry leaves its course and membership cached',
    () async {
      await source.setSaved(_track, saved: true);
      final model = await container.read(raw.future);
      final ids = await container.read(packTrackIdsProvider.future);

      expect(await source.remove(_track), isEmpty);

      expect(await container.read(raw.future), same(model));
      expect(await container.read(packTrackIdsProvider.future), same(ids));
    },
  );

  test('failed course deletion leaves both caches intact', () async {
    final model = await container.read(raw.future);
    final ids = await container.read(packTrackIdsProvider.future);
    await source.db.customStatement('''
      CREATE TRIGGER fail_delete BEFORE DELETE ON lib_courses
      BEGIN
        SELECT RAISE(ABORT, 'injected deletion failure');
      END
    ''');

    await expectLater(
      source.remove(_course),
      throwsA(predicate((e) => '$e'.contains('injected deletion failure'))),
    );

    expect((await source.pack(_course)).items.single.id, _track);
    expect(await container.read(raw.future), same(model));
    expect(await container.read(packTrackIdsProvider.future), same(ids));
  });
}
