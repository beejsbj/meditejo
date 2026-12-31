import 'package:flutter/services.dart';
import 'package:medito/models/cues/cue_settings.dart';
import 'package:medito/models/pauses/pause_hold.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/services/audio/cue_schedule.dart';
import 'package:medito/services/bells/custom_bell_store.dart';
import 'package:medito/services/voice_packs/voice_pack_store.dart';
import 'package:medito/utils/pending_end_screen.dart';

/// Native clocks and preloaded audio own cue execution while Flutter sleeps.
/// This channel configures them; no Dart timer drives Android cue playback.
class NativeCueController {
  static const channel = MethodChannel('meditejo/cues');

  /// Where a bell the user made lives, by id. The native engine plays a path,
  /// not an id, so the id is swapped for the file's path on the way over.
  static Future<String?> Function(String id) bellFile =
      CustomBellStore.sharedFileFor;

  /// A voice pack's clips by pack id, as paths in the pack's order (#153).
  static Future<List<String>> Function(String id) spokenFiles =
      VoicePackStore.sharedLinesFor;

  /// Each configure shuffles the pack's lines afresh, so sits differ. A
  /// reshuffle mid-sit (a Customize edit) repeats nothing: the native engine
  /// skips the lines it has already played.
  static int Function() spokenSeed = () =>
      DateTime.now().microsecondsSinceEpoch;

  // Configurations go to the native engine in the order they were asked for,
  // even when one waits on a bell's file and a later one does not.
  static Future<void> _last = Future.value();

  static Future<void> configure(
    CueSettings settings,
    PlaybackRequest request, {
    bool update = false,
    List<PauseHold> holds = const [],
  }) {
    final turn = _last
        .catchError((Object _) {})
        .then(
          (_) => _configure(settings, request, update: update, holds: holds),
        );
    _last = turn;
    return turn;
  }

  static Future<void> _configure(
    CueSettings settings,
    PlaybackRequest request, {
    required bool update,
    required List<PauseHold> holds,
  }) async {
    final config = settings.nativeConfiguration(
      durationMs: request.duration,
      isTimer: request.isTimer,
      holds: holds,
    );
    final endScreenId = update ? null : PendingEndScreen.sessionIdFor(request);
    for (final key in const ['startSound', 'intervalSound', 'endSound']) {
      final sound = config[key];
      if (sound is String) config[key] = await nativeBellSound(sound, bellFile);
    }
    // Only a timer sit gets a pack (nativeConfiguration says so); a pack no
    // longer on the device speaks no line, and the bells ring as ever.
    final pack = config['spokenPack'];
    if (pack is String) {
      var files = const <String>[];
      try {
        files = await spokenFiles(pack);
      } catch (_) {
        // As if the pack were gone.
      }
      config['spokenLines'] = CueSchedule.spokenOrder(files, spokenSeed());
    }
    await channel.invokeMethod<void>('configure', {
      ...config,
      'trackId': request.trackId,
      'fileId': request.fileId,
      'endScreenId': ?endScreenId,
      'startPositionMs': request.startPositionMs,
      'update': update,
    });
  }

  /// Install once per Android engine. The original playback callback may go
  /// to an old engine. Always verify the persisted ID after this signal.
  static void listenForTerminalChanges() {
    channel.setMethodCallHandler((call) async {
      if (call.method == 'terminalChanged') {
        PendingEndScreen.completions.value++;
      }
    });
    PendingEndScreen.readTerminal = terminalTime;
  }

  /// A true Android session end survives service teardown even when the
  /// Flutter engine was asleep. Reads never replay a stats receipt.
  static Future<int?> terminalTime(String sessionId) =>
      channel.invokeMethod<int>('terminalTime', sessionId);

  /// Waits out the autoplay interlude. With autoplay configured it began at
  /// the session end, natively, so only the rest of it is waited for.
  static Future<void> holdInterlude(int seconds) =>
      channel.invokeMethod<void>('holdInterlude', {'seconds': seconds});

  /// No autoplay after all: the native side stops holding the interlude it
  /// began at the session end, once the end bell has rung out.
  static Future<void> endInterlude() =>
      channel.invokeMethod<void>('endInterlude');

  static Future<void> skipCountdown() =>
      channel.invokeMethod<void>('skipCountdown');

  static Future<Map<Object?, Object?>> state() async =>
      await channel.invokeMapMethod<Object?, Object?>('state') ?? const {};

  static Future<int> countdownRemainingMs() async =>
      await channel.invokeMethod<int>('countdownRemainingMs') ?? 0;
  static Future<void> stop() => channel.invokeMethod<void>('stop');

  /// Pauses the session in [after], fading the voice out over its last 10 s,
  /// on the audio service's own clock (it keeps time with the screen off).
  static Future<void> sleep(Duration after) =>
      channel.invokeMethod<void>('sleep', {'ms': after.inMilliseconds});

  static Future<void> cancelSleep() =>
      channel.invokeMethod<void>('cancelSleep');
}
