#!/usr/bin/env bash
# Run from the repo root with Git and the Dart SDK. Compare the pre-index
# revision with the checkout, using the same bundled snapshot for both.
set -euo pipefail
base=${1:-3d96650734dbb3be3bf3438b31b4ba120ad2bbe8}
src=lib/services/dhammatalks/dhammatalks
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Compile only the catalogue, archive builder and their value types. Omit
# Flutter's annotations and import Uint8List directly for standalone Dart.
cp "${src}_ids.dart" "$tmp/ids.dart"
sed -n '/^enum ContentGroup /p; /^class CatalogueArchive/,/^}/p' \
  lib/models/catalogue/catalogue_models.dart > "$tmp/models.dart"

extract_archive() {
  echo "import 'dart:typed_data'; import 'ids.dart'; import 'models.dart';"
  sed "/^import 'package:/d; /^@immutable/d" "$1"
  sed -n '/^  List<CatalogueArchiveSection> _archive(/,/^  \];/p' "$2"
  echo 'final archive = _archive;'
}

git show "$base:${src}_catalogue.dart" > "$tmp/base_catalogue.dart"
git show "$base:${src}_source.dart" > "$tmp/base_source.dart"
extract_archive "$tmp/base_catalogue.dart" "$tmp/base_source.dart" > "$tmp/before.dart"
extract_archive "${src}_catalogue.dart" "${src}_source.dart" > "$tmp/after.dart"

cat > "$tmp/main.dart" <<'DART'
import 'dart:io';
import 'before.dart' as before;
import 'after.dart' as after;
import 'ids.dart';
import 'models.dart';

String describe(List<CatalogueArchiveSection> sections) => [
  for (final section in sections)
    for (final g in section.groups) (section.title, g.id, g.title, g.talkCount),
].join('|');

int time(List<CatalogueArchiveSection> Function() build, String expected) {
  final clock = Stopwatch()..start();
  final result = build();
  clock.stop();
  if (describe(result) != expected) throw StateError('Archive mismatch');
  return clock.elapsedTicks;
}

void main() {
  final bytes = File('assets/dhammatalks/catalogue.json.gz').readAsBytesSync();
  final json = after.DtCatalogue.decode(bytes);
  final original = before.DtCatalogue.fromJson(json);
  final indexed = after.DtCatalogue.fromJson(json);
  final expected = describe(before.archive(original));
  var groups = 0, talks = 0;
  for (final channel in DtChannel.values) {
    for (final year in original.years(channel)) {
      final a = original.yearTalks(channel, year);
      final b = indexed.yearTalks(channel, year);
      if (a.length != b.length || a.indexed.any((p) => p.$2.id != b[p.$1].id)) {
        throw StateError('Talk mismatch in $channel $year');
      }
      groups++;
      talks += a.length;
    }
  }
  print('$talks talks in $groups groups, order matched');

  final old = <int>[], fresh = <int>[], repeat = <int>[];
  for (var i = -10; i < 101; i++) {
    final a = before.DtCatalogue.fromJson(json);
    final b = after.DtCatalogue.fromJson(json);
    int runOld() => time(() => before.archive(a), expected);
    int runNew() => time(() => after.archive(b), expected);
    final first = i.isEven ? runOld() : runNew();
    final second = i.isEven ? runNew() : runOld();
    final warm = runNew();
    if (i < 0) continue;
    old.add(i.isEven ? first : second);
    fresh.add(i.isEven ? second : first);
    repeat.add(warm);
  }
  double median(List<int> samples) =>
      (samples..sort())[samples.length ~/ 2] * 1000 / Stopwatch().frequency;
  print('Median ms (${old.length} samples): before ${median(old)}, '
      'after including index ${median(fresh)}, repeat ${median(repeat)}');
}
DART

dart --version
(cd "$tmp" && dart compile exe main.dart -o archive)
"$tmp/archive"
