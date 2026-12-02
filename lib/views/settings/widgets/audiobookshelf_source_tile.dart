import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/providers/audiobookshelf/abs_providers.dart';
import 'package:medito/views/home/widgets/bottom_sheet/row_item_widget.dart';
import 'package:medito/views/settings/audiobookshelf_view.dart';

/// The user's own Audiobookshelf server under Settings' Sources: says whether
/// one is set and opens its screen (the address and key, or its courses).
class AudiobookshelfSourceTile extends ConsumerWidget {
  const AudiobookshelfSourceTile({super.key, this.hasUnderline = true});

  final bool hasUnderline;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final host = ref.watch(absStatusProvider).value?.host;
    return RowItemWidget(
      key: const ValueKey('settings_source_audiobookshelf'),
      icon: Icon(
        Icons.dns_outlined,
        color: Theme.of(context).colorScheme.onSurface,
      ),
      // The product's own name, not translated.
      title: 'Audiobookshelf',
      subTitle: host == null
          ? l10n.settingsAbsCaptionOff
          : l10n.settingsAbsCaptionOn(host),
      hasUnderline: hasUnderline,
      onTap: () => Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => const AudiobookshelfView()),
      ),
    );
  }
}
