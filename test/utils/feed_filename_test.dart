import 'package:flutter_test/flutter_test.dart';
import 'package:medito/utils/utils.dart';

void main() {
  test('a feed filename keeps its suffix through Unicode repair', () {
    for (final name in [
      'caf�.m4a',
      'café.m4a',
      'caf%C3%A9.m4a',
      'café%2Em4a',
      "speaker's%20café.m4a",
      'broken%FF.m4a',
      'broken%.m4a',
    ]) {
      expect(
        audioFileName('saved', 'file', 'https://example.invalid/$name?q=.mp3'),
        'saved-file.m4a',
        reason: name,
      );
    }
  });
}
