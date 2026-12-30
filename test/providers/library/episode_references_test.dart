import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/strings/shared_preference_constants.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/local_audio_completed.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/providers/dharma_seed/dharma_seed_providers.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/providers/shared_preference/shared_preference_provider.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/repositories/downloader/downloader_repository.dart';
import 'package:medito/utils/stats_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/library_fixtures.dart';

class _Stats extends Fake implements StatsManager {
  @override
  Future<LocalAllStats> get localAllStats async =>
      LocalAllStats.empty().copyWith(
        audioCompleted: [LocalAudioCompleted(timestamp: 1, id: 'history')],
        tracksChecked: ['checked'],
      );
}

class _Files extends Fake implements DownloaderRepository {
  @override
  Future<bool> isFileDownloaded(String name) async {
    if (name == 'error-error.mp3') throw StateError('unavailable');
    return name == 'offline-offline.mp3';
  }
}

void main() {
  test('manual matches reject IDs still in use outside the library', () async {
    SharedPreferences.setMockInitialValues({
      SharedPreferenceConstants.pinnedCourseIds: <String>['pinned'],
    });
    final prefs = await SharedPreferences.getInstance();
    final h = LibraryHarness.create();
    addTearDown(h.dispose);
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        libraryDatabaseProvider.overrideWithValue(h.db),
        libraryStoreProvider.overrideWithValue(h.store),
        dharmaSeedSourceProvider.overrideWithValue(h.dharmaSeed),
        contentSourcesProvider.overrideWithValue([]),
        youtubeAvailableProvider.overrideWithValue(false),
        statsManagerProvider.overrideWithValue(_Stats()),
        downloaderRepositoryProvider.overrideWithValue(_Files()),
      ],
    );
    addTearDown(container.dispose);
    final inUse = container.read(importServiceProvider).episodeInUse!;
    const url = 'https://example.org/café.mp3';
    expect(await inUse('unused', url), isFalse);
    for (final id in ['history', 'checked', 'pinned', 'offline', 'error']) {
      expect(await inUse(id, url), isTrue, reason: id);
    }
    const listed = Track(
      id: 'listed',
      title: 'Kept',
      description: '',
      coverUrl: '',
      isPublished: true,
      hasBackgroundSound: false,
    );
    await prefs.setString(
      SharedPreferenceConstants.downloads,
      jsonEncode([listed]),
    );
    expect(await inUse('listed', url), isTrue);
    await prefs.setString(SharedPreferenceConstants.downloads, 'invalid');
    expect(await inUse('unused', url), isTrue);
  });
}
