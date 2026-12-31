import 'dart:async';

import 'package:medito/providers/audiobookshelf/abs_providers.dart';
import 'package:medito/providers/player/playback_source.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/models/models.dart';
import 'package:medito/providers/providers.dart';
import 'package:medito/repositories/repositories.dart';
import 'package:medito/services/library/feed_identity.dart' show episodeFileId;
import 'package:medito/utils/utils.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class AudioDownloaderState {
  final Set<String> removing;
  final Map<String, double> downloadingProgress;
  final Map<String, AudioDownloadState> audioDownloadState;

  const AudioDownloaderState({
    this.removing = const {},
    this.downloadingProgress = const {},
    this.audioDownloadState = const {},
  });

  AudioDownloaderState copyWith({
    Set<String>? removing,
    Map<String, double>? downloadingProgress,
    Map<String, AudioDownloadState>? audioDownloadState,
  }) {
    return AudioDownloaderState(
      removing: removing ?? this.removing,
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
  // A confirmed episode can have transfers under two different suffixes.
  // Keep transfers per filename, but serialize removal across both.
  String _removalKey(String name) => episodeFileId(name) ?? name;

  final _versions = <String, int>{};
  final _inFlight = <String, Future<void>>{};
  final _removing = <String, Future<void>>{};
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
    final key = _removalKey(fileName);
    final removal = _removing[key];
    if (removal != null) {
      return removal.then((_) => downloadTrackAudio(request));
    }
    final active = _inFlight[fileName];
    if (active != null) return active;

    // Claim the filename before notifying listeners or resolving a stream.
    final owner = Completer<void>();
    _versions[key] = (_versions[key] ?? 0) + 1;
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
      final downloadAudio = ref.read(downloaderRepositoryProvider);
      final youtube = request.trackId.startsWith('yt-video-');
      if (youtube || needsFreshAddress(request.trackId)) {
        if (await downloadAudio.getDownloadedFile(fileName) != null) {
          if (!ref.mounted) return;
          await addDownloadedTrack(this, request: request);
          result = AudioDownloadState.downloaded;
          return;
        }
        if (!ref.mounted) return;
        final fresh = youtube
            ? await ref
                  .read(youtubeSourceProvider)
                  .resolveTrack(request.trackId)
            : await ref.read(absSourceProvider).track(request.trackId);
        request = request.copyWith(
          remoteUrl: fresh.voices.single.audioFiles.single.path,
        );
      }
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

      await addDownloadedTrack(this, request: request);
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

  // Queue the whole read-modify-write. A drag or deletion can start while
  // another file is still waiting for its metadata acknowledgement.
  Future<void> editDownloads(
    void Function(List<Track>) edit, {
    Future<void> Function()? afterSave,
  }) {
    final save = _lastSave.then((_) async {
      if (!ref.mounted) return;
      try {
        final tracks = await ref.read(downloadedTracksProvider.future);
        if (!ref.mounted) return;
        final repository = ref.read(trackRepositoryProvider);
        final updated = List.of(tracks);
        edit(updated);
        try {
          await repository.addTrackInPreference(updated);
          if (afterSave != null) await afterSave();
        } catch (_) {
          // A rejected removal may already have reached platform storage.
          // Restore the row on either failure while we still own the queue.
          if (afterSave != null) await repository.addTrackInPreference(tracks);
          rethrow;
        }
      } finally {
        if (ref.mounted) ref.invalidate(downloadedTracksProvider);
      }
    });
    _lastSave = save.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return save;
  }

  Future<void> reorderDownloads(List<String> fileIds) =>
      editDownloads((tracks) {
        // Keep new arrivals and never restore a row deleted since the drag.
        final ordered = <Track>[];
        for (final id in fileIds) {
          final index = tracks.indexWhere(
            (t) => t.voices.first.audioFiles.first.id == id,
          );
          if (index >= 0) ordered.add(tracks.removeAt(index));
        }
        tracks.insertAll(0, ordered);
      });

  Future<void> deleteTrackAudio(String fileName, String fileId) =>
      _removing.putIfAbsent(
        _removalKey(fileName),
        // A closing Downloads view may commit during dispose. Reserve now,
        // then notify all Downloads views outside that lifecycle callback.
        () =>
            Future<void>.microtask(() async {
              if (!ref.mounted) return;
              state = state.copyWith(removing: {...state.removing, fileId});
              await _remove(fileName, fileId);
            }).whenComplete(() {
              _removing.remove(_removalKey(fileName));
              if (ref.mounted) {
                state = state.copyWith(
                  removing: {...state.removing}..remove(fileId),
                );
              }
            }),
      );

  Future<void> _remove(String fileName, String fileId) async {
    final key = _removalKey(fileName);
    // Wait for each final rename and metadata write, even if a transfer fails.
    await Future.wait([
      for (final entry in _inFlight.entries)
        if (_removalKey(entry.key) == key)
          entry.value.catchError((Object _) {}),
    ]);
    if (!ref.mounted) return;
    final files = ref.read(downloaderRepositoryProvider);
    await editDownloads(
      (tracks) => tracks.removeWhere(
        (t) => t.voices.any(
          (voice) => voice.audioFiles.any((file) => file.id == fileId),
        ),
      ),
      afterSave: () => files.deleteDownloadedFile(fileName),
    );
    _versions[key] = (_versions[key] ?? 0) + 1;
    if (!ref.mounted) return;
    state = state.copyWith(
      audioDownloadState: {
        ...state.audioDownloadState,
        for (final name in {...state.audioDownloadState.keys, fileName})
          if (_removalKey(name) == key) name: AudioDownloadState.download,
      },
    );
  }

  Future<String?> getTrackPath(String fileName) async {
    final downloadAudio = ref.read(downloaderRepositoryProvider);
    final key = _removalKey(fileName);
    final version = _versions[key];
    final transferring = _inFlight.containsKey(fileName);
    final audioPath = await downloadAudio.getDownloadedFile(fileName);

    // A probe can outlive an entire transfer. Only reconcile idle lookups
    // that did not overlap a transfer or deletion for this file.
    if (ref.mounted && !transferring && _versions[key] == version) {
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
