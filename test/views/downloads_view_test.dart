import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/constants/theme/app_theme.dart';
import 'package:medito/views/downloads/widgets/download_list_item.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/repositories/downloader/downloader_repository.dart';
import 'package:medito/repositories/track/track_repository.dart';
import 'package:medito/scaffold_messenger_key.dart';
import 'package:medito/views/downloads/downloads_view.dart';

Track _track(String id) => Track(
  id: id,
  title: 'Track $id',
  description: '',
  coverUrl: '',
  isPublished: true,
  hasBackgroundSound: false,
  voices: [
    TrackVoice(
      guideName: 'Will',
      audioFiles: [
        TrackAudioFile(
          id: 'file-$id',
          path: 'https://example.test/$id.mp3',
          duration: 600000,
        ),
      ],
    ),
  ],
);

class _FakeTrackRepository implements TrackRepository {
  _FakeTrackRepository(this.saved);

  List<Track> saved;
  bool rejectSave = false;
  Completer<void>? saving;

  @override
  Future<List<Track>> fetchTrackFromPreference() async => [...saved];

  @override
  Future<void> addTrackInPreference(List<Track> trackList) async {
    await saving?.future;
    if (rejectSave) throw StateError('Save failed');
    saved = [...trackList];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDownloaderRepository implements DownloaderRepository {
  final deleted = <String>[];

  @override
  Future<bool> isFileDownloaded(String name) async => true;

  @override
  Future<void> deleteDownloadedFile(String fileName) async =>
      deleted.add(fileName);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Covers show an endless loading shimmer in tests, so pumpAndSettle never
// settles; step past the dismiss/resize animations instead.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('download cards fit a narrow screen with larger text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en')],
          home: Builder(
            builder: (context) => Theme(
              data: appTheme(context, mode),
              child: MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.6)),
                child: Scaffold(
                  body: ReorderableListView(
                    padding: const EdgeInsets.all(20),
                    onReorderItem: (_, _) {},
                    children: const [
                      DownloadListItemWidget(
                        key: ValueKey('long-track'),
                        id: 'long-track',
                        title: 'A longer meditation title for a quiet evening',
                        subtitle: 'A guide with a longer name · 20 minutes',
                        coverUrl: '',
                        index: 0,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
    }

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(width: 280, child: DownloadListShimmer()),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  late _FakeTrackRepository tracks;
  late _FakeDownloaderRepository files;

  Future<void> pumpDownloads(WidgetTester tester) async {
    tracks = _FakeTrackRepository([_track('a'), _track('b')]);
    files = _FakeDownloaderRepository();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          trackRepositoryProvider.overrideWithValue(tracks),
          downloaderRepositoryProvider.overrideWithValue(files),
        ],
        child: MaterialApp(
          scaffoldMessengerKey: scaffoldMessengerKey,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en')],
          home: const DownloadsView(isRoot: true),
        ),
      ),
    );
    await _settle(tester);
  }

  Future<void> swipeAway(WidgetTester tester, String title) async {
    await tester.drag(find.text(title), const Offset(-600, 0));
    await _settle(tester);
  }

  testWidgets('swipe hides the row and Undo brings it back untouched', (
    tester,
  ) async {
    await pumpDownloads(tester);
    await swipeAway(tester, 'Track a');

    expect(find.text('Track a'), findsNothing);
    expect(find.text('Undo'), findsOneWidget);

    await tester.tap(find.text('Undo'));
    await _settle(tester);

    expect(find.text('Track a'), findsOneWidget);
    // Past the undo window nothing is deleted.
    await tester.pump(const Duration(seconds: 5));
    expect(files.deleted, isEmpty);
    expect(tracks.saved.map((t) => t.id), ['a', 'b']);
  });

  testWidgets('without Undo the download is deleted after the window', (
    tester,
  ) async {
    await pumpDownloads(tester);
    await swipeAway(tester, 'Track a');

    expect(files.deleted, isEmpty);
    await tester.pump(const Duration(seconds: 5));
    await _settle(tester);

    expect(files.deleted, ['a-file-a.mp3']);
    expect(tracks.saved.map((t) => t.id), ['b']);
    expect(find.text('Track a'), findsNothing);
    expect(find.text('Track b'), findsOneWidget);
  });

  testWidgets('a failed removal refreshes the list and permits retry', (
    tester,
  ) async {
    await pumpDownloads(tester);
    tracks.rejectSave = true;
    await swipeAway(tester, 'Track a');
    await tester.pump(const Duration(seconds: 5));
    await _settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('Something went wrong, please try again'), findsOneWidget);
    expect(find.text('Track a'), findsOneWidget);
    expect(files.deleted, isEmpty);
    tracks.rejectSave = false;
    await swipeAway(tester, 'Track a');
    // Finish the previous error's exit and the retry's entrance before
    // advancing past the four seconds that start at visibility.
    await _settle(tester);
    expect(find.text('Undo').hitTestable(), findsOneWidget);
    expect(files.deleted, isEmpty);
    await tester.pump(const Duration(seconds: 5));
    await _settle(tester);
    expect(files.deleted, ['a-file-a.mp3']);
    expect(tracks.saved.map((t) => t.id), ['b']);
  });

  testWidgets('a failed previous removal keeps the next Undo visible', (
    tester,
  ) async {
    await pumpDownloads(tester);
    tracks.rejectSave = true;
    await swipeAway(tester, 'Track a');
    await swipeAway(tester, 'Track b');
    // The first snackbar exits before the second one's entrance animation.
    // Stay within the four-second removal window and tap the actual action.
    await _settle(tester);
    expect(find.text('Undo').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Undo').hitTestable());
    await _settle(tester);
    await tester.pump(const Duration(seconds: 5));
    expect(files.deleted, isEmpty);
    expect(tracks.saved.map((t) => t.id), ['a', 'b']);
    expect(find.text('Track b'), findsOneWidget);
  });

  testWidgets('a failed save cannot queue an error ahead of a third Undo', (
    tester,
  ) async {
    await pumpDownloads(tester);
    tracks.rejectSave = true;
    await swipeAway(tester, 'Track a');
    await swipeAway(tester, 'Track b');
    tracks.rejectSave = false;
    await swipeAway(tester, 'Track a');
    await _settle(tester);
    await tester.tap(find.text('Undo').hitTestable());
    await _settle(tester);
    expect(find.text('Something went wrong, please try again'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(files.deleted, ['b-file-b.mp3']);
    expect(tracks.saved.single.id, 'a');
  });

  testWidgets('Undo retains its window behind queued feedback', (tester) async {
    await pumpDownloads(tester);
    final messenger = scaffoldMessengerKey.currentState!;
    messenger.showSnackBar(const SnackBar(content: Text('Earlier')));
    await _settle(tester);
    messenger.showSnackBar(const SnackBar(content: Text('Save error')));
    await swipeAway(tester, 'Track a');
    // Keep producing animation frames as the queued message enters.
    for (var i = 0; i < 5; i++) {
      await _settle(tester);
    }
    expect(files.deleted, isEmpty);
    await tester.tap(find.text('Undo').hitTestable());
    await tester.pump(const Duration(seconds: 5));
    expect(files.deleted, isEmpty);
    expect(tracks.saved.map((t) => t.id), ['a', 'b']);
  });

  testWidgets('a committed swipe stays hidden until the save completes', (
    tester,
  ) async {
    await pumpDownloads(tester);
    tracks.saving = Completer<void>();
    await swipeAway(tester, 'Track a');
    await swipeAway(tester, 'Track b');
    await _settle(tester);
    expect(find.text('Track a'), findsNothing);
    await tester.tap(find.text('Undo').hitTestable());
    await _settle(tester);
    expect(find.text('Track a'), findsNothing);
    expect(find.text('Track b'), findsOneWidget);
    expect(files.deleted, isEmpty);
    tracks.saving!.complete();
    await _settle(tester);
    expect(files.deleted, ['a-file-a.mp3']);
    expect(tracks.saved.single.id, 'b');
  });

  testWidgets('a superseded queued Undo yields to the latest swipe', (
    tester,
  ) async {
    await pumpDownloads(tester);
    final messenger = scaffoldMessengerKey.currentState!;
    messenger.showSnackBar(const SnackBar(content: Text('Earlier')));
    await _settle(tester);
    messenger.showSnackBar(const SnackBar(content: Text('Save error')));
    await swipeAway(tester, 'Track a');
    await swipeAway(tester, 'Track b');
    await _settle(tester);
    await tester.tap(find.text('Undo').hitTestable());
    await _settle(tester);
    await tester.pump(const Duration(seconds: 5));
    expect(files.deleted, ['a-file-a.mp3']);
    expect(tracks.saved.single.id, 'b');
  });

  testWidgets('losing Undo during its entrance restores the row', (
    tester,
  ) async {
    await pumpDownloads(tester);
    await tester.drag(find.text('Track a'), const Offset(-600, 0));
    for (var i = 0; i < 30 && find.text('Undo').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('Undo'), findsOneWidget);
    scaffoldMessengerKey.currentState!.removeCurrentSnackBar();
    await _settle(tester);
    expect(find.text('Track a'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(files.deleted, isEmpty);
  });

  testWidgets('a second swipe commits the first removal', (tester) async {
    await pumpDownloads(tester);
    await swipeAway(tester, 'Track a');
    await swipeAway(tester, 'Track b');
    await _settle(tester);

    expect(files.deleted, ['a-file-a.mp3']);
    expect(tracks.saved.map((t) => t.id), ['b']);

    await tester.pump(const Duration(seconds: 5));
    await _settle(tester);
    expect(files.deleted, ['a-file-a.mp3', 'b-file-b.mp3']);
    expect(tracks.saved, isEmpty);
  });
}
