import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/services/library/playback_position_tracker.dart';

// Keep the reservation local to this launch. Equal requests (including zero)
// can represent separate reads or an explicit Restart.
final _bookmarks = Expando<ResumeBookmark>();

ResumeBookmark? resumeBookmarkOf(PlaybackRequest request) =>
    _bookmarks[request];

/// Wait for a retiring player's last save or clear before any fresh launch.
/// A failed read must not silently authorize playback from zero.
Future<PlaybackRequest> withResumePosition(
  WidgetRef ref,
  PlaybackRequest request,
) async {
  final bookmark = await ref
      .read(playbackPositionTrackerProvider)
      .readBookmark(request.trackId, request.fileId)
      .timeout(const Duration(seconds: 5));
  final resumed = request.copyWith(startPositionMs: bookmark.positionMs);
  _bookmarks[resumed] = bookmark;
  return resumed;
}
