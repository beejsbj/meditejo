/// Meditejo's own guided sessions: app IDs and where their audio lives.
///
/// A session is `mg-session-<slug>` (`mg-session-metta`), a course or shelf
/// `mg-course-<slug>` (`mg-course-start-here`). One ID per session, whatever
/// bundles list it, so finishing it in one counts in all of them.
library;

const guidedPrefix = 'mg-';
const _sessionPrefix = 'mg-session-';
const _coursePrefix = 'mg-course-';

/// The name the sessions go by, as teacher and source.
const guidedName = 'Meditejo';

String mgSessionId(String slug) => '$_sessionPrefix$slug';
String mgCourseId(String slug) => '$_coursePrefix$slug';

bool isMgSessionId(String id) => id.startsWith(_sessionPrefix);
bool isMgCourseId(String id) => id.startsWith(_coursePrefix);

/// Where the audio is fetched from, as a build-time override:
/// `--dart-define=MEDITEJO_GUIDED_AUDIO_BASE=https://host/dir/`. Empty uses
/// the public release the manifest names ([guidedReleaseBase]).
const guidedAudioBaseOverride = String.fromEnvironment(
  'MEDITEJO_GUIDED_AUDIO_BASE',
);

/// The public release holding one asset per session.
String guidedReleaseBase(String release) =>
    'https://github.com/beejsbj/meditejo/releases/download/$release/';

/// The address of one session's file: [asset] under the override, else under
/// the release [release].
String guidedAudioUrl(
  String release,
  String asset, {
  String override = guidedAudioBaseOverride,
}) {
  final base = override.isNotEmpty ? override : guidedReleaseBase(release);
  return '${base.endsWith('/') ? base : '$base/'}$asset';
}
