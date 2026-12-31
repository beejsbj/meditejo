import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/strings/shared_preference_constants.dart';
import 'package:medito/models/cues/cue_settings.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/providers/background_sounds/background_sounds_notifier.dart';
import 'package:medito/providers/cues/cue_settings_provider.dart';
import 'package:medito/providers/player/audio_state_provider.dart';
import 'package:medito/providers/player/ios_audio_handler.dart';
import 'package:medito/providers/player/player_provider.dart';
import 'package:medito/repositories/downloader/downloader_repository.dart';
import 'package:medito/repositories/track/track_repository.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/src/audio_pigeon.g.dart' as pigeon;
import 'package:medito/views/downloads/downloads_view.dart';
import 'package:medito/views/library/library_view.dart';
import 'package:medito/views/player/player_view.dart';

import '../../helpers/dharma_seed_app.dart';
import '../../helpers/library_app.dart';

const _single = Track(
  id: 'ds-talk-2',
  title: 'Unsaved talk',
  description: '',
  coverUrl: '',
  isPublished: true,
  hasBackgroundSound: false,
  voices: [
    TrackVoice(
      audioFiles: [
        TrackAudioFile(
          id: 'file-2',
          path: 'https://example.invalid/talk.mp3',
          duration: 600000,
        ),
      ],
    ),
  ],
);

class _Files extends Fake implements DownloaderRepository {
  final onDisk = {'ds-talk-2-file-2.mp3'};

  @override
  Future<bool> isFileDownloaded(String name) async => onDisk.contains(name);

  @override
  Future<String?> getDownloadedFile(String fileName) async =>
      onDisk.contains(fileName) ? '/offline/$fileName' : null;

  @override
  Future<void> deleteDownloadedFile(String fileName) async {
    onDisk.remove(fileName);
  }
}

/// Widget tests use the non-Android engine. Keep the real player provider,
/// including its file lookup, and record what reaches the engine.
class _Engine extends Fake implements IosAudioHandler {
  String? path;
  bool played = false;

  @override
  Future<void> setUrl(
    String? downloadPath,
    PlaybackRequest request,
    pigeon.Track trackData,
  ) async => path = downloadPath;

  @override
  Future<void> play() async => played = true;

  @override
  Future<void> stop() async {}

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> setCustomRepeatMode(pigeon.RepeatMode mode) async {}

  @override
  Future<void> configureCues(
    CueSettings settings,
    PlaybackRequest request, {
    void Function(pigeon.Track track, int positionMs)? onRestart,
    void Function(pigeon.Track track, int positionMs)? onPausedSeek,
  }) async {}
}

class _SilentBackground extends BackgroundSoundsNotifier {
  @override
  void applyCueSettings(CueSettings settings) {}

  @override
  void playBackgroundSoundFromPref() {}

  @override
  void stopBackgroundSound() {}
}

void main() {
  late _Files files;

  Future<void> pumpLibrary(WidgetTester tester, LibraryTestApp app) async {
    files = _Files();
    await app.prefs.setString(
      SharedPreferenceConstants.downloads,
      jsonEncode([_single]),
    );
    const scope = CueScope(CueKind.talks);
    await CueSettingsStore(
      app.prefs,
    ).save(scope, const CueSettings(hideBeforePractice: true));
    await app.pump(
      tester,
      const LibraryView(),
      downloaded: null,
      overrides: [
        downloaderRepositoryProvider.overrideWithValue(files),
        trackRepositoryProvider.overrideWith(
          (ref) => TrackRepositoryImpl(ref: ref),
        ),
        audioStateProvider.overrideWith(AudioStateNotifier.new),
        cueScopeForRequestProvider.overrideWith((ref, request) async => scope),
        backgroundSoundsNotifierProvider.overrideWith(_SilentBackground.new),
      ],
    );
  }

  Future<void> openDownloads(WidgetTester tester) async {
    expect(
      find.byKey(const ValueKey('library_filter_downloads')),
      findsNothing,
    );
    await tester.tap(find.text('Go to Downloads'));
    await DharmaSeedTestApp.settle(tester);
    expect(find.byType(DownloadsView), findsOneWidget);
    expect(find.text(_single.title), findsOneWidget);
  }

  testWidgets('an empty library opens an unsaved recording for offline play', (
    tester,
  ) async {
    final app = await LibraryTestApp.create(tester);
    final engine = _Engine();
    iosAudioHandler = engine;
    await pumpLibrary(tester, app);
    expect(find.text('Your library is empty'), findsOneWidget);
    await openDownloads(tester);
    await tester.tap(find.text(_single.title));
    await DharmaSeedTestApp.settle(tester);
    expect(find.byType(PlayerView), findsOneWidget);
    expect(engine.path, '/offline/ds-talk-2-file-2.mp3');
    expect(engine.played, isTrue);
    expect(await tester.runAsync(app.harness.store.entries), isEmpty);
  });

  testWidgets('removing the last download preserves other saves and progress', (
    tester,
  ) async {
    final app = await LibraryTestApp.create(tester);
    final store = app.harness.store;
    await tester.runAsync(() async {
      await store.add(
        const LibraryDraft(
          sourceId: 'lib-track-a',
          kind: LibraryKind.single,
          title: 'Saved sit',
        ),
      );
      await store.savePosition('lib-track-a', 60000, 600000);
    });
    await pumpLibrary(tester, app);
    expect(find.text('Saved sit'), findsOneWidget);
    await openDownloads(tester);
    await tester.drag(find.text(_single.title), const Offset(-600, 0));
    await DharmaSeedTestApp.settle(tester);
    await tester.pump(const Duration(seconds: 5));
    await DharmaSeedTestApp.settle(tester);
    expect(files.onDisk, isEmpty);
    expect(
      jsonDecode(app.prefs.getString(SharedPreferenceConstants.downloads)!),
      isEmpty,
    );
    Navigator.of(tester.element(find.byType(DownloadsView))).pop();
    await DharmaSeedTestApp.settle(tester);
    expect(find.text('Go to Downloads'), findsNothing);
    expect(find.text('Saved sit'), findsOneWidget);
    expect(
      (await tester.runAsync(store.entries))!.single.sourceId,
      'lib-track-a',
    );
    final point = await tester.runAsync(() => store.resumePoint('lib-track-a'));
    expect(point!.positionMs, 60000);
  });
}
