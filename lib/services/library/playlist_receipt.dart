import 'dart:convert';

import 'playlist_occurrence.dart';

/// The completion queue persists just the track identifier and timing. Carry
/// the immutable row there, never in the player's file ID or media ID.
class PlaylistReceipt {
  const PlaylistReceipt(this.row, this.owner, {this.kind});

  final PlaylistOccurrence row;
  // A repeat started outside the library still earns time, without recording
  // a check against a future addition of the same playlist.
  final String? owner;
  // Only replacement copies have a suffix. Resume and manual clears use
  // the saved playlist identity, including for receipts from older builds.
  String? get courseOwner => owner?.split(':').first;
  // The cue classification at start survives removal and process death.
  final String? kind;
  static const _prefix = '@playlist-v1:';

  /// A removed course, or one that dropped this video, may have resolved
  /// to a different parent. Never move its ordinal to the fallback course.
  static bool matchesSelection(
    String track,
    String? requested,
    String? resolved,
  ) =>
      requested != null &&
      requested == resolved &&
      requested.startsWith('yt-playlist-') &&
      track.startsWith('yt-video-');

  // A stale repeat may still play the recording. It earns listening time,
  // without giving its first copy or a different course a check.
  static const _creditPrefix = '@playlist-credit-v1:';
  static String creditOnly(String trackId) => _creditPrefix + trackId;

  static String? creditTrack(Object? target) =>
      target is String && target.startsWith('${_creditPrefix}yt-video-')
      ? target.substring(_creditPrefix.length)
      : null;

  String encode() =>
      _prefix +
      jsonEncode([
        row.trackId,
        row.courseId,
        row.ordinal,
        owner,
        if (kind != null) kind,
      ]);

  static PlaylistReceipt? decode(Object? value) {
    if (value is! String || !value.startsWith(_prefix)) return null;
    final data = jsonDecode(value.substring(_prefix.length));
    final fields = data is List && data.length == 4 ? [...data, null] : data;
    if (fields
        case [
          String track,
          String course,
          int ordinal,
          String? owner,
          String? kind,
        ]
        when track.startsWith('yt-video-') &&
            course.startsWith('yt-playlist-') &&
            ordinal >= 0 &&
            (kind == null || kind == 'practice' || kind == 'talks')) {
      return PlaylistReceipt(
        (courseId: course, trackId: track, ordinal: ordinal),
        owner,
        kind: kind,
      );
    }
    throw const FormatException('Invalid playlist completion');
  }
}
