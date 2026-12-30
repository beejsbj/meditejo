import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/constants/constants.dart';
import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/providers/library/session_origin.dart';
import 'package:medito/providers/main_tab_provider.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/utils/utils.dart';
import 'package:medito/views/downloads/downloads_view.dart';
import 'package:medito/views/home/widgets/pinned/pinned_list_view.dart';
import 'package:medito/views/home/customise_home_layout_screen.dart';
import 'package:medito/views/pack/pack_view.dart';
import 'package:medito/views/settings/settings_screen.dart';
import 'package:medito/views/soundscape/sounds_sheet.dart';
import 'package:medito/views/stats/stats_screen.dart';
import 'package:medito/views/teacher/teacher_view.dart';
import 'package:medito/views/timer/timer_sheet.dart';
import 'package:medito/views/track/track_view.dart';
import 'package:medito/views/you/you_view.dart';
import 'package:url_launcher/url_launcher.dart';

extension SanitisePath on String {
  String sanitisePath() => replaceFirst('/', '');
}

final navigatorKey = GlobalKey<NavigatorState>();

/// The tab a link such as `meditejo://library` opens; `search` is Explore with
/// the cursor in its field. Null for anything else: You is a page, and Sounds
/// a sheet ([opensSoundsSheet]), not tabs.
MainTab? tabForLink(String type) => switch (type) {
  TypeConstants.tabHome => MainTab.home,
  TypeConstants.tabExplore || TypeConstants.tabSearch => MainTab.explore,
  TypeConstants.tabLibrary => MainTab.library,
  TypeConstants.tabSettings => MainTab.settings,
  _ => null,
};

/// Whether a link opens the Sounds sheet: `meditejo://sounds`, which chose
/// the Sounds tab while there was one (until 2026-11-10), and `route` links that name it.
bool opensSoundsSheet(String type, List<String> values) =>
    type == TypeConstants.sounds ||
    (type == TypeConstants.route && values.contains(TypeConstants.sounds));

/// The route name of course [id]'s page.
String coursePageRouteName(String id) => '/packs/$id';

