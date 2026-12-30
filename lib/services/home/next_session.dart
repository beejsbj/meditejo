import 'package:medito/models/pack/pack_model.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/playlist_occurrence.dart';

/// The session a course offers next, and whether offering it is a resume.
class NextSession {
  const NextSession({
    required this.item,
    required this.completedCount,
    this.leftPartwayAt,
  });

  final PackItemsModel item;

  /// How many of the course's sessions are finished.
  final int completedCount;

  /// When the user last left [item] partway; null when it is untouched.
  final DateTime? leftPartwayAt;

  bool get isPartway => leftPartwayAt != null;

  /// Whether the label reads "Resume" rather than "Start": the user has
  /// finished something in this course or left this session partway.
  bool get isResume => isPartway || completedCount > 0;
}

/// The one rule for "which session next" in a course, shared by the course
/// page's play button and header and by Home's Continue.
///
/// A session left partway wins (the most recently left one when there are
/// several); otherwise it is the first session not yet finished. Null when
/// every playable session is finished (or there are none).
///
/// [partial] holds one place per recording, with its opened row.
/// [completedIds] and [completedRepeats] override the item's own flag for
/// first appearances and later copies respectively. Finished rows are
/// never offered, even with a stale partial mark.
NextSession? nextSessionFor(
  PackModel pack, {
  Map<String, SavedPlace> partial = const {},
  Set<String>? completedIds,
  Set<PlaylistOccurrence>? completedRepeats,
}) {
  bool isDone(PackItemsModel item) =>
      (item.occurrenceOrdinal == 0
          ? completedIds?.contains(item.id)
          : completedRepeats?.contains(item.occurrenceIn(pack.id))) ??
      item.isCompleted == true;

  PackItemsModel? first;
  PackItemsModel? partway;
  DateTime? latest;
  var completedCount = 0;
  for (final item in pack.playableTracks) {
    if (isDone(item)) {
      completedCount++;
      continue;
    }
    first ??= item;
    final place = partial[item.id];
    if (place == null || !place.belongsTo(item.occurrenceIn(pack.id))) continue;
    // Strictly newer wins; a tie keeps the earlier session in course order.
    if (latest == null || place.updatedAt.isAfter(latest)) {
      partway = item;
      latest = place.updatedAt;
    }
  }
  final item = partway ?? first;
  if (item == null) return null;
  return NextSession(
    item: item,
    completedCount: completedCount,
    leftPartwayAt: latest,
  );
}
