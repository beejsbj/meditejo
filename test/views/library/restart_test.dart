import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/providers/dharma_seed/dharma_seed_providers.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/providers/providers.dart';
import 'package:medito/services/home/continue_rules.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/youtube/youtube_ids.dart';
import 'package:medito/services/youtube/youtube_source.dart';
import 'package:medito/views/cues/customize_sheet.dart';
import 'package:medito/views/home/widgets/continue/continue_section.dart';
import 'package:medito/views/player/player_view.dart';
import 'package:medito/views/track/track_view.dart';

import '../../helpers/dharma_seed_app.dart';
import '../../helpers/library_app.dart';
import '../../helpers/soundscape_fakes.dart';
import '../../helpers/youtube_fake.dart';

class _NoDownloads extends AudioDownloaderProvider {
  @override
  Future<String?> getTrackPath(String fileName) async => null;
}

void main() {
  for (final home in [true, false]) {
    for (final dismiss in [true, false]) {
      final route = home ? 'Home' : 'track detail';
      final outcome = dismiss ? 'Customize dismissal' : 'a stream failure';
      testWidgets('$route Restart preserves 12:34 on $outcome', (tester) async {
        final app = await LibraryTestApp.create(tester);
        final id = ytVideoId(videoA);
        final store = app.harness.store;
        // Metadata is available. The extractor has no stream to return.
        final api = FakeYoutubeApi();
        final source = YoutubeSource(
          db: app.harness.db,
          library: store,
          api: api,
        );
        await tester.runAsync(() async {
          await source.storeVideo(video(videoA, seconds: 3600), resolved: true);
          await store.savePosition(id, 754000, 3600000, fileId: id);
        });
        final item = ContinueItem(
          trackId: id,
          path: '/tracks/$id',
          title: 'A quiet sit',
          group: LibraryGroup.practice,
          lastPlayed: DateTime(2026),
          resume: await tester.runAsync<ResumePoint?>(
            () => store.resumePoint(id),
          ),
        );
        await app.pump(
          tester,
          home
              ? Scaffold(
                  body: Center(child: ContinueTile(item: item)),
                )
              : TrackView(trackId: id),
          overrides: [
            youtubeAvailableProvider.overrideWithValue(true),
            youtubeSourceProvider.overrideWithValue(source),
            contentSourcesProvider.overrideWith((ref) => [source]),
            audioDownloaderProvider.overrideWith(_NoDownloads.new),
            audioStateProvider.overrideWith(AudioStateNotifier.new),
            ...soundscapeTestOverrides(FakeSoundscapeEngine()),
          ],
        );

        if (home) {
          await tester.longPress(find.byKey(ValueKey('continue_$id')));
          await DharmaSeedTestApp.settle(tester);
          await tester.tap(find.byKey(const ValueKey('continue_menu_restart')));
        } else {
          await tester.tap(find.byKey(const ValueKey('track_from_start')));
        }
        await DharmaSeedTestApp.settle(tester);
        expect(find.byType(CustomizeSheet), findsOneWidget);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(CustomizeSheet)),
          listen: false,
        );
        final pending = container.read(playerProvider)!;
        expect(pending.startPositionMs, 0);
        expect(pending.restart, isTrue);
        expect(api.audioCalls, isEmpty);
        expect(
          (await tester.runAsync(() => store.resumePoint(id)))?.positionMs,
          754000,
        );

        if (dismiss) {
          await tester.binding.handlePopRoute();
        } else {
          await tester.tap(find.widgetWithText(FilledButton, 'Start'));
        }
        await DharmaSeedTestApp.settle(tester);
        if (dismiss) {
          expect(api.audioCalls, isEmpty);
          expect(find.byType(PlayerView), findsNothing);
        } else {
          expect(api.audioCalls, [videoA]);
          expect(find.text('Retry'), findsOneWidget);
        }
        expect(container.read(playerProvider.notifier).positionSession, isNull);
        final saved = await tester.runAsync(() => store.resumePoint(id));
        expect(saved?.positionMs, 754000);
        expect(saved?.fileId, id);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    }
  }
}
