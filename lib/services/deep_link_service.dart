import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/app_globals.dart' show appReadyCompleter;
import 'package:medito/routes/routes.dart';
import 'package:medito/services/home/up_next_target.dart';
import 'package:medito/utils/logger.dart';
import 'package:medito/widgets/snackbar_widget.dart';

class DeepLinkService {
  final AppLinks _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSubscription;
  final WidgetRef ref;
  final BuildContext context;

  // Guards against the same URI being delivered twice in quick succession —
  // happens on Android when both `getInitialLink()` and `uriLinkStream` fire
  // for a cold-start intent, or on rapid double-taps of a home-screen widget.
  Uri? _lastHandledUri;
  DateTime? _lastHandledAt;
  static const _dedupeWindow = Duration(milliseconds: 1500);

  // Completes once the initial link check finishes (hit or miss).
  // Exposed for callers that need to wait for initial navigation.
  static final Completer<void> _initialLinkCompleter = Completer<void>();
  static Future<void> get initialLinkProcessed => _initialLinkCompleter.future;

  DeepLinkService({required this.ref, required this.context});

  void initialize() {
    AppLogger.d('DEEPLINK', 'Setting up deep link handlers');

    _checkInitialLink();

    _linkSubscription = _appLinks.uriLinkStream.listen(
      (uri) {
        AppLogger.d('DEEPLINK', 'Got deep link');
        handleDeepLink(uri);
      },
      onError: (err) {
        AppLogger.e('DEEPLINK', 'Error from link stream', err);
      },
    );
  }

  Future<void> _checkInitialLink() async {
    try {
      final initialUri = await _appLinks.getInitialLink();
      if (initialUri != null) {
        AppLogger.d('DEEPLINK', 'Got initial deep link');
        await handleDeepLink(initialUri);
      }
    } catch (e) {
      AppLogger.e('DEEPLINK', 'Error checking initial link', e);
    } finally {
      if (!_initialLinkCompleter.isCompleted) {
        _initialLinkCompleter.complete();
      }
    }
  }

  // Waits until the local app is ready, then navigates.
  Future<void> _navigateWhenReady(Uri uri, String path, String id) async {
    try {
      await appReadyCompleter.future.timeout(const Duration(seconds: 15));
    } on TimeoutException {
      AppLogger.w('DEEPLINK', 'App not ready after 15s, proceeding anyway');
    }

    if (!context.mounted) return;

    if (isUpNextVideoTap(uri)) {
      final item = await resolveUpNextVideoTap(
        ProviderScope.containerOf(context, listen: false),
        uri,
      );
      if (!context.mounted || _lastHandledUri != uri) return;
      if (item == null) {
        handleNavigation(TypeConstants.tabHome, const [], context, ref: ref);
        return;
      }
      if (item.courseId?.startsWith('yt-playlist-') == true) {
        handleNavigation(
          path,
          [item.trackId],
          context,
          ref: ref,
          courseId: item.courseId,
          occurrenceOrdinal: item.occurrenceOrdinal,
        );
        return;
      }
    }
    handleNavigation(path, [id], context, ref: ref);
  }

  void dispose() {
    _linkSubscription?.cancel();
  }

  Future<void> handleDeepLink(Uri uri) async {
    AppLogger.d('DEEPLINK', 'Handling ${uri.scheme} link');

    // An audio file opened with the app arrives as a content or file link; the
    // share intake imports it, so it is not a deep link to complain about.
    if (uri.scheme == 'content' || uri.scheme == 'file') return;

    final now = DateTime.now();
    if (_lastHandledUri == uri &&
        _lastHandledAt != null &&
        now.difference(_lastHandledAt!) < _dedupeWindow) {
      AppLogger.d(
        'DEEPLINK',
        'Ignoring duplicate deep link within dedupe window',
      );
      return;
    }
    _lastHandledUri = uri;
    _lastHandledAt = now;

    try {
      var pathSegments = <String>[];

      if (uri.scheme == 'meditejo') {
        // For custom scheme, if host is "meditejo", use pathSegments directly
        // Otherwise, treat host as first path segment (e.g., meditejo://tracks/123)
        if (uri.host == 'meditejo') {
          pathSegments = uri.pathSegments;
        } else {
          pathSegments = [uri.host, ...uri.pathSegments];
        }
      } else {
        if (context.mounted) {
          final localizations = AppLocalizations.of(context);
          if (localizations != null) {
            showSnackBar(context, localizations.invalidDeepLink);
          }
        }
        return;
      }

      // Empty links simply open the app.
      if (pathSegments.isEmpty) {
        AppLogger.d('DEEPLINK', 'No path segments, opening app');
        return;
      }

      // Handle other navigation links
      var path = pathSegments[0];
      var id = pathSegments.length > 1 ? pathSegments[1] : '';

      await _navigateWhenReady(uri, path, id);
    } catch (e) {
      AppLogger.e('DEEPLINK', 'Error handling deep link', e);
      if (context.mounted) {
        final localizations = AppLocalizations.of(context);
        if (localizations != null) {
          showSnackBar(context, localizations.deepLinkError);
        }
      }
    }
  }
}
