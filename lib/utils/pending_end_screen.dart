import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/providers/player/playback_source.dart';
import 'package:medito/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// Reserving a route must not remove its request. Home and the live player
/// share this claim until a foreground frame presents it or the route closes.
class EndScreenPresentation {
  final SharedPreferences _prefs;
  final String _saved;
  final String? _playerSession;

  EndScreenPresentation._(this._prefs, this._saved, [this._playerSession]);

  bool get current =>
      identical(PendingEndScreen._claim, this) &&
      (_playerSession == null
          ? !PendingEndScreen.hasLivePlayer
          : PendingEndScreen.ownsSession(_playerSession)) &&
      _prefs.getString(PendingEndScreen.prefsKey) == _saved;

  /// If navigation was abandoned, a later attempt can still show the screen.
  void release() {
    if (identical(PendingEndScreen._claim, this)) {
      PendingEndScreen._claim = null;
    }
  }

  /// Only the end screen's first visible foreground frame consumes the request.
  Future<void> presented() async {
    if (!current) return;
    final removed = await PendingEndScreen._remove(_prefs);
    // SharedPreferences evicts its cache even when the platform write fails.
    // Retry once without reloading unrelated preferences or erasing a retry.
    if (!removed &&
        identical(PendingEndScreen._claim, this) &&
        _prefs.getString(PendingEndScreen.prefsKey) == null) {
      await PendingEndScreen._remove(_prefs);
    }
    release();
  }
}

/// A finished session whose end screen never got to show.
class PendingEndScreenEntry extends EndScreenPresentation {
  final PlaybackRequest request;
  final LocalAllStats? priorStats;

  /// When the session finished, so the screen can say it was a while ago.
  final DateTime completedAt;

  PendingEndScreenEntry._(
    super.prefs,
    super.saved, {
    required this.request,
    required this.completedAt,
    this.priorStats,
  }) : super._();
}

enum _TerminalWrite { idle, saving, failed }

/// Remembers the session the player is running so its end screen can be
/// rebuilt after the app process dies.
///
/// A session that ends with the screen off only opens its end screen on the
/// next frame, i.e. when the user comes back. If the OS killed the app in
/// between, the next launch went straight to Home and the end screen (stats,
/// reminder ask, donation card) was lost — ~2k users in three weeks of
/// 2609.27+ finished sessions and never saw one (GA4, Oct 2026).
///
/// [PlayerView] writes the record when playback starts and clears it on
/// cancellation. At a true end the incoming screen owns acknowledgement.
/// A record that is still here and marked completed means the
/// end screen was never shown. Listening credit can arrive earlier, so only
/// a terminal player event (or an explicit timer end) can finish the record.
/// Android also remembers the true end natively while Dart is unavailable.
class PendingEndScreen {
  static const prefsKey = 'pending_end_screen';

  /// Past this, the session is stale and the user has moved on.
  static const maxAge = Duration(hours: 24);

  static const _requestKey = 'request';
  static const _priorStatsKey = 'priorStats';
  static const _startedAtKey = 'startedAt';
  static const _completedAtKey = 'completedAt';
  static const _sessionIdKey = 'sessionId';

  // File and timestamp alone cannot distinguish a delayed end from a
  // previous play of the very same recording. Send a fresh ID with each
  // initial cue configuration, including retries and autoplay.
  static ({String id, String track, String file})? _running;

  static String? sessionIdFor(PlaybackRequest request) {
    final running = _running;
    return running != null &&
            running.track == request.trackId &&
            running.file == request.fileId
        ? running.id
        : null;
  }

  static EndScreenPresentation? _claim;
  static _TerminalWrite _terminalWrite = _TerminalWrite.idle;

  /// The outgoing player can still be mounted when its replacement paints,
  /// or already disposed if the animation ran while the app was inactive.
  static EndScreenPresentation? claimForPlayer(
    SharedPreferences prefs,
    String? id,
  ) {
    if (_claim != null ||
        !ownsSession(id) ||
        _read(prefs)?[_sessionIdKey] != id) {
      return null;
    }
    return _claim = EndScreenPresentation._(
      prefs,
      prefs.getString(prefsKey)!,
      id,
    );
  }

  /// Installed only on Android. A signal prompts a fresh ID check even when
  /// the first launch read happened while the service was still playing.
  static Future<int?> Function(String sessionId)? readTerminal;

  static bool ownsSession(String? id) => id != null && _running?.id == id;

