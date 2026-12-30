import 'package:medito/exceptions/app_error.dart';

import 'dart:convert';

import 'package:medito/constants/strings/shared_preference_constants.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/providers/dharma_seed/dharma_seed_providers.dart';
import 'package:medito/providers/player/playback_source.dart';
import 'package:medito/providers/shared_preference/shared_preference_provider.dart';
import 'package:medito/services/content/content_source.dart';
import 'package:medito/services/local_catalogue.dart';
import 'package:medito/utils/completed_tracks_storage.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'track_repository.g.dart';

abstract class TrackRepository {
  Future<Track> fetchTrack(String trackId);

  Future<List<Track>> fetchTrackFromPreference();

  Future<void> addTrackInPreference(List<Track> trackList);

  Future<void> addCurrentlyPlayingTrackInPreference(Track track);

  Future<void> removeCurrentlyPlayingTrackInPreference();

  Future<Track?> fetchCurrentlyPlayingTrackFromPreference();
}

class TrackRepositoryImpl extends TrackRepository {
  final Ref ref;
  final ContentRouter router;

  TrackRepositoryImpl({
    required this.ref,
    LocalCatalogue catalogue = const LocalCatalogue(),
    List<ContentSource> sources = const [],
  }) : router = ContentRouter(catalogue: catalogue, sources: sources);

  @override
  Future<Track> fetchTrack(String trackId) async {
    try {
      return await router.track(trackId);
    } catch (e) {
      if (e is! CatalogueEntryUnavailable && e is! YoutubeUnavailableError) {
        rethrow;
      }
      // Pinned sessions resolve by ID too. Keep downloaded metadata usable
      // when its source catalogue is empty or no longer carries the track.
      final downloads = await fetchTrackFromPreference();
      for (final track in downloads) {
        if (track.id == trackId) return track;
      }
      rethrow;
    }
  }

  @override
  Future<List<Track>> fetchTrackFromPreference() async {
    final prefs = ref.read(sharedPreferencesProvider);
    // Reload replaces the entire legacy cache. Use the same recovery gate
    // as completion receipts, including after a failed reload.
    return serializeStatsPreferences(prefs, () async {
      final raw = prefs.getString(SharedPreferenceConstants.downloads);
      if (raw == null) return <Track>[];
      return [
        for (final item in json.decode(raw) as List) Track.fromJson(item),
      ];
    });
  }

  @override
  Future<void> addTrackInPreference(List<Track> trackList) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await serializeStatsPreferences(prefs, () async {
      final saved = await prefs.setString(
        SharedPreferenceConstants.downloads,
        json.encode(trackList.map(withoutYoutubeStream).toList()),
      );
      if (!saved) throw StateError('Could not save downloaded tracks');
    });
  }

  @override
  Future<void> addCurrentlyPlayingTrackInPreference(Track track) async {
    await ref
        .read(sharedPreferencesProvider)
        .setString(
          SharedPreferenceConstants.currentPlayingTrack,
          json.encode(withoutYoutubeStream(track)),
        );
  }

  @override
  Future<void> removeCurrentlyPlayingTrackInPreference() async {
    await ref
        .read(sharedPreferencesProvider)
        .remove(SharedPreferenceConstants.currentPlayingTrack);
  }

  @override
  Future<Track?> fetchCurrentlyPlayingTrackFromPreference() async {
    var track = ref
        .read(sharedPreferencesProvider)
        .getString(SharedPreferenceConstants.currentPlayingTrack);
    if (track != null) {
      return Track.fromJson(json.decode(track));
    }

    return null;
  }
}

@riverpod
TrackRepository trackRepository(Ref ref) {
  return TrackRepositoryImpl(
    ref: ref,
    sources: ref.watch(contentSourcesProvider),
  );
}

/// A resolved stream address is valid only in memory: a YouTube one expires
/// and an Audiobookshelf one carries the server key, which plain preferences
/// must not hold. Downloads retain their stable file IDs; the existing
/// downloader finds local audio by those IDs.
Track withoutYoutubeStream(Track track) =>
    !(track.id.startsWith('yt-video-') || needsFreshAddress(track.id))
    ? track
    : track.copyWith(
        voices: [
          for (final voice in track.voices)
            voice.copyWith(
              audioFiles: [
                for (final file in voice.audioFiles) file.copyWith(path: ''),
              ],
            ),
        ],
      );
