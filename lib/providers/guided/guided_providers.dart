import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/services/guided/guided_catalogue.dart';
import 'package:medito/services/guided/guided_source.dart';

/// Meditejo's own guided sessions and bundles, bundled with the app; the
/// audio is not (see `GuidedSource`).
const guidedManifestAsset = 'assets/guided/manifest.json';

Future<GuidedCatalogue> loadBundledGuided() async =>
    GuidedCatalogue.decode(await rootBundle.loadString(guidedManifestAsset));

final guidedSourceProvider = Provider<GuidedSource>(
  (ref) => GuidedSource(
    loadManifest: loadBundledGuided,
    library: ref.watch(libraryStoreProvider),
  ),
);
