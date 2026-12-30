import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:medito/services/audio/session_bell_preview.dart';
import 'package:medito/views/cues/pulse_preview.dart';
import 'package:mocktail/mocktail.dart';

class _Preview extends Mock implements AudioPlayer {}

void main() {
  const beat = 'assets/audio/pulse_heartbeat.wav';
  const bell = 'assets/audio/session_bell_v2.wav';

  testWidgets('pulse and bell previews change only their own player levels', (
    tester,
  ) async {
    final pulsePlayer = _Preview();
    final bellPlayer = _Preview();
    for (final player in [pulsePlayer, bellPlayer]) {
      when(() => player.setAsset(any())).thenAnswer((_) async => null);
      when(() => player.setVolume(any())).thenAnswer((_) async {});
      when(() => player.play()).thenAnswer((_) async {});
      when(() => player.stop()).thenAnswer((_) async {});
      when(() => player.dispose()).thenAnswer((_) async {});
    }
    when(() => pulsePlayer.playing).thenReturn(false);
    when(() => pulsePlayer.seek(Duration.zero)).thenAnswer((_) async {});
    final pulse = PulsePreview(newPlayer: () => pulsePlayer);
    final preview = SessionBellPreview(player: bellPlayer);
    addTearDown(pulse.dispose);
    addTearDown(preview.dispose);

    await pulse.set(asset: beat, bpm: 60, volume: .25);
    await tester.pump(const Duration(seconds: 2));
    verify(() => pulsePlayer.seek(Duration.zero)).called(3);
    verify(() => pulsePlayer.setVolume(.25)).called(1);
    verifyNever(() => bellPlayer.setVolume(any()));
    await pulse.set(asset: beat, bpm: 60, volume: .125);
    await tester.pump(const Duration(seconds: 1));
    verify(() => pulsePlayer.setVolume(.125)).called(1);
    await pulse.stop();

    await preview.play(.5, asset: bell);
    await preview.play(.25, asset: bell);
    verify(() => bellPlayer.setAsset(bell)).called(2);
    verify(() => bellPlayer.play()).called(2);
    verify(() => bellPlayer.setVolume(.5)).called(1);
    verify(() => bellPlayer.setVolume(.25)).called(1);
    verifyNever(() => pulsePlayer.setVolume(any()));
  });
}
