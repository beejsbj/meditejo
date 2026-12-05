import 'package:flutter/foundation.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/models/catalogue/catalogue_models.dart';
import 'package:medito/models/explore/session_length.dart';
import 'package:medito/models/explore/track_search_model.dart';
import 'package:medito/models/pack/pack_model.dart';
import 'package:medito/models/track/track.dart';
import 'package:medito/services/content/catalogue_source.dart';
import 'package:medito/services/content/content_source.dart';
import 'package:medito/services/dhammatalks/dhammatalks_catalogue.dart';
import 'package:medito/services/guided/guided_catalogue.dart';
import 'package:medito/services/guided/guided_ids.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/local_catalogue.dart';

/// Meditejo's own guided sessions as a built-in catalogue (`mg-`).
///
/// The manifest ships in the app (`assets/guided/manifest.json`): every
/// session with its length, description and sources line, and the courses and
/// shelves that list them. The audio is one file per session in a public
/// release, streamed or downloaded like any other session, never fetched
/// until played. Nothing here uses the network.
///
/// A bundle may list another source's session (a Dharma Seed talk, in the
/// jhāna course); it plays through that source, and is described here from
/// the manifest so the bundle reads offline.
class GuidedSource
    implements
        CatalogueSource,
        SavableContentSource,
        ParentedContentSource,
        CourseMembershipSource {
  GuidedSource({
    required this.loadManifest,
    this.library,
    this.audioBaseOverride = guidedAudioBaseOverride,
  });

  /// Reads the bundled manifest.
  final Future<GuidedCatalogue> Function() loadManifest;

  /// The user's library, where saves go. Null in tests that only read.
  final LibraryStore? library;

  /// Where audio comes from instead of the release; empty for the release.
  final String audioBaseOverride;

  @override
  final ValueNotifier<int> revision = ValueNotifier(0);

  Future<GuidedCatalogue>? _loading;

  Future<GuidedCatalogue> catalogue() => _loading ??= loadManifest();

  @override
  String get prefix => guidedPrefix;

  @override
  String get name => guidedName;

  @override
  bool ownsTeacher(String id) => false;

  /// The manifest is bundled: there is nothing to catch up on.
  @override
  Future<void> catchUp({bool force = false}) async {}

  // ---------------------------------------------------------- ContentSource

  @override
  Future<List<PackModel>> browsePacks() async {
    final cat = await catalogue();
    return [for (final bundle in cat.bundles) _packOf(cat, bundle)];
  }

  @override
  Future<PackModel> pack(String id) async {
    final cat = await catalogue();
    final bundle = cat.bundle(id);
    if (bundle == null) throw CatalogueEntryUnavailable('pack', id);
    return _packOf(cat, bundle);
  }

  @override
  Future<Track> track(String id) async {
    final cat = await catalogue();
    final session = cat.sessions[id];
    if (session == null) throw CatalogueEntryUnavailable('track', id);
    return _trackOf(cat, session);
  }

  /// Every bundle: the catalogue is small, and one session counts in each
  /// bundle that lists it.
  @override
  Future<Map<String, List<String>>> packTrackIds({
    Set<String> startedTrackIds = const {},
  }) async {
    final cat = await catalogue();
    return {for (final bundle in cat.bundles) bundle.id: bundle.items};
  }

  @override
  Future<List<PackItemsModel>> searchPacks(String query) async {
    final terms = DtCatalogue.termsOf(query);
    if (terms.isEmpty) return const [];
    final cat = await catalogue();
    return [
      for (final bundle in cat.bundles)
        if (_matches(terms, '${bundle.title} ${bundle.description}'))
          _bundleItem(cat, bundle),
    ];
  }

  @override
  Future<List<TrackSearchModel>> searchTracks(String query) async {
    final cat = await catalogue();
    return [
      for (final session in _search(cat, query))
        TrackSearchModel(
          id: session.id,
          title: session.title,
          subtitle: _subtitle(session),
          description: session.description,
          coverUrl: '',
          path: '/tracks/${session.id}',
        ),
    ];
  }

  // ----------------------------------------------------------------- saving

  @override
  bool canSave(String id) => isMgSessionId(id) || isMgCourseId(id);

  @override
  Future<bool> isSaved(String id) async =>
      canSave(id) && await library?.contains(id) == true;

  @override
  Future<void> setSaved(String id, {required bool saved}) async {
    final store = library;
    if (store == null || !canSave(id)) return;
    if (!saved) return store.remove(id);
    final draft = await libraryDraft(id);
    if (draft != null) await store.add(draft);
  }

  @override
  Future<LibraryDraft?> libraryDraft(String id) async {
    final cat = await catalogue();
    if (cat.bundle(id) case final bundle?) {
      return LibraryDraft(
        sourceId: id,
        kind: LibraryKind.course,
        title: bundle.title,
        subtitle: _bundleSubtitle(bundle),
        itemCount: bundle.items.length,
        durationMs: cat.durationOf(bundle),
      );
    }
    if (cat.sessions[id] case final session?) {
      return LibraryDraft(
        sourceId: id,
        kind: LibraryKind.single,
        title: session.title,
        subtitle: _subtitle(session),
        durationMs: session.durationMs,
      );
    }
    return null;
  }

  /// The first bundle in library order that lists the session.
  @override
  Future<String?> parentOf(String trackId) async =>
      (await catalogue()).bundlesListing(trackId).firstOrNull?.id;

  @override
  Future<bool> courseLists(String courseId, String trackId) async =>
      (await catalogue()).bundle(courseId)?.items.contains(trackId) ?? false;

  /// The rows for [ids] that are this catalogue's bundles or sessions, in
  /// that order; for a practice's page. A bundle's row is a pack.
  Future<List<PackItemsModel>> curatedItems(Iterable<String> ids) async {
    final cat = await catalogue();
    return [
      for (final id in ids)
        if (cat.bundle(id) case final bundle?)
          _bundleItem(cat, bundle)
        else if (cat.sessions[id] case final session?)
          _sessionItem(session),
    ];
  }

  // ------------------------------------------------------ Catalogue screens

  /// Every bundle, then every session, under Practice; nothing under Talks.
  @override
  Future<CatalogueExplore> explore({ContentGroup? group}) async {
    if (group == ContentGroup.talks) return const CatalogueExplore();
    final cat = await catalogue();
    return CatalogueExplore(
      courses: [for (final bundle in cat.bundles) _bundleItem(cat, bundle)],
      talks: [for (final session in cat.sessions.values) _sessionItem(session)],
      hasCatalogue: cat.bundles.isNotEmpty || cat.sessions.isNotEmpty,
    );
  }

  @override
  Future<CatalogueSearchResults> search(
    String query, {
    SessionLength? length,
  }) async {
    final terms = DtCatalogue.termsOf(query);
    if (terms.isEmpty) return const CatalogueSearchResults();
    final cat = await catalogue();
    return CatalogueSearchResults(
      courses: [
        for (final bundle in cat.bundles)
          if (_matches(terms, '${bundle.title} ${bundle.description}'))
            _bundleItem(cat, bundle),
      ],
      talks: [
        for (final session in _search(cat, query))
          if (length == null ||
              length.matches(Duration(milliseconds: session.durationMs)))
            _sessionItem(session),
      ],
    );
  }

  @override
  Future<CatalogueTeacherPage> teacherPage(String id, {int talkPage = 30}) =>
      throw CatalogueEntryUnavailable('teacher', id);

  @override
  Future<List<PackItemsModel>> teacherTalks(
    String id, {
    required int offset,
    int limit = 30,
  }) async => const [];

  @override
  Future<List<PackItemsModel>> archiveTalks(String groupId) async => const [];

  // ---------------------------------------------------------------- mapping

  static bool _matches(List<String> terms, String text) {
    final words = DtCatalogue.termsOf(text);
    return terms.every((t) => words.any((w) => w.startsWith(t)));
  }

  /// Sessions whose title, description or sources match every term.
  static Iterable<GuidedSession> _search(GuidedCatalogue cat, String query) {
    final terms = DtCatalogue.termsOf(query);
    if (terms.isEmpty) return const [];
    return cat.sessions.values.where(
      (s) => _matches(terms, '${s.title} ${s.description} ${s.sources}'),
    );
  }

  // The course page reads a subtitle as who it is by.
  PackModel _packOf(GuidedCatalogue cat, GuidedBundle bundle) => PackModel(
    id: bundle.id,
    title: bundle.title,
    subtitle: guidedName,
    coverUrl: '',
    path: '/packs/${bundle.id}',
    description: bundle.description,
    isPublished: true,
    isShelf: bundle.shelf,
    items: [
      for (final id in bundle.items)
        if (cat.sessions[id] case final session?)
          _sessionItem(session, section: bundle.sections[id])
        else if (cat.external[id] case final other?)
          _externalItem(other, section: bundle.sections[id]),
    ],
  );

  PackItemsModel _bundleItem(GuidedCatalogue cat, GuidedBundle bundle) =>
      PackItemsModel(
        type: TypeConstants.pack,
        id: bundle.id,
        title: bundle.title,
        subtitle: _bundleSubtitle(bundle),
        coverUrl: '',
        path: '/packs/${bundle.id}',
        durationMs: cat.durationOf(bundle),
      );

  static PackItemsModel _sessionItem(
    GuidedSession session, {
    String? section,
  }) => PackItemsModel(
    type: TypeConstants.track,
    id: session.id,
    title: session.title,
    subtitle: _subtitle(session),
    coverUrl: '',
    path: '/tracks/${session.id}',
    kind: _kind,
    teacher: guidedName,
    durationMs: session.durationMs > 0 ? session.durationMs : null,
    section: section,
  );

  static PackItemsModel _externalItem(GuidedExternal other, {String? section}) {
    final minutes = (other.durationMs / Duration.millisecondsPerMinute).round();
    return PackItemsModel(
      type: TypeConstants.track,
      id: other.id,
      title: other.title,
      subtitle: [
        if (other.teacher.isNotEmpty) other.teacher,
        if (minutes > 0) '$minutes min',
      ].join(' · '),
      coverUrl: '',
      path: '/tracks/${other.id}',
      kind: 'Talk',
      teacher: other.teacher.isEmpty ? null : other.teacher,
      durationMs: other.durationMs > 0 ? other.durationMs : null,
      section: section,
    );
  }

  static const _kind = 'Guided meditation';

  /// "Guided meditation · Meditejo · 15 min"
  static String _subtitle(GuidedSession session) {
    final minutes = (session.durationMs / Duration.millisecondsPerMinute)
        .round();
    return [_kind, guidedName, if (minutes > 0) '$minutes min'].join(' · ');
  }

  /// "Meditejo · 15 sessions"
  static String _bundleSubtitle(GuidedBundle bundle) {
    final count = bundle.items.length;
    return '$guidedName · $count ${count == 1 ? 'session' : 'sessions'}';
  }

  /// One voice, one file: the session's public release asset.
  Track _trackOf(GuidedCatalogue cat, GuidedSession session) => Track(
    id: session.id,
    title: session.title,
    subtitle: _subtitle(session),
    description: [
      if (session.description.isNotEmpty) session.description,
      if (session.sources.isNotEmpty) 'Sources: ${session.sources}',
    ].join('\n\n'),
    coverUrl: '',
    isPublished: true,
    hasBackgroundSound: true,
    artist: const TrackArtist(name: guidedName, path: ''),
    voices: [
      TrackVoice(
        guideName: guidedName,
        audioFiles: [
          TrackAudioFile(
            id: session.id,
            path: guidedAudioUrl(
              cat.release,
              session.asset,
              override: audioBaseOverride,
            ),
            duration: session.durationMs,
          ),
        ],
      ),
    ],
  );
}
