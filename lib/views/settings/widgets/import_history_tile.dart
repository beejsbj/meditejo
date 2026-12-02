import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:medito/constants/icons/medito_icons.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/utils/logger.dart';
import 'package:medito/utils/stats_updater.dart';
import 'package:medito/views/home/widgets/bottom_sheet/row_item_widget.dart';
import 'package:medito/widgets/medito_icon.dart';
import 'package:medito/widgets/snackbar_widget.dart';

/// Picks a history file's text; null when nothing was picked.
typedef HistoryFileReader = Future<String?> Function();

Future<String?> pickHistoryFile() async {
  // Any type: Android's pickers do not all know a .json file as JSON.
  final result = await FilePicker.pickFiles(type: FileType.any);
  final path = result?.files.single.path;
  if (path == null) return null;
  return File(path).readAsString();
}

/// Settings row that loads past sessions from another app's history file
/// into the stats ([importHistoryFile]). Safe to run again: sessions already
/// imported are skipped.
class ImportHistoryTile extends StatefulWidget {
  const ImportHistoryTile({
    super.key,
    this.hasUnderline = true,
    this.readFile = pickHistoryFile,
    this.import = _import,
  });

  final bool hasUnderline;
  final HistoryFileReader readFile;
  final Future<int> Function(String source) import;

  static Future<int> _import(String source) =>
      importHistoryFile(source: source);

  @override
  State<ImportHistoryTile> createState() => _ImportHistoryTileState();
}

class _ImportHistoryTileState extends State<ImportHistoryTile> {
  bool _busy = false;

  Future<void> _run() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _busy = true);
    String message;
    try {
      final source = await widget.readFile();
      if (source == null) return;
      final added = await widget.import(source);
      message = added == 0
          ? l10n.importHistoryNothingNew
          : l10n.importHistoryAdded(added);
    } on FormatException {
      message = l10n.importHistoryInvalid;
    } catch (e) {
      AppLogger.e('STATS', 'History import failed', e);
      message = l10n.importHistoryInvalid;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted) showSnackBar(context, message);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final onSurface = Theme.of(context).colorScheme.onSurface;
    return RowItemWidget(
      icon: MeditoIcon(assetName: MeditoIcons.calendar, color: onSurface),
      title: l10n.importHistoryTitle,
      hasUnderline: widget.hasUnderline,
      onTap: _busy ? null : _run,
      trailing: _busy
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : null,
    );
  }
}
