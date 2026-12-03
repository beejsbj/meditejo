import 'dart:convert';

import 'package:medito/models/soundscape/sound_mix.dart';
import 'package:medito/models/pauses/pause_hold.dart';
import 'package:medito/services/bells/custom_bell_id.dart';

/// Playback preferences are independent of a source's audio metadata.
enum CueKind { practice, talks }

/// The bells each cue can ring, in the order the pickers list them. The value
/// is the stored id: a bundled asset path, kept stable for every existing
/// setting (`session_bell_v2.wav` is the original bell). Which files are
/// samples and not synthesis: `tools/meditejo/cue_samples.json`.
const cueBellSounds = <String, String>{
  'Off': '',
  'Session bell': 'assets/audio/session_bell_v2.wav',
  'Singing bowl, small': 'assets/audio/bell_bowl_small.wav',
  'Singing bowl': 'assets/audio/bell_bowl_medium.wav',
  'Singing bowl, deep': 'assets/audio/bell_bowl_deep.wav',
  'Temple bell': 'assets/audio/bell_temple.wav',
  'Hand bell': 'assets/audio/bell_handbell.wav',
  // A sample since #76; the id is the struck bar's it replaced ("Chime").
  'Wind chimes': 'assets/audio/bell_chime.wav',
  'Tingsha': 'assets/audio/bell_tingsha.wav',
  'Wood block': 'assets/audio/bell_wood_block.wav',
  'Wooden fish': 'assets/audio/bell_wooden_fish.wav',
  'Gong': 'assets/audio/bell_gong.wav',
};

/// The bell a cue rings when nothing else is chosen, and when the bell it
/// had was deleted.
const cueDefaultBell = 'assets/audio/session_bell_v2.wav';
const cuePulseSounds = <String, String>{
  'Off': '',
  'Soft click': 'assets/audio/pulse_click.wav',
  'Heartbeat': 'assets/audio/pulse_heartbeat.wav',
  'Chirp': 'assets/audio/pulse_chirp.wav',
  'Footstep': 'assets/audio/pulse_footstep.wav',
};

/// The pauses autoplay can hold between a course's sessions, in seconds, as
/// the player offers them; anything else stored reads as none.
const cueInterludeSeconds = [0, 5, 10, 30];

/// How loud a voice pack's lines play when nothing else is chosen. The packs
/// are levelled to -19 LUFS, like the guided sessions' speech: at 60% a
/// line's loudest moments sit a few dB under a bell at its default volume,
/// and well over a soundscape.
const cueDefaultSpokenVolume = 0.6;

/// A small versioned JSON value; no generated model or database migration.
class CueSettings {
  const CueSettings({
    this.durationMinutes = 10,
    this.extendMinutes = 0,
    this.endSilenceMinutes = 0,
    this.countdownSeconds = 0,
    this.startSound = cueDefaultBell,
    this.endSound = cueDefaultBell,
    this.intervalSound = cueDefaultBell,
    this.intervalMinutes = 0,
    this.randomWindowMinutes = 0,
    this.intervalHalfway = false,
    this.pulseSound = '',
    this.pulseBpm = 60,
    this.pulseEndBpm = 40,
    this.pulseRampMinutes = 0,
    this.pulseVolume = 0.25,
    this.bellVolume = 0.5,
    this.backgroundEnabled = true,
    this.backgroundSoundId = '',
    this.backgroundVolume = 50,
    this.soundscape = '',
    this.autoplay = false,
    this.interludeSeconds = 0,
    this.hideBeforePractice = false,
    this.spokenPack = '',
    this.spokenVolume = cueDefaultSpokenVolume,
  });

  /// The stored format. Unversioned values are read as version 1; a value
  /// written by a newer app is not guessed at and reads as the defaults.
  static const formatVersion = 1;

  factory CueSettings.defaults(CueKind kind) =>
      CueSettings(backgroundEnabled: kind == CueKind.practice);

  final int durationMinutes, extendMinutes, countdownSeconds;

  /// [extendMinutes] is Extend: a guided session is this much longer, as if
  /// the recording were. Behind the scenes the silence goes into the guide's
  /// own long pauses where it can (Android, once the recording has been read)
  /// and after the recording otherwise; the listener never sees which.
  ///
  /// The Ending bell's own silence: minutes after the recording, before the
  /// bell, apart from Extend (#72). An older app ignores the key.
  final int endSilenceMinutes;

  /// All the silence a guided session adds: Extend and the Ending bell's.
  int get extraMinutes => extendMinutes + endSilenceMinutes;
  final String startSound, endSound, intervalSound;
  final int intervalMinutes, randomWindowMinutes;

