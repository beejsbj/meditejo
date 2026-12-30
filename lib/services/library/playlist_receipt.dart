import 'dart:convert';

import 'playlist_occurrence.dart';

/// The completion queue persists just the track identifier and timing. Carry
/// the immutable row there, never in the player's file ID or media ID.
class PlaylistReceipt {
  const PlaylistReceipt(this.row, this.owner);

  final PlaylistOccurrence row;
  // A repeat started outside the library still earns time, without recording
  // a check against a future addition of the same playlist.
  final String? owner;
  static const _prefix = '@playlist-v1:';

  String encode() =>
      _prefix + jsonEncode([row.trackId, row.courseId, row.ordinal, owner]);

  static PlaylistReceipt? decode(Object? value) {
    if (value is! String || !value.startsWith(_prefix)) return null;
    final data = jsonDecode(value.substring(_prefix.length));
    if (data case [String track, String course, int ordinal, String? owner]
        when track.startsWith('yt-video-') &&
            course.startsWith('yt-playlist-') &&
            ordinal >= 0) {
      return PlaylistReceipt((
        courseId: course,
        trackId: track,
        ordinal: ordinal,
      ), owner);
    }
    throw const FormatException('Invalid playlist completion');
  }
}