  /// A surviving player can miss the final playback state while locked.
  /// A same-file replacement during the platform call must win.
  static Future<bool> endedNatively(
    SharedPreferences prefs,
    String id, {
    DateTime? now,
  }) async {
    final read = readTerminal;
    if (read == null || !ownsSession(id)) return false;
    final time = await _terminalTime(read, id);
    if (time == null || !ownsSession(id) || _expired(time, now)) return false;
    // A clock correction can put the true end before the saved wall-clock
    // start. The native lookup already matched this exact play's random ID.
    return _read(prefs)?[_sessionIdKey] == id;
  }

  static bool _expired(int timestampMs, DateTime? now) =>
      (now ?? DateTime.now()).millisecondsSinceEpoch - timestampMs >
      maxAge.inMilliseconds;

  // A missing marker may still arrive while the service is playing.
  static Future<int?> _terminalTime(
    Future<int?> Function(String) read,
    String id,
  ) async {
    try {
      final time = await read(id);
      return time != null && time > 0 ? time : null;
    } catch (e) {
      AppLogger.w('END_SCREEN', 'Could not check for a terminal event: $e');
      return null;
    }
  }

  /// Bumped whenever a terminal event may be available.
  static final completions = ValueNotifier<int>(0);

  static int _livePlayers = 0;

  /// A mounted player opens its own end screen, so nothing needs restoring.
  static bool get hasLivePlayer => _livePlayers > 0;

  static void playerMounted() => _livePlayers++;

  static void playerUnmounted() {
    if (_livePlayers > 0) _livePlayers--;
  }

  static Future<void> start(
    SharedPreferences prefs,
    PlaybackRequest request,
    LocalAllStats? priorStats, {
    DateTime? now,
  }) async {
    try {
      final random = Random.secure();
      final id = base64Url.encode(
        List.generate(16, (_) => random.nextInt(256)),
      );
      _claim = null;
      _terminalWrite = _TerminalWrite.idle;
      _running = (id: id, track: request.trackId, file: request.fileId);
      final pending = jsonEncode({
        _sessionIdKey: id,
        _requestKey:
            // A YouTube address expires and an Audiobookshelf one carries the
            // server key: neither belongs in plain preferences. The record
            // is only read back to show the end screen, never replayed.
            (request.trackId.startsWith('yt-video-') ||
                        needsFreshAddress(request.trackId)
                    ? request.copyWith(remoteUrl: '')
                    : request)
                .toJson(),
        if (priorStats != null) _priorStatsKey: priorStats.toJson(),
        _startedAtKey: (now ?? DateTime.now()).millisecondsSinceEpoch,
      });
      final previous = readTerminal == null ? null : prefs.get(prefsKey);
      if (!await _write(prefs, pending)) {
        // start() runs alongside playback. A newer play, an end marker or
        // an acknowledgement can replace the optimistic cache while waiting.
        if (!ownsSession(id) || prefs.getString(prefsKey) != pending) return;
        if (!await _write(prefs, pending)) {
          if (previous is String) {
            await _discardPreviousStart(prefs, id, pending, previous);
          }
          return;
        }
      }
      AppLogger.d('END_SCREEN', 'Running session saved: ${request.fileId}');
    } catch (e) {
      AppLogger.w('END_SCREEN', 'Could not save running session: $e');
    }
  }

  // If both Android start writes failed, a previous play's terminal could
  // clear this play's same-file bookmark on launch. A failed reply can also
  // mean the write succeeded. Check the platform without reloading the cache.
  static Future<void> _discardPreviousStart(
    SharedPreferences prefs,
    String id,
    String pending,
    String previous,
  ) async {
    const key = 'flutter.$prefsKey';
    final store = SharedPreferencesStorePlatform.instance;
    if ((await store.getAll())[key] != previous ||
        !ownsSession(id) ||
        prefs.getString(prefsKey) != pending) {
      return;
    }

    // Keep the live player's optimistic request available for its real end.
    try {
      if (!await store.remove(key)) {
        AppLogger.w(
          'END_SCREEN',
          'Could not discard the prior playback request',
        );
      }
    } finally {
      // A delayed removal can land after a newer start or terminal write.
      final current = prefs.getString(prefsKey);
      if (current != null &&
          current != pending &&
          (await store.getAll())[key] == null &&
          prefs.getString(prefsKey) == current &&
          _running != null &&
          _read(prefs)?[_sessionIdKey] == _running?.id) {
        await _write(prefs, current);
      }
    }
  }

  static Future<bool> _write(SharedPreferences prefs, String value) async {
    try {
      if (await prefs.setString(prefsKey, value)) return true;
    } catch (e) {
      AppLogger.w('END_SCREEN', 'Could not save playback record: $e');
    }
    return false;
  }

  static Future<void> clear(SharedPreferences prefs) async {
    _claim = null;
    await _remove(prefs);
  }

