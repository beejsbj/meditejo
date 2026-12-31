import 'package:pigeon/pigeon.dart';

// to build the classes: flutter pub run pigeon --input pigeon_conf.dart

// #docregion config
@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/src/audio_pigeon.g.dart',
    dartOptions: DartOptions(),
    kotlinOut:
        'android/app/src/main/kotlin/meditofoundation/medito/pigeon/AudioPigeon.g.kt',
    kotlinOptions: KotlinOptions(package: 'meditofoundation.medito.pigeon'),
  ),
)
// #enddocregion config
// #docregion host-definitions
//ignore:prefer-match-file-name
class AudioData {
  AudioData({required this.url, required this.track});

  String url;
  Track track;
}

enum RepeatMode { none, once, infinite }

@HostApi()
abstract class MeditoAndroidAudioServiceManager {
  void startService();

  @async
  bool isServiceReady();
}

@HostApi()
abstract class MeditoWidgetManager {
  @async
  bool pinWidget(String widgetType);
}

enum HealthConnectStatus { available, notInstalled, notSupported }

@HostApi()
abstract class MeditoHealthConnectManager {
  @async
  HealthConnectStatus getStatus();

  @async
  bool hasMindfulnessPermissions();

  @async
  bool requestMindfulnessPermissions();

  @async
  bool writeMindfulnessSession(int startEpochMs, int endEpochMs);

  void openHealthConnectInstall();
}

@HostApi()
abstract class MeditoAudioServiceApi {
  bool playAudio(AudioData audioData);

  void playPauseAudio();

  void stopAudio();

  void setSpeed(double speed);

  void seekToPosition(int position);

  void skip10SecondsForward();

  void skip10SecondsBackward();

  void setRepeatMode(RepeatMode mode);

  void setBackgroundSound(String? uri);

  void setBackgroundSoundVolume(double volume);

  void stopBackgroundSound();

  /// Start/middle/end bells, independent of the ambient background sound.
  void setSessionBells(bool enabled);

  void playBackgroundSound();

  void pauseBackgroundSound();
}

// #enddocregion host-definitions

// #docregion flutter-definitions
class PlaybackState {
  bool isPlaying;
  bool isBuffering;
  bool isSeeking;
  bool isCompleted;
  int position;
  int duration;
  Speed speed;
  int volume;
  Track track;
  BackgroundSound? backgroundSound;
  // Unlike isPlaying, excludes countdowns and silent holds.
  bool? isRecordingPlaying;
  // Extend holds and tails can run without another voice sample.
  bool? isPlayingSilence;

  PlaybackState({
    required this.isPlaying,
    required this.isBuffering,
    required this.isSeeking,
    required this.isCompleted,
    required this.position,
    required this.duration,
    required this.speed,
    required this.volume,
    required this.track,
    this.backgroundSound,
    this.isRecordingPlaying,
    this.isPlayingSilence,
  });
}

class BackgroundSound {
  String? uri;
  String title;

  BackgroundSound({required this.uri, required this.title});
}

class Speed {
  double speed;

  Speed({required this.speed});
}

class Track {
  String id;
  String title;
  String fileId;
  String description;
  String imageUrl;
  String? artist;
  String? artistUrl;
  // Identifies a particular play attempt, even for the same file.
  int? playbackId;

  Track({
    required this.id,
    required this.title,
    required this.fileId,
    required this.description,
    required this.imageUrl,
    this.artist,
    this.artistUrl,
    this.playbackId,
  });
}

class CompletionData {
  String trackId;
  // The recording's length (audio covered), as it always was.
  int duration;
  String fileId;
  String? guideId;
  int timestamp;
  String? userToken;
  // Real time: the recording length at the speeds it was heard at (pauses
  // do not count). Null from a payload saved before it was recorded: the stats
  // then take the recording's length.
  int? realDuration;

  CompletionData({
    required this.trackId,
    required this.duration,
    required this.fileId,
    required this.guideId,
    required this.timestamp,
    required this.userToken,
    this.realDuration,
  });
}

@FlutterApi()
abstract class MeditoAudioServiceCallbackApi {
  void updatePlaybackState(PlaybackState state);
  @async
  bool handleCompletedTrack(CompletionData completionData);
  // A repeated play-through (repeat once / forever): adds listening time only.
  @async
  bool handleRepeatPlaythrough(CompletionData completionData);
  void reportPlayerError(
    String errorCode,
    String message,
    int positionMs,
    int durationMs,
  );
}

// #enddocregion flutter-definitions
