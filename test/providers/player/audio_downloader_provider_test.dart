import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/providers/audiobookshelf/abs_providers.dart'
    show absSourceProvider;
import 'package:medito/providers/library/library_providers.dart'
    show youtubeSourceProvider;
import 'package:medito/providers/meditation/download_track_provider.dart';
import 'package:medito/providers/player/download/audio_downloader_provider.dart';
import 'package:medito/providers/shared_preference/shared_preference_provider.dart';
import 'package:medito/repositories/downloader/downloader_repository.dart';
import 'package:medito/repositories/track/track_repository.dart';
import 'package:medito/services/soundscape/soundscape_store.dart';
import 'package:medito/utils/completed_tracks_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/stats_preferences_store.dart';

const _talk = PlaybackRequest(
  trackId: 'ds-talk-2',
  fileId: 'file-2',
  title: 'A talk',
  description: '',
  coverUrl: '',
  remoteUrl: 'https://example.test/talk.mp3',
  duration: 3600000,
  hasBackgroundSound: false,
);
const _name = 'ds-talk-2-file-2.mp3';

/// Like the real repository, only exposes a file after the transfer finishes.
class _Files extends Fake implements DownloaderRepository {
  final transfers = <String>[];
  final complete = <String>{};
  Completer<void>? transfer;
  Completer<void>? lookup;
  bool rejectDelete = false;

  @override
  Future<void> deleteDownloadedFile(String fileName) async {
    if (rejectDelete) throw StateError('cannot delete');
    complete.remove(fileName);
  }

  @override
  Future<void> downloadFile(
    String url, {
    required String fileName,
    void Function(int, int)? onReceiveProgress,
  }) async {
    if (complete.contains(fileName)) return;
    transfers.add(fileName);
    onReceiveProgress?.call(1, 4);
    await transfer?.future;
    complete.add(fileName);
  }

  @override
  Future<String?> getDownloadedFile(String fileName) async {
    final path = complete.contains(fileName) ? '/offline/$fileName' : null;
    await lookup?.future;
    return path;
  }
}

