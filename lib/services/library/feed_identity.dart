import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/import_http.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/services/library/library_database.dart';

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

/// Resolve the exceptions to GUID-based IDs without writing during preview.
/// Never infer identity from an enclosure URL alone. A single media file
/// can represent several episodes, and malformed UTF-8 can collapse GUIDs.
Future<Map<String, String>> preservedEpisodeIds(
  LibraryDatabase db,
  String feedUrl,
  ParsedFeed feed,
  FetchResult response,
  String body,
) async {
  final prefix = episodeAliasPrefix(feedUrl);
  final aliases = await (db.select(
    db.libraryMeta,
  )..where((m) => m.key.like('$prefix%'))).get();
  final previous = _previousFeed(response, body);
  if (aliases.isEmpty && previous == null) return const {};

  final existing = {
    for (final a in aliases) a.key.substring(prefix.length): a.value,
  };
  final reserved = existing.values.toSet();
  final oldByUrl = <String, ParsedEpisode>{};
  final duplicateUrls = <String>{};
  final oldGuids = <String>{};
  final repeatedGuids = <String>{};
  for (final e in previous?.episodes ?? <ParsedEpisode>[]) {
    if (oldByUrl.containsKey(e.audioUrl)) duplicateUrls.add(e.audioUrl);
    oldByUrl[e.audioUrl] = e;
    if (!oldGuids.add(e.guid)) repeatedGuids.add(e.guid);
  }
  final urls = <String>{};
  final current = <String>{};
  for (final e in feed.episodes) {
    if (!urls.add(e.audioUrl)) duplicateUrls.add(e.audioUrl);
    if (!current.add(e.guid)) repeatedGuids.add(e.guid);
  }
  final ids = <String, String>{};
  for (final e in feed.episodes) {
    final id = libEpisodeId(feedUrl, e.guid);
    if (reserved.contains(id)) {
      throw const FeedFormatException(
        'A GUID would overwrite a restored episode',
      );
    }
    final saved = existing[id];
    if (saved != null) {
      ids[e.guid] = saved;
      continue;
    }
    final old = oldByUrl[e.audioUrl];
    if (old == null || old.guid == e.guid) continue;
    final prior = libEpisodeId(feedUrl, old.guid);
    if (reserved.contains(prior) || await db.trackById(id) != null) continue;
    final row = await db.trackById(prior);
    if (row == null || row.guid != old.guid || row.audioUrl != e.audioUrl) {
      continue;
    }
    if (duplicateUrls.contains(e.audioUrl) ||
        repeatedGuids.contains(e.guid) ||
        repeatedGuids.contains(old.guid) ||
        current.contains(old.guid)) {
      throw const FeedFormatException('Ambiguous legacy episode identity');
    }
    ids[e.guid] = prior;
  }
  return ids;
}
