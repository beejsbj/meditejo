import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/import_http.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/utils/utils.dart'
    show audioFileName, getAudioFileExtension;

/// The preview's display ID and evidence from the response. No candidate
/// is an instruction to write to a different ID.
typedef EpisodeIdentity = ({
  String id,
  Set<String> candidates,
  bool deferred,
  String? duplicateRevision,
  bool persistent,
  bool exactReplacement,
  LibTrackRow? saved,
});

typedef FeedIdentities = ({Map<String, EpisodeIdentity> ids, int deferred});

/// Imported download filenames depend on both the ID and the URL suffix.
bool sameAudioExtension(String oldUrl, String newUrl) =>
    getAudioFileExtension(oldUrl) == getAudioFileExtension(newUrl);

// A confirmed episode can change containers while its downloaded copy stays
// in place. Only accept a plain filename for this exact track and file ID.
// The suffix is everything after the last dot, including URL parameters
// or a fragment. Exclude paths, controls, and the extra dot of a .part file.
final _episodeFile = RegExp(
  r'^(lib-track-[0-9a-f]{16})-\1\.[^./\\\x00-\x1f\x7f]*$',
);
String? episodeFileId(String name) => _episodeFile.firstMatch(name)?.group(1);

// episodeFileId excludes newlines. A single transfer keeps the original
// metadata value, and each additional name must have the very same owner.
Set<String> _downloadNames(String id, String? saved) {
  if (saved == null) return {};
  final names = saved.split('\n');
  if (names.any((name) => episodeFileId(name) != id)) return {};
  return names.toSet();
}

Future<({bool complete, bool pending})> _downloadState(String path) async {
  // Check the temporary name first so an atomic rename cannot make both
  // probes miss the transfer. Only the completed file is playable.
  final partial = await FileSystemEntity.type('$path.part', followLinks: false);
  final type = await FileSystemEntity.type(path, followLinks: false);
  return (
    complete: type == FileSystemEntityType.file,
    pending: partial == FileSystemEntityType.file,
  );
}

Future<Directory?> _downloadDirectory(
  Future<Directory> Function()? open,
) async {
  try {
    return await open?.call();
  } catch (_) {
    // Unavailable storage is not evidence that a download is gone.
    return null;
  }
}

Future<void> _saveTransfers(
  LibraryDatabase db,
  Directory? directory,
  String key,
  String previous,
  Set<String> names,
) async {
  final surviving = <String>[];
  for (final name in names) {
    if (directory != null) {
      final state = await _downloadState('${directory.path}/$name');
      if (!state.complete && !state.pending) continue;
    }
    surviving.add(name);
  }
  final value = surviving.join('\n');
  if (surviving.isEmpty) {
    await (db.delete(db.libraryMeta)..where((m) => m.key.equals(key))).go();
  } else if (value != previous) {
    await db.setMeta(key, value);
  }
}

/// A newer enclosure may finish downloading before an earlier transfer
/// renames its .part file. Prefer the newest format without losing either.
Future<void> rememberEpisodeDownload(
  LibraryDatabase db,
  LibTrackRow track,
  Future<Directory> Function()? downloadDirectory,
  Future<bool> Function(String, String)? hasEpisodeDownload,
) async {
  final id = track.id;
  final name = audioFileName(id, id, track.audioUrl);
  if (episodeFileId(name) != id) return;
  final key = LibraryDatabase.downloadKey(id);
  final saved = await db.metaValue(key);
  // The first transfer may still be waiting for its first bytes.
  if (saved == null) return db.setMeta(key, name);
  final directory = await _downloadDirectory(downloadDirectory);
  if (directory == null &&
      (downloadDirectory != null ||
          await hasEpisodeDownload?.call(id, track.audioUrl) != true)) {
    return;
  }
  await _saveTransfers(db, directory, key, saved, {
    name,
    ..._downloadNames(id, saved),
  });
}

