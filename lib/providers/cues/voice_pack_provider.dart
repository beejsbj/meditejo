import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/services/voice_packs/voice_pack.dart';
import 'package:medito/services/voice_packs/voice_pack_source.dart';
import 'package:medito/services/voice_packs/voice_pack_store.dart';

final voicePackStoreProvider = Provider<VoicePackStore>(
  (ref) => VoicePackStore(),
);

/// Where Add finds a pack. Swap this for a download once packs are hosted
/// (see [VoicePackSource]).
final voicePackSourceProvider = Provider<VoicePackSource>(
  (ref) => const FileVoicePackSource(),
);

/// The voice packs on this device, by title.
final voicePacksProvider =
    AsyncNotifierProvider<VoicePacksNotifier, List<VoicePack>>(
      VoicePacksNotifier.new,
    );

class VoicePacksNotifier extends AsyncNotifier<List<VoicePack>> {
  VoicePackStore get _store => ref.read(voicePackStoreProvider);

  @override
  Future<List<VoicePack>> build() => ref.watch(voicePackStoreProvider).all();

  /// Asks the source for a pack and adds it. Null when the user backed out;
  /// throws a [VoicePackException] when what came is not a pack.
  Future<VoicePack?> add() async {
    final bytes = await ref.read(voicePackSourceProvider).pick();
    if (bytes == null) return null;
    final pack = await _store.install(bytes);
    state = AsyncData(await _store.all());
    return pack;
  }
}
