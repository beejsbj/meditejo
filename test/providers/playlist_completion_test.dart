import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/pack/pack_model.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/providers/home/continue_provider.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/providers/library/session_origin.dart';
import 'package:medito/providers/pack/pack_provider.dart';
import 'package:medito/providers/shared_preference/shared_preference_provider.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/services/content/content_source.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/library/playlist_occurrence.dart';
import 'package:medito/utils/stats_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/library_fixtures.dart';

const _id = 'yt-playlist-one';
const _other = 'yt-playlist-two';
const _a = 'yt-video-a';
const _b = 'yt-video-b';
const _repeat = (courseId: _id, trackId: _a, ordinal: 1);
const _ids = [_a, _b, _a];

class _Router extends ContentRouter {
  @override
  Future<Track> track(String id) async => Track(
    id: id,
    title: id,
    description: '',
    coverUrl: '',
    isPublished: true,
    hasBackgroundSound: true,
  );
}

class _Checks implements StatsManager {
  final checked = <String>{_a, _b};
  final batches = <List<String>>[];
  final loaded = Completer<void>();
  bool failBatch = false;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> setTracksChecked(
    List<String> ids, {
    required bool checked,
    String? playlistBatchToken,
  }) async {
    batches.add(ids);
    if (failBatch) throw StateError('Failed to save checks');
    checked ? this.checked.addAll(ids) : this.checked.removeAll(ids);
  }

  @override
  Future<void> removeTrackChecked(String trackId) async =>
      checked.remove(trackId);

