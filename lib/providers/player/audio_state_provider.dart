import 'dart:io';

import 'package:medito/providers/player/ios_audio_handler.dart';
import 'package:medito/providers/player/player_provider.dart';
import 'package:medito/services/audio/extended_playback.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

import '../../constants/types/type_constants.dart';
import '../../src/audio_pigeon.g.dart';
import '../../utils/logger.dart';
import '../../utils/stats_updater.dart';
import '../../utils/stats_updater.dart' as stats_updater;

class AudioStateProvider implements MeditoAudioServiceCallbackApi {
  final AudioStateNotifier notifier;
  final WidgetRef? ref;

  AudioStateProvider(this.notifier, {this.ref});

  @override
  void updatePlaybackState(PlaybackState state) {
    notifier.updatePlaybackState(state);
  }

  @override
  void reportPlayerError(
    String errorCode,
    String message,
    int positionMs,
    int durationMs,
  ) {
    AppLogger.e(
      'PLAYER',
      'ExoPlayer $errorCode: $message at $positionMs/$durationMs ms',
    );
  }

  // only used on Android
  @override
  Future<bool> handleCompletedTrack(CompletionData completionData) async {
    try {
      return await handleStats({
        TypeConstants.trackIdKey: completionData.trackId,
        TypeConstants.durationIdKey: completionData.duration,
        TypeConstants.fileIdKey: completionData.fileId,
        TypeConstants.guideIdKey: completionData.guideId,
        TypeConstants.timestampIdKey: completionData.timestamp,
        TypeConstants.realDurationIdKey: completionData.realDuration,
      });
    } on Exception catch (_) {
      return false;
    }
  }

  // only used on Android
  @override
  Future<bool> handleRepeatPlaythrough(CompletionData completionData) {
    return stats_updater.handleRepeatPlaythrough({
      TypeConstants.trackIdKey: completionData.trackId,
      TypeConstants.durationIdKey: completionData.duration,
      TypeConstants.fileIdKey: completionData.fileId,
      TypeConstants.guideIdKey: completionData.guideId,
      TypeConstants.timestampIdKey: completionData.timestamp,
      TypeConstants.realDurationIdKey: completionData.realDuration,
    });
  }
}

class AudioStateNotifier extends Notifier<PlaybackState> {
  AudioStateNotifier({this.iosHandler});

  final IosAudioHandler? iosHandler;

  // Reject stale events before they can also clear Resume or stop the mix.
  String? _endScreenId;
  bool _accepts(Track track) =>
      _endScreenId == null || track.endScreenId == _endScreenId;

  @override
  PlaybackState build() {
    final initialState = PlaybackState(
      position: 0,
      isPlaying: false,
      isBuffering: false,
      isSeeking: false,
      isCompleted: false,
      duration: 0,
      speed: Speed(speed: 1),
      volume: 100,
      track: Track(
        id: '',
        title: '',
        fileId: '',
        description: '',
        imageUrl: '',
        artist: '',
      ),
    );

    final handler = iosHandler ?? (Platform.isIOS ? iosAudioHandler : null);
    if (handler != null) {
      var mediaPositionMs = 0;
      var mediaDurationMs = 0;
      ({int positionMs, int durationMs}) extended({bool completed = false}) =>
          extendedIosPlayback(
            positionMs: mediaPositionMs,
            mediaDurationMs: mediaDurationMs,
            extensionMs: handler.extensionMs,
            // Swift releases its clock before publishing the terminal sample.
            extensionRemainingMs: completed ? 0 : handler.extensionRemainingMs,
          );

      final transport = handler.iosStateStream.listen((event) {
        if (!_accepts(event.track)) return;
        final playerState = event.playerState;
        final isCompleted =
            playerState.processingState == ProcessingState.completed;
        mediaPositionMs = event.position.inMilliseconds;
        mediaDurationMs = event.duration.inMilliseconds;
        // The completion listener reads the position on this same event.
        final timeline = extended(completed: isCompleted);
        state = state.copyWith(
          position: timeline.positionMs,
          duration: timeline.durationMs,
          speed: Speed(speed: event.speed),
          track: event.track,
          isPlaying: !isCompleted && playerState.playing,
          isBuffering: playerState.processingState == ProcessingState.buffering,
          isSeeking: false,
          isCompleted: isCompleted,
        );
      });
      final clock = handler.extensionRemainingStream.listen((_) {
        if (!handler.extending || state.isCompleted) return;
        final timeline = extended();
        state = state.copyWith(
          position: timeline.positionMs,
          duration: timeline.durationMs,
        );
      });
      ref.onDispose(transport.cancel);
      ref.onDispose(clock.cancel);
    }

    return initialState;
  }

  void updatePlaybackState(PlaybackState newState) {
    if (_accepts(newState.track)) state = newState;
  }

  void resetState({String? endScreenId}) {
    _endScreenId = endScreenId;
    state = PlaybackState(
      position: 0,
      isPlaying: false,
      isBuffering: false,
      isSeeking: false,
      isCompleted: false,
      duration: 0,
      speed: Speed(speed: 1),
      volume: 100,
      track: Track(
        id: '',
        title: '',
        fileId: '',
        description: '',
        imageUrl: '',
        artist: '',
      ),
    );
  }
}

var audioStateNotifier = AudioStateNotifier();

final audioStateProvider = NotifierProvider<AudioStateNotifier, PlaybackState>(
  () {
    return audioStateNotifier;
  },
);

extension PlaybackStateExt on PlaybackState {
  PlaybackState copyWith({
    int? position,
    bool? isPlaying,
    bool? isBuffering,
    bool? isSeeking,
    bool? isCompleted,
    int? duration,
    Speed? speed,
    int? volume,
    Track? track,
  }) {
    return PlaybackState(
      position: position ?? this.position,
      isPlaying: isPlaying ?? this.isPlaying,
      isBuffering: isBuffering ?? this.isBuffering,
      isSeeking: isSeeking ?? this.isSeeking,
      isCompleted: isCompleted ?? this.isCompleted,
      duration: duration ?? this.duration,
      speed: speed ?? this.speed,
      volume: volume ?? this.volume,
      track: track ?? this.track,
    );
  }
}
