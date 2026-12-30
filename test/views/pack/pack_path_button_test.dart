import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/strings/shared_preference_constants.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/models/models.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/providers/pack/pack_provider.dart';
import 'package:medito/providers/shared_preference/shared_preference_provider.dart';
import 'package:medito/scaffold_messenger_key.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/views/pack/widgets/pack_path_button.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/memory_session_store.dart';

class _FakePack extends Pack {
  _FakePack(this.model);
  final PackModel model;

  @override
  AsyncValue<PackModel> build({required String packId}) => AsyncData(model);
}

PackModel _pack(String id, String title, {int tracks = 3, int done = 1}) {
  return PackModel(
    id: id,
    title: title,
    items: List.generate(
      tracks,
      (i) => PackItemsModel(
        type: TypeConstants.track,
        id: '$id-$i',
        title: 'Session $i',
        path: '/tracks/$id-$i',
        isCompleted: i < done,
      ),
    ),
  );
}

void main() {
  late SharedPreferences prefs;
  late AppLocalizations l10n;
  late List<String> started;
  late List<String?> courses;
  late List<int> ordinals;
  late MemorySessionStore store;

  final sleep = _pack('sleep', 'Sleep', tracks: 7, done: 3);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
    started = [];
    courses = [];
    ordinals = [];
    store = MemorySessionStore();
  });

  Future<void> fakeStart(
    BuildContext context,
    WidgetRef ref, {
    required String trackId,
    required String path,
    String? courseId,
    int occurrenceOrdinal = 0,
  }) async {
    started.add(trackId);
    courses.add(courseId);
    ordinals.add(occurrenceOrdinal);
  }

  Future<void> pump(
    WidgetTester tester,
    PackModel pack, {
    List<PackModel> others = const [],
    List<Override> extra = const [],
  }) async {
    final packs = [pack, ...others]..sort((a, b) => a.id.compareTo(b.id));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          libraryStoreProvider.overrideWithValue(store),
          for (final p in packs)
            packProvider(packId: p.id).overrideWith(() => _FakePack(p)),
          ...extra,
        ],
        child: MaterialApp(
          scaffoldMessengerKey: scaffoldMessengerKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: PackPlayButton(pack: pack, onStartSession: fakeStart),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('an untouched pack says Start', (tester) async {
    await pump(tester, _pack('fresh', 'Fresh', done: 0));

    // A plain play disc: no ring, no word.
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.byKey(const ValueKey('play_progress')), findsNothing);
    expect(find.text(l10n.packStart), findsNothing);
    final handle = tester.ensureSemantics();
    expect(
      find.bySemanticsLabel(RegExp('^${l10n.packStart}: Session 0')),
      findsOneWidget,
    );
    handle.dispose();
  });

  testWidgets('Continue plays the next session and pins nothing', (
    tester,
  ) async {
    await pump(tester, sleep);

    final handle = tester.ensureSemantics();
    expect(
      find.bySemanticsLabel(
        '${l10n.packContinue}: Session 3. ${l10n.upNextProgress(3, 7)}',
      ),
      findsOneWidget,
    );
    // Resume is said by the icon, a ring of the sessions played around the
    // play disc, with the session's name beside it: the word is not shown.
    expect(find.text(l10n.packContinue), findsNothing);
    expect(find.byKey(const ValueKey('play_progress')), findsOneWidget);
    expect(find.byTooltip('${l10n.packContinue}: Session 3'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('play_title'))).data,
      'Session 3',
    );
    handle.dispose();

    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pumpAndSettle();

    expect(started, ['sleep-3']);
    // The session counts towards the course it was started from: the button
    // says so, and startSession writes it before the session starts.
    expect(courses, ['sleep']);
    // Home follows what is played; pinning is its own, deliberate action.
    expect(
      prefs.getStringList(SharedPreferenceConstants.pinnedCourseIds),
      isNull,
    );
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a finished pack offers Play again, from its first session', (
    tester,
  ) async {
    await pump(tester, _pack('done', 'Done', tracks: 2, done: 2));

    expect(
      find.byTooltip('${l10n.coursePlayAgain}: Session 0'),
      findsOneWidget,
    );
    expect(find.text('Session 0'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.replay_rounded));
    await tester.pumpAndSettle();

    expect(started, ['done-0']);
    expect(courses, ['done']);
  });

  testWidgets(
    'Play starts the unchecked repeat and replay starts the first copy',
    (tester) async {
      final course = _pack('yt-playlist-one', 'Repeated', tracks: 2, done: 2);
      final first = course.items.first;
      final repeat = first.copyWith(occurrenceOrdinal: 1, isCompleted: false);
      await pump(tester, course.copyWith(items: [...course.items, repeat]));
      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await tester.pumpAndSettle();
      expect(started.single, first.id);
      expect(courses.single, course.id);
      expect(ordinals.single, 1);
      await pump(
        tester,
        course.copyWith(
          items: [...course.items, repeat.copyWith(isCompleted: true)],
        ),
      );
      await tester.tap(find.byIcon(Icons.replay_rounded));
      await tester.pumpAndSettle();
      expect(started, [first.id, first.id]);
      expect(ordinals, [1, 0]);
    },
  );

  testWidgets('names no session until the places are read', (tester) async {
    // Sleep has 3 of 7 done: without its places it could say "Resume:
    // Session 3" and then turn to the session left partway. It waits.
    final places = Completer<Map<String, SavedPlace>>();
    await pump(
      tester,
      sleep,
      extra: [partialPlacesProvider.overrideWith((ref) => places.future)],
    );
    final handle = tester.ensureSemantics();
    expect(find.byTooltip(l10n.play), findsOneWidget);
    expect(find.byKey(const ValueKey('play_progress')), findsNothing);
    expect(find.textContaining('Session'), findsNothing);
    expect(find.bySemanticsLabel(l10n.play), findsOneWidget);
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    expect(started, isEmpty);

    places.complete({
      'sleep-5': SavedPlace(
        trackId: 'sleep-5',
        point: const ResumePoint(positionMs: 50000, durationMs: 300000),
        updatedAt: DateTime(2026, 10, 25),
      ),
    });
    await tester.pumpAndSettle();
    expect(find.byTooltip('${l10n.packContinue}: Session 5'), findsOneWidget);
    expect(find.text('Session 5'), findsOneWidget);
    handle.dispose();
  });

  test('not offered for packs that contain sub-packs', () {
    final nested = PackModel(
      id: 'nested',
      title: 'Nested',
      items: const [
        PackItemsModel(
          type: TypeConstants.pack,
          id: 'child',
          title: 'Child',
          path: '/packs/child',
        ),
      ],
    );
    // The page shows no Play bar for it.
    expect(PackPlayButton.isPlayable(nested), isFalse);
    expect(PackPlayButton.isPlayable(sleep), isTrue);
  });
}
