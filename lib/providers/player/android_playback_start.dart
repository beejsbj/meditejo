import 'dart:async';

import 'package:medito/exceptions/app_error.dart';

/// One Android start, from requesting the service to accepting playback.
/// Resume needs the prepared player's length and seekability. Other
/// buffering, source resolution and the countdown have their own clocks.
class AndroidPlaybackStart {
  static const budget = Duration(seconds: 10);
  static const _pollInterval = Duration(milliseconds: 250);
  static const _playAttempts = 3;

  AndroidPlaybackStart({Duration Function()? elapsed}) : _elapsed = elapsed;

  final Duration Function()? _elapsed;
  final _clock = Stopwatch();
  final _cancelled = Completer<void>();
  Timer? _retry;

  Future<void> get cancelled => _cancelled.future;

  // The timeout callback can be queued behind an overdue platform
  // reply or retry. Check elapsed time at every dispatch as well.
  bool get active =>
      !_cancelled.isCompleted && (_elapsed?.call() ?? _clock.elapsed) < budget;

  void cancel() {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    _retry?.cancel();
  }

  Future<void> _wait(Duration delay) {
    final ready = Completer<void>();
    _retry = Timer(delay, ready.complete);
    return ready.future;
  }

  Future<void> run({
    required Future<void> Function() startService,
    required Future<bool> Function() isServiceReady,
    required Future<void> Function() configure,
    required Future<bool> Function() playAudio,
    void Function()? beforePlay,
    void Function()? onAccepted,
    Future<bool> Function()? resumeReady,
    Future<void> Function()? resume,
  }) async {
    Future<void> start() async {
      await startService();
      while (active) {
        if (await isServiceReady()) break;
        if (!active) return;
        await _wait(_pollInterval);
      }
      if (!active) return;
      await configure();

      for (var attempt = 1; attempt <= _playAttempts; attempt++) {
        if (!active) return;
        // A late Stop can supersede Resume during the previous backoff.
        // A stale request is not a transient platform rejection.
        beforePlay?.call();
        try {
          if (await playAudio()) break;
          throw StateError('Android rejected audio playback');
        } catch (_) {
          if (!active) return;
          if (attempt == _playAttempts) rethrow;
          await _wait(Duration(milliseconds: 300 * attempt));
        }
      }
      if (!active) return;
      onAccepted?.call();
      if (resume == null) return;
      // A catalog estimate can put a voice bookmark in the tail, and
      // even an accurate length says nothing about seekability.
      while (active && resumeReady != null) {
        if (await resumeReady()) break;
        if (!active) return;
        await _wait(_pollInterval);
      }
      if (active) await resume();
    }

    // A Pigeon call can remain pending. Race the entire sequence against
    // cancellation and one deadline, and prevent late replies starting work.
    if (_cancelled.isCompleted) return;
    _clock.start();
    try {
      if (!active) throw const TimeoutError();
      await Future.any([
        _cancelled.future,
        start(),
      ]).timeout(budget, onTimeout: () => throw const TimeoutError());
      if (!_cancelled.isCompleted && !active) throw const TimeoutError();
    } finally {
      _clock.stop();
      cancel();
    }
  }
}
