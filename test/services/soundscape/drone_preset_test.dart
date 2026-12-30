import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/models/presets/preset.dart';
import 'package:medito/models/soundscape/sound_mix.dart';
import 'package:medito/models/soundscape/synth.dart';
import 'package:medito/services/soundscape/soundscape_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'a saved single drone can become a chord and return unchanged',
    () async {
      // 100 Hz is a stored note outside the nine editor chips.
      const old = {
        'id': 'user-1',
        'name': 'Evening',
        'layers': [
          {'soundId': 'stream', 'volume': 0.3},
          {
            'soundId': kSynthDroneId,
            'volume': 0.4,
            'animate': true,
            'params': {'rootHz': 100.0, 'timbre': 'bright', 'movement': 0.73},
          },
        ],
      };
      final legacy = jsonEncode([old]);
      SharedPreferences.setMockInitialValues({
        SoundscapeStore.legacyPresetsKey: legacy,
      });
      final prefs = await SharedPreferences.getInstance();
      final store = SoundscapeStore(prefs);
      final original = store.readPresets().single;
      expect(original.toJson(), old);

      var saved = original;
      for (final roots in const <List<double>>[
        [100, 110],
        [73.42, 100, 110],
        [73.42, 100, 110, 164.81, 220],
        [100],
      ]) {
        final drone = saved.mix.layer(kSynthDroneId)!;
        final params = DroneParams.fromJson(
          drone.params,
        ).copyWith(rootsHz: roots);
        final mix = saved.mix.put(drone.copyWith(params: params.toJson()));
        final slots = saved.slots.withSlots(PresetSlots(sound: mix));
        store.writePresets([saved.copyWith(slots: slots)]);
        saved = SoundscapeStore(prefs).readPresets().single;

        expect(saved.mix, mix);
        expect(saved.mix.layers, hasLength(2));
        expect(saved.mix.layers.first, original.mix.layers.first);
        final restored = saved.mix.layer(kSynthDroneId)!;
        expect(restored.volume, 0.4);
        expect(restored.animate, isTrue);
        expect(restored.params, {
          'rootHz': roots.first,
          if (roots.length > 1) 'rootsHz': roots,
          'timbre': 'bright',
          'movement': 0.73,
        });
        final selection = SoundscapeSelection.layers(saved.mix).encode();
        final session = SoundscapeSelection.parse(selection).mix!;
        expect(session, mix);
        final partials = DroneParams.fromJson(
          session.layer(kSynthDroneId)!.params,
        ).partials();
        expect(partials, params.partials());
        expect(partials.map((partial) => partial.hz), contains(100.0));
      }
      expect(saved, original);
      expect(saved.toJson(), old);
      expect(prefs.getString(SoundscapeStore.legacyPresetsKey), legacy);
    },
  );
}
