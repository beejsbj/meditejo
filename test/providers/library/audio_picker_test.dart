import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/providers/library/import_providers.dart';
import 'package:medito/services/library/import_models.dart';
import 'package:medito/services/library/share_intake.dart';

import '../../helpers/library_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('the audio picker accepts a recording without an extension', () async {
    final h = LibraryHarness.create();
    addTearDown(h.dispose);
    final audio = h.writeAudio('cached_recording');
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'audio');
      expect(call.arguments, containsPair('allowMultipleSelection', true));
      return [
        {'name': 'Opening', 'path': audio.path, 'size': audio.lengthSync()},
        {'name': 'No local path', 'size': 0},
      ];
    });

    final files = (await SystemImportPickers().pickAudioFiles())!;
    expect(files.single.path, audio.path);
    expect(files.single.sizeBytes, audio.lengthSync());
    final preview = await h.service.resolveFiles(files);
    expect(preview.title, 'Opening');
    expect(preview.files.single.mimeType, 'audio/*');
  });

  test('shares and folders still need an audio type or extension', () async {
    final h = LibraryHarness.create();
    addTearDown(h.dispose);
    final file = h.writeAudio('cached_recording');
    final shared = SharedPayload.fromMap({
      'files': [
        {'name': 'Opening', 'path': file.path},
      ],
    });
    final noAudio = throwsA(
      isA<ImportFailure>().having(
        (e) => e.reason,
        'reason',
        ImportFailureReason.noAudioFiles,
      ),
    );

    await expectLater(h.service.resolveFiles(shared.files), noAudio);
    await expectLater(h.service.resolveDirectory(file.parent.path), noAudio);
  });
}