/// A Downloads row remembers only one URL, which can name either format.
/// Before dropping a track keep the exact filenames of surviving transfers.
Future<void> retainEpisodeDownloads(
  LibraryDatabase db,
  String id,
  Future<Directory> Function()? downloadDirectory,
) async {
  final tracks = db.libTracks;
  final meta = db.libraryMeta;
  final key = Constant(LibraryDatabase.downloadKey('')) + tracks.id;
  final owner = isLibCourseId(id) ? tracks.courseId : tracks.id;
  final rows = await (db.select(tracks).join([
    innerJoin(meta, meta.key.equalsExp(key)),
  ])..where(owner.equals(id))).get();
  if (rows.isEmpty) return;
  final directory = await _downloadDirectory(downloadDirectory);
  for (final row in rows) {
    final track = row.readTable(tracks);
    final marker = row.readTable(meta);
    final current = audioFileName(track.id, track.id, track.audioUrl);
    final names = _downloadNames(track.id, marker.value);
    if (episodeFileId(current) == track.id) names.add(current);
    await _saveTransfers(db, directory, marker.key, marker.value, names);
  }
}

Future<String?> previousEpisodeDownload(
  LibraryDatabase db,
  Directory directory,
  String name,
) async {
  final id = episodeFileId(name);
  if (id == null) return null;
  final key = LibraryDatabase.downloadKey(id);
  final saved = await db.metaValue(key);
  if (saved == null) return null;
  var pending = false;
  for (final candidate in _downloadNames(id, saved)) {
    final path = '${directory.path}/$candidate';
    final state = await _downloadState(path);
    if (state.complete) return path;
    pending |= state.pending;
  }
  if (!pending) {
    // The file may have been removed outside the app. Keep a newer record
    // if the download changed while we checked the filesystem.
    await (db.delete(
      db.libraryMeta,
    )..where((m) => m.key.equals(key) & m.value.equals(saved))).go();
  }
  return null;
}

/// Downloads can still list the old format after a confirmed episode changes
/// its enclosure. Either filename must remove both completed copies.
Future<void> deleteEpisodeDownloads(
  LibraryDatabase db,
  Directory directory,
  String name,
) async {
  final id = episodeFileId(name);
  if (id == null) return;
  await db.transaction(() async {
    final key = LibraryDatabase.downloadKey(id);
    final saved = await db.metaValue(key);
    final names = _downloadNames(id, saved);
    if (names.contains(name)) {
      final current = await db.trackById(id);
      if (current != null) names.add(audioFileName(id, id, current.audioUrl));
    }
    names.add(name);
    for (final candidate in names) {
      if (episodeFileId(candidate) != id) continue;
      final path = '${directory.path}/$candidate';
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        await File(path).delete();
      }
    }
    if (saved != null) {
      await (db.delete(db.libraryMeta)..where((m) => m.key.equals(key))).go();
    }
  });
}

/// A second identity may have its own references even after its track was
/// deleted. Confirming a match must never combine the two histories.
Future<bool> episodeOwned(LibraryDatabase db, String id) async =>
    await db.trackById(id) != null || await _referenced(db, id);

Future<bool> _referenced(LibraryDatabase db, String id) async =>
    await db.positionOf(id) != null ||
    await db.entryById(id) != null ||
    await db.sessionContextOf(id) != null ||
    await (db.select(db.myCourseItems)
              ..where((t) => t.itemId.equals(id))
              ..limit(1))
            .getSingleOrNull() !=
        null ||
    await (db.select(db.occurrenceCompletions)
              ..where((t) => t.trackId.equals(id))
              ..limit(1))
            .getSingleOrNull() !=
        null ||
    await (db.select(db.libraryLabels)
              ..where((t) => t.sourceId.equals(id))
              ..limit(1))
            .getSingleOrNull() !=
        null;

String _aliasPrefix(String courseId) => 'episode-id:$courseId:';
String episodeAliasPrefix(String feedUrl) =>
    _aliasPrefix(libCourseIdFor(feedUrl));

