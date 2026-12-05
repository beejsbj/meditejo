import 'package:medito/services/guided/guided_catalogue.dart';
import 'package:medito/services/guided/guided_source.dart';
import 'package:medito/services/library/library_store.dart';

/// Meditejo's own guided catalogue with nothing in it, so screens that are
/// about another source show only that source.
GuidedSource emptyGuidedSource({LibraryStore? library}) => GuidedSource(
  loadManifest: () async =>
      GuidedCatalogue(release: '', sessions: const [], bundles: const []),
  library: library,
);
