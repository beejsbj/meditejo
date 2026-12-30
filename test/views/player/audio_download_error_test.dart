import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/providers/player/download/audio_downloader_provider.dart';
import 'package:medito/scaffold_messenger_key.dart';
import 'package:medito/views/player/widgets/bottom_actions/widgets/audio_download_widget.dart';

class _FailingDownload extends AudioDownloaderProvider {
  @override
  Future<void> downloadTrackAudio(PlaybackRequest request) async {
    throw HttpException('Failed', uri: Uri.parse(request.remoteUrl));
  }
}

void main() {
  testWidgets('a download error never shows the stream address', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [audioDownloaderProvider.overrideWith(_FailingDownload.new)],
        child: MaterialApp(
          scaffoldMessengerKey: scaffoldMessengerKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(
            body: AudioDownloadWidget(
              request: PlaybackRequest(
                trackId: 'abs-audio',
                fileId: 'file-1',
                title: 'Recording',
                description: '',
                coverUrl: '',
                remoteUrl: 'https://example.test/audio?token=fixture',
                duration: 60000,
                hasBackgroundSound: false,
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byTooltip('Download audio'));
    await tester.pumpAndSettle();
    expect(find.text('Something went wrong, please try again'), findsOneWidget);
    expect(find.textContaining('fixture'), findsNothing);
    expect(find.textContaining('example.test'), findsNothing);
  });
}
