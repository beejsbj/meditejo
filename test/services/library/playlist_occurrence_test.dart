import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/library/playback_position_tracker.dart';
import 'package:medito/services/library/playlist_occurrence.dart';
import 'package:medito/services/library/playlist_receipt.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../helpers/dharma_seed_fake_api.dart';

const _one = 'yt-playlist-one';
const _two = 'yt-playlist-two';
const _a = 'yt-video-a';
const _b = 'yt-video-b';
const _repeat = (courseId: _one, trackId: _a, ordinal: 1);

LibraryDraft _course(String id) =>
    LibraryDraft(sourceId: id, kind: LibraryKind.course, title: id);

void main() {
  setUpAll(useSystemSqlite);

  test('only the first copy reads the shared check, in source order', () {
    final rows = playlistOccurrences(_one, [_a, _b, _a]);
    final checked = {_a, _b};
    expect(rows.last, _repeat);
    expect(rows.map((row) => row.isChecked(checked, {})), [true, true, false]);
    expect(rows.last.isChecked({}, {_repeat}), isTrue);
    expect(rows.first.isChecked({}, {_repeat}), isFalse);
    expect(
      playlistOccurrences(_two, [_a, _a]).last.isChecked(checked, {_repeat}),
      isFalse,
    );
    expect(playlistOccurrences(_one, ['yt-video-c', _a, _b, _a]).skip(1), rows);
  });

  test('completion transport keeps the file ID and row separate', () {
    expect(PlaylistReceipt.matchesSelection(_a, _one, _one), isTrue);
    expect(PlaylistReceipt.matchesSelection(_a, _one, _two), isFalse);
    expect(PlaylistReceipt.matchesSelection(_a, _one, null), isFalse);
    expect(PlaylistReceipt.decode(_a), isNull);
    expect(PlaylistReceipt.decode(null), isNull);
    final encoded = const PlaylistReceipt(_repeat, 'owner').encode();
    final decoded = PlaylistReceipt.decode(encoded)!;
    expect(decoded.owner, 'owner');
    expect(decoded.row, _repeat);
    expect(
      () => PlaylistReceipt.decode(
        '@playlist-v1:["yt-video-a","yt-playlist-one",-1,null]',
      ),
      throwsFormatException,
    );
  });

  group('playlist storage', () {
    late LibraryDatabase db;
    late LibraryStore store;
    String? savedBatch;
    final credits = <String>[];

    Future<void> refresh(String ids) async {
      await db
          .into(db.youtubePlaylists)
          .insertOnConflictUpdate(
            YoutubePlaylistsCompanion.insert(
              playlistId: 'one',
              title: 'Playlist',
              uploader: '',
              thumbnail: '',
              videoIds: ids,
              lastCheckedAt: DateTime.utc(2026),
            ),
          );
    }

    setUp(() async {
      savedBatch = null;
      credits.clear();
      db = LibraryDatabase(
        NativeDatabase.memory(),
        readBatchToken: () async => savedBatch,
        readReceipts: () async => credits,
      );
      await refresh('["a","b","a"]');
      store = LibraryStore(db);
      await store.add(_course(_one));
      await store.add(_course(_two));
    });
    test('a stale detail page cannot reserve a future third row', () async {
      Future<String> capture() =>
          db.capturePlaylistTarget(_repeat, kind: 'talks');
      await refresh('["a","b"]');
      final stale = await capture();
      expect(PlaylistReceipt.creditTrack(stale), _a);
      expect(PlaylistReceipt.decode(stale), isNull);
      final first = await db.capturePlaylistTarget((
        courseId: _one,
        trackId: _a,
        ordinal: 0,
      ), kind: 'talks');
      expect(PlaylistReceipt.decode(first)!.row.ordinal, 0);
      await refresh('["other","a","b","a"]');
      expect(PlaylistReceipt.decode(await capture())!.row, _repeat);
      expect(await db.completedOccurrences(_one), isEmpty);
      await refresh('["a",12,"a"]');
      expect(PlaylistReceipt.creditTrack(await capture()), _a);
      await refresh('broken');
      expect(PlaylistReceipt.creditTrack(await capture()), _a);
      await db.delete(db.youtubePlaylists).go();
      expect(PlaylistReceipt.creditTrack(await capture()), _a);
    });

    test(
      'a removed row stays unchecked across receipt retry and refresh',
      () async {
        final target = await db.capturePlaylistTarget(_repeat, kind: 'talks');
        final owner = PlaylistReceipt.decode(target)!.owner!;
        await refresh('["a","b"]');
        await db.applyOccurrenceReceipt(_repeat, owner, 'old');
        expect(await db.completedOccurrences(_one), isEmpty);
        await refresh('["a","b","a"]');
        await db.applyOccurrenceReceipt(_repeat, owner, 'old');
        expect(await db.completedOccurrences(_one), isEmpty);
        await db.applyOccurrenceReceipt(_repeat, owner, 'fresh');
        expect(await db.completedOccurrences(_one), {_repeat});
      },
    );

    for (final removed in [false, true]) {
      test(
        'a refreshed copy loses only its old check (Undo: $removed)',
        () async {
          const sibling = (courseId: _one, trackId: _b, ordinal: 1);
          Future<void> replace(List<String> ids, {bool abort = false}) =>
              db.transaction(() async {
                await db.preparePlaylistRefresh('one', ids);
                await refresh(jsonEncode(ids));
                if (abort) throw StateError('refresh failed');
              });
          await replace(['a', 'b', 'a', 'b']);
          await db.setOccurrenceCompleted(_repeat, completed: true);
          await db.setOccurrenceCompleted(sibling, completed: true);
          final old = await db.capturePlaylistTarget(_repeat, kind: 'talks');
          await expectLater(replace(['a', 'b'], abort: true), throwsStateError);
          expect(await db.completedOccurrences(_one), {_repeat, sibling});
          expect(await db.capturePlaylistTarget(_repeat, kind: 'talks'), old);

          final undo = removed
              ? await store.removePlaylistWithUndo(_one)
              : null;
          await replace(['b', 'a', 'b']);
          if (!removed) expect(await db.completedOccurrences(_one), {sibling});
          await replace(['a', 'b', 'a', 'b']);
          if (removed) await undo!();
          expect(await db.completedOccurrences(_one), {sibling});
          final fresh = await db.capturePlaylistTarget(_repeat, kind: 'talks');
          expect(fresh, isNot(old));
          await db.applyOccurrenceReceipt(
            _repeat,
            PlaylistReceipt.decode(fresh)!.owner!,
            'fresh',
          );
          expect(await db.completedOccurrences(_one), {sibling, _repeat});
        },
      );
    }

    test(
      'an interrupted Mark all settles before a repeat is replaced',
      () async {
        await db.customStatement(
          "CREATE TRIGGER interrupt BEFORE DELETE ON library_meta "
          "WHEN OLD.key='pending-playlist-checks' "
          "BEGIN SELECT RAISE(ABORT,'interrupted'); END",
        );
        await expectLater(
          store.setOccurrencesCompleted(
            [(courseId: _one, trackId: _a, ordinal: 0), _repeat],
            completed: true,
            beforeCommit: (token) async {
              savedBatch = token;
            },
          ),
          throwsA(isA<SqliteException>()),
        );
        await db.customStatement('DROP TRIGGER interrupt');
        for (final ids in [
          ['a', 'b'],
          ['a', 'b', 'a'],
        ]) {
          await db.playlistTransaction(() async {
            await db.preparePlaylistRefresh('one', ids);
            await refresh(jsonEncode(ids));
          });
        }
        final undo = (await store.removePlaylistWithUndo(_one))!;
        await undo();
        expect(await db.completedOccurrences(_one), isEmpty);
      },
    );

    test('Undo during a shrink cannot revive a missing repeat', () async {
      await db.setOccurrenceCompleted(_repeat, completed: true);
      final undo = (await store.removePlaylistWithUndo(_one))!;
      await db.transaction(() async {
        await db.preparePlaylistRefresh('one', ['a', 'b']);
        await refresh('["a","b"]');
      });
      await undo();
      expect(await db.completedOccurrences(_one), isEmpty);
      await db.transaction(() async {
        await db.preparePlaylistRefresh('one', ['a', 'b', 'a']);
        await refresh('["a","b","a"]');
      });
      expect(await db.completedOccurrences(_one), isEmpty);
    });

    test('a replacement repeat cannot inherit a queued completion', () async {
      Future<void> replace(List<String> ids) => db.transaction(() async {
        await db.preparePlaylistRefresh('one', ids);
        await refresh(jsonEncode(ids));
      });
      Future<PlaylistReceipt> capture() async => PlaylistReceipt.decode(
        await db.capturePlaylistTarget(_repeat, kind: 'talks'),
      )!;
      final original = await capture();
      final old = original.owner!;
      await replace(['b', 'a', 'a']);
      expect((await capture()).owner, old);

      // One event is waiting on SQLite and another is still in the player.
      await replace(['a', 'b']);
      await db.customStatement(
        "CREATE TRIGGER fail_ack BEFORE INSERT ON occurrence_receipts BEGIN SELECT RAISE(ABORT, 'injected'); END",
      );
      await expectLater(
        db.applyOccurrenceReceipt(_repeat, old, 'retry'),
        throwsA(isA<SqliteException>()),
      );
      await db.customStatement('DROP TRIGGER fail_ack');
      await replace(['a', 'b', 'a']);
      await db.applyOccurrenceReceipt(_repeat, old, 'retry');
      await db.applyOccurrenceReceipt(_repeat, old, 'not yet credited');
      expect(await db.completedOccurrences(_one), isEmpty);

      final fresh = await capture();
      expect(fresh.courseOwner, old);
      expect(fresh.owner, isNot(old));
      await replace(['other', 'a', 'b', 'a']);
      expect((await capture()).owner, fresh.owner);
      await store.savePosition(
        _a,
        12000,
        60000,
        completionTarget: fresh.encode(),
      );
      expect((await store.savedPlaces()).single.openedFrom, _repeat);
      await db.applyOccurrenceReceipt(_repeat, fresh.owner!, 'new listen');
      expect(await db.completedOccurrences(_one), {_repeat});

      final id = jsonEncode(['completion', fresh.encode(), 42]);
      credits.add(id);
      expect(
        await store.setOccurrencesCompleted([_repeat], completed: false),
        isTrue,
      );
      final undo = (await store.removePlaylistWithUndo(_one))!;
      await db.applyOccurrenceReceipt(_repeat, fresh.owner!, id);
      await undo();
      await db.applyOccurrenceReceipt(_repeat, fresh.owner!, id);
      expect(await db.completedOccurrences(_one), isEmpty);
    });

    test('Undo rechecks a late receipt against the current copy', () async {
      final owner = (await db.playlistOwner(_one))!;
      final undo = (await store.removePlaylistWithUndo(_one))!;
      await db.applyOccurrenceReceipt(_repeat, owner, 'late');
      for (final ids in [
        ['a', 'b'],
        ['a', 'b', 'a'],
      ]) {
        await db.transaction(() async {
          await db.preparePlaylistRefresh('one', ids);
          await refresh(jsonEncode(ids));
        });
      }
      await undo();
      expect(await db.completedOccurrences(_one), isEmpty);
      final target = await db.capturePlaylistTarget(_repeat, kind: 'practice');
      final added = PlaylistReceipt.decode(target)!.owner!;
      final restore = (await store.removePlaylistWithUndo(_one))!;
      await db.applyOccurrenceReceipt(_repeat, added, 'new');
      await restore();
      expect(await db.completedOccurrences(_one), {_repeat});
    });

    test(
      'late completion has no effect on a new copy after remove and add',
      () async {
        final original = (await db.playlistOwner(_one))!;
        expect(await db.playlistOwner(_one), original);
        await store.remove(_one);
        expect(await db.playlistOwner(_one), isNull);
        await store.add(_course(_one));
        final added = (await db.playlistOwner(_one))!;
        expect(added, isNot(original));
        await db.applyOccurrenceReceipt(_repeat, original, 'old');
        expect(await db.completedOccurrences(_one), isEmpty);
        await db.applyOccurrenceReceipt(_repeat, added, 'new');
        expect(await db.completedOccurrences(_one), {_repeat});
      },
    );

    test(
      'Undo restores owner and ACKs but never rechecks a cleared replay',
      () async {
        final owner = (await db.playlistOwner(_one))!;
        await db.applyOccurrenceReceipt(_repeat, owner, 'once');
        await db.setOccurrenceCompleted(_repeat, completed: false);
        final undo = (await store.removePlaylistWithUndo(_one))!;
        await undo();
        expect(await db.playlistOwner(_one), owner);
        await db.applyOccurrenceReceipt(_repeat, owner, 'once');
        expect(await db.completedOccurrences(_one), isEmpty);
        await db.applyOccurrenceReceipt(_repeat, owner, 'twice');
        expect(await db.completedOccurrences(_one), {_repeat});
      },
    );

    test(
      'Undo includes a receipt delivered during removal exactly once',
      () async {
        final owner = (await db.playlistOwner(_one))!;
        final undo = (await store.removePlaylistWithUndo(_one))!;
        await db.applyOccurrenceReceipt(_repeat, owner, 'during');
        expect(await db.completedOccurrences(_one), isEmpty);
        await db.customStatement(
          "CREATE TRIGGER fail_ack BEFORE INSERT ON occurrence_receipts BEGIN SELECT RAISE(ABORT, 'injected'); END",
        );
        await expectLater(undo(), throwsA(isA<SqliteException>()));
        expect(await store.contains(_one), isFalse);
        await db.customStatement('DROP TRIGGER fail_ack');
        await undo();
        expect(await db.completedOccurrences(_one), {_repeat});
        await db.setOccurrenceCompleted(_repeat, completed: false);
        await db.applyOccurrenceReceipt(_repeat, owner, 'during');
        expect(await db.completedOccurrences(_one), isEmpty);
      },
    );

    test(
      'Undo does not revive a cleared or absent row from late delivery',
      () async {
        final owner = (await db.playlistOwner(_one))!;
        await db.applyOccurrenceReceipt(_repeat, owner, 'old');
        await db.setOccurrenceCompleted(_repeat, completed: false);
        final undo = (await store.removePlaylistWithUndo(_one))!;
        await db.applyOccurrenceReceipt(_repeat, owner, 'old');
        await refresh('["a","b"]');
        await db.applyOccurrenceReceipt(_repeat, owner, 'late');
        await refresh('["a","b","a"]');
        await db.applyOccurrenceReceipt(_repeat, owner, 'late');
        await undo();
        await db.applyOccurrenceReceipt(_repeat, owner, 'late');
        expect(await db.completedOccurrences(_one), isEmpty);
      },
    );

    test(
      'a stale manual batch changes neither repeats nor shared checks',
      () async {
        const third = (courseId: _one, trackId: _a, ordinal: 2);
        var sharedWrites = 0;
        for (final complete in [true, false]) {
          final saved = await store.setOccurrencesCompleted(
            [_repeat, third],
            completed: complete,
            beforeCommit: (_) async {
              sharedWrites++;
            },
          );
          expect(saved, isFalse);
          expect(await db.completedOccurrences(_one), isEmpty);
        }
        expect(sharedWrites, 0);
        await refresh('["a","a","b","a"]');
        expect(
          await store.setOccurrencesCompleted([third], completed: true),
          isTrue,
        );
        expect(await db.completedOccurrences(_one), {third});
      },
    );

    test('a later individual clear wins over a mixed Mark all', () async {
      final batch = store.setOccurrencesCompleted(
        [(courseId: _one, trackId: _a, ordinal: 0), _repeat],
        completed: true,
        beforeCommit: (token) async {
          savedBatch = token;
        },
      );
      final clear = store.setOccurrencesCompleted([_repeat], completed: false);
      expect(await Future.wait([batch, clear]), [true, true]);
      expect(await db.completedOccurrences(_one), isEmpty);
    });

    test('a mixed edit recovers only after the shared save', () async {
      Future<bool> edit(bool saved) => store.setOccurrencesCompleted(
        [(courseId: _one, trackId: _a, ordinal: 0), _repeat],
        completed: true,
        beforeCommit: (token) async {
          if (saved) savedBatch = token;
          throw StateError('interrupted');
        },
      );
      await expectLater(edit(false), throwsStateError);
      expect(await db.completedOccurrences(_one), isEmpty);
      expect(await db.metaValue('pending-playlist-checks'), isNull);
      expect(await edit(true), isTrue);
      expect(await db.completedOccurrences(_one), {_repeat});
      expect(await db.metaValue('pending-playlist-checks'), isNull);
      await db.setOccurrenceCompleted(_repeat, completed: false);
      await expectLater(edit(false), throwsStateError);
      expect(await db.completedOccurrences(_one), isEmpty);
    });

    test('cold recovery requires the saved token and the same owner', () async {
      final dir = await Directory.systemTemp.createTemp('batch');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/library.sqlite');
      LibraryDatabase open() => LibraryDatabase(
        NativeDatabase(file),
        readBatchToken: () async => savedBatch,
      );
      final first = open();
      await LibraryStore(first).add(_course(_one));
      final owner = (await first.playlistOwner(_one))!;
      await first.close();
      for (final keep in [false, true]) {
        for (final saved in [false, true]) {
          final journal = open();
          await journal.setMeta(
            'pending-playlist-checks',
            jsonEncode([
              'batch',
              _one,
              keep ? owner : 'replaced',
              true,
              [
                [_a, 1],
              ],
            ]),
          );
          await journal.close();
          savedBatch = saved ? 'batch' : 'older';
          final next = open();
          expect(
            await next.completedOccurrences(_one),
            keep && saved ? {_repeat} : isEmpty,
          );
          expect(await next.metaValue('pending-playlist-checks'), isNull);
          await next.setOccurrenceCompleted(_repeat, completed: false);
          await next.close();
        }
      }
      final last = open();
      expect(await last.completedOccurrences(_one), isEmpty);
      await last.close();
    });

    for (final bulk in [false, true]) {
      test('clear before receipt retry survives Undo (bulk: $bulk)', () async {
        final owner = (await db.playlistOwner(_one))!;
        final target = PlaylistReceipt(_repeat, owner).encode();
        final id = jsonEncode(['completion', target, 42]);
        await db.setOccurrenceCompleted(_repeat, completed: true);
        credits.add(id);
        await db.customStatement(
          "CREATE TRIGGER fail_ack BEFORE INSERT ON occurrence_receipts BEGIN SELECT RAISE(ABORT, 'injected'); END",
        );
        await expectLater(
          db.applyOccurrenceReceipt(_repeat, owner, id),
          throwsA(isA<SqliteException>()),
        );
        await db.customStatement('DROP TRIGGER fail_ack');
        final saved = await store.setOccurrencesCompleted(
          [if (bulk) (courseId: _one, trackId: _a, ordinal: 0), _repeat],
          completed: false,
          beforeCommit: bulk
              ? (token) async {
                  savedBatch = token;
                  throw StateError('interrupted after preferences');
                }
              : null,
        );
        expect(saved, isTrue);
        expect(await db.completedOccurrences(_one), isEmpty);
        final undo = (await store.removePlaylistWithUndo(_one))!;
        await db.applyOccurrenceReceipt(_repeat, owner, id);
        await undo();
        await db.applyOccurrenceReceipt(_repeat, owner, id);
        expect(await db.completedOccurrences(_one), isEmpty);
        final fresh = jsonEncode(['completion', target, 41]);
        await db.applyOccurrenceReceipt(_repeat, owner, fresh);
        expect(await db.completedOccurrences(_one), {_repeat});
      });
    }

    test('failed receipt rolls back the check and retry commits both', () async {
      final owner = (await db.playlistOwner(_one))!;
      await db.customStatement(
        "CREATE TRIGGER fail_ack BEFORE INSERT ON occurrence_receipts BEGIN SELECT RAISE(ABORT, 'injected'); END",
      );
      await expectLater(
        db.applyOccurrenceReceipt(_repeat, owner, 'one'),
        throwsA(isA<SqliteException>()),
      );
      expect(await db.completedOccurrences(_one), isEmpty);
      await db.customStatement('DROP TRIGGER fail_ack');
      await db.applyOccurrenceReceipt(_repeat, owner, 'one');
      expect(await db.completedOccurrences(_one), {_repeat});
    });

    test(
      'navigation and a queued pause cannot relabel the saved repeat',
      () async {
        final owner = (await db.playlistOwner(_one))!;
        final target = PlaylistReceipt(_repeat, owner).encode();
        await store.noteSessionOccurrence(_repeat);
        await store.savePosition(_a, 20000, 120000, completionTarget: target);
        await store.noteSessionOrigin(_a, _one);
        expect((await store.savedPlaces()).single.openedFrom, _repeat);
        await store.noteSessionOrigin(_a, _two);
        await store.savePosition(_a, 24000, 120000, completionTarget: target);
        final place = (await store.savedPlaces()).single;
        expect(place.openedFrom, _repeat);
        expect(place.point.positionMs, 24000);
        final undo = (await store.removePlaylistWithUndo(_one))!;
        expect((await store.savedPlaces()).single.openedFrom, isNull);
        await undo();
        expect((await store.savedPlaces()).single.openedFrom, _repeat);
        await store.savePosition(_a, 25000, 120000, completionTarget: '');
        expect((await store.savedPlaces()).single.openedFrom, isNull);
      },
    );

    test(
      'a native pause saves the playing copy even after a different row opens',
      () async {
        final tracker = PlaybackPositionTracker(
          store,
          parentsOf: (_) async => [_one],
        );
        final owner = (await db.playlistOwner(_one))!;
        final target = PlaylistReceipt(_repeat, owner).encode();
        Future<void> tick(int ms, bool playing) => tracker.onState(
          trackId: _a,
          positionMs: ms,
          durationMs: 120000,
          fileId: 'file',
          completionTarget: target,
          isPlaying: playing,
          isCompleted: false,
        );
        await tick(20000, true);
        await store.noteSessionOrigin(_a, _one);
        expect((await store.savedPlaces()).single.openedFrom, _repeat);
        await tick(21000, false);
        final saved = (await store.savedPlaces()).single;
        expect(saved.openedFrom, _repeat);
        expect(saved.point.positionMs, 21000);
      },
    );

    test(
      'video playback from a personal course retains its own context',
      () async {
        const personal = 'my-course-1';
        await store.noteSessionOrigin(_a, personal);
        await store.savePosition(_a, 20000, 120000, completionTarget: '');
        await store.noteSessionOrigin(_a, _two);
        expect((await store.savedPlaces()).single.openedFrom, (
          courseId: personal,
          trackId: _a,
          ordinal: 0,
        ));
      },
    );

    tearDown(() async {
      store.dispose();
      await db.close();
    });

    test(
      'a delayed playlist origin cannot displace a newer saved course',
      () async {
        const other = (courseId: _two, trackId: _a, ordinal: 1);
        await store.remove(_one);
        await store.noteSessionOccurrence(other);
        await store.noteSessionOccurrence(_repeat);
        await store.add(_course(_one));
        expect(await store.sessionOccurrence(_a), other);
      },
    );

    test(
      'Undo restores the exact entry, contexts and checks in one revision',
      () async {
        await store.setTitle(_one, 'My series');
        await store.setGroup(_one, LibraryGroup.talks);
        await store.touchPlayed([_one]);
        await store.noteSessionOccurrence(_repeat);
        await store.noteSessionOrigin(_b, _one);
        await db.setOccurrenceCompleted(_repeat, completed: true);
        final entry = await db.entryById(_one);
        final origin = await db.sessionContextOf(_a);
        final undo = (await store.removePlaylistWithUndo(_one))!;
        expect(await store.contains(_one), isFalse);
        expect(await store.sessionContext(_a), isNull);
        expect(await store.sessionContext(_b), isNull);
        expect(await db.completedOccurrences(_one), isEmpty);
        final revision = store.revision.value;
        await undo();
        expect(store.revision.value, revision + 1);
        expect(await db.entryById(_one), entry);
        expect(await db.sessionContextOf(_a), origin);
        expect(await store.sessionOccurrence(_b), (
          courseId: _one,
          trackId: _b,
          ordinal: 0,
        ));
        expect(await db.completedOccurrences(_one), {_repeat});
        await store.remove(_one);
        await undo();
        expect(await store.contains(_one), isFalse);
      },
    );

    test(
      'a late first occurrence cannot replace a newer origin before Undo',
      () async {
        await store.noteSessionOccurrence(_repeat);
        final undo = (await store.removePlaylistWithUndo(_one))!;
        await store.noteSessionOrigin(_a, _two);
        await store.noteSessionOrigin(_a, _one);
        expect(await store.sessionContext(_a), _two);
        await undo();
        expect(await store.sessionContext(_a), _two);
      },
    );

    test(
      'a fresh tap on an unsaved playlist forgets the previous course',
      () async {
        await store.noteSessionOccurrence(_repeat);
        final undo = (await store.removePlaylistWithUndo(_one))!;
        await store.noteSessionContext(_a, 'my-course-personal');
        await store.startPlaylistOccurrence((
          courseId: _one,
          trackId: _a,
          ordinal: 0,
        ));
        expect(await store.sessionContext(_a), isNull);
        await undo();
        expect(await store.sessionContext(_a), isNull);
        await store.startPlaylistOccurrence(_repeat);
        expect(await store.sessionOccurrence(_a), _repeat);
      },
    );

    test('a rolled-back re-add does not consume an older Undo', () async {
      await db.setOccurrenceCompleted(_repeat, completed: true);
      final undo = (await store.removePlaylistWithUndo(_one))!;
      await expectLater(
        db.transaction(() async {
          await db.insertEntry(
            LibraryEntriesCompanion.insert(
              sourceId: _one,
              kind: 'course',
              title: 'Replacement',
              addedAt: DateTime.now(),
            ),
          );
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(await store.contains(_one), isFalse);
      await undo();
      expect(await db.completedOccurrences(_one), {_repeat});
      expect((await store.entry(_one))!.displayTitle, _one);
    });

    test('Undo respects both a new origin and a direct start', () async {
      await store.noteSessionOccurrence(_repeat);
      await store.noteSessionOrigin(_b, _one);
      final undo = (await store.removePlaylistWithUndo(_one))!;
      await store.noteSessionOrigin(_a, _two);
      await store.noteSessionOrigin(_b, null);
      await undo();
      expect(await store.sessionContext(_a), _two);
      expect(await store.sessionContext(_b), isNull);
    });

    test(
      'Undo preserves the title, group and progress of a later re-add',
      () async {
        await store.setTitle(_one, 'Old name');
        await store.setGroup(_one, LibraryGroup.talks);
        await store.noteSessionOccurrence(_repeat);
        await db.setOccurrenceCompleted(_repeat, completed: true);
        final undo = (await store.removePlaylistWithUndo(_one))!;
        await store.add(_course(_one));
        await store.setTitle(_one, 'New name');
        final revision = store.revision.value;
        await undo();
        expect(store.revision.value, revision);
        expect((await store.entry(_one))!.displayTitle, 'New name');
        expect((await store.entry(_one))!.groupOverride, isNull);
        expect(await store.sessionOccurrence(_a), isNull);
        expect(await db.completedOccurrences(_one), isEmpty);
      },
    );

    test('an older Undo cannot reverse a second removal', () async {
      final undo = (await store.removePlaylistWithUndo(_one))!;
      await store.add(_course(_one));
      await store.remove(_one);
      await undo();
      expect(await store.contains(_one), isFalse);
    });

    test('failed Undo restores nothing and can be retried', () async {
      await store.noteSessionOccurrence(_repeat);
      await db.setOccurrenceCompleted(_repeat, completed: true);
      final undo = (await store.removePlaylistWithUndo(_one))!;
      final revision = store.revision.value;
      await db.customStatement('''
        CREATE TRIGGER block_origin BEFORE INSERT ON session_contexts
        BEGIN SELECT RAISE(ABORT, 'blocked'); END
      ''');
      await expectLater(undo(), throwsA(isA<SqliteException>()));
      expect(store.revision.value, revision);
      expect(await store.contains(_one), isFalse);
      expect(await store.sessionContext(_a), isNull);
      expect(await db.completedOccurrences(_one), isEmpty);
      await db.customStatement('DROP TRIGGER block_origin');
      await undo();
      expect(await store.sessionOccurrence(_a), _repeat);
      expect(await db.completedOccurrences(_one), {_repeat});
    });

    test(
      'SQLite defaults a missing context ordinal to zero and rejects invalid values',
      () async {
        await db.customStatement(
          'INSERT INTO session_contexts (track_id, course_id, updated_at) VALUES (?, ?, 0)',
          [_a, _one],
        );
        expect((await db.sessionContextOf(_a))!.ordinal, 0);
        for (final ordinal in [null, -1]) {
          await expectLater(
            db.customStatement('UPDATE session_contexts SET ordinal = ?', [
              ordinal,
            ]),
            throwsA(isA<SqliteException>()),
          );
        }
      },
    );

    test(
      'a later open resets the ordinal, and a direct start clears it',
      () async {
        await store.noteSessionOccurrence(_repeat);
        expect(await store.sessionContext(_a), _one);
        expect(await store.sessionOccurrence(_a), _repeat);
        await store.noteSessionOrigin(_a, _one);
        expect((await store.sessionOccurrence(_a))!.ordinal, 0);
        await store.noteSessionOccurrence((
          courseId: _two,
          trackId: _a,
          ordinal: 2,
        ));
        await store.noteSessionContext(_a, _one);
        expect((await store.sessionOccurrence(_a))!.ordinal, 0);
        await store.noteSessionOrigin(_a, null);
        expect(await store.sessionOccurrence(_a), isNull);
      },
    );

    test(
      'repeats are isolated by course, track and ordinal, including undo',
      () async {
        const third = (courseId: _one, trackId: _a, ordinal: 2);
        const otherVideo = (courseId: _one, trackId: _b, ordinal: 1);
        const otherCourse = (courseId: _two, trackId: _a, ordinal: 1);
        for (final key in [_repeat, _repeat, third, otherVideo, otherCourse]) {
          await db.setOccurrenceCompleted(key, completed: true);
        }
        expect(await db.completedOccurrences(_one), {
          _repeat,
          third,
          otherVideo,
        });
        await db.setOccurrenceCompleted(_repeat, completed: false);
        expect(await db.completedOccurrences(_one), {third, otherVideo});
        expect(await db.completedOccurrences(_two), {otherCourse});
      },
    );

    test(
      'neither the API nor SQLite accepts a first or negative ordinal',
      () async {
        for (final ordinal in [0, -1]) {
          await expectLater(
            db.setOccurrenceCompleted((
              courseId: _one,
              trackId: _a,
              ordinal: ordinal,
            ), completed: true),
            throwsArgumentError,
          );
          await expectLater(
            db.customStatement(
              'INSERT INTO occurrence_completions (course_id, track_id, ordinal) VALUES (?, ?, ?)',
              [_one, _a, ordinal],
            ),
            throwsA(isA<SqliteException>()),
          );
        }
        expect(await db.completedOccurrences(_one), isEmpty);
      },
    );

    test(
      'removing a saved playlist clears just its progress and origins',
      () async {
        const other = (courseId: _two, trackId: _a, ordinal: 1);
        await store.add(
          const LibraryDraft(
            sourceId: _a,
            kind: LibraryKind.single,
            title: 'Video A',
          ),
        );
        await db.setOccurrenceCompleted(_repeat, completed: true);
        await db.setOccurrenceCompleted(other, completed: true);
        await store.noteSessionOccurrence(_repeat);
        await store.noteSessionOrigin(_b, _two);
        await store.savePosition(_a, 90000, 600000);
        await store.remove(_a);
        expect(await db.completedOccurrences(_one), {_repeat});
        expect(await store.sessionOccurrence(_a), _repeat);
        await store.remove(_one);
        expect(await store.sessionOccurrence(_a), isNull);
        expect(await store.sessionContext(_b), _two);
        expect((await store.resumePoint(_a))!.positionMs, 90000);
        expect(await db.completedOccurrences(_one), isEmpty);
        expect(await db.completedOccurrences(_two), {other});
        await db.setOccurrenceCompleted(_repeat, completed: true);
        await store.add(_course(_one));
        expect(await db.completedOccurrences(_one), isEmpty);
      },
    );

    test(
      'failed cleanup rolls back removal, checks and origin together',
      () async {
        await db.setOccurrenceCompleted(_repeat, completed: true);
        await store.noteSessionOccurrence(_repeat);
        final revision = store.revision.value;
        await db.customStatement('''
        CREATE TRIGGER block_cleanup BEFORE DELETE ON session_contexts
        BEGIN SELECT RAISE(ABORT, 'blocked'); END
      ''');
        await expectLater(store.remove(_one), throwsA(isA<SqliteException>()));
        expect(store.revision.value, revision);
        expect(await store.contains(_one), isTrue);
        expect(await db.completedOccurrences(_one), {_repeat});
        expect(await store.sessionOccurrence(_a), _repeat);
      },
    );
  });

  group('schema 6 upgrade', () {
    late File file;
    setUp(() async {
      final dir = Directory.systemTemp.createTempSync('playlist_upgrade');
      addTearDown(() => dir.deleteSync(recursive: true));
      file = File('${dir.path}/library.sqlite');
      final db = LibraryDatabase(NativeDatabase(file));
      final store = LibraryStore(db);
      await store.add(_course(_one));
      await store.savePosition(_a, 90000, 600000);
      await store.noteSessionOrigin(_a, _one);
      store.dispose();
      await db.close();
      final old = sqlite3.open(file.path);
      old.execute('DROP TABLE occurrence_receipts');
      for (final column in [
        'origin_course',
        'origin_ordinal',
        'origin_owner',
      ]) {
        old.execute('ALTER TABLE playback_positions DROP COLUMN $column');
      }
      old.execute('DROP TABLE occurrence_completions');
      old.execute('ALTER TABLE session_contexts DROP COLUMN ordinal');
      old.execute('PRAGMA user_version = 6');
      old.dispose();
    });

    for (final ordinal in [0, 1]) {
      test(
        'v7 bookmarks retain copy $ordinal through migration and Undo',
        () async {
          final first = LibraryDatabase(NativeDatabase(file));
          await first.setOccurrenceCompleted(_repeat, completed: true);
          if (ordinal == 1) await first.saveSessionOccurrence(_repeat);
          await first.close();
          final old = sqlite3.open(file.path);
          old.execute('DROP TABLE occurrence_receipts');
          for (final column in [
            'origin_course',
            'origin_ordinal',
            'origin_owner',
          ]) {
            old.execute('ALTER TABLE playback_positions DROP COLUMN $column');
          }
          old.userVersion = 7;
          old.dispose();
          final db = LibraryDatabase(NativeDatabase(file));
          addTearDown(db.close);
          expect(await db.completedOccurrences(_one), {_repeat});
          final owner = (await db.playlistOwner(_one))!;
          await db.applyOccurrenceReceipt(_repeat, owner, 'receipt');
          expect(await db.select(db.occurrenceReceipts).get(), hasLength(1));
          await db.saveSessionOccurrence(_repeat);
          final saved = (await db.recentPositions()).single;
          expect(saved.originCourse, _one);
          expect(saved.originOrdinal, ordinal);
          expect(saved.originOwner, owner);
          final library = LibraryStore(db);
          addTearDown(library.dispose);
          final undo = (await library.removePlaylistWithUndo(_one))!;
          expect((await library.savedPlaces()).single.openedFrom, isNull);
          await undo();
          expect(
            (await library.savedPlaces()).single.openedFrom?.ordinal,
            ordinal,
          );
          await library.remove(_one);
          await library.add(_course(_one));
          expect((await library.savedPlaces()).single.openedFrom, isNull);
        },
      );
    }

    for (final staleVersion in [1, 3]) {
      test(
        'retry after migration committed with the old v$staleVersion stamp',
        () async {
          final first = LibraryDatabase(NativeDatabase(file));
          await first.saveSessionOccurrence(_repeat);
          await first.setOccurrenceCompleted(_repeat, completed: true);
          await first.close();

          // An interruption between onUpgrade committing and Drift's stamp.
          final old = sqlite3.open(file.path);
          old.userVersion = staleVersion;
          old.dispose();
          final db = LibraryDatabase(NativeDatabase(file));
          addTearDown(db.close);
          expect((await db.sessionContextOf(_a))!.ordinal, 1);
          expect(await db.completedOccurrences(_one), {_repeat});
          expect((await db.entryById(_one))!.title, _one);
          final version = await db
              .customSelect('PRAGMA user_version')
              .getSingle();
          expect(version.read<int>('user_version'), 8);
        },
      );
    }

    test(
      'existing saves, positions and origins survive and use ordinal zero',
      () async {
        final db = LibraryDatabase(NativeDatabase(file));
        final store = LibraryStore(db);
        addTearDown(() async {
          store.dispose();
          await db.close();
        });
        expect(await store.contains(_one), isTrue);
        expect((await store.resumePoint(_a))!.positionMs, 90000);
        expect(await store.sessionOccurrence(_a), (
          courseId: _one,
          trackId: _a,
          ordinal: 0,
        ));
        expect(await db.completedOccurrences(_one), isEmpty);
        await db.setOccurrenceCompleted(_repeat, completed: true);
        expect(await db.completedOccurrences(_one), {_repeat});
      },
    );

    test(
      'failed table creation rolls back the added context column and retries',
      () async {
        final old = sqlite3.open(file.path);
        old.execute(
          'CREATE INDEX occurrence_completions ON session_contexts(track_id)',
        );
        old.dispose();
        final broken = LibraryDatabase(NativeDatabase(file));
        await expectLater(broken.allEntries(), throwsA(isA<SqliteException>()));
        await broken.close();

        final check = sqlite3.open(file.path);
        expect(check.userVersion, 6);
        expect(
          check.select(
            "SELECT * FROM pragma_table_info('session_contexts') WHERE name = 'ordinal'",
          ),
          isEmpty,
        );
        check.execute('DROP INDEX occurrence_completions');
        check.dispose();
        final db = LibraryDatabase(NativeDatabase(file));
        addTearDown(db.close);
        expect((await db.sessionContextOf(_a))!.ordinal, 0);
        expect(await db.completedOccurrences(_one), isEmpty);
      },
    );
  });
}
