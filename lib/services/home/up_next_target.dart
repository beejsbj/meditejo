import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/providers/home/continue_provider.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/services/home/continue_rules.dart';

const _rowPrefix = 'up-next-v1-';

/// Both native widgets use the saved track ID solely as a tap path segment.
/// A playlist needs an opaque row identity there, including for its first copy.
/// The digest only compares snapshots. Course details come from live Continue.
String upNextWidgetTarget(ContinueItem? item) {
  if (item == null || item.trackId.isEmpty) return '';
  if (item.courseId?.startsWith('yt-playlist-') != true) return item.trackId;
  final row = jsonEncode([item.trackId, item.courseId, item.occurrenceOrdinal]);
  return '$_rowPrefix${sha256.convert(utf8.encode(row))}';
}

/// Only the two native Up Next URL forms carry a row. Check older widget
/// links with bare video IDs too, so they cannot silently play copy zero.
bool isUpNextVideoTap(Uri uri) {
  if (uri.scheme != 'meditejo' ||
      uri.queryParametersAll['source']?.singleOrNull != 'home_widget' ||
      uri.queryParametersAll['widget']?.singleOrNull != 'up_next') {
    return false;
  }
  final target = switch ((uri.host, uri.pathSegments)) {
    ('meditejo', ['tracks', final id]) || ('tracks', [final id]) => id,
    _ => '',
  };
  return target.startsWith(_rowPrefix) || target.startsWith('yt-video-');
}

/// Hold a listener during a cold launch, even if Home is hidden. A stale
/// widget must not pick a different course or copy of the same recording.
Future<ContinueItem?> resolveUpNextVideoTap(
  ProviderContainer container,
  Uri uri,
) async {
  if (!isUpNextVideoTap(uri)) return null;
  final live = container.listen(continueItemsProvider, (_, _) {});
  try {
    final items = await container.read(continueItemsProvider.future);
    final first = items.firstOrNull;
    if (first == null || upNextWidgetTarget(first) != uri.pathSegments.last) {
      return null;
    }
    final course = first.courseId;
    if (course != null && course.startsWith('yt-playlist-')) {
      if (!await container.read(libraryStoreProvider).contains(course)) {
        return null;
      }
    }
    final latest = live.read();
    if (latest.isLoading ||
        latest.hasError ||
        latest.value?.firstOrNull != first) {
      return null;
    }
    return first;
  } catch (_) {
    // A failed check leaves the widget with no verified destination.
    return null;
  } finally {
    live.close();
  }
}
