import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/import_http.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/library/library_database.dart';

typedef EpisodeIdentity = ({String id, String? oldUrl});

String episodeAliasPrefix(String feedUrl) =>
    'episode-id:${libCourseIdFor(feedUrl)}:';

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

/// Resolve the exceptions to GUID-based IDs without writing during preview.
/// Never infer identity from an enclosure URL alone. A single media file
/// can represent several episodes, and malformed UTF-8 can collapse GUIDs.
Future<Map<String, EpisodeIdentity>> preservedEpisodeIds(
  LibraryDatabase db,
  String feedUrl,
  ParsedFeed feed,
  FetchResult response,
  String body,
) async {
  final aliases = await episodeAliases(db, feedUrl);
  final previous = _previousFeed(response, body);
  final existing = aliases.byId;
  if (existing.isEmpty && previous == null) return const {};
  final reserved = aliases.reserved;
  final oldByItem = <int, ParsedEpisode>{};
  final oldGuids = <String>{};
  final repeatedGuids = <String>{};
  for (final e in previous?.episodes ?? <ParsedEpisode>[]) {
    oldByItem[e.sourceIndex] = e;
    if (!oldGuids.add(e.guid)) repeatedGuids.add(e.guid);
  }
  final current = <String>{};
  for (final e in feed.episodes) {
    if (!current.add(e.guid)) repeatedGuids.add(e.guid);
  }
  final ids = <String, EpisodeIdentity>{};
  for (final e in feed.episodes) {
    final id = libEpisodeId(feedUrl, e.guid);
    if (reserved.contains(id)) {
      throw const FeedFormatException(
        'A GUID would overwrite a restored episode',
      );
    }
    final saved = existing[id];
    if (saved != null) {
      ids[e.guid] = (id: saved, oldUrl: null);
      continue;
    }
    // The enclosure itself may have changed decoding, including when
    // the URL supplies the GUID. Match the XML item, then verify the old
    // GUID and its old enclosure against the stored row.
    final old = oldByItem[e.sourceIndex];
    if (old == null || old.guid == e.guid) continue;
    final prior = libEpisodeId(feedUrl, old.guid);
    if (reserved.contains(prior) || await db.trackById(id) != null) continue;
    final row = await db.trackById(prior);
    if (row == null || row.guid != old.guid || row.audioUrl != old.audioUrl) {
      continue;
    }
    if (repeatedGuids.contains(e.guid) ||
        repeatedGuids.contains(old.guid) ||
        current.contains(old.guid)) {
      throw const FeedFormatException('Ambiguous legacy episode identity');
    }
    ids[e.guid] = (id: prior, oldUrl: old.audioUrl);
  }
  return ids;
}
