import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/providers/library/library_providers.dart';

/// Wait for a retiring player's last save or clear before any fresh launch.
/// A failed read must not silently authorize playback from zero.
Future<PlaybackRequest> withResumePosition(
  WidgetRef ref,
  PlaybackRequest request,
) async {
  final position = await ref
      .read(playbackPositionTrackerProvider)
      .retryPosition(request.trackId, request.fileId)
      .timeout(const Duration(seconds: 5));
  return position == request.startPositionMs
      ? request
      : request.copyWith(startPositionMs: position);
}
