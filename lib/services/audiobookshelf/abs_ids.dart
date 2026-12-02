/// IDs for content from the user's own Audiobookshelf server (`abs-`).
///
/// An Audiobookshelf library item is a course (`abs-c-<itemId>`) and each of
/// its audio files is a session (`abs-t-<itemId>-<ino>`). The item ID is the
/// server's UUID and `ino` is the file's inode number, which the server keeps
/// for the life of the file, so both survive rescans.
const absPrefix = 'abs-';
const _coursePrefix = 'abs-c-';
const _trackPrefix = 'abs-t-';

String absCourseId(String itemId) => '$_coursePrefix$itemId';

String absTrackId(String itemId, String ino) => '$_trackPrefix$itemId-$ino';

bool isAbsCourseId(String id) => id.startsWith(_coursePrefix);

bool isAbsTrackId(String id) => id.startsWith(_trackPrefix);

/// The server item ID behind a course ID, or null.
String? absItemIdOfCourse(String id) {
  if (!isAbsCourseId(id)) return null;
  final rest = id.substring(_coursePrefix.length);
  return rest.isEmpty ? null : rest;
}

/// The server item ID and file inode behind a session ID, or null.
({String itemId, String ino})? absPartsOfTrack(String id) {
  if (!isAbsTrackId(id)) return null;
  final rest = id.substring(_trackPrefix.length);
  final cut = rest.lastIndexOf('-');
  if (cut <= 0 || cut == rest.length - 1) return null;
  return (itemId: rest.substring(0, cut), ino: rest.substring(cut + 1));
}
