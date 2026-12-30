import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/providers/player/ios_audio_handler.dart';
import 'package:medito/providers/player/player_provider.dart';
import 'package:medito/providers/player/sleep_timer_provider.dart';
import 'package:mocktail/mocktail.dart';

class _Handler extends Mock implements IosAudioHandler {}

void main() {
  for (final playing in [false, true]) {
    testWidgets(
      'Dart sleep expiry only pauses active playback (playing: $playing)',
      (tester) async {
        final handler = _Handler();
        iosAudioHandler = handler;
        when(() => handler.playing).thenReturn(playing);
        when(() => handler.pause()).thenAnswer((_) async {});
        when(() => handler.play()).thenAnswer((_) async {});
        final container = ProviderContainer();
        addTearDown(container.dispose);

        await container.read(sleepTimerProvider.notifier).setMinutes(5);
        await tester.pump(const Duration(minutes: 5));

        expect(container.read(sleepTimerProvider).isSet, isFalse);
        verifyNever(() => handler.play());
        if (playing) {
          verify(() => handler.pause()).called(1);
        } else {
          verifyNever(() => handler.pause());
        }
      },
      skip: Platform.isAndroid,
    );
  }
}