// Reproduce the previous byte interpretation only to identify old rows.
// Titles, GUIDs and enclosures always come from the corrected parse.
ParsedFeed? _previousFeed(FetchResult response, String body) {
  final bytes = response.bytes;
  if (bytes == null) return null;
  final charset = RegExp(
    r'charset=([\w-]+)',
  ).firstMatch(response.contentType)?.group(1);
  final previous = const {'iso-8859-1', 'latin1', 'us-ascii'}.contains(charset)
      ? latin1.decode(bytes)
      : utf8.decode(bytes, allowMalformed: true);
  if (previous == body || !looksLikeFeed(previous)) return null;
  try {
    return parseFeed(previous, base: response.finalUri);
  } on FeedFormatException {
    return null;
  }
}

typedef EpisodeAliases = ({Map<String, String> byId, Set<String> reserved});

Future<EpisodeAliases> episodeAliases(
  LibraryDatabase db,
  String feedUrl,
) async {
  final prefix = episodeAliasPrefix(feedUrl);
  final aliases = await (db.select(
    db.libraryMeta,
  )..where((m) => m.key.like('$prefix%'))).get();
  final byId = {
    for (final a in aliases) a.key.substring(prefix.length): a.value,
  };
  final reserved = byId.values.toSet();
  if (reserved.length != byId.length) {
    throw const FeedFormatException('Conflicting episode aliases');
  }
  return (byId: byId, reserved: reserved);
}

/// A refusal to store a single or create an empty course is distinct from
/// a format error. The feed itself may contain other, playable episodes.
class EpisodeDeferred implements Exception {
  const EpisodeDeferred();
}

/// Independent sets of opaque IDs. No set maps a new GUID to an
/// old row. No raw feed contents, URLs or titles are retained here.
class PendingEpisodes {
  PendingEpisodes(
    this.deferred,
    this.frozen,
    this.duplicates, [
    this.revision = '',
  ]);

  final Set<String> deferred;
  final Set<String> frozen;

  // A repeated GUID blocks this response (including a later 304). Only
  // evidence of a saved conflict should outlive the response.
  final Set<String> duplicates;
  final String revision;
  final previousDuplicates = <String>{};
  final _listed = <String>{};

  int get count => {...deferred, ...duplicates}.length;
  String? revisionFor(String id) =>
      previousDuplicates.contains(id) ? revision : null;

  Future<void> beginResponse(
    LibraryDatabase db,
    String feedUrl,
    ParsedFeed feed,
  ) async {
    previousDuplicates.addAll(duplicates);
    final omitted = {...duplicates};
    duplicates.clear();
    for (final e in feed.episodes) {
      if (omitted.isNotEmpty) omitted.remove(libEpisodeId(feedUrl, e.guid));
      if (!_listed.add(e.guid)) duplicates.add(libEpisodeId(feedUrl, e.guid));
    }
    // A trimmed response says nothing about which talk will return. The
    // saved row can still acquire a bookmark or download in the meantime.
    for (final id in omitted) {
      if (await db.trackById(id) != null) duplicates.add(id);
    }
  }

  static String key(String courseId) => 'pending-episodes:$courseId';

  static Future<PendingEpisodes> read(
    LibraryDatabase db,
    String courseId,
  ) async {
    final raw = await db.metaValue(key(courseId));
    if (raw == null) return PendingEpisodes({}, {}, {});
    final data = jsonDecode(raw) as Map<String, dynamic>;
    return PendingEpisodes(
      Set<String>.from(data['deferred'] as List),
      Set<String>.from(data['frozen'] as List),
      Set<String>.from(data['duplicates'] as List? ?? const []),
      data['revision'] as String? ?? '',
    );
  }

