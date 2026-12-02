import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/models/explore/track_search_model.dart';
import 'package:medito/models/pack/pack_model.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/services/audiobookshelf/abs_client.dart';
import 'package:medito/services/audiobookshelf/abs_ids.dart';
import 'package:medito/services/audiobookshelf/abs_models.dart';
import 'package:medito/services/audiobookshelf/abs_store.dart';
import 'package:medito/services/content/content_source.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/local_catalogue.dart';
import 'package:medito/utils/logger.dart';

/// Whether the source is set up, and as whom.
@immutable
class AbsStatus {
  const AbsStatus({this.host, this.username = '', this.courseCount = 0});

  static const disconnected = AbsStatus();

  /// The server's host name; null when no server is set.
  final String? host;
  final String username;
  final int courseCount;

  bool get connected => host != null;
}

/// A course on the Audiobookshelf screen: its summary and session count.
typedef AbsCourseRow = ({PackModel pack, int sessions});

/// The user's own Audiobookshelf server as a content source (`abs-`).
///
/// The user enters the server address and an API key once; both live in
/// secure storage ([AbsCredentialStore]). Each library item the key can see
/// is a course and each of its audio files a session, in the item's track
/// order. Audio streams from the server with the key; downloads use the same
/// address, so a downloaded session plays offline like any other.
///
/// Nothing is fetched until [refresh] (the Audiobookshelf screen calls it) or
/// a course is opened. What was read is kept on the device ([AbsContentCache])
/// so saved courses and sessions still open without a network.
///
/// Practice or Talks comes from the item's genres and tags ([absGroupOf]),
/// and the user's own choice in the library overrides it.
class AbsSource
    implements ContentSource, SavableContentSource, ParentedContentSource {
  AbsSource({
    required this.credentials,
    required this.cache,
    this.library,
    http.Client Function()? httpClient,
  }) : _httpClient = httpClient ?? http.Client.new;

  final AbsCredentialStore credentials;
  final AbsContentCache cache;

  /// The user's library, where saves go. Null in tests that only read.
  final LibraryStore? library;
  final http.Client Function() _httpClient;

  /// Changes whenever the connection or the course list changes.
  final ValueNotifier<int> revision = ValueNotifier(0);

  static const _itemsKey = 'items';
  static const _userKey = 'user';
  static String _itemKey(String itemId) => 'item:$itemId';

  Future<AbsCredentials?>? _credentials;
  bool _credentialsFailed = false;

  /// Counts connections and disconnections, so a read that was started for
  /// an earlier one does not write its result after the change.
  int _generation = 0;
  List<AbsItem>? _items;
  final Map<String, AbsItem> _full = {};

  @override
  String get prefix => absPrefix;

  /// The stored address and key; null when none is set or the secure store
  /// cannot be read (a platform without one), so the source stays inert. An
  /// answer is kept, but a failed read is not: one transient Keystore error
  /// must not switch the source off until the app restarts.
  Future<AbsCredentials?> _creds() async {
    final read = _credentials ??= () async {
      try {
        return await credentials.read();
      } catch (e) {
        AppLogger.w('ABS', 'Credentials not readable: ${e.runtimeType}');
        _credentialsFailed = true;
        return null;
      }
    }();
    final creds = await read;
    if (_credentialsFailed) {
      _credentialsFailed = false;
      if (identical(_credentials, read)) _credentials = null;
    }
    return creds;
  }

  Future<AbsClient?> _client() async {
    final creds = await _creds();
    return creds == null ? null : AbsClient(creds, client: _httpClient());
  }

  // ------------------------------------------------------------ connection

  Future<AbsStatus> status() async {
    final creds = await _creds();
    if (creds == null) return AbsStatus.disconnected;
    return AbsStatus(
      host: creds.host,
      username: await cache.read(_userKey) ?? '',
      courseCount: (await _cachedItems()).length,
    );
  }

  /// Checks the address and key against the server, then keeps them and
  /// reads the course list. Throws [AbsException] when the server refuses or
  /// cannot be reached, and keeps nothing then.
  Future<AbsStatus> connect(String serverUrl, String apiKey) async {
    final url = AbsCredentials.normaliseUrl(serverUrl);
    final key = apiKey.trim();
    if (url == null) throw const AbsException(AbsFailure.unreachable, 'url');
    if (key.isEmpty) throw const AbsException(AbsFailure.unauthorized, 'key');
    final creds = AbsCredentials(serverUrl: url, apiKey: key);
    final client = AbsClient(creds, client: _httpClient());
    try {
      final user = await client.me();
      final items = await _readAll(client);
      // The old server's content goes first, and the new address and key
      // only after that: a failure on the way leaves the old connection with
      // less to show, never the new address beside the old server's courses.
      _generation++;
      _items = null;
      _full.clear();
      await cache.clear();
      try {
        await credentials.write(creds);
      } catch (e) {
        AppLogger.w('ABS', 'Credentials not kept: ${e.runtimeType}');
        throw const AbsException(AbsFailure.storage, 'write');
      }
      _credentials = Future.value(creds);
      await cache.write(_userKey, user.username);
      await _keepItems(items);
    } finally {
      client.close();
      revision.value++;
    }
    return status();
  }

  /// Forgets the server: the key, and everything read from it. Downloads stay
  /// until the user deletes them.
  Future<void> disconnect() async {
    _generation++;
    try {
      await credentials.clear();
      _credentials = Future.value(null);
      _items = const [];
      _full.clear();
      await cache.clear();
    } finally {
      // Whatever got done, the screen shows the state that is left.
      revision.value++;
    }
  }

  /// Reads the course list again. Quiet when offline: what is on the device
  /// stays.
  Future<void> refresh() async {
    final client = await _client();
    if (client == null) return;
    final generation = _generation;
    try {
      final items = await _readAll(client);
      // Disconnected, or connected to another server, while this was read.
      if (generation != _generation) return;
      await _keepItems(items);
      revision.value++;
    } catch (e) {
      AppLogger.w('ABS', 'Course list not refreshed: $e');
      if (e is AbsException && e.failure == AbsFailure.unauthorized) rethrow;
    } finally {
      client.close();
    }
  }

  Future<List<AbsItem>> _readAll(AbsClient client) async {
    final user = await client.me();
    var libraries = await client.libraries();
    if (user.libraryIds.isNotEmpty) {
      libraries = libraries
          .where((l) => user.libraryIds.contains(l.id))
          .toList();
    }
    return [
      for (final library in libraries)
        ...await client.libraryItems(library.id),
    ];
  }

  Future<void> _keepItems(List<AbsItem> items) async {
    _items = items;
    await cache.write(
      _itemsKey,
      jsonEncode([for (final item in items) item.toJson()]),
    );
  }

  Future<List<AbsItem>> _cachedItems() async {
    if (_items case final items?) return items;
    final raw = await cache.read(_itemsKey);
    try {
      final list = raw == null ? const [] : jsonDecode(raw) as List;
      return _items = [
        for (final e in list)
          if (e is Map) AbsItem.fromJson(e.cast<String, dynamic>()),
      ];
    } catch (e) {
      AppLogger.w('ABS', 'Cached course list unreadable: $e');
      return _items = const [];
    }
  }

  /// The item with its sessions: from the server when reachable, else as it
  /// was last read. Null when the server does not have it and the device
  /// never read it.
  Future<AbsItem?> _item(String itemId, {bool fresh = true}) async {
    if (!fresh && _full[itemId] != null) return _full[itemId];
    final generation = _generation;
    final client = fresh ? await _client() : null;
    if (client != null) {
      try {
        final item = await client.item(itemId);
        // Disconnected, or connected to another server, while this was
        // read: the old server's course is not kept or shown.
        if (generation != _generation) return null;
        _full[itemId] = item;
        await cache.write(_itemKey(itemId), jsonEncode(item.toJson()));
        return item;
      } on AbsException catch (e) {
        if (e.failure == AbsFailure.server && e.detail == '404') {
          return null;
        }
        AppLogger.w('ABS', 'Course not read from the server: $e');
      } catch (e) {
        AppLogger.w('ABS', 'Course not read from the server: $e');
      } finally {
        client.close();
      }
    }
    if (_full[itemId] case final item?) return item;
    final raw = await cache.read(_itemKey(itemId));
    if (raw == null || generation != _generation) return null;
    try {
      return _full[itemId] = AbsItem.fromJson(
        (jsonDecode(raw) as Map).cast<String, dynamic>(),
      );
    } catch (_) {
      return null;
    }
  }

  // --------------------------------------------------------------- reading

  /// Every course the key can see, by title. From the device; [refresh]
  /// reads the server.
  @override
  Future<List<PackModel>> browsePacks() async {
    final creds = await _creds();
    if (creds == null) return const [];
    return [for (final item in await _cachedItems()) _summary(item)];
  }

  /// The courses grouped by the folder or author above them, in title order,
  /// for the Audiobookshelf screen. Each carries its session count, which the
  /// screen words in the user's language.
  Future<List<({String heading, List<AbsCourseRow> courses})>>
  sections() async {
    final groups = <String, List<AbsCourseRow>>{};
    for (final item in await _cachedItems()) {
      groups
          .putIfAbsent(item.author, () => [])
          .add((pack: _summary(item), sessions: item.trackCount));
    }
    final headings = groups.keys.toList()..sort();
    return [
      for (final heading in headings)
        (heading: heading, courses: groups[heading]!),
    ];
  }

  @override
  Future<PackModel> pack(String id) async {
    final itemId = absItemIdOfCourse(id);
    final item = itemId == null ? null : await _item(itemId);
    if (item == null) throw CatalogueEntryUnavailable('pack', id);
    return _summary(item).copyWith(
      items: [for (final track in item.tracks ?? const []) _row(item, track)],
    );
  }

  @override
  Future<Track> track(String id) async {
    final parts = absPartsOfTrack(id);
    if (parts == null) throw CatalogueEntryUnavailable('track', id);
    final item = await _item(parts.itemId, fresh: false) ??
        await _item(parts.itemId);
    final track = item?.tracks
        ?.where((t) => t.ino == parts.ino)
        .firstOrNull;
    final creds = await _creds();
    if (item == null || track == null || creds == null) {
      throw CatalogueEntryUnavailable('track', id);
    }
    final group =
        await library?.groupOf(id) ??
        await library?.groupOf(absCourseId(item.id)) ??
        item.group;
    final client = AbsClient(creds, client: _httpClient());
    final url = client.streamUrl(item.id, track.ino);
    client.close();
    return Track(
      id: id,
      title: track.title,
      subtitle: item.title,
      description: item.description,
      coverUrl: '',
      isPublished: true,
      hasBackgroundSound: group == LibraryGroup.practice,
      artist: TrackArtist(
        name: item.author.isEmpty ? item.title : item.author,
        path: '',
      ),
      voices: [
        TrackVoice(
          guideName: item.author.isEmpty ? null : item.author,
          audioFiles: [
            TrackAudioFile(id: id, path: url, duration: track.durationMs),
          ],
        ),
      ],
    );
  }

  /// Sessions per course, for completion ticks: only courses already read,
  /// so this never waits on the network.
  @override
  Future<Map<String, List<String>>> packTrackIds({
    Set<String> startedTrackIds = const {},
  }) async {
    final ids = <String, List<String>>{};
    for (final item in await _cachedItems()) {
      final full = await _item(item.id, fresh: false);
      final tracks = full?.tracks;
      if (tracks == null) continue;
      ids[absCourseId(item.id)] = [
        for (final t in tracks) absTrackId(item.id, t.ino),
      ];
    }
    return ids;
  }

  @override
  Future<List<PackItemsModel>> searchPacks(String query) async {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty || await _creds() == null) return const [];
    return [
      for (final item in await _cachedItems())
        if (_matches(needle, [item.title, item.author, item.description]))
          PackItemsModel(
            type: TypeConstants.pack,
            id: absCourseId(item.id),
            title: item.title,
            subtitle: item.author,
            path: '/packs/${absCourseId(item.id)}',
          ),
    ];
  }

  /// Sessions of the courses already read on this device.
  @override
  Future<List<TrackSearchModel>> searchTracks(String query) async {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty || await _creds() == null) return const [];
    final results = <TrackSearchModel>[];
    for (final summary in await _cachedItems()) {
      final item = await _item(summary.id, fresh: false);
      for (final track in item?.tracks ?? const <AbsTrack>[]) {
        if (!_matches(needle, [track.title])) continue;
        final id = absTrackId(item!.id, track.ino);
        results.add(
          TrackSearchModel(
            id: id,
            title: track.title,
            subtitle: item.title,
            description: '',
            coverUrl: '',
            path: '/tracks/$id',
          ),
        );
      }
    }
    return results;
  }

  bool _matches(String needle, List<String> fields) =>
      fields.any((f) => f.toLowerCase().contains(needle));

  @override
  Future<String?> parentOf(String trackId) async {
    final itemId = absPartsOfTrack(trackId)?.itemId;
    return itemId == null ? null : absCourseId(itemId);
  }

  // ---------------------------------------------------------------- mapping

  PackModel _summary(AbsItem item) => PackModel(
    id: absCourseId(item.id),
    title: item.title,
    subtitle: item.author,
    coverUrl: '',
    path: '/packs/${absCourseId(item.id)}',
    description: item.description,
    isPublished: true,
  );

  PackItemsModel _row(AbsItem item, AbsTrack track) {
    final id = absTrackId(item.id, track.ino);
    return PackItemsModel(
      type: TypeConstants.track,
      id: id,
      title: track.title,
      path: '/tracks/$id',
      durationMs: track.durationMs > 0 ? track.durationMs : null,
    );
  }

  // ----------------------------------------------------------------- saving

  @override
  bool canSave(String id) => isAbsCourseId(id) || isAbsTrackId(id);

  @override
  Future<bool> isSaved(String id) async =>
      await library?.contains(id) ?? false;

  @override
  Future<void> setSaved(String id, {required bool saved}) async {
    final store = library;
    if (store == null) return;
    if (!saved) {
      await store.remove(id);
      return;
    }
    final draft = await draftFor(id);
    if (draft != null) await store.add(draft);
  }

  /// How the library describes a course or session, with Practice or Talks
  /// from the item's labels.
  Future<LibraryDraft?> draftFor(String id) async {
    final courseItemId = absItemIdOfCourse(id);
    if (courseItemId != null) {
      final item = await _item(courseItemId);
      if (item == null) return null;
      return LibraryDraft(
        sourceId: id,
        kind: LibraryKind.course,
        title: item.title,
        group: item.group,
        // The count is stored as [LibraryDraft.itemCount], not as words in
        // one language.
        subtitle: item.author,
        itemCount: item.trackCount,
        durationMs: item.durationMs,
      );
    }
    final parts = absPartsOfTrack(id);
    if (parts == null) return null;
    final item = await _item(parts.itemId, fresh: false) ??
        await _item(parts.itemId);
    final track = item?.tracks?.where((t) => t.ino == parts.ino).firstOrNull;
    if (item == null || track == null) return null;
    return LibraryDraft(
      sourceId: id,
      kind: LibraryKind.single,
      title: track.title,
      group: item.group,
      subtitle: item.title,
      durationMs: track.durationMs,
    );
  }
}
