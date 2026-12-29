import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:medito/views/cues/pulse_preview.dart';
import 'package:mocktail/mocktail.dart';

class _Player extends Mock implements AudioPlayer {}

void main() {
  const asset = 'assets/audio/pulse_click.wav';
  late _Player player;
  late PulsePreview preview;

  setUp(() {
    player = _Player();
    when(() => player.setAsset(asset)).thenAnswer((_) async => null);
    when(() => player.setVolume(.25)).thenAnswer((_) async {});
    when(() => player.seek(Duration.zero)).thenAnswer((_) async {});
    when(() => player.playing).thenReturn(false);
    when(() => player.play()).thenAnswer((_) async {});
    when(() => player.stop()).thenAnswer((_) async {});
    when(() => player.dispose()).thenAnswer((_) async {});
    preview = PulsePreview(newPlayer: () => player);
    addTearDown(preview.dispose);
  });

  Future<void> start() => preview.set(asset: asset, bpm: 60, volume: .25);

  testWidgets('a pending beat cannot play after stop', (tester) async {
    final seek = Completer<void>();
    when(() => player.seek(Duration.zero)).thenAnswer((_) => seek.future);
    await start();
    await preview.stop();
    seek.complete();
    await tester.pump(const Duration(seconds: 3));
    verify(() => player.seek(Duration.zero)).called(1);
    verifyNever(() => player.play());
  });

  testWidgets('restoring a quiet level supersedes a pending loud change', (
    tester,
  ) async {
    final loud = Completer<void>();
    when(() => player.setVolume(.8)).thenAnswer((_) => loud.future);
    await start();
    final pending = preview.set(asset: asset, bpm: 60, volume: .8);
    await start();
    verify(() => player.setVolume(.25)).called(2);
    loud.complete();
    await pending;
    await preview.stop();
    await start();
    verify(() => player.setVolume(.25)).called(1);
    await preview.stop();
  });

  testWidgets('switching back reloads the original sound during a load', (
    tester,
  ) async {
    final other = Completer<Duration?>();
    when(() => player.setAsset('other')).thenAnswer((_) => other.future);
    await start();
    final pending = preview.set(asset: 'other', bpm: 60, volume: .25);
    await start();
    other.complete(null);
    await pending;
    verify(() => player.setAsset(asset)).called(2);
    await preview.stop();
  });

  testWidgets('a late asset load cannot skip reloading on resume', (
    tester,
  ) async {
    final loaded = Completer<Duration?>();
    when(() => player.setAsset(asset)).thenAnswer((_) => loaded.future);
    final pending = start();
    await preview.stop();
    loaded.complete(null);
    await pending;
    verifyNever(() => player.play());

    await start();
    await tester.pump();
    verify(() => player.setAsset(asset)).called(2);
    verify(() => player.play()).called(1);
    await preview.stop();
  });
}