  /// Removing a feed drops its tracks and positions, but other courses,
  /// pins, history and downloaded files can still refer to the same IDs.
  /// Check after deletion using the original filename for offline media.
  static Future<void> retainOwned(
    LibraryDatabase db,
    String courseId,
    List<LibTrackRow> removed,
    Future<bool> Function(String, String)? inUse,
  ) async {
    final pending = await read(db, courseId);
    if (pending.count == 0) return;
    final urls = {for (final row in removed) row.id: row.audioUrl};
    final owned = <String>{};
    // A confirmed alias also survives removal. Its downloaded copy may
    // have a different filename from the last enclosure.
    final prefix = _aliasPrefix(courseId);
    for (final id in {
      ...pending.deferred,
      ...pending.duplicates,
      ...pending.frozen,
    }) {
      if (await db.metaValue('$prefix$id') != null ||
          await episodeOwned(db, id) ||
          await inUse?.call(id, urls[id] ?? '') == true) {
        owned.add(id);
      }
    }
    // The sets intentionally do not pair spellings. If a saved side
    // survives, do not guess which withheld spelling belongs to it.
    pending.frozen.retainAll(owned);
    if (pending.frozen.isEmpty) pending.deferred.retainAll(owned);
    pending.deferred.addAll(pending.duplicates.intersection(owned));
    pending.duplicates.clear();
    await pending.save(db, courseId);
  }

  static Future<void> clear(LibraryDatabase db, String courseId) async {
    await (db.delete(
      db.libraryMeta,
    )..where((m) => m.key.equals(key(courseId)))).go();
  }

  Future<void> save(LibraryDatabase db, String courseId) async {
    if (count == 0) return clear(db, courseId);
    await db.setMeta(
      key(courseId),
      jsonEncode({
        'deferred': deferred.toList(),
        'frozen': frozen.toList(),
        'duplicates': duplicates.toList(),
        if (duplicates.isNotEmpty)
          'revision': _listed.isEmpty ? revision : newDuplicateRevision(),
      }),
    );
  }

  // A pass inspects every playable item before writing any of them.
  Map<String, List<String>>? _damaged;

  /// References can preserve any subset of accents while adjacent literal
  /// bytes turn into U+FFFD. Compare with actual saved spellings, without
  /// generating the combinations. Index damaged rows once per inspection.
  Future<Iterable<String>> _mixedReferences(
    LibraryDatabase db,
    String feedUrl,
    String guid,
  ) async {
    final text = _unescape(guid);
    if (_nonAscii.allMatches(text).take(2).length < 2) return const [];
    String key(String s) => s.replaceAll(_nonAscii, '�');
    if (_damaged == null) {
      final rows =
          await (db.select(db.libTracks)..where(
                (t) =>
                    (t.courseId.equals(libCourseIdFor(feedUrl)) |
                        t.courseId.isNull()) &
                    (t.guid.contains('�') |
                        t.guid.upper().contains('%EF%BF%BD')),
              ))
              .get();
      _damaged = {};
      for (final row in rows) {
        if (row.id != libEpisodeId(feedUrl, row.guid)) continue;
        (_damaged![key(_unescape(row.guid))] ??= []).add(row.guid);
      }
    }
    final matches = _damaged![key(text)] ?? const <String>[];
    return matches.where((candidate) {
      final old = _unescape(candidate).runes.iterator;
      for (final c in text.runes) {
        if (!old.moveNext() || (old.current != c && old.current != 0xfffd)) {
          return false;
        }
      }
      return !old.moveNext();
    });
  }

