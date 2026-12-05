import 'package:medito/services/library/library_models.dart';

/// One thing that is already in the library on a fresh install.
class StarterItem {
  const StarterItem({
    required this.id,
    required this.kind,
    required this.title,
    this.itemCount = 1,
    this.group,
    this.uploader = '',
    this.since = 1,
  });

  /// The content ID, for the source that owns it (`ds-retreat-4496`).
  final String id;
  final LibraryKind kind;

  /// Used only when the source cannot describe the item offline.
  final String title;
  final int itemCount;

  /// Practice or Talks. Null follows the source's own label for the item.
  final LibraryGroup? group;

  /// The channel of a YouTube playlist or video, shown until its first
  /// refresh.
  final String uploader;

  /// The [starterSetVersion] that brought this item. An install seeded
  /// before it gets it once, on the first launch of the update that added
  /// it; see `addNewStarterItems`.
  final int since;
}

/// Raised whenever items join [starterSet], with their `since` set to it.
/// 1: the set as first shipped. 2: pass 4 (Qualia Mastery II, Vervaeke's
/// After Socrates practices and its missing practice #1). 3: Meditejo's own
/// guided courses and shelves (#163), leading the library.
const starterSetVersion = 3;

/// Burooj's built-in starter set (docs/fork/BRIEF.md, decision 13), in the
/// order it should lead the library. Seeded once, on the first run with an
/// empty library; see `seedStarterSet`. Items added later carry `since`, so
/// existing installs get them once too; see `addNewStarterItems`.
const starterSet = <StarterItem>[
  // Meditejo's own sessions (#163): the paths first, then the shelves.
  // Start here leads, so it is what Home's Continue offers a fresh install.
  // shortcut: Start here ends on Stage 1 with its opening as a session of its
  // own (`mg-session-tmi-stage-1-first`), so it does not tick Stage 1 on the
  // TMI shelf; fold it into Stage 1 once a session has versions (#163 item 8).
  StarterItem(
    id: 'mg-course-start-here',
    kind: LibraryKind.course,
    title: 'Start here',
    itemCount: 15,
    since: 3,
  ),
  // shortcut: a shelf in the manifest (no progress, not in Continue) until
  // TMI has a "stay on your stage" pace (#163 item 5); then make it a course.
  StarterItem(
    id: 'mg-course-tmi',
    kind: LibraryKind.course,
    title: 'The Mind Illuminated',
    itemCount: 15,
    since: 3,
  ),
  StarterItem(
    id: 'mg-course-jhana-burbea',
    kind: LibraryKind.course,
    title: 'Jhāna, with Rob Burbea',
    itemCount: 17,
    since: 3,
  ),
  StarterItem(
    id: 'mg-course-hard-moments',
    kind: LibraryKind.course,
    title: 'For hard moments',
    itemCount: 11,
    since: 3,
  ),
  StarterItem(
    id: 'mg-course-rest-sleep',
    kind: LibraryKind.course,
    title: 'Rest and sleep',
    itemCount: 5,
    since: 3,
  ),
  StarterItem(
    id: 'mg-course-five-minutes',
    kind: LibraryKind.course,
    title: 'Five minutes',
    itemCount: 11,
    since: 3,
  ),
  StarterItem(
    id: 'mg-course-all',
    kind: LibraryKind.course,
    title: 'All guided practices',
    itemCount: 27,
    since: 3,
  ),
  StarterItem(
    id: 'ds-retreat-4496',
    kind: LibraryKind.course,
    title: 'Practising the Jhānas',
    itemCount: 32,
    group: LibraryGroup.practice,
  ),
  StarterItem(
    id: 'ds-retreat-1084',
    kind: LibraryKind.course,
    title: 'The Loving Kindness (Metta) Retreat',
    itemCount: 10,
    group: LibraryGroup.practice,
  ),
  StarterItem(
    id: 'ds-retreat-1183',
    kind: LibraryKind.course,
    title: 'The Art Of Concentration (Samatha Meditation)',
    itemCount: 9,
    group: LibraryGroup.practice,
  ),
  StarterItem(
    id: 'ds-retreat-1308',
    kind: LibraryKind.course,
    title: 'Samatha Meditation',
    itemCount: 7,
    group: LibraryGroup.practice,
  ),
  // Follows Dharma Seed's own label for the recording.
  StarterItem(
    id: 'ds-talk-60864',
    kind: LibraryKind.single,
    title: 'Developing Piti, Developing Focus, Developing Wellbeing',
  ),
  // YouTube playlists, as courses (docs/fork/BRIEF.md, decision 13), and
  // one single video. The sessions arrive when the course is first opened
  // online, the video's details when it is; see `seedStarterSet`.
  StarterItem(
    id: 'yt-playlist-PLND1JCRq8VujAHvDA482SXF1cJTQrwlx3',
    kind: LibraryKind.course,
    title: 'Meditating with John Vervaeke',
    itemCount: 18,
    group: LibraryGroup.practice,
    uploader: "John Vervaeke's Lectern",
  ),
  // Pass 4: Vervaeke's short practice set. Its playlist lacks practice #1,
  // so that one comes first as a single video.
  StarterItem(
    id: 'yt-video-9c736DThL_M',
    kind: LibraryKind.single,
    title: 'Mindfulness Meditation - Find Your Center',
    group: LibraryGroup.practice,
    uploader: "John Vervaeke's Lectern",
    since: 2,
  ),
  StarterItem(
    id: 'yt-playlist-PLND1JCRq8VuhiAkaZ4UfmMwDq0c3a_cDn',
    kind: LibraryKind.course,
    title: 'After Socrates | The Practices',
    itemCount: 3,
    group: LibraryGroup.practice,
    uploader: "John Vervaeke's Lectern",
    since: 2,
  ),
  StarterItem(
    id: 'yt-playlist-PLbmYHvGI-YSvnpbh3ppQqcG72lpw4aQdE',
    kind: LibraryKind.course,
    title:
        'Qualia Mastery: Building Your Toolkit for Navigating the State-Space '
        'of Consciousness',
    itemCount: 9,
    group: LibraryGroup.practice,
    uploader: 'Qualia Research Institute',
  ),
  StarterItem(
    id: 'yt-playlist-PLbmYHvGI-YStGL1bzkuxj_xqFvHzvjxEY',
    kind: LibraryKind.course,
    title:
        'Qualia Mastery II - Further Develop Your Toolkit for Navigating the '
        'State-Space of Consciousness',
    itemCount: 9,
    group: LibraryGroup.practice,
    uploader: 'Qualia Research Institute',
    since: 2,
  ),
];
