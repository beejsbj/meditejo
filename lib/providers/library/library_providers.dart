import 'dart:io';

import 'package:medito/exceptions/app_error.dart';

import 'package:medito/services/youtube/youtube_source.dart';
import 'package:medito/services/youtube/youtube_platform.dart';
import 'package:medito/src/youtube_api.g.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:medito/providers/dharma_seed/dharma_seed_providers.dart';
import 'package:medito/providers/dhammatalks/dhammatalks_providers.dart';
import 'package:medito/providers/guided/guided_providers.dart';
import 'package:medito/providers/home/pinned_courses_provider.dart';
import 'package:medito/providers/pack/pack_provider.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/repositories/downloader/downloader_repository.dart';
import 'package:medito/repositories/track/track_repository.dart';
import 'package:medito/services/guided/guided_source.dart';
import 'package:medito/services/library/feed_refresher.dart';
import 'package:medito/services/library/import_http.dart';
import 'package:medito/services/library/import_service.dart';
import 'package:medito/services/library/lib_source.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_migration.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/library/playback_position_tracker.dart';
import 'package:medito/services/my_courses/my_course_source.dart';
import 'package:medito/services/content/content_source.dart';
import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/utils/logger.dart';
import 'package:medito/utils/utils.dart' show audioFileName;
import 'package:path_provider/path_provider.dart';

/// The user's library file, on the device only.
final libraryDatabaseProvider = Provider<LibraryDatabase>((ref) {
  final db = LibraryDatabase.open();
  ref.onDispose(db.close);
  return db;
});

/// The library itself. The first use carries over saves made before it
/// existed, files Dharma Seed retreats under Practice, and, on a first run,
/// adds the starter set (after an update, the items it gained since).
final libraryStoreProvider = Provider<LibraryStore>((ref) {
  final store = LibraryStore(
    ref.watch(libraryDatabaseProvider),
    prepare: (db) async {
      final dharmaSeed = ref.read(dharmaSeedDatabaseProvider);
      await migrateDharmaSeedSaves(db, dharmaSeed);
      await reclassifyLibraryDefaults(db);
      final includeYoutube = ref.read(youtubeAvailableProvider);
      // Its own reader, not the provider: that one depends on this store.
      final guided = GuidedSource(loadManifest: loadBundledGuided);
      await seedStarterSet(
        db,
        dharmaSeed,
        describeBuiltIn: guided.libraryDraft,
        includeYoutube: includeYoutube,
      );
      await addNewStarterItems(
        db,
        dharmaSeed,
        describeBuiltIn: guided.libraryDraft,
        includeYoutube: includeYoutube,
      );
    },
  );
  ref.onDispose(store.dispose);
  return store;
});

/// Imported courses and singles, served as a content source.
final Provider<LibSource> libSourceProvider = Provider((ref) {
  final source = LibSource(
    db: ref.watch(libraryDatabaseProvider),
    library: ref.watch(libraryStoreProvider),
    episodeInUse: (id, url) => _episodeInUse(ref, id, url),
    downloadDirectory: getApplicationDocumentsDirectory,
    hasEpisodeDownload: (id, url) async {
      try {
        return await ref
            .read(downloaderRepositoryProvider)
            .isFileDownloaded(audioFileName(id, id, url));
      } catch (_) {
        // Keep the existing filename if download storage is unavailable.
        return true;
      }
    },
    onCourseAvailabilityChanged: (id) {
      // The page that requested removal or import may already have closed.
      if (!ref.mounted) return;
      ref.invalidate(packDataProvider(packId: id), asReload: true);
      ref.invalidate(packTrackIdsProvider);
    },
  );
  ref.onDispose(source.dispose);
  return source;
});

