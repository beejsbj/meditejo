import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/models/catalogue/catalogue_models.dart';
import 'package:medito/models/explore/session_length.dart';
import 'package:medito/providers/guided/guided_providers.dart';
import 'package:medito/services/categories/category_catalogue.dart';
import 'package:medito/services/guided/guided_catalogue.dart';
import 'package:medito/services/guided/guided_ids.dart';
import 'package:medito/services/guided/guided_source.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/starter_set.dart';
import 'package:medito/services/local_catalogue.dart';

/// Two sessions, one in both bundles; a shelf; a Dharma Seed talk in a course.
GuidedCatalogue _small() => GuidedCatalogue.fromJson({
  'format': 1,
  'release': 'guided-test',
  'sessions': [
    {
      'id': 'mg-session-breath',
      'asset': 'breath.mp3',
      'title': 'Calming breath (prāṇāyāma)',
      'durationMs': 300000,
      'description': 'Lengthen the out-breath.',
      'sources': 'Thich Nhat Hanh',
    },
    {
      'id': 'mg-session-nidra',
      'asset': 'nidra.mp3',
      'title': 'Deep rest for sleep (yoga nidrā)',
      'durationMs': 1020000,
      'description': 'Ending in sleep.',
    },
  ],
  'external': [
    {
      'id': 'ds-talk-1',
      'title': 'A talk',
      'teacher': 'Rob Burbea',
      'durationMs': 3600000,
    },
  ],
  'bundles': [
    {
      'id': 'mg-course-start',
      'title': 'Start here',
      'shelf': false,
      'items': [
        {'section': 'First'},
        'mg-session-breath',
        'ds-talk-1',
      ],
    },
    {
      'id': 'mg-course-sleep',
      'title': 'Rest and sleep',
      'description': 'For lying down at night.',
      'shelf': true,
      'items': ['mg-session-nidra', 'mg-session-breath'],
    },
  ],
});

GuidedCatalogue _bundled() =>
    GuidedCatalogue.decode(File(guidedManifestAsset).readAsStringSync());