  /// The interval bell rings once, at the midpoint of session time, instead
  /// of every [intervalMinutes] (which is kept, so switching back restores
  /// it). An older app ignores the key and reads the interval it stored.
  final bool intervalHalfway;

  /// The interval bell rings at all: halfway, or every N minutes.
  bool get hasIntervalBell =>
      intervalSound.isNotEmpty && (intervalHalfway || intervalMinutes > 0);

  /// Voice (#153): the id of the voice pack whose lines a timer sit plays,
  /// one at each interval, or empty for none. Timer sits only: a recording
  /// already has a voice, so a recording's session ignores it. A pack that
  /// is no longer on the device plays nothing.
  final String spokenPack;

  /// How loud the voice pack's lines play, 0..1.
  final double spokenVolume;

  bool get hasSpoken => spokenPack.isNotEmpty;

  /// The interval comes at all in a timer sit: halfway or every N minutes,
  /// with a bell, a voice or both to fill it. (A recording has only the
  /// bell: [hasIntervalBell].)
  bool get hasTimerInterval =>
      (intervalSound.isNotEmpty || hasSpoken) &&
      (intervalHalfway || intervalMinutes > 0);
  final String pulseSound;
  final double pulseBpm, pulseEndBpm, pulseVolume, bellVolume;
  final int pulseRampMinutes;
  final bool backgroundEnabled;

  /// Whether a course's next session starts by itself when one ends, after
  /// [interludeSeconds]. Set from the player's Autoplay control (it was
  /// Customize's Flow section); kept here, with the scope's cues, so a
  /// course override carries it and the native side holds the interlude.
  final bool autoplay;

  /// Stored under its first name; the switch shows the positive,
  /// [showBeforeSession]. It applies before every recorded session, practice
  /// or talk, not only practice.
  final bool hideBeforePractice;

  /// The Customize footer's "Show before each session".
  bool get showBeforeSession => !hideBeforePractice;
  final String backgroundSoundId;
  final double backgroundVolume;

  /// What the soundscape mixer plays under this scope's sessions, in
  /// [SoundscapeSelection]'s grammar (`mix`, `preset:<id>`, `sound:<id>`,
  /// `none`). Empty: whatever the mixer's own default for the kind says
  /// ("Plays under practice/talks" and its selection). A selection only: the
  /// mixer owns the on/off default and the volume.
  final String soundscape;

  /// [soundscape] as a selection, or null to follow the mixer's default.
  SoundscapeSelection? get soundscapeSelection =>
      soundscape.isEmpty ? null : SoundscapeSelection.parse(soundscape);
  final int interludeSeconds;

  CueSettings copyWith({
    int? durationMinutes,
    int? extendMinutes,
    int? endSilenceMinutes,
    int? countdownSeconds,
    String? startSound,
    String? endSound,
    String? intervalSound,
    int? intervalMinutes,
    int? randomWindowMinutes,
    bool? intervalHalfway,
    String? pulseSound,
    double? pulseBpm,
    double? pulseEndBpm,
    int? pulseRampMinutes,
    double? pulseVolume,
    double? bellVolume,
    bool? backgroundEnabled,
    String? backgroundSoundId,
    double? backgroundVolume,
    String? soundscape,
    bool? autoplay,
    int? interludeSeconds,
    bool? hideBeforePractice,
    String? spokenPack,
    double? spokenVolume,
  }) => CueSettings.fromJson({
    ...toJson(),
    'durationMinutes': durationMinutes ?? this.durationMinutes,
    'extendMinutes': extendMinutes ?? this.extendMinutes,
    'endSilenceMinutes': endSilenceMinutes ?? this.endSilenceMinutes,
    'countdownSeconds': countdownSeconds ?? this.countdownSeconds,
    'startSound': startSound ?? this.startSound,
    'endSound': endSound ?? this.endSound,
    'intervalSound': intervalSound ?? this.intervalSound,
    'intervalMinutes': intervalMinutes ?? this.intervalMinutes,
    'randomWindowMinutes': randomWindowMinutes ?? this.randomWindowMinutes,
    'intervalHalfway': intervalHalfway ?? this.intervalHalfway,
    'pulseSound': pulseSound ?? this.pulseSound,
    'pulseBpm': pulseBpm ?? this.pulseBpm,
    'pulseEndBpm': pulseEndBpm ?? this.pulseEndBpm,
    'pulseRampMinutes': pulseRampMinutes ?? this.pulseRampMinutes,
    'pulseVolume': pulseVolume ?? this.pulseVolume,
    'bellVolume': bellVolume ?? this.bellVolume,
    'backgroundEnabled': backgroundEnabled ?? this.backgroundEnabled,
    'backgroundSoundId': backgroundSoundId ?? this.backgroundSoundId,
    'backgroundVolume': backgroundVolume ?? this.backgroundVolume,
    'soundscape': soundscape ?? this.soundscape,
    'autoplay': autoplay ?? this.autoplay,
    'interludeSeconds': interludeSeconds ?? this.interludeSeconds,
    'hideBeforePractice': hideBeforePractice ?? this.hideBeforePractice,
    'spokenPack': spokenPack ?? this.spokenPack,
    'spokenVolume': spokenVolume ?? this.spokenVolume,
  });

