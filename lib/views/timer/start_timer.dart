import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/models/cues/cue_settings.dart';
import 'package:medito/models/presets/preset.dart';
import 'package:medito/providers/presets/preset_providers.dart';
import 'package:medito/models/soundscape/sound_mix.dart';
import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/providers/cues/cue_settings_provider.dart';
import 'package:medito/providers/player/player_provider.dart';
import 'package:medito/providers/timer/timer_settings_provider.dart';
import 'package:medito/services/audio/timer_audio_file.dart';
import 'package:medito/utils/logger.dart';
import 'package:medito/views/player/player_view.dart';

/// The timer's cue scope: kind-wide Practice settings.
const timerCueScope = CueScope(CueKind.practice);

/// The timer's length now: its countdown in minutes, or (open-ended, ∞ on
/// its dial) the stopwatch's.
Duration _timerDuration(ProviderContainer container) =>
    container.read(timerSettingsProvider).mode == TimerMode.stopwatch
    ? kStopwatchMaxDuration
    : Duration(
        minutes: container
            .read(cueSettingsProvider(timerCueScope))
            .durationMinutes,
      );

var _starting = false;

/// Starts a timer session as the Timer is set (its length or ∞, its cues)
/// and opens the player. [soundscape] plays under this session only; the
/// user's saved choices are left as they are. Returns false if the silent
/// timer file could not be prepared (the user is told).
Future<bool> startTimerSession(
  BuildContext context, {
  SoundscapeSelection? soundscape,
}) async {
  // One start at a time, whichever screen asked: a double tap on a Home tile
  // must not push two players.
  if (_starting) return false;
  _starting = true;
  try {
    return await _startTimerSession(context, soundscape);
  } finally {
    _starting = false;
  }
}

Future<bool> _startTimerSession(
  BuildContext context,
  SoundscapeSelection? soundscape,
) async {
  final l10n = AppLocalizations.of(context)!;
  final container = ProviderScope.containerOf(context, listen: false);
  final expected = container.read(playerProvider.notifier).preparation;
  final mode = container.read(timerSettingsProvider).mode;
  final duration = _timerDuration(container);
  unawaited(HapticFeedback.mediumImpact());
  try {
    final path = await TimerAudioFile.prepare(duration);
    if (!context.mounted) return false;
    final route = PlayerView.prepareRoute(
      ModalRoute.of(context),
      container.read(playerProvider.notifier),
      timerPlaybackRequest(
        mode: mode,
        duration: duration,
        filePath: path,
        title: l10n.timerTitle,
        soundscape: soundscape?.encode(),
      ),
      expected: expected,
    );
    if (route == null) return false;
    unawaited(Navigator.push(context, route));
    return true;
  } catch (e, st) {
    AppLogger.e('TIMER', 'Failed to start timer', e, st);
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.unableToLoadAudio)));
    }
    return false;
  }
}

/// Starts the sit [preset] holds: sets the Timer as the preset says (its
/// slots, as picking it in the Timer's Customize does) and starts it. With
/// a Length it runs that long, or open-ended; without one, as long as the
/// Timer is set.
Future<bool> startPresetSession(BuildContext context, Preset preset) async {
  if (_starting) return false;
  await applyPreset(
    ProviderScope.containerOf(context, listen: false),
    const PresetContext.timer(),
    preset,
  );
  if (!context.mounted) return false;
  return startTimerSession(context);
}