  /// Re-evaluate evidence against the current database before writing.
  Future<LibTrackRow?> inspect(
    LibraryDatabase db,
    String feedUrl,
    EpisodeAliases aliases,
    ParsedEpisode episode,
    Set<String> candidates, {
    bool exactReplacement = false,
    Future<bool> Function(String, String)? inUse,
  }) async {
    final guid = episode.guid;
    final id = libEpisodeId(feedUrl, guid);
    final alias = aliases.byId[id];
    final duplicate = duplicates.contains(id);
    if (alias != null) {
      // A duplicate or a canonical row recreated by an older build no
      // longer identifies one confirmed track. Preserve both ranks too.
      if (duplicate || await db.trackById(id) != null) {
        deferred.add(id);
        frozen.add(alias);
      }
      return null;
    }
    if (duplicate || previousDuplicates.contains(id)) {
      // A bare catalogue row can refresh once a publisher fixes its feed.
      // A bookmark, play or download might belong to either of the talks.
      final row = await db.trackById(id);
      if (await _referenced(db, id) ||
          await inUse?.call(id, row?.audioUrl ?? episode.audioUrl) == true) {
        deferred.add(id);
      }
    }
    if (candidates.isEmpty) return null;
    final found = <LibTrackRow>[];
    for (final candidate in {
      ...candidates,
      ...await _mixedReferences(db, feedUrl, guid),
    }) {
      final prior = libEpisodeId(feedUrl, candidate);
      if (aliases.reserved.contains(prior)) continue;
      final row = await db.trackById(prior);
      if (row != null && row.guid == candidate) {
        if (candidate == guid) {
          // Both this response and the original insert need lossless
          // evidence. A legacy row cannot prove its original spelling.
          if (!exactReplacement ||
              await db.metaValue(LibraryDatabase.decodedEpisodeKey(id)) !=
                  '1') {
            deferred.add(id);
          }
          continue;
        }
        if (!hasReplacement(guid) && !hasReplacement(candidate)) {
          if ((await db.trackById(id))?.guid == guid) continue;
          // When only one spelling is stored, co-occurrence alone cannot
          // rule out an old misdecode. Require two unique current GUIDs and
          // evidence that the saved row started with the corrected decoder.
          if (!duplicate &&
              _listed.contains(candidate) &&
              !blocks(prior) &&
              await db.metaValue(LibraryDatabase.decodedEpisodeKey(prior)) ==
                  '1') {
            continue;
          }
        }
        deferred.add(id);
        frozen.add(prior);
        found.add(row);
      }
    }
    return found.length == 1 ? found.single : null;
  }

  /// Called only inside the feed transaction after inspecting *all* items.
  /// Resolving one must leave its unchosen siblings on hold.
  Future<void> confirm(
    LibraryDatabase db,
    String feedUrl,
    EpisodeAliases aliases,
    String guid,
    LibTrackRow saved,
  ) async {
    final id = libEpisodeId(feedUrl, guid);
    if (!deferred.contains(id) ||
        !frozen.contains(saved.id) ||
        aliases.byId.containsKey(id) ||
        aliases.byId.containsKey(saved.id) ||
        aliases.reserved.contains(id) ||
        aliases.reserved.contains(saved.id) ||
        await episodeOwned(db, id)) {
      throw const EpisodeDeferred();
    }
    await db.setMeta('${episodeAliasPrefix(feedUrl)}$id', saved.id);
    await db.updateTrack(saved.id, LibTracksCompanion(guid: Value(guid)));
    aliases.byId[id] = saved.id;
    aliases.reserved.add(saved.id);
    deferred.remove(id);
    frozen.remove(saved.id);
  }

  bool blocks(String id) =>
      deferred.contains(id) || frozen.contains(id) || duplicates.contains(id);
}

bool hasReplacement(String guid) =>
    guid.contains('�') || guid.toUpperCase().contains('%EF%BF%BD');

final _nonAscii = RegExp(r'[^\x00-\x7f]', unicode: true);

String _unescape(String guid) {
  if (guid.contains('%')) {
    try {
      return Uri.decodeFull(guid);
    } on ArgumentError {
      // An opaque GUID need not be a well-formed URI.
    } on FormatException {
      // Invalid UTF-8 inside an escape.
    }
  }
  return guid;
}