/// Courses the user made from sessions anywhere, served as a content source.
/// It reads their sessions through the other sources.
final Provider<MyCourseSource> myCourseSourceProvider = Provider((ref) {
  final source = MyCourseSource(
    db: ref.watch(libraryDatabaseProvider),
    library: ref.watch(libraryStoreProvider),
    sources: () => ref.read(contentSourcesProvider),
  );
  void changed() => ref.invalidate(packTrackIdsProvider);
  source.revision.addListener(changed);
  // An import deleted from the library: the courses listing it learn now.
  final removals = ref.watch(libSourceProvider).removals.listen((ids) {
    source.sessionsRemoved(ids).catchError((Object e, StackTrace st) {
      AppLogger.e('LIBRARY', 'Could not refresh availability', e, st);
    });
  });
  ref.onDispose(() {
    removals.cancel();
    source.revision.removeListener(changed);
    source.dispose();
  });
  return source;
});

/// Changes when a personal course or its sessions do.
final myCoursesRevisionProvider =
    NotifierProvider<ValueListenableNotifier<int>, int>(
      () => ValueListenableNotifier(
        (ref) => ref.watch(myCourseSourceProvider).revision,
      ),
    );

final youtubeAvailableProvider = Provider<bool>(
  (ref) => youtubeBridgeAvailable,
);

final youtubeExtractorProvider = Provider<YoutubeExtractorApi>(
  (ref) => YoutubeExtractorApi(),
);

final youtubeSourceProvider = Provider<YoutubeSource>((ref) {
  final source = YoutubeSource(
    db: ref.watch(libraryDatabaseProvider),
    library: ref.watch(libraryStoreProvider),
    api: ref.watch(youtubeExtractorProvider),
    // Read when asked: the router includes this very source.
    sessionCourse: (trackId) async => ref
        .read(libraryContentRouterProvider)
        .courseOfSession(
          trackId,
          openedFrom: await ref
              .read(libraryStoreProvider)
              .sessionContext(trackId),
        ),
  );
  void refreshCompleted() => ref.invalidate(packTrackIdsProvider);
  source.refreshRevision.addListener(refreshCompleted);
  ref.onDispose(() => source.refreshRevision.removeListener(refreshCompleted));
  return source;
});

final youtubeContentRevisionProvider =
    NotifierProvider<ValueListenableNotifier<int>, int>(
      () => ValueListenableNotifier(
        (ref) => ref.watch(youtubeSourceProvider).contentRevision,
      ),
    );

/// Refresh failures are separate from catalogue reads: cached sessions stay usable.
final youtubeRefreshRevisionProvider =
    NotifierProvider<ValueListenableNotifier<int>, int>(
      () => ValueListenableNotifier(
        (ref) => ref.watch(youtubeSourceProvider).refreshRevision,
      ),
    );

final youtubeRefreshErrorProvider = Provider.autoDispose
    .family<YoutubeUnavailableError?, String>((ref, id) {
      ref.watch(youtubeRefreshRevisionProvider);
      return ref.watch(youtubeSourceProvider).refreshError(id);
    });

/// The channel's picture on a YouTube course's or video's card (#85); empty
/// until the channel's page has given one.
final youtubeAvatarProvider = FutureProvider.autoDispose.family<String, String>(
  (ref, id) {
    ref.watch(youtubeContentRevisionProvider);
    return ref.watch(youtubeSourceProvider).avatarFor(id);
  },
);

/// A YouTube channel as a teacher (`yt-channel-<key>`): itself and what of
/// its own is saved. Null when the channel is not stored.
final youtubeChannelPageProvider = FutureProvider.autoDispose
    .family<YoutubeChannelPage?, String>((ref, id) {
      ref.watch(youtubeContentRevisionProvider);
      ref.watch(libraryRevisionProvider);
      return ref.watch(youtubeSourceProvider).channelPage(id);
    });

final importHttpProvider = Provider<ImportHttp>((ref) {
  final http = ImportHttp();
  ref.onDispose(http.close);
  return http;
});

/// Reads an audio file's length with a throwaway player; null if it cannot.
Future<int?> probeAudioDuration(String pathOrUrl) async {
  final player = AudioPlayer();
  try {
    final duration = pathOrUrl.startsWith('http')
        ? await player.setUrl(pathOrUrl)
        : await player.setFilePath(pathOrUrl);
    return duration?.inMilliseconds;
  } catch (e) {
    AppLogger.d('LIBRARY', 'Could not read the length of $pathOrUrl: $e');
    return null;
  } finally {
    await player.dispose();
  }
}

