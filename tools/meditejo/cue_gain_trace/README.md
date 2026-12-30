# Does another sound change level on each cue?

Issue [#211](https://github.com/beejsbj/meditejo/issues/211) mentions a heartbeat and “belt”. Treat bell as a separate candidate until the second sound is identified. No device result is claimed here.

## Reproduce offline

Run from the repository root with JDK 21, kotlinc 2.2.21, Python 3 and the project's usual Flutter test setup.

```sh
bash tools/meditejo/cue_gain_trace/run.sh
python3 -I -m unittest discover -s tools/meditejo/cue_gain_trace
python3 -I tools/meditejo/cue_gain_trace/output_probe.py
flutter test test/views/cues/cue_gain_trace_test.dart
```

**Android session.** The JVM test runs the real cue engine, bank and timing code. It extracts the service's focus and background-gain methods into a minimal host. The player, clock, audio manager and SoundPool are fakes. A single granted request is part of the setup. For the steady control, heartbeat only, bell only, both and reduced runs, no further focus request occurred in the exercised paths. The primary player stayed at 1.0 and the legacy background player at 0.5. The bank received equal left and right gains of 0.25 for pulse and 0.5 for bell, then 0.125 and 0.25 when reduced. An explicitly injected focus loss that allows ducking changed primary gain to 0.2, and gain recovery returned it to 1.0. A separate end-fade control also changed background gain. Those injections test the probes.

**Preview.** The widget test records volume and playback calls on separate fake just_audio players. Pulse seeks on each beat. SessionBellPreview.newPlayer disables audio session activation on Android for these previews. Neither the widget test nor the Kotlin host observes Android system focus, a real SoundPool, the SoLoud master output or another app.

**Output.** The Python test measures the 700 Hz component of a steady signal separately from synthetic 100 Hz and 1200 Hz bursts. The linear sum leaves it unchanged at both cue levels. A deliberately imposed shared peak ceiling of 0.35 per 20 ms block changes the component by −1.70 dB and −5.94 dB, respectively. Halving the bursts reduces the changes to 0 and −2.12 dB. This demonstrates one possible mechanism. The ceiling and bursts are illustrative. They do not model a measured phone or actual samples.

## Minimal phone comparison

Start quietly at a fixed media volume. Keep the route fixed. Turn off Swell, motion, sleep fades, extra bells and voice. Avoid countdown and the final fade. Use a steady noise layer in the app. If a steady test file helps, create one locally with `python3 -I tools/meditejo/cue_gain_trace/output_probe.py --reference steady.wav`. It contains 30 seconds of a single test tone. No microphone or personal recordings are needed.

| Step | Sound under test | Listen for |
|---|---|---|
| 1 | Steady layer alone for 10 seconds | Any fluctuation before cues |
| 2 | Rhythm preview at 60 BPM, then one bell preview separately | A change on each hit versus a single change on opening the preview |
| 3 | Android session with heartbeat only, then a separate session with an interval bell only | Which cue reproduces it and whether the layer recovers between hits |
| 4 | Repeat only a failing case with that cue at half level | Keep the media and background levels unchanged |
| 5 | Play the steady file from another app, repeat the failing cue if concurrent playback is possible | Record a one-time pause or focus loss separately from a recurring change |
| 6 | Repeat the failing case on headphones or with optional output processing off | Change one variable at a time and restore the setting |

Record the cue name, preview or session, route, levels, whether the affected audio was inside the app, outside or both, and whether each dip coincided with a hit. If another app pauses at the start, mark the concurrent comparison unavailable. Compare device focus events and player, mixer master and stream gains at matching times in a local diagnostic build before changing gain or focus policy. Where levels stay fixed, isolate output processing, masking and mix headroom. Keep raw device logs private.