/// Even if the publisher has already switched to UTF-8, the saved row
/// could be from a Latin-1 or Windows-1252 window. Use these projections
/// only to withhold writes, never as proof of identity.
Set<String> legacyCandidates(String guid) {
  const c1 =
      '€\u0081‚ƒ„…†‡ˆ‰Š‹Œ\u008dŽ\u008f'
      '\u0090‘’“”•–—˜™š›œ\u009džŸ';
  final result = <String>{};
  void project(String text, {bool uri = false}) {
    if (text.codeUnits.every((c) => c <= 127)) return;
    void add(String value) {
      final candidate = uri ? Uri.encodeFull(value) : value;
      if (candidate != guid || hasReplacement(candidate)) {
        result.add(candidate);
      }
    }

    if (text.contains('�')) add(text);
    add(latin1.decode(utf8.encode(text)));
    final bytes = <int>[];
    for (final code in text.runes) {
      if (code <= 255) {
        bytes.add(code);
      } else {
        final index = c1.indexOf(String.fromCharCode(code));
        if (index < 0) {
          // A scalar outside both byte repertoires can survive as an XML
          // character reference even when adjacent literal bytes are lost.
          bytes.addAll(utf8.encode(String.fromCharCode(code)));
        } else {
          bytes.add(index + 0x80);
        }
      }
    }
    add(utf8.decode(bytes, allowMalformed: true));
  }

  project(guid);
  final decoded = _unescape(guid);
  if (decoded != guid) project(decoded, uri: true);
  return result;
}

// A parsed U+FFFD can come from an XML character reference or from a
// literal in well-formed UTF-8. Never trust a tolerant decoder substitution.
bool _losslessReplacement(FetchResult response, String body) {
  if (!body.contains('�')) return true;
  final bytes = response.bytes;
  if (bytes == null) return false;
  try {
    return utf8.decode(bytes) == body;
  } on FormatException {
    return false;
  }
}

Future<FeedIdentities> preservedEpisodeIds(
  LibraryDatabase db,
  String feedUrl,
  ParsedFeed feed,
  FetchResult response,
  String body, {
  Future<bool> Function(String, String)? inUse,
}) async {
  final aliases = await episodeAliases(db, feedUrl);
  final previous = _previousFeed(response, body);
  final pending = await PendingEpisodes.read(db, libCourseIdFor(feedUrl));
  await pending.beginResponse(db, feedUrl, feed);
  final byItem = {
    for (final e in previous?.episodes ?? <ParsedEpisode>[])
      e.sourceIndex: e.guid,
  };
  final candidates = <String, Set<String>>{};
  final noLostBytes = _losslessReplacement(response, body);
  final saved = <String, LibTrackRow?>{};
  for (final e in feed.episodes) {
    final old = byItem[e.sourceIndex];
    if (old != null && old != e.guid) {
      (candidates[e.guid] ??= <String>{}).add(old);
    }
  }
  for (final e in feed.episodes) {
    final id = libEpisodeId(feedUrl, e.guid);
    // A literal return of the old GUID must not overwrite a confirmed
    // match or prevent unrelated items from refreshing.
    if (aliases.reserved.contains(id)) pending.deferred.add(id);
    (candidates[e.guid] ??= <String>{}).addAll(legacyCandidates(e.guid));
    saved[e.guid] = await pending.inspect(
      db,
      feedUrl,
      aliases,
      e,
      candidates[e.guid]!,
      exactReplacement: noLostBytes && hasReplacement(e.guid),
      inUse: inUse,
    );
  }
  final ids = <String, EpisodeIdentity>{};
  for (final e in feed.episodes) {
    final id = libEpisodeId(feedUrl, e.guid);
    if (aliases.byId.containsKey(id) ||
        candidates[e.guid]!.isNotEmpty ||
        pending.blocks(id) ||
        pending.previousDuplicates.contains(id)) {
      ids[e.guid] = (
        id: aliases.byId[id] ?? id,
        candidates: candidates[e.guid]!,
        deferred: pending.blocks(id),
        duplicateRevision: pending.revisionFor(id),
        persistent:
            pending.deferred.contains(id) || pending.frozen.contains(id),
        exactReplacement: noLostBytes && hasReplacement(e.guid),
        saved: saved[e.guid],
      );
    }
  }
  return (ids: ids, deferred: pending.count);
}