void main() {
  group('the audio address', () {
    test('is the public release by default', () {
      expect(
        guidedAudioUrl('guided-2026-12-04', 'metta.mp3', override: ''),
        'https://github.com/beejsbj/meditejo/releases/download/'
        'guided-2026-12-04/metta.mp3',
      );
    });

    test('a build-time override replaces the base, slash or not', () {
      for (final base in [
        'http://host:8080/audio',
        'http://host:8080/audio/',
      ]) {
        expect(
          guidedAudioUrl('guided-x', 'metta.mp3', override: base),
          'http://host:8080/audio/metta.mp3',
        );
      }
    });
  });

  group('GuidedSource', () {
    GuidedSource source({String override = ''}) => GuidedSource(
      loadManifest: () async => _small(),
      audioBaseOverride: override,
    );

    test('a session plays its release asset, with its sources', () async {
      final track = await source().track('mg-session-breath');
      final file = track.voices.single.audioFiles.single;
      expect(
        file.path,
        'https://github.com/beejsbj/meditejo/releases/download/guided-test/'
        'breath.mp3',
      );
      expect(file.duration, 300000);
      expect(track.description, contains('Lengthen the out-breath.'));
      expect(track.description, contains('Sources: Thich Nhat Hanh'));
      expect(track.hasBackgroundSound, isTrue);

      final local = await source(
        override: 'http://lab/a/',
      ).track('mg-session-breath');
      expect(
        local.voices.single.audioFiles.single.path,
        'http://lab/a/breath.mp3',
      );
    });

    test('a course lists its sessions and another source\'s talk', () async {
      final pack = await source().pack('mg-course-start');
      expect(pack.isShelf, isFalse);
      expect(pack.items.map((i) => i.id), ['mg-session-breath', 'ds-talk-1']);
      expect(pack.items.first.section, 'First');
      expect(pack.items.first.type, TypeConstants.track);
      expect(pack.items.last.teacher, 'Rob Burbea');
      expect(pack.items.last.durationMs, 3600000);
    });

    test('a shelf says so', () async {
      final pack = await source().pack('mg-course-sleep');
      expect(pack.isShelf, isTrue);
      expect(pack.description, 'For lying down at night.');
    });

    test('one session counts in every bundle that lists it', () async {
      final ids = await source().packTrackIds();
      expect(ids['mg-course-start'], contains('mg-session-breath'));
      expect(ids['mg-course-sleep'], contains('mg-session-breath'));
      final s = source();
      expect(
        await s.courseLists('mg-course-sleep', 'mg-session-breath'),
        isTrue,
      );
      expect(
        await s.courseLists('mg-course-start', 'mg-session-nidra'),
        isFalse,
      );
      expect(await s.parentOf('mg-session-breath'), 'mg-course-start');
      expect(await s.parentOf('mg-session-nidra'), 'mg-course-sleep');
    });

    test('unknown IDs are unavailable', () async {
      await expectLater(
        source().track('mg-session-gone'),
        throwsA(isA<CatalogueEntryUnavailable>()),
      );
      await expectLater(
        source().pack('mg-course-gone'),
        throwsA(isA<CatalogueEntryUnavailable>()),
      );
    });

    test('Explore lists the bundles and sessions under Practice', () async {
      final all = await source().explore();
      expect(all.courses.map((c) => c.id), [
        'mg-course-start',
        'mg-course-sleep',
      ]);
      expect(all.talks, hasLength(2));
      expect(all.hasCatalogue, isTrue);
      final talks = await source().explore(group: ContentGroup.talks);
      expect(talks.courses, isEmpty);
      expect(talks.talks, isEmpty);
    });

    test('search finds titles and honours the length filter', () async {
      final sleep = await source().search('sleep');
      expect(sleep.courses.map((c) => c.id), ['mg-course-sleep']);
      expect(sleep.talks.map((t) => t.id), ['mg-session-nidra']);

      final short = await source().search(
        'breath',
        length: SessionLength.values.first,
      );
      final match = SessionLength.values.first.matches(
        const Duration(minutes: 5),
      );
      expect(short.talks.map((t) => t.id), [if (match) 'mg-session-breath']);
    });

    test('the library describes a course and a session', () async {
      final course = await source().libraryDraft('mg-course-start');
      expect(course!.kind, LibraryKind.course);
      expect(course.itemCount, 2);
      expect(course.durationMs, 300000 + 3600000);
      final single = await source().libraryDraft('mg-session-nidra');
      expect(single!.kind, LibraryKind.single);
      expect(single.title, 'Deep rest for sleep (yoga nidrā)');
      expect(await source().libraryDraft('ds-talk-1'), isNull);
    });

    test('curatedItems keeps its own bundles and sessions, in order', () async {
      final rows = await source().curatedItems([
        'mg-session-nidra',
        'ds-retreat-1',
        'mg-course-start',
        'mg-session-breath',
      ]);
      expect(rows.map((r) => r.id), [
        'mg-session-nidra',
        'mg-course-start',
        'mg-session-breath',
      ]);
      expect(rows.map((r) => r.type), [
        TypeConstants.track,
        TypeConstants.pack,
        TypeConstants.track,
      ]);
    });
  });

  group('the bundled manifest', () {
    final text = File(guidedManifestAsset).readAsStringSync();
    final cat = _bundled();

    test('every bundle item is a session it holds or describes', () {
      for (final bundle in cat.bundles) {
        expect(isMgCourseId(bundle.id), isTrue, reason: bundle.id);
        for (final id in bundle.items) {
          expect(
            cat.sessions.containsKey(id) || cat.external.containsKey(id),
            isTrue,
            reason: '${bundle.id} lists $id',
          );
        }
      }
    });

    test('each session has one asset of its own, a length and sources', () {
      final assets = <String>{};
      for (final s in cat.sessions.values) {
        expect(isMgSessionId(s.id), isTrue, reason: s.id);
        expect(assets.add(s.asset), isTrue, reason: '${s.asset} twice');
        expect(s.asset, matches(RegExp(r'^[a-z0-9-]+\.mp3$')));
        expect(s.durationMs, greaterThan(60000), reason: s.id);
        expect(s.description, isNotEmpty, reason: s.id);
        expect(s.sources, isNotEmpty, reason: s.id);
      }
    });

    test('the paths and shelves are the ones decided in #163', () {
      expect(cat.bundles.map((b) => (b.id, b.shelf, b.items.length)), [
        ('mg-course-start-here', false, 15),
        // shortcut: a shelf until TMI has a "stay on your stage" pace.
        ('mg-course-tmi', true, 15),
        ('mg-course-jhana-burbea', false, 17),
        ('mg-course-hard-moments', true, 11),
        ('mg-course-rest-sleep', true, 5),
        ('mg-course-five-minutes', true, 11),
        ('mg-course-all', true, 27),
      ]);
    });

    test('the starter set names every bundle, with its count', () {
      for (final bundle in cat.bundles) {
        final item = starterSet.where((i) => i.id == bundle.id).single;
        expect(item.title, bundle.title, reason: bundle.id);
        expect(item.itemCount, bundle.items.length, reason: bundle.id);
      }
      expect(
        starterSet.where((i) => i.id.startsWith(guidedPrefix)).length,
        cat.bundles.length,
      );
    });

    test('holds nothing personal and no machine paths', () {
      for (final banned in [
        'Waking Up',
        'Insight Timer',
        'vb-',
        'self-love',
        'Self-love',
        '/mnt/',
        '/home/',
        'tmi-guided',
      ]) {
        expect(text.contains(banned), isFalse, reason: banned);
      }
    });

    test("the practice labels name only the manifest's sessions", () {
      final catalogue = CategoryCatalogue.parse(
        File(categoriesAsset).readAsStringSync(),
      );
      final labelled = [
        for (final id in catalogue.curatedIds)
          if (id.startsWith(guidedPrefix)) id,
      ];
      expect(labelled, isNotEmpty);
      for (final id in labelled) {
        expect(
          cat.sessions.containsKey(id) || cat.bundle(id) != null,
          isTrue,
          reason: id,
        );
      }
      for (final practice in ['tmi', 'yoga-nidra', 'headless', 'mantra']) {
        expect(
          catalogue.curatedIn(practice).any((id) => id.startsWith('mg-')),
          isTrue,
          reason: '$practice gets a tile',
        );
      }
    });
  });
}
