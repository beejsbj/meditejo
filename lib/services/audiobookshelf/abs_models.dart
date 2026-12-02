import 'package:flutter/foundation.dart';
import 'package:medito/services/library/library_models.dart';

/// The account an API key belongs to, as `GET /api/me` gives it.
@immutable
class AbsUser {
  const AbsUser({required this.username, required this.libraryIds});

  final String username;

  /// Libraries the account may open; empty when it may open all of them.
  final List<String> libraryIds;

  factory AbsUser.fromJson(Map<String, dynamic> json) => AbsUser(
    username: _string(json['username']),
    libraryIds: [
      for (final id in (json['librariesAccessible'] as List?) ?? const [])
        if (id is String) id,
    ],
  );
}

/// One library on the server.
@immutable
class AbsLibrary {
  const AbsLibrary({
    required this.id,
    required this.name,
    required this.mediaType,
  });

  final String id;
  final String name;

  /// `book` or `podcast`. Only book libraries are read: an item's audio files
  /// are its sessions.
  final String mediaType;

  bool get isBooks => mediaType == 'book';

  factory AbsLibrary.fromJson(Map<String, dynamic> json) => AbsLibrary(
    id: _string(json['id']),
    name: _string(json['name']),
    mediaType: _string(json['mediaType']),
  );
}

/// One session: an audio file of an item, in play order.
@immutable
class AbsTrack {
  const AbsTrack({
    required this.ino,
    required this.index,
    required this.title,
    required this.durationMs,
    this.mimeType = '',
    this.fileName = '',
  });

  /// The file's inode number; with the item ID it names the file.
  final String ino;
  final int index;
  final String title;
  final int durationMs;
  final String mimeType;
  final String fileName;

  factory AbsTrack.fromJson(Map<String, dynamic> json) {
    final meta = _map(json['metadata']);
    final tags = _map(json['metaTags']);
    final fileName = _string(meta['filename']);
    final tagTitle = _string(tags['tagTitle']).trim();
    return AbsTrack(
      ino: _string(json['ino']).isNotEmpty
          ? _string(json['ino'])
          : _inoFromContentUrl(_string(json['contentUrl'])),
      index: _int(json['index']),
      title: tagTitle.isNotEmpty
          ? tagTitle
          : sessionTitleFromFile(
              fileName.isNotEmpty ? fileName : _string(json['title']),
            ),
      durationMs: (_double(json['duration']) * 1000).round(),
      mimeType: _string(json['mimeType']),
      fileName: fileName,
    );
  }

  Map<String, dynamic> toJson() => {
    'ino': ino,
    'index': index,
    'metaTags': {'tagTitle': title},
    'duration': durationMs / 1000,
    'mimeType': mimeType,
    'metadata': {'filename': fileName},
  };

  static String _inoFromContentUrl(String url) {
    final cut = url.lastIndexOf('/');
    return cut < 0 ? '' : url.substring(cut + 1);
  }
}

/// A library item: a course whose sessions are its audio files.
@immutable
class AbsItem {
  const AbsItem({
    required this.id,
    required this.title,
    this.author = '',
    this.description = '',
    this.genres = const [],
    this.tags = const [],
    this.durationMs = 0,
    this.trackCount = 0,
    this.hasCover = false,
    this.tracks,
  });

  final String id;
  final String title;

  /// The author, or the folder above the item when it has none.
  final String author;
  final String description;
  final List<String> genres;
  final List<String> tags;
  final int durationMs;
  final int trackCount;
  final bool hasCover;

  /// The sessions in play order; null when read from a listing, which leaves
  /// them out.
  final List<AbsTrack>? tracks;

  /// Practice or Talks, from the item's genres and tags (see [absGroupOf]).
  LibraryGroup get group => absGroupOf([...genres, ...tags]);

  factory AbsItem.fromJson(Map<String, dynamic> json) {
    final media = _map(json['media']);
    final meta = _map(media['metadata']);
    final rawTracks = media['tracks'];
    final tracks = rawTracks is List
        ? ([
            for (final t in rawTracks)
              if (t is Map) AbsTrack.fromJson(t.cast<String, dynamic>()),
          ]..sort((a, b) => a.index.compareTo(b.index)))
        : null;
    return AbsItem(
      id: _string(json['id']),
      title: _string(meta['title']),
      author: _authorOf(meta),
      description: _string(meta['description']),
      genres: _strings(meta['genres']),
      tags: _strings(media['tags']),
      durationMs: (_double(media['duration']) * 1000).round(),
      trackCount: tracks?.length ?? _int(media['numTracks']),
      hasCover: _string(media['coverPath']).isNotEmpty,
      tracks: tracks,
    );
  }

  /// What the device keeps between launches; reads back with [fromJson].
  Map<String, dynamic> toJson() => {
    'id': id,
    'media': {
      'metadata': {
        'title': title,
        'authorName': author,
        'description': description,
        'genres': genres,
      },
      'tags': tags,
      'duration': durationMs / 1000,
      'numTracks': trackCount,
      'coverPath': hasCover ? 'cover' : null,
      if (tracks != null) 'tracks': [for (final t in tracks!) t.toJson()],
    },
  };

  static String _authorOf(Map<String, dynamic> meta) {
    final name = _string(meta['authorName']);
    if (name.isNotEmpty) return absReadableName(name);
    final authors = meta['authors'];
    if (authors is List && authors.isNotEmpty && authors.first is Map) {
      return absReadableName(_string((authors.first as Map)['name']));
    }
    return '';
  }
}

/// A file name as a session title: without its extension, a leading track
/// number (`03_`, `12 - `) or underscores.
String sessionTitleFromFile(String fileName) {
  var name = fileName.trim();
  final dot = name.lastIndexOf('.');
  if (dot > 0) name = name.substring(0, dot);
  name = name.replaceFirst(RegExp(r'^\d{1,3}\s*[-_.)]\s*'), '');
  return absReadableName(name);
}

/// Folder-style names (`Some_Folder`) as words.
String absReadableName(String value) =>
    value.replaceAll('_', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

/// Practice or Talks from an item's genres and tags. A label that says talk
/// (`Talk`, `Talks`, `Lecture`, `Theory`) makes it Talks unless another says
/// practice (`Practice`, `Meditation`, `Guided`); with neither, Practice, the
/// app's default.
LibraryGroup absGroupOf(Iterable<String> labels) {
  var talk = false;
  var practice = false;
  for (final raw in labels) {
    final label = raw.trim().toLowerCase();
    if (_talkLabels.contains(label)) talk = true;
    if (_practiceLabels.contains(label)) practice = true;
  }
  return talk && !practice ? LibraryGroup.talks : LibraryGroup.practice;
}

const _talkLabels = {'talk', 'talks', 'lecture', 'lectures', 'theory'};
const _practiceLabels = {
  'practice',
  'practices',
  'meditation',
  'meditations',
  'guided',
  'guided meditation',
};

Map<String, dynamic> _map(Object? value) =>
    value is Map ? value.cast<String, dynamic>() : const {};

String _string(Object? value) => value is String ? value : '';

List<String> _strings(Object? value) => [
  for (final v in value is List ? value : const []) if (v is String) v,
];

int _int(Object? value) => value is num ? value.toInt() : 0;

double _double(Object? value) => value is num ? value.toDouble() : 0;
