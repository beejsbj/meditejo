import 'dart:math' as math;

import 'package:medito/models/cues/cue_settings.dart';

/// [spoken] is a voice pack's line at an interval (#153), timer sits only.
enum CueType { start, interval, pulse, end, spoken }

class ScheduledCue {
  const ScheduledCue(this.at, this.type, this.sound, this.volume);
  final Duration at;
  final CueType type;
  final String sound;
  final double volume;
}

/// Pure deadline maths shared by guided audio and silent timer sessions.
/// All offsets include the optional countdown. Native execution owns clocks.
class CueSchedule {
  CueSchedule(
    this.settings, {
    required this.audioDuration,
    this.isTimer = false,
    this.seed = 1,
    this.spokenLines = const [],
  });
  final CueSettings settings;
  final Duration audioDuration;
  final bool isTimer;
  final int seed;

  /// The voice pack's lines in the order this sit plays them (see
  /// [spokenOrder]); each is spoken at most once. Ignored unless a timer
  /// sit has a pack chosen.
  final List<String> spokenLines;

  /// A line comes this long after its interval bell, as the bell fades; with
  /// the bell off, at the interval itself. Native: `CueMath.SPOKEN_LEAD_MS`.
  static const spokenLead = Duration(seconds: 4);

  /// No line starts this close to the end: the last minute is quiet.
  /// Native: `CueMath.SPOKEN_QUIET_END_MS`.
  static const spokenQuietBeforeEnd = Duration(seconds: 60);

  bool get _speaks => isTimer && settings.hasSpoken && spokenLines.isNotEmpty;

  /// The interval comes at all: a bell to ring or a line to speak.
  bool get _intervalOn => settings.intervalSound.isNotEmpty || _speaks;
  Duration get countdown => Duration(seconds: settings.countdownSeconds);
  Duration get practiceDuration =>
      settings.sessionDuration(audioDuration, isTimer: isTimer);
  Duration get end => countdown + practiceDuration;

  /// BPM is linear in elapsed seconds; solve the integral for beat n rather
  /// than repeatedly adding rounded intervals (which accumulates drift).
  Duration pulseAt(int beat) {
    if (beat < 1) throw ArgumentError.value(beat, 'beat', 'must be positive');
    final b0 = settings.pulseBpm;
    final b1 = settings.pulseEndBpm;
    final ramp = settings.pulseRampMinutes * 60.0;
    double seconds;
    if (ramp == 0 || b0 == b1) {
      seconds = beat * 60 / b0;
    } else {
      final rampBeats = ramp * (b0 + b1) / 120;
      if (beat > rampBeats) {
        seconds = ramp + (beat - rampBeats) * 60 / b1;
      } else {
        final slope = (b1 - b0) / ramp;
        // Rationalised quadratic formula is stable for very slow ramps.
        seconds = 120 * beat / (b0 + math.sqrt(b0 * b0 + 120 * slope * beat));
      }
    }
    return countdown + Duration(microseconds: (seconds * 1000000).round());
  }

  /// Stateless SplitMix64 matches the native implementations, including the
  /// integer-millisecond gap rounding. Seed/index pairs are cross-platform
  /// test vectors rather than relying on each language's Random sequence.
  static int _mix64(int x) {
    var z = x + -0x61c8864680b583eb;
    z = (z ^ (z >>> 30)) * -0x40a7b892e31b1a47;
    z = (z ^ (z >>> 27)) * -0x6b2fb644ecceee15;
    return z ^ (z >>> 31);
  }

  static double randomUnit(int seed, int index) =>
      (_mix64(seed * 31 + index * -0x61c8864680b583eb) >>> 11) /
      9007199254740992.0;
  static int gapMs(int interval, int window, int seed, int index) {
    if (window <= 0) return interval * 60000;
    final low = math.max(1, interval - window) * 60000;
    final high = (interval + window) * 60000;
    return (low + randomUnit(seed, index) * (high - low)).floor();
  }

  /// The order a sit plays a voice pack's [lines] in: each once, shuffled
  /// by [seed] (Fisher–Yates over [randomUnit], so a seed always gives the
  /// same order). The native engine plays them in this order and skips any
  /// it has already played this sit.
  static List<T> spokenOrder<T>(List<T> lines, int seed) {
    final out = [...lines];
    for (var i = out.length - 1; i > 0; i--) {
      final j = (randomUnit(seed, i) * (i + 1)).floor();
      final swap = out[i];
      out[i] = out[j];
      out[j] = swap;
    }
    return out;
  }

