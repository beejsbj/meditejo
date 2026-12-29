import 'dart:async';

import 'package:medito/models/models.dart';
import 'package:medito/repositories/downloader/downloader_repository.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../repositories/track/track_repository.dart';
import '../../utils/logger.dart';
import '../../utils/utils.dart';
import '../player/download/audio_downloader_provider.dart';

part 'download_track_provider.g.dart';

@riverpod
Future<List<Track>> downloadedTracks(Ref ref) {
  ref.keepAlive();
  return ref.watch(trackRepositoryProvider).fetchTrackFromPreference();
}

/// Removes the downloaded audio file and the matching entry from the persisted
/// downloads list, identified by the audio file id.
@riverpod
Future<void> removeDownloadedTrack(
  Ref ref, {
  required String trackId,
  required String fileId,
  required String fileUrl,
}) async {
  final fileName = audioFileName(trackId, fileId, fileUrl);

  AppLogger.d('DOWNLOAD', 'removeDownloadedTrack: checking file $fileName');
  final isDownloaded = await ref
      .read(downloaderRepositoryProvider)
      .isFileDownloaded(fileName);

  AppLogger.d('DOWNLOAD', 'removeDownloadedTrack: isDownloaded=$isDownloaded');
  if (isDownloaded) {
    await ref.read(audioDownloaderProvider.notifier).deleteTrackAudio(fileName);
    AppLogger.d('DOWNLOAD', 'removeDownloadedTrack: audio file deleted');
  }
  await ref.read(deleteDownloadedTrackByIdProvider(fileId: fileId).future);
}

bool _containsFile(Track track, String fileId) => track.voices.any(
  (voice) => voice.audioFiles.any((file) => file.id == fileId),
);

/// Removes any persisted download entry referencing [fileId].
@riverpod
Future<void> deleteDownloadedTrackById(
  Ref ref, {
  required String fileId,
}) async {
  try {
    final downloadedTrackList = await ref.read(downloadedTracksProvider.future);
    if (!ref.mounted) return;

    downloadedTrackList.removeWhere((track) => _containsFile(track, fileId));

    await ref.read(
      addTrackListInPreferenceProvider(tracks: downloadedTrackList).future,
    );
    if (!ref.mounted) return;

    ref.invalidate(downloadedTracksProvider);
  } catch (e) {
    AppLogger.e('DOWNLOAD', 'Error in deleteDownloadedTrackById: $e');
  }
}

@riverpod
Future<void> addTrackListInPreference(
  Ref ref, {
  required List<Track> tracks,
}) async {
  await ref.read(trackRepositoryProvider).addTrackInPreference(tracks);
}

/// [url] without a `token` query parameter: the downloads list is kept in
/// plain preferences, and a server key does not belong there. The address
/// is only a record; the file plays from the device.
String withoutAccessToken(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.queryParameters.containsKey('token')) return url;
  final rest = Map.of(uri.queryParameters)..remove('token');
  // A new Uri, because replace() keeps the old query when given none.
  return Uri(
    scheme: uri.scheme,
    userInfo: uri.userInfo,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
    queryParameters: rest.isEmpty ? null : rest,
    fragment: uri.hasFragment ? uri.fragment : null,
  ).toString();
}

/// Persists a single downloaded track distilled from a [PlaybackRequest]. The
/// stored entry contains only the chosen voice + file so the Downloads list
/// reflects exactly what was downloaded.
Future<void> addDownloadedTrack(
  Ref ref, {
  required PlaybackRequest request,
}) async {
  final track = Track(
    id: request.trackId,
    title: request.title,
    description: request.description,
    coverUrl: request.coverUrl,
    isPublished: true,
    hasBackgroundSound: request.hasBackgroundSound,
    artist: request.artist,
    // The licence credit travels with the download, so it is shown wherever
    // the saved copy is played.
    attribution: request.attribution,
    voices: [
      TrackVoice(
        guideName: request.guideName,
        audioFiles: [
          TrackAudioFile(
            id: request.fileId,
            path: withoutAccessToken(request.remoteUrl),
            duration: request.duration,
          ),
        ],
      ),
    ],
  );

  final downloadedTrackList = await ref.read(downloadedTracksProvider.future);
  if (!ref.mounted) return;

  // Replace an older entry in one write. Keep the visible list unchanged
  // until storage acknowledges it, and don't cache a failed save on retry.
  await ref.read(trackRepositoryProvider).addTrackInPreference([
    for (final saved in downloadedTrackList)
      if (!_containsFile(saved, request.fileId)) saved,
    track,
  ]);
  if (!ref.mounted) return;

  ref.invalidate(downloadedTracksProvider);
}
