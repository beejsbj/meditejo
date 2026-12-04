import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

/// Where a voice pack comes from: the one-file form
/// (`<id>.meditejo-voice.json`) as bytes, for [VoicePackStore.install].
///
/// shortcut: packs come only from a file the user picks (sent to the phone
/// by hand), because where packs are hosted is undecided (#163) and their
/// wording wants a pass before anything is public. Once they have a home,
/// add a source that downloads the same file and swap it in at
/// `voicePackSourceProvider`; the store and the player need no change.
abstract interface class VoicePackSource {
  /// The pack's bytes, or null when the user backed out.
  Future<Uint8List?> pick();
}

/// Picks a pack file with the system picker.
class FileVoicePackSource implements VoicePackSource {
  const FileVoicePackSource();

  /// A pack is a few MB; anything this big is not one.
  static const maxBytes = 64 << 20;

  @override
  Future<Uint8List?> pick() async {
    // Any type: Android's pickers do not all know a .json file as JSON.
    final result = await FilePicker.pickFiles(type: FileType.any);
    if (result == null || result.files.isEmpty) return null;
    final file = result.files.first;
    if (file.size > maxBytes) return Uint8List(0);
    if (file.bytes != null) return file.bytes;
    final path = file.path;
    return path == null ? null : File(path).readAsBytes();
  }
}
