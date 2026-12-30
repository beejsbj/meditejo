import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/providers/home/continue_provider.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/services/home/continue_rules.dart';
import 'package:medito/services/home/up_next_target.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';

const _course = 'yt-playlist-private';
const _video = 'yt-video-a';

ContinueItem _item({
  String? course = _course,
  String id = _video,
  int copy = 1,
}) => ContinueItem(
  trackId: id,
  courseId: course,
  occurrenceOrdinal: copy,
  path: '/tracks/$id',
  title: 'Title',
  group: LibraryGroup.practice,
  lastPlayed: DateTime(2026),
);

Uri _android(String target) => Uri.parse(
  'meditejo://meditejo/tracks/$target?source=home_widget&widget=up_next',
);

Uri _ios(String target) => Uri.parse(
  'meditejo://tracks/$target?source=home_widget&widget=up_next&placement=standby',
);

class _Store implements LibraryStore {
  bool saved = true;
  bool fail = false;
  final checking = Completer<void>();
  Completer<void>? hold;

  @override
  Future<bool> contains(String sourceId) async {
    if (!checking.isCompleted) checking.complete();
    await hold?.future;
    if (fail) throw StateError('Library unavailable');
    return saved && sourceId == _course;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final row = _item();
  final target = upNextWidgetTarget(row);
  late ProviderContainer container;
  late _Store store;
  late List<ContinueItem> current;

  setUp(() {
    store = _Store();
    current = [row];
    container = ProviderContainer(
      overrides: [
        libraryStoreProvider.overrideWithValue(store),
        continueItemsProvider.overrideWith((ref) async => current),
      ],
    );
  });

  tearDown(() => container.dispose());

  test(
    'opaque targets distinguish course and copy even with identical titles',
    () {
      expect(upNextWidgetTarget(null), isEmpty);
      expect(upNextWidgetTarget(_item(id: '')), isEmpty);
      expect(
        upNextWidgetTarget(_item(course: null, id: 'talk-1', copy: 0)),
        'talk-1',
      );
      expect(target, isNot(contains(_course)));
      expect(target, isNot(contains(_video)));
      expect(target, upNextWidgetTarget(_item()));
      expect(target, isNot(upNextWidgetTarget(_item(copy: 0))));
      expect(
        target,
        isNot(upNextWidgetTarget(_item(course: 'yt-playlist-other'))),
      );
    },
  );

  test(
    'both widget formats resolve the first live item on a cold launch',
    () async {
      expect(
        await resolveUpNextVideoTap(container, _android(target)),
        same(row),
      );
      final forged = Uri.parse('${_ios(target)}&course=other&ordinal=5');
      expect(await resolveUpNextVideoTap(container, forged), same(row));
    },
  );

  test(
    'cold tap keeps Continue active until the local check finishes',
    () async {
      final ready = Completer<List<ContinueItem>>();
      final detached = Completer<void>();
      final cold = ProviderContainer(
        overrides: [
          libraryStoreProvider.overrideWithValue(store),
          continueItemsProvider.overrideWith((ref) async {
            ref.onCancel(() {
              if (!detached.isCompleted) detached.complete();
            });
            return ready.future;
          }),
        ],
      );
      addTearDown(cold.dispose);
      store.hold = Completer<void>();
      final tap = resolveUpNextVideoTap(cold, _ios(target));
      await cold.pump();
      expect(detached.isCompleted, isFalse);
      ready.complete([row]);
      await store.checking.future;
      expect(detached.isCompleted, isFalse);
      store.hold!.complete();
      expect(await tap, same(row));
      await cold.pump();
      expect(detached.isCompleted, isTrue);
    },
  );

  test('ordinary links and other widgets cannot acquire playlist context', () {
    for (final uri in [
      'meditejo://tracks/$_video',
      'meditejo://meditejo/tracks/$_video?course=$_course&ordinal=1',
      'meditejo://tracks/$target?source=home_widget',
      'meditejo://tracks/$target?widget=up_next',
      'meditejo://tracks/$target?source=home_widget&widget=streak',
      'meditejo://packs/$target?source=home_widget&widget=up_next',
    ]) {
      expect(isUpNextVideoTap(Uri.parse(uri)), isFalse);
    }
    expect(isUpNextVideoTap(_android('talk-1')), isFalse);
  });

  test('old bare video IDs cannot guess a playlist row', () async {
    expect(await resolveUpNextVideoTap(container, _android(_video)), isNull);
    current = [_item(course: null, copy: 0)];
    container.invalidate(continueItemsProvider);
    expect(
      await resolveUpNextVideoTap(container, _ios(_video)),
      same(current.first),
    );
  });

  test(
    'a stale target never selects a different copy or a lower result',
    () async {
      for (final items in [
        <ContinueItem>[],
        [_item(copy: 0)],
        [_item(course: 'yt-playlist-other')],
        [_item(id: 'yt-video-b'), row],
      ]) {
        current = items;
        container.invalidate(continueItemsProvider);
        expect(await resolveUpNextVideoTap(container, _ios(target)), isNull);
      }
    },
  );

  test(
    'removed course is rejected even with a cached Continue result',
    () async {
      store.saved = false;
      expect(await resolveUpNextVideoTap(container, _android(target)), isNull);
    },
  );

  test('a failed local lookup leaves the target unverified', () async {
    store.fail = true;
    expect(await resolveUpNextVideoTap(container, _android(target)), isNull);
  });

  test(
    'a changed selection while checking membership cancels the tap',
    () async {
      store.hold = Completer<void>();
      final tap = resolveUpNextVideoTap(container, _android(target));
      await store.checking.future;
      current = [_item(copy: 0)];
      container.invalidate(continueItemsProvider);
      await container.read(continueItemsProvider.future);
      store.hold!.complete();
      expect(await tap, isNull);
    },
  );
}
