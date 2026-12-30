import 'dart:async';

import 'package:medito/models/models.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../repositories/track/track_repository.dart';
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

  await ref
      .read(audioDownloaderProvider.notifier)
      .deleteTrackAudio(fileName, fileId);
}

bool _containsFile(Track track, String fileId) => track.voices.any(
  (voice) => voice.audioFiles.any((file) => file.id == fileId),
);

/// A file can survive an interrupted metadata write. Keep playback local
/// while offering the download action to repair its missing row.
bool downloadIsListed(List<Track>? tracks, PlaybackRequest request) =>
    tracks?.any(
      (track) =>
          track.id == request.trackId && _containsFile(track, request.fileId),
    ) ??
    false;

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
  AudioDownloaderProvider owner, {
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

  await owner.editDownloads((tracks) {
    tracks.removeWhere((saved) => _containsFile(saved, request.fileId));
    tracks.add(track);
  });
}
