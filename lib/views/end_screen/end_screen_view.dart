import 'dart:async';

import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/widgets/adaptive/adaptive_page_body.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import 'package:medito/constants/constants.dart';
import 'package:medito/constants/icons/medito_icons.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/local_audio_completed.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/providers/notification/reminder_provider.dart';
import 'package:medito/providers/providers.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/services/reminders/daily_reminders_service.dart';
import 'package:medito/utils/logger.dart';
import 'package:medito/utils/notification_permission_flow.dart';
import 'package:medito/utils/permission_handler.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:medito/views/bottom_navigation/bottom_navigation_bar_view.dart';
import 'package:medito/views/settings/widgets/reminder_tile.dart'
    show
        ReminderChoice,
        ReminderChoiceCustom,
        ReminderChoiceOff,
        ReminderChoiceSlot,
        ReminderOptionsSheet;
import 'package:medito/views/player/widgets/bottom_actions/bottom_action_bar.dart';
import 'package:medito/views/root/root_page_view.dart';
import 'package:medito/widgets/medito_icon.dart';
import 'package:medito/widgets/snackbar_widget.dart';

import 'widgets/animated_end_screen_section.dart';
import 'widgets/soft_ask_card.dart';
import 'widgets/zen_mode_animation.dart';
import 'restored_when.dart';

class EndScreenView extends ConsumerStatefulWidget {
  final PlaybackRequest request;

  /// Snapshot of stats taken in PlayerView before this session affected them.
  /// Displayed on entry so the streak number animates from old -> current
  /// once the entrance slide completes. Null on first-ever session.
  final LocalAllStats? priorStats;

  /// Set when this end screen is rebuilt on a later launch (the app was killed
  /// before it could open): when the session finished. The screen then says
  /// which session it is about and offers one plain way back to Home.
  final DateTime? restoredFrom;
  final VoidCallback? onPresented;

  const EndScreenView({
    super.key,
    required this.request,
    this.priorStats,
    this.restoredFrom,
    this.onPresented,
  });

  @override
  ConsumerState<EndScreenView> createState() => _EndScreenViewState();
}

