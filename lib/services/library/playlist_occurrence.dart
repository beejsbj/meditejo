/// A row in a playlist. The track ID stays shared by downloads and playback.
typedef PlaylistOccurrence = ({String courseId, String trackId, int ordinal});

/// Count earlier copies of each track in the source list. Call this before
/// dropping unavailable rows or changing display order. Inserting an unrelated
/// video leaves the keys intact. Earlier copies of the same video are
/// indistinguishable if the playlist owner adds or removes one.
List<PlaylistOccurrence> playlistOccurrences(
  String courseId,
  Iterable<String> trackIds,
) {
  final counts = <String, int>{};
  final rows = <PlaylistOccurrence>[];
  for (final trackId in trackIds) {
    final ordinal = counts[trackId] ?? 0;
    rows.add((courseId: courseId, trackId: trackId, ordinal: ordinal));
    counts[trackId] = ordinal + 1;
  }
  return rows;
}

extension PlaylistProgress on PlaylistOccurrence {
  /// First appearances keep the existing, shared completion of the track.
  bool isChecked(
    Set<String> checkedTrackIds,
    Set<PlaylistOccurrence> repeats,
  ) =>
      ordinal == 0 ? checkedTrackIds.contains(trackId) : repeats.contains(this);
}
