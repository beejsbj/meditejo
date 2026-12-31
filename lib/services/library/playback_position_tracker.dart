import 'dart:async';

import 'package:medito/services/library/library_store.dart';

/// A read belongs to the Stop that preceded it, including a read of zero.
class ResumeBookmark {
  const ResumeBookmark._(this.trackId, this.positionMs, this._stopOwner);

  final String trackId;
  final int positionMs;
  final Object? _stopOwner;
}

/// Remembers where the user is in a session, so it can be resumed, and brings
/// the course it belongs to to the front of the library.
///
/// Fed with the player's state as it changes. While playing it saves at most
/// every [interval] of listening, quietly; on pause or stop it saves once more
/// and tells lists to re-read. A finished session forgets its place. Sessions
/// the library has no use for (the timer, whose IDs [ignore] names) are
/// skipped.
class PlaybackPositionTracker {
  PlaybackPositionTracker(
    this.store, {
    required this.parentsOf,
    this.ignore = _neverIgnore,
    this.interval = const Duration(seconds: 5),
  });

  final LibraryStore store;

  /// Library IDs a session belongs to besides itself: its course.
  final Future<Iterable<String>> Function(String trackId) parentsOf;
  final bool Function(String trackId) ignore;
  final Duration interval;

  static bool _neverIgnore(String _) => false;

  String? _trackId;
  var _lastSavedMs = 0;
  var _wasPlaying = false;
  var _touched = false;

  (String, String)? _stopped;
  // A failed Stop is surfaced once. Only a later user attempt may recover.
  final _failedWrites = <String, bool>{};
  Object? _stopOwner;

  // A late Stop reserves its write synchronously, before touching SQLite.
  // Check the reservation even if the replacement is still resolving a URL.
  bool resumeChanged(ResumeBookmark? bookmark) =>
      bookmark != null &&
      _stopped?.$1 == bookmark.trackId &&
      !identical(bookmark._stopOwner, _stopOwner);

  void validateResume(ResumeBookmark? resume) {
    if (resumeChanged(resume)) {
      throw StateError('The recording position changed during startup');
    }
  }

  /// Only an accepted play retires Stop. Recheck here too, since a newer
  /// position can arrive while the platform is deciding whether to accept.
  void beginPlayback({ResumeBookmark? resume}) {
    validateResume(resume);
    _stopped = null;
    _stopOwner = null;
  }

  /// Reserve the final write synchronously. Even a Retry before the platform
  /// reply must wait for it, and a late poll must not undo it.
  Future<void> onStop(
    String trackId,
    String fileId,
    Future<({int positionMs, int durationMs})?> stopped,
  ) {
    _stopped = (trackId, fileId);
    final owner = _stopOwner = Object();
    final ready = stopped.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        // A slow reply can still carry a seek newer than the last poll.
        unawaited(
          stopped
              .then<void>((sample) async {
                if (sample == null || !identical(owner, _stopOwner)) return;
                await onStop(trackId, fileId, Future.value(sample));
              })
              .catchError((Object _) {
                // The timed-out turn already reported this failure.
              }),
        );
        throw TimeoutException('No recording position at Stop');
      },
    );
    final turn = (_queue, ready).wait.then((result) async {
      _trackId = null;
      final sample = result.$2;
      if (sample == null) return;
      await store.savePosition(
        trackId,
        sample.positionMs,
        sample.durationMs,
        fileId: fileId,
      );
      _failedWrites.remove(trackId);
    });
    return _enqueue(trackId, turn);
  }

  /// One player state: the session's ID, the position and length in
  /// milliseconds, and whether it is playing or has finished.
  ///
  /// States are handled one at a time, in the order they arrive, so a slow
  /// save can never land after, and overwrite, a later one.
  Future<void> onState({
    required String trackId,
    required int positionMs,
    required int durationMs,
    required bool isPlaying,
    required bool isCompleted,
    String fileId = '',
  }) {
    // A real terminal event may already be in transit. The service sends
    // no stop position for a completed session, so keep its clear.
    if (_stopped == (trackId, fileId)) {
      if (!isCompleted) return Future.value();
      _stopOwner = null;
    }
    final turn = _queue.then(
      (_) => _handle(
        trackId: trackId,
        positionMs: positionMs,
        durationMs: durationMs,
        isPlaying: isPlaying,
        isCompleted: isCompleted,
        fileId: fileId,
      ),
    );
    return _enqueue(trackId, turn);
  }

  Future<void> _enqueue(String trackId, Future<void> turn) {
    _queue = turn.catchError((Object _) {
      _failedWrites[trackId] = false;
    });
    return turn;
  }

  Future<void> _queue = Future<void>.value();

  Future<int> retryPosition(String trackId, String fileId) async =>
      (await readBookmark(trackId, fileId)).positionMs;

  /// A previous recording may still have a save or clear in flight.
  /// A successful zero is distinct from a failed or timed-out lookup.
  Future<ResumeBookmark> readBookmark(String trackId, String fileId) async {
    while (true) {
      final pending = _queue;
      await pending;
      if (!identical(pending, _queue)) continue;
      final failed = _failedWrites[trackId];
      if (failed == false) {
        _failedWrites[trackId] = true;
        throw StateError('Could not save the current bookmark');
      }
      if (failed == true) {
        // Serialize recovery before any newer sample. A missing platform
        // reply has no mutation, so read the durable row on this retry.
        final repair = store.retryPositionWrite(trackId).then((_) {
          _failedWrites.remove(trackId);
        });
        _queue = repair.catchError((Object _) {});
        await repair;
        continue;
      }
      final point = await store.resumePoint(trackId);
      if (identical(pending, _queue)) {
        return ResumeBookmark._(
          trackId,
          point != null && point.appliesTo(fileId) ? point.positionMs : 0,
          _stopOwner,
        );
      }
    }
  }

  Future<void> _handle({
    required String trackId,
    required int positionMs,
    required int durationMs,
    required bool isPlaying,
    required bool isCompleted,
    required String fileId,
  }) async {
    if (trackId.isEmpty || ignore(trackId)) {
      _trackId = null;
      return;
    }
    if (trackId != _trackId) {
      _trackId = trackId;
      _lastSavedMs = 0;
      _wasPlaying = false;
      _touched = false;
    }

    if (isCompleted) {
      _wasPlaying = false;
      await store.clearPosition(trackId);
      _failedWrites.remove(trackId);
      return;
    }

    final paused = _wasPlaying && !isPlaying;
    _wasPlaying = isPlaying;

    if (isPlaying && !_touched) {
      _touched = true;
      await store.touchPlayed([trackId, ...await parentsOf(trackId)]);
    }

    if (paused ||
        (isPlaying &&
            (positionMs - _lastSavedMs).abs() >= interval.inMilliseconds)) {
      await store.savePosition(
        trackId,
        positionMs,
        durationMs,
        fileId: fileId,
        notify: paused,
      );
      _lastSavedMs = positionMs;
      _failedWrites.remove(trackId);
    }
  }
}