  /// Halfway: one bell at the midpoint of session time, so a recording's
  /// (audio + extension) / 2 and a timer's duration / 2. Native execution
  /// takes the midpoint of the session end it measures, which also follows
  /// playback speed; this reference is at 1×.
  Duration? get halfway {
    if (!settings.intervalHalfway || !_intervalOn) return null;
    final length = practiceDuration.inMilliseconds;
    if (length <= 0) return null;
    return countdown + Duration(milliseconds: length ~/ 2);
  }

  Iterable<Duration> intervals() sync* {
    if (settings.intervalHalfway) {
      final at = halfway;
      if (at != null) yield at;
      return;
    }
    if (settings.intervalMinutes <= 0 || !_intervalOn) return;
    var elapsedMs = 0;
    for (var index = 1; ; index++) {
      elapsedMs += gapMs(
        settings.intervalMinutes,
        settings.randomWindowMinutes,
        seed,
        index,
      );
      if (elapsedMs >= practiceDuration.inMilliseconds) return;
      yield countdown + Duration(milliseconds: elapsedMs);
    }
  }

  List<ScheduledCue> events() {
    final result = <ScheduledCue>[];
    if (settings.startSound.isNotEmpty) {
      result.add(
        ScheduledCue(
          countdown,
          CueType.start,
          settings.startSound,
          settings.bellVolume,
        ),
      );
    }
    final bell = settings.intervalSound.isNotEmpty;
    var line = 0;
    for (final at in intervals()) {
      if (bell) {
        result.add(
          ScheduledCue(
            at,
            CueType.interval,
            settings.intervalSound,
            settings.bellVolume,
          ),
        );
      }
      if (_speaks && line < spokenLines.length) {
        final lineAt = at + (bell ? spokenLead : Duration.zero);
        if (lineAt <= end - spokenQuietBeforeEnd) {
          result.add(
            ScheduledCue(
              lineAt,
              CueType.spoken,
              spokenLines[line++],
              settings.spokenVolume,
            ),
          );
        }
      }
    }
    if (settings.pulseSound.isNotEmpty) {
      for (var beat = 1; ; beat++) {
        final at = pulseAt(beat);
        if (at >= end) break;
        result.add(
          ScheduledCue(
            at,
            CueType.pulse,
            settings.pulseSound,
            settings.pulseVolume,
          ),
        );
      }
    }
    if (settings.endSound.isNotEmpty) {
      result.add(
        ScheduledCue(end, CueType.end, settings.endSound, settings.bellVolume),
      );
    }
    result.sort((a, b) {
      final order = a.at.compareTo(b.at);
      return order == 0 ? a.type.index.compareTo(b.type.index) : order;
    });
    return result;
  }
}

/// Counts distinct media ranges actually rendered; a seek never adds coverage.
/// Native clocks provide the same bounded samples even with the screen off.
class ListeningCoverage {
  final List<(int, int)> _ranges = [];
  int? _lastPosition;
  int? _lastClock;
  bool _wasPlaying = false;
  int get heardMs => _ranges.fold(0, (sum, range) => sum + range.$2 - range.$1);
  List<List<int>> get ranges => [
    for (final r in _ranges) [r.$1, r.$2],
  ];

  void restore(List<List<int>> ranges) {
    for (final r in ranges) {
      if (r.length == 2 && r[0] >= 0 && r[1] > r[0]) _add(r[0], r[1]);
    }
  }

  void discontinuity() {
    _lastPosition = null;
    _lastClock = null;
    _wasPlaying = false;
  }

  void sample({
    required int positionMs,
    required int clockMs,
    required bool playing,
    double speed = 1,
  }) {
    final previous = _lastPosition;
    final clock = _lastClock;
    if (previous != null && clock != null && _wasPlaying) {
      final delta = positionMs - previous;
      final elapsed = clockMs - clock;
      if (delta > 0 && elapsed >= 0 && delta <= elapsed * speed + 100) {
        _add(previous, positionMs);
      }
    }
    _lastPosition = positionMs;
    _lastClock = clockMs;
    _wasPlaying = playing;
  }

  void _add(int start, int end) {
    var first = start;
    var last = end;
    final next = <(int, int)>[];
    for (final r in _ranges) {
      if (r.$2 < first || r.$1 > last) {
        next.add(r);
      } else {
        first = math.min(first, r.$1);
        last = math.max(last, r.$2);
      }
    }
    next.add((first, last));
    next.sort((a, b) => a.$1.compareTo(b.$1));
    _ranges
      ..clear()
      ..addAll(next);
  }

  /// A timer counts at its end; a recording only when 90% was heard. A
  /// finished extension never stands in for listening.
  bool completed(int durationMs, {bool isTimer = false, bool ended = false}) =>
      durationMs > 0 && (isTimer ? ended : heardMs * 10 >= durationMs * 9);
}