/// A candidate ID can still belong to a session removed from the library.
/// Check the underlying stores again on confirmation, including older plays
/// without a completion tick and files whose download record was lost.
Future<bool> _episodeInUse(Ref ref, String id, String url) async {
  try {
    final stats = await ref.read(statsManagerProvider).localAllStats;
    if (stats.tracksChecked?.contains(id) == true ||
        stats.audioCompleted?.any((play) => play.id == id) == true ||
        stats.completionReceipts.any((receipt) => receipt.contains('"$id"'))) {
      return true;
    }
    final downloads = await ref
        .read(trackRepositoryProvider)
        .fetchTrackFromPreference();
    if (downloads.any((track) => track.id == id)) return true;
    if (await ref
        .read(downloaderRepositoryProvider)
        .isFileDownloaded(audioFileName(id, id, url))) {
      return true;
    }
    final pins = ref.read(pinnedCoursesProvider.notifier);
    return pins.isPinned(id) || pins.isSession(id);
  } catch (_) {
    // An unavailable store cannot establish that the ID is unused.
    return true;
  }
}

final importServiceProvider = Provider<ImportService>(
  (ref) => ImportService(
    http: ref.watch(importHttpProvider),
    lib: ref.watch(libSourceProvider),
    library: ref.watch(libraryStoreProvider),
    dharmaSeed: ref.watch(dharmaSeedSourceProvider),
    dhammatalks: ref.watch(dhammatalksSourceProvider),
    youtube: ref.watch(youtubeAvailableProvider)
        ? ref.watch(youtubeSourceProvider)
        : null,
    storageDirectory: () async {
      final directory = await getApplicationSupportDirectory();
      return Directory(directory.path);
    },
    temporaryDirectories: () async => [(await getTemporaryDirectory()).path],
    durationProbe: probeAudioDuration,
    episodeInUse: (id, url) => _episodeInUse(ref, id, url),
  ),
);

final feedRefresherProvider = Provider<FeedRefresher>(
  (ref) => FeedRefresher(
    db: ref.watch(libraryDatabaseProvider),
    lib: ref.watch(libSourceProvider),
    library: ref.watch(libraryStoreProvider),
    http: ref.watch(importHttpProvider),
  ),
);

/// Changes when the library's entries do; watch it to re-read.
final libraryRevisionProvider =
    NotifierProvider<ValueListenableNotifier<int>, int>(
      () => ValueListenableNotifier(
        (ref) => ref.watch(libraryStoreProvider).revision,
      ),
    );

/// Changes when a saved position is added, moved or cleared.
final playbackPositionsRevisionProvider =
    NotifierProvider<ValueListenableNotifier<int>, int>(
      () => ValueListenableNotifier(
        (ref) => ref.watch(libraryStoreProvider).positionsRevision,
      ),
    );

/// Which entries the library holds, and nothing about them: it changes when
/// one is added or removed, not when one is played or renamed.
final libraryEntryIdsProvider = Provider.autoDispose<String>((ref) {
  final entries = ref.watch(libraryEntriesProvider).value ?? const [];
  return ([for (final e in entries) e.sourceId]..sort()).join('\n');
});

/// Everything in the library, most recently added or played first.
final libraryEntriesProvider = FutureProvider.autoDispose<List<LibraryEntry>>((
  ref,
) {
  ref.watch(libraryRevisionProvider);
  return ref.watch(libraryStoreProvider).entries();
});

/// The library as the screens group it: practice first, then talks, with
/// teachers apart.
class LibrarySections {
  const LibrarySections({
    this.practice = const [],
    this.talks = const [],
    this.teachers = const [],
  });

  factory LibrarySections.of(List<LibraryEntry> entries) => LibrarySections(
    practice: [
      for (final e in entries)
        if (e.kind != LibraryKind.teacher && e.group == LibraryGroup.practice)
          e,
    ],
    talks: [
      for (final e in entries)
        if (e.kind != LibraryKind.teacher && e.group == LibraryGroup.talks) e,
    ],
    teachers: [
      for (final e in entries)
        if (e.kind == LibraryKind.teacher) e,
    ],
  );

