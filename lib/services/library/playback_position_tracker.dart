import 'package:medito/services/library/library_store.dart';

/// A single play attempt. A retry or a replay of the same file has a new id.
class PlaybackPositionSession {
  const PlaybackPositionSession({
    required this.id,
    required this.trackId,
    required this.fileId,
    required this.restart,
    this.resume = false,
  });

  final int id;
  final String trackId;
  final String fileId;
  final bool restart;
  final bool resume;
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

  int? _sessionId;
  var _waitingForStart = false;
  int? _finishedSession;
  var _lastSavedMs = 0;
  var _wasPlaying = false;
  var _touched = false;

  // The last matching tick can be newer than the last periodic save.
  ({int id, int positionMs, int durationMs})? _playing;

  /// Closing the player retires its id before the native pause arrives.
  /// Queue that pause now, behind any earlier saves for this same play.
  Future<void> onStop(PlaybackPositionSession session) {
    final last = _playing;
    if (last == null || last.id != session.id) return Future.value();
    return onState(
      session: session,
      playbackId: last.id,
      trackId: session.trackId,
      fileId: session.fileId,
      positionMs: last.positionMs,
      durationMs: last.durationMs,
      isPlaying: false,
      isRecordingPlaying: false,
      isCompleted: false,
    );
  }

  /// One player state: the session's ID, the position and length in
  /// milliseconds, and whether it is playing or has finished.
  ///
  /// States are handled one at a time, in the order they arrive, so a slow
  /// save can never land after, and overwrite, a later one.
  Future<void> onState({
    required PlaybackPositionSession? session,
    required int? playbackId,
    required bool isRecordingPlaying,
    required String trackId,
    required int positionMs,
    required int durationMs,
    required bool isPlaying,
    required bool isCompleted,
    String fileId = '',
    bool historicalStart = false,
    bool verifiedPausedSeek = false,
    bool isPlayingSilence = false,
  }) {
    // Check the attempt at receipt. Earlier valid writes already in the queue
    // finish before this attempt can replace them, even on a same-file retry.
    if (session == null ||
        (historicalStart && !session.restart) ||
        (verifiedPausedSeek &&
            (!session.restart ||
                historicalStart ||
                isPlaying ||
                isCompleted)) ||
        session.id != playbackId ||
        session.trackId != trackId ||
        session.fileId != fileId ||
        trackId.isEmpty ||
        ignore(trackId)) {
      return Future.value();
    }
    // Capture on receipt so even an in-flight periodic write cannot hide
    // the latest tick. A countdown alone has no recording position to save.
    // A delayed native start can prove Restart even after pause or seek.
    // Its historical position is never the live position to flush on Close.
    // A direct Resume into Extend may have no further voice samples.
    // Silence and countdowns can never prove an explicit Restart.
    final started =
        isRecordingPlaying ||
        (session.resume && !session.restart && isPlayingSilence);
    // An earlier attempt's seek must not discard the live Close snapshot.
    if (!historicalStart &&
        (!verifiedPausedSeek || _playing?.id == session.id)) {
      _playing =
          isPlaying && !isCompleted && (started || _playing?.id == session.id)
          ? (id: session.id, positionMs: positionMs, durationMs: durationMs)
          : null;
    }
    final turn = _queue.then(
      (_) => _handle(
        session: session,
        historicalStart: historicalStart,
        verifiedPausedSeek: verifiedPausedSeek,
        started: started,
        trackId: trackId,
        positionMs: positionMs,
        durationMs: durationMs,
        isPlaying: isPlaying,
        isCompleted: isCompleted,
        fileId: fileId,
      ),
    );
    // A failed save must not stop the ones after it.
    _queue = turn.then<void>((_) {}, onError: (Object _) {});
    return turn;
  }

  Future<void> _queue = Future<void>.value();

  Future<void> _handle({
    required PlaybackPositionSession session,
    required bool historicalStart,
    required bool verifiedPausedSeek,
    required bool started,
    required String trackId,
    required int positionMs,
    required int durationMs,
    required bool isPlaying,
    required bool isCompleted,
    required String fileId,
  }) async {
    // A late native seek corrects an existing pause. It cannot establish
    // playback, reopen a finished recording or switch to an old attempt.
    if (verifiedPausedSeek &&
        (session.id != _sessionId || session.id == _finishedSession)) {
      return;
    }
    if (session.id != _sessionId) {
      _sessionId = session.id;
      _waitingForStart = session.restart || session.resume;
      _lastSavedMs = 0;
      _wasPlaying = false;
      _touched = false;
    }

    // The end can arrive before the first poll of a short remaining tail.
    final resumedEnd =
        session.resume &&
        !session.restart &&
        isCompleted &&
        !isPlaying &&
        durationMs > 0 &&
        positionMs >= durationMs;
    if (_waitingForStart && !resumedEnd) {
      // A countdown or a successful Resume seek does not prove that the
      // recording started. A denied activation can still land back at zero.
      if (!isPlaying || !started || isCompleted) return;
      if (session.restart) {
        // In the opening seconds savePosition clears the prior place. If the
        // first state arrived later, keep the progress it already contains.
        await store.savePosition(
          trackId,
          positionMs,
          durationMs,
          fileId: fileId,
        );
        _lastSavedMs = positionMs;
      }
      _waitingForStart = false;
    }

    if (historicalStart) return;
    if (isCompleted) {
      _finishedSession = session.id;
      _wasPlaying = false;
      await store.clearPosition(trackId);
      return;
    }

    final paused = verifiedPausedSeek || (_wasPlaying && !isPlaying);
    _wasPlaying = isPlaying;

    if (isPlaying && !_touched) {
      _touched = true;
      await store.touchPlayed([trackId, ...await parentsOf(trackId)]);
    }

    if (paused) {
      _lastSavedMs = positionMs;
      await store.savePosition(trackId, positionMs, durationMs, fileId: fileId);
    } else if (isPlaying &&
        (positionMs - _lastSavedMs).abs() >= interval.inMilliseconds) {
      _lastSavedMs = positionMs;
      await store.savePosition(
        trackId,
        positionMs,
        durationMs,
        fileId: fileId,
        notify: false,
      );
    }
  }
}
