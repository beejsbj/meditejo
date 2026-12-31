import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:medito/services/youtube/youtube_source.dart';

import 'package:medito/models/attribution/source_attribution.dart';
import 'package:medito/services/content/catalogue_source.dart';
import 'package:medito/services/dhammatalks/dhammatalks_ids.dart';
import 'package:medito/services/dhammatalks/dhammatalks_source.dart';
import 'package:medito/services/dharma_seed/dharma_seed_source.dart';
import 'package:medito/services/library/feed_identity.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/import_defaults.dart';
import 'package:medito/services/library/import_http.dart';
import 'package:medito/services/library/import_models.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/library/lib_source.dart';
import 'package:medito/services/library/library_database.dart'
    show LibCourseRow;
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/library/link_classifier.dart';
import 'package:medito/services/local_catalogue.dart';
import 'package:medito/services/youtube/youtube_ids.dart';
import 'package:medito/utils/logger.dart';
import 'package:path/path.dart' as p;

/// Reads the length of an audio file or address, or null when it cannot be
/// found out. Kept behind a function so tests need no audio engine.
typedef DurationProbe = Future<int?> Function(String pathOrUrl);

/// Turns a link, a path or a set of files into a [ImportPreview], and stores
/// what the user chooses to keep.
///
/// A link costs one network request (two when a web page has to be searched
/// for its feed, or an Apple Podcasts link looked up). Dharma Seed links cost
/// what opening the course or talk already does. Nothing is stored until
/// [add].
class ImportService {
  ImportService({
    required this.http,
    required this.lib,
    required this.library,
    required this.storageDirectory,
    this.temporaryDirectories,
    this.dharmaSeed,
    this.dhammatalks,
    this.youtube,
    this.durationProbe,
    this.episodeInUse,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final ImportHttp http;
  final LibSource lib;
  final LibraryStore library;
  final DharmaSeedSource? dharmaSeed;
  final DhammatalksSource? dhammatalks;
  final YoutubeSource? youtube;

  /// Where imported files are kept, created on demand.
  final Future<Directory> Function() storageDirectory;

  /// Folders whose files are the app's own temporary copies (the picker's
  /// and the share target's). Only files inside them are moved into storage
  /// and removed from where they were; any other path is copied, so the
  /// user's own file is never touched.
  final Future<List<String>> Function()? temporaryDirectories;
  final DurationProbe? durationProbe;

  /// Pins, downloads and listening history live outside the library database.
  final Future<bool> Function(String trackId, String audioUrl)? episodeInUse;
  final DateTime Function() _clock;

  static const _previewItems = 5;

  /// The library ID that adding [preview] as [kind] would give, with
  /// [episodeId] picked for a Single from a list. It is how the preview knows
  /// whether the thing chosen is already kept.
  static String selectedId(
    ImportPreview preview,
    LibraryKind kind, {
    String? episodeId,
  }) {
    final picked = episodeId ?? preview.defaultEpisodeId;
    switch (preview.origin) {
      case ImportOrigin.youtube:
        if (kind == LibraryKind.single) {
          return ytVideoId(picked ?? preview.youtubeVideo!.videoId);
        }
        return preview.youtubePlaylistId != null
            ? ytPlaylistId(preview.youtubePlaylistId!)
            : ytSingleCourseId(preview.youtubeVideo!.videoId);
      case ImportOrigin.feed:
        if (kind == LibraryKind.single && picked != null) {
          return preview.episodeIds[picked]?.id ??
              libEpisodeId(preview.feedUrl!, picked);
        }
        return preview.entryId;
      case ImportOrigin.catalogue:
      case ImportOrigin.audioUrl:
      case ImportOrigin.localFiles:
        return preview.entryId;
    }
  }

  // ---------------------------------------------------------------- resolve

  /// Resolves pasted or shared text: a link (anywhere in the text) or a path.
  Future<ImportPreview> resolve(String input) async {
    final text = input.trim();
    if (text.isEmpty) throw const ImportFailure(ImportFailureReason.empty);
    final link = classifyLink(firstLinkIn(text) ?? text);
    // A dhammatalks.org link names an item the app already holds.
    final builtIn = dhammatalks;
    if (builtIn != null &&
        link.uri != null &&
        (link.kind == ImportLinkKind.webAddress ||
            link.kind == ImportLinkKind.audioFile)) {
      final id = await builtIn.idForLink(link.uri!);
      if (id != null) return _resolveCatalogue(builtIn, id, link.raw);
    }
    switch (link.kind) {
      case ImportLinkKind.dharmaSeedRetreat:
      case ImportLinkKind.dharmaSeedTalk:
      case ImportLinkKind.dharmaSeedTeacher:
        return _resolveDharmaSeed(link);
      case ImportLinkKind.audioFile:
        return _resolveAudioUrl(link.uri!);
      case ImportLinkKind.webAddress:
        return _resolveWebAddress(link.uri!);
      case ImportLinkKind.applePodcast:
        return _resolveApplePodcast(link);
      case ImportLinkKind.localFile:
        final path = link.uri != null && link.uri!.scheme == 'file'
            ? link.uri!.toFilePath()
            : link.raw;
        if (await Directory(path).exists()) return resolveDirectory(path);
        return resolveFiles([PickedFile(path: path)]);
      case ImportLinkKind.youtube:
        final source = youtube;
        if (source == null) {
          throw const ImportFailure(ImportFailureReason.youtubeUnavailable);
        }
        return source.preview(link.uri!);
      case ImportLinkKind.unsupportedHost:
        throw ImportFailure(ImportFailureReason.unsupportedHost, link.raw);
      case ImportLinkKind.unrecognised:
        throw ImportFailure(ImportFailureReason.unrecognised, link.raw);
    }
  }

  // ------------------------------------------------------------ Dharma Seed

  Future<ImportPreview> _resolveDharmaSeed(ImportLink link) async {
    final source = dharmaSeed;
    if (source == null) {
      throw ImportFailure(ImportFailureReason.unrecognised, link.raw);
    }
    return _resolveCatalogue(source, dharmaSeedIdFor(link)!, link.raw);
  }

  /// A course, session or teacher of a built-in catalogue, previewed from what
  /// the catalogue already holds.
  Future<ImportPreview> _resolveCatalogue(
    CatalogueSource source,
    String id,
    String raw,
  ) async {
    final missing = source is DharmaSeedSource
        ? const ImportFailure(ImportFailureReason.dharmaSeedMissing)
        : ImportFailure(ImportFailureReason.notFound, raw);
    try {
      final draft = await source.libraryDraft(id);
      if (draft == null) throw missing;
      final inLibrary = await library.contains(id);
      switch (draft.kind) {
        case LibraryKind.course:
          final pack = await source.pack(id);
          return ImportPreview(
            origin: ImportOrigin.catalogue,
            entryId: id,
            kind: ImportShape.catalogueCourse.defaultKind,
            allowedKinds: ImportShape.catalogueCourse.allowedKinds,
            group: draft.group,
            title: draft.title,
            subtitle: draft.subtitle,
            description: pack.description ?? '',
            artworkUrl: draft.coverUrl,
            sourceLabel: source.name,
            itemCount: draft.itemCount,
            durationMs: draft.durationMs,
            durationComplete: draft.durationMs > 0,
            firstItems: [
              for (final item in pack.items.take(_previewItems))
                PreviewItem(title: item.title, durationMs: item.durationMs),
            ],
            attribution: pack.attribution,
            alreadyInLibrary: inLibrary,
          );
        case LibraryKind.single:
          final track = await source.track(id);
          return ImportPreview(
            origin: ImportOrigin.catalogue,
            entryId: id,
            kind: ImportShape.catalogueSingle.defaultKind,
            allowedKinds: ImportShape.catalogueSingle.allowedKinds,
            group: draft.group,
            title: draft.title,
            subtitle: draft.subtitle,
            description: track.description,
            artworkUrl: draft.coverUrl,
            sourceLabel: source.name,
            durationMs: draft.durationMs,
            durationComplete: draft.durationMs > 0,
            attribution: track.attribution,
            alreadyInLibrary: inLibrary,
          );
        case LibraryKind.teacher:
          final page = await source.teacherPage(id);
          return ImportPreview(
            origin: ImportOrigin.catalogue,
            entryId: id,
            kind: LibraryKind.teacher,
            allowedKinds: const {LibraryKind.teacher},
            group: draft.group,
            title: draft.title,
            subtitle: draft.subtitle,
            description: page.teacher.bio,
            artworkUrl: draft.coverUrl,
            sourceLabel: source.name,
            itemCount: page.teacher.talkCount,
            durationComplete: false,
            firstItems: [
              for (final c in page.courses.take(_previewItems))
                PreviewItem(title: c.title),
            ],
            alreadyInLibrary: inLibrary,
          );
      }
    } on CatalogueEntryUnavailable {
      throw missing;
    }
  }

  // ----------------------------------------------------------- audio / web

  Future<FetchResult> _fetch(Uri uri, {bool headersOnly = false}) async {
    try {
      final result = await http.get(uri, headersOnly: headersOnly);
      if (result.status == 404 || result.status == 410) {
        throw ImportFailure(ImportFailureReason.notFound, uri.toString());
      }
      if (!result.ok) {
        throw ImportFailure(
          ImportFailureReason.unreachable,
          '${result.status} $uri',
        );
      }
      return result;
    } on ImportFailure {
      rethrow;
    } on SocketException catch (e) {
      throw ImportFailure(ImportFailureReason.offline, e.message);
    } on TimeoutException catch (e) {
      throw ImportFailure(ImportFailureReason.offline, e.message);
    } on HttpException catch (e) {
      throw ImportFailure(ImportFailureReason.unreachable, e.message);
    } on FormatException catch (e) {
      throw ImportFailure(ImportFailureReason.unreachable, e.message);
    } catch (e) {
      // http's ClientException (and anything the platform throws) means the
      // request never completed.
      throw ImportFailure(ImportFailureReason.offline, e.toString());
    }
  }

  Future<ImportPreview> _resolveAudioUrl(Uri uri, {FetchResult? known}) async {
    final result = known ?? await _fetch(uri, headersOnly: true);
    if (result.contentType.startsWith('text/html')) {
      throw ImportFailure(ImportFailureReason.noFeedOrAudio, uri.toString());
    }
    final url = result.finalUri.removeFragment().toString();
    final id = libTrackIdFor(uri.removeFragment().toString());
    final title = titleFromFileName(url);
    final duration = await _probe(url);
    final host = result.finalUri.host.replaceFirst(RegExp(r'^www\.'), '');
    return ImportPreview(
      origin: ImportOrigin.audioUrl,
      entryId: id,
      kind: ImportShape.audioUrl.defaultKind,
      allowedKinds: ImportShape.audioUrl.allowedKinds,
      group: isKnownTalkHost(host) ? LibraryGroup.talks : LibraryGroup.practice,
      title: title,
      subtitle: host,
      sourceLabel: host,
      durationMs: duration ?? 0,
      durationComplete: duration != null,
      attribution: SourceAttribution(
        source: host,
        url: '',
        licenseName: '',
        licenseUrl: '',
      ),
      alreadyInLibrary: await library.contains(id),
      audioUrl: url,
      mimeType: result.isAudio ? result.contentType.split(';').first : '',
    );
  }

  Future<ImportPreview> _resolveWebAddress(Uri uri) async {
    final first = await _fetch(uri);
    if (first.isAudio) return _resolveAudioUrl(uri, known: first);

    final body = first.text;
    if (looksLikeFeed(body)) return _feedPreview(body, first);

    // A web page: look for the feed it advertises.
    final discovered = _discoverFeed(body, first.finalUri);
    if (discovered == null) {
      throw ImportFailure(ImportFailureReason.noFeedOrAudio, uri.toString());
    }
    final second = await _fetch(discovered);
    if (!looksLikeFeed(second.text)) {
      throw ImportFailure(
        ImportFailureReason.noFeedOrAudio,
        discovered.toString(),
      );
    }
    return _feedPreview(second.text, second);
  }

  /// The first RSS or Atom feed a page advertises in its head.
  Uri? _discoverFeed(String html, Uri base) {
    final head = html.length > 200000 ? html.substring(0, 200000) : html;
    for (final tag in RegExp(
      r'<link\b[^>]*>',
      caseSensitive: false,
    ).allMatches(head)) {
      final text = tag.group(0)!;
      final rel = _attribute(text, 'rel')?.toLowerCase() ?? '';
      final type = _attribute(text, 'type')?.toLowerCase() ?? '';
      final href = _attribute(text, 'href');
      if (!rel.split(RegExp(r'\s+')).contains('alternate') || href == null) {
        continue;
      }
      if (type.contains('rss') || type.contains('atom')) {
        final resolved = base.resolve(href);
        if (resolved.scheme == 'http' || resolved.scheme == 'https') {
          return resolved;
        }
      }
    }
    return null;
  }

  String? _attribute(String tag, String name) {
    final match = RegExp(
      '$name\\s*=\\s*(?:"([^"]*)"|\'([^\']*)\'|([^\\s>]+))',
      caseSensitive: false,
    ).firstMatch(tag);
    return match?.group(1) ?? match?.group(2) ?? match?.group(3);
  }

  Future<ImportPreview> _resolveApplePodcast(ImportLink link) async {
    final lookup = Uri.https('itunes.apple.com', '/lookup', {
      'id': '${link.id}',
      'entity': 'podcast',
    });
    final response = await _fetch(lookup);
    String? feedUrl;
    try {
      final json = jsonDecode(response.text) as Map<String, dynamic>;
      final results = json['results'] as List<dynamic>? ?? const [];
      if (results.isNotEmpty) {
        feedUrl = (results.first as Map<String, dynamic>)['feedUrl'] as String?;
      }
    } on FormatException {
      feedUrl = null;
    }
    final feed = feedUrl == null ? null : Uri.tryParse(feedUrl);
    if (feed == null || !feed.hasScheme) {
      throw ImportFailure(ImportFailureReason.noFeedOrAudio, link.raw);
    }
    final fetched = await _fetch(feed);
    if (!looksLikeFeed(fetched.text)) {
      throw ImportFailure(ImportFailureReason.noFeedOrAudio, feed.toString());
    }
    return _feedPreview(fetched.text, fetched);
  }

  // ------------------------------------------------------------------ feeds

  /// Reopen a saved feed directly. Never classify its private address as a
  /// pasted link or offer a redirected feed as a replacement.
  Future<ImportPreview> previewCourse(LibCourseRow course) async {
    if (course.feedUrl.isEmpty || !await library.contains(course.id)) {
      throw const EpisodeDeferred();
    }
    final original = Uri.parse(course.feedUrl);
    final response = await _fetch(original);
    final target = response.finalUri.removeFragment();
    if (target != original &&
        (target.host.isEmpty ||
            target.userInfo.isNotEmpty ||
            !(target.isScheme('https') ||
                (target.isScheme('http') && original.isScheme('http'))))) {
      throw const EpisodeDeferred();
    }
    // As on refresh, the destination resolves relative links. The saved
    // address continues to identify the course and all of its episodes.
    final preview = await _feedPreview(
      response.text,
      response,
      savedFeedUrl: course.feedUrl,
    );
    if (preview.entryId != course.id || !preview.alreadyInLibrary) {
      throw const EpisodeDeferred();
    }
    return preview;
  }

  Future<ImportPreview> _feedPreview(
    String body,
    FetchResult response, {
    String? savedFeedUrl,
  }) async {
    final ParsedFeed feed;
    final FeedIdentities identities;
    final feedUrl =
        savedFeedUrl ?? response.finalUri.removeFragment().toString();
    try {
      feed = parseFeed(body, base: response.finalUri);
      identities = await preservedEpisodeIds(
        lib.db,
        feedUrl,
        feed,
        response,
        body,
        inUse: episodeInUse ?? lib.episodeInUse,
      );
    } on FeedFormatException catch (e) {
      throw ImportFailure(ImportFailureReason.brokenFeed, e.message);
    }
    if (feed.episodes.isEmpty) {
      throw ImportFailure(ImportFailureReason.noEpisodes, feed.title);
    }
    final courseId = libCourseIdFor(feedUrl);
    final host = response.finalUri.host.replaceFirst(RegExp(r'^www\.'), '');
    final siteHost = Uri.tryParse(feed.siteUrl)?.host ?? '';
    final talks =
        isKnownTalkHost(host) ||
        (siteHost.isNotEmpty && isKnownTalkHost(siteHost));
    // Newest first, with the latest ready to be picked.
    final episodes = [
      for (final e in feed.episodes.reversed)
        ImportEpisode(
          id: e.guid,
          title: e.title,
          durationMs: e.durationMs,
          publishedAt: e.publishedAt,
          subtitle: e.author,
        ),
    ];
    final checks = await _episodeChecks(feed, episodes, identities.ids);
    return ImportPreview(
      origin: ImportOrigin.feed,
      entryId: courseId,
      kind: ImportShape.feed.defaultKind,
      allowedKinds: ImportShape.feed.allowedKinds,
      group: talks ? LibraryGroup.talks : LibraryGroup.practice,
      title: feed.title,
      subtitle: feed.author,
      description: feed.description,
      artworkUrl: feed.imageUrl,
      sourceLabel: siteHost.isNotEmpty
          ? siteHost.replaceFirst(RegExp(r'^www\.'), '')
          : host,
      itemCount: feed.episodes.length,
      durationMs: feed.totalDurationMs,
      durationComplete: feed.durationComplete,
      firstItems: [
        for (final e in feed.episodes.take(_previewItems))
          PreviewItem(title: e.title, durationMs: e.durationMs),
      ],
      attribution: SourceAttribution(
        source: siteHost.isNotEmpty
            ? siteHost.replaceFirst(RegExp(r'^www\.'), '')
            : host,
        creator: feed.author.isEmpty ? null : feed.author,
        url: feed.siteUrl.isNotEmpty ? feed.siteUrl : feedUrl,
        licenseName: feed.licenseName,
        licenseUrl: feed.licenseUrl,
      ),
      alreadyInLibrary: await library.contains(courseId),
      skippedItems: feed.skippedItems,
      feed: feed,
      episodeIds: identities.ids,
      episodeChecks: checks,
      deferredEpisodes: identities.deferred,
      episodeRevision: checks.isEmpty
          ? null
          : (
              digest: sha256.convert(utf8.encode(body)).toString(),
              destination: response.finalUri.removeFragment(),
              course: await lib.db.courseById(courseId),
            ),
      feedUrl: feedUrl,
      etag: response.etag,
      lastModified: response.lastModified,
      episodes: episodes,
      defaultEpisodeId: feed.episodes.last.guid,
    );
  }

  Future<List<EpisodeCheck>> _episodeChecks(
    ParsedFeed feed,
    List<ImportEpisode> episodes,
    Map<String, EpisodeIdentity> ids,
  ) async {
    final groups = <String, List<ImportEpisode>>{};
    for (final e in episodes) {
      final saved = ids[e.id]?.saved;
      if (saved != null) (groups[saved.id] ??= []).add(e);
    }
    if (groups.isEmpty) return const [];
    final media = {for (final e in feed.episodes) e.guid: e.audioUrl};
    final fallback = RegExp(r'^Episode [0-9]+$');
    final checks = <EpisodeCheck>[];
    for (final candidates in groups.values) {
      final row = ids[candidates.first.id]!.saved!;
      final blocked = <String>{};
      final date = DateTime.tryParse(row.publishedAt);
      final savedHasDetails =
          (row.title.trim().isNotEmpty && !fallback.hasMatch(row.title)) ||
          date != null ||
          row.durationMs > 0;
      // Only compare fields displayed to the user. Ties cannot be told
      // apart, and even a unique title is never an automatic match.
      final seen = <(String, String?, int?), String>{};
      final guids = <String>{};
      for (final item in candidates) {
        final day = item.publishedAt
            ?.toUtc()
            .toIso8601String()
            .split('T')
            .first;
        // The parser's generated "Episode N" changes when items reorder.
        final title = fallback.hasMatch(item.title) ? '' : item.title;
        final details = (
          title,
          day,
          (item.durationMs ?? 0) > 0 ? item.durationMs! ~/ 1000 : null,
        );
        final other = seen[details];
        if (other != null) blocked.addAll([item.id, other]);
        seen[details] = item.id;
        final id = ids[item.id]!.id;
        final url = media[item.id]!;
        if (!savedHasDetails ||
            (title.isEmpty && day == null && (item.durationMs ?? 0) <= 0) ||
            !guids.add(item.id) ||
            media.containsKey(row.guid) ||
            !sameAudioExtension(row.audioUrl, url) ||
            await episodeOwned(lib.db, id) ||
            await episodeInUse?.call(id, url) == true) {
          blocked.add(item.id);
        }
      }
      checks.add(
        EpisodeCheck(
          saved: ImportEpisode(
            id: row.id,
            title: row.title,
            durationMs: row.durationMs > 0 ? row.durationMs : null,
            publishedAt: date,
          ),
          candidates: candidates,
          blocked: blocked,
        ),
      );
    }
    return checks;
  }

  // Only a manual choice requires a fresh response. Do this before opening
  // SQLite's write transaction, then recheck local ownership inside it.
  Future<void> _verifyMatches(
    ImportPreview preview,
    Map<String, String> matches,
  ) async {
    final response = await _fetch(Uri.parse(preview.feedUrl!));
    if (response.finalUri.removeFragment() !=
            preview.episodeRevision?.destination ||
        response.etag != preview.etag ||
        response.lastModified != preview.lastModified ||
        sha256.convert(utf8.encode(response.text)).toString() !=
            preview.episodeRevision?.digest) {
      throw const EpisodeDeferred();
    }
    for (final match in matches.entries) {
      final guid = match.value;
      final allowed = preview.episodeChecks.any(
        (check) =>
            check.saved.id == match.key &&
            !check.blocked.contains(guid) &&
            check.candidates.any((e) => e.id == guid),
      );
      if (!allowed) throw const EpisodeDeferred();
      final audio = preview.feed!.episodes
          .firstWhere((e) => e.guid == guid)
          .audioUrl;
      if (await episodeInUse?.call(
            libEpisodeId(preview.feedUrl!, guid),
            audio,
          ) ==
          true) {
        throw const EpisodeDeferred();
      }
    }
  }

  // ------------------------------------------------------------ local files

  static const _audioExtensions = {
    '.mp3',
    '.m4a',
    '.aac',
    '.ogg',
    '.oga',
    '.opus',
    '.wav',
    '.flac',
    '.m4b',
    '.wma',
    '.weba',
  };

  static bool isAudioPath(String path) =>
      _audioExtensions.contains(p.extension(path).toLowerCase());

  /// A folder: its audio files, in name order, become a course.
  Future<ImportPreview> resolveDirectory(String path) async {
    final directory = Directory(path);
    if (!await directory.exists()) {
      throw ImportFailure(ImportFailureReason.fileMissing, path);
    }
    final files = <PickedFile>[];
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is File && isAudioPath(entity.path)) {
          files.add(
            PickedFile(path: entity.path, sizeBytes: await entity.length()),
          );
        }
      }
    } on FileSystemException {
      // Android keeps most folders away from apps; say there was no audio.
      throw ImportFailure(ImportFailureReason.noAudioFiles, path);
    }
    if (files.isEmpty) {
      throw ImportFailure(ImportFailureReason.noAudioFiles, path);
    }
    files.sort(
      (a, b) => _naturalCompare(p.basename(a.path), p.basename(b.path)),
    );
    return resolveFiles(files, suggestedTitle: p.basename(path), folder: true);
  }

  /// Files picked or shared: one is a single, several a course (or singles).
  /// [folder] says they came from one folder, [unreadable] how many items in
  /// it were left out for not being readable.
  Future<ImportPreview> resolveFiles(
    List<PickedFile> files, {
    String? suggestedTitle,
    bool folder = false,
    int unreadable = 0,
  }) async {
    if (files.isEmpty) {
      throw const ImportFailure(ImportFailureReason.noAudioFiles);
    }
    for (final file in files) {
      if (!await File(file.path).exists()) {
        throw ImportFailure(ImportFailureReason.fileMissing, file.path);
      }
    }
    final audio = [
      for (final file in files)
        if (isAudioPath(file.name ?? file.path) ||
            (file.mimeType ?? '').startsWith('audio/'))
          file,
    ];
    if (audio.isEmpty) {
      throw const ImportFailure(ImportFailureReason.noAudioFiles);
    }

    // A few at a time: each probe is a throwaway player.
    final durations = <int?>[];
    for (var i = 0; i < audio.length; i += 4) {
      durations.addAll(
        await Future.wait([
          for (final f in audio.skip(i).take(4)) _probe(f.path),
        ]),
      );
    }
    final multiple = audio.length > 1;
    final shape = !multiple
        ? ImportShape.localFile
        : (folder ? ImportShape.localFolder : ImportShape.localFiles);
    final known = durations.whereType<int>().fold(0, (a, b) => a + b);
    final titles = [for (final f in audio) titleFromFileName(f.name ?? f.path)];
    return ImportPreview(
      origin: ImportOrigin.localFiles,
      entryId: '',
      kind: shape.defaultKind,
      allowedKinds: shape.allowedKinds,
      group: LibraryGroup.practice,
      title: multiple ? (suggestedTitle ?? '') : titles.first,
      subtitle: '',
      sourceLabel: 'This device',
      itemCount: audio.length,
      durationMs: known,
      durationComplete: durations.every((d) => d != null),
      // One file is its own title; a list is only useful for several.
      firstItems: [
        if (multiple)
          for (var i = 0; i < audio.length && i < _previewItems; i++)
            PreviewItem(title: titles[i], durationMs: durations[i]),
      ],
      files: audio,
      fileDurationsMs: durations,
      unreadableItems: unreadable,
    );
  }

  Future<int?> _probe(String pathOrUrl) async {
    final probe = durationProbe;
    if (probe == null) return null;
    try {
      final ms = await probe(pathOrUrl).timeout(const Duration(seconds: 8));
      return ms != null && ms > 0 ? ms : null;
    } catch (_) {
      return null;
    }
  }

  // -------------------------------------------------------------------- add

  /// Stores the preview as the user chose and puts it in the library. Adding
  /// something already there changes nothing and says so.
  Future<ImportResult> add(ImportPreview preview, ImportChoice choice) async {
    final kind = preview.allowedKinds.contains(choice.kind)
        ? choice.kind
        : preview.kind;
    switch (preview.origin) {
      case ImportOrigin.youtube:
        return youtube!.add(preview, choice);
      case ImportOrigin.catalogue:
        return _addCatalogue(preview, choice);
      case ImportOrigin.feed:
        return kind == LibraryKind.course
            ? _addFeedCourse(preview, choice)
            : _addFeedEpisode(preview, choice);
      case ImportOrigin.audioUrl:
        return _addAudioUrl(preview, choice);
      case ImportOrigin.localFiles:
        return _addFiles(preview, choice, asCourse: kind == LibraryKind.course);
    }
  }

  /// Puts [id] in the library. The detected group is the preview's; a
  /// different choice by the user is stored as an override, so "detected"
  /// stays what the app saw.
  Future<ImportResult> _finish(
    String id,
    LibraryKind kind,
    ImportChoice choice,
    ImportPreview preview, {
    LibraryDraft? draft,
  }) async {
    final fresh = draft ?? await lib.draftFor(id, group: preview.group);
    final added = await library.add(
      LibraryDraft(
        sourceId: id,
        kind: kind,
        title: fresh?.title ?? preview.title,
        group: preview.group,
        subtitle: fresh?.subtitle ?? preview.subtitle,
        coverUrl: fresh?.coverUrl ?? preview.artworkUrl,
        itemCount: fresh?.itemCount ?? preview.itemCount,
        durationMs: fresh?.durationMs ?? preview.durationMs,
      ),
    );
    if (added) {
      if (choice.group != preview.group) {
        await library.setGroup(id, choice.group);
      }
      await _applyTitle(id, choice, fresh?.title ?? preview.title);
    }
    return ImportResult(entryId: id, kind: kind, alreadyPresent: !added);
  }

  Future<void> _applyTitle(
    String id,
    ImportChoice choice,
    String original,
  ) async {
    final wanted = choice.title?.trim();
    if (wanted != null && wanted.isNotEmpty && wanted != original) {
      await library.setTitle(id, wanted);
    }
  }

  Future<ImportResult> _addCatalogue(
    ImportPreview preview,
    ImportChoice choice,
  ) async {
    final id = preview.entryId;
    final CatalogueSource? source = id.startsWith(dhammatalksPrefix)
        ? dhammatalks
        : dharmaSeed;
    final draft = await source?.libraryDraft(id);
    if (draft == null) {
      throw source is DharmaSeedSource || source == null
          ? const ImportFailure(ImportFailureReason.dharmaSeedMissing)
          : ImportFailure(ImportFailureReason.notFound, id);
    }
    return _finish(id, preview.kind, choice, preview, draft: draft);
  }

  Future<ImportResult> _addFeedCourse(
    ImportPreview preview,
    ImportChoice choice,
  ) async {
    final matches = Map<String, String>.of(choice.episodeMatches);
    if (matches.isNotEmpty) await _verifyMatches(preview, matches);
    final result = await _saveFeed(preview, choice, () async {
      if ((preview.alreadyInLibrary &&
              await lib.db.entryById(preview.entryId) == null) ||
          (matches.isNotEmpty &&
              await lib.db.courseById(preview.entryId) !=
                  preview.episodeRevision?.course)) {
        throw const EpisodeDeferred();
      }
      await lib.storeFeed(
        episodeMatches: matches,
        notifyIfCreated: false,
        courseId: preview.entryId,
        feedUrl: preview.feedUrl!,
        feed: preview.feed!,
        episodeIds: preview.episodeIds,
        episodeOrder: choice.episodeOrder,
        etag: preview.etag,
        lastModified: preview.lastModified,
        now: _clock(),
      );
      return preview.entryId;
    }, course: true);
    // Explicit retries must invalidate even a pre-existing partial course.
    lib.onCourseAvailabilityChanged?.call(preview.entryId);
    return result;
  }

  Future<ImportResult> _saveFeed(
    ImportPreview preview,
    ImportChoice choice,
    Future<String> Function() store, {
    required bool course,
  }) async {
    final saved = await library.commitFeed<({String id, int deferred})>(
      allowInsert: true,
      group: choice.group,
      title: choice.title,
      storeContent: () async {
        final id = await store();
        final draft = await lib.draftFor(id, group: preview.group);
        if (draft == null) throw StateError('Missing feed content');
        final deferred = course
            ? (await PendingEpisodes.read(lib.db, id)).count
            : 0;
        return (draft: draft, result: (id: id, deferred: deferred));
      },
    );
    if (saved == null) throw StateError('Missing feed entry');
    return ImportResult(
      entryId: saved.result.id,
      kind: course ? LibraryKind.course : LibraryKind.single,
      alreadyPresent: !saved.added,
      deferredEpisodes: saved.result.deferred,
      matchedEpisodes: course ? choice.episodeMatches.length : 0,
    );
  }

  /// One episode of a feed as a single: the one picked, else the latest. Its
  /// ID is the same one it has inside the whole course, so adding it again,
  /// alone or from the course, finds this one.
  Future<ImportResult> _addFeedEpisode(
    ImportPreview preview,
    ImportChoice choice,
  ) async {
    final feed = preview.feed!;
    final wanted = choice.episodeId ?? preview.defaultEpisodeId;
    final picked = feed.episodes.firstWhere(
      (e) => e.guid == wanted,
      orElse: () => feed.episodes.last,
    );
    if (choice.episodeMatches.isNotEmpty ||
        preview.episodeIds[picked.guid]?.deferred == true ||
        feed.episodes.where((e) => e.guid == picked.guid).length != 1) {
      throw const EpisodeDeferred();
    }
    // Alone, an episode has no course to take its credit from, so it carries
    // the feed's artwork, author, page and licence itself.
    final episode = ParsedEpisode(
      guid: picked.guid,
      title: picked.title,
      audioUrl: picked.audioUrl,
      ordinal: picked.ordinal,
      description: picked.description,
      mimeType: picked.mimeType,
      lengthBytes: picked.lengthBytes,
      durationMs: picked.durationMs,
      publishedAt: picked.publishedAt,
      imageUrl: picked.imageUrl.isNotEmpty ? picked.imageUrl : feed.imageUrl,
      pageUrl: picked.pageUrl.isNotEmpty ? picked.pageUrl : feed.siteUrl,
      author: picked.author.isNotEmpty ? picked.author : feed.author,
    );
    return _saveFeed(
      preview,
      choice,
      () => lib.storeEpisode(
        episode,
        preservedId: preview.episodeIds[picked.guid],
        feed: feed,
        episodeIds: preview.episodeIds,
        feedUrl: preview.feedUrl!,
        licenseName: feed.licenseName,
        licenseUrl: feed.licenseUrl,
        now: _clock(),
      ),
      course: false,
    );
  }

  Future<ImportResult> _addAudioUrl(
    ImportPreview preview,
    ImportChoice choice,
  ) async {
    final id = preview.entryId;
    await lib.storeSingle(
      id: id,
      title: preview.title,
      audioUrl: preview.audioUrl!,
      mimeType: preview.mimeType ?? '',
      durationMs: preview.durationMs,
      pageUrl: '',
      now: _clock(),
    );
    return _finish(id, LibraryKind.single, choice, preview);
  }

  /// Keep every staged path until the whole import commits. A failed copy
  /// or transaction leaves all originals available to retry the preview.
  Future<ImportResult> _addFiles(
    ImportPreview preview,
    ImportChoice choice, {
    required bool asCourse,
  }) async {
    final roots = await temporaryDirectories?.call() ?? const <String>[];
    final temporary = {
      for (final file in preview.files)
        if (roots.any((root) => p.isWithin(root, file.path))) file.path,
    };
    final copied = <String>[];
    final moved = <String, String>{};
    final ImportResult result;
    try {
      result = await _storeFiles(
        preview,
        choice,
        asCourse: asCourse,
        temporary: temporary,
        copied: copied,
        moved: moved,
      );
    } catch (_) {
      for (final path in copied) {
        try {
          final origin = moved[path];
          if (origin != null) {
            // Put a moved file back, so the same preview can be added again.
            await File(path).rename(origin);
          } else {
            await File(path).delete();
          }
        } catch (e) {
          AppLogger.w('LIBRARY', 'Could not remove a partial import: $e');
        }
      }
      rethrow;
    }
    // A cleanup failure after commit must never undo a successful import.
    for (final path in temporary) {
      await _discardTemporary(path);
    }
    return result;
  }

  Future<ImportResult> _storeFiles(
    ImportPreview preview,
    ImportChoice choice, {
    required bool asCourse,
    required Set<String> temporary,
    required List<String> copied,
    required Map<String, String> moved,
  }) async {
    final stored = <StoredFile>[];
    for (var i = 0; i < preview.files.length; i++) {
      final file = preview.files[i];
      final id = newLibTrackId();
      final path = await _copyIntoStorage(
        file.path,
        id,
        mimeType: file.mimeType,
        temporary: temporary.contains(file.path),
        moved: moved,
      );
      copied.add(path);
      stored.add(
        StoredFile(
          id: id,
          title: titleFromFileName(file.name ?? file.path),
          path: path,
          mimeType: file.mimeType ?? '',
          durationMs: i < preview.fileDurationsMs.length
              ? preview.fileDurationsMs[i] ?? 0
              : 0,
        ),
      );
    }
    String? courseTitle;
    if (asCourse) {
      courseTitle = (choice.title?.trim().isNotEmpty ?? false)
          ? choice.title!.trim()
          : (preview.title.isNotEmpty ? preview.title : 'Imported audio');
    }
    final firstId = await lib.storeFiles(
      files: stored,
      detectedGroup: preview.group,
      group: choice.group,
      courseTitle: courseTitle,
      singleTitle: asCourse ? null : choice.title,
      now: _clock(),
    );
    return ImportResult(
      entryId: firstId,
      kind: asCourse ? LibraryKind.course : LibraryKind.single,
      addedCount: asCourse ? 1 : stored.length,
    );
  }

  /// Puts a file into app storage. The user's own file is copied and stays;
  /// a temporary copy (the picker's, the share target's, a folder import's)
  /// is moved when it can be, so a big folder is never on disk twice. A move
  /// is noted in [moved] so a failed import can put it back.
  Future<String> _copyIntoStorage(
    String source,
    String id, {
    String? mimeType,
    required bool temporary,
    required Map<String, String> moved,
  }) async {
    final directory = await storageDirectory();
    final folder = Directory(p.join(directory.path, 'library'));
    await folder.create(recursive: true);
    var extension = p.extension(source).toLowerCase();
    if (!_audioExtensions.contains(extension)) {
      extension = _extensionFor(mimeType) ?? '.audio';
    }
    final target = p.join(folder.path, '$id$extension');
    if (temporary) {
      try {
        await File(source).rename(target);
        moved[target] = source;
        return target;
      } on FileSystemException {
        // Another volume: fall through to a copy.
      }
    }
    try {
      await File(source).copy(target);
    } catch (_) {
      try {
        await File(target).delete();
      } catch (_) {}
      rethrow;
    }
    return target;
  }

  /// A picked or shared file is a cache copy that nothing else wants; a file
  /// the user pointed at by path is left alone.
  Future<void> _discardTemporary(String source) async {
    try {
      // Already moved into storage.
      if (!await File(source).exists()) return;
      await File(source).delete();
    } catch (e) {
      AppLogger.w('LIBRARY', 'Could not remove the temporary copy: $e');
    }
  }
}