  Map<String, Object?> toJson() => {
    'version': formatVersion,
    'durationMinutes': durationMinutes,
    'extendMinutes': extendMinutes,
    'endSilenceMinutes': endSilenceMinutes,
    'countdownSeconds': countdownSeconds,
    'startSound': startSound,
    'endSound': endSound,
    'intervalSound': intervalSound,
    'intervalMinutes': intervalMinutes,
    'randomWindowMinutes': randomWindowMinutes,
    'intervalHalfway': intervalHalfway,
    'pulseSound': pulseSound,
    'pulseBpm': pulseBpm,
    'pulseEndBpm': pulseEndBpm,
    'pulseRampMinutes': pulseRampMinutes,
    'pulseVolume': pulseVolume,
    'bellVolume': bellVolume,
    'backgroundEnabled': backgroundEnabled,
    'backgroundSoundId': backgroundSoundId,
    'backgroundVolume': backgroundVolume,
    'soundscape': soundscape,
    'autoplay': autoplay,
    'interludeSeconds': interludeSeconds,
    'hideBeforePractice': hideBeforePractice,
    'spokenPack': spokenPack,
    'spokenVolume': spokenVolume,
  };

  factory CueSettings.fromJson(
    Map<String, Object?> json, {
    CueKind kind = CueKind.practice,
  }) {
    final defaults = CueSettings.defaults(kind);
    int integer(String key, int fallback, int min, int max) {
      final value = json[key];
      return (value is num && value.isFinite ? value.toInt() : fallback).clamp(
        min,
        max,
      );
    }

    double number(String key, double fallback, double min, double max) {
      final value = json[key] is num ? (json[key] as num).toDouble() : fallback;
      return value.isFinite ? value.clamp(min, max) : fallback;
    }

    bool flag(String key, bool fallback) =>
        json[key] is bool ? json[key] as bool : fallback;
    // A bell is one that ships or one the user made. A made bell that has
    // since been deleted still reads as itself: whatever plays it (the native
    // resolver, the picker) answers with the default bell, so a missing file
    // never changes what is stored.
    String sound(
      String key,
      String fallback,
      Map<String, String> allowed, {
      bool custom = false,
    }) {
      final value = json[key];
      if (value is! String) return fallback;
      return allowed.containsValue(value) || (custom && isCustomBellId(value))
          ? value
          : fallback;
    }

    // Anything but a selection in the mixer's grammar (a damaged value, or a
    // kind a newer version added) follows the kind's default.
    String soundscape() {
      final value = json['soundscape'];
      if (value is! String || value.trim().isEmpty) return '';
      return SoundscapeSelection.tryParse(value)?.encode() ?? '';
    }

    // The 2026-10-28 test builds of #49 stored the silence after the recording
    // as extendMinutes and the rest in the pauses as pauseMinutes: Extend is
    // now what was in the pauses, and the Ending bell keeps the silence after.
    final testBuild =
        json.containsKey('pauseMinutes') &&
        !json.containsKey('endSilenceMinutes');
    final extend = testBuild
        ? integer('pauseMinutes', 0, 0, 60)
        : integer('extendMinutes', 0, 0, 60);
    final endSilence = testBuild
        ? integer('extendMinutes', 0, 0, 60)
        : integer('endSilenceMinutes', 0, 0, 60);
    final countdown = integer('countdownSeconds', 0, 0, 10);
    final interlude = integer('interludeSeconds', 0, 0, 30);
    return CueSettings(
      durationMinutes: integer('durationMinutes', 10, 1, 299),
      extendMinutes: extend,
      endSilenceMinutes: endSilence,
      countdownSeconds: [0, 5, 10].contains(countdown) ? countdown : 0,
      startSound: sound(
        'startSound',
        defaults.startSound,
        cueBellSounds,
        custom: true,
      ),
      endSound: sound(
        'endSound',
        defaults.endSound,
        cueBellSounds,
        custom: true,
      ),
      intervalSound: sound(
        'intervalSound',
        defaults.intervalSound,
        cueBellSounds,
        custom: true,
      ),
      intervalMinutes: integer('intervalMinutes', 0, 0, 60),
      randomWindowMinutes: integer('randomWindowMinutes', 0, 0, 60),
      intervalHalfway: flag('intervalHalfway', false),
      pulseSound: sound('pulseSound', '', cuePulseSounds),
      pulseBpm: number('pulseBpm', 60, 20, 120),
      pulseEndBpm: number('pulseEndBpm', 40, 20, 120),
      pulseRampMinutes: integer('pulseRampMinutes', 0, 0, 60),
      pulseVolume: number('pulseVolume', 0.25, 0, 1),
      bellVolume: number('bellVolume', 0.5, 0, 1),
      backgroundEnabled: flag('backgroundEnabled', defaults.backgroundEnabled),
      backgroundSoundId: json['backgroundSoundId'] is String
          ? json['backgroundSoundId'] as String
          : '',
      backgroundVolume: number('backgroundVolume', 50, 0, 100),
      soundscape: soundscape(),
      autoplay: flag('autoplay', false),
      interludeSeconds: cueInterludeSeconds.contains(interlude) ? interlude : 0,
      hideBeforePractice: flag('hideBeforePractice', false),
      // A pack's id names its folder; anything else is no pack.
      spokenPack:
          json['spokenPack'] is String &&
              _spokenPackId.hasMatch(json['spokenPack'] as String)
          ? json['spokenPack'] as String
          : '',
      spokenVolume: number('spokenVolume', cueDefaultSpokenVolume, 0, 1),
    );
  }

