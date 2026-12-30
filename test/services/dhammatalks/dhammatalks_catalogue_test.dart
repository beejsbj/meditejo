import 'package:flutter_test/flutter_test.dart';
import 'package:medito/services/dhammatalks/dhammatalks_catalogue.dart';
import 'package:medito/services/dhammatalks/dhammatalks_ids.dart';

import '../../helpers/dhammatalks_fixtures.dart';

void main() {
  const evening = DtChannel.evening;

  test(
    'a refresh groups dated talks by channel without changing the original',
    () {
      final original = dhammatalksCatalogue();
      expect(original.years(evening), [2025, 2003]);

      DtTalk talk(String key, String date) => DtTalk(
        id: dtTalkId(evening.code, key),
        code: evening.code,
        key: key,
        title: key,
        date: date,
        audioPath: '/Archive/$key.mp3',
      );

      final updated = original.withFeed([
        talk('new', '2026-10-27'),
        talk('undated', ''),
      ]);
      expect(updated.years(evening), [2026, 2025, 2003]);
      expect(updated.yearTalkCount(evening, 2026), 1);
      expect(updated.yearTalks(evening, 2026).single.key, 'new');
      expect(updated.yearTalkCount(DtChannel.morning, 2026), 1);
      expect(original.yearTalkCount(evening, 2026), 0);
    },
  );

  test('editing a returned list leaves the archive intact', () {
    final catalogue = dhammatalksCatalogue();
    catalogue.years(evening).clear();
    catalogue.yearTalks(evening, 2025).clear();
    expect(catalogue.years(evening), [2025, 2003]);
    expect(catalogue.yearTalkCount(evening, 2025), 2);
    expect(catalogue.yearTalks(evening, 2025).map((t) => t.date), [
      '2025-12-31',
      '2025-12-29',
    ]);
  });
}
