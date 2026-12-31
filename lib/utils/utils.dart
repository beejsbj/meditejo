import 'dart:async';
import 'dart:ui';

import 'package:medito/constants/constants.dart';
import 'package:medito/utils/logger.dart';
import 'package:url_launcher/url_launcher.dart';

Color parseColor(String? color) {
  if (color == null || color.isEmpty) return ColorConstants.ebony;
  try {
    return Color(int.parse(color.replaceFirst('#', 'FF'), radix: 16));
  } catch (e) {
    return ColorConstants.ebony;
  }
}

Future<void> launchURLInBrowser(String url) async {
  try {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      var launched = await launchUrl(uri, mode: LaunchMode.externalApplication);

      if (!launched) {
        await launchUrl(uri, mode: LaunchMode.inAppWebView);
      }
    }
  } catch (e) {
    AppLogger.e('URL', 'Error launching URL: $url', e);
  }
}

Future<void> launchEmailSubmission(
  String href, {
  String? subject,
  String? body,
}) async {
  var query = '';
  if (subject != null) {
    query = 'subject=$subject';
  }
  if (body != null) {
    var newBody = body.replaceAll('\n', '\r\n');
    query = query != '' ? '$query&body=$newBody' : 'body=$newBody';
  }

  final params = Uri(
    scheme: 'mailto',
    path: href.replaceAll('mailto:', ''),
    query: query,
  );

  if (await canLaunchUrl(params)) {
    await launchUrl(params);
  }
}

int convertDurationToMinutes({required int milliseconds}) {
  const millisecondsPerMinute = 60000;

  return (milliseconds.abs() / millisecondsPerMinute).round();
}

//ignore: prefer-match-file-name
extension EmptyOrNull on String? {
  bool isNullOrEmpty() {
    if (this == null) return true;
    if (this?.isEmpty == true) return true;

    return false;
  }

  bool isNotNullAndNotEmpty() {
    return this != null && this?.isNotEmpty == true;
  }
}

/// YouTube's signed URL (and its suffix) may change, and an Audiobookshelf
/// address ends in a file number, not a name (its files may be m4b, flac or
/// ogg). Local filenames use only stable IDs; `.audio` is a container-neutral
/// suffix, not a conversion.
String audioFileName(String trackId, String fileId, String url) =>
    '$trackId-$fileId${trackId.startsWith('yt-video-') || trackId.startsWith('abs-t-') ? '.audio' : getAudioFileExtension(url)}';

String getAudioFileExtension(String path) {
  var lastIndex = path.lastIndexOf('/');
  if (lastIndex != -1) {
    var filenameWithQuery = path.substring(lastIndex + 1);
    final raw = filenameWithQuery.split('?').first;
    // Feeds can supply a mix of raw Unicode and percent-encoded bytes.
    // Decode the filename once, keeping its suffix if a byte is malformed.
    var filename = raw;
    try {
      filename = Uri.decodeFull(Uri.tryParse(raw)?.toString() ?? raw);
    } on ArgumentError {
      // Keep the original filename.
    } on FormatException {
      // Keep the original filename.
    }
    var dotIndex = filename.lastIndexOf('.');
    if (dotIndex != -1) {
      var fileExtension = filename.substring(dotIndex + 1);

      return '.$fileExtension';
    }
  }

  return '.mp3';
}

extension GetIdFromPath on String {
  String getIdFromPath() {
    return split('/').last;
  }
}

extension ColorExtensions on Color {
  Color withOpacityValue(double opacity) {
    return withAlpha((opacity.clamp(0.0, 1.0) * 255).round());
  }
}

/// Check if the device is currently set to a US locale
bool isInUS() {
  final countryCode = PlatformDispatcher.instance.locale.countryCode;
  return countryCode != null && countryCode.toUpperCase() == 'US';
}
