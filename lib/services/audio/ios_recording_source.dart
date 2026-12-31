import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:just_audio_platform_interface/method_channel_just_audio.dart';

/// Tag only the voice. A fresh source has a fresh ID even for the same URL.
class IosRecordingSource {
  String? id;
}

/// just_audio keeps the ID private on AudioSource. Its platform interface
/// supplies both the tag and ID at load, before the tag is stripped for iOS.
class IosRecordingPlatform extends MethodChannelJustAudio {
  static void register() {
    JustAudioPlatform.instance = IosRecordingPlatform();
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final player = await super.init(request);
    return _RecordingPlayer(player.id);
  }
}

class _RecordingPlayer extends MethodChannelAudioPlayer {
  _RecordingPlayer(super.id);

  @override
  Future<LoadResponse> load(LoadRequest request) {
    if (request.audioSourceMessage case ConcatenatingAudioSourceMessage(
      children: [
        IndexedAudioSourceMessage(:final id, tag: IosRecordingSource tag),
      ],
    )) {
      tag.id = id;
    }
    return super.load(request);
  }
}
