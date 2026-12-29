import 'dart:async';

import 'package:medito/providers/audiobookshelf/abs_providers.dart';
import 'package:medito/providers/player/playback_source.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/models/models.dart';
import 'package:medito/providers/providers.dart';
import 'package:medito/repositories/repositories.dart';
import 'package:medito/utils/utils.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class AudioDownloaderState {
  final Map<String, double> downloadingProgress;
  final Map<String, AudioDownloadState> audioDownloadState;

  const AudioDownloaderState({
    this.downloadingProgress = const {},
    this.audioDownloadState = const {},
  });

  AudioDownloaderState copyWith({
    Map<String, double>? downloadingProgress,
    Map<String, AudioDownloadState>? audioDownloadState,
  }) {
    return AudioDownloaderState(
      downloadingProgress: downloadingProgress ?? this.downloadingProgress,
      audioDownloadState: audioDownloadState ?? this.audioDownloadState,
    );
  }
}

final audioDownloaderProvider =
    NotifierProvider<AudioDownloaderProvider, AudioDownloaderState>(() {
      return AudioDownloaderProvider();
    });

class AudioDownloaderProvider extends Notifier<AudioDownloaderState> {
  final _versions = <String, int>{};
  final _inFlight = <String, Future<void>>{};
  Future<void> _lastSave = Future<void>.value();

  @override
  AudioDownloaderState build() {
    return const AudioDownloaderState();
  }

  Future<void> downloadTrackAudio(PlaybackRequest request) {
    final fileName = audioFileName(
      request.trackId,
      request.fileId,
      request.remoteUrl,
    );
    final active = _inFlight[fileName];
    if (active != null) return active;

    // Claim the filename before notifying listeners or resolving a stream.
    final owner = Completer<void>();
    _versions[fileName] = (_versions[fileName] ?? 0) + 1;
    _inFlight[fileName] = owner.future;
    owner.complete(_download(fileName, request));
    return owner.future;
  }

  Future<void> _download(String fileName, PlaybackRequest request) async {
    var result = AudioDownloadState.download;
    try {
      state = state.copyWith(
        audioDownloadState: {
          ...state.audioDownloadState,
          fileName: AudioDownloadState.downloading,
        },
      );
      if (request.trackId.startsWith('yt-video-')) {
        final fresh = await ref
            .read(youtubeSourceProvider)
            .resolveTrack(request.trackId);
        request = request.copyWith(
          remoteUrl: fresh.voices.single.audioFiles.single.path,
        );
      }
      if (needsFreshAddress(request.trackId)) {
        final fresh = await ref.read(absSourceProvider).track(request.trackId);
        request = request.copyWith(
          remoteUrl: fresh.voices.single.audioFiles.single.path,
        );
      }
      final downloadAudio = ref.read(downloaderRepositoryProvider);

      await downloadAudio.downloadFile(
        request.remoteUrl,
        fileName: fileName,
        onReceiveProgress: (received, total) {
          if (total > 0 && ref.mounted) {
            var newProgress = Map<String, double>.from(
              state.downloadingProgress,
            );
            newProgress[fileName] = (received / total * 100);
            state = state.copyWith(downloadingProgress: newProgress);
          }
        },
      );

      if (!ref.mounted) return;

      // Different files can transfer together, but their metadata shares one
      // preferences list. Serialize its read-modify-write, even after errors.
      final save = _lastSave.then((_) async {
        if (ref.mounted) await addDownloadedTrack(ref, request: request);
      });
      _lastSave = save.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      await save;
      result = AudioDownloadState.downloaded;
    } finally {
      _inFlight.remove(fileName);
      if (ref.mounted) {
        final progress = Map.of(state.downloadingProgress)..remove(fileName);
        state = state.copyWith(
          downloadingProgress: progress,
          audioDownloadState: {...state.audioDownloadState, fileName: result},
        );
      }
    }
  }

  Future<void> deleteTrackAudio(String fileName) async {
    final downloadAudio = ref.read(downloaderRepositoryProvider);
    await downloadAudio.deleteDownloadedFile(fileName);
    _versions[fileName] = (_versions[fileName] ?? 0) + 1;

    if (!ref.mounted) return;

    var newDownloadState = Map<String, AudioDownloadState>.from(
      state.audioDownloadState,
    );
    newDownloadState[fileName] = AudioDownloadState.download;
    state = state.copyWith(audioDownloadState: newDownloadState);
  }

  Future<String?> getTrackPath(String fileName) async {
    final downloadAudio = ref.read(downloaderRepositoryProvider);
    final version = _versions[fileName];
    final transferring = _inFlight.containsKey(fileName);
    final audioPath = await downloadAudio.getDownloadedFile(fileName);

    // A probe can outlive an entire transfer. Only reconcile idle lookups
    // that did not overlap a transfer or deletion for this file.
    if (ref.mounted && !transferring && _versions[fileName] == version) {
      final known = state.audioDownloadState[fileName];
      if ((audioPath != null && known == null) ||
          (audioPath == null && known == AudioDownloadState.downloaded)) {
        state = state.copyWith(
          audioDownloadState: {
            ...state.audioDownloadState,
            fileName: audioPath == null
                ? AudioDownloadState.download
                : AudioDownloadState.downloaded,
          },
        );
      }
    }
    return audioPath;
  }
}

enum AudioDownloadState { download, downloading, downloaded }