class _EndScreenViewState extends ConsumerState<EndScreenView>
    with TickerProviderStateMixin {
  final _animatedSwitcherKey = GlobalKey();
  AppLifecycleListener? _presentation;

  // A current Material route can still be fully transparent (Android) or
  // translated outside the view (iOS). Check its paint path and actual bounds
  // after layout instead of estimating visibility from transition duration.
  bool _inView() {
    final box = context.findRenderObject();
    if (box == null || !box.attached || box.paintBounds.isEmpty) return false;
    for (var child = box; child.parent != null; child = child.parent!) {
      if (!child.parent!.paintsChild(child)) return false;
    }
    final bounds = MatrixUtils.transformRect(
      box.getTransformTo(null),
      box.paintBounds,
    );
    final view = View.of(context);
    return bounds.overlaps(
      Offset.zero & (view.physicalSize / view.devicePixelRatio),
    );
  }

  void _afterFrame(Duration _) {
    if (!mounted) return;
    final binding = WidgetsBinding.instance;
    final route = ModalRoute.of(context);
    if (binding.lifecycleState != AppLifecycleState.resumed ||
        route == null ||
        !route.isCurrent ||
        route.offstage ||
        !_inView()) {
      // Observe the next transition or resume frame without driving a timer
      // or scheduling idle frames when the route is covered.
      binding.addPostFrameCallback(_afterFrame);
      return;
    }
    _presentation?.dispose();
    _presentation = null;
    widget.onPresented?.call();
  }

  // While true, render stats from widget.priorStats. Flipped to false after
  // the entrance slide finishes — that frame change is what triggers the
  // AnimatedSwitcher transition from old streak -> new streak.
  bool _showPriorStats = true;

  /// Whether the OS notification permission is already granted. When it is,
  /// tapping the CTA raises no system dialog, so the soft-ask is skipped.
  bool _notificationsGranted = false;

  /// Permission is permanently denied, so no system prompt can be raised and
  /// the phone's settings are the only way back. The card says so rather than
  /// offering a button that silently bounces the user out to settings.
  bool _notificationsBlocked = false;

  late AnimationController _statsAnimationController;
  late AnimationController _reminderAnimationController;

  late Animation<Offset> _statsSlideAnimation;
  late Animation<double> _statsFadeAnimation;
  late Animation<Offset> _reminderSlideAnimation;
  late Animation<double> _reminderFadeAnimation;

  @override
  void initState() {
    super.initState();
    if (widget.onPresented != null) {
      final binding = WidgetsBinding.instance;
      _presentation = AppLifecycleListener(
        onResume: binding.ensureVisualUpdate,
      );
      binding.addPostFrameCallback(_afterFrame);
    }
    _checkNotificationPermission();

    _statsAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );

    _reminderAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );

    _statsSlideAnimation =
        Tween<Offset>(begin: const Offset(0, -0.3), end: Offset.zero).animate(
          CurvedAnimation(
            parent: _statsAnimationController,
            curve: Curves.easeOutCubic,
          ),
        );

    _statsFadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _statsAnimationController, curve: Curves.easeOut),
    );

    _reminderSlideAnimation =
        Tween<Offset>(begin: const Offset(0, -0.3), end: Offset.zero).animate(
          CurvedAnimation(
            parent: _reminderAnimationController,
            curve: Curves.easeOutCubic,
          ),
        );

    _reminderFadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _reminderAnimationController,
        curve: Curves.easeOut,
      ),
    );

    _startAnimations();
  }

  void _startAnimations() {
    _statsAnimationController.forward();
    Future.delayed(const Duration(milliseconds: 200), () {
      if (mounted) {
        _reminderAnimationController.forward();
      }
    });
    // Skip the prior->current transition if we never got a snapshot (e.g.
    // first-ever session) — there's nothing to animate from.
    if (widget.priorStats == null) {
      _showPriorStats = false;
      return;
    }

    // Once the entrance slide settles, swap the displayed stats to the
    // current values. The streak AnimatedSwitcher picks up the value change
    // and animates from the old number to the new one.
    Future.delayed(const Duration(milliseconds: 700), () {
      if (mounted) {
        setState(() => _showPriorStats = false);
      }
    });
  }

  @override
  void dispose() {
    _presentation?.dispose();
    _statsAnimationController.dispose();
    _reminderAnimationController.dispose();
    super.dispose();
  }

  void _navigateToHome() {
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (context) =>
            const RootPageView(firstChild: BottomNavigationBarView()),
      ),
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      bottomNavigationBar: widget.restoredFrom != null
          ? _buildRestoredDoneBar()
          : BottomActionBar(
              leftItem: BottomActionBarItem(
                child: MeditoIcon(
                  assetName: MeditoIcons.xmark,
                  color: Theme.of(context).colorScheme.onSurface,
                ),
                onTap: () => Navigator.pop(context),
                semanticLabel: AppLocalizations.of(context)!.close,
              ),
              leftCenterItem: BottomActionBarItem(
                child: const SizedBox.shrink(),
                onTap: null,
              ),
              rightCenterItem: BottomActionBarItem(
                child: const SizedBox.shrink(),
                onTap: null,
              ),
              rightItem: BottomActionBarItem(
                child: MeditoIcon(
                  assetName: MeditoIcons.home,
                  color: Theme.of(context).colorScheme.onSurface,
                ),
                onTap: _navigateToHome,
                semanticLabel: AppLocalizations.of(context)!.home,
              ),
              layout: BottomActionBarLayout.edgeAligned,
            ),
      body: AdaptivePageBody(
        maxWidth: 640,
        child: SingleChildScrollView(
          child: SafeArea(
            child: Column(
              children: [
                if (widget.restoredFrom != null)
                  FadeTransition(
                    opacity: _statsFadeAnimation,
                    child: _buildRestoredContext(widget.restoredFrom!),
                  ),
                SlideTransition(
                  position: _statsSlideAnimation,
                  child: FadeTransition(
                    opacity: _statsFadeAnimation,
                    child: ref.watch(zenModeProvider)
                        ? const ZenModeAnimation()
                        : _buildStatsArea(),
                  ),
                ),
                SlideTransition(
                  position: _reminderSlideAnimation,
                  child: FadeTransition(
                    opacity: _reminderFadeAnimation,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AnimatedEndScreenSection(child: _buildReminderPrompt()),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// "Welcome back. You finished “Body scan” last night.": without it, an end
  /// screen that appears on opening the app the next morning makes no sense.
  Widget _buildRestoredContext(DateTime completedAt) {
    final l10n = AppLocalizations.of(context)!;
    final when = restoredWhen(
      completedAt,
      DateTime.now(),
      dayBoundary: Duration(
        hours:
            ref
                .read(sharedPreferencesProvider)
                .getInt(SharedPreferenceConstants.dayBoundaryOffsetHours) ??
            0,
      ),
    );
    final request = widget.request;
    final String text;
    if (request.isTimer) {
      final minutes = (request.duration / 60000).round().clamp(1, 1 << 20);
      text = switch (when) {
        RestoredWhen.lastNight => l10n.endScreenRestoredTimerLastNight(minutes),
        RestoredWhen.earlierToday => l10n.endScreenRestoredTimerEarlierToday(
          minutes,
        ),
        RestoredWhen.yesterday => l10n.endScreenRestoredTimerYesterday(minutes),
      };
    } else {
      text = switch (when) {
        RestoredWhen.lastNight => l10n.endScreenRestoredLastNight(
          request.title,
        ),
        RestoredWhen.earlierToday => l10n.endScreenRestoredEarlierToday(
          request.title,
        ),
        RestoredWhen.yesterday => l10n.endScreenRestoredYesterday(
          request.title,
        ),
      };
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(padding24, padding16, padding24, 0),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodyLarge?.copyWith(
          fontFamily: googleSans,
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.7),
        ),
      ),
    );
  }

  /// Home is underneath a restored end screen, so close and home are the same
  /// action; one labelled button reads more clearly than two icons. Outlined so
  /// it doesn't compete with the filled asks on the screen.
  Widget _buildRestoredDoneBar() {
    final onSurface = Theme.of(context).colorScheme.onSurface;
    // Not AdaptivePageBody: its Align fills the height it's given, which in the
    // bottomNavigationBar slot is the whole screen. heightFactor keeps the bar
    // as tall as the button.
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.all(padding16),
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640 - 2 * padding16),
          child: SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              onPressed: () => Navigator.pop(context),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
                side: BorderSide(color: onSurface.withValues(alpha: 0.5)),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: Text(
                AppLocalizations.of(context)!.endScreenDone,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontFamily: googleSans,
                  fontWeight: FontWeight.w500,
                  color: onSurface,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStatsArea() {
    final statsAsyncValue = ref.watch(statsProvider);
    // Use the pre-session snapshot for the first beat after the entrance
    // slide, then fall back to the live stats so AnimatedSwitcher animates.
    final displayedStats = _showPriorStats && widget.priorStats != null
        ? AsyncValue<LocalAllStats>.data(widget.priorStats!)
        : statsAsyncValue;

    return displayedStats.when(
      loading: () => const SizedBox(
        height: 200,
        child: Center(child: CircularProgressIndicator()),
      ),
      error: (err, _) =>
          SizedBox(height: 200, child: Center(child: Text('Error: $err'))),
      data: (localAllStats) {
        var streak = localAllStats.streakCurrent;
        var daysMeditated = _getDaysMeditated(localAllStats.audioCompleted);
        var lastFiveDays = List.generate(
          5,
          (index) => DateTime.now().subtract(Duration(days: index)),
        );

        return Column(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedSwitcher(
              key: _animatedSwitcherKey,
              duration: const Duration(milliseconds: 500),
              transitionBuilder: (Widget child, Animation<double> animation) {
                return FadeTransition(
                  opacity: animation,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.8, end: 1.0).animate(
                      CurvedAnimation(
                        parent: animation,
                        curve: Curves.easeOutBack,
                      ),
                    ),
                    child: child,
                  ),
                );
              },
              // Read with the caption below as one phrase, "5 day streak".
              child: ExcludeSemantics(
                key: ValueKey<int>(streak),
                child: Text(
                  streak.toString(),
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                    fontFamily: googleSans,
                    fontSize: 100,
                    fontWeight: FontWeight.w400,
                  ),
                  textAlign: TextAlign.left,
                ),
              ),
            ),
            Text(
              AppLocalizations.of(context)!.dayStreak,
              semanticsLabel:
                  '$streak ${AppLocalizations.of(context)!.dayStreak}',
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                fontFamily: googleSans,
                fontSize: 40,
                fontWeight: FontWeight.w400,
                height: 1,
                color: context.brandAccent,
              ),
              textAlign: TextAlign.left,
            ),
            const SizedBox(height: 24),
            AnimatedSwitcher(
              duration: const Duration(seconds: 1),
              child: _buildDayLettersAndIcons(
                lastFiveDays,
                daysMeditated,
                key: ValueKey(daysMeditated.join()),
              ),
            ),
            const SizedBox(height: 24),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16.0),
              child: Text(
                AppLocalizations.of(context)!.dailyPracticeMessage,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                  fontFamily: googleSans,
                  fontSize: 16,
                  fontWeight: FontWeight.w400,
                  height: 1.3,
                ),
              ),
            ),
            const SizedBox(height: 40),
          ],
        );
      },
    );
  }

  List<String> _getDaysMeditated(List<LocalAudioCompleted>? audioCompleted) {
    return audioCompleted
            ?.map(
              (audio) => DateTime.fromMillisecondsSinceEpoch(
                audio.timestamp,
              ).toIso8601String().split('T')[0],
            )
            .toList() ??
        [];
  }

  List<String> _getDaysWithStreakFreeze(LocalAllStats stats) {
    return stats.freezeUsageDates
        .map(
          (timestamp) => DateTime.fromMillisecondsSinceEpoch(
            timestamp,
          ).toIso8601String().split('T')[0],
        )
        .toList();
  }

  Widget _buildDayLettersAndIcons(
    List<DateTime> lastFiveDays,
    List<String> daysMeditated, {
    Key? key,
  }) {
    lastFiveDays = lastFiveDays.reversed.toList();

    final statsData = _showPriorStats && widget.priorStats != null
        ? widget.priorStats
        : ref.watch(statsProvider).value;
    var daysWithFreeze = statsData != null
        ? _getDaysWithStreakFreeze(statsData)
        : <String>[];

    var dayLetters = lastFiveDays.map((day) {
      switch (day.weekday) {
        case 1:
          return AppLocalizations.of(context)!.monday;
        case 2:
          return AppLocalizations.of(context)!.tuesday;
        case 3:
          return AppLocalizations.of(context)!.wednesday;
        case 4:
          return AppLocalizations.of(context)!.thursday;
        case 5:
          return AppLocalizations.of(context)!.friday;
        case 6:
          return AppLocalizations.of(context)!.saturday;
        case 7:
          return AppLocalizations.of(context)!.sunday;
        default:
          return '';
      }
    }).toList();

    return Row(
      key: key,
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(dayLetters.length, (index) {
        var day = lastFiveDays[index];
        var dayString = day.toIso8601String().split('T')[0];
        var isMeditated = daysMeditated.contains(dayString);
        var isFreeze = daysWithFreeze.contains(dayString);

        var isConsecutive =
            (isMeditated || isFreeze) &&
            (index > 0 &&
                    (daysMeditated.contains(
                          lastFiveDays[index - 1].toIso8601String().split(
                            'T',
                          )[0],
                        ) ||
                        daysWithFreeze.contains(
                          lastFiveDays[index - 1].toIso8601String().split(
                            'T',
                          )[0],
                        )) ||
                index < dayLetters.length - 1 &&
                    (daysMeditated.contains(
                          lastFiveDays[index + 1].toIso8601String().split(
                            'T',
                          )[0],
                        ) ||
                        daysWithFreeze.contains(
                          lastFiveDays[index + 1].toIso8601String().split(
                            'T',
                          )[0],
                        )));

        final l10n = AppLocalizations.of(context)!;
        // A lone weekday letter and an unlabelled icon told screen readers
        // nothing; say the day and whether it counted.
        final daySemantics =
            '${DateFormat.EEEE(Localizations.localeOf(context).toString()).format(day)}, '
            '${isFreeze
                ? l10n.streakFreezeUsed
                : isMeditated
                ? l10n.dayMeditated
                : l10n.dayNotMeditated}';

        return Semantics(
          label: daySemantics,
          excludeSemantics: true,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  dayLetters[index],
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    fontFamily: googleSans,
                    fontSize: 14,
                    fontWeight: (isMeditated || isFreeze)
                        ? FontWeight.w600
                        : FontWeight.w500,
                    height: 1.2,
                    color: isFreeze
                        ? ColorConstants.graphite
                        : isMeditated
                        ? context.brandAccent
                        : ColorConstants.moon,
                  ),
                ),
                const SizedBox(height: 4),
                SizedBox(
                  width: 36,
                  height: 36,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: isConsecutive
                                ? Theme.of(context).colorScheme.onSurface
                                      .withValues(alpha: 0.12)
                                : Colors.transparent,
                            width: 2,
                          ),
                        ),
                      ),
                      if (isFreeze)
                        MeditoIcon(
                          assetName: MeditoIcons.snow,
                          size: 32,
                          color: ColorConstants.graphite,
                        )
                      else if (isMeditated)
                        MeditoIcon(
                          assetName: MeditoIcons.checkCircleSolid,
                          size: 32,
                          color: context.brandAccent,
                        )
                      else
                        _buildCircle(32, ColorConstants.moon),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      }),
    );
  }

  Widget _buildCircle(double size, Color colour) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(shape: BoxShape.circle, color: colour),
    );
  }

  Future<void> _dismissReminderPromptForever() async {
    await ref.read(reminderPromptDismissedProvider.notifier).dismissForever();
    if (mounted) {
      showSnackBar(
        context,
        AppLocalizations.of(context)!.reminderPromptDismissedMessage,
      );
    }
  }

  Widget _buildReminderPrompt() {
    // shouldShowReminderPromptProvider is false whenever reminders are on, so
    // this card only ever renders in the "off" state and vanishes on success.
    final shouldShow = ref.watch(shouldShowReminderPromptProvider);

    if (!shouldShow) {
      return const SizedBox.shrink();
    }

    final l10n = AppLocalizations.of(context)!;
    return SoftAskCard(
      title: l10n.dailyReminders,
      body: l10n.enableNotificationsBody,
      ctaLabel: _notificationsBlocked
          ? l10n.turnOnInSettings
          : l10n.turnOnReminders,
      onCta: _enableReminders,
      onSnooze: _snoozeReminderPrompt,
      onDismiss: _dismissReminderPromptForever,
    );
  }

  Future<void> _checkNotificationPermission() async {
    final status = await Permission.notification.status;
    if (mounted) {
      setState(() {
        _notificationsGranted = status.isGranted;
        _notificationsBlocked = status.isPermanentlyDenied;
      });
    }
  }

  /// Permission is permanently denied: explain, offer the phone's settings,
  /// and if they come back having granted it, finish enabling the reminder so
  /// they do not have to find this card and tap it a second time.
  ///
  /// Returns true if permission is now granted.
  Future<bool> _recoverBlockedPermission() async {
    final go = await showNotificationsBlockedDialog(context);
    if (!go) return false;

    final granted = await openSettingsAndAwaitPermission();
    if (!mounted) return false;

    setState(() {
      _notificationsGranted = granted;
      _notificationsBlocked = !granted;
    });

    if (!granted) return false;

    return true;
  }

  Future<void> _snoozeReminderPrompt() async {
    await ref.read(reminderPromptDismissedProvider.notifier).snooze();
  }

  /// Explain notification permission before opening the system prompt.
  Future<bool> _confirmPermissionPrompt() async {
    final proceed = await showNotificationPermissionPrimer(context);

    if (!proceed) {
      return false;
    }
    return true;
  }

  /// The same Morning / Evening / Night / Custom sheet as the Settings tile.
  /// Returns null when the sheet or custom picker is dismissed.
  Future<TimeOfDay?> _pickReminderTime() async {
    final choice = await showModalBottomSheet<ReminderChoice>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).bottomSheetTheme.backgroundColor,
      // Reminders are off whenever this card offers to turn them on, so the
      // sheet never shows its "Turn off" row here.
      builder: (_) => const ReminderOptionsSheet(current: null, enabled: false),
    );
    if (!mounted) return null;

    TimeOfDay? result;
    switch (choice) {
      case ReminderChoiceSlot(:final slot):
        result = slot.time;
      case ReminderChoiceCustom():
        final picked = await showTimePicker(
          context: context,
          initialTime: const TimeOfDay(hour: 7, minute: 0),
          initialEntryMode: TimePickerEntryMode.input,
        );
        if (picked != null) result = picked;
      case ReminderChoiceOff():
      case null:
        result = null;
    }

    return result;
  }

  Future<void> _enableReminders() async {
    try {
      // No system prompt is coming for these users — route them to settings
      // instead of raising a dialog that cannot appear. Done before the time
      // sheet so someone who won't grant permission never picks a time for
      // nothing; if they come back with it granted, the sheet follows.
      if (_notificationsBlocked) {
        final recovered = await _recoverBlockedPermission();
        if (!recovered || !mounted) return;
      }

      // Time first, permission second — same order as the Settings tile.
      // Replaces the old silent "same time tomorrow" default that the tile
      // had already dropped.
      final pick = await _pickReminderTime();
      if (pick == null || !mounted) return;
      final time = pick;

      if (!_notificationsGranted) {
        // Only worth asking when a system dialog is actually coming; if
        // permission is already granted this just adds a tap.
        final proceed = await _confirmPermissionPrompt();
        if (!proceed || !mounted) return;
      }

      final accepted = await PermissionHandler.requestNotificationPermission(
        context,
      );
      if (!accepted) {
        return;
      }
      if (!mounted) return;

      final prefs = ref.read(sharedPreferencesProvider);
      final service = DailyRemindersService(
        prefs: prefs,
        reminders: ref.read(reminderProvider),
      );
      await service.enableAt(time, l10n: AppLocalizations.of(context));
      await ref.read(reminderEnabledProvider.notifier).setEnabled(true);
      await ref.read(reminderTimeProvider.notifier).setTime(time);

      // No setState: reminderEnabledProvider flipping to true hides the card.
    } catch (e, s) {
      // Keep scheduling failures visible to diagnostics.
      AppLogger.e('END_SCREEN', 'Failed to enable daily reminders: $e', s);
    }
  }
}