  static final _spokenPackId = RegExp(r'^[a-z0-9][a-z0-9-]{0,63}$');

  static CueSettings decode(String? value, CueKind kind) {
    try {
      final decoded = value == null ? null : jsonDecode(value);
      if (decoded is! Map<String, dynamic>) return CueSettings.defaults(kind);
      final version = decoded['version'];
      if (version is num && version > formatVersion) {
        return CueSettings.defaults(kind);
      }
      return CueSettings.fromJson(decoded, kind: kind);
    } catch (_) {
      // Whatever is stored, a bad value never stops a session from starting.
      return CueSettings.defaults(kind);
    }
  }

  Duration sessionDuration(Duration audioDuration, {required bool isTimer}) =>
      isTimer
      ? Duration(minutes: durationMinutes)
      : audioDuration + Duration(minutes: extraMinutes);

  DateTime finishesAt(
    DateTime now,
    Duration remainingAudio, {
    required bool isTimer,
    double speed = 1,
  }) => now
      .add(Duration(seconds: countdownSeconds))
      .add(
        isTimer
            ? Duration(minutes: durationMinutes)
            : Duration(
                    microseconds: (remainingAudio.inMicroseconds / speed)
                        .round(),
                  ) +
                  Duration(minutes: extraMinutes),
      );

  /// The engines know one extension: all of [extraMinutes]. [holds] are the
  /// silences to take inside the recording, drawn from Extend alone (see
  /// `distributeExtension`); whatever they leave is held after it.
  Map<String, Object?> nativeConfiguration({
    required int durationMs,
    required bool isTimer,
    int randomSeed = 1,
    List<PauseHold> holds = const [],
  }) => {
    ...toJson(),
    'durationMs': durationMs,
    'isTimer': isTimer,
    'randomSeed': randomSeed,
    'extendMinutes': isTimer ? 0 : extraMinutes,
    'holds': isTimer || extendMinutes <= 0
        ? const <Map<String, Object?>>[]
        : [for (final h in holds) h.toJson()],
    'startSound': startSound.isEmpty ? null : startSound,
    'endSound': endSound.isEmpty ? null : endSound,
    'intervalSound': intervalSound.isEmpty ? null : intervalSound,
    'pulseSound': pulseSound.isEmpty ? null : pulseSound,
    // The lines themselves (files, in this sit's order) are added by
    // NativeCueController; a recording has none.
    'spokenPack': isTimer && hasSpoken ? spokenPack : null,
  };
}

class CueScope {
  const CueScope(this.kind, {this.courseId});
  final CueKind kind;
  final String? courseId;
  @override
  bool operator ==(Object other) =>
      other is CueScope && kind == other.kind && courseId == other.courseId;
  @override
  int get hashCode => Object.hash(kind, courseId);
}
