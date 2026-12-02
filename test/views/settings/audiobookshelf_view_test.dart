import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/providers/audiobookshelf/abs_providers.dart';
import 'package:medito/services/audiobookshelf/abs_client.dart';
import 'package:medito/services/audiobookshelf/abs_source.dart';
import 'package:medito/services/audiobookshelf/abs_store.dart';
import 'package:medito/views/settings/audiobookshelf_view.dart';

// A made-up server whose key can be revoked.
const _server = 'https://abs.example.test';
const _key = 'test-key';

void main() {
  late bool revoked;
  late int meReads;
  late AbsSource source;

  setUp(() {
    revoked = false;
    meReads = 0;
    source = AbsSource(
      credentials: MemoryAbsCredentialStore(
        const AbsCredentials(serverUrl: _server, apiKey: _key),
      ),
      cache: MemoryAbsContentCache(),
      httpClient: () => MockClient((request) async {
        if (request.url.path == '/api/me') meReads++;
        if (revoked) return http.Response('Unauthorized', 401);
        final json = switch (request.url.path) {
          '/api/me' => {'username': 'listener'},
          '/api/libraries' => {
            'libraries': [
              {'id': 'lib-1', 'name': 'Private', 'mediaType': 'book'},
            ],
          },
          _ => {
            'total': 1,
            'results': [
              {
                'id': 'item-a',
                'mediaType': 'book',
                'media': {
                  'metadata': {
                    'title': 'Steady Breath',
                    'authorName': 'Practice_Courses',
                  },
                  'numTracks': 2,
                  'duration': 1200.0,
                },
              },
            ],
          },
        };
        return http.Response(
          jsonEncode(json),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [absSourceProvider.overrideWithValue(source)],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AudiobookshelfView(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('courses show the session count in the user\'s language', (
    tester,
  ) async {
    await open(tester);
    expect(find.text('Steady Breath'), findsOneWidget);
    expect(find.text('Practice Courses · 2 sessions'), findsOneWidget);
    expect(find.byKey(const ValueKey('abs_key_refused')), findsNothing);
    // Opening the screen reads the server once; the refresh it triggers does
    // not rebuild the screen into reading again.
    expect(meReads, 1);
  });

  testWidgets('a key the server no longer accepts is said, not swallowed', (
    tester,
  ) async {
    revoked = true;
    await open(tester);
    expect(find.byKey(const ValueKey('abs_key_refused')), findsOneWidget);
    expect(find.text("The server didn't accept that key."), findsOneWidget);
  });

  testWidgets('the connect form warns about plain http away from home', (
    tester,
  ) async {
    final empty = AbsSource(
      credentials: MemoryAbsCredentialStore(),
      cache: MemoryAbsContentCache(),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [absSourceProvider.overrideWithValue(empty)],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AudiobookshelfView(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    const warning =
        'Plain http sends your key unencrypted. Use https if you can.';
    expect(find.text(warning), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('abs_url')),
      'http://abs.example.test',
    );
    await tester.pump();
    expect(find.text(warning), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('abs_url')),
      'http://192.168.1.5:13378',
    );
    await tester.pump();
    expect(find.text(warning), findsNothing);
  });

  testWidgets('a refused key on the form keeps the message and the address', (
    tester,
  ) async {
    final empty = AbsSource(
      credentials: MemoryAbsCredentialStore(),
      cache: MemoryAbsContentCache(),
      httpClient: () =>
          MockClient((request) async => http.Response('Unauthorized', 401)),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [absSourceProvider.overrideWithValue(empty)],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AudiobookshelfView(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('abs_url')), _server);
    await tester.enterText(find.byKey(const ValueKey('abs_key')), 'wrong-key');
    await tester.tap(find.byKey(const ValueKey('abs_connect')));
    await tester.pumpAndSettle();

    expect(find.text("The server didn't accept that key."), findsOneWidget);
    // Still the form, with the address as typed, ready for another try.
    expect(find.byKey(const ValueKey('abs_connect')), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('abs_url')))
          .controller!
          .text,
      _server,
    );
  });

  testWidgets('a disconnect that cannot clear the key says so and stays', (
    tester,
  ) async {
    final stuck = AbsSource(
      credentials: _ClearFailsStore(
        const AbsCredentials(serverUrl: _server, apiKey: _key),
      ),
      cache: MemoryAbsContentCache(),
      httpClient: () => MockClient((request) async {
        final json = switch (request.url.path) {
          '/api/me' => {'username': 'listener'},
          '/api/libraries' => {'libraries': <Object>[]},
          _ => {'total': 0, 'results': <Object>[]},
        };
        return http.Response(
          jsonEncode(json),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [absSourceProvider.overrideWithValue(stuck)],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AudiobookshelfView(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('abs.example.test'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('abs_menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('abs_disconnect')));
    await tester.pumpAndSettle();

    // The key is still stored, so the screen still says it is connected, and
    // says why nothing happened.
    expect(
      find.text(
        AppLocalizations.of(
          tester.element(find.byType(Scaffold).first),
        )!.absErrorStorage,
      ),
      findsOneWidget,
    );
    expect(find.text('abs.example.test'), findsOneWidget);
    expect(find.byKey(const ValueKey('abs_connect')), findsNothing);
  });
}

/// Holds a key it cannot delete.
class _ClearFailsStore extends MemoryAbsCredentialStore {
  _ClearFailsStore(super.value);

  @override
  Future<void> clear() => throw StateError('keystore busy');
}
