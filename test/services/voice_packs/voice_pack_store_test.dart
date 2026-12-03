import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/services/voice_packs/voice_pack.dart';
import 'package:medito/services/voice_packs/voice_pack_store.dart';

/// A pack in its one-file form, as `tmi-guided/cue_packs.py` writes it.
Uint8List bundle({
  String id = 'metta',
  String title = 'Metta',
  List<Map<String, Object?>>? lines,
  Object? format = VoicePack.format,
  Object? version = VoicePack.version,
}) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'format': format,
      'version': version,
      'id': id,
      'title': title,
      'voice': 'Kim T.',
      'voiceKey': 'kim-t',
      'lufs': -19,
      'lines':
          lines ??
          [
            for (var i = 1; i <= 3; i++)
              {
                'id': 'cue-phr-you-$i',
                'text': 'May you be well $i.',
                'fn': 'phrase',
                'duration': 2.5,
                'file': 'cue-phr-you-$i.mp3',
                'source': 'ours',
                'data': base64.encode(List.filled(100 + i, i)),
              },
          ],
    }),
  ),
);

void main() {
  late Directory dir;
  late VoicePackStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('voice_packs_test');
    store = VoicePackStore(directory: () async => dir);
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('installs a pack: its clips and manifest land in its folder', () async {
    final pack = await store.install(bundle());
    expect(pack.id, 'metta');
    expect(pack.title, 'Metta');
    expect(pack.voice, 'Kim T.');
    expect(pack.lines.map((l) => l.id), [
      'cue-phr-you-1',
      'cue-phr-you-2',
      'cue-phr-you-3',
    ]);
    final lines = await store.linesFor('metta');
    expect(lines, [
      '${dir.path}/metta/cue-phr-you-1.mp3',
      '${dir.path}/metta/cue-phr-you-2.mp3',
      '${dir.path}/metta/cue-phr-you-3.mp3',
    ]);
    expect(await File(lines[1]).readAsBytes(), List.filled(102, 2));
    // The stored manifest carries no clip data.
    final manifest = await File(
      '${dir.path}/metta/manifest.json',
    ).readAsString();
    expect(manifest.contains('data'), false);
    expect((await store.all()).map((p) => p.id), ['metta']);
  });

  test('adding a pack again replaces it, leaving no stale clip', () async {
    await store.install(bundle());
    await store.install(
      bundle(
        title: 'Metta, short',
        lines: [
          {
            'id': 'cue-phr-happy',
            'text': 'May you be happy.',
            'file': 'cue-phr-happy.mp3',
            'data': base64.encode([1, 2, 3]),
          },
        ],
      ),
    );
    final packs = await store.all();
    expect(packs.single.title, 'Metta, short');
    expect(await store.linesFor('metta'), [
      '${dir.path}/metta/cue-phr-happy.mp3',
    ]);
    expect(await File('${dir.path}/metta/cue-phr-you-1.mp3').exists(), false);
  });

  test('packs list by title', () async {
    await store.install(bundle(id: 'open-awareness', title: 'Open awareness'));
    await store.install(bundle(id: 'breath', title: 'Breath'));
    expect((await store.all()).map((p) => p.title), [
      'Breath',
      'Open awareness',
    ]);
  });

  test('refuses what is not a pack this app can play', () async {
    Future<void> refused(Uint8List bytes) =>
        expectLater(store.install(bytes), throwsA(isA<VoicePackException>()));
    await refused(Uint8List.fromList(utf8.encode('not json')));
    await refused(bundle(format: 'something-else'));
    await refused(bundle(version: VoicePack.version + 1));
    // An id names a folder: no paths, no capitals.
    await refused(bundle(id: '../escape'));
    await refused(bundle(id: 'Metta'));
    // No line has a clip it can keep.
    await refused(
      bundle(
        lines: [
          {
            'id': 'a',
            'text': 'A path is not a file name.',
            'file': '../a.mp3',
            'data': base64.encode([1]),
          },
          {'id': 'b', 'text': 'No clip.', 'file': 'b.mp3'},
          {
            'id': 'c',
            'text': 'Too long for a cue.',
            'file': 'c.mp3',
            'duration': 40,
            'data': base64.encode([1]),
          },
          {
            'id': 'd',
            'text': 'Not audio.',
            'file': 'd.txt',
            'data': base64.encode([1]),
          },
        ],
      ),
    );
    expect(await store.all(), isEmpty);
    expect(await dir.list().toList(), isEmpty);
  });

  test('keeps the lines it can play and leaves out the rest', () async {
    final pack = await store.install(
      bundle(
        lines: [
          {
            'id': 'ok',
            'text': 'And back.',
            'file': 'ok.mp3',
            'data': base64.encode([1, 2]),
          },
          {
            'id': 'ok',
            'text': 'The same id twice.',
            'file': 'again.mp3',
            'data': base64.encode([3]),
          },
          {
            'id': 'big',
            'text': 'Too big a clip.',
            'file': 'big.mp3',
            'data': base64.encode(Uint8List(VoicePackStore.maxClipBytes + 1)),
          },
        ],
      ),
    );
    expect(pack.lines.map((l) => l.id), ['ok']);
    expect(await store.linesFor('metta'), ['${dir.path}/metta/ok.mp3']);
  });

  test('a line takes its clip from its own entry, not a skipped one', () async {
    await store.install(
      bundle(
        lines: [
          // Skipped (too long), but names the same file as the next line.
          {
            'id': 'long',
            'text': 'Far too long for a cue.',
            'file': 'x.mp3',
            'duration': 40,
            'data': base64.encode([9, 9, 9]),
          },
          {
            'id': 'short',
            'text': 'And back.',
            'file': 'x.mp3',
            'duration': 1,
            'data': base64.encode([1, 2]),
          },
        ],
      ),
    );
    expect(await File('${dir.path}/metta/x.mp3').readAsBytes(), [1, 2]);
  });

  test('a duplicate line claims neither its id nor its file', () {
    final pack = VoicePack.tryParse(
      jsonDecode(
        utf8.decode(
          bundle(
            lines: [
              {'id': 'a', 'text': 'A.', 'file': 'a.mp3'},
              {'id': 'b', 'text': 'Same file as a.', 'file': 'a.mp3'},
              {'id': 'b', 'text': 'B.', 'file': 'b.mp3'},
            ],
          ),
        ),
      ),
    )!;
    expect(
      [for (final l in pack.lines) (l.id, l.file)],
      [('a', 'a.mp3'), ('b', 'b.mp3')],
    );
  });

  test(
    'a replacement that cannot be put in place keeps the old pack',
    () async {
      await store.install(bundle());
      final failing = VoicePackStore(
        directory: () async => dir,
        rename: (from, to) async {
          if (from.path.endsWith('.incoming')) {
            throw const FileSystemException();
          }
          await from.rename(to);
        },
      );
      await expectLater(
        failing.install(bundle(title: 'Metta, new')),
        throwsA(isA<VoicePackException>()),
      );
      expect((await store.all()).single.title, 'Metta');
      expect(await store.linesFor('metta'), hasLength(3));
      // Nothing is left beside it.
      expect(
        [await for (final e in dir.list()) e.path.split('/').last],
        ['metta'],
      );
    },
  );

  test('a pack not on the device has no lines', () async {
    expect(await store.linesFor('metta'), isEmpty);
    expect(await store.linesFor('../etc'), isEmpty);
    expect(await store.find('metta'), isNull);
  });

  test('a manifest under another folder name is not trusted', () async {
    await store.install(bundle());
    await Directory('${dir.path}/metta').rename('${dir.path}/other');
    expect(await store.all(), isEmpty);
  });

  test('remove deletes the pack and its clips', () async {
    await store.install(bundle());
    await store.remove('metta');
    expect(await store.all(), isEmpty);
    expect(await Directory('${dir.path}/metta').exists(), false);
  });
}
