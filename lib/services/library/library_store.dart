import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:medito/services/categories/entry_labels.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/playlist_occurrence.dart';

/// The user's library: what they keep, how it is classified, and where they
/// stopped in each session. Everything here is on the device and nothing is
/// sent anywhere.
///
/// [prepare] runs once before the first read or write; the app uses it to
/// carry over saves from before the library existed.
class LibraryStore {
  LibraryStore(this.db, {this.prepare, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final LibraryDatabase db;
  final Future<void> Function(LibraryDatabase db)? prepare;
  final DateTime Function() _clock;

  /// Changes whenever entries do; providers watch it to re-read.
  final ValueNotifier<int> revision = ValueNotifier(0);

  /// Changes when a saved position is added, moved on pause, or cleared.
  final ValueNotifier<int> positionsRevision = ValueNotifier(0);

  Future<void>? _prepared;

  Future<void> _ready() => _prepared ??= () async {
    try {
      await prepare?.call(db);
    } catch (_) {
      _prepared = null; // try again on the next call
      rethrow;
    }
  }();

  void _changed() => revision.value++;

  // --------------------------------------------------------------- entries

  /// Everything in the library, most recently added or played first.
  Future<List<LibraryEntry>> entries() async {
    await _ready();
    final rows = [for (final row in await db.allEntries()) _entry(row)];
    rows.sort((a, b) {
      final byActivity = b.lastActivity.compareTo(a.lastActivity);
      return byActivity != 0 ? byActivity : a.sourceId.compareTo(b.sourceId);
    });
    return rows;
  }

  Future<LibraryEntry?> entry(String sourceId) async {
    await _ready();
    final row = await db.entryById(sourceId);
    return row == null ? null : _entry(row);
  }

  Future<bool> contains(String sourceId) async => await entry(sourceId) != null;

  /// Adds [draft]. Returns false, changing nothing, when it is already there.
  Future<bool> add(LibraryDraft draft) async {
    await _ready();
    if (await db.entryById(draft.sourceId) != null) return false;
    await db.insertEntry(_newEntry(draft));
    _changed();
    return true;
  }

  LibraryEntriesCompanion _newEntry(
    LibraryDraft draft, {
    LibraryGroup? groupOverride,
    String? titleOverride,
  }) => LibraryEntriesCompanion.insert(
    sourceId: draft.sourceId,
    kind: draft.kind.name,
    detectedGroup: Value(draft.group.name),
    groupOverride: Value(groupOverride?.name),
    title: draft.title,
    titleOverride: Value(titleOverride),
    subtitle: Value(draft.subtitle),
    coverUrl: Value(draft.coverUrl),
    itemCount: Value(draft.itemCount),
    durationMs: Value(draft.durationMs),
    addedAt: draft.addedAt ?? _clock(),
  );

  /// Commits newly imported content and its library entries together. Finish
  /// first-use preparation before opening the transaction, and notify readers
  /// once, only after every entry is visible.
  Future<void> addImport({
    required Future<void> Function(LibraryDatabase db) storeContent,
    required List<LibraryDraft> drafts,
    required LibraryGroup group,
    String? title,
  }) async {
    await _ready();
    final wanted = title?.trim();
    await db.transaction(() async {
      await storeContent(db);
      for (final draft in drafts) {
        final entry = _newEntry(
          draft,
          groupOverride: group == draft.group ? null : group,
          titleOverride:
              wanted == null || wanted.isEmpty || wanted == draft.title
              ? null
              : wanted,
        );
        // Local imports have fresh IDs. A conflict must abort the import.
        await db.into(db.libraryEntries).insert(entry);
      }
    });
    _changed();
  }

  /// Keep the feed, validator, pending IDs and the visible library entry in
  /// one transaction. Read the draft *after* filtering, including on retry.
  Future<({T result, bool added})?> commitFeed<T>({
    required Future<({LibraryDraft draft, T result})?> Function() storeContent,
    required bool allowInsert,
    LibraryGroup? group,
    String? title,
  }) async {
    await _ready();
    final saved = await db.transaction<({T result, bool added})?>(() async {
      final content = await storeContent();
      if (content == null) return null;
      final draft = content.draft;
      final added = await db.entryById(draft.sourceId) == null;
      if (added) {
        if (!allowInsert) throw StateError('Missing library entry');
        final wanted = title?.trim();
        await db
            .into(db.libraryEntries)
            .insert(
              _newEntry(
                draft,
                groupOverride: group == draft.group ? null : group,
                titleOverride:
                    wanted == null || wanted.isEmpty || wanted == draft.title
                    ? null
                    : wanted,
              ),
            );
      } else if (draft.kind == LibraryKind.course) {
        await db.updateEntry(
          draft.sourceId,
          LibraryEntriesCompanion(
            title: Value(draft.title),
            subtitle: Value(draft.subtitle),
            coverUrl: Value(draft.coverUrl),
            itemCount: Value(draft.itemCount),
            durationMs: Value(draft.durationMs),
          ),
        );
      }
      return (result: content.result, added: added);
    });
    if (saved != null) _changed();
    return saved;
  }

  Future<void> remove(String sourceId) async {
    await _ready();
    if (await db.deleteEntry(sourceId) > 0) _changed();
  }

  /// Library's Undo restores the saved playlist and its progress together.
  /// Ordinary removals have no undo state.
  Future<Future<void> Function()?> removePlaylistWithUndo(
    String sourceId,
  ) async {
    await _ready();
    final restore = await db.deletePlaylistWithUndo(sourceId);
    if (restore == null) return null;
    _changed();
    return () async {
      if (await restore()) _changed();
    };
  }

  /// Overrides the Practice/Talks classification; null returns to what the
  /// app detected.
  Future<void> setGroup(String sourceId, LibraryGroup? group) async {
    await _ready();
    await db.updateEntry(
      sourceId,
      LibraryEntriesCompanion(groupOverride: Value(group?.name)),
    );
    _changed();
  }

  /// Renames an entry in the library only; null or blank restores the title
  /// the source gave it.
  Future<void> setTitle(String sourceId, String? title) async {
    await _ready();
    final trimmed = title?.trim();
    await db.updateEntry(
      sourceId,
      LibraryEntriesCompanion(
        titleOverride: Value(
          trimmed == null || trimmed.isEmpty ? null : trimmed,
        ),
      ),
    );
    _changed();
  }

  /// Refreshes the stored snapshot, for example after a feed gained episodes.
  Future<void> updateSnapshot(
    String sourceId, {
    String? title,
    String? subtitle,
    String? coverUrl,
    int? itemCount,
    int? durationMs,
  }) async {
    await _ready();
    await db.updateEntry(
      sourceId,
      LibraryEntriesCompanion(
        title: Value.absentIfNull(title),
        subtitle: Value.absentIfNull(subtitle),
        coverUrl: Value.absentIfNull(coverUrl),
        itemCount: Value.absentIfNull(itemCount),
        durationMs: Value.absentIfNull(durationMs),
      ),
    );
    _changed();
  }

  /// Marks entries as just played, so they lead the library.
  Future<void> touchPlayed(Iterable<String> sourceIds) async {
    await _ready();
    final now = _clock();
    var touched = false;
    for (final id in sourceIds.toSet()) {
      if (await db.entryById(id) == null) continue;
      await db.updateEntry(
        id,
        LibraryEntriesCompanion(lastPlayedAt: Value(now)),
      );
      touched = true;
    }
    if (touched) _changed();
  }

  /// The effective group of [sourceId], or null when it is not in the
  /// library.
  Future<LibraryGroup?> groupOf(String sourceId) async =>
      (await entry(sourceId))?.group;

  LibraryEntry _entry(LibraryEntryRow row) => LibraryEntry(
    sourceId: row.sourceId,
    kind: LibraryKind.parse(row.kind),
    detectedGroup:
        LibraryGroup.tryParse(row.detectedGroup) ?? LibraryGroup.practice,
    groupOverride: LibraryGroup.tryParse(row.groupOverride),
    title: row.title,
    titleOverride: row.titleOverride,
    subtitle: row.subtitle,
    coverUrl: row.coverUrl,
    itemCount: row.itemCount,
    durationMs: row.durationMs,
    addedAt: row.addedAt,
    lastPlayedAt: row.lastPlayedAt,
  );

  // ---------------------------------------------------------------- labels

  /// Everything the user said about any entry, by content ID. Kept apart
  /// from the entries so it outlives removing one and any catalogue refresh.
  Future<Map<String, UserLabels>> userLabels() async {
    await _ready();
    final added = <String, Map<String, String>>{};
    final excluded = <String, Set<String>>{};
    for (final row in await db.allLabels()) {
      if (row.excluded) {
        (excluded[row.sourceId] ??= {}).add(row.label);
      } else {
        (added[row.sourceId] ??= {})[row.label] = row.display;
      }
    }
    return {
      for (final id in {...added.keys, ...excluded.keys})
        id: UserLabels(
          added: added[id] ?? const {},
          excluded: excluded[id] ?? const {},
        ),
    };
  }

  /// Puts a label on an entry. [label] is a curated category's ID, or the
  /// [customLabelKey] of a label of the user's own with its [display] text.
  Future<void> addLabel(String sourceId, String label, {String display = ''}) =>
      _putLabel(sourceId, label, display: display, excluded: false);

  /// Says an automatic category does not belong on an entry.
  Future<void> excludeCategory(String sourceId, String categoryId) =>
      _putLabel(sourceId, categoryId, excluded: true);

  /// Forgets what the user said about [label]: an added label goes, and an
  /// excluded category returns to whatever the app thinks.
  Future<void> clearLabel(String sourceId, String label) async {
    await _ready();
    if (await db.deleteLabel(sourceId, label) > 0) _changed();
  }

  Future<void> _putLabel(
    String sourceId,
    String label, {
    String display = '',
    required bool excluded,
  }) async {
    await _ready();
    if (label.isEmpty) return;
    await db.putLabel(
      LibraryLabelsCompanion.insert(
        sourceId: sourceId,
        label: label,
        display: Value(display.trim()),
        excluded: Value(excluded),
        createdAt: _clock(),
      ),
    );
    _changed();
  }

  // ------------------------------------------------------------- positions

  /// Within this much of the end a session counts as finished: there is
  /// nothing to resume.
  static const finishedWithin = Duration(seconds: 20);

  /// Shorter than this is just an opening, not a place to come back to.
  static const minimumResume = Duration(seconds: 10);

  Future<ResumePoint?> resumePoint(String trackId) async {
    await _ready();
    final row = await db.positionOf(trackId);
    return row == null ? null : _resume(row);
  }

  Future<Map<String, ResumePoint>> resumePoints(
    Iterable<String> trackIds,
  ) async {
    await _ready();
    if (trackIds.isEmpty) return const {};
    return {
      for (final row in await db.positionsOf(trackIds))
        row.trackId: _resume(row),
    };
  }

  /// Sessions the user left partway, most recently left first.
  Future<List<SavedPlace>> savedPlaces({int? limit}) async {
    await _ready();
    return [
      for (final row in await db.recentPositions(limit: limit))
        SavedPlace(
          trackId: row.trackId,
          point: _resume(row),
          updatedAt: row.updatedAt,
        ),
    ];
  }

  ResumePoint _resume(PlaybackPositionRow row) => ResumePoint(
    positionMs: row.positionMs,
    durationMs: row.durationMs,
    fileId: row.fileId,
  );

  /// Remembers where the user is. A position at the very start, or within
  /// [finishedWithin] of the end, is not worth resuming and clears the mark.
  ///
  /// Writes while playing pass `notify: false`, so lists are not re-read every
  /// few seconds; the pause or stop that follows notifies once.
  Future<void> savePosition(
    String trackId,
    int positionMs,
    int durationMs, {
    String fileId = '',
    bool notify = true,
  }) async {
    await _ready();
    final nearEnd =
        durationMs > 0 &&
        positionMs >= durationMs - finishedWithin.inMilliseconds;
    if (positionMs < minimumResume.inMilliseconds || nearEnd) {
      await db.clearPosition(trackId);
    } else {
      await db.savePosition(trackId, positionMs, durationMs, fileId: fileId);
    }
    if (notify) positionsRevision.value++;
  }

  Future<void> clearPosition(String trackId) async {
    await _ready();
    await db.clearPosition(trackId);
    positionsRevision.value++;
  }

  // ------------------------------------------------------- session context

  /// Remembers that [trackId] was opened from the course [courseId], so the
  /// session counts towards that course when it sits in several.
  Future<void> noteSessionContext(String trackId, String courseId) async {
    await _ready();
    await db.saveSessionContext(trackId, courseId);
  }

  /// A new start on an unsaved page must also forget any earlier origin.
  Future<void> startPlaylistOccurrence(PlaylistOccurrence key) async {
    await _ready();
    await db.saveSessionOccurrence(key, freshStart: true);
  }

  /// Record a particular playlist row when the caller knows the occurrence.
  Future<void> noteSessionOccurrence(PlaylistOccurrence key) async {
    await _ready();
    await db.saveSessionOccurrence(key);
  }

  /// Forgets the course [trackId] was opened from, so a session started from
  /// a surface with no course does not carry that course's autoplay and cue
  /// defaults.
  Future<void> clearSessionContext(String trackId) async {
    await _ready();
    await db.clearSessionContextOfTrack(trackId);
  }

  /// Records where a session is being opened from: the course [courseId], or
  /// from no course at all (search, a library row, a teacher page) when null.
  Future<void> noteSessionOrigin(String trackId, String? courseId) =>
      courseId == null
      ? clearSessionContext(trackId)
      : noteSessionContext(trackId, courseId);

  /// The course [trackId] was last opened from, if any.
  Future<String?> sessionContext(String trackId) async =>
      (await sessionOccurrence(trackId))?.courseId;

  /// Last opened row for navigation. A delayed playback receipt needs its
  /// own original key, since a subsequent open replaces this context.
  Future<PlaylistOccurrence?> sessionOccurrence(String trackId) async {
    await _ready();
    final row = await db.sessionContextOf(trackId);
    return row == null
        ? null
        : (courseId: row.courseId, trackId: trackId, ordinal: row.ordinal);
  }

  void dispose() {
    revision.dispose();
    positionsRevision.dispose();
  }
}
