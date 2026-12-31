import 'package:flutter/services.dart';
import 'package:medito/models/cues/cue_settings.dart';
import 'package:medito/models/pauses/pause_hold.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/services/audio/cue_schedule.dart';
import 'package:medito/services/bells/custom_bell_store.dart';
import 'package:medito/services/voice_packs/voice_pack_store.dart';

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
  static int _session = 0;

  static void _retireSession() {
    _session++;
    _last = Future.value();
  }

  static Future<void> configure(
    CueSettings settings,
    PlaybackRequest request, {
    bool update = false,
    List<PauseHold> holds = const [],
    Future<void>? cancelled,
    bool Function()? canDispatch,
    void Function()? onApplied,
  }) {
    // Live edits on an abandoned session can still be resolving a file.
    // Keep ordering within a session, never across Android start attempts.
    if (cancelled != null && !update) _retireSession();
    final session = _session;
    var stale = false;
    final turn = _last.catchError((Object _) {}).then((_) {
      if (stale || session != _session) return Future<void>.value();
      return _configure(
        settings,
        request,
        update: update,
        holds: holds,
        stale: () =>
            stale || session != _session || canDispatch?.call() == false,
        onApplied: onApplied,
      );
    });
    // A lost platform reply must not block the next startup indefinitely.
    // A lookup still in progress must not dispatch after cancellation.
    _last = cancelled == null
        ? turn
        : Future.any<void>([
            turn,
            cancelled.then<void>((_) {
              stale = true;
            }),
          ]);
    return _last;
  }

  static Future<void> _configure(
    CueSettings settings,
    PlaybackRequest request, {
    required bool update,
    required List<PauseHold> holds,
    required bool Function() stale,
    required void Function()? onApplied,
  }) async {
    final config = settings.nativeConfiguration(
      durationMs: request.duration,
      isTimer: request.isTimer,
      holds: holds,
    );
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
    if (stale()) return;
    await channel.invokeMethod<void>('configure', {
      ...config,
      'trackId': request.trackId,
      'fileId': request.fileId,
      'startPositionMs': request.startPositionMs,
      'update': update,
    });
    if (!stale()) onApplied?.call();
  }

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
  static Future<void> stop() {
    _retireSession();
    return channel.invokeMethod<void>('stop');
  }

  /// On Android the service owns both the cues and the playback queue.
  static Future<({int positionMs, int durationMs})?> stopPlayback(
    PlaybackRequest? request,
  ) async {
    _retireSession();
    final sample = await channel.invokeMapMethod<String, Object?>('stop');
    if (sample == null) return null;
    if (sample['trackId'] != request?.trackId ||
        sample['fileId'] != request?.fileId) {
      throw StateError('Unexpected recording at Stop');
    }
    return (
      positionMs: sample['positionMs'] as int,
      durationMs: sample['durationMs'] as int,
    );
  }

  static Future<void> abortStart() {
    _retireSession();
    return channel.invokeMethod<void>('abortStart');
  }

  /// Pauses the session in [after], fading the voice out over its last 10 s,
  /// on the audio service's own clock (it keeps time with the screen off).
  static Future<void> sleep(Duration after) =>
      channel.invokeMethod<void>('sleep', {'ms': after.inMilliseconds});

  static Future<void> cancelSleep() =>
      channel.invokeMethod<void>('cancelSleep');
}
