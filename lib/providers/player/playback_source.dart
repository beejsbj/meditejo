import 'dart:io';

import 'package:medito/models/player/playback_request.dart';
import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/services/audio/timer_audio_file.dart';

/// Where a session plays from. A downloaded file comes first and nothing is
/// looked up for it, so a downloaded YouTube video opens offline, rate-limited
/// or with the extractor stuck. Only a YouTube video or an Audiobookshelf
/// session that is not downloaded asks [resolve] for a fresh stream,
/// immediately before using it (an Audiobookshelf address carries the current
/// key, which the request may not). A timer recreates its temporary file on
/// demand. Anything else plays from the address its
/// request carries.
Future<String> playbackSource(
  PlaybackRequest request, {
  required String? downloadPath,
  Directory? timerDirectory,
  required Future<Track> Function(String trackId) resolve,
}) async {
  if (downloadPath != null) return downloadPath;
  if (request.isTimer) {
    // Open Timer may have replaced this file while Retry was covered.
    final path = await TimerAudioFile.prepare(
      Duration(milliseconds: request.duration),
      directory: timerDirectory,
      removeOthers: false,
    );
    return Uri.file(path).toString();
  }
  if (request.trackId.startsWith('yt-video-')) {
    final fresh = await resolve(request.trackId);
    return fresh.voices.single.audioFiles.single.path;
  }
  if (needsFreshAddress(request.trackId)) {
    try {
      final fresh = await resolve(request.trackId);
      return fresh.voices.single.audioFiles.single.path;
    } catch (_) {
      // The server was not set or the session is unknown: the request's
      // own address is the best left.
    }
  }
  return request.remoteUrl;
}

/// Sessions whose audio address carries a key that can change, so it is
/// built again before each play or download.
bool needsFreshAddress(String trackId) => trackId.startsWith('abs-t-');
