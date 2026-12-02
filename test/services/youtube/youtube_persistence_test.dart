import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/repositories/track/track_repository.dart';
import 'package:medito/src/youtube_api.g.dart';
import 'package:medito/utils/pending_end_screen.dart';
import 'package:medito/utils/utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const signed =
      'https://rr1.googlevideo.com/videoplayback?expire=1800000000&sig=secret';
  const track = Track(
    id: 'yt-video-aaaaaaaaaaa',
    title: 'Sit',
    description: '',
    coverUrl: '',
    isPublished: true,
    hasBackgroundSound: true,
    voices: [
      TrackVoice(
        audioFiles: [
          TrackAudioFile(
            id: 'yt-video-aaaaaaaaaaa',
            path: signed,
            duration: 600000,
          ),
        ],
      ),
    ],
  );

  test(
    'persisted download and current track metadata retain IDs without signed URLs',
    () {
      final saved = withoutYoutubeStream(track);
      final json = jsonEncode(saved);
      expect(json, isNot(contains('googlevideo')));
      expect(saved.voices.single.audioFiles.single.id, track.id);
      expect(
        track.voices.single.audioFiles.single.path,
        signed,
        reason: 'live request is unchanged',
      );
      expect(
        audioFileName(track.id, track.id, signed),
        audioFileName(saved.id, saved.voices.single.audioFiles.single.id, ''),
      );
    },
  );

  test('end-screen recovery never writes a signed stream URL', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final request = PlaybackRequest.fromTrack(
      track,
      track.voices.single,
      track.voices.single.audioFiles.single,
    );
    await PendingEndScreen.start(prefs, request, null);
    final record =
        jsonDecode(prefs.getString(PendingEndScreen.prefsKey)!) as Map;
    expect(record['request']['remoteUrl'], '');
    expect(record['request']['trackId'], track.id);
    expect(
      prefs.getString(PendingEndScreen.prefsKey),
      isNot(contains('googlevideo')),
    );
  });

  const absStream =
      'https://abs.example.test/api/items/item-a/file/101?token=test-key';
  const absTrack = Track(
    id: 'abs-t-item-a-101',
    title: 'Sit',
    description: '',
    coverUrl: '',
    isPublished: true,
    hasBackgroundSound: false,
    voices: [
      TrackVoice(
        audioFiles: [
          TrackAudioFile(
            id: 'abs-t-item-a-101',
            path: absStream,
            duration: 600000,
          ),
        ],
      ),
    ],
  );

  test('end-screen recovery never writes an Audiobookshelf key', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final request = PlaybackRequest.fromTrack(
      absTrack,
      absTrack.voices.single,
      absTrack.voices.single.audioFiles.single,
    );
    expect(request.remoteUrl, absStream, reason: 'live request is unchanged');
    await PendingEndScreen.start(prefs, request, null);
    final stored = prefs.getString(PendingEndScreen.prefsKey)!;
    final record = jsonDecode(stored) as Map;
    expect(record['request']['remoteUrl'], '');
    expect(record['request']['trackId'], absTrack.id);
    expect(stored, isNot(contains('test-key')));
    expect(stored, isNot(contains('token=')));
  });

  test('persisted track metadata never holds an Audiobookshelf key', () {
    final saved = withoutYoutubeStream(absTrack);
    final json = jsonEncode(saved);
    expect(json, isNot(contains('test-key')));
    expect(saved.id, absTrack.id);
    expect(saved.voices.single.audioFiles.single.id, absTrack.id);
    expect(
      audioFileName(absTrack.id, absTrack.id, absStream),
      audioFileName(saved.id, saved.voices.single.audioFiles.single.id, ''),
      reason: 'the file name does not depend on the address',
    );
    expect(audioFileName(absTrack.id, absTrack.id, absStream), endsWith('.audio'));
    expect(
      absTrack.voices.single.audioFiles.single.path,
      absStream,
      reason: 'live track is unchanged',
    );
  });

  for (final code in [
    'private',
    'age-restricted',
    'network',
    'unavailable',
    'rate-limited',
  ]) {
    test('generated Pigeon codec preserves typed $code failures', () async {
      const channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.medito.YoutubeExtractorApi.resolveAudioStream',
        YoutubeExtractorApi.pigeonChannelCodec,
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<Object?>(channel, (
        Object? message,
      ) async {
        expect(message, ['aaaaaaaaaaa']);
        return <Object?>[code, 'Safe sentence', null];
      });
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
      await expectLater(
        YoutubeExtractorApi().resolveAudioStream('aaaaaaaaaaa'),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', code)),
      );
    });
  }
}