  static Future<bool> _remove(SharedPreferences prefs) async {
    _running = null;
    _terminalWrite = _TerminalWrite.idle;
    try {
      return await prefs.remove(prefsKey);
    } catch (e) {
      AppLogger.w('END_SCREEN', 'Could not clear the pending screen: $e');
      return false;
    }
  }

  /// Only the play that ended may mark the record. An explicit timer end or
  /// iOS completion can precede its wall-clock start after a clock correction.
  static Future<void> markCompleted(
    SharedPreferences prefs, {
    required String? sessionId,
    required String trackId,
    required String? fileId,
    required int timestampMs,
  }) async {
    if (!ownsSession(sessionId) || timestampMs <= 0) return;
    final record = _read(prefs);
    if (record == null ||
        record[_sessionIdKey] != sessionId ||
        _terminalWrite == _TerminalWrite.saving ||
        (record[_completedAtKey] != null &&
            _terminalWrite != _TerminalWrite.failed)) {
      return;
    }
    final request = record[_requestKey] as Map<String, dynamic>;
    if (request['trackId'] != trackId ||
        fileId == null ||
        request['fileId'] != fileId) {
      return;
    }

    // SharedPreferences updates its cache before the platform replies.
    // Retry the identical marker only while this play still owns the slot.
    final original = prefs.getString(prefsKey);
    record[_completedAtKey] ??= timestampMs;
    final completed = jsonEncode(record);
    _terminalWrite = _TerminalWrite.saving;
    for (var attempt = 0; attempt < 2; attempt++) {
      final saved = await _write(prefs, completed);
      if (!ownsSession(sessionId)) return;
      final current = prefs.getString(prefsKey);
      if (current != completed && current != original) break;
      if (saved) {
        _terminalWrite = _TerminalWrite.idle;
        AppLogger.d('END_SCREEN', 'Running session completed: $fileId');
        completions.value++;
        return;
      }
    }
    _terminalWrite = _TerminalWrite.failed;
    AppLogger.w('END_SCREEN', 'Could not confirm the terminal event');
  }

  /// Claim in memory only. Process death before presentation leaves the
  /// request and the independently persisted terminal evidence intact.
  static Future<PendingEndScreenEntry?> claimCompleted(
    SharedPreferences prefs, {
    DateTime? now,
    Future<int?> Function(String sessionId)? readTerminal,
  }) async {
    if (hasLivePlayer || _claim != null) return null;
    final record = _read(prefs);
    if (record == null) return null;
    final id = record[_sessionIdKey];
    // Before session IDs, listening credit could set completedAt mid-play.
    // Discard only the screen request, even if the old play really ended.
    if (id is! String || id.isEmpty) {
      await clear(prefs);
      return null;
    }
    final saved = prefs.getString(prefsKey)!;
    // A rejected cached marker cannot prove an end. Independent native
    // evidence for this play is still valid.
    if (ownsSession(id) && _terminalWrite == _TerminalWrite.saving) return null;
    var completedAt = ownsSession(id) && _terminalWrite == _TerminalWrite.failed
        ? null
        : record[_completedAtKey] as int?;
    final startedAt = record[_startedAtKey] as int;
    final read = readTerminal ?? PendingEndScreen.readTerminal;
    if (completedAt == null && read != null) {
      completedAt = await _terminalTime(read, id);
      if (completedAt == null) return null;
      // Playback or another restore may have won while the channel replied.
      if (hasLivePlayer ||
          _claim != null ||
          prefs.getString(prefsKey) != saved) {
        return null;
      }
    }

    // Both terminal writers verify the play ID. Age a proven end from its own timestamp.
    if (completedAt == null || completedAt <= 0) {
      // No native reader can supply a later hint for this request.
      if (_expired(startedAt, now)) await clear(prefs);
      return null;
    }
    if (_expired(completedAt, now)) {
      await clear(prefs);
      return null;
    }

    try {
      final stats = record[_priorStatsKey] as Map<String, dynamic>?;
      return _claim = PendingEndScreenEntry._(
        prefs,
        saved,
        request: PlaybackRequest.fromJson(
          record[_requestKey] as Map<String, dynamic>,
        ),
        priorStats: stats == null ? null : LocalAllStats.fromJson(stats),
        completedAt: DateTime.fromMillisecondsSinceEpoch(completedAt),
      );
    } catch (e) {
      AppLogger.w('END_SCREEN', 'Could not restore end screen: $e');
      return null;
    }
  }

  static Map<String, dynamic>? _read(SharedPreferences prefs) {
    final raw = prefs.getString(prefsKey);
    if (raw == null) return null;
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (e) {
      AppLogger.w('END_SCREEN', 'Dropping unreadable running session: $e');
      prefs.remove(prefsKey);
      return null;
    }
  }
}
