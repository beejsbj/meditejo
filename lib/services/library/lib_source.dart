import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/models/attribution/source_attribution.dart';
import 'package:medito/models/explore/track_search_model.dart';
import 'package:medito/models/pack/pack_model.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/services/content/content_source.dart';
import 'package:medito/services/library/feed_identity.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/local_catalogue.dart';
import 'package:medito/utils/logger.dart';
import 'package:medito/utils/utils.dart' show audioFileName;
import 'package:path/path.dart' as p;

/// The user's own imports as a [ContentSource]: a feed or a set of files is a
/// course (a pack whose sessions are its episodes or files), and a URL or a
/// file on its own is a single (a track). PackView, the player, downloads,
/// pins and completion work on these exactly as on any other source.
///
/// The library entry, not this source, says whether something is *kept*;
/// this holds the content behind the entries. Adding to the library is saving
/// ([SavableContentSource]), and removing deletes the content and any file
/// copied into app storage.
class LibSource
    implements ContentSource, SavableContentSource, ParentedContentSource {
  LibSource({
    required this.db,
    required this.library,
    this.onCourseAvailabilityChanged,
    this.hasEpisodeDownload,
    this.downloadDirectory,
    Future<bool> Function(String id, String url)? episodeInUse,
  }) : episodeInUse = episodeInUse ?? hasEpisodeDownload;

  final LibraryDatabase db;
  final LibraryStore library;

  /// The app's downloads live outside the library database.
  final Future<bool> Function(String id, String url)? hasEpisodeDownload;
  final Future<Directory> Function()? downloadDirectory;

  /// History, pins and download records outside SQLite.
  final Future<bool> Function(String id, String url)? episodeInUse;

  /// A deleted course, or a newly stored feed whose URL may have been
  /// imported before. Either can change the answer to a cached pack lookup.
  final void Function(String id)? onCourseAvailabilityChanged;

  final _removals = StreamController<List<String>>.broadcast();

  /// The sessions this source just stopped having (an import was deleted), so
  /// a personal course listing one can mark it unavailable without waiting
  /// for its page to be opened.
  Stream<List<String>> get removals => _removals.stream;

  void dispose() => _removals.close();

  @override
  String get prefix => libPrefix;

  // --------------------------------------------------------------- reading

  /// Imported courses, newest first.
  @override
  Future<List<PackModel>> browsePacks() async {
    final courses = await db.allCourses();
    return [for (final course in courses) _packSummary(course)];
  }

  @override
  Future<PackModel> pack(String id) async {
    final course = await db.courseById(id);
    if (course == null) throw CatalogueEntryUnavailable('pack', id);
    var tracks = await db.tracksOfCourse(id);
    if (course.episodeOrder == 'newest') tracks = tracks.reversed.toList();
    return _packSummary(
      course,
    ).copyWith(items: [for (final track in tracks) _item(track, course)]);
  }

  @override
  Future<Track> track(String id) async {
    final row = await db.trackById(id);
    if (row == null) throw CatalogueEntryUnavailable('track', id);
    final course = row.courseId == null
        ? null
        : await db.courseById(row.courseId!);
    final group =
        await library.groupOf(row.id) ??
        (row.courseId == null ? null : await library.groupOf(row.courseId!));
    return mapTrack(row, course, practice: group != LibraryGroup.talks);
  }

  /// Every imported course with its sessions: small, and entirely the user's.
  @override
  Future<Map<String, List<String>>> packTrackIds({
    Set<String> startedTrackIds = const {},
  }) async {
    final courses = await db.allCourses();
    return {
      for (final course in courses)
        course.id: [for (final t in await db.tracksOfCourse(course.id)) t.id],
    };
  }

  @override
  Future<List<PackItemsModel>> searchPacks(String query) async {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) return const [];
    return [
      for (final course in await db.allCourses())
        if (_matches(needle, [course.title, course.author, course.description]))
          PackItemsModel(
            type: TypeConstants.pack,
            id: course.id,
            title: course.title,
            subtitle: course.author,
            coverUrl: course.artworkUrl,
            path: '/packs/${course.id}',
          ),
    ];
  }

  @override
  Future<List<TrackSearchModel>> searchTracks(String query) async {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) return const [];
    return [
      for (final track in await db.allTracks())
        if (_matches(needle, [track.title, track.author, track.description]))
          TrackSearchModel(
            id: track.id,
            title: track.title,
            subtitle: track.author,
            description: track.description,
            coverUrl: track.artworkUrl,
            path: '/tracks/${track.id}',
          ),
    ];
  }

  bool _matches(String needle, List<String> fields) =>
      fields.any((f) => f.toLowerCase().contains(needle));

  @override
  Future<String?> parentOf(String trackId) async =>
      (await db.trackById(trackId))?.courseId;

  // ---------------------------------------------------------------- mapping

  PackModel _packSummary(LibCourseRow course) => PackModel(
    id: course.id,
    title: course.title,
    subtitle: _courseSubtitle(course),
    coverUrl: course.artworkUrl,
    path: '/packs/${course.id}',
    description: course.description,
    isPublished: true,
    attribution: courseAttribution(course),
  );

  String _courseSubtitle(LibCourseRow course) => course.author;

  PackItemsModel _item(LibTrackRow track, LibCourseRow course) =>
      PackItemsModel(
        type: TypeConstants.track,
        id: track.id,
        title: track.title,
        subtitle: track.author,
        coverUrl: track.artworkUrl.isNotEmpty
            ? track.artworkUrl
            : course.artworkUrl,
        path: '/tracks/${track.id}',
        durationMs: track.durationMs > 0 ? track.durationMs : null,
        date: track.publishedAt.length >= 10
            ? track.publishedAt.substring(0, 10)
            : null,
        teacher: track.author.isNotEmpty ? track.author : null,
      );

  /// The credit owed for a course: who made it, where it lives, and the
  /// licence when the feed states one. Always present, so the page reads as a
  /// course.
  static SourceAttribution courseAttribution(LibCourseRow course) =>
      SourceAttribution(
        source: course.origin == 'feed'
            ? _hostOf(course.siteUrl, course.feedUrl)
            : 'This device',
        creator: course.author.isEmpty ? null : course.author,
        url: course.siteUrl.isNotEmpty ? course.siteUrl : course.feedUrl,
        licenseName: course.licenseName,
        licenseUrl: course.licenseUrl,
      );

  static SourceAttribution trackAttribution(
    LibTrackRow track,
    LibCourseRow? course,
  ) {
    if (course != null) return courseAttribution(course);
    final uri = Uri.tryParse(track.audioUrl);
    return SourceAttribution(
      source: track.isLocalFile
          ? 'This device'
          : _hostOf(track.pageUrl, track.audioUrl),
      creator: track.author.isEmpty ? null : track.author,
      url: track.pageUrl.isNotEmpty
          ? track.pageUrl
          : (uri != null && uri.hasScheme && !track.isLocalFile
                ? track.audioUrl
                : ''),
      licenseName: track.licenseName,
      licenseUrl: track.licenseUrl,
    );
  }

  static String _hostOf(String primary, String fallback) {
    for (final candidate in [primary, fallback]) {
      final host = Uri.tryParse(candidate)?.host ?? '';
      if (host.isNotEmpty) return host.replaceFirst(RegExp(r'^www\.'), '');
    }
    return 'Imported';
  }

  /// One voice, one file: the original audio, untouched. [practice] decides
  /// whether a background sound may sit under it.
  static Track mapTrack(
    LibTrackRow row,
    LibCourseRow? course, {
    required bool practice,
  }) {
    final attribution = trackAttribution(row, course);
    final cover = row.artworkUrl.isNotEmpty
        ? row.artworkUrl
        : (course?.artworkUrl ?? '');
    return Track(
      id: row.id,
      title: row.title,
      subtitle: row.author.isEmpty ? null : row.author,
      description: row.description,
      coverUrl: cover,
      isPublished: true,
      hasBackgroundSound: practice,
      artist: TrackArtist(
        name: row.author.isNotEmpty ? row.author : attribution.source,
        path: attribution.url,
      ),
      attribution: attribution,
      voices: [
        TrackVoice(
          guideName: row.author.isEmpty ? null : row.author,
          audioFiles: [
            TrackAudioFile(
              id: row.id,
              path: row.audioUrl,
              duration: row.durationMs,
            ),
          ],
        ),
      ],
    );
  }

  // ----------------------------------------------------------------- saving

  @override
  bool canSave(String id) => isLibCourseId(id) || isLibTrackId(id);

  @override
  Future<bool> isSaved(String id) => library.contains(id);

  /// Saving an imported item that has content puts it (back) in the library;
  /// unsaving removes it and its content.
  @override
  Future<void> setSaved(String id, {required bool saved}) async {
    if (saved) {
      final draft = await draftFor(id);
      if (draft != null) await library.add(draft);
    } else {
      await remove(id);
    }
  }

  /// A library draft for stored content, or null when nothing is stored.
  Future<LibraryDraft?> draftFor(String id, {LibraryGroup? group}) async {
    if (isLibCourseId(id)) {
      final course = await db.courseById(id);
      if (course == null) return null;
      final tracks = await db.tracksOfCourse(id);
      return LibraryDraft(
        sourceId: id,
        kind: LibraryKind.course,
        title: course.title,
        group: group ?? LibraryGroup.practice,
        subtitle: _entrySubtitle(course.author, tracks.length),
        coverUrl: course.artworkUrl,
        itemCount: tracks.length,
        durationMs: tracks.fold(0, (sum, t) => sum + t.durationMs),
      );
    }
    if (isLibTrackId(id)) {
      final track = await db.trackById(id);
      if (track == null) return null;
      return LibraryDraft(
        sourceId: id,
        kind: LibraryKind.single,
        title: track.title,
        group: group ?? LibraryGroup.practice,
        subtitle: track.author,
        coverUrl: track.artworkUrl,
        durationMs: track.durationMs,
      );
    }
    return null;
  }

  static String _entrySubtitle(String author, int count) => [
    if (author.isNotEmpty) author,
    '$count ${count == 1 ? 'session' : 'sessions'}',
  ].join(' · ');

  /// Removes the entry and deletes what was imported for it, including files
  /// copied into app storage. Returns the IDs whose content is now gone: a
  /// course and its sessions, or a session of its own. A session that belongs
  /// to a course only loses its library entry, so it is not among them.
  Future<Set<String>> remove(String id) async {
    await library.remove(id);
    final paths = <String>[];
    final removed = <String>[];
    final deleted = <String>{};
    if (isLibCourseId(id)) {
      // Sessions of the course that were also added on their own go too.
      final children = await db.tracksOfCourse(id);
      for (final child in children) {
        await library.remove(child.id);
      }
      await db.transaction(() async {
        await retainEpisodeDownloads(db, id, downloadDirectory);
        paths.addAll(await db.deleteCourse(id));
        await PendingEpisodes.retainOwned(db, id, children, episodeInUse);
      });
      onCourseAvailabilityChanged?.call(id);
      removed.addAll(children.map((track) => track.id));
      deleted.add(id);
    } else if (isLibTrackId(id)) {
      // A session inside a course belongs to the course: taking it out of the
      // library as its own entry leaves the course (and its audio) alone.
      if ((await db.trackById(id))?.courseId == null) {
        final path = await db.transaction(() async {
          await retainEpisodeDownloads(db, id, downloadDirectory);
          return db.deleteTrack(id);
        });
        if (path != null) paths.add(path);
        removed.add(id);
      }
    }
    if (removed.isNotEmpty && !_removals.isClosed) _removals.add(removed);
    for (final path in paths) {
      // Only ever our own copies, never a path from anywhere else.
      if (p.basename(p.dirname(path)) != 'library') continue;
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (e) {
        AppLogger.w('LIBRARY', 'Could not delete $path: $e');
      }
    }
    return {...deleted, ...removed};
  }

  // --------------------------------------------------------- storing imports

  /// Stores a feed as a course with all its episodes (new ones are added,
  /// known ones keep their rows). Returns how many episodes are new.
  Future<int> storeFeed({
    required String courseId,
    required String feedUrl,
    required ParsedFeed feed,
    Map<String, EpisodeIdentity>? episodeIds,
    bool notifyIfCreated = true,
    Map<String, String> episodeMatches = const {},
    String episodeOrder = 'oldest',
    String? etag,
    String? lastModified,
    DateTime? now,
  }) async {
    final (added, created) = await db.transaction(
      () => _storeFeed(
        courseId: courseId,
        feedUrl: feedUrl,
        feed: feed,
        episodeIds: episodeIds,
        episodeMatches: episodeMatches,
        episodeOrder: episodeOrder,
        etag: etag,
        lastModified: lastModified,
        now: now,
      ),
    );
    // The import service defers this callback until membership also commits.
    if (notifyIfCreated && created) {
      onCourseAvailabilityChanged?.call(courseId);
    }
    return added;
  }

  Future<LibTrackRow?> _inspectEpisode(
    PendingEpisodes pending,
    String feedUrl,
    EpisodeAliases aliases,
    ParsedEpisode episode,
    EpisodeIdentity? identity, {
    bool checkPreview = true,
  }) async {
    final id = libEpisodeId(feedUrl, episode.guid);
    if (checkPreview &&
        !pending.duplicates.contains(id) &&
        identity?.duplicateRevision != pending.revisionFor(id)) {
      // A preview can only release the specific conflict it inspected.
      throw const EpisodeDeferred();
    }
    if (identity != null &&
        identity.persistent &&
        identity.id == id &&
        !aliases.byId.containsKey(id)) {
      // A held item stays held if its original row disappeared since preview.
      pending.deferred.add(id);
    }
    return pending.inspect(
      db,
      feedUrl,
      aliases,
      episode,
      identity?.candidates ?? legacyCandidates(episode.guid),
      exactReplacement: identity?.exactReplacement ?? false,
      inUse: episodeInUse,
    );
  }

  Future<(int, bool)> _storeFeed({
    required String courseId,
    required String feedUrl,
    required ParsedFeed feed,
    required Map<String, EpisodeIdentity>? episodeIds,
    required Map<String, String> episodeMatches,
    required String episodeOrder,
    String? etag,
    String? lastModified,
    DateTime? now,
  }) async {
    // Resolve both sides of each alias in the same transaction as all
    // writes. A refresh may have committed since the preview was opened.
    final aliases = await episodeAliases(db, feedUrl);
    final pending = await PendingEpisodes.read(db, courseId);
    await pending.beginResponse(db, feedUrl, feed);
    final confirmed = <String, LibTrackRow>{};
    for (final e in feed.episodes) {
      final identity = episodeIds?[e.guid];
      final saved = await _inspectEpisode(
        pending,
        feedUrl,
        aliases,
        e,
        identity,
        checkPreview: episodeIds != null,
      );
      if (saved != null && episodeMatches[saved.id] == e.guid) {
        if (saved != identity?.saved ||
            confirmed.containsKey(e.guid) ||
            !sameAudioExtension(saved.audioUrl, e.audioUrl)) {
          throw const EpisodeDeferred();
        }
        confirmed[e.guid] = saved;
      }
    }
    if (confirmed.length != episodeMatches.length) {
      throw const EpisodeDeferred();
    }
    for (final match in confirmed.entries) {
      await pending.confirm(db, feedUrl, aliases, match.key, match.value);
    }
    final stamp = now ?? DateTime.now();
    final existing = await db.courseById(courseId);
    if (pending.count > 0 ||
        pending.previousDuplicates.isNotEmpty ||
        confirmed.isNotEmpty) {
      await pending.save(db, courseId);
    }
    await db.upsertCourse(
      LibCoursesCompanion.insert(
        id: courseId,
        origin: 'feed',
        title: feed.title,
        description: Value(feed.description),
        author: Value(feed.author),
        artworkUrl: Value(feed.imageUrl),
        feedUrl: Value(feedUrl),
        siteUrl: Value(feed.siteUrl),
        licenseName: Value(feed.licenseName),
        licenseUrl: Value(feed.licenseUrl),
        episodeOrder: Value(existing?.episodeOrder ?? episodeOrder),
        autoRefresh: Value(existing?.autoRefresh ?? true),
        etag: Value(etag),
        lastModified: Value(lastModified),
        lastCheckedAt: Value(stamp),
        lastError: const Value(null),
        createdAt: existing?.createdAt ?? stamp,
      ),
    );
    final known = await db.trackIdsOfCourse(courseId);
    final current = <String, int>{};
    for (final episode in feed.episodes) {
      if (pending.blocks(libEpisodeId(feedUrl, episode.guid))) continue;
      final id = await _storeEpisode(
        episode,
        aliases: aliases,
        feedUrl: feedUrl,
        courseId: courseId,
        preservedId: episodeIds?[episode.guid],
        now: stamp,
      );
      current[id] = episode.ordinal;
    }
    if (current.isEmpty && known.isEmpty && pending.count > 0) {
      throw const EpisodeDeferred();
    }
    await _renumber(courseId, current, {
      ...pending.frozen,
      ...pending.deferred,
      ...pending.duplicates,
    });
    final added = current.keys.where((id) => !known.contains(id)).length;
    return (added, existing == null);
  }

  /// Preserve ranks of unresolved saved rows. Assign remaining ranks oldest
  /// first. Sort older episodes absent from the current feed by date.
  Future<void> _renumber(
    String courseId,
    Map<String, int> current,
    Set<String> frozen,
  ) async {
    final tracks = await db.tracksOfCourse(courseId);
    // Even the first response after upgrading can have a trimmed window.
    bool protected(LibTrackRow row) =>
        frozen.contains(row.id) ||
        (!current.containsKey(row.id) && hasReplacement(row.guid));
    final reserved = {
      for (final t in tracks)
        if (protected(t)) t.ordinal,
    };
    tracks.removeWhere(protected);
    final dropped = [
      for (final t in tracks)
        if (!current.containsKey(t.id)) t,
    ]..sort((a, b) => a.publishedAt.compareTo(b.publishedAt));
    final live = [
      for (final t in tracks)
        if (current.containsKey(t.id)) t,
    ]..sort((a, b) => current[a.id]!.compareTo(current[b.id]!));
    var rank = 0;
    for (final t in dropped.followedBy(live)) {
      while (reserved.contains(rank)) {
        rank++;
      }
      await db.updateTrack(t.id, LibTracksCompanion(ordinal: Value(rank++)));
    }
  }

  /// Stores one feed episode, attached to [courseId] or on its own.
  Future<String> storeEpisode(
    ParsedEpisode episode, {
    required String feedUrl,
    EpisodeIdentity? preservedId,
    ParsedFeed? feed,
    Map<String, EpisodeIdentity> episodeIds = const {},
    String? courseId,
    String? licenseName,
    String? licenseUrl,
    DateTime? now,
  }) => db.transaction(() async {
    final aliases = await episodeAliases(db, feedUrl);
    final pending = await PendingEpisodes.read(db, libCourseIdFor(feedUrl));
    if (feed == null) {
      await _inspectEpisode(pending, feedUrl, aliases, episode, preservedId);
    } else {
      await pending.beginResponse(db, feedUrl, feed);
      for (final e in feed.episodes) {
        await _inspectEpisode(
          pending,
          feedUrl,
          aliases,
          e,
          episodeIds[e.guid],
          checkPreview: e.guid == episode.guid,
        );
      }
    }
    final id = libEpisodeId(feedUrl, episode.guid);
    if (pending.blocks(id)) throw const EpisodeDeferred();
    if (feed != null &&
        (pending.count > 0 || pending.previousDuplicates.isNotEmpty)) {
      // A Single can reveal new conflicts, but resolves only the selected
      // item. Keep the other holds and leave the course validators alone.
      pending.duplicates
        ..addAll(pending.previousDuplicates)
        ..remove(id);
      await pending.save(db, libCourseIdFor(feedUrl));
    }
    return _storeEpisode(
      episode,
      aliases: aliases,
      feedUrl: feedUrl,
      preservedId: preservedId,
      courseId: courseId,
      licenseName: licenseName,
      licenseUrl: licenseUrl,
      now: now,
    );
  });

  Future<String> _storeEpisode(
    ParsedEpisode episode, {
    required EpisodeAliases aliases,
    required String feedUrl,
    EpisodeIdentity? preservedId,
    String? courseId,
    String? licenseName,
    String? licenseUrl,
    DateTime? now,
  }) async {
    final canonical = libEpisodeId(feedUrl, episode.guid);
    final alias = aliases.byId[canonical];
    final id = alias ?? canonical;
    if (aliases.reserved.contains(canonical) ||
        (preservedId != null &&
            preservedId.id != canonical &&
            preservedId.id != id) ||
        (id != canonical && await db.trackById(canonical) != null)) {
      throw const FeedFormatException('Conflicting episode identity');
    }
    final existing = await db.trackById(id);
    if (existing != null && existing.guid != episode.guid) {
      throw const FeedFormatException('Episode changed since preview');
    }
    if (existing == null &&
        alias == null &&
        preservedId != null &&
        (hasReplacement(episode.guid)
            ? preservedId.exactReplacement
            : preservedId.candidates.any(
                (candidate) =>
                    !hasReplacement(candidate) &&
                    legacyCandidates(candidate).contains(episode.guid),
              ))) {
      await db.setMeta(LibraryDatabase.decodedEpisodeKey(id), '1');
    }
    // Keep the exact local filename independently of the remote enclosure.
    // A 304 after the file is removed cannot supply the new address again.
    if (alias != null &&
        existing != null &&
        !sameAudioExtension(existing.audioUrl, episode.audioUrl)) {
      final name = audioFileName(id, id, existing.audioUrl);
      // A transfer may not have renamed its .part yet. Remember the previous
      // name even then, without displacing an older downloaded format.
      final key = LibraryDatabase.downloadKey(id);
      if (episodeFileId(name) == id &&
          (await db.metaValue(key) == null ||
              await hasEpisodeDownload?.call(id, existing.audioUrl) == true)) {
        await db.setMeta(key, name);
      }
    }
    await db.upsertTrack(
      LibTracksCompanion.insert(
        id: id,
        courseId: Value(courseId ?? existing?.courseId),
        title: episode.title,
        description: Value(episode.description),
        author: Value(episode.author),
        artworkUrl: Value(episode.imageUrl),
        audioUrl: episode.audioUrl,
        mimeType: Value(episode.mimeType),
        durationMs: Value(episode.durationMs ?? existing?.durationMs ?? 0),
        guid: Value(episode.guid),
        publishedAt: Value(
          episode.publishedAt?.toUtc().toIso8601String() ?? '',
        ),
        ordinal: Value(episode.ordinal),
        pageUrl: Value(episode.pageUrl),
        // Inside a course the course carries the licence; alone, the episode
        // keeps the feed's. Not given: keep what the row already says.
        licenseName: Value(licenseName ?? existing?.licenseName ?? ''),
        licenseUrl: Value(licenseUrl ?? existing?.licenseUrl ?? ''),
        createdAt: existing?.createdAt ?? now ?? DateTime.now(),
      ),
    );
    return id;
  }

  /// Stores a single audio address or file as a stand-alone track.
  Future<void> storeSingle({
    required String id,
    required String title,
    required String audioUrl,
    bool isLocalFile = false,
    String mimeType = '',
    int durationMs = 0,
    String author = '',
    String artworkUrl = '',
    String description = '',
    String pageUrl = '',
    DateTime? now,
  }) async {
    final existing = await db.trackById(id);
    await db.upsertTrack(
      LibTracksCompanion.insert(
        id: id,
        title: title,
        description: Value(description),
        author: Value(author),
        artworkUrl: Value(artworkUrl),
        audioUrl: audioUrl,
        isLocalFile: Value(isLocalFile),
        mimeType: Value(mimeType),
        durationMs: Value(durationMs),
        pageUrl: Value(pageUrl),
        createdAt: existing?.createdAt ?? now ?? DateTime.now(),
      ),
    );
  }

  /// Adds the staged files as one course or as separate singles. The files
  /// already have their final paths, so the transaction only writes rows.
  Future<String> storeFiles({
    required List<StoredFile> files,
    required LibraryGroup detectedGroup,
    required LibraryGroup group,
    required DateTime now,
    String? courseTitle,
    String? singleTitle,
  }) async {
    final courseId = courseTitle == null ? null : newLibCourseId();
    final firstId = courseId ?? files.first.id;
    await library.addImport(
      group: group,
      title: files.length == 1 ? singleTitle : null,
      drafts: [
        if (courseId != null)
          LibraryDraft(
            sourceId: courseId,
            kind: LibraryKind.course,
            title: courseTitle!,
            group: detectedGroup,
            subtitle: _entrySubtitle('', files.length),
            itemCount: files.length,
            durationMs: files.fold(0, (sum, file) => sum + file.durationMs),
          )
        else
          for (final file in files)
            LibraryDraft(
              sourceId: file.id,
              kind: LibraryKind.single,
              title: file.title,
              group: detectedGroup,
              durationMs: file.durationMs,
            ),
      ],
      storeContent: (db) async {
        if (courseId != null) {
          await db
              .into(db.libCourses)
              .insert(
                LibCoursesCompanion.insert(
                  id: courseId,
                  origin: 'files',
                  title: courseTitle!,
                  autoRefresh: const Value(false),
                  createdAt: now,
                ),
              );
        }
        for (var i = 0; i < files.length; i++) {
          final file = files[i];
          await db
              .into(db.libTracks)
              .insert(
                LibTracksCompanion.insert(
                  id: file.id,
                  courseId: Value(courseId),
                  title: file.title,
                  audioUrl: file.path,
                  isLocalFile: const Value(true),
                  mimeType: Value(file.mimeType),
                  durationMs: Value(file.durationMs),
                  ordinal: Value(courseId == null ? 0 : i),
                  createdAt: now,
                ),
              );
        }
      },
    );
    return firstId;
  }

  /// Sets how a feed course lists its episodes and whether it refreshes.
  Future<void> updateCourseSettings(
    String courseId, {
    String? episodeOrder,
    bool? autoRefresh,
  }) => db.updateCourse(
    courseId,
    LibCoursesCompanion(
      episodeOrder: Value.absentIfNull(episodeOrder),
      autoRefresh: Value.absentIfNull(autoRefresh),
    ),
  );
}

/// A file copied into app storage, ready to be stored as a session.
class StoredFile {
  const StoredFile({
    required this.id,
    required this.title,
    required this.path,
    this.mimeType = '',
    this.durationMs = 0,
  });

  final String id;
  final String title;
  final String path;
  final String mimeType;
  final int durationMs;
}
