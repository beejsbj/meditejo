import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:medito/services/library/playlist_occurrence.dart';
import 'package:medito/services/library/playlist_receipt.dart';

part 'library_database.g.dart';

/// What the user keeps. One row per thing in the library, whatever its
/// source: a Dharma Seed course or talk (`ds-…`), a teacher, or their own
/// imports (`lib-…`). The row holds a snapshot of the title and artwork so
/// the library draws instantly and offline; the content itself is read from
/// the source that owns the ID.
///
/// Kept apart from the Dharma Seed catalogue database on purpose: that file
/// is a replaceable copy of someone else's catalogue (and will be swapped for
/// a bundled snapshot), while this one is the user's own data.
@DataClassName('LibraryEntryRow')
@TableIndex(name: 'library_entries_added', columns: {#addedAt})
class LibraryEntries extends Table {
  /// The content ID: `ds-retreat-6689`, `ds-talk-99944`, `ds-teacher-210`,
  /// `lib-course-…`, `lib-track-…`.
  TextColumn get sourceId => text()();

  /// `course`, `single` or `teacher`.
  TextColumn get kind => text()();

  /// What the app detected: `practice` or `talks`.
  TextColumn get detectedGroup =>
      text().withDefault(const Constant('practice'))();

  /// The user's own classification, when they changed it.
  TextColumn get groupOverride => text().nullable()();

  TextColumn get title => text()();
  TextColumn get titleOverride => text().nullable()();
  TextColumn get subtitle => text().withDefault(const Constant(''))();
  TextColumn get coverUrl => text().withDefault(const Constant(''))();
  IntColumn get itemCount => integer().withDefault(const Constant(1))();
  IntColumn get durationMs => integer().withDefault(const Constant(0))();
  DateTimeColumn get addedAt => dateTime()();
  DateTimeColumn get lastPlayedAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {sourceId};
}

/// How far the user got in a session, for Resume. Written while playing,
/// cleared when the session is finished.
@DataClassName('PlaybackPositionRow')
class PlaybackPositions extends Table {
  TextColumn get trackId => text()();
  IntColumn get positionMs => integer()();

  // Stored with the position so browsing another copy cannot move Resume.
  TextColumn get originCourse => text().nullable()();
  IntColumn get originOrdinal => integer().withDefault(const Constant(0))();
  TextColumn get originOwner => text().nullable()();

  /// The audio file the position belongs to (a track can have several
  /// lengths); empty when unknown.
  TextColumn get fileId => text().withDefault(const Constant(''))();
  IntColumn get durationMs => integer().withDefault(const Constant(0))();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {trackId};
}

/// An imported course: a podcast feed or a set of local files.
@DataClassName('LibCourseRow')
class LibCourses extends Table {
  /// `lib-course-<hash>`; for a feed the hash is of the feed URL, so adding
  /// the same feed twice finds the first.
  TextColumn get id => text()();

  /// `feed` or `files`.
  TextColumn get origin => text()();
  TextColumn get title => text()();
  TextColumn get description => text().withDefault(const Constant(''))();
  TextColumn get author => text().withDefault(const Constant(''))();
  TextColumn get artworkUrl => text().withDefault(const Constant(''))();

  /// The feed URL for a feed; empty for files.
  TextColumn get feedUrl => text().withDefault(const Constant(''))();

  /// The feed's own web page, shown as the credit link.
  TextColumn get siteUrl => text().withDefault(const Constant(''))();
  TextColumn get licenseName => text().withDefault(const Constant(''))();
  TextColumn get licenseUrl => text().withDefault(const Constant(''))();

  /// `oldest` or `newest`: how episodes are listed. Oldest first is the
  /// default, so a course plays in the order it was made.
  TextColumn get episodeOrder => text().withDefault(const Constant('oldest'))();

  /// Whether the feed is re-read for new episodes now and then.
  BoolColumn get autoRefresh => boolean().withDefault(const Constant(true))();

  /// Caching validators from the last feed response.
  TextColumn get etag => text().nullable()();
  TextColumn get lastModified => text().nullable()();
  DateTimeColumn get lastCheckedAt => dateTime().nullable()();
  TextColumn get lastError => text().nullable()();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

/// One imported session: a feed episode, a URL, or a file in app storage.
@DataClassName('LibTrackRow')
@TableIndex(name: 'lib_tracks_course', columns: {#courseId, #ordinal})
class LibTracks extends Table {
  /// `lib-track-<hash>`.
  TextColumn get id => text()();

  /// The course this belongs to; null for a stand-alone single.
  TextColumn get courseId => text().nullable()();
  TextColumn get title => text()();
  TextColumn get description => text().withDefault(const Constant(''))();
  TextColumn get author => text().withDefault(const Constant(''))();
  TextColumn get artworkUrl => text().withDefault(const Constant(''))();

  /// A web address, or an absolute path inside app storage for a file.
  TextColumn get audioUrl => text()();
  BoolColumn get isLocalFile => boolean().withDefault(const Constant(false))();
  TextColumn get mimeType => text().withDefault(const Constant(''))();
  IntColumn get durationMs => integer().withDefault(const Constant(0))();

  /// The feed's own episode ID, to recognise it again on refresh.
  TextColumn get guid => text().withDefault(const Constant(''))();

  /// ISO date of publication; empty when unknown.
  TextColumn get publishedAt => text().withDefault(const Constant(''))();

  /// Rank in oldest-first order within the course.
  IntColumn get ordinal => integer().withDefault(const Constant(0))();

  /// Where the page for this session lives, for the credit link.
  TextColumn get pageUrl => text().withDefault(const Constant(''))();

  /// The licence a stand-alone episode carries from its feed. A session in a
  /// course reads the course's licence instead; these stay empty for it.
  TextColumn get licenseName => text().withDefault(const Constant(''))();
  TextColumn get licenseUrl => text().withDefault(const Constant(''))();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Small flags that belong to the library itself, such as "saves migrated".
class LibraryMeta extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

/// YouTube metadata only. Signed stream addresses never enter this database.
@DataClassName('YoutubeVideoRow')
class YoutubeVideos extends Table {
  TextColumn get videoId => text()();
  TextColumn get title => text()();
  TextColumn get uploader => text()();
  TextColumn get thumbnail => text()();
  TextColumn get description => text().withDefault(const Constant(''))();
  IntColumn get durationSeconds => integer()();

  /// The uploader's channel (`youtubeChannelKey`), empty when unknown.
  TextColumn get channelId => text().withDefault(const Constant(''))();

  /// When the video itself was last resolved, so its description is what
  /// YouTube says rather than a playlist's summary; null when it never was.
  DateTimeColumn get resolvedAt => dateTime().nullable()();

  /// Not to be looked up again before this, after a lookup that failed in
  /// a way that may pass (the extractor could not read it); null otherwise.
  DateTimeColumn get retryAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {videoId};
}

/// The ordered ID list preserves duplicates and permits a video in several
/// courses. A single-video course uses `single-<videoId>` as its playlist ID.
@DataClassName('YoutubePlaylistRow')
class YoutubePlaylists extends Table {
  TextColumn get playlistId => text()();
  TextColumn get title => text()();
  TextColumn get uploader => text()();
  TextColumn get thumbnail => text()();
  TextColumn get videoIds => text()();
  DateTimeColumn get lastCheckedAt => dateTime()();

  /// The playlist's own description, empty when it has none.
  TextColumn get description => text().withDefault(const Constant(''))();

  /// The owner's channel (`youtubeChannelKey`), empty when unknown.
  TextColumn get channelId => text().withDefault(const Constant(''))();

  @override
  Set<Column> get primaryKey => {playlistId};
}

/// A YouTube channel, shown as the teacher of its videos and playlists.
/// [channelId] is the channel's stable key (`UC…`, or an `@handle` when the
/// extractor gives only that); [avatar] and [description] fill in once the
/// channel's own page has been read ([checkedAt]).
@DataClassName('YoutubeChannelRow')
class YoutubeChannels extends Table {
  TextColumn get channelId => text()();
  TextColumn get url => text()();
  TextColumn get name => text().withDefault(const Constant(''))();
  TextColumn get avatar => text().withDefault(const Constant(''))();
  TextColumn get description => text().withDefault(const Constant(''))();
  DateTimeColumn get checkedAt => dateTime().nullable()();

  /// As for a video: not to be read again before this, after a failure that
  /// may pass.
  DateTimeColumn get retryAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {channelId};
}

/// A course the user made: an ordered list of sessions from any source
/// (`my-course-<random>`). Its Practice/Talks kind is the library entry's
/// group, since the course lives in the library and nowhere else.
@DataClassName('MyCourseRow')
class MyCourses extends Table {
  TextColumn get id => text()();
  TextColumn get title => text()();
  TextColumn get description => text().withDefault(const Constant(''))();

  /// The chosen cover: one of the items' artwork, or empty for generated art.
  TextColumn get coverUrl => text().withDefault(const Constant(''))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

/// One row of a personal course: a session reference (any source ID) or a
/// section heading ("Day 1"), in [position] order. A session row keeps a
/// snapshot of what it looked like, so the course still reads when the
/// session is gone upstream.
@DataClassName('MyCourseItemRow')
@TableIndex(name: 'my_course_items_order', columns: {#courseId, #position})
@TableIndex(name: 'my_course_items_item', columns: {#itemId})
class MyCourseItems extends Table {
  IntColumn get rowId => integer().autoIncrement()();
  TextColumn get courseId => text()();
  IntColumn get position => integer()();

  /// The session's own ID (`ds-talk-…`, `yt-video-…`, `lib-track-…`); empty
  /// for a heading.
  TextColumn get itemId => text().withDefault(const Constant(''))();

  /// The heading's text; empty for a session.
  TextColumn get heading => text().withDefault(const Constant(''))();
  TextColumn get title => text().withDefault(const Constant(''))();
  TextColumn get subtitle => text().withDefault(const Constant(''))();
  TextColumn get coverUrl => text().withDefault(const Constant(''))();
  IntColumn get durationMs => integer().withDefault(const Constant(0))();

  /// What the session is ("Guided Meditation", "YouTube"), for its row.
  TextColumn get kind => text().withDefault(const Constant(''))();

  /// Set when the owning source last said the session no longer exists.
  BoolColumn get unavailable => boolean().withDefault(const Constant(false))();
}

/// The course a session was last opened from, so Home's Continue and the
/// library's order follow the course the user is working through, not
/// whichever course the source says the session belongs to.
@DataClassName('SessionContextRow')
class SessionContexts extends Table {
  TextColumn get trackId => text()();
  TextColumn get courseId => text()();
  DateTimeColumn get updatedAt => dateTime()();
  IntColumn get ordinal => integer()
      .withDefault(const Constant(0))
      .check(const CustomExpression<bool>('ordinal >= 0'))();

  @override
  Set<Column> get primaryKey => {trackId};
}

/// Only repeats have their own check marks. Ordinal zero is still recorded
/// by track ID in the existing stats, including on upgrade.
@DataClassName('OccurrenceCompletionRow')
class OccurrenceCompletions extends Table {
  TextColumn get courseId => text()();
  TextColumn get trackId => text()();
  IntColumn get ordinal =>
      integer().check(const CustomExpression<bool>('ordinal > 0'))();

  @override
  Set<Column> get primaryKey => {courseId, trackId, ordinal};
}

/// What the user says an item is about. A row either adds a label to an
/// entry or, with [excluded], says an automatic category does not belong
/// there; the entry's effective labels are the automatic ones plus the adds,
/// minus the exclusions, so the user's word always outranks the guess.
///
/// [label] is a curated category's ID (`metta`) or, for a label of the
/// user's own, its folded text. Rows are keyed by the content ID, not by
/// anything in the Dharma Seed catalogue, so a refreshed catalogue never
/// touches them; removing an entry leaves its labels, so adding it back (or
/// Undo) finds them again.
@DataClassName('LibraryLabelRow')
@TableIndex(name: 'library_labels_label', columns: {#label})
class LibraryLabels extends Table {
  TextColumn get sourceId => text()();
  TextColumn get label => text()();

  /// The text as the user typed it, for a label of their own; empty for a
  /// curated category, which the catalogue names.
  TextColumn get display => text().withDefault(const Constant(''))();
  BoolColumn get excluded => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column> get primaryKey => {sourceId, label};
}

/// Redelivery after a lost ACK must not re-tick a manually cleared row.
@DataClassName('OccurrenceReceiptRow')
class OccurrenceReceipts extends Table {
  TextColumn get courseId => text()();
  TextColumn get receiptId => text()();

  @override
  Set<Column> get primaryKey => {courseId, receiptId};
}

/// Owned by the Undo callback until the snackbar expires. A later re-add or
/// session start can supersede the saved state even if it was cleared again.
class _PlaylistRemoval {
  _PlaylistRemoval(
    this.entry,
    this.origins,
    this.checks,
    this.versions,
    this.owner,
    this.receipts,
  );

  final LibraryEntryRow entry;
  final Map<String, SessionContextRow> origins;
  final List<OccurrenceCompletionRow> checks;
  final Map<String, String> versions;
  final String? owner;
  final List<OccurrenceReceiptRow> receipts;
  // An ACK can arrive while Undo is visible. A missing row consumes
  // the receipt without reserving a check against a later refresh.
  final lateReceipts = <String, PlaylistReceipt?>{};
  bool superseded = false;
}

@DriftDatabase(
  tables: [
    LibraryEntries,
    PlaybackPositions,
    LibCourses,
    LibTracks,
    LibraryMeta,
    YoutubeVideos,
    YoutubePlaylists,
    YoutubeChannels,
    MyCourses,
    MyCourseItems,
    SessionContexts,
    OccurrenceCompletions,
    OccurrenceReceipts,
    LibraryLabels,
  ],
)
class LibraryDatabase extends _$LibraryDatabase {
  LibraryDatabase(
    super.executor, {
    Future<String?> Function()? readBatchToken,
    Future<List<String>> Function()? readReceipts,
  }) : _readBatchToken = readBatchToken,
       _readReceipts = readReceipts;

  final Future<List<String>> Function()? _readReceipts;

  final Future<String?> Function()? _readBatchToken;

  /// The app's library file, opened on first query so constructing it touches
  /// no platform channel.
  factory LibraryDatabase.open({
    required Future<String?> Function() readBatchToken,
    required Future<List<String>> Function() readReceipts,
  }) => LibraryDatabase(
    LazyDatabase(() => driftDatabase(name: 'meditejo_library')),
    readBatchToken: readBatchToken,
    readReceipts: readReceipts,
  );

  @override
  int get schemaVersion => 8;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    beforeOpen: (_) async {
      if (_readBatchToken != null) await _recoverBatch();
    },
    // If the last step fails, an older library must be able to retry all
    // intervening versions too (including the v4 column additions).
    onUpgrade: (m, from, to) => transaction(() async {
      if (from < 2) {
        await m.createTable(youtubeVideos);
        await m.createTable(youtubePlaylists);
      }
      if (from < 3) {
        await m.createTable(myCourses);
        await m.createTable(myCourseItems);
        // Drift stamps the version after this transaction commits. Retry
        // safely if an interruption left the previous version on disk.
        for (final index in [myCourseItemsOrder, myCourseItemsItem]) {
          if (!await _hasIndex(index.entityName)) await m.createIndex(index);
        }
        await m.createTable(sessionContexts);
      }
      if (from < 4) {
        for (final column in [libTracks.licenseName, libTracks.licenseUrl]) {
          if (!await _hasColumn(libTracks.actualTableName, column.name)) {
            await m.addColumn(libTracks, column);
          }
        }
      }
      if (from < 5 && !await _hasTable('library_labels')) {
        // A file that already has the table (a build of this branch from
        // before schema 4 was taken) only needs its version moved.
        await m.createTable(libraryLabels);
        await m.createIndex(libraryLabelsLabel);
      }
      if (from < 6) {
        // YouTube channels as teachers, and the descriptions a playlist's
        // rows leave out. A table created above, in this same upgrade,
        // already has these columns.
        for (final (table, column) in <(TableInfo, GeneratedColumn)>[
          (youtubeVideos, youtubeVideos.channelId),
          (youtubeVideos, youtubeVideos.resolvedAt),
          (youtubeVideos, youtubeVideos.retryAt),
          (youtubePlaylists, youtubePlaylists.description),
          (youtubePlaylists, youtubePlaylists.channelId),
        ]) {
          if (await _hasTable(table.actualTableName) &&
              !await _hasColumn(table.actualTableName, column.name)) {
            await m.addColumn(table, column);
          }
        }
        await m.createTable(youtubeChannels);
        // A video that already has a description was resolved by an
        // earlier version: it is not looked up again, so the first launch
        // after the upgrade does not re-read the whole library.
        if (await _hasTable(youtubeVideos.actualTableName)) {
          await customUpdate(
            "UPDATE youtube_videos SET resolved_at = ? "
            "WHERE description <> '' AND resolved_at IS NULL",
            variables: [Variable<DateTime>(DateTime.now())],
            updates: {youtubeVideos},
          );
        }
      }
      if (from < 7) {
        // Upgrades from before v3 already created today's context table.
        final table = sessionContexts.actualTableName;
        if (!await _hasTable(table)) {
          await m.createTable(sessionContexts);
        } else if (!await _hasColumn(table, sessionContexts.ordinal.name)) {
          await m.addColumn(sessionContexts, sessionContexts.ordinal);
        }
        if (!await _hasTable(occurrenceCompletions.actualTableName)) {
          await m.createTable(occurrenceCompletions);
        }
      }
      if (from < 8 && !await _hasTable(occurrenceReceipts.actualTableName)) {
        await m.createTable(occurrenceReceipts);
      }
      if (from < 8) {
        final table = playbackPositions.actualTableName;
        if (!await _hasTable(table)) {
          await m.createTable(playbackPositions);
        } else if (!await _hasColumn(
          table,
          playbackPositions.originCourse.name,
        )) {
          await m.addColumn(playbackPositions, playbackPositions.originCourse);
          await m.addColumn(playbackPositions, playbackPositions.originOrdinal);
          await m.addColumn(playbackPositions, playbackPositions.originOwner);
          // Before v8 only the last-opened origin was available. Snapshot
          // it once at upgrade. Later navigation never changes the bookmark.
          await customStatement('''
            UPDATE playback_positions SET (origin_course, origin_ordinal) =
              (SELECT course_id, ordinal FROM session_contexts
               WHERE session_contexts.track_id = playback_positions.track_id)
            WHERE track_id IN (SELECT track_id FROM session_contexts)
          ''');
          await customStatement(
            "UPDATE playback_positions SET origin_course = '' WHERE origin_course IS NULL",
          );
          final courses = await customSelect(
            "SELECT DISTINCT origin_course FROM playback_positions WHERE origin_course LIKE 'yt-playlist-%'",
          ).get();
          for (final row in courses) {
            final course = row.read<String>('origin_course');
            final owner = await playlistOwner(course);
            await (update(playbackPositions)
                  ..where((p) => p.originCourse.equals(course)))
                .write(PlaybackPositionsCompanion(originOwner: Value(owner)));
          }
        }
      }
    }),
  );

  Future<bool> _hasColumn(String table, String column) async =>
      (await customSelect(
        'SELECT 1 FROM pragma_table_info(?) WHERE name = ?',
        variables: [Variable.withString(table), Variable.withString(column)],
      ).get()).isNotEmpty;

  Future<bool> _hasTable(String name) async => (await customSelect(
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
    variables: [Variable.withString(name)],
  ).get()).isNotEmpty;

  Future<bool> _hasIndex(String name) async => (await customSelect(
    "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?",
    variables: [Variable.withString(name)],
  ).get()).isNotEmpty;

  Future<YoutubeVideoRow?> youtubeVideo(String id) => (select(
    youtubeVideos,
  )..where((v) => v.videoId.equals(id))).getSingleOrNull();

  Future<YoutubePlaylistRow?> youtubePlaylist(String id) => (select(
    youtubePlaylists,
  )..where((p) => p.playlistId.equals(id))).getSingleOrNull();

  Future<List<YoutubePlaylistRow>> youtubeCourses() =>
      select(youtubePlaylists).get();

  Future<List<YoutubeVideoRow>> youtubeSessions() =>
      select(youtubeVideos).get();

  Future<YoutubeChannelRow?> youtubeChannel(String id) => (select(
    youtubeChannels,
  )..where((c) => c.channelId.equals(id))).getSingleOrNull();

  // ---------------------------------------------------------------- meta

  Future<String?> metaValue(String key) async => (await (select(
    libraryMeta,
  )..where((m) => m.key.equals(key))).getSingleOrNull())?.value;

  Future<void> setMeta(String key, String value) => into(
    libraryMeta,
  ).insertOnConflictUpdate(LibraryMetaCompanion.insert(key: key, value: value));

  // ------------------------------------------------------------- entries

  Future<List<LibraryEntryRow>> allEntries() => select(libraryEntries).get();

  Future<LibraryEntryRow?> entryById(String sourceId) => (select(
    libraryEntries,
  )..where((e) => e.sourceId.equals(sourceId))).getSingleOrNull();

  Future<void> insertEntry(LibraryEntriesCompanion entry) async {
    await into(libraryEntries).insert(entry, mode: InsertMode.insertOrIgnore);
  }

  // A re-add already blocks Undo while the row exists. Only supersede
  // earlier snapshots once a subsequent removal has actually committed.
  // A rolled-back insert must leave the original Undo usable.
  void _supersedeRemovals(String sourceId) {
    for (final ref in _removals) {
      final removal = ref.target;
      if (removal != null && removal.entry.sourceId == sourceId) {
        removal.superseded = true;
      }
    }
  }

  Future<int> deleteEntry(String sourceId) async {
    if (!sourceId.startsWith('yt-playlist-')) return _deleteEntry(sourceId);
    final deleted = await _playlistEdit(
      () => transaction(() => _deletePlaylist(sourceId)),
    );
    if (deleted > 0) _supersedeRemovals(sourceId);
    return deleted;
  }

  Future<int> _deleteEntry(String sourceId) =>
      (delete(libraryEntries)..where((e) => e.sourceId.equals(sourceId))).go();

  Future<int> _deletePlaylist(String sourceId) async {
    final removed = await _deleteEntry(sourceId);
    if (removed > 0) {
      await (delete(
        occurrenceCompletions,
      )..where((c) => c.courseId.equals(sourceId))).go();
      await (delete(
        occurrenceReceipts,
      )..where((r) => r.courseId.equals(sourceId))).go();
      await (delete(
        libraryMeta,
      )..where((m) => m.key.equals(_ownerKey(sourceId)))).go();
      await clearSessionContextsOf(sourceId);
    }
    return removed;
  }

  final _removals = <WeakReference<_PlaylistRemoval>>[];

  /// Capture exactly the rows removed by this transaction. Only the UI's
  /// callback owns them, so dismissing Undo leaves no persistent backup.
  Future<Future<bool> Function()?> deletePlaylistWithUndo(String id) =>
      _playlistEdit(() => _removePlaylistWithUndo(id));

  Future<Future<bool> Function()?> _removePlaylistWithUndo(String id) async {
    if (!id.startsWith('yt-playlist-')) throw ArgumentError.value(id);
    final removal = await transaction(() async {
      final entry = await entryById(id);
      if (entry == null) return null;
      final origins = await (select(
        sessionContexts,
      )..where((c) => c.courseId.equals(id))).get();
      final checks = await (select(
        occurrenceCompletions,
      )..where((c) => c.courseId.equals(id))).get();
      final owner = await metaValue(_ownerKey(id));
      final receipts = await (select(
        occurrenceReceipts,
      )..where((r) => r.courseId.equals(id))).get();
      if (await _deletePlaylist(id) == 0) return null;
      return _PlaylistRemoval(
        entry,
        {for (final row in origins) row.trackId: row},
        checks,
        await _copyVersions(id),
        owner,
        receipts,
      );
    });
    if (removal == null) return null;
    _supersedeRemovals(id);
    _removals.removeWhere((ref) => ref.target?.superseded ?? true);
    _removals.add(WeakReference(removal));
    return () => _playlistEdit(() async {
      final restored = await transaction(() async {
        if (removal.superseded || await entryById(id) != null) return false;
        // A source refresh can replace a copy while Undo holds its check.
        final versions = await _copyVersions(id);
        final playlist = await youtubePlaylist(
          id.substring('yt-playlist-'.length),
        );
        final counts = playlist == null
            ? null
            : _videoCounts(playlist.videoIds);
        bool survives(OccurrenceCompletionRow row) {
          final key = '${row.trackId}:${row.ordinal}';
          return removal.versions[key] == versions[key] &&
              (counts == null || row.ordinal < (counts[row.trackId] ?? 0));
        }

        await into(libraryEntries).insert(removal.entry);
        await batch((b) {
          if (removal.owner case final owner?) {
            b.insert(
              libraryMeta,
              LibraryMetaCompanion.insert(key: _ownerKey(id), value: owner),
            );
          }
          b.insertAll(occurrenceReceipts, removal.receipts);
          for (final receiptId in removal.lateReceipts.keys) {
            b.insert(
              occurrenceReceipts,
              OccurrenceReceiptsCompanion.insert(
                courseId: id,
                receiptId: receiptId,
              ),
            );
          }
          b.insertAll(occurrenceCompletions, removal.checks.where(survives));
          b.insertAll(
            sessionContexts,
            removal.origins.values,
            mode: InsertMode.insertOrIgnore,
          );
        });
        for (final receipt in removal.lateReceipts.values) {
          if (receipt != null &&
              receipt.owner == await _rowOwner(receipt.row, removal.owner) &&
              await containsPlaylistRows([receipt.row])) {
            await setOccurrenceCompleted(receipt.row, completed: true);
          }
        }
        return true;
      });
      // Consume Undo only after a successful commit.
      removal.superseded = true;
      return restored;
    });
  }

  // A direct start explicitly clears the origin. Checking for a conflicting
  // row on Undo alone would silently reinstate the old course in that case.
  // These navigation writes must run outside a caller-owned transaction.
  // Rolling back an outer transaction cannot restore an in-memory snapshot.
  void _forgetRemovedOrigin(String trackId) {
    for (final ref in _removals) {
      ref.target?.origins.remove(trackId);
    }
  }

  Future<void> updateEntry(String sourceId, LibraryEntriesCompanion changes) =>
      (update(
        libraryEntries,
      )..where((e) => e.sourceId.equals(sourceId))).write(changes);

  // -------------------------------------------------------------- labels

  Future<List<LibraryLabelRow>> allLabels() => select(libraryLabels).get();

  Future<void> putLabel(LibraryLabelsCompanion label) =>
      into(libraryLabels).insertOnConflictUpdate(label);

  Future<int> deleteLabel(String sourceId, String label) => (delete(
    libraryLabels,
  )..where((l) => l.sourceId.equals(sourceId) & l.label.equals(label))).go();

  // ----------------------------------------------------------- positions

  Future<PlaybackPositionRow?> positionOf(String trackId) => (select(
    playbackPositions,
  )..where((p) => p.trackId.equals(trackId))).getSingleOrNull();

  /// Resume still has one position per recording. Its opened row tells
  /// Continue which copy to offer, even when the first is already checked.
  Future<List<PlaybackPositionRow>> recentPositions({int? limit}) {
    final query = select(playbackPositions)
      ..orderBy([(p) => OrderingTerm.desc(p.updatedAt)]);
    if (limit != null) query.limit(limit);
    return query.get();
  }

  Future<PlaylistOccurrence?> positionOrigin(
    PlaybackPositionRow position,
  ) async {
    // Rows saved before the snapshot existed can still use a personal
    // course's context. New writes use an empty string for a direct start.
    final previous = position.originCourse == null
        ? await sessionContextOf(position.trackId)
        : null;
    final course = position.originCourse ?? previous?.courseId;
    if (course == null || course.isEmpty) return null;
    if (course.startsWith('yt-playlist-') &&
        (position.originOwner == null ||
            await metaValue(_ownerKey(course)) != position.originOwner)) {
      return null;
    }
    return (
      courseId: course,
      trackId: position.trackId,
      ordinal: previous?.ordinal ?? position.originOrdinal,
    );
  }

  Future<List<PlaybackPositionRow>> positionsOf(Iterable<String> trackIds) =>
      (select(playbackPositions)..where((p) => p.trackId.isIn(trackIds))).get();

  Future<void> savePosition(
    String trackId,
    int positionMs,
    int durationMs, {
    String fileId = '',
    String? completionTarget,
  }) => transaction(() async {
    // The native player knows which row is actually playing. An unscoped
    // video sends an empty target, even if a stale details page is open.
    final receipt = PlaylistReceipt.decode(completionTarget);
    final captured = receipt?.row.trackId == trackId ? receipt : null;
    final current = captured == null ? await sessionContextOf(trackId) : null;
    // A video in a personal course has no YouTube playlist receipt. Keep
    // that course, but never infer a repeat from unrelated navigation.
    final origin =
        completionTarget != null &&
            current?.courseId.startsWith('yt-playlist-') == true
        ? null
        : current;
    final course = captured?.row.courseId ?? origin?.courseId;
    final ordinal = captured?.row.ordinal ?? origin?.ordinal ?? 0;
    final owner = captured != null
        ? captured.courseOwner
        : (course != null ? await playlistOwner(course) : null);
    await into(playbackPositions).insertOnConflictUpdate(
      PlaybackPositionsCompanion.insert(
        trackId: trackId,
        fileId: Value(fileId),
        positionMs: positionMs,
        durationMs: Value(durationMs),
        updatedAt: DateTime.now(),
        originCourse: Value(course ?? ''),
        originOrdinal: Value(ordinal),
        originOwner: Value(owner),
      ),
    );
  });

  Future<void> clearPosition(String trackId) =>
      (delete(playbackPositions)..where((p) => p.trackId.equals(trackId))).go();

  // ------------------------------------------------------ session context

  Future<SessionContextRow?> sessionContextOf(String trackId) => (select(
    sessionContexts,
  )..where((c) => c.trackId.equals(trackId))).getSingleOrNull();

  Future<void> saveSessionContext(String trackId, String courseId) async {
    // Existing route and playback callers also open the first occurrence.
    if (courseId.startsWith('yt-playlist-') &&
        trackId.startsWith('yt-video-')) {
      await saveSessionOccurrence((
        courseId: courseId,
        trackId: trackId,
        ordinal: 0,
      ));
      return;
    }
    await _writeSessionContext(trackId, courseId, 0);
    _forgetRemovedOrigin(trackId);
  }

  Future<void> saveSessionOccurrence(
    PlaylistOccurrence key, {
    bool freshStart = false,
  }) async {
    if (!key.courseId.startsWith('yt-playlist-') ||
        !key.trackId.startsWith('yt-video-')) {
      throw ArgumentError.value(key);
    }
    final saved = await transaction(() async {
      if ((await entryById(key.courseId))?.kind != 'course') {
        // Starting from an unsaved page is a direct start. Ignore a late
        // write from a removed course without losing a newer origin.
        if (!freshStart) return false;
        await _deleteSessionContext(key.trackId);
        return true;
      }
      await _writeSessionContext(key.trackId, key.courseId, key.ordinal);
      return true;
    });
    if (saved) _forgetRemovedOrigin(key.trackId);
  }

  Future<void> _writeSessionContext(
    String trackId,
    String courseId,
    int ordinal,
  ) => into(sessionContexts).insertOnConflictUpdate(
    SessionContextsCompanion.insert(
      trackId: trackId,
      courseId: courseId,
      // Supply zero explicitly to reset a previous repeat on upsert.
      ordinal: Value(ordinal),
      updatedAt: DateTime.now(),
    ),
  );

  Future<void> clearSessionContextOfTrack(String trackId) async {
    await _deleteSessionContext(trackId);
    _forgetRemovedOrigin(trackId);
  }

  Future<int> _deleteSessionContext(String trackId) =>
      (delete(sessionContexts)..where((c) => c.trackId.equals(trackId))).go();

  Future<void> clearSessionContextsOf(String courseId) =>
      (delete(sessionContexts)..where((c) => c.courseId.equals(courseId))).go();

  // --------------------------------------------------- playlist repeats

  // Mark all touches two stores. Commit the intended repeats first as a
  // private journal, then include its token in the shared stats write.
  // Deleting the journal commits with the repeats. After an interruption
  // only a matching stats token authorizes finishing that transaction.
  static const _batchKey = 'pending-playlist-checks';
  Future<void> _batchTail = Future<void>.value();

  Future<void> _clearBatch() =>
      (delete(libraryMeta)..where((m) => m.key.equals(_batchKey))).go();

  // A stats write can succeed while the matching SQLite receipt fails.
  // On a manual clear, consume those exact credits too. A later replay
  // must not check the row again. Never guess ordering from the clock.
  Future<List<String>> _pendingCredits(
    String course,
    String owner,
    Set<PlaylistOccurrence> rows,
  ) async {
    final credits = await _readReceipts?.call();
    if (credits == null || credits.isEmpty) return [];
    final pending = <String>{};
    for (final id in credits) {
      if (!id.contains('@playlist-v1:')) continue;
      try {
        if (jsonDecode(id) case ['completion', String target, int _]) {
          final receipt = PlaylistReceipt.decode(target);
          if (receipt != null &&
              receipt.courseOwner == owner &&
              rows.contains(receipt.row)) {
            pending.add(id);
          }
        }
      } on FormatException {
        // Legacy receipt IDs may be opaque.
      }
    }
    if (pending.isNotEmpty) {
      final saved = await (select(
        occurrenceReceipts,
      )..where((r) => r.courseId.equals(course))).get();
      pending.removeAll(saved.map((r) => r.receiptId));
    }
    return pending.toList();
  }

  Future<void> _consumeCredits(String course, Iterable<String> pending) async {
    for (final id in pending) {
      await into(occurrenceReceipts).insert(
        OccurrenceReceiptsCompanion.insert(courseId: course, receiptId: id),
        mode: InsertMode.insertOrIgnore,
      );
    }
  }

  Future<bool> _recoverBatch() => transaction(() async {
    final raw = await metaValue(_batchKey);
    if (raw == null) return false;
    final [
      String token,
      String course,
      String owner,
      bool checked,
      List rows,
      ...pending,
    ] = jsonDecode(raw) as List;
    final saved =
        token == await _readBatchToken?.call() &&
        owner == await metaValue(_ownerKey(course));
    if (saved) {
      await _consumeCredits(course, pending.cast<String>());
      for (final row in rows) {
        final [String track, int ordinal] = row as List;
        await setOccurrenceCompleted((
          courseId: course,
          trackId: track,
          ordinal: ordinal,
        ), completed: checked);
      }
    }
    await _clearBatch();
    return saved;
  });

  // Preserve submission order across the gap between journal and commit.
  // A later clear, receipt or removal must see a settled Mark all.
  Future<T> _playlistEdit<T>(Future<T> Function() edit) {
    final operation = _batchTail.then((_) async {
      await _recoverBatch();
      return edit();
    });
    _batchTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  // Settle a pending Mark all before a source write can reuse an ordinal.
  Future<void> playlistTransaction(Future<void> Function() write) =>
      _playlistEdit(() => transaction(write));

  Future<bool> markPlaylistBatch(
    List<PlaylistOccurrence> rows,
    bool completed,
    Future<void> Function(String? token)? saveShared,
  ) => _playlistEdit(() async {
    final course = rows.first.courseId;
    final repeats = rows.where((row) => row.ordinal > 0).toList();
    final shared = repeats.length != rows.length;
    if (shared && saveShared == null) return false;
    final mixed = repeats.isNotEmpty && shared;
    String? owner;
    String? token;
    var pending = <String>[];
    if (mixed || (!completed && repeats.isNotEmpty)) {
      owner = await playlistOwner(course);
      if (owner == null || !await containsPlaylistRows(rows)) return false;
      if (!completed) {
        pending = await _pendingCredits(course, owner, repeats.toSet());
      }
    }
    if (mixed) {
      token = await _newToken();
      await setMeta(
        _batchKey,
        jsonEncode([
          token,
          course,
          owner,
          completed,
          [
            for (final row in repeats) [row.trackId, row.ordinal],
          ],
          ...pending,
        ]),
      );
    }
    try {
      return await transaction(() async {
        if ((owner != null && owner != await metaValue(_ownerKey(course))) ||
            (repeats.isNotEmpty &&
                (await entryById(course))?.kind != 'course') ||
            !await containsPlaylistRows(rows)) {
          if (mixed) await _clearBatch();
          return false;
        }
        await _consumeCredits(course, pending);
        for (final key in repeats) {
          await setOccurrenceCompleted(key, completed: completed);
        }
        await saveShared?.call(token);
        if (mixed) await _clearBatch();
        return true;
      });
    } catch (_) {
      if (mixed && await _recoverBatch()) return true;
      rethrow;
    }
  });

  Future<String> _newToken() async {
    final row = await customSelect(
      'SELECT hex(randomblob(16)) AS owner',
    ).getSingle();
    return row.read<String>('owner');
  }

  String _ownerKey(String courseId) => 'playlist-owner:$courseId';

  /// One identity per saved incarnation. A same-ID remove and re-add in
  /// the same second cannot be distinguished by the added-at timestamp.
  Future<String?> playlistOwner(String courseId) => transaction(() async {
    if (!courseId.startsWith('yt-playlist-') ||
        (await entryById(courseId))?.kind != 'course') {
      return null;
    }
    final key = _ownerKey(courseId);
    final existing = await metaValue(key);
    if (existing != null) return existing;
    final owner = await _newToken();
    await setMeta(key, owner);
    return owner;
  });

  /// Use the persisted source order, even if TrackView or the cue scope
  /// still sees the old playlist. A/B has the same parent for A as A/B/A.
  Future<bool> containsPlaylistRows(List<PlaylistOccurrence> rows) async {
    if (rows.isEmpty) return true;
    final course = rows.first.courseId;
    if (!course.startsWith('yt-playlist-')) return false;
    final playlist = await youtubePlaylist(
      course.substring('yt-playlist-'.length),
    );
    if (playlist == null) return false;
    final counts = _videoCounts(playlist.videoIds);
    return rows.every(
      (key) =>
          key.courseId == course &&
          key.ordinal >= 0 &&
          key.ordinal < (counts[key.trackId] ?? 0),
    );
  }

  Map<String, int> _videoCounts(String source) {
    final counts = <String, int>{};
    try {
      final ids = jsonDecode(source);
      if (ids is! List) return {};
      for (final id in ids) {
        if (id is! String) return {};
        counts.update('yt-video-$id', (n) => n + 1, ifAbsent: () => 1);
      }
    } on FormatException {
      return {};
    }
    return counts;
  }

  // These tokens describe the cached source list, independent of a save or
  // Undo. Keep only repeated rows still in that list, never past receipts.
  String _copyKey(PlaylistOccurrence row) => '${row.trackId}:${row.ordinal}';

  Future<Map<String, String>> _copyVersions(String course) async {
    final raw = await metaValue('playlist-copies:$course');
    return raw == null ? {} : (jsonDecode(raw) as Map).cast<String, String>();
  }

  /// Run inside the source refresh transaction. A receipt can still be in
  /// the native queue before either stats or its SQLite ACK was saved. A new
  /// copy must not accept that receipt, even when its ordinal is reused.
  Future<void> preparePlaylistRefresh(String id, List<String> videoIds) async {
    final before = await youtubePlaylist(id);
    if (before == null || before.videoIds == jsonEncode(videoIds)) return;
    final course = 'yt-playlist-$id';
    final counts = _videoCounts(before.videoIds);
    final versions = await _copyVersions(course);
    final next = <String, String>{};
    final rows = playlistOccurrences(
      course,
      videoIds.map((id) => 'yt-video-$id'),
    );
    // Keep earned listening time and receipt tombstones. Only the check
    // belongs to the vanished ordinal. The caller commits the list with it.
    final missing = await completedOccurrences(course);
    String? token;
    for (final row in rows) {
      if (row.ordinal == 0) continue;
      final key = _copyKey(row);
      if (row.ordinal >= (counts[row.trackId] ?? 0)) {
        next[key] = token ??= await _newToken();
      } else {
        missing.remove(row);
        if (versions[key] case final existing?) next[key] = existing;
      }
    }
    for (final row in missing) {
      await setOccurrenceCompleted(row, completed: false);
    }
    if (token != null || next.length != versions.length) {
      await setMeta('playlist-copies:$course', jsonEncode(next));
    }
  }

  Future<String?> _rowOwner(PlaylistOccurrence row, String? owner) async {
    if (owner == null || row.ordinal == 0) return owner;
    final version = (await _copyVersions(row.courseId))[_copyKey(row)];
    return version == null ? owner : '$owner:$version';
  }

  Future<String> capturePlaylistTarget(
    PlaylistOccurrence key, {
    required String kind,
  }) => transaction(() async {
    if (key.ordinal > 0 && !await containsPlaylistRows([key])) {
      return PlaylistReceipt.creditOnly(key.trackId);
    }
    final owner = await _rowOwner(key, await playlistOwner(key.courseId));
    return PlaylistReceipt(key, owner, kind: kind).encode();
  });

  /// Called after the durable stats write, even on a stats replay. If this
  /// transaction fails the sender retains the receipt for another attempt.
  Future<void> applyOccurrenceReceipt(
    PlaylistOccurrence key,
    String owner,
    String receiptId,
  ) => _playlistEdit(() => _applyReceipt(key, owner, receiptId));

  Future<void> _applyReceipt(
    PlaylistOccurrence key,
    String owner,
    String receiptId,
  ) => transaction(() async {
    final current = await metaValue(_ownerKey(key.courseId));
    if (current == null) {
      for (final ref in _removals) {
        final removal = ref.target;
        if (removal == null ||
            removal.superseded ||
            removal.entry.sourceId != key.courseId ||
            await _rowOwner(key, removal.owner) != owner) {
          continue;
        }
        if (!removal.lateReceipts.containsKey(receiptId) &&
            !removal.receipts.any((r) => r.receiptId == receiptId)) {
          removal.lateReceipts[receiptId] = await containsPlaylistRows([key])
              ? PlaylistReceipt(key, owner)
              : null;
        }
        break;
      }
      return;
    }
    if (await _rowOwner(key, current) != owner) return;
    final previous =
        await (select(occurrenceReceipts)..where(
              (r) =>
                  r.courseId.equals(key.courseId) &
                  r.receiptId.equals(receiptId),
            ))
            .getSingleOrNull();
    if (previous != null) return;
    // A refresh may have removed just this copy during playback. Consume
    // the receipt even then, so a replay cannot tick a later addition.
    if (await containsPlaylistRows([key])) {
      await setOccurrenceCompleted(key, completed: true);
    }
    await into(occurrenceReceipts).insert(
      OccurrenceReceiptsCompanion.insert(
        courseId: key.courseId,
        receiptId: receiptId,
      ),
    );
  });

  Future<Set<PlaylistOccurrence>> completedOccurrences(String courseId) async {
    final rows = await (select(
      occurrenceCompletions,
    )..where((c) => c.courseId.equals(courseId))).get();
    return {
      for (final row in rows)
        (courseId: row.courseId, trackId: row.trackId, ordinal: row.ordinal),
    };
  }

  /// One live set for every reader, including changes from playback,
  /// removal and Undo. Only later copies have rows here.
  Stream<Set<PlaylistOccurrence>> watchCompletedOccurrences() =>
      select(occurrenceCompletions).watch().map(
        (rows) => {
          for (final row in rows)
            (
              courseId: row.courseId,
              trackId: row.trackId,
              ordinal: row.ordinal,
            ),
        },
      );

  /// A late write must not recreate progress after the playlist was removed.
  /// Reject writes while the playlist is absent. A later re-add needs a
  /// separate saved-playlist identity before accepting delayed receipts.
  Future<void> setOccurrenceCompleted(
    PlaylistOccurrence key, {
    required bool completed,
  }) async {
    final (:courseId, :trackId, :ordinal) = key;
    if (ordinal <= 0 ||
        !courseId.startsWith('yt-playlist-') ||
        !trackId.startsWith('yt-video-')) {
      throw ArgumentError.value(
        key,
        'key',
        'Expected a repeated playlist video',
      );
    }
    if (!completed) {
      await (delete(occurrenceCompletions)..where(
            (c) =>
                c.courseId.equals(courseId) &
                c.trackId.equals(trackId) &
                c.ordinal.equals(ordinal),
          ))
          .go();
      return;
    }
    await transaction(() async {
      if ((await entryById(courseId))?.kind != 'course') return;
      await into(occurrenceCompletions).insert(
        OccurrenceCompletionsCompanion.insert(
          courseId: courseId,
          trackId: trackId,
          ordinal: ordinal,
        ),
        mode: InsertMode.insertOrIgnore,
      );
    });
  }

  // ------------------------------------------------------ imported content

  Future<LibCourseRow?> courseById(String id) =>
      (select(libCourses)..where((c) => c.id.equals(id))).getSingleOrNull();

  Future<List<LibCourseRow>> allCourses() => (select(
    libCourses,
  )..orderBy([(c) => OrderingTerm.desc(c.createdAt)])).get();

  Future<List<LibCourseRow>> feedsToRefresh() => (select(
    libCourses,
  )..where((c) => c.origin.equals('feed') & c.autoRefresh.equals(true))).get();

  Future<LibTrackRow?> trackById(String id) =>
      (select(libTracks)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<List<LibTrackRow>> tracksOfCourse(String courseId) =>
      (select(libTracks)
            ..where((t) => t.courseId.equals(courseId))
            ..orderBy([
              (t) => OrderingTerm.asc(t.ordinal),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();

  Future<List<LibTrackRow>> allTracks() => select(libTracks).get();

  Future<Set<String>> trackIdsOfCourse(String courseId) async => {
    for (final row in await tracksOfCourse(courseId)) row.id,
  };

  Future<void> upsertCourse(LibCoursesCompanion course) =>
      into(libCourses).insertOnConflictUpdate(course);

  Future<void> updateCourse(String id, LibCoursesCompanion changes) =>
      (update(libCourses)..where((c) => c.id.equals(id))).write(changes);

  Future<void> upsertTrack(LibTracksCompanion track) =>
      into(libTracks).insertOnConflictUpdate(track);

  Future<void> updateTrack(String id, LibTracksCompanion changes) =>
      (update(libTracks)..where((t) => t.id.equals(id))).write(changes);

  /// Removes an imported course with its sessions and their positions.
  /// Returns the audio paths of local files, for the caller to delete.
  Future<List<String>> deleteCourse(String id) => transaction(() async {
    final tracks = await tracksOfCourse(id);
    await (delete(
      playbackPositions,
    )..where((p) => p.trackId.isIn(tracks.map((t) => t.id)))).go();
    await (delete(libTracks)..where((t) => t.courseId.equals(id))).go();
    await (delete(libCourses)..where((c) => c.id.equals(id))).go();
    return [
      for (final t in tracks)
        if (t.isLocalFile) t.audioUrl,
    ];
  });

  /// Removes an imported single. Returns its local path, if it is a file.
  Future<String?> deleteTrack(String id) => transaction(() async {
    final track = await trackById(id);
    await clearPosition(id);
    await (delete(libTracks)..where((t) => t.id.equals(id))).go();
    return track != null && track.isLocalFile ? track.audioUrl : null;
  });
}
