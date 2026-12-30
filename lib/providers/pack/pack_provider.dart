import 'package:flutter_riverpod/flutter_riverpod.dart' show Provider;
import 'package:medito/constants/constants.dart';
import 'package:medito/providers/dharma_seed/dharma_seed_providers.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/services/dhammatalks/dhammatalks_ids.dart';
import 'package:medito/services/dharma_seed/dharma_seed_ids.dart';
import 'package:medito/models/models.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/repositories/repositories.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/local_catalogue.dart';
import 'package:medito/services/my_courses/my_course_models.dart';
import 'package:medito/services/library/playlist_occurrence.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'pack_provider.g.dart';

@Riverpod(keepAlive: true)
Future<List<PackItemsModel>> fetchAllPacks(Ref ref) {
  var packRepository = ref.watch(packRepositoryProvider);
  return packRepository.fetchAllPacks().then(
    (packs) => packs.expand((pack) => pack.items).toList(),
  );
}

/// Track IDs of the packs that can show a completion tick, including
/// sub-packs: the whole local catalogue, plus each source's saved packs and
/// packs containing a completed track. Never a large source's every pack.
/// Empty on failure: a pack then simply shows no tick, never a wrong one.
@Riverpod(keepAlive: true)
Future<Map<String, List<String>>> packTrackIds(Ref ref) async {
  final checked = ref.watch(statsProvider).value?.tracksChecked;
  try {
    return await ref
        .read(packRepositoryProvider)
        .fetchPackTrackIds(startedTrackIds: {...?checked});
  } catch (_) {
    return const {};
  }
}

/// How many of a course's sessions are done.
typedef CourseProgress = ({int done, int total});

/// Course ticks, Library cards and sorting all count the same rows. The
/// track index retains source order, including repeated YouTube videos.
final libraryProgressProvider =
    Provider.autoDispose<Map<String, CourseProgress>>((ref) {
      final trackIds = ref.watch(packTrackIdsProvider).value ?? const {};
      final checked = {...?ref.watch(statsProvider).value?.tracksChecked};
      final repeats = trackIds.keys.any((id) => id.startsWith('yt-playlist-'))
          ? ref.watch(completedOccurrencesProvider).value ??
                const <PlaylistOccurrence>{}
          : const <PlaylistOccurrence>{};

      int doneIn(String id, List<String> tracks) {
        if (!id.startsWith('yt-playlist-')) {
          return tracks.where(checked.contains).length;
        }
        return playlistOccurrences(
          id,
          tracks,
        ).where((row) => row.isChecked(checked, repeats)).length;
      }

      return {
        for (final MapEntry(:key, :value) in trackIds.entries)
          if (value.isNotEmpty)
            key: (done: doneIn(key, value), total: value.length),
      };
    });

/// IDs of nonempty packs whose sessions are all completed.
@Riverpod(keepAlive: true)
Set<String> completedPackIds(Ref ref) => {
  for (final MapEntry(:key, :value)
      in ref.watch(libraryProgressProvider).entries)
    if (value.done == value.total) key,
};

// A removed import cannot return until an explicit reimport invalidates
// its cache. Preserve the normal backoff for transient source failures.
Duration? retryPackLookup(int attempt, Object error) {
  if (error is CatalogueEntryUnavailable &&
      error is! CatalogueEntryUnreachable &&
      error.kind == 'pack' &&
      isLibCourseId(error.id)) {
    return null;
  }
  return ProviderContainer.defaultRetry(attempt, error);
}

/// Raw pack read from the content repository. Refresh this provider for pull-to-refresh
/// or error-retry; it doesn't watch stats, so completion changes don't
/// trigger a re-fetch.
@Riverpod(keepAlive: true, retry: retryPackLookup)
Future<PackModel> packData(Ref ref, {required String packId}) {
  if (packId.startsWith('yt-playlist-')) {
    ref.watch(youtubeContentRevisionProvider);
  } else if (packId.startsWith(dharmaSeedPrefix)) {
    ref.watch(dharmaSeedRevisionProvider);
  } else if (packId.startsWith(dhammatalksPrefix)) {
    ref.watch(dhammatalksRevisionProvider);
  }
  if (packId.startsWith(myPrefix)) {
    // A personal course lists sessions of every source: one removed from the
    // library, or gone from its feed, must not stay playable here. Library
    // entries by identity: playing a session must not re-read every course.
    ref.watch(myCoursesRevisionProvider);
    ref.watch(libraryEntryIdsProvider);
    ref.watch(youtubeContentRevisionProvider);
    ref.watch(dharmaSeedRevisionProvider);
    ref.watch(dhammatalksRevisionProvider);
  }
  return ref.read(packRepositoryProvider).fetchPacks(packId);
}

/// Riverpod keeps the previous value during reloads and retries. When an
/// import is removed, both its page and autoplay must drop those sessions.
AsyncValue<PackModel> packForDisplay(
  String packId,
  AsyncValue<PackModel> data,
) {
  if (isLibCourseId(packId) && (data.isReloading || data.hasError)) {
    return data.unwrapPrevious();
  }
  return data;
}

