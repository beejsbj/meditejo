import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/services/library/feed_parser.dart';
import 'package:medito/services/library/feed_refresher.dart';
import 'package:medito/services/library/lib_ids.dart';
import 'package:medito/views/library/episode_picker.dart';
import 'package:medito/views/library/import_view.dart';
import 'package:medito/views/library/lib_course_settings.dart';

import '../../helpers/dharma_seed_app.dart';
import '../../helpers/library_app.dart';
import '../../helpers/library_fixtures.dart';

const _url = 'https://example.org/course.rss?token=private';
final _course = libCourseIdFor(_url);
final _saved = libEpisodeId(_url, 'caf�');
const _feed = '''
<rss xmlns:itunes="http://itunes.example"><channel><title>Evening</title>
<item><title>Walking</title><guid>cafè</guid>
  <pubDate>Tue, 02 Jun 2026 12:00:00 GMT</pubDate><itunes:duration>20:01</itunes:duration>
  <enclosure url="https://example.org/old.mp3" type="audio/mpeg"/></item>
<item><title>Sitting</title><guid>café</guid>
  <pubDate>Mon, 01 Jun 2026 12:00:00 GMT</pubDate><itunes:duration>15:01</itunes:duration>
  <enclosure url="https://example.org/new.mp3" type="audio/mpeg"/></item>
<item><title>Unrelated</title><guid>other</guid>
  <pubDate>Sun, 31 May 2026 12:00:00 GMT</pubDate>
  <enclosure url="https://example.org/other.mp3" type="audio/mpeg"/></item>
</channel></rss>
''';

Future<void> _seed(LibraryHarness h, {required bool course}) async {
  final old = ParsedEpisode(
    guid: 'caf�',
    title: 'Saved sit',
    audioUrl: 'https://example.org/old.mp3',
    durationMs: 900000,
    publishedAt: DateTime.utc(2026, 6, 1),
    ordinal: 0,
  );
  if (course) {
    await h.lib.storeFeed(
      courseId: _course,
      feedUrl: _url,
      feed: ParsedFeed(title: 'Evening', episodes: [old]),
    );
    await h.store.add((await h.lib.draftFor(_course))!);
    await FeedRefresher(
      db: h.db,
      lib: h.lib,
      library: h.store,
      http: h.service.http,
    ).refreshAll(force: true);
  } else {
    await h.lib.storeEpisode(old, feedUrl: _url);
    await h.store.add((await h.lib.draftFor(_saved))!);
  }
  await h.db.savePosition(_saved, 42000, 900000, fileId: _saved);
}

Future<void> _tap(WidgetTester tester, String text) async {
  final target = find.text(text);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await DharmaSeedTestApp.settle(tester);
}

void main() {
  testWidgets(
    'saved feed comparison stays private and saves only on confirmation',
    (tester) async {
      final app = await LibraryTestApp.create(
        tester,
        routes: {_url: xmlResponse(_feed)},
      );
      final h = app.harness;
      await tester.runAsync(() => _seed(h, course: true));
      await app.pump(
        tester,
        Scaffold(body: LibCourseSettings(courseId: _course)),
      );

      await _tap(tester, 'Compare episodes');
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('private'), findsNothing);
      expect(find.text('Saved sit'), findsOneWidget);
      expect(find.text('Jun 1, 2026 · 15:00'), findsOneWidget);
      expect(find.text('Jun 1, 2026 · 15:01'), findsOneWidget);
      expect(find.text('Jun 2, 2026 · 20:01'), findsOneWidget);
      expect(find.text('Close'), findsOneWidget);
      await _tap(tester, 'Walking');
      expect(find.text('Save'), findsOneWidget);
      await tester.pageBack();
      await DharmaSeedTestApp.settle(tester);

      await _tap(tester, 'Compare episodes');
      await _tap(tester, 'Walking');
      await _tap(tester, 'Skip');
      await _tap(tester, 'Close');
      expect(
        (await tester.runAsync(() => h.db.trackById(_saved)))!.guid,
        'caf�',
      );

      await _tap(tester, 'Compare episodes');
      await _tap(tester, 'Sitting');
      h.web.routes[_url] = xmlResponse(
        _feed.replaceFirst('Walking', 'Walking 2'),
      );
      await _tap(tester, 'Save');
      expect(
        (await tester.runAsync(() => h.db.trackById(_saved)))!.guid,
        'caf�',
      );
      await _tap(tester, 'Retry');
      expect(find.text('Close'), findsOneWidget);
      await _tap(tester, 'Sitting');
      await _tap(tester, 'Save');
      await tester.runAsync(() async {
        expect((await h.db.trackById(_saved))!.guid, 'café');
        expect((await h.db.positionOf(_saved))!.positionMs, 42000);
        expect(await h.db.trackById(libEpisodeId(_url, 'cafè')), isNull);
      });
    },
  );

  testWidgets(
    'a held single cannot bypass comparison and skipping imports safe episodes',
    (tester) async {
      final app = await LibraryTestApp.create(
        tester,
        routes: {_url: xmlResponse(_feed)},
      );
      final h = app.harness;
      await tester.runAsync(() => _seed(h, course: false));
      await app.pump(
        tester,
        const ImportView(initialText: _url),
        asRoute: true,
      );
      expect(find.byType(EpisodeComparison), findsOneWidget);
      await _tap(tester, 'Single');
      expect(find.byType(EpisodeComparison), findsNothing);
      final add = find.byKey(const ValueKey('import_add'));
      expect(tester.widget<FilledButton>(add).onPressed, isNull);
      await _tap(tester, 'Course');
      await _tap(tester, 'Skip');
      await _tap(tester, 'Add to library');
      await tester.runAsync(() async {
        expect((await h.db.trackById(_saved))!.guid, 'caf�');
        expect((await h.db.tracksOfCourse(_course)).single.guid, 'other');
      });
    },
  );

  testWidgets('identical candidates are visible but cannot be chosen', (
    tester,
  ) async {
    final tied = _feed
        .replaceFirst('Walking', 'Sitting')
        .replaceFirst('Tue, 02', 'Mon, 01')
        .replaceFirst('20:01', '15:01');
    final app = await LibraryTestApp.create(
      tester,
      routes: {_url: xmlResponse(tied)},
    );
    await tester.runAsync(() => _seed(app.harness, course: true));
    await app.pump(
      tester,
      Scaffold(body: LibCourseSettings(courseId: _course)),
    );
    await _tap(tester, 'Compare episodes');
    expect(find.text('Sitting'), findsNWidgets(2));
    expect(find.textContaining('Unavailable'), findsNWidgets(2));
    expect(
      find.byType(RadioListTile<int>),
      findsOneWidget,
      reason: 'only Skip',
    );
    expect(find.text('Close'), findsOneWidget);
  });
}
