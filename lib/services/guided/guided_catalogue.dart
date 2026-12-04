import 'dart:convert';

import 'package:flutter/foundation.dart';

/// One of Meditejo's own guided sessions, as the bundled manifest describes
/// it. The audio is one file in the release, never bundled in the app.
@immutable
class GuidedSession {
  const GuidedSession({
    required this.id,
    required this.asset,
    required this.title,
    required this.durationMs,
    this.description = '',
    this.sources = '',
  });

  factory GuidedSession.fromJson(Map<String, dynamic> json) => GuidedSession(
    id: json['id'] as String,
    asset: json['asset'] as String,
    title: json['title'] as String,
    durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
    description: json['description'] as String? ?? '',
    sources: json['sources'] as String? ?? '',
  );

  final String id;

  /// The file's name in the release (`metta.mp3`).
  final String asset;
  final String title;
  final int durationMs;

  /// What the session is, in a line or two.
  final String description;

  /// Who and what its words draw on, as one line; empty when nothing is
  /// credited.
  final String sources;
}

/// A session another source owns (a Dharma Seed talk) that a bundle lists,
/// described here so the bundle reads offline. It plays through its own
/// source.
@immutable
class GuidedExternal {
  const GuidedExternal({
    required this.id,
    required this.title,
    this.teacher = '',
    this.durationMs = 0,
  });

  factory GuidedExternal.fromJson(Map<String, dynamic> json) => GuidedExternal(
    id: json['id'] as String,
    title: json['title'] as String,
    teacher: json['teacher'] as String? ?? '',
    durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
  );

  final String id;
  final String title;
  final String teacher;
  final int durationMs;
}

/// A course (in order, with progress) or a shelf (to pick from).
@immutable
class GuidedBundle {
  const GuidedBundle({
    required this.id,
    required this.title,
    required this.items,
    this.description = '',
    this.shelf = false,
    this.sections = const {},
  });

  /// `items` lists session IDs in order; a `{"section": "Grounding"}` entry
  /// heads the sessions after it.
  factory GuidedBundle.fromJson(Map<String, dynamic> json) {
    final items = <String>[];
    final sections = <String, String>{};
    String? section;
    for (final entry in json['items'] as List) {
      if (entry is Map) {
        section = entry['section'] as String?;
        continue;
      }
      final id = entry as String;
      items.add(id);
      if (section != null) sections[id] = section;
    }
    return GuidedBundle(
      id: json['id'] as String,
      title: json['title'] as String,
      description: json['description'] as String? ?? '',
      shelf: json['shelf'] as bool? ?? false,
      items: items,
      sections: sections,
    );
  }

  final String id;
  final String title;
  final String description;

  /// A shelf shows no progress and never feeds Continue.
  final bool shelf;

  /// Session IDs in order: this catalogue's, or another source's.
  final List<String> items;

  /// The heading each session sits under, by session ID; empty when the
  /// bundle has none.
  final Map<String, String> sections;
}

/// The bundled manifest (`assets/guided/manifest.json`): every session, the
/// other sources' sessions the bundles list, and the bundles in library order.
@immutable
class GuidedCatalogue {
  GuidedCatalogue({
    required this.release,
    required List<GuidedSession> sessions,
    List<GuidedExternal> external = const [],
    required this.bundles,
  }) : sessions = {for (final s in sessions) s.id: s},
       external = {for (final e in external) e.id: e};

  /// The newest manifest layout this build reads.
  static const format = 1;

  factory GuidedCatalogue.fromJson(Map<String, dynamic> json) {
    final layout = (json['format'] as num?)?.toInt() ?? 0;
    if (layout > format) {
      throw FormatException(
        'Guided manifest format $layout is newer than $format',
      );
    }
    return GuidedCatalogue(
      release: json['release'] as String,
      sessions: [
        for (final s in json['sessions'] as List)
          GuidedSession.fromJson(s as Map<String, dynamic>),
      ],
      external: [
        for (final e in json['external'] as List? ?? const [])
          GuidedExternal.fromJson(e as Map<String, dynamic>),
      ],
      bundles: [
        for (final b in json['bundles'] as List)
          GuidedBundle.fromJson(b as Map<String, dynamic>),
      ],
    );
  }

  static GuidedCatalogue decode(String text) =>
      GuidedCatalogue.fromJson(jsonDecode(text) as Map<String, dynamic>);

  /// The release tag the audio was published under (`guided-2026-12-04`).
  final String release;

  /// By ID, in the manifest's order.
  final Map<String, GuidedSession> sessions;
  final Map<String, GuidedExternal> external;
  final List<GuidedBundle> bundles;

  GuidedBundle? bundle(String id) {
    for (final b in bundles) {
      if (b.id == id) return b;
    }
    return null;
  }

  /// The bundles that list [sessionId], in library order.
  Iterable<GuidedBundle> bundlesListing(String sessionId) =>
      bundles.where((b) => b.items.contains(sessionId));

  /// The length of everything [bundle] lists that this manifest knows.
  int durationOf(GuidedBundle bundle) => bundle.items.fold(
    0,
    (sum, id) =>
        sum + (sessions[id]?.durationMs ?? external[id]?.durationMs ?? 0),
  );
}