/// View-facing pack with per-item completion derived from local stats.
/// `build` returns an `AsyncValue` directly (synchronous notifier), so when
/// [statsProvider] fires the provider rebuilds without dropping into
/// `AsyncLoading` — the pack screen no longer flickers on return from the
/// player.
@Riverpod(keepAlive: true)
class Pack extends _$Pack {
  @override
  AsyncValue<PackModel> build({required String packId}) {
    final rawPack = packForDisplay(
      packId,
      ref.watch(packDataProvider(packId: packId)),
    );
    final stats = ref.watch(statsProvider);
    final completedPacks = ref.watch(completedPackIdsProvider);

    final repeats = rawPack.value?.hasRepeats == true
        ? ref.watch(completedOccurrencesProvider)
        : null;
    // The repeat stream can be ready before the shared checks. Neither
    // read alone can tell the Play button which copy to offer.
    if (repeats != null) {
      if (!stats.hasValue) return stats.whenData((_) => rawPack.requireValue);
      if (!repeats.hasValue) {
        return repeats.whenData((_) => rawPack.requireValue);
      }
    }
    final checked = {...?stats.value?.tracksChecked};
    final later = repeats?.value ?? const <PlaylistOccurrence>{};
    PackModel withCompletion(PackModel pack) => pack.copyWith(
      items: pack.items
          .map(
            (item) => item.copyWith(
              isCompleted: item.type == TypeConstants.pack
                  ? completedPacks.contains(item.id)
                  : item.occurrenceIn(pack.id).isChecked(checked, later),
            ),
          )
          .toList(),
    );

    // A background refresh re-reads the pack while the page is open. Keep
    // showing what is there rather than dropping to the loading placeholder,
    // which would rebuild the page and lose the scroll position.
    if (rawPack.isLoading && rawPack.hasValue) {
      return AsyncData(withCompletion(rawPack.requireValue));
    }
    return rawPack.whenData(withCompletion);
  }

  /// Sets a row to an absolute value. Later copies write only their own
  /// completion. The first copy keeps the shared checked-track behaviour.
  ///
  /// Returns `true` when the change was persisted, `false` on failure — the
  /// caller (the row's optimistic toggle) uses this to revert its UI.
  /// Taking an absolute `complete` rather than toggling keeps rapid repeated
  /// taps deterministic: each call states the desired end state outright.
  Future<bool> setIsComplete({
    required String trackId,
    required bool complete,
    int occurrenceOrdinal = 0,
  }) async {
    try {
      if (occurrenceOrdinal > 0) {
        final courseId = state.value?.id;
        if (courseId == null) return false;
        return await ref.read(libraryStoreProvider).setOccurrencesCompleted([
          (courseId: courseId, trackId: trackId, ordinal: occurrenceOrdinal),
        ], completed: complete);
      }
      final statsManager = ref.read(statsManagerProvider);
      await statsManager.initialize();
      if (!ref.mounted) return false;

      Future<void> saveShared() => complete
          ? statsManager.addTrackChecked(trackId)
          : statsManager.removeTrackChecked(trackId);
      if (packId.startsWith('yt-playlist-')) {
        final saved = await ref
            .read(libraryStoreProvider)
            .setOccurrencesCompleted(
              [(courseId: packId, trackId: trackId, ordinal: 0)],
              completed: complete,
              beforeCommit: (_) => saveShared(),
            );
        if (!saved) return false;
      } else {
        await saveShared();
      }
      if (!ref.mounted) return true;

      try {
        await ref.read(statsProvider.notifier).refreshFromLocal();
      } catch (_) {
        // Best-effort: even if stats refresh fails, the local change stuck.
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Mark all playable rows with one stats write and one repeat transaction.
  Future<void> markAll({required bool complete}) async {
    final pack = state.value;
    if (pack == null) return;

    final tracks = pack.playableTracks;
    if (tracks.isEmpty) return;
    final trackIds = [
      for (final item in tracks)
        if (item.occurrenceOrdinal == 0) item.id,
    ];
    final statsManager = ref.read(statsManagerProvider);
    await statsManager.initialize();
    if (!ref.mounted) return;

    Future<void> saveShared([String? token]) => statsManager.setTracksChecked(
      trackIds,
      checked: complete,
      playlistBatchToken: token,
    );
    if (!pack.id.startsWith('yt-playlist-')) {
      await saveShared();
    } else {
      // Run the shared write after the repeat statements but before their
      // commit. A failed stats write must roll back the whole repeat batch.
      final saved = await ref
          .read(libraryStoreProvider)
          .setOccurrencesCompleted(
            [for (final item in tracks) item.occurrenceIn(pack.id)],
            completed: complete,
            beforeCommit: trackIds.isEmpty ? null : saveShared,
          );
      if (!saved) throw StateError('Playlist changed before marking all');
    }
    if (!ref.mounted || trackIds.isEmpty) return;

    try {
      await ref.read(statsProvider.notifier).refreshFromLocal();
    } catch (_) {
      // Best-effort: the local toggle stuck even if the refresh failed.
    }
  }
}