void main() {
  late _Files files;
  late StatsPreferencesStore store;
  late ProviderContainer container;
  late AudioDownloaderProvider downloader;

  AudioDownloaderState state() => container.read(audioDownloaderProvider);

  setUp(() async {
    files = _Files();
    store = StatsPreferencesStore.install({});
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(
          await SharedPreferences.getInstance(),
        ),
        absSourceProvider.overrideWith((_) => throw StateError('disconnected')),
        youtubeSourceProvider.overrideWith((_) => throw StateError('offline')),
        downloaderRepositoryProvider.overrideWithValue(files),
        trackRepositoryProvider.overrideWith(
          (ref) => TrackRepositoryImpl(ref: ref),
        ),
      ],
    );
    addTearDown(container.dispose);
    downloader = container.read(audioDownloaderProvider.notifier);
  });

  test('playback and repeat taps share one transfer through saving', () async {
    files.transfer = Completer<void>();
    final saving = Completer<void>();
    final release = Completer<void>();
    var writes = 0;
    store.onWrite = (_, _, persist) async {
      if (++writes == 1) saving.complete();
      await release.future;
      return persist();
    };

    final first = downloader.downloadTrackAudio(_talk);
    expect(await downloader.getTrackPath(_name), isNull);
    expect(state().audioDownloadState[_name], AudioDownloadState.downloading);
    expect(state().downloadingProgress[_name], 25);
    final duplicate = downloader.downloadTrackAudio(
      _talk.copyWith(remoteUrl: '${_talk.remoteUrl}?v=2'),
    );
    expect(duplicate, same(first));
    expect(files.transfers, [_name]);

    files.transfer!.complete();
    await saving.future;
    expect(await downloader.getTrackPath(_name), '/offline/$_name');
    expect(state().audioDownloadState[_name], AudioDownloadState.downloading);
    expect(downloader.downloadTrackAudio(_talk), same(first));
    expect(await container.read(downloadedTracksProvider.future), isEmpty);

    release.complete();
    await first;
    expect(state().audioDownloadState[_name], AudioDownloadState.downloaded);
    expect(state().downloadingProgress, isEmpty);
    expect(writes, 1);
    final tracks = await container.read(downloadedTracksProvider.future);
    expect(tracks.single.voices.single.audioFiles.single.id, _talk.fileId);
  });

  test('a reorder during a pending save keeps the new download', () async {
    for (final id in ['a', 'b']) {
      await downloader.downloadTrackAudio(
        _talk.copyWith(trackId: id, fileId: id),
      );
    }
    final saving = Completer<void>();
    final release = Completer<void>();
    store.onWrite = (_, _, persist) async {
      if (!saving.isCompleted) saving.complete();
      await release.future;
      return persist();
    };
    final download = downloader.downloadTrackAudio(_talk);
    await saving.future;
    final reorder = downloader.reorderDownloads(['b', 'a']);
    release.complete();
    await Future.wait([download, reorder]);

    await container.read(sharedPreferencesProvider).reload();
    final saved = await container
        .read(trackRepositoryProvider)
        .fetchTrackFromPreference();
    expect(saved.map((t) => t.id), ['b', 'a', _talk.trackId]);
  });

  test('a failed transfer releases its owner and progress for retry', () async {
    files.transfer = Completer<void>();
    final first = downloader.downloadTrackAudio(_talk);
    expect(downloader.downloadTrackAudio(_talk), same(first));
    final failure = StateError('interrupted');
    final failed = expectLater(first, throwsA(same(failure)));
    files.transfer!.completeError(failure);
    await failed;
    expect(state().audioDownloadState[_name], AudioDownloadState.download);
    expect(state().downloadingProgress, isEmpty);
    expect(await container.read(downloadedTracksProvider.future), isEmpty);

    files.transfer = null;
    await downloader.downloadTrackAudio(_talk);
    expect(files.transfers, [_name, _name]);
    expect(state().audioDownloadState[_name], AudioDownloadState.downloaded);
  });

  test('a failed metadata save can retry using the completed file', () async {
    store.onWrite = (_, _, _) async => false;
    await expectLater(downloader.downloadTrackAudio(_talk), throwsStateError);
    expect(await downloader.getTrackPath(_name), '/offline/$_name');
    expect(state().audioDownloadState[_name], AudioDownloadState.download);
    expect(state().downloadingProgress, isEmpty);
    expect(await container.read(downloadedTracksProvider.future), isEmpty);
    final repository = container.read(trackRepositoryProvider);
    expect(await repository.fetchTrackFromPreference(), isEmpty);

    store.onWrite = null;
    await downloader.downloadTrackAudio(_talk);
    expect(files.transfers, [_name]);
    expect(state().audioDownloadState[_name], AudioDownloadState.downloaded);
    expect(await container.read(downloadedTracksProvider.future), hasLength(1));
  });

  for (final id in ['yt-video-abc', 'abs-t-abc']) {
    test('a completed $id file can repair metadata offline', () async {
      final request = _talk.copyWith(trackId: id);
      files.complete.add('$id-file-2.audio');
      store.onWrite = (_, _, _) async => false;
      await expectLater(
        downloader.downloadTrackAudio(request),
        throwsStateError,
      );
      store.onWrite = null;
      await downloader.downloadTrackAudio(request);
      expect(files.transfers, isEmpty);
      final saved = await container.read(downloadedTracksProvider.future);
      expect(saved.single.id, id);
      expect(saved.single.voices.single.audioFiles.single.path, isEmpty);
    });
  }

  test('a failed reload bars rejected rows from subsequent edits', () async {
    store.onWrite = (_, _, _) async {
      store.failReads = true;
      return false;
    };
    await expectLater(downloader.downloadTrackAudio(_talk), throwsStateError);
    final repository = container.read(trackRepositoryProvider);
    await expectLater(repository.fetchTrackFromPreference(), throwsStateError);
    store.failReads = false;
    store.onWrite = null;
    await downloader.downloadTrackAudio(
      _talk.copyWith(trackId: 'b', fileId: 'b'),
    );
    expect((await repository.fetchTrackFromPreference()).single.id, 'b');
  });

  test('a failed save never resets an unrelated preference', () async {
    final prefs = container.read(sharedPreferencesProvider);
    await prefs.setString('unrelated', 'before');
    store.onWrite = (key, _, persist) async =>
        key.endsWith('.downloads') ? false : await persist();
    store.afterRead = () async {
      await prefs.setString('unrelated', 'after');
    };
    await expectLater(downloader.downloadTrackAudio(_talk), throwsStateError);
    final repository = container.read(trackRepositoryProvider);
    expect(await repository.fetchTrackFromPreference(), isEmpty);
    expect(prefs.getString('unrelated'), 'after');
  });

  test('a Sounds reload cannot erase a later acknowledged download', () async {
    final prefs = container.read(sharedPreferencesProvider);
    await prefs.setString(
      SoundscapeStore.sessionDefaultsKey,
      '{"practice":{"enabled":true,"selection":"mix","volume":0.5}}',
    );
    final reading = Completer<void>();
    final release = Completer<void>();
    store.afterRead = () async {
      if (!reading.isCompleted) reading.complete();
      await release.future;
    };
    store.onWrite = (key, _, persist) async {
      if (key.endsWith(SoundscapeStore.sessionDefaultsKey)) return false;
      return persist();
    };
    final migration = SoundscapeStore(prefs).migrateSessionDefaults();
    await reading.future;
    final first = downloader.downloadTrackAudio(_talk);
    await Future<void>.delayed(Duration.zero);
    release.complete();
    await Future.wait([migration, first]);
    await downloader.downloadTrackAudio(
      _talk.copyWith(trackId: 'b', fileId: 'b'),
    );
    await prefs.reload();
    final saved = await container
        .read(trackRepositoryProvider)
        .fetchTrackFromPreference();
    expect(saved.map((t) => t.id), [_talk.trackId, 'b']);
  });

  test('failed download recovery cannot race a completion write', () async {
    final receipts = CompletedTracksStorage(
      container.read(sharedPreferencesProvider),
    );
    final saving = Completer<void>();
    final release = Completer<void>();
    store.onWrite = (key, _, persist) async {
      if (key.endsWith(CompletedTracksStorage.completedTracksKey)) {
        expect(release.isCompleted, isTrue);
        return persist();
      }
      saving.complete();
      await release.future;
      return false;
    };
    final failed = expectLater(
      downloader.downloadTrackAudio(_talk),
      throwsStateError,
    );
    await saving.future;
    final write = receipts.addCompletedTrack({'id': 'a'});
    await Future<void>.delayed(Duration.zero);
    release.complete();
    await Future.wait([failed, write]);
    expect(await receipts.loadPendingTracks(), ['{"id":"a"}']);
  });

  test('episode removal waits for the old format to finish saving', () async {
    const id = 'lib-track-0123456789abcdef';
    final old = _talk.copyWith(trackId: id, fileId: id);
    files.transfer = Completer<void>();
    final saving = downloader.downloadTrackAudio(old);
    final removing = downloader.deleteTrackAudio('$id-$id.m4a', id);
    await Future<void>.delayed(Duration.zero);
    files.transfer!.complete();
    await Future.wait([saving, removing]);
    expect(await container.read(downloadedTracksProvider.future), isEmpty);
    expect(
      state().audioDownloadState['$id-$id.mp3'],
      AudioDownloadState.download,
    );
    expect(
      state().audioDownloadState['$id-$id.m4a'],
      AudioDownloadState.download,
    );
  });

  test('removal waits for the replacement and wins its final state', () async {
    files.transfer = Completer<void>();
    final saving = downloader.downloadTrackAudio(_talk);
    final removing = downloader.deleteTrackAudio(_name, _talk.fileId);
    files.transfer!.complete();
    await Future.wait([saving, removing]);
    expect(files.complete, isEmpty);
    expect(await container.read(downloadedTracksProvider.future), isEmpty);
    expect(state().audioDownloadState[_name], AudioDownloadState.download);
  });

  test(
    'an unacknowledged removal restores the row before another edit',
    () async {
      await downloader.downloadTrackAudio(_talk);
      var writes = 0;
      store.onWrite = (_, _, persist) async {
        await persist();
        return ++writes != 1;
      };
      await expectLater(
        downloader.deleteTrackAudio(_name, _talk.fileId),
        throwsStateError,
      );
      expect(files.complete, contains(_name));
      await downloader.reorderDownloads([_talk.fileId]);
      expect(
        (await container.read(downloadedTracksProvider.future)).single.id,
        _talk.trackId,
      );
      await downloader.deleteTrackAudio(_name, _talk.fileId);
      expect(files.complete, isEmpty);
    },
  );

  test('receipt recovery does not gate confirmed downloads', () async {
    await downloader.downloadTrackAudio(_talk);
    final receipts = CompletedTracksStorage(
      container.read(sharedPreferencesProvider),
    );
    store.onWrite = (_, _, _) async => false;
    store.failReads = true;
    await expectLater(
      receipts.addCompletedTrack({'id': 'a'}),
      throwsStateError,
    );
    final repository = container.read(trackRepositoryProvider);
    expect(
      (await repository.fetchTrackFromPreference()).single.id,
      _talk.trackId,
    );
    await expectLater(receipts.loadPendingTracks(), throwsStateError);
  });

  test('failed file deletion restores the acknowledged row', () async {
    await downloader.downloadTrackAudio(_talk);
    files.rejectDelete = true;
    await expectLater(
      downloader.deleteTrackAudio(_name, _talk.fileId),
      throwsStateError,
    );
    expect(files.complete, contains(_name));
    expect(await container.read(downloadedTracksProvider.future), hasLength(1));
  });

  test('different files transfer together and both entries survive', () async {
    files.transfer = Completer<void>();
    final other = _talk.copyWith(trackId: 'ds-talk-3', fileId: 'file-3');
    final both = Future.wait([
      downloader.downloadTrackAudio(_talk),
      downloader.downloadTrackAudio(other),
    ]);
    expect(files.transfers, [_name, 'ds-talk-3-file-3.mp3']);
    files.transfer!.complete();
    await both;
    final tracks = await container.read(downloadedTracksProvider.future);
    expect(
      tracks.map((t) => t.id),
      unorderedEquals([_talk.trackId, other.trackId]),
    );
  });

  test(
    'after restart a playable file without a row still offers repair',
    () async {
      files.complete.add(_name);
      expect(await downloader.getTrackPath(_name), '/offline/$_name');
      expect(state().audioDownloadState[_name], AudioDownloadState.downloaded);
      Future<bool> listed() async => downloadIsListed(
        await container.read(downloadedTracksProvider.future),
        _talk,
      );
      expect(await listed(), isFalse);
      await downloader.downloadTrackAudio(_talk);
      expect(files.transfers, isEmpty);
      expect(await listed(), isTrue);
    },
  );

  test('a fresh miss allows a missing download to be replaced', () async {
    files.complete.add(_name);
    await downloader.getTrackPath(_name);
    expect(state().audioDownloadState[_name], AudioDownloadState.downloaded);
    files.complete.clear();
    expect(await downloader.getTrackPath(_name), isNull);
    expect(state().audioDownloadState[_name], AudioDownloadState.download);
    await downloader.downloadTrackAudio(_talk);
    expect(files.transfers, [_name]);
    expect(state().audioDownloadState[_name], AudioDownloadState.downloaded);
  });

  test('a delayed missing-file lookup cannot undo a finished save', () async {
    files.lookup = Completer<void>();
    final lookup = downloader.getTrackPath(_name);
    await downloader.downloadTrackAudio(_talk);
    files.lookup!.complete();
    expect(await lookup, isNull);
    expect(state().audioDownloadState[_name], AudioDownloadState.downloaded);
  });

  test('playback still discovers offline files from older sessions', () async {
    files.complete.add(_name);
    expect(await downloader.getTrackPath(_name), '/offline/$_name');
    expect(state().audioDownloadState[_name], AudioDownloadState.downloaded);
    expect(files.transfers, isEmpty);
  });
}