  @override
  Future<void> addTrackChecked(String? id) async => checked.add(id!);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Stats extends StatsNotifier {
  _Stats(this.checks);

  final _Checks checks;

  LocalAllStats get snapshot =>
      LocalAllStats.empty().copyWith(tracksChecked: checks.checked.toList());

  @override
  Future<LocalAllStats> build() async {
    await checks.loaded.future;
    return snapshot;
  }

  @override
  Future<void> refreshFromLocal() async => state = AsyncData(snapshot);
}

void main() {
  late ProviderContainer container;
  late LibraryStore store;
  late _Checks checks;
  final provider = packProvider(packId: _id);
  final pack = PackModel(
    id: _id,
    title: 'Series',
    items: [
      for (final row in playlistOccurrences(_id, _ids))
        PackItemsModel(
          id: row.trackId,
          type: TypeConstants.track,
          path: '/tracks/${row.trackId}',
          title: row.trackId,
          occurrenceOrdinal: row.ordinal,
        ),
    ],
  );

  Future<void> refresh(String ids) async {
    await store.db
        .into(store.db.youtubePlaylists)
        .insertOnConflictUpdate(
          YoutubePlaylistsCompanion.insert(
            playlistId: 'one',
            title: 'Series',
            uploader: '',
            thumbnail: '',
            videoIds: ids,
            lastCheckedAt: DateTime.utc(2026),
          ),
        );
  }

  setUp(() async {
    store = LibraryStore(memoryLibraryDb());
    await store.add(
      const LibraryDraft(
        sourceId: _id,
        kind: LibraryKind.course,
        title: 'Series',
      ),
    );
    await refresh('["a","b","a"]');
    checks = _Checks();
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        libraryStoreProvider.overrideWithValue(store),
        libraryContentRouterProvider.overrideWithValue(_Router()),
        statsManagerProvider.overrideWithValue(checks),
        statsProvider.overrideWith(() => _Stats(checks)),
        packDataProvider(packId: _id).overrideWith((ref) async => pack),
        packDataProvider(
          packId: _other,
        ).overrideWith((ref) async => pack.copyWith(id: _other, items: [])),
        packTrackIdsProvider.overrideWith(
          (ref) async => const {_id: _ids, _other: _ids},
        ),
      ],
    );
    container.listen(provider, (_, _) {});
    container.listen(continueItemsProvider, (_, _) {});
    await container.read(packDataProvider(packId: _id).future);
    await container.read(packTrackIdsProvider.future);
    await container.read(completedOccurrencesProvider.future);
  });

  Future<void> loadStats() async {
    checks.loaded.complete();
    await container.read(statsProvider.future);
    await container.read(continueItemsProvider.future);
  }

  tearDown(() async {
    container.dispose();
    store.dispose();
    await store.db.close();
  });

  Future<void> waitForRepeat(bool checked) async {
    final ready = Completer<void>();
    final sub = container.listen(completedOccurrencesProvider, (_, next) {
      if (!ready.isCompleted && next.value?.contains(_repeat) == checked) {
        ready.complete();
      }
    }, fireImmediately: true);
    try {
      await ready.future.timeout(const Duration(seconds: 3));
      await container.pump();
    } finally {
      sub.close();
    }
  }

  List<bool?> ticks() => container
      .read(provider)
      .requireValue
      .items
      .map((i) => i.isCompleted)
      .toList();

  test(
    'course Play and Continue wait for shared checks on a cold start',
    () async {
      final pending = container.read(continueItemsProvider.future);
      await container.read(partialPlacesProvider.future);
      await container.pump();
      expect(container.read(completedOccurrencesProvider).hasValue, isTrue);
      expect(container.read(provider).isLoading, isTrue);
      expect(container.read(continueItemsProvider).isLoading, isTrue);

      await loadStats();
      final next = (await pending).single;
      expect(next.sessionNumber, 3);
      expect(next.occurrenceOrdinal, 1);
      expect(ticks(), [true, true, false]);
    },
  );

  test(
    'an open row menu and Mark all reject a repeat lost on refresh',
    () async {
      await loadStats();
      final page = container.read(provider.notifier);
      await refresh('["a","b"]');
      expect(
        await page.setIsComplete(
          trackId: _a,
          occurrenceOrdinal: 1,
          complete: true,
        ),
        isFalse,
      );
      await expectLater(page.markAll(complete: false), throwsStateError);
      expect(checks.batches, isEmpty);
      expect(checks.checked, {_a, _b});
      await refresh('["a","b","a"]');
      expect(await store.completedOccurrences(_id), isEmpty);
    },
  );

  for (final complete in [true, false]) {
    test(
      'a refresh replacing B rejects the entire old batch ($complete)',
      () async {
        if (complete) {
          checks.checked.remove(_b);
        } else {
          await store.db.setOccurrenceCompleted(_repeat, completed: true);
          await waitForRepeat(true);
        }
        await loadStats();
        final page = container.read(provider.notifier);
        await refresh('["a","c","a"]');
        await expectLater(page.markAll(complete: complete), throwsStateError);
        expect(
          await page.setIsComplete(trackId: _b, complete: complete),
          isFalse,
        );
        expect(checks.batches, isEmpty);
        expect(checks.checked, complete ? {_a} : {_a, _b});
        expect(
          await store.completedOccurrences(_id),
          complete ? <PlaylistOccurrence>{} : {_repeat},
        );
      },
    );
  }

  test('Mark all on a removed playlist leaves shared checks alone', () async {
    await loadStats();
    final page = container.read(provider.notifier);
    await store.remove(_id);
    await expectLater(page.markAll(complete: false), throwsStateError);
    expect(checks.batches, isEmpty);
    expect(checks.checked, {_a, _b});
  });

  for (final complete in [true, false]) {
    test('failed Mark all ($complete) rolls back the repeats', () async {
      if (complete) {
        checks.checked.remove(_b);
      } else {
        await store.db.setOccurrenceCompleted(_repeat, completed: true);
        await waitForRepeat(true);
      }
      await loadStats();
      final before = ticks();
      final observed = <bool>[];
      container.listen(completedOccurrencesProvider, (_, next) {
        observed.add(next.requireValue.contains(_repeat));
      });

      checks.failBatch = true;
      final page = container.read(provider.notifier);
      await expectLater(page.markAll(complete: complete), throwsStateError);
      expect(checks.batches.single, [_a, _b]);
      expect(checks.checked, complete ? {_a} : {_a, _b});
      expect(
        await store.db.completedOccurrences(_id),
        complete ? <PlaylistOccurrence>{} : {_repeat},
      );
      await container.pump();
      expect(ticks(), before);
      expect(observed, isNot(contains(complete)));

      checks.failBatch = false;
      await page.markAll(complete: complete);
      await waitForRepeat(complete);
      expect(ticks(), [complete, complete, complete]);
    });
  }

  test(
    'A/B/A keeps row three in Continue until its playback credit arrives',
    () async {
      await loadStats();
      expect(ticks(), [true, true, false]);
      expect(container.read(libraryProgressProvider)[_id], (done: 2, total: 3));
      expect(container.read(completedPackIdsProvider), isEmpty);
      final next = (await container.read(continueItemsProvider.future)).single;
      expect(next.trackId, _a);
      expect(next.occurrenceOrdinal, 1);
      expect(next.sessionNumber, 3);
      expect(next.completedSessions, 2);

      // Playback writes through the database without using the UI notifier.
      await store.db.setOccurrenceCompleted(_repeat, completed: true);
      await waitForRepeat(true);
      expect(ticks(), [true, true, true]);
      expect(container.read(completedPackIdsProvider), {_id});
      final progress = container.read(libraryProgressProvider);
      expect(progress[_id], (done: 3, total: 3));
      expect(progress[_other], (done: 2, total: 3));
      expect(await container.read(continueItemsProvider.future), isEmpty);
    },
  );

  test(
    'manual changes in either direction never toggle the other copy',
    () async {
      await loadStats();
      final page = container.read(provider.notifier);
      expect(
        await page.setIsComplete(
          trackId: _a,
          occurrenceOrdinal: 1,
          complete: true,
        ),
        isTrue,
      );
      await waitForRepeat(true);
      expect(await page.setIsComplete(trackId: _a, complete: false), isTrue);
      expect(ticks(), [false, true, true]);
      expect(checks.checked, {_b});
      expect(
        (await container.read(
          continueItemsProvider.future,
        )).single.sessionNumber,
        1,
      );

      expect(
        await page.setIsComplete(
          trackId: _a,
          occurrenceOrdinal: 1,
          complete: false,
        ),
        isTrue,
      );
      await waitForRepeat(false);
      expect(ticks(), [false, true, false]);
      expect(await page.setIsComplete(trackId: _a, complete: true), isTrue);
      expect(ticks(), [true, true, false]);
    },
  );

  test('mark all writes shared IDs once and updates the later rows', () async {
    await loadStats();
    final page = container.read(provider.notifier);
    await page.markAll(complete: true);
    await waitForRepeat(true);
    expect(ticks(), [true, true, true]);
    await page.markAll(complete: false);
    await waitForRepeat(false);
    expect(ticks(), [false, false, false]);
    expect(checks.batches, [
      [_a, _b],
      [_a, _b],
    ]);
  });

  test(
    'a live page follows removal and Undo and rejects a stale toggle',
    () async {
      await loadStats();
      final page = container.read(provider.notifier);
      await page.setIsComplete(
        trackId: _a,
        occurrenceOrdinal: 1,
        complete: true,
      );
      await waitForRepeat(true);
      final undo = (await store.removePlaylistWithUndo(_id))!;
      await waitForRepeat(false);
      expect(ticks(), [true, true, false]);
      expect(
        await page.setIsComplete(
          trackId: _a,
          occurrenceOrdinal: 1,
          complete: true,
        ),
        isFalse,
      );
      await undo();
      await waitForRepeat(true);
      expect(ticks(), [true, true, true]);
      expect(container.read(completedPackIdsProvider), {_id});
    },
  );

  test('disposing the final reader leaves no fake-clock cache timer', () async {
    final timers = <Timer>[];
    final local = memoryLibraryDb();
    addTearDown(local.close);
    final localStore = LibraryStore(local);
    addTearDown(localStore.dispose);
    await runZoned(
      () async {
        final reader = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(localStore)],
        );
        final sub = reader.listen(completedOccurrencesProvider, (_, _) {});
        await reader.read(completedOccurrencesProvider.future);
        sub.close();
        reader.dispose();
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, action) {
          final timer = parent.createTimer(zone, duration, action);
          if (duration == Duration.zero) timers.add(timer);
          return timer;
        },
      ),
    );
    // Inspect before the real event loop can run the zero-duration callback.
    expect(timers.where((timer) => timer.isActive), isEmpty);
  });

  test(
    'a partly heard repeat resumes as row three after checking row one',
    () async {
      await loadStats();
      await store.add(
        const LibraryDraft(
          sourceId: _other,
          kind: LibraryKind.course,
          title: 'Another course',
        ),
      );
      // An intervening detail page can replace the same file’s context.
      await noteSessionOrigin(store, _a, _other);
      expect((await store.sessionOccurrence(_a))?.courseId, _other);
      await noteSessionOrigin(store, _a, _id, occurrenceOrdinal: 1);
      await store.savePosition(_a, 20000, 120000);
      final place = (await container.read(partialPlacesProvider.future))[_a]!;
      expect(place.openedFrom, _repeat);
      final item = (await container.read(continueItemsProvider.future)).single;
      expect(item.resume?.positionMs, 20000);
      expect(item.occurrenceOrdinal, 1);
      expect(item.sessionNumber, 3);
      await noteSessionOrigin(store, _a, _id);
      await store.savePosition(_a, 22000, 120000);
      final last = (await container.read(continueItemsProvider.future)).single;
      expect(last.sessionNumber, 3);
      expect(last.resume, isNull);
    },
  );
}
