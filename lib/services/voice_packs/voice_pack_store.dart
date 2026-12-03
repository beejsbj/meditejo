import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:medito/services/voice_packs/voice_pack.dart';

/// Why a voice pack could not be added.
class VoicePackException implements Exception {
  const VoicePackException(this.message);
  final String message;
  @override
  String toString() => 'VoicePackException: $message';
}

/// The voice packs on this device, each a folder in app storage holding its
/// manifest and clips: `<support>/voice_packs/<id>/manifest.json`. The native
/// cue engine plays the clips by path, so they work offline once added.
///
/// A pack arrives as one file (a [VoicePackSource] finds it): the manifest
/// with each clip base64-encoded in its line's `data`. Adding a pack with an
/// id already here replaces it.
class VoicePackStore {
  VoicePackStore({Future<Directory> Function()? directory})
    : _directory = directory ?? _defaultDirectory;

  final Future<Directory> Function() _directory;

  static const _manifest = 'manifest.json';

  /// A clip larger than this is not a short line (and would not fit the
  /// native sound pool, which refuses files of 1 MiB or more).
  static const maxClipBytes = (1 << 20) - 1;

  static Future<Directory> _defaultDirectory() async {
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}/voice_packs');
  }

  /// [linesFor] with the app's own storage, for callers that have no store
  /// of their own (the native cue channel).
  static Future<List<String>> sharedLinesFor(String id) =>
      VoicePackStore().linesFor(id);

  /// Every pack here, by title. A folder whose manifest does not read is
  /// skipped (and left alone).
  Future<List<VoicePack>> all() async {
    final root = await _directory();
    if (!await root.exists()) return const [];
    final packs = <VoicePack>[];
    await for (final entry in root.list()) {
      if (entry is! Directory) continue;
      final pack = await _read(entry);
      if (pack != null) packs.add(pack);
    }
    packs.sort(
      (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
    );
    return packs;
  }

  Future<VoicePack?> find(String id) async {
    if (!VoicePack.idPattern.hasMatch(id)) return null;
    final root = await _directory();
    return _read(Directory('${root.path}/$id'));
  }

  /// The clips of pack [id] that are on disk, as absolute paths in the
  /// pack's order; empty when the pack is not here.
  Future<List<String>> linesFor(String id) async {
    final pack = await find(id);
    if (pack == null) return const [];
    final root = await _directory();
    final paths = <String>[];
    for (final line in pack.lines) {
      final file = File('${root.path}/$id/${line.file}');
      if (await file.exists()) paths.add(file.path);
    }
    return paths;
  }

  /// Adds the pack in [bundle] (the one-file form) and returns it. Throws a
  /// [VoicePackException] when the bytes are not a pack this app can play.
  Future<VoicePack> install(Uint8List bundle) async {
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(bundle));
    } catch (_) {
      throw const VoicePackException('not JSON');
    }
    final pack = VoicePack.tryParse(json);
    if (pack == null || json is! Map) {
      throw const VoicePackException('not a voice pack');
    }
    // Each kept line's clip, from the same line in the bundle.
    final data = <String, Uint8List>{};
    for (final raw in json['lines'] as List) {
      if (raw is! Map || raw['data'] is! String) continue;
      final file = raw['file'];
      if (file is! String || data.containsKey(file)) continue;
      try {
        data[file] = base64.decode(raw['data'] as String);
      } catch (_) {
        // A clip that does not decode leaves its line out below.
      }
    }
    final lines = [
      for (final line in pack.lines)
        if ((data[line.file]?.length ?? 0) case final n
            when n > 0 && n <= maxClipBytes)
          line,
    ];
    if (lines.isEmpty) throw const VoicePackException('no playable lines');
    final kept = VoicePack(
      id: pack.id,
      title: pack.title,
      voice: pack.voice,
      lines: List.unmodifiable(lines),
    );

    // Written beside the pack, then swapped in, so a failed write never
    // leaves half a pack where a whole one was.
    final root = await _directory();
    await root.create(recursive: true);
    final staging = Directory('${root.path}/.${pack.id}.incoming');
    if (await staging.exists()) await staging.delete(recursive: true);
    await staging.create();
    try {
      for (final line in lines) {
        await File(
          '${staging.path}/${line.file}',
        ).writeAsBytes(data[line.file]!, flush: true);
      }
      await File(
        '${staging.path}/$_manifest',
      ).writeAsString(jsonEncode(kept.toJson()), flush: true);
      final target = Directory('${root.path}/${pack.id}');
      if (await target.exists()) await target.delete(recursive: true);
      await staging.rename(target.path);
    } catch (e) {
      if (await staging.exists()) await staging.delete(recursive: true);
      if (e is VoicePackException) rethrow;
      throw VoicePackException('could not be saved: $e');
    }
    return kept;
  }

  /// Removes pack [id] and its clips.
  Future<void> remove(String id) async {
    if (!VoicePack.idPattern.hasMatch(id)) return;
    final root = await _directory();
    final dir = Directory('${root.path}/$id');
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  Future<VoicePack?> _read(Directory dir) async {
    final file = File('${dir.path}/$_manifest');
    try {
      if (!await file.exists()) return null;
      final pack = VoicePack.tryParse(jsonDecode(await file.readAsString()));
      // The folder is the pack's name: a manifest moved under another one is
      // not trusted to say where its clips are.
      final name = dir.path.split(Platform.pathSeparator).last;
      return pack != null && name == pack.id ? pack : null;
    } catch (_) {
      return null;
    }
  }
}
