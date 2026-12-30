import 'package:medito/l10n/app_localizations.dart';

/// Names shared by the cue picker, Customize tiles and preset summaries.
/// Only the label changes with the locale. The stored value is the asset.
String cueSoundLabel(AppLocalizations l10n, String asset) => switch (asset) {
  'assets/audio/session_bell_v2.wav' => l10n.cueSessionBell,
  'assets/audio/bell_bowl_small.wav' => l10n.cueBowlSmall,
  'assets/audio/bell_bowl_medium.wav' => l10n.cueBowl,
  'assets/audio/bell_bowl_deep.wav' => l10n.cueBowlDeep,
  'assets/audio/bell_temple.wav' => l10n.cueTempleBell,
  'assets/audio/bell_handbell.wav' => l10n.cueHandBell,
  'assets/audio/bell_chime.wav' => l10n.cueWindChimes,
  'assets/audio/bell_tingsha.wav' => l10n.cueTingsha,
  'assets/audio/bell_wood_block.wav' => l10n.cueWoodBlock,
  'assets/audio/bell_wooden_fish.wav' => l10n.cueWoodenFish,
  'assets/audio/bell_gong.wav' => l10n.cueGong,
  'assets/audio/pulse_click.wav' => l10n.cueSoftClick,
  'assets/audio/pulse_heartbeat.wav' => l10n.cueHeartbeat,
  'assets/audio/pulse_chirp.wav' => l10n.cueChirp,
  'assets/audio/pulse_footstep.wav' => l10n.cueFootstep,
  _ => l10n.customizeOff,
};
