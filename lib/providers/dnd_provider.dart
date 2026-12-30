import 'dart:async';
import 'dart:io';

import 'package:do_not_disturb/do_not_disturb.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/constants/constants.dart';
import 'package:medito/providers/providers.dart';

/// Whether the app should switch the phone to Do Not Disturb while a session
/// plays. Android only: iOS offers no API for this, so the setting is hidden.
///
/// The preference and the system permission are separate things. The user can
/// have the preference on while Android has revoked access; [setDndMode] then
/// silently does nothing. The settings sheet gates turning it on behind
/// [hasAccess] so the two normally agree.
class DndNotifier extends Notifier<bool> {
  final _dndPlugin = DoNotDisturbPlugin();

  @override
  bool build() {
    return _loadSavedPreference();
  }

  bool _loadSavedPreference() {
    final prefs = ref.read(sharedPreferencesProvider);
    return prefs.getBool(SharedPreferenceConstants.dndEnabled) ?? false;
  }

  /// Whether Android has granted this app Do Not Disturb access.
  Future<bool> hasAccess() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _dndPlugin.isNotificationPolicyAccessGranted();
    } catch (_) {
      return false;
    }
  }

  /// Opens the system page where the user grants Do Not Disturb access and
  /// resolves once they come back to the app, reporting whether access is
  /// granted by then. Times out so a caller is never left waiting if the app
  /// is killed while away.
  Future<bool> requestAccessViaSettings({
    Duration timeout = const Duration(minutes: 5),
  }) async {
    if (!Platform.isAndroid) return false;

    final completer = Completer<bool>();
    late final _ResumeObserver observer;

    Future<void> finish(bool granted) async {
      if (completer.isCompleted) return;
      WidgetsBinding.instance.removeObserver(observer);
      completer.complete(granted);
    }

    observer = _ResumeObserver(() async => finish(await hasAccess()));
    WidgetsBinding.instance.addObserver(observer);
    await _dndPlugin.openNotificationPolicyAccessSettings();

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        WidgetsBinding.instance.removeObserver(observer);
        return false;
      },
    );
  }

  /// Persists the preference. Callers turning it on should confirm
  /// [hasAccess] first; this does not open system settings itself.
  Future<void> setEnabled(bool value) async {
    if (!Platform.isAndroid) return;
    state = value;
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setBool(SharedPreferenceConstants.dndEnabled, value);
  }

  Future<void> _filterTail = Future<void>.value();
  bool _releaseDue = false;
  static const _filterTimeout = Duration(seconds: 2);

  /// Order filter requests across a handoff. Android applies these in
  /// channel order, but a missing reply must never prevent the release.
  Future<void> setDndMode(bool enable) =>
      _filterTail = _filterTail.then((_) => _applyFilter(enable));

  Future<void> _applyFilter(bool enable) async {
    if (!Platform.isAndroid) return;
    try {
      if (enable) {
        if (!state) return;
        if (!await hasAccess().timeout(_filterTimeout) || !state) return;
      } else if (!_releaseDue) {
        return;
      }
      // The Android plugin also checks access inside each setter.
      // Once dispatched, an unacknowledged enable may already be active.
      final applied = _dndPlugin.setInterruptionFilter(
        enable ? InterruptionFilter.alarms : InterruptionFilter.all,
      );
      if (enable) _releaseDue = true;
      await applied.timeout(_filterTimeout);
      if (!enable) _releaseDue = false;
    } catch (_) {
      // Best effort if notification access was revoked or a reply was lost.
    }
  }
}

class _ResumeObserver with WidgetsBindingObserver {
  _ResumeObserver(this.onResumed);

  final Future<void> Function() onResumed;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(onResumed());
    }
  }
}

final dndProvider = NotifierProvider<DndNotifier, bool>(() => DndNotifier());