  final List<LibraryEntry> practice;
  final List<LibraryEntry> talks;
  final List<LibraryEntry> teachers;

  /// Practice first, then talks: the order Home shows them in.
  List<LibraryEntry> get contentFirstPractice => [...practice, ...talks];

  bool get isEmpty => practice.isEmpty && talks.isEmpty && teachers.isEmpty;
}

final librarySectionsProvider =
    Provider.autoDispose<AsyncValue<LibrarySections>>(
      (ref) => ref.watch(libraryEntriesProvider).whenData(LibrarySections.of),
    );

/// Whether one course, talk or teacher is in the library.
final inLibraryProvider = FutureProvider.autoDispose.family<bool, String>((
  ref,
  id,
) {
  ref.watch(libraryRevisionProvider);
  return ref.watch(libraryStoreProvider).contains(id);
});

/// Where the user stopped in a session, if they did.
final resumePointProvider = FutureProvider.autoDispose
    .family<ResumePoint?, String>((ref, trackId) {
      ref.watch(playbackPositionsRevisionProvider);
      return ref.watch(libraryStoreProvider).resumePoint(trackId);
    });

/// When each session the user left partway was last left, by session id. The
/// course page and Home's Continue both choose a course's next session from
/// this (see `nextSessionFor`).
final partialPlacesProvider = FutureProvider.autoDispose<Map<String, DateTime>>(
  (ref) async {
    ref.watch(playbackPositionsRevisionProvider);
    final places = await ref.watch(libraryStoreProvider).savedPlaces();
    return {for (final p in places) p.trackId: p.updatedAt};
  },
);

/// Resume points for several sessions at once (a course page's rows).
final resumePointsProvider = FutureProvider.autoDispose
    .family<Map<String, ResumePoint>, List<String>>((ref, trackIds) {
      ref.watch(playbackPositionsRevisionProvider);
      return ref.watch(libraryStoreProvider).resumePoints(trackIds);
    });

/// Looks for new episodes in the imported feeds shortly after launch, off the
/// startup path. A feed is asked about at most twice a day; offline, it fails
/// quietly and the episodes already on the device are what the app uses.
Future<void> startFeedRefresh(
  WidgetRef ref, {
  Duration delay = const Duration(seconds: 10),
}) async {
  try {
    await Future<void>.delayed(delay);
    final youtubeChanged =
        ref.read(youtubeAvailableProvider) &&
        await ref.read(youtubeSourceProvider).refreshAll();
    final report = await ref.read(feedRefresherProvider).refreshAll();
    if (youtubeChanged || report.checked > report.failed) {
      // A feed answered, so its name, artwork or episodes may have changed.
      // Course pages and completion ticks cached before would otherwise keep
      // showing the old ones.
      ref.invalidate(packDataProvider);
      ref.invalidate(packTrackIdsProvider);
    }
  } catch (e, st) {
    AppLogger.e('LIBRARY', 'Feed refresh did not run', e, st);
  }
}

/// Keeps the saved place in each session, and the library's order, in step
/// with what the player is doing. Listened to once, from the main screen.
final playbackPositionTrackerProvider = Provider<PlaybackPositionTracker>((
  ref,
) {
  final router = ref.watch(libraryContentRouterProvider);
  final store = ref.watch(libraryStoreProvider);
  return PlaybackPositionTracker(
    store,
    // The course the session was opened from, while it still lists it; else
    // the course its source names.
    parentsOf: (trackId) async => {
      ?await router.courseOfSession(
        trackId,
        openedFrom: await store.sessionContext(trackId),
      ),
    },
    ignore: (id) => id == kLegacyTimerTrackId || isTimerSessionId(id),
  );
});

/// A router over the sources, for questions about content IDs.
final libraryContentRouterProvider = Provider<ContentRouter>(
  (ref) => ContentRouter(sources: ref.watch(contentSourcesProvider)),
);
