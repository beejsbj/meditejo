import 'package:medito/services/library/library_store.dart';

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

  /// Called synchronously while the exact recovered play still owns its
  /// request. An earlier save must finish first, and a replay saves after it.
  Future<void> onRecoveredEnd(
    String trackId,
    String fileId, {
    DateTime? completedAt,
  }) {
    if (trackId.isEmpty || fileId.isEmpty || ignore(trackId)) {
      return Future.value();
    }
    final turn = _queue.then((_) async {
      if (completedAt == null && _trackId == trackId) _wasPlaying = false;
      await store.clearRecoveredPosition(
        trackId,
        fileId,
        completedAt: completedAt,
      );
    });
    _queue = turn.then<void>((_) {}, onError: (Object _) {});
    return turn;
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
    // A failed save must not stop the ones after it.
    _queue = turn.then<void>((_) {}, onError: (Object _) {});
    return turn;
  }

  Future<void> _queue = Future<void>.value();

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
      return;
    }

    final paused = _wasPlaying && !isPlaying;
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