/// Source repositories supply track/pack IDs; navigation does not resolve media.
///
/// Opening a track says where from: [courseId] is the course the user is
/// working through, and null (the default) is a surface with none, such as
/// search, a library row, a teacher page or a link, which forgets the course
/// the session was last opened from.
Future<void> handleNavigation(
  String? type,
  List<String?> ids,
  BuildContext context, {
  WidgetRef? ref,
  VoidCallback? onNavigationComplete,
  String? sourceRouteName,
  String? timerSource,
  String? courseId,
  int occurrenceOrdinal = 0,
  bool fromStart = false,
}) async {
  final values = ids.whereType<String>().where((id) => id.isNotEmpty).toList();
  if (type == null) return;
  final tab = tabForLink(type);
  if (tab != null) {
    final container = ref != null
        ? null
        : ProviderScope.containerOf(context, listen: false);
    // Close whatever is on top of the tabs, then show the one asked for.
    navigatorKey.currentState?.popUntil((route) => route.isFirst);
    if (ref != null) {
      ref.read(mainTabProvider.notifier).select(tab);
      if (type == TypeConstants.tabSearch) {
        ref.read(exploreFocusRequestProvider.notifier).request();
      }
    } else {
      container!.read(mainTabProvider.notifier).select(tab);
      if (type == TypeConstants.tabSearch) {
        container.read(exploreFocusRequestProvider.notifier).request();
      }
    }
    onNavigationComplete?.call();
    return;
  }
  if (opensSoundsSheet(type, values)) {
    // Sounds is a sheet over Home, whatever was open.
    final tabs = ref != null
        ? ref.read(mainTabProvider.notifier)
        : ProviderScope.containerOf(
            context,
            listen: false,
          ).read(mainTabProvider.notifier);
    navigatorKey.currentState?.popUntil((route) => route.isFirst);
    tabs.select(MainTab.home);
    onNavigationComplete?.call();
    final host = navigatorKey.currentContext ?? context;
    // On the next frame, and not awaited: a Sounds sheet this link has just
    // closed has let go of the mixer by then, and the link is handled once
    // the sheet is on its way up.
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (host.mounted) unawaited(showSoundsSheet(host));
      })
      ..scheduleFrame();
    return;
  }
  Widget? page;
  // The Timer is not a page: it opens as the Customize sheet over wherever
  // the user is.
  var timer = false;
  var timerOpenEnded = false;
  if (type == TypeConstants.tabYou) {
    // The old You tab's link: the You page, alone over the tabs.
    navigatorKey.currentState?.popUntil((route) => route.isFirst);
    page = const YouView();
  } else if (type.contains('track') && values.isNotEmpty) {
    if (values.first != kLegacyTimerTrackId && context.mounted) {
      final store = ref != null
          ? ref.read(libraryStoreProvider)
          : ProviderScope.containerOf(
              context,
              listen: false,
            ).read(libraryStoreProvider);
      await noteSessionOrigin(
        store,
        values.first,
        courseId,
        occurrenceOrdinal: occurrenceOrdinal,
      );
      if (!context.mounted) return;
    }
    timer = values.first == kLegacyTimerTrackId;
    page = timer
        ? null
        : TrackView(
            trackId: values.first,
            occurrenceCourseId: courseId,
            occurrenceOrdinal: occurrenceOrdinal,
            fromStart: fromStart,
            // The page it opens over (a course's), so its course line can
            // go back to it rather than open it again.
            openedOver: context.mounted
                ? ModalRoute.of(context)?.settings.name
                : null,
          );
  } else if (type == TypeConstants.teacher && values.isNotEmpty) {
    page = TeacherView(teacherId: values.first);
  } else if (type.contains('pack') && values.isNotEmpty) {
    final index = type.contains('pack3')
        ? 2
        : type.contains('pack2')
        ? 1
        : 0;
    if (index >= values.length) return;
    // Medito's favourites "pack" is now the list of pins (#79).
    page = values[index] == 'favorites'
        ? const PinnedListView()
        : PackView(id: values[index]);
  } else if (type == TypeConstants.url || type == TypeConstants.link) {
    if (values.isEmpty) return;
    final uri = Uri.tryParse(values.last);
    if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    return;
  } else if (type.contains('settings')) {
    page = SettingsScreen();
  } else if (type == TypeConstants.email && values.isNotEmpty) {
    await launchEmailSubmission(values.first);
    return;
  } else if (type == TypeConstants.flow && values.contains('downloads')) {
    page = const DownloadsView();
  } else if (type == TypeConstants.route) {
    if (values.contains(TypeConstants.customiseHomeLayout)) {
      page = const CustomiseHomeLayoutScreen();
    } else if (values.any((id) => id.startsWith(RouteConstants.stats))) {
      page = StatsScreen(
        initialTabIndex: values.any((id) => id.contains(':history')) ? 1 : 0,
      );
    } else if (values.contains(RouteConstants.timer) ||
        values.contains(RouteConstants.stopwatch)) {
      timer = true;
      timerOpenEnded = values.contains(RouteConstants.stopwatch);
    }
  }
  if (timer) {
    final host = navigatorKey.currentContext ?? context;
    if (!host.mounted) return;
    await showTimerSheet(host, openEnded: timerOpenEnded);
    if (ref != null && context.mounted) {
      ref.read(statsProvider.notifier).refresh();
    }
    return;
  }
  if (page == null) return;
  await navigatorKey.currentState?.push<void>(
    MaterialPageRoute(
      builder: (_) => page!,
      // A course's page is named for it: an episode opened over it knows.
      settings: page is PackView
          ? RouteSettings(name: coursePageRouteName(page.id))
          : null,
    ),
  );
  if (ref != null && context.mounted) {
    ref.read(statsProvider.notifier).refresh();
  }
  onNavigationComplete?.call();
}
