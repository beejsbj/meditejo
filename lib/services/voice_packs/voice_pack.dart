import 'package:flutter/foundation.dart';

/// One spoken line of a voice pack: a short clip the timer plays at an
/// interval (#153).
@immutable
class VoiceLine {
  const VoiceLine({
    required this.id,
    required this.text,
    required this.file,
    this.fn = '',
    this.duration = 0,
  });

  /// The line's id in the catalogue it came from; unique in its pack.
  final String id;
  final String text;

  /// What the line does (return, remind, widen, pointer, phrase).
  final String fn;

  /// Seconds, as the pack says.
  final double duration;

  /// The clip's file name, inside the pack's folder.
  final String file;

  Map<String, Object?> toJson() => {
    'id': id,
    'text': text,
    'fn': fn,
    'duration': duration,
    'file': file,
  };
}

/// A pack of spoken lines in one voice and one mood (metta, breath...): what
/// "Voice" in a timer sit plays from, a line at each interval.
///
/// Its manifest (`meditejo-voice-pack`, version 1) is the one
/// `tmi-guided/cue_packs.py` writes:
///
/// ```json
/// {"format": "meditejo-voice-pack", "version": 1, "id": "metta",
///  "title": "Metta", "voice": "Kim T.", "lufs": -19,
///  "lines": [{"id": "cue-phr-you-1", "text": "May you be free from suffering.",
///             "fn": "phrase", "duration": 2.7, "file": "cue-phr-you-1.mp3"}]}
/// ```
@immutable
class VoicePack {
  const VoicePack({
    required this.id,
    required this.title,
    required this.lines,
    this.voice = '',
  });

  static const format = 'meditejo-voice-pack';
  static const version = 1;

  /// More lines than this is not a pack of cues.
  static const maxLines = 200;

  /// A line this long is not a cue, and Android's sound pool, which decodes a
  /// clip whole into about 1 MiB, would refuse it.
  static const maxLineSeconds = 11.0;

  /// Lowercase letters, digits and dashes: it names the pack's folder.
  static final idPattern = RegExp(r'^[a-z0-9][a-z0-9-]{0,63}$');

  /// A plain file name with an audio extension, never a path.
  static final filePattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9._-]{0,99}\.(mp3|m4a|ogg|opus|wav)$',
  );

  final String id;
  final String title;

  /// Who speaks it, as the pack names the voice.
  final String voice;
  final List<VoiceLine> lines;

  Map<String, Object?> toJson() => {
    'format': format,
    'version': version,
    'id': id,
    'title': title,
    'voice': voice,
    'lines': [for (final l in lines) l.toJson()],
  };

  /// The pack [json] describes, or null when it is not one this app can
  /// play: another format, a newer version, an unsafe id or file name, or no
  /// line left once the unusable ones are skipped.
  static VoicePack? tryParse(Object? json) => tryParseEntries(json)?.pack;

  /// [tryParse], with the manifest entry each kept line was read from
  /// ([entries] runs beside the pack's lines), so a line's clip is taken
  /// from its own entry and never from a skipped one that named the same
  /// file.
  static ({VoicePack pack, List<Map<Object?, Object?>> entries})?
  tryParseEntries(Object? json) {
    if (json is! Map) return null;
    if (json['format'] != format) return null;
    final v = json['version'];
    if (v is! num || v > version) return null;
    final id = json['id'];
    final title = json['title'];
    if (id is! String || !idPattern.hasMatch(id)) return null;
    if (title is! String || title.trim().isEmpty) return null;
    final rawLines = json['lines'];
    if (rawLines is! List || rawLines.length > maxLines) return null;
    final seenIds = <String>{};
    final seenFiles = <String>{};
    final lines = <VoiceLine>[];
    final entries = <Map<Object?, Object?>>[];
    for (final raw in rawLines) {
      final line = _line(raw);
      if (line == null) continue;
      // The first line to use an id or a file keeps it; a duplicate claims
      // neither, so a later line it clashed with on one of them still fits.
      if (seenIds.contains(line.id) || seenFiles.contains(line.file)) continue;
      seenIds.add(line.id);
      seenFiles.add(line.file);
      lines.add(line);
      entries.add(raw as Map<Object?, Object?>);
    }
    if (lines.isEmpty) return null;
    final voice = json['voice'];
    return (
      pack: VoicePack(
        id: id,
        title: title.trim(),
        voice: voice is String ? voice.trim() : '',
        lines: List.unmodifiable(lines),
      ),
      entries: List.unmodifiable(entries),
    );
  }

  static VoiceLine? _line(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final text = raw['text'];
    final file = raw['file'];
    if (id is! String || id.isEmpty || text is! String) return null;
    if (file is! String || !filePattern.hasMatch(file)) return null;
    final duration = raw['duration'];
    final seconds = duration is num && duration.isFinite
        ? duration.toDouble()
        : 0.0;
    if (seconds > maxLineSeconds) return null;
    final fn = raw['fn'];
    return VoiceLine(
      id: id,
      text: text,
      file: file,
      fn: fn is String ? fn : '',
      duration: seconds,
    );
  }
}
