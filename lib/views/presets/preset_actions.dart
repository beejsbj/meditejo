import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/models/presets/preset.dart';
import 'package:medito/providers/presets/preset_providers.dart';
import 'package:medito/providers/soundscape/soundscape_provider.dart';
import 'package:medito/views/soundscape/sound_labels.dart';
import 'package:medito/widgets/cards/card_actions.dart';

/// Every preset can be pinned to Home. The user's own presets can also
/// be renamed and deleted.
List<CardAction> presetActions(
  BuildContext context,
  ProviderContainer container,
  Preset preset,
) {
  final l10n = AppLocalizations.of(context)!;
  final pins = container.read(pinnedPresetIdsProvider.notifier);
  final pinned = pins.isPinned(preset.id);
  return [
    CardAction(
      key: ValueKey('preset_pin_${preset.id}'),
      icon: Icons.push_pin_outlined,
      label: pinned ? l10n.unpinCourse : l10n.pinCourse,
      onSelected: () => pins.setPinned(preset.id, !pinned),
    ),
    if (!preset.builtIn) ...[
      CardAction(
        key: ValueKey('preset_rename_${preset.id}'),
        icon: Icons.edit_outlined,
        label: l10n.libraryRename,
        onSelected: () => _renamePreset(context, container, preset),
      ),
      CardAction(
        key: ValueKey('preset_delete_${preset.id}'),
        icon: Icons.delete_outline_rounded,
        label: l10n.soundsDelete,
        onSelected: () => confirmDeletePreset(context, container, preset),
      ),
    ],
  ];
}

/// A preset's actions in a sheet: what holding it, or its ⋮, opens.
Future<void> showPresetActions(BuildContext context, Preset preset) =>
    showCardActions(
      context,
      title: soundPresetLabel(AppLocalizations.of(context)!, preset),
      actions: presetActions(
        context,
        ProviderScope.containerOf(context, listen: false),
        preset,
      ),
    );

Future<void> _renamePreset(
  BuildContext context,
  ProviderContainer container,
  Preset preset,
) async {
  if (!context.mounted) return;
  final l10n = AppLocalizations.of(context)!;
  var name = preset.name;
  final renamed = await showDialog<String>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (_, setState) {
        void save(String value) {
          if (value.trim().isNotEmpty) Navigator.pop(dialog, value);
        }

        return AlertDialog(
          title: Text(l10n.libraryRenameTitle),
          scrollable: true,
          content: TextFormField(
            key: const ValueKey('preset_rename_name'),
            initialValue: preset.name,
            autofocus: true,
            decoration: InputDecoration(labelText: l10n.soundsPresetName),
            onChanged: (value) => setState(() => name = value),
            onFieldSubmitted: save,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: Text(l10n.soundsCancel),
            ),
            FilledButton(
              key: const ValueKey('preset_rename_save'),
              onPressed: name.trim().isEmpty ? null : () => save(name),
              child: Text(l10n.libraryRenameSave),
            ),
          ],
        );
      },
    ),
  );
  if (renamed == null || !context.mounted) return;
  container.read(soundscapeProvider.notifier).renamePreset(preset.id, renamed);
}

/// Confirms, then deletes one of the user's presets.
Future<void> confirmDeletePreset(
  BuildContext context,
  ProviderContainer container,
  Preset preset,
) async {
  if (!context.mounted) return;
  final l10n = AppLocalizations.of(context)!;
  final delete = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(l10n.soundsDeletePreset(preset.name)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(l10n.soundsCancel),
        ),
        TextButton(
          key: const ValueKey('preset_delete_confirm'),
          onPressed: () => Navigator.pop(context, true),
          child: Text(l10n.soundsDelete),
        ),
      ],
    ),
  );
  if (delete == true) deletePreset(container, preset.id);
}
