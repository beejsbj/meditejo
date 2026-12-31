import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/providers/home/continue_provider.dart';
import 'package:medito/providers/shared_preference/shared_preference_provider.dart';
import 'package:medito/services/audio/native_cue_controller.dart';
import 'package:medito/utils/pending_end_screen.dart';
import 'package:medito/views/end_screen/end_screen_view.dart';
import 'package:medito/providers/main_tab_provider.dart';
import 'package:medito/views/bottom_navigation/bottom_navigation_bar_view.dart';
import 'package:medito/views/library/library_view.dart';
import 'package:medito/views/home/home_view.dart';
import 'package:medito/views/settings/settings_screen.dart';
import 'package:medito/models/soundscape/synth.dart';
import 'package:medito/providers/soundscape/soundscape_provider.dart';
import 'package:medito/views/soundscape/sounds_view.dart';

import '../../helpers/dharma_seed_app.dart';
import '../../helpers/library_app.dart';
import '../../helpers/soundscape_fakes.dart';

void main() {
  Future<ProviderContainer> pump(
    WidgetTester tester, {
    Map<String, int> savedPrefs = const {},
  }) async {
    // Settings' reminder row asks for the notification permission's
    // status.
    const permissions = MethodChannel(
      'flutter.baseflow.com/permissions/methods',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(permissions, (_) async => 1);
    addTearDown(() => messenger.setMockMethodCallHandler(permissions, null));
    final app = await LibraryTestApp.create(tester);
    await tester.runAsync(() async {
      for (final entry in savedPrefs.entries) {
        await app.prefs.setInt(entry.key, entry.value);
      }
    });
    await app.pump(
      tester,
      // Still, so Home's mark lets the frames settle.
      Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: const BottomNavigationBarView(),
        ),
      ),
      overrides: [
        continueItemsProvider.overrideWith((ref) async => []),
        ...soundscapeTestOverrides(FakeSoundscapeEngine()),
      ],
    );
    return ProviderScope.containerOf(
      tester.element(find.byType(BottomNavigationBarView)),
    );
  }

  Future<void> settle(WidgetTester tester) =>
      DharmaSeedTestApp.settle(tester, rounds: 2);

  bool onScreen(WidgetTester tester, Type type) =>
      find.byType(type).hitTestable().evaluate().isNotEmpty;

  testWidgets('Home catches an Android end after its first null read', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final channel = NativeCueController.channel;
    NativeCueController.listenForTerminalChanges();
    addTearDown(() {
      channel.setMethodCallHandler(null);
      messenger.setMockMethodCallHandler(channel, null);
      PendingEndScreen.readTerminal = null;
    });
    final container = await pump(tester);
    final prefs = container.read(sharedPreferencesProvider);
    const request = PlaybackRequest(
      trackId: 'talk',
      fileId: 'file',
      title: 'Talk',
      description: '',
      coverUrl: '',
      remoteUrl: '',
      duration: 600000,
      hasBackgroundSound: false,
    );
    await PendingEndScreen.start(prefs, request, null);
    final id = PendingEndScreen.sessionIdFor(request)!;
    final saved = prefs.getString(PendingEndScreen.prefsKey)!;
    // A fresh engine has the saved request but no live player or Pigeon client.
    await PendingEndScreen.clear(prefs);
    await prefs.setString(PendingEndScreen.prefsKey, saved);
    int? terminal;
    var reads = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'terminalTime');
      expect(call.arguments, id);
      reads++;
      return terminal;
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(reads, 1);
    expect(find.byType(EndScreenView), findsNothing);

    terminal = DateTime.now().millisecondsSinceEpoch;
    Future<void> signal() => messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('terminalChanged'),
      ),
      (_) {},
    );
    await signal();
    await signal();
    await tester.idle();
    expect(reads, greaterThan(1));
    expect(prefs.getString(PendingEndScreen.prefsKey), saved);
    // The app backgrounds again after push but before presentation.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(prefs.getString(PendingEndScreen.prefsKey), saved);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(find.byType(EndScreenView, skipOffstage: false), findsOneWidget);
    expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
    await signal();
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(EndScreenView, skipOffstage: false), findsOneWidget);
  });

  testWidgets('four tabs, and Sounds is not one of them', (tester) async {
    final container = await pump(tester);
    final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(bar.destinations, hasLength(4));
    expect(MainTab.values, hasLength(4));
    expect(
      find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('Sounds'),
      ),
      findsNothing,
    );
    expect(find.byType(SoundsView, skipOffstage: false), findsNothing);
    for (final label in ['Home', 'Explore', 'Library', 'Settings']) {
      expect(
        find.descendant(
          of: find.byType(NavigationBar),
          matching: find.text(label),
        ),
        findsOneWidget,
      );
    }

    // Each destination is its tab, in bar order.
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('Library'),
      ),
    );
    await settle(tester);
    expect(container.read(mainTabProvider), MainTab.library);
    expect(onScreen(tester, LibraryView), isTrue);

    await tester.tap(
      find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('Settings'),
      ),
    );
    await settle(tester);
    expect(container.read(mainTabProvider), MainTab.settings);
    expect(onScreen(tester, SettingsScreen), isTrue);
    // The settings themselves, and no stats: those are on the You page.
    expect(
      find.byKey(const ValueKey('settings_practice')).hitTestable(),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('you_stats_card')), findsNothing);
  });

  testWidgets('a cold start opens Home, even with another tab saved', (
    tester,
  ) async {
    // Keys an earlier build saved the last tab under: Sounds in that bar,
    // Library in this one.
    final container = await pump(
      tester,
      savedPrefs: const {'last_main_tab_index': 2, 'main_tab_layout': 3},
    );
    await settle(tester);
    expect(container.read(mainTabProvider), MainTab.home);
    expect(onScreen(tester, LibraryView), isFalse);
    expect(find.byType(BottomNavigationBarView), findsOneWidget);
  });

  Finder button() => find.byKey(const ValueKey('sounds_button'));

  testWidgets('the Sounds sheet opens from the floating button over the '
      'tabs; back closes it and stays on Home', (tester) async {
    final container = await pump(tester);
    await settle(tester);
    await tester.tap(button());
    await settle(tester);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(onScreen(tester, SoundsView), isTrue);
    expect(container.read(mainTabProvider), MainTab.home);
    // The tabs are still there, under it.
    expect(find.byType(NavigationBar), findsOneWidget);
    // The sheet covers the button.
    expect(button().hitTestable(), findsNothing);

    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(SoundsView), findsNothing);
    expect(container.read(mainTabProvider), MainTab.home);
    expect(find.byType(BottomNavigationBarView), findsOneWidget);
  });

  testWidgets('the Sounds button is on every tab, bottom right above the '
      'bar', (tester) async {
    final container = await pump(tester);
    await settle(tester);
    for (final tab in MainTab.values) {
      container.read(mainTabProvider.notifier).select(tab);
      await settle(tester);
      expect(button().hitTestable(), findsOneWidget, reason: tab.name);
      final rect = tester.getRect(button());
      final bar = tester.getRect(find.byType(NavigationBar));
      final screen = tester.getRect(find.byType(BottomNavigationBarView));
      expect(rect.bottom, lessThanOrEqualTo(bar.top), reason: tab.name);
      expect(rect.right, greaterThan(screen.width - 100), reason: tab.name);
    }
  });

  testWidgets('the Sounds button hides while the keyboard is up and under a '
      'page pushed over the tabs', (tester) async {
    await pump(tester);
    await settle(tester);
    expect(button(), findsOneWidget);

    tester.view.viewInsets = const FakeViewPadding(bottom: 800);
    addTearDown(tester.view.resetViewInsets);
    await settle(tester);
    expect(button(), findsNothing);
    tester.view.resetViewInsets();
    await settle(tester);
    expect(button(), findsOneWidget);

    // A player (any page) pushed over the tabs covers it.
    Navigator.of(
      tester.element(find.byType(HomeView)),
    ).push(MaterialPageRoute<void>(builder: (_) => const Scaffold())).ignore();
    await settle(tester);
    expect(button().hitTestable(), findsNothing);
  });

  testWidgets('while the mix plays on its own the button shows it', (
    tester,
  ) async {
    final container = await pump(tester);
    await settle(tester);
    final playing = find.byKey(const ValueKey('sounds_button_playing'));
    expect(playing, findsNothing);
    expect(tester.widget<FloatingActionButton>(button()).tooltip, 'Sounds');

    container.read(soundscapeProvider.notifier)
      ..clearMix()
      ..toggleSound(kSynthNoiseId);
    await settle(tester);
    expect(playing, findsOneWidget);
    expect(
      tester.widget<FloatingActionButton>(button()).tooltip,
      'Sounds, playing Noise',
    );

    container.read(soundscapeProvider.notifier).pause();
    await settle(tester);
    expect(playing, findsNothing);
  });
}
