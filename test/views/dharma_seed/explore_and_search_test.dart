import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/providers/main_tab_provider.dart';
import 'package:medito/services/dhammatalks/dhammatalks_catalogue.dart';
import 'package:medito/services/dhammatalks/dhammatalks_ids.dart';
import 'package:medito/services/dhammatalks/dhammatalks_source.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/views/explore/widgets/explore_view.dart';
import 'package:medito/views/teacher/teacher_view.dart';
import 'package:medito/services/library/library_database.dart';

import '../../helpers/dhammatalks_fixtures.dart';
import '../../helpers/dharma_seed_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Explore', () {
    testWidgets('lists courses, teachers and the latest guided practice', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());

      expect(find.text('Courses'), findsOneWidget);
      // Courses are a sideways strip: the later ones are built off to the
      // right.
      expect(find.text('Mixed Weekend'), findsOneWidget);
      expect(find.text('Jhana Retreat', skipOffstage: false), findsOneWidget);
      expect(find.text('Teachers'), findsOneWidget);
      expect(find.text('Rob Burbea'), findsOneWidget);
      // With no chip, practice leads (decision 11).
      expect(find.text('Latest talks'), findsNothing);
      expect(find.text('Latest guided practice'), findsOneWidget);
    });

    testWidgets('Practice narrows to guided practice, and clears on a second '
        'tap', (tester) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());
      // The search field and suggestions take room the lists used to have.
      tester.view.physicalSize = const Size(430, 2400);

      await tester.tap(find.byKey(const ValueKey('explore_chip_practice')));
      await DharmaSeedTestApp.settle(tester);

      expect(find.text('Latest guided practice'), findsOneWidget);
      expect(find.text('Dharma Talks Winter'), findsNothing); // a Talks course
      expect(find.text('Jhana Retreat'), findsOneWidget);
      expect(find.text('Settling'), findsOneWidget); // a guided meditation
      expect(find.text('Jhana basics'), findsNothing); // a talk

      await tester.tap(find.byKey(const ValueKey('explore_chip_practice')));
      await DharmaSeedTestApp.settle(tester);
      // Cleared: the Talks course is back.
      expect(find.text('Dharma Talks Winter'), findsOneWidget);
    });

    testWidgets('Talks shows talks, Q & A and untyped recordings', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());

      await tester.tap(find.byKey(const ValueKey('explore_chip_talks')));
      await DharmaSeedTestApp.settle(tester);

      expect(find.text('Latest talks'), findsOneWidget);
      expect(find.text('Dharma Talks Winter'), findsOneWidget);
      expect(find.text('Jhana Retreat'), findsNothing); // mostly practice
      expect(find.text('Winter questions'), findsOneWidget);
      expect(find.text('Untyped talk about jhana'), findsOneWidget);
      expect(find.text('Settling'), findsNothing);
    });

    testWidgets('what is saved keeps its place: a course shows a tick, and '
        'there is no Saved teachers strip', (tester) async {
      final app = await DharmaSeedTestApp.create(tester);
      await tester.runAsync(() async {
        await app.source.setSaved('ds-retreat-200', saved: true);
        await app.source.setSaved('ds-teacher-2', saved: true);
      });
      await app.pump(tester, const ExploreView());

      // Saved teachers live in Library › Teachers; here the teacher stays
      // among the others.
      expect(find.text('Saved teachers'), findsNothing);
      expect(find.text('In your library'), findsNothing);
      expect(find.text('Teachers'), findsOneWidget);
      expect(find.text('Leigh Brasington', skipOffstage: false), findsWidgets);
      expect(
        tester.getTopLeft(find.text('Teachers')).dy,
        lessThan(
          tester
              .getTopLeft(
                find.text('Leigh Brasington', skipOffstage: false).first,
              )
              .dy,
        ),
      );
      // The saved course is in the strip in its own place, by date like the
      // rest (newest first), with a tick for "+".
      final strip = [
        for (final id in [300, 200, 100])
          tester
              .getTopLeft(
                find.byKey(
                  ValueKey('pack_ds-retreat-$id'),
                  skipOffstage: false,
                ),
              )
              .dx,
      ];
      expect(strip[0], lessThan(strip[1]));
      expect(strip[1], lessThan(strip[2]));
      final saved = find.byKey(
        const ValueKey('add_to_library_ds-retreat-200'),
        skipOffstage: false,
      );
      expect(tester.widget<IconButton>(saved).tooltip, 'In library');
      expect(
        find.descendant(
          of: saved,
          matching: find.byIcon(
            Icons.check_circle_rounded,
            skipOffstage: false,
          ),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<IconButton>(
              find.byKey(
                const ValueKey('add_to_library_ds-retreat-300'),
                skipOffstage: false,
              ),
            )
            .tooltip,
        'Add to library',
      );
    });

    testWidgets('adding a course flips its "+" to a tick and moves nothing', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());
      List<Offset> strip() => [
        for (final id in [300, 200, 100])
          tester.getTopLeft(
            find.byKey(ValueKey('pack_ds-retreat-$id'), skipOffstage: false),
          ),
      ];
      final before = strip();
      final add = find.byKey(const ValueKey('add_to_library_ds-retreat-300'));
      expect(tester.widget<IconButton>(add).tooltip, 'Add to library');

      await tester.tap(add);
      await DharmaSeedTestApp.settle(tester);

      expect(
        await tester.runAsync(() => app.source.isSaved('ds-retreat-300')),
        isTrue,
      );
      expect(tester.widget<IconButton>(add).tooltip, 'In library');
      expect(
        find.descendant(
          of: add,
          matching: find.byIcon(Icons.check_circle_rounded),
        ),
        findsOneWidget,
      );
      // Every card is where it was, the added one included.
      expect(strip(), before);
      expect(find.text('Saved teachers'), findsNothing);
      // Let the "Added" snackbar go.
      await tester.pump(const Duration(seconds: 6));
      await DharmaSeedTestApp.settle(tester);
    });

    testWidgets('before the first sync, a calm card explains', (tester) async {
      final app = await DharmaSeedTestApp.create(tester, seed: false);
      await app.pump(tester, const ExploreView());

      expect(find.text('The library is not synced yet'), findsOneWidget);
      expect(find.text('Courses'), findsNothing);
    });
  });

  group('Explore with a second catalogue', () {
    DhammatalksSource dhammatalks(DharmaSeedTestApp app) {
      final json = dhammatalksJson();
      // A talk both catalogues can answer a search for.
      (json['talks']! as List<Object?>).add([
        'e',
        '251101-jhana-and-breath',
        'Jhana and the Breath',
        '2025-11-01',
        '/Archive/y2025/251101_Jhana.mp3',
      ]);
      return DhammatalksSource(
        loadSnapshot: () async => DtCatalogue.fromJson(json),
        library: app.library,
      );
    }

    testWidgets('Explore merges both catalogues with no source chips', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(
        tester,
        const ExploreView(),
        dhammatalks: dhammatalks(app),
      );
      tester.view.physicalSize = const Size(430, 2400);
      await DharmaSeedTestApp.settle(tester);

      expect(find.byKey(const ValueKey('explore_chip_practice')), findsOne);
      for (final key in ['all', 'ds-', 'dt-']) {
        expect(find.byKey(ValueKey('explore_source_$key')), findsNothing);
      }
      // Both catalogues' courses and the Dhammatalks teacher; the archive is
      // on the teacher's page now, not here.
      expect(find.text('Mixed Weekend'), findsOneWidget);
      expect(find.text('Guided meditations'), findsOneWidget);
      expect(find.text('Thanissaro Bhikkhu'), findsOneWidget);
      expect(find.text('Talks by year'), findsNothing);
      expect(find.byKey(const ValueKey('explore_archive_strip')), findsNothing);
    });

    testWidgets('search is merged across sources', (tester) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(
        tester,
        const ExploreView(),
        dhammatalks: dhammatalks(app),
      );

      await tester.enterText(find.byType(TextField), 'jhana');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('Jhana basics'), findsOneWidget); // Dharma Seed
      expect(find.text('Jhana and the Breath'), findsOneWidget); // Dhammatalks
    });

    testWidgets(
      'Thanissaro\'s page has the archive, years closed until opened',
      (tester) async {
        final app = await DharmaSeedTestApp.create(tester);
        await app.pump(
          tester,
          const TeacherView(teacherId: dtTeacherId),
          dhammatalks: dhammatalks(app),
        );
        tester.view.physicalSize = const Size(430, 3000);
        await DharmaSeedTestApp.settle(tester);

        expect(find.text('Archive'), findsOneWidget);
        expect(find.text('Latest talks'), findsOneWidget);
        // Evening is shown; its years are closed rows with their counts.
        expect(find.byKey(const ValueKey('archive_dt-year-e-2025')), findsOne);
        expect(find.byKey(const ValueKey('archive_dt-year-e-2003')), findsOne);
        expect(
          find.byKey(const ValueKey('archive_dt-year-m-2026')),
          findsNothing,
        );
        // The snapshot is tiny, so the talk is among the latest too: it shows
        // once there, and a second time when its year is opened.
        expect(find.text('Samādhi & Mindfulness'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('archive_dt-year-e-2025')));
        await DharmaSeedTestApp.settle(tester);
        expect(find.text('Samādhi & Mindfulness'), findsNWidgets(2));

        // Closing it again takes the rows away.
        await tester.tap(find.byKey(const ValueKey('archive_dt-year-e-2025')));
        await DharmaSeedTestApp.settle(tester);
        expect(find.text('Samādhi & Mindfulness'), findsOneWidget);

        // Morning is a switch away.
        await tester.tap(find.text('Morning'));
        await DharmaSeedTestApp.settle(tester);
        expect(
          find.byKey(const ValueKey('archive_dt-year-e-2025')),
          findsNothing,
        );
        expect(find.byKey(const ValueKey('archive_dt-year-m-2026')), findsOne);

        // A year of the other section opens the same way.
        await tester.tap(find.byKey(const ValueKey('archive_dt-year-m-2026')));
        await DharmaSeedTestApp.settle(tester);
        expect(
          find.text('The Perfection of Equanimity'),
          findsNWidgets(2),
          reason: 'once in Latest talks, once in the opened year',
        );
      },
    );
  });

  group('Search (in Explore)', () {
    testWidgets('consumes a search focus request made before mount', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const SizedBox.shrink());
      final container = ProviderScope.containerOf(
        tester.element(find.byType(MaterialApp)),
      );
      container.read(exploreFocusRequestProvider.notifier).request();
      await app.pump(tester, const ExploreView());
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.focusNode!.hasFocus, isTrue);
      expect(container.read(exploreFocusRequestProvider), 0);
      // A consumed request must not reopen the keyboard on a later mount.
      await app.pump(tester, const SizedBox.shrink());
      await app.pump(tester, const ExploreView());
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isFalse,
      );
    });

    testWidgets('nothing typed browses; typing swaps in grouped results, '
        'debounced; clearing browses again', (tester) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());

      expect(
        find.byKey(const ValueKey('explore_search_field')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('explore_chip_practice')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('suggestion_metta')), findsOneWidget);
      expect(find.text('Mixed Weekend'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'jhana');
      await tester.pump(const Duration(milliseconds: 100));
      // Still browsing: the 400 ms pause has not passed.
      expect(
        find.byKey(const ValueKey('explore_chip_practice')),
        findsOneWidget,
      );
      await tester.pump(const Duration(milliseconds: 400));
      await DharmaSeedTestApp.settle(tester);
      expect(find.byKey(const ValueKey('explore_chip_practice')), findsNothing);
      expect(find.text('Talks'), findsOneWidget);
      expect(find.text('Jhana basics'), findsOneWidget);

      await tester.tap(find.byTooltip('Clear search'));
      await DharmaSeedTestApp.settle(tester);
      expect(
        find.byKey(const ValueKey('explore_chip_practice')),
        findsOneWidget,
      );
      expect(find.text('Mixed Weekend'), findsOneWidget);
    });

    testWidgets('the library\'s own items come before Dharma Seed', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await tester.runAsync(
        () => app.libraryDb.upsertCourse(
          LibCoursesCompanion.insert(
            id: 'lib-course-zzz',
            origin: 'feed',
            title: 'Zebra jhana notes',
            createdAt: DateTime(2026, 10, 1),
          ),
        ),
      );
      await app.pump(tester, const ExploreView());
      await tester.enterText(find.byType(TextField), 'jhana');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);

      final own = tester.getTopLeft(find.text('Zebra jhana notes')).dy;
      final catalogue = tester.getTopLeft(find.text('Jhana Retreat')).dy;
      expect(own, lessThan(catalogue));
    });

    testWidgets('renamed library titles match and replace source titles', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await tester.runAsync(() async {
        await app.source.setSaved('ds-retreat-200', saved: true);
        await app.library.setTitle('ds-retreat-200', 'My custom course');
        await app.library.add(
          const LibraryDraft(
            sourceId: 'lib-track-renamed',
            kind: LibraryKind.single,
            title: 'Original recording',
          ),
        );
        await app.library.setTitle('lib-track-renamed', 'My custom recording');
      });
      await app.pump(tester, const ExploreView());
      await tester.enterText(find.byType(TextField), 'custom');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('My custom course'), findsOneWidget);
      expect(find.text('My custom recording'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'winter');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('My custom course'), findsOneWidget);
      expect(find.text('Dharma Talks Winter'), findsNothing);
    });

    testWidgets('suggestions run the search when tapped', (tester) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());
      final jhana = find.byKey(const ValueKey('suggestion_jhana'));
      await tester.ensureVisible(jhana);
      await tester.tap(jhana);
      await DharmaSeedTestApp.settle(tester);
      expect(find.widgetWithText(TextField, 'jhana'), findsOneWidget);
      expect(find.text('Jhana basics'), findsOneWidget);
    });

    testWidgets('opens on suggestions that run the search when tapped', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());

      for (final term in searchSuggestions) {
        expect(find.byKey(ValueKey('suggestion_$term')), findsOneWidget);
      }
      final metta = find.byKey(const ValueKey('suggestion_metta'));
      await tester.ensureVisible(metta);
      await tester.tap(metta);
      await DharmaSeedTestApp.settle(tester);

      expect(find.widgetWithText(TextField, 'metta'), findsOneWidget);
    });

    testWidgets('groups teachers, courses and talks in that order', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await tester.runAsync(
        () => app.db.upsertTeacherRecords({
          7: {'name': 'Jhana Teacher', 'bio': '', 'photo': ''},
        }),
      );
      await app.pump(tester, const ExploreView());

      await tester.enterText(find.byType(TextField), 'jhana');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);

      final teachers = tester.getTopLeft(find.text('Teachers')).dy;
      final courses = tester.getTopLeft(find.text('Courses')).dy;
      final talks = tester.getTopLeft(find.text('Talks')).dy;
      expect(teachers, lessThan(courses));
      expect(courses, lessThan(talks));
      expect(find.text('Jhana Teacher'), findsOneWidget);
      expect(find.text('Jhana Retreat'), findsOneWidget);
      expect(find.text('Jhana basics'), findsOneWidget);
    });

    testWidgets('the length filter narrows talks only', (tester) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());
      await tester.enterText(find.byType(TextField), 'jhana');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);
      // 'Jhana basics' runs 60 minutes, the untyped talk 15.
      expect(find.text('Jhana basics'), findsOneWidget);
      expect(find.text('Untyped talk about jhana'), findsOneWidget);

      // Any, then the five buckets: the row scrolls, so bring each in view.
      final row = find.descendant(
        of: find.byKey(const ValueKey('length_filter')),
        matching: find.byType(Scrollable),
      );
      for (final key in [
        'length_any',
        'length_under10',
        'length_from10to20',
        'length_from20to30',
        'length_from30to45',
        'length_over45',
      ]) {
        await tester.scrollUntilVisible(
          find.byKey(ValueKey(key)),
          100,
          scrollable: row,
        );
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: key);
      }
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('length_any')),
        -100,
        scrollable: row,
      );

      await tester.tap(find.byKey(const ValueKey('length_under10')));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('Jhana basics'), findsNothing);
      expect(find.text('Untyped talk about jhana'), findsNothing);
      expect(find.text('No results found for your search'), findsOneWidget);
      // The course is still there.
      expect(find.text('Jhana Retreat'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('length_from10to20')));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('Untyped talk about jhana'), findsOneWidget);
      expect(find.text('Jhana basics'), findsNothing);

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('length_over45')),
        100,
        scrollable: row,
      );
      await tester.ensureVisible(find.byKey(const ValueKey('length_over45')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('length_over45')));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('Jhana basics'), findsOneWidget);
      expect(find.text('Untyped talk about jhana'), findsNothing);

      // Tapping the chosen bucket again clears it.
      await tester.tap(find.byKey(const ValueKey('length_over45')));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('Untyped talk about jhana'), findsOneWidget);
    });

    testWidgets('a new query resets the length filter to Any', (tester) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());
      await tester.enterText(find.byType(TextField), 'jhana');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);

      await tester.tap(find.byKey(const ValueKey('length_under10')));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('Jhana basics'), findsNothing);

      await tester.enterText(find.byType(TextField), 'untyped');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);
      // The 15-minute talk shows: under-10 no longer applies.
      expect(find.text('Untyped talk about jhana'), findsOneWidget);
    });

    testWidgets('diacritics are searched, not stripped from the query', (
      tester,
    ) async {
      final app = await DharmaSeedTestApp.create(tester);
      await tester.runAsync(
        () => app.db.upsertTeacherRecords({
          8: {'name': 'Ñāṇavīra Thera', 'bio': '', 'photo': ''},
        }),
      );
      await app.pump(tester, const ExploreView());

      await tester.enterText(find.byType(TextField), 'Ñāṇavīra');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);

      expect(find.text('Ñāṇavīra Thera'), findsOneWidget);
    });

    testWidgets('nothing found says so', (tester) async {
      final app = await DharmaSeedTestApp.create(tester);
      await app.pump(tester, const ExploreView());
      await tester.enterText(find.byType(TextField), 'zzzz');
      await tester.pump(const Duration(milliseconds: 450));
      await DharmaSeedTestApp.settle(tester);
      expect(find.text('No results found for your search'), findsOneWidget);
      expect(find.text('Teachers'), findsNothing);
    });
  });
}