/// A file extension for an audio MIME type, so a shared file with no name
/// still plays.
String? _extensionFor(String? mimeType) => switch (mimeType?.toLowerCase()) {
  'audio/mpeg' || 'audio/mp3' => '.mp3',
  'audio/mp4' || 'audio/x-m4a' || 'audio/m4a' || 'audio/aac' => '.m4a',
  'audio/ogg' || 'application/ogg' => '.ogg',
  'audio/opus' => '.opus',
  'audio/wav' || 'audio/x-wav' || 'audio/wave' => '.wav',
  'audio/flac' || 'audio/x-flac' => '.flac',
  _ => null,
};

/// Orders "Session 2" before "Session 10".
int _naturalCompare(String a, String b) {
  final pattern = RegExp(r'(\d+|\D+)');
  final left = pattern
      .allMatches(a.toLowerCase())
      .map((m) => m.group(0)!)
      .toList();
  final right = pattern
      .allMatches(b.toLowerCase())
      .map((m) => m.group(0)!)
      .toList();
  for (var i = 0; i < left.length && i < right.length; i++) {
    final x = int.tryParse(left[i]);
    final y = int.tryParse(right[i]);
    final c = (x != null && y != null)
        ? x.compareTo(y)
        : left[i].compareTo(right[i]);
    if (c != 0) return c;
  }
  return left.length.compareTo(right.length);
}
