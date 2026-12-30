import 'package:flutter/material.dart';
import 'package:medito/constants/theme/expressive_typography.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/widgets/art/art_subject.dart';
import 'package:medito/widgets/cards/card_art.dart';
import 'package:medito/widgets/cards/card_tokens.dart';

/// One session as a compact row: small art, its title, a line of detail
/// (kind, teacher, length) and its played and downloaded state, with
/// [trailing] actions (Add to library, a menu) at the end. Used for singles in
/// the Library, Explore's latest sessions and search's talks.
class SessionRow extends StatelessWidget {
  const SessionRow({
    super.key,
    required this.title,
    required this.art,
    required this.onTap,
    this.detail,
    this.artUrl = '',
    this.completed = false,
    this.downloaded = false,
    this.trailing = const [],
  });

  final String title;
  final VoidCallback onTap;
  final String? detail;
  final String artUrl;

  /// The session's art, keyed by its id; shown when it has no picture.
  final ArtSubject art;
  final bool completed;
  final bool downloaded;
  final List<Widget> trailing;

  static const artSize = 48.0;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final type = context.typography;
    final l10n = AppLocalizations.of(context)!;
    final titleSize = MediaQuery.textScalerOf(
      context,
    ).scale(type.baseline.titleMedium?.fontSize ?? 16);
    const statusSize = 20.0;
    const statusGap = 8.0;
    final statuses = [
      if (downloaded)
        Icon(
          Icons.download_done_rounded,
          size: statusSize,
          color: scheme.onSurfaceVariant,
          semanticLabel: l10n.courseSessionDownloaded,
        ),
      if (completed)
        Icon(
          Icons.check_circle_rounded,
          size: statusSize,
          color: scheme.primary,
          semanticLabel: l10n.completed,
        ),
    ];
    final controls = [
      for (final icon in statuses)
        Padding(
          padding: const EdgeInsetsDirectional.only(start: statusGap),
          child: icon,
        ),
      ...trailing,
    ];
    final controlsWidth =
        statuses.length * (statusSize + statusGap) +
        trailing.length * kMinInteractiveDimension;
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 72),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            kCardGutter,
            8,
            trailing.isEmpty ? kCardGutter : 4,
            8,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              const gap = 14.0;
              // Leave at least eight em for the title beside the controls.
              // Its last words may be the only difference between two talks.
              final inlineWidth =
                  constraints.maxWidth - artSize - gap - controlsWidth;
              final stack = controls.isNotEmpty && inlineWidth < titleSize * 8;
              return Row(
                crossAxisAlignment: stack
                    ? CrossAxisAlignment.start
                    : CrossAxisAlignment.center,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(kCardArtRadius - 4),
                    child: SizedBox.square(
                      dimension: artSize,
                      child: CardArt(url: artUrl, art: art, avatarSize: 20),
                    ),
                  ),
                  const SizedBox(width: gap),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: type.baseline.titleMedium),
                        if (detail != null && detail!.isNotEmpty)
                          Text(
                            detail!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: type.baseline.bodyMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        if (stack)
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: controls,
                          ),
                      ],
                    ),
                  ),
                  if (!stack) ...controls,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
