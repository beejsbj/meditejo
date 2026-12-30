import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/models/pack/pack_model.dart';
import 'package:medito/views/dharma_seed/widgets/session_rows_sliver.dart';

import '../../helpers/dharma_seed_app.dart';

void main() {
  setUpAll(() async {
    final sans = FontLoader('Google Sans');
    for (final weight in ['Regular', 'Medium']) {
      sans.addFont(
        rootBundle.load('assets/fonts/google-sans/GoogleSans-$weight.ttf'),
      );
    }
    await sans.load();
  });

  for (final (width, scale, language) in const [
    (320.0, 2.0, 'en'),
    (360.0, 2.0, 'de'),
    (411.0, 1.0, 'en'),
  ]) {
    testWidgets(
      'numbered talks at $width dp with ${scale}x text in $language',
      (tester) async {
        final app = await DharmaSeedTestApp.create(tester);
        final locale = Locale(language);
        final words = await AppLocalizations.delegate.load(locale);
        final talks = [
          for (final id in [5, 6])
            PackItemsModel(
              type: TypeConstants.track,
              id: 'ds-talk-$id',
              title: 'A Practice of Kindness in Everyday Life, Talk 1$id',
              subtitle: 'Leigh Brasington · 50 min',
              path: '/tracks/ds-talk-$id',
            ),
        ];
        var opened = false;
        await app.pump(
          tester,
          Builder(
            builder: (context) => Localizations.override(
              context: context,
              locale: locale,
              child: MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(scale)),
                child: Scaffold(
                  body: CustomScrollView(
                    slivers: [
                      SessionRowsSliver(
                        items: talks,
                        onBeforeNavigate: () => opened = true,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          played: [for (final talk in talks) talk.id],
          downloaded: {for (final talk in talks) talk.id},
        );
        tester.view.physicalSize = Size(width, 900);
        await tester.pump();
        expect(tester.takeException(), isNull);

        for (final talk in talks) {
          final row = find.byKey(ValueKey('session_${talk.id}'));
          expect(tester.getSize(row).width, width);
          final title = find.text(talk.title);
          final paragraph = tester.renderObject<RenderParagraph>(title);
          expect(paragraph.textScaler.scale(16), 16 * scale);
          expect(paragraph.didExceedMaxLines, isFalse);
          // A Text widget can keep the full string even when the last digits
          // have been replaced with an ellipsis on screen.
          final digits = paragraph.getBoxesForSelection(
            TextSelection(
              baseOffset: talk.title.length - 2,
              extentOffset: talk.title.length,
            ),
          );
          expect(digits, isNotEmpty);
          for (final box in digits) {
            expect(box.right, lessThanOrEqualTo(paragraph.size.width + 0.5));
            expect(box.bottom, lessThanOrEqualTo(paragraph.size.height + 0.5));
          }

          final label = tester.getSemantics(title).label;
          expect(label, contains(talk.title));
          expect(label, contains(words.courseSessionDownloaded));
          expect(label, contains(words.completed));
          final add = find.byKey(ValueKey('add_to_library_${talk.id}'));
          final more = find.byKey(ValueKey('content_actions_${talk.id}'));
          expect(tester.getSemantics(add).tooltip, words.libraryAddToLibrary);
          expect(tester.getSemantics(more).tooltip, words.myCourseMore);
          if (scale == 1) {
            expect(
              tester.getCenter(add).dx,
              greaterThan(tester.getTopRight(title).dx),
            );
          } else {
            expect(
              tester.getCenter(add).dy,
              greaterThan(tester.getBottomLeft(title).dy),
            );
          }
        }

        await tester.tap(
          find.byKey(const ValueKey('add_to_library_ds-talk-5')),
        );
        await DharmaSeedTestApp.settle(tester);
        expect(
          await tester.runAsync(() => app.source.isSaved('ds-talk-5')),
          isTrue,
        );
        await tester.tap(
          find.byKey(const ValueKey('content_actions_ds-talk-6')),
        );
        await DharmaSeedTestApp.settle(tester);
        expect(
          find.byKey(const ValueKey('item_actions_sheet')),
          findsOneWidget,
        );
        expect(opened, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
