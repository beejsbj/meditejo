import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/presets/preset.dart';
import '../../models/soundscape/sound_library.dart';
import '../../models/soundscape/sound_mix.dart';
import '../../models/soundscape/starter_presets.dart';
import '../../models/soundscape/synth.dart';
import '../../services/soundscape/soundscape_engine.dart';
import '../../services/soundscape/soundscape_keep_alive.dart';
import '../../services/soundscape/soundscape_store.dart';
import '../../services/soundscape/synth/noise_generator.dart';
import '../../utils/logger.dart';
import '../player/audio_state_provider.dart';
import '../shared_preference/shared_preference_provider.dart';

/// The bundled library (`assets/sounds/sounds.json`).
final soundLibraryProvider = FutureProvider<SoundLibrary>((ref) async {
  ref.keepAlive();
  try {
    final raw = await rootBundle.loadString(kSoundLibraryAsset);
    return SoundLibrary.fromJson(jsonDecode(raw) as Map<String, Object?>);
  } catch (error, stack) {
    AppLogger.e('SOUNDSCAPE', 'Could not read the sound library', error, stack);
    return SoundLibrary.empty;
  }
});

final soundscapeEngineProvider = Provider<SoundscapeEngine>(
  (ref) => SoLoudSoundscapeEngine(),
);

final soundscapeKeepAliveProvider = Provider<SoundscapeKeepAlive>(
  (ref) => platformSoundscapeKeepAlive(),
);

/// Text for the Android notification shown while Sounds play on their own.
class SoundscapeNotificationText {
  const SoundscapeNotificationText({
    required this.title,
    required this.text,
    required this.stop,
  });

  final String title;
  final String text;
  final String stop;
}

/// Who the mixer is playing for.
enum SoundscapeOwner {
  /// Nothing loaded.
  none,

  /// The Sounds screen, on its own. Android holds `SoundscapeService`.
  standalone,

  /// Under a session: follows the session player's play/pause, and the
  /// session's foreground service keeps the app alive.
  session,
}

@immutable
class SoundscapeState {
  const SoundscapeState({
    this.mix = SoundMix.empty,
    this.volume = 0.7,
    this.playing = false,
    this.owner = SoundscapeOwner.none,
    this.sessionKind,
    this.userPresets = const [],
    this.failed = const {},
    this.sessionDefaults = const {},
  });

  /// The current mix: what plays, or would play on Play.
  final SoundMix mix;

  /// Master level, 0–1: the Sounds volume on its own, or the session kind's
  /// volume under a session.
  final double volume;
  final bool playing;
  final SoundscapeOwner owner;
  final SoundscapeSessionKind? sessionKind;
  final List<Preset> userPresets;

  /// Sounds that failed to load this run; skipped until picked again.
  final Set<String> failed;
  final Map<SoundscapeSessionKind, SoundscapeSessionDefault> sessionDefaults;

  /// Loaded and audible or paused (not stopped).
  bool get active => owner != SoundscapeOwner.none;

  bool get underSession => owner == SoundscapeOwner.session;

  /// A session is running ([sessionKind] is set), whether or not the mixer
  /// plays under it. Sounds added meanwhile join the session.
  bool get inSession => sessionKind != null;

  /// Every preset: the built-in ones, then the user's.
  List<Preset> get presets => [...kStarterPresets, ...userPresets];

  /// The presets with sound layers to play: what the Sounds sheet offers.
  Iterable<Preset> get soundPresets => presets.where((p) => p.playsSound);

  Preset? preset(String id) => presets.where((p) => p.id == id).firstOrNull;

  /// The preset whose sound the current mix still is, if any.
  Preset? get matchingPreset {
    if (mix.isEmpty) return null;
    for (final p in soundPresets) {
      if (p.mix == mix) return p;
    }
    return null;
  }

  SoundscapeSessionDefault sessionDefault(SoundscapeSessionKind kind) =>
      sessionDefaults[kind] ?? SoundscapeSessionDefault.initial(kind);

  /// What choosing [mix] in the Sounds sheet keeps: nothing, a preset it
  /// still matches, or the layers themselves.
  SoundscapeSelection selectionFor(SoundMix mix) {
    if (mix.isEmpty) return SoundscapeSelection.none;
    for (final p in soundPresets) {
      if (p.mix == mix) return SoundscapeSelection.preset(p.id);
    }
    return SoundscapeSelection.layers(mix);
  }

  /// [selection] as it will play: a preset that was deleted (or whose sounds
  /// the library has all dropped), or a sound a later library dropped, means
  /// the current mix rather than silence.
  /// [library] null (still loading) takes sounds on trust; generated layers
  /// are never in it and never dropped.
  SoundscapeSelection playable(
    SoundscapeSelection selection,
    SoundLibrary? library,
  ) => switch (selection.kind) {
    SoundscapeSelectionKind.preset when !_presetPlays(selection.id, library) =>
      SoundscapeSelection.currentMix,
    SoundscapeSelectionKind.sound
        when library != null &&
            !library.contains(selection.id) &&
            !isSynthId(selection.id) =>
      SoundscapeSelection.currentMix,
    // A mix chosen for sessions is its own: with none of its sounds left
    // it is silence, never the user's own mix, which it never named.
    SoundscapeSelectionKind.layers
        when library != null &&
            !(selection.mix ?? SoundMix.empty).layers.any(
              (l) => library.contains(l.soundId) || isSynthId(l.soundId),
            ) =>
      SoundscapeSelection.none,
    _ => selection,
  };

  /// Whether preset [id] exists and still has something to play (a preset with
  /// no sounds left, or none to begin with, does not). [library] null (still
  /// loading) takes its sounds on trust.
  bool _presetPlays(String id, SoundLibrary? library) {
    final preset = this.preset(id);
    if (preset == null || !preset.playsSound) return false;
    if (library == null) return true;
    return preset.mix.layers.any(
      (l) => library.contains(l.soundId) || isSynthId(l.soundId),
    );
  }

  SoundscapeState copyWith({
    SoundMix? mix,
    double? volume,
    bool? playing,
    SoundscapeOwner? owner,
    Object? sessionKind = _keep,
    List<Preset>? userPresets,
    Set<String>? failed,
    Map<SoundscapeSessionKind, SoundscapeSessionDefault>? sessionDefaults,
  }) => SoundscapeState(
    mix: mix ?? this.mix,
    volume: volume ?? this.volume,
    playing: playing ?? this.playing,
    owner: owner ?? this.owner,
    sessionKind: sessionKind == _keep
        ? this.sessionKind
        : sessionKind as SoundscapeSessionKind?,
    userPresets: userPresets ?? this.userPresets,
    failed: failed ?? this.failed,
    sessionDefaults: sessionDefaults ?? this.sessionDefaults,
  );
}

const _keep = Object();

/// Slider position to gain: squared, so the low end of the slider has room
/// for a sound barely there.
double layerGain(double volume) => volume * volume;

final soundscapeProvider =
    NotifierProvider<SoundscapeController, SoundscapeState>(
      SoundscapeController.new,
    );

/// The mixer: the Sounds screen and sessions drive it; it drives the
/// [SoundscapeEngine]. See "Sounds and the mixer" in ARCHITECTURE.md for the
/// API the player's Customize sheet uses.
class SoundscapeController extends Notifier<SoundscapeState> {
  late SoundscapeStore _store;
  late SoundscapeEngine _engine;
  late SoundscapeKeepAlive _keepAlive;
  StreamSubscription<SoundscapeCommand>? _commands;

  /// What the engine is playing, by sound id.
  final _applied = <String, SoundLayer>{};

  /// Settings a generated layer failed to retune to (the old ones still
  /// play), so later passes don't try them again on every change (a noise
  /// regeneration takes about 1 s). Cleared when the layer stops or other
  /// settings play.
  final _unplayable = <String, Map<String, Object?>>{};
  Future<void> _sync = Future.value();
  bool _held = false;
  bool? _enginePaused;
  double? _engineVolume;

  /// Whether the session player is playing (followed while a session runs).
  bool _sessionPlaying = true;

  /// Bumped when a session starts or ends; a start that finds it changed
  /// after resolving its mix was overtaken and does nothing.
  int _sessionToken = 0;

  /// Counts state changes, so a pass can tell it has been overtaken.
  int _updates = 0;

  /// Paused for another app's transient audio (a call); resumed with it.
  bool _pausedByFocus = false;

  /// A sound chooser (the Sounds sheet, on a session's sound) is open: see [beginAudition].
  _Audition? _audition;

  /// How long Sounds may sit paused on their own (after a manual pause, an
  /// unplug, a lost focus) before they stop and let go of the foreground
  /// service and its notification.
  @visibleForTesting
  static Duration pausedStandaloneTimeout = const Duration(minutes: 10);
  Timer? _idleTimer;
  AppLifecycleListener? _lifecycle;
  var _notification = const SoundscapeNotificationText(
    title: 'Sounds',
    text: 'Playing your mix',
    stop: 'Stop',
  );

  /// The Sounds screen passes localised text as it opens.
  void setNotificationText(SoundscapeNotificationText text) =>
      _notification = text;

  @override
  SoundscapeState build() {
    _store = SoundscapeStore(ref.watch(sharedPreferencesProvider));
    _engine = ref.watch(soundscapeEngineProvider);
    _keepAlive = ref.watch(soundscapeKeepAliveProvider);
    _commands = _keepAlive.commands.listen(_onCommand);
    try {
      // Swiping the app away detaches the (cached) engine; Sounds playing on
      // their own must not carry on with no screen to stop them from.
      _lifecycle = AppLifecycleListener(onDetach: _onDetach);
    } on FlutterError {
      // No widgets binding (plain unit tests).
    }
    ref.onDispose(() {
      _idleTimer?.cancel();
      _lifecycle?.dispose();
      _commands?.cancel();
      if (_held) unawaited(_keepAlive.release());
      unawaited(_engine.stopAll(fade: Duration.zero));
    });
    // Under a session, follow the session player (pauses, phone calls).
    // A completed voice is not playing, though iOS keeps reporting
    // `playing` for a player that has finished.
    ref.listen(
      audioStateProvider.select((s) => s.isPlaying && !s.isCompleted),
      (_, playing) {
        if (!state.inSession) return;
        _sessionPlaying = playing;
        if (state.underSession && state.playing != playing) {
          _update(state.copyWith(playing: playing));
        }
      },
    );
    unawaited(_dropVanishedSounds());
    unawaited(_store.migrateSessionDefaults());
    return SoundscapeState(
      mix: _currentMix(),
      volume: _store.readVolume(),
      userPresets: _store.readPresets(),
      sessionDefaults: _store.readSessionDefaults(),
    );
  }

  /// A sound a later version dropped or renamed would still fill a layer
  /// slot with no row to remove it: take it out of the saved mix once the
  /// library is known. Generated layers are not in the library and stay.
  Future<void> _dropVanishedSounds() async {
    final library = await ref.read(soundLibraryProvider.future);
    // An empty library is a failed read, not a catalogue that lost
    // everything: keep the mix for the next launch.
    if (!ref.mounted || library.sounds.isEmpty) return;
    final kept = state.mix.where((id) => _isKnown(id, library));
    if (kept.layers.length != state.mix.layers.length) _editMix(kept);
  }

  // ---------------------------------------------------------------------------
  // The Sounds screen

  /// Adds [soundId] to the mix, or takes it out. Adding to a silent mixer
  /// starts it on its own.
  void toggleSound(String soundId) {
    final mix = state.mix;
    if (mix.contains(soundId)) {
      _editMix(mix.remove(soundId));
      return;
    }
    if (mix.layers.length >= SoundMix.kMaxLayers) return;
    final failed = {...state.failed}..remove(soundId);
    _editMix(
      mix.put(
        SoundLayer(soundId: soundId, params: defaultSynthParams(soundId)),
      ),
      failed: failed,
      start: true,
    );
  }

  bool get canAddLayer => state.mix.layers.length < SoundMix.kMaxLayers;

  void setLayerVolume(String soundId, double volume) {
    final layer = state.mix.layer(soundId);
    if (layer == null) return;
    _editMix(state.mix.put(layer.copyWith(volume: volume.clamp(0.0, 1.0))));
  }

  void setLayerAnimate(String soundId, bool animate) {
    final layer = state.mix.layer(soundId);
    if (layer == null) return;
    _editMix(state.mix.put(layer.copyWith(animate: animate)));
  }

  /// Plays [to] in [from]'s place, at its level and with its Swell: a card's
  /// other recording (`kSoundVariants`). Nothing when [to] is already in
  /// the mix.
  void setLayerVariant(String from, String to) {
    final mix = state.mix;
    if (from == to || !mix.contains(from) || mix.contains(to)) return;
    final failed = {...state.failed}..remove(to);
    _editMix(
      SoundMix([
        for (final l in mix.layers)
          l.soundId == from
              ? SoundLayer(
                  soundId: to,
                  volume: l.volume,
                  animate: l.animate,
                  params: l.params,
                )
              : l,
      ]),
      failed: failed,
    );
  }

  /// A generated layer's settings (noise bands, drone root, beat …), as
  /// JSON (see `synth.dart`). The engine retunes it without a gap.
  void setLayerParams(String soundId, Map<String, Object?> params) {
    final layer = state.mix.layer(soundId);
    if (layer == null) return;
    _editMix(state.mix.put(layer.copyWith(params: params)));
  }

  void clearMix() => _editMix(SoundMix.empty);

  /// Puts back a mix [clearMix] took away (Undo): the same layers, volumes,
  /// swell and params. [play] plays it again; [paused] (with [play]) brings
  /// it back loaded but paused. It does nothing once the mix has anything in
  /// it, so a stale Undo never overwrites what was added since. Where the mix
  /// is not standalone (a session has since started) it comes back stopped.
  void restoreMix(SoundMix mix, {bool play = false, bool paused = false}) {
    if (mix.isEmpty || !state.mix.isEmpty) return;
    _editMix(mix, start: play);
    if (play && paused && state.owner == SoundscapeOwner.standalone) pause();
  }

  /// Master volume. Under a session it is that session kind's level.
  void setVolume(double volume) {
    final kind = _levelKind;
    if (kind != null) {
      setSessionVolume(kind, volume);
    } else {
      final v = volume.clamp(0.0, 1.0);
      _store.writeVolume(v);
      _update(state.copyWith(volume: v));
    }
  }

  /// The level sounds play at under sessions of [kind] (the one volume for
  /// that kind, whoever sets it). Applies at once if such a session runs.
  void setSessionVolume(SoundscapeSessionKind kind, double volume) {
    final v = volume.clamp(0.0, 1.0);
    final defaults = {
      ...state.sessionDefaults,
      kind: state.sessionDefault(kind).copyWith(volume: v),
    };
    _store.writeSessionDefaults(defaults);
    final audible = _levelKind == kind;
    _update(
      state.copyWith(volume: audible ? v : null, sessionDefaults: defaults),
    );
  }

  /// Whose level the mixer plays at: while a chooser is open, the kind it
  /// chooses for (a talks chooser opened during a sit is heard, and sets its
  /// level, as talks); otherwise the running session's kind; null on its
  /// own.
  SoundscapeSessionKind? get _levelKind => _audition?.kind ?? state.sessionKind;

  /// Play or pause. Starting from silence plays the current mix on its own.
  void togglePlay() {
    if (state.playing) {
      pause();
    } else {
      resume();
    }
  }

  void pause() => _update(state.copyWith(playing: false));

  void resume() {
    if (state.mix.isEmpty) return;
    _pausedByFocus = false;
    if (state.underSession) {
      _update(state.copyWith(playing: _sessionPlaying));
    } else if (state.active) {
      _update(state.copyWith(playing: true));
      // Another app may have taken focus for good meanwhile.
      if (_held) unawaited(_keepAlive.requestFocus());
    } else {
      _start();
    }
  }

  /// Stops the sounds (the Sounds screen's Stop; the notification's Stop).
  /// A running session stays a session: sounds added later join it.
  void stop() {
    // Stopped by hand while a chooser is open (its dock's Stop, the
    // notification's): what played before it opened stays stopped when it
    // closes.
    _audition = _audition?.stopped();
    _halt();
  }

  /// Stops the sounds because nothing is left to play (an emptied mix, a
  /// mix none of whose sounds would load): not a Stop the user asked for.
  void _halt() {
    _pausedByFocus = false;
    if (state.inSession) {
      _update(state.copyWith(playing: false, owner: SoundscapeOwner.none));
      return;
    }
    _update(
      state.copyWith(
        playing: false,
        owner: SoundscapeOwner.none,
        sessionKind: null,
        volume: _standaloneVolume(),
      ),
    );
  }

  /// The level sounds play at on their own: the Sounds volume, or while a
  /// chooser auditions, the level of the sessions it chooses for.
  double _standaloneVolume() {
    final audition = _audition;
    return audition == null
        ? _store.readVolume()
        : state.sessionDefault(audition.kind).volume;
  }

  /// Plays [selection] now. Outside a session it plays on its own; under a
  /// session it replaces what the session plays.
  Future<void> play(SoundscapeSelection selection, {double? volume}) async {
    final token = _sessionToken;
    final mix = await _resolve(selection, orCurrentMix: false);
    // A session started, changed or ended while this resolved: that
    // context is gone.
    if (token != _sessionToken) return;
    if (mix.isEmpty) {
      if (state.underSession) {
        _update(state.copyWith(playing: false));
      } else {
        _halt();
      }
      return;
    }
    if (_audition == null) _store.writeMix(mix);
    if (state.inSession) {
      _update(
        state.copyWith(
          mix: mix,
          playing: _sessionPlaying,
          owner: SoundscapeOwner.session,
          volume: volume ?? state.sessionDefault(_levelKind!).volume,
          failed: const {},
        ),
      );
    } else {
      _update(state.copyWith(mix: mix));
      _startStandalone(volume: volume);
    }
  }

  void applyPreset(String presetId) =>
      unawaited(play(SoundscapeSelection.preset(presetId)));

  /// A fresh id for a preset the user saves.
  static String newPresetId() =>
      'user-${DateTime.now().microsecondsSinceEpoch}';

  /// Saves the current mix as a preset named [name], holding only its
  /// Sound slot, and returns it.
  Preset? savePreset(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || state.mix.isEmpty) return null;
    final preset = Preset.sound(
      id: newPresetId(),
      name: trimmed,
      mix: state.mix,
    );
    putPreset(preset);
    return preset;
  }

  /// Keeps [preset]: in place of the one with its id, or as a new one, last.
  void putPreset(Preset preset) {
    if (preset.builtIn) return;
    final at = state.userPresets.indexWhere((p) => p.id == preset.id);
    final presets = [...state.userPresets];
    if (at < 0) {
      presets.add(preset);
    } else {
      presets[at] = preset;
    }
    _store.writePresets(presets);
    _update(state.copyWith(userPresets: presets));
  }

  /// Rename the saved preset in place. A dialog may have been open while
  /// its slots changed or it was deleted, so use the current entry by ID.
  void renamePreset(String id, String name) {
    final trimmed = name.trim();
    final preset = state.preset(id);
    if (preset == null ||
        preset.builtIn ||
        trimmed.isEmpty ||
        trimmed == preset.name) {
      return;
    }
    final presets = [
      for (final p in state.userPresets)
        if (p.id == id) p.copyWith(name: trimmed) else p,
    ];
    _store.writePresets(presets);
    // A name change leaves the playing mix and any unsaved edits alone.
    state = state.copyWith(userPresets: presets);
  }

  /// Reads the presets again, after something else rewrote the store (a
  /// deleted bell is swapped for the default one in every preset).
  void reloadPresets() =>
      _update(state.copyWith(userPresets: _store.readPresets()));

  /// [selection] as layers, without waiting for the library: what a preset
  /// saved now would hold as its sound.
  SoundMix selectionMix(SoundscapeSelection selection) =>
      switch (selection.kind) {
        SoundscapeSelectionKind.none => SoundMix.empty,
        SoundscapeSelectionKind.mix => _currentMix(),
        SoundscapeSelectionKind.preset =>
          state.preset(selection.id)?.mix ?? SoundMix.empty,
        SoundscapeSelectionKind.sound => SoundMix([
          SoundLayer(soundId: selection.id, volume: 0.8),
        ]),
        SoundscapeSelectionKind.layers => selection.mix ?? SoundMix.empty,
      };

  void deletePreset(String presetId) {
    final presets = [
      for (final p in state.userPresets)
        if (p.id != presetId) p,
    ];
    _store.writePresets(presets);
    // A kind that played the deleted preset plays the current mix instead
    // (and says so). A course's own choice resolves the same way on play.
    final deleted = SoundscapeSelection.preset(presetId);
    final defaults = {
      for (final MapEntry(:key, :value) in state.sessionDefaults.entries)
        key: value.selection == deleted
            ? value.copyWith(selection: SoundscapeSelection.currentMix)
            : value,
    };
    _store.writeSessionDefaults(defaults);
    _update(state.copyWith(userPresets: presets, sessionDefaults: defaults));
  }

  // ---------------------------------------------------------------------------
  // Sessions: nothing chosen for either kind by default (decision 17).

  /// What a session plays: the kind's [kindDefault], unless the session's
  /// scope chose its own [selection] (`none` for silence).
  static SoundscapeSessionDefault sessionSetting(
    SoundscapeSessionDefault kindDefault,
    SoundscapeSelection? selection,
  ) => selection == null
      ? kindDefault
      : kindDefault.copyWith(
          enabled: selection.kind != SoundscapeSelectionKind.none,
          selection: selection.kind == SoundscapeSelectionKind.none
              ? kindDefault.selection
              : selection,
        );

  SoundscapeSessionDefault sessionDefault(SoundscapeSessionKind kind) =>
      state.sessionDefault(kind);

  void setSessionDefault(
    SoundscapeSessionKind kind,
    SoundscapeSessionDefault value, {
    bool followNow = false,
  }) {
    final defaults = {...state.sessionDefaults, kind: value};
    _store.writeSessionDefaults(defaults);
    _update(state.copyWith(sessionDefaults: defaults));
    if (state.sessionKind == kind) {
      // Chosen from inside the running session (its player, its Customize):
      // it plays now, even over what the session was started with.
      if (followNow) _sessionSelection = null;
      unawaited(startSession(kind, selection: _sessionSelection));
    }
  }

  /// Keeps [choice] as what plays under sessions of [kind]: `none` switches
  /// the kind off and keeps its last selection for when it is on again.
  /// [followNow]: see [setSessionDefault].
  void setSessionChoice(
    SoundscapeSessionKind kind,
    SoundscapeSelection choice, {
    bool followNow = false,
  }) {
    final current = state.sessionDefault(kind);
    final off = choice.kind == SoundscapeSelectionKind.none;
    setSessionDefault(
      kind,
      current.copyWith(
        enabled: !off,
        selection: off ? current.selection : choice,
      ),
      followNow: followNow,
    );
  }

  /// What sessions of [kind] play with [selection] (the scope's own choice,
  /// or null for the kind's default), as the choice a chooser starts from:
  /// `none` while it is off, a dropped preset or sound as the current mix.
  SoundscapeSelection sessionChoice(
    SoundscapeSessionKind kind,
    SoundscapeSelection? selection, {
    SoundLibrary? library,
  }) {
    final setting = sessionSetting(state.sessionDefault(kind), selection);
    if (!setting.enabled) return SoundscapeSelection.none;
    return state.playable(setting.selection, library);
  }

  /// [selection] as the layers it plays (a stored default's fallbacks
  /// included: a dropped preset plays the current mix).
  Future<SoundMix> resolveSelection(SoundscapeSelection selection) =>
      _resolve(selection);

  // ---------------------------------------------------------------------------
  // The Sounds sheet on a session's sound (#66): choosing sounds is editing a mix, heard as it is
  // made. The draft lives in [state] while the chooser is open, so the same
  // controls (cards, presets, layers) edit it, but it is never written as
  // the user's own mix.

  /// Whether a chooser is open.
  bool get auditioning => _audition != null;

  /// A chooser is opening or open (one at a time: a double tap opens one).
  bool _chooserClaimed = false;

  /// Claims the one chooser; false when one is already opening or open.
  /// [releaseChooser] gives it back.
  bool claimChooser() {
    if (_chooserClaimed) return false;
    return _chooserClaimed = true;
  }

  void releaseChooser() => _chooserClaimed = false;

  /// Whether the open chooser still holds the mixer: false once a session
  /// has started or ended under it, when what plays is no longer its draft
  /// and nothing in the sheet should be kept.
  bool get auditionIntact =>
      _audition != null && _audition!.token == _sessionToken;

  /// A chooser opened on [draft], for sessions of [kind]. Inside a running
  /// session of that kind which plays [draft] already, it keeps playing and
  /// edits are heard under the session. Otherwise whatever played stops and
  /// [draft] waits, silent, for the first tap (a card, a preset, play);
  /// then it plays on its own at the level of [kind]'s sessions, or under
  /// the running session.
  void beginAudition(SoundscapeSessionKind kind, SoundMix draft) {
    if (_audition != null) endAudition();
    final before = state;
    _audition = _Audition(before, _sessionToken, kind);
    if (before.underSession &&
        before.sessionKind == kind &&
        before.mix == draft) {
      return;
    }
    _pausedByFocus = false;
    _update(
      state.copyWith(
        mix: draft,
        playing: false,
        owner: SoundscapeOwner.none,
        sessionKind: before.sessionKind,
        volume: state.sessionDefault(kind).volume,
        failed: const {},
      ),
    );
  }

  /// The chooser closed. What was there before it opened comes back (the
  /// user's own mix, playing or paused as it was; a session's sound),
  /// unless [keep]: inside a running session, the draft just chosen for it
  /// keeps playing. A session that started or ended meanwhile owns the
  /// mixer now, and nothing is put back over it.
  void endAudition({bool keep = false}) {
    final audition = _audition;
    if (audition == null) return;
    _audition = null;
    if (audition.token != _sessionToken) {
      if (!state.inSession) {
        _update(
          state.copyWith(
            mix: _currentMix(),
            playing: false,
            owner: SoundscapeOwner.none,
            volume: _store.readVolume(),
          ),
        );
      }
      return;
    }
    final before = audition.before;
    // Back in the same running session: its level is what is stored for
    // its kind now (the sheet's slider may have moved it), not the one it
    // had when the chooser opened. On its own, the Sounds volume.
    final sessionKind = before.sessionKind;
    final volume = sessionKind != null
        ? state.sessionDefault(sessionKind).volume
        : _store.readVolume();
    if (keep && state.inSession) {
      if (state.volume != volume) _update(state.copyWith(volume: volume));
      return;
    }
    final owner = before.owner;
    _update(
      state.copyWith(
        mix: before.mix,
        owner: owner,
        playing: owner == SoundscapeOwner.session
            ? _sessionPlaying
            : before.playing,
        sessionKind: sessionKind,
        volume: volume,
        failed: before.failed,
      ),
    );
  }

  /// The running session's own choice (a course's Customize selection),
  /// kept so a change to the kind's default does not override it.
  SoundscapeSelection? _sessionSelection;

  /// A session of [kind] is starting: play what its default says, at its
  /// volume. [selection] (the Customize sheet's choice for the session's
  /// scope) replaces the default's on/off and selection but not its volume;
  /// [override], for a caller that keeps its own setting, replaces all of it.
  /// Takes over anything playing on its own.
  Future<void> startSession(
    SoundscapeSessionKind kind, {
    SoundscapeSessionDefault? override,
    SoundscapeSelection? selection,
  }) async {
    final token = ++_sessionToken;
    _sessionSelection = selection;
    // Restarting within a running session (its setting changed) keeps the
    // player's play state; a new session starts as playing.
    if (state.sessionKind == null) _sessionPlaying = true;
    // Mark the session at once, so an endSession() while the mix resolves
    // is not lost.
    if (state.sessionKind != kind) {
      _update(state.copyWith(sessionKind: kind));
    }
    final setting =
        override ?? sessionSetting(state.sessionDefault(kind), selection);
    final mix = setting.enabled
        ? await _resolve(setting.selection)
        : SoundMix.empty;
    if (token != _sessionToken || state.sessionKind != kind) return;
    _pausedByFocus = false;
    if (mix.isEmpty) {
      _update(state.copyWith(playing: false, owner: SoundscapeOwner.none));
      return;
    }
    _update(
      state.copyWith(
        mix: mix,
        playing: _sessionPlaying,
        owner: SoundscapeOwner.session,
        // A level set while the mix resolved wins over the one read before.
        volume: override == null
            ? state.sessionDefault(kind).volume
            : setting.volume,
        failed: const {},
      ),
    );
  }

  /// The session player paused or resumed (iOS calls this; Android's state
  /// arrives through [audioStateProvider]).
  void setSessionPaused(bool paused) {
    if (!state.inSession) return;
    _sessionPlaying = !paused;
    if (state.underSession) _update(state.copyWith(playing: !paused));
  }

  /// The session is over: fade out and stop.
  void endSession() {
    if (!state.inSession) return;
    _sessionToken++;
    _sessionSelection = null;
    _update(
      state.copyWith(
        // A session may have played a preset or a single sound in place of
        // the current mix; the Sounds screen gets the user's mix back.
        mix: _currentMix(),
        playing: false,
        owner: SoundscapeOwner.none,
        sessionKind: null,
        volume: _store.readVolume(),
      ),
    );
  }

  /// The user's current mix: the one last saved from the Sounds screen (or
  /// played from it), never one a session chose for itself, which only
  /// lives in [state] while that session runs.
  SoundMix _currentMix() => _store.readMix() ?? kStarterPresets.first.mix;

  // ---------------------------------------------------------------------------

  /// [requested] as a mix. A stored default (a session) plays the current
  /// mix in place of a preset or sound that no longer exists; an explicit
  /// [play] of one plays nothing.
  Future<SoundMix> _resolve(
    SoundscapeSelection requested, {
    bool orCurrentMix = true,
  }) async {
    final library = await ref.read(soundLibraryProvider.future);
    final selection = orCurrentMix
        ? state.playable(requested, library)
        : requested;
    final SoundMix mix = switch (selection.kind) {
      SoundscapeSelectionKind.none => SoundMix.empty,
      SoundscapeSelectionKind.mix => switch (_currentMix()) {
        final current when current.isEmpty => kStarterPresets.first.mix,
        final current => current,
      },
      SoundscapeSelectionKind.preset =>
        state.presets.where((p) => p.id == selection.id).firstOrNull?.mix ??
            SoundMix.empty,
      SoundscapeSelectionKind.sound => SoundMix([
        SoundLayer(soundId: selection.id, volume: 0.8),
      ]),
      SoundscapeSelectionKind.layers => selection.mix ?? SoundMix.empty,
    };
    return mix.where((id) => _isKnown(id, library));
  }

  static bool _isKnown(String id, SoundLibrary library) =>
      library.contains(id) || isSynthId(id);

  static LayerSource _sourceFor(SoundLayer layer, SoundLibrary library) =>
      switch (layer.soundId) {
        kSynthNoiseId => NoiseLoopSource(
          NoiseSpec(params: NoiseParams.fromJson(layer.params)),
        ),
        kSynthDroneId => OscillatorSource(
          DroneParams.fromJson(layer.params).partials(),
        ),
        kSynthBinauralId => OscillatorSource(
          BinauralParams.fromJson(layer.params).partials(),
        ),
        _ => AssetLoopSource(
          library[layer.soundId]!.asset,
          channels: library[layer.soundId]!.channels,
        ),
      };

  void _editMix(SoundMix mix, {Set<String>? failed, bool start = false}) {
    // A chooser's draft is not the user's own mix.
    if (_audition == null) _store.writeMix(mix);
    if (mix.isEmpty && state.active) {
      _update(state.copyWith(mix: mix, failed: failed));
      _halt();
      return;
    }
    _update(state.copyWith(mix: mix, failed: failed));
    if (start && !state.active) _start();
  }

  /// Plays the current mix: under the running session if there is one,
  /// otherwise on its own.
  void _start({double? volume}) {
    if (state.sessionKind == null) {
      _startStandalone(volume: volume);
      return;
    }
    _update(
      state.copyWith(
        playing: _sessionPlaying,
        owner: SoundscapeOwner.session,
        volume: volume ?? state.sessionDefault(_levelKind!).volume,
        failed: const {},
      ),
    );
  }

  void _startStandalone({double? volume}) {
    if (volume != null && _audition == null) {
      _store.writeVolume(volume.clamp(0.0, 1.0));
    }
    _update(
      state.copyWith(
        playing: true,
        owner: SoundscapeOwner.standalone,
        sessionKind: null,
        volume: _standaloneVolume(),
        failed: const {},
      ),
    );
  }

  void _onCommand(SoundscapeCommand command) {
    if (state.owner != SoundscapeOwner.standalone) return;
    switch (command) {
      case SoundscapeCommand.stop:
        stop();
      case SoundscapeCommand.pause:
        // A call or a prompt: come back with it, but only if we were
        // playing (a paused mix stays paused).
        _pausedByFocus = _pausedByFocus || state.playing;
        pause();
      case SoundscapeCommand.lost:
      case SoundscapeCommand.noisy:
        // Another app took over playback, or the headphones came out: stay
        // paused (never resume on the speaker by itself).
        _pausedByFocus = false;
        pause();
      case SoundscapeCommand.resume:
        if (_pausedByFocus) {
          _pausedByFocus = false;
          _update(state.copyWith(playing: true));
        }
    }
  }

  void _onDetach() {
    if (state.owner == SoundscapeOwner.standalone) stop();
  }

  void _update(SoundscapeState next) {
    if (!ref.mounted) return;
    state = next;
    _updates++;
    _syncIdleTimer();
    _sync = _sync.then((_) => _apply()).catchError((
      Object error,
      StackTrace s,
    ) {
      AppLogger.e('SOUNDSCAPE', 'Mixer sync failed', error, s);
    });
  }

  void _syncIdleTimer() {
    final idle = state.owner == SoundscapeOwner.standalone && !state.playing;
    if (!idle) {
      _idleTimer?.cancel();
      _idleTimer = null;
      return;
    }
    _idleTimer ??= Timer(pausedStandaloneTimeout, () {
      _idleTimer = null;
      if (!ref.mounted) return;
      if (state.owner == SoundscapeOwner.standalone && !state.playing) stop();
    });
  }

  /// Brings the engine and the keep-alive service in line with [state].
  /// Serialised: one pass at a time, each reading the latest state.
  Future<void> _apply() async {
    if (!ref.mounted) return;
    final library = await ref.read(soundLibraryProvider.future);
    if (!ref.mounted) return;
    final s = state;
    final updates = _updates;
    final desired = <String, SoundLayer>{
      if (s.active)
        for (final l in s.mix.layers)
          if (_isKnown(l.soundId, library) && !s.failed.contains(l.soundId))
            l.soundId: l,
    };

    final standalone = s.owner == SoundscapeOwner.standalone && s.active;
    // Let go first when nothing should hold; take the service only once a
    // layer really plays (below), so a mix that cannot play never starts
    // it and then stops it before Android saw startForeground().
    if (!standalone) await _holdKeepAlive(false);

    final gain = layerGain(s.volume);
    if (_engineVolume != gain) {
      _engine.setMaster(gain);
      _engineVolume = gain;
    }
    if (_enginePaused != !s.playing) {
      _engine.setPaused(!s.playing);
      _enginePaused = !s.playing;
    }

    final stopping = [
      for (final id in [..._applied.keys])
        if (!desired.containsKey(id)) id,
    ];
    for (final id in stopping) {
      _applied.remove(id);
      _unplayable.remove(id);
    }
    final fades = [for (final id in stopping) _engine.stop(id)];

    final failed = <String>{};
    // Loading is slow. If anything changed meanwhile (stop, pause, the mix,
    // its owner), leave the rest to the queued pass.
    bool superseded() => !ref.mounted || _updates != updates;
    var stale = false;
    for (final layer in desired.values) {
      if (superseded()) {
        stale = true;
        break;
      }
      final motion = layer.animate ? LayerMotion.forSound(layer.soundId) : null;
      final current = _applied[layer.soundId];
      if (current == null) {
        final ok = await _engine.start(
          layer.soundId,
          _sourceFor(layer, library),
          gain: layerGain(layer.volume),
          motion: motion,
        );
        if (ok) {
          _applied[layer.soundId] = layer;
          // As soon as the first layer plays, not after the last has loaded:
          // loading can outlast the few seconds Android allows to start a
          // foreground service once the screen is off.
          if (standalone && !superseded()) await _holdKeepAlive(true);
        } else {
          failed.add(layer.soundId);
        }
      } else if (!SoundLayer.paramsEqual(current.params, layer.params) &&
          !_failedBefore(layer)) {
        final ok = await _engine.retune(
          layer.soundId,
          _sourceFor(layer, library),
          gain: layerGain(layer.volume),
          motion: motion,
        );
        if (ok) {
          _applied[layer.soundId] = layer;
          _unplayable.remove(layer.soundId);
        } else {
          // The old settings keep playing, and are recorded as what plays;
          // the rest of the change (volume, drift) still applies.
          AppLogger.w('SOUNDSCAPE', 'Kept ${layer.soundId} as it was');
          _unplayable[layer.soundId] = layer.params;
          final playing = layer.copyWith(params: current.params);
          _engine.setGain(
            layer.soundId,
            layerGain(playing.volume),
            motion: motion,
          );
          _applied[layer.soundId] = playing;
        }
      } else {
        // Same settings, or ones that failed before: only the level moves.
        // Back at what plays means a failed try is forgotten.
        if (SoundLayer.paramsEqual(current.params, layer.params)) {
          _unplayable.remove(layer.soundId);
        }
        final playing = layer.copyWith(params: current.params);
        if (current != playing) {
          _engine.setGain(
            layer.soundId,
            layerGain(playing.volume),
            motion: motion,
          );
          _applied[layer.soundId] = playing;
        }
      }
    }
    stale = stale || superseded();
    // A failure of a pass that was overtaken is not recorded: the queued
    // pass tries the sound again (it may be the one the user just re-added).
    if (failed.isNotEmpty && !stale) {
      state = state.copyWith(failed: {...state.failed, ...failed});
    }
    await Future.wait(fades);
    if (stale || superseded()) return;
    if (standalone && _applied.isNotEmpty) await _holdKeepAlive(true);
    // Nothing in the mix could play (every layer failed, or none is in the
    // library): stop, rather than hold the foreground service and its
    // notification over silence. Only if the mix is still the one this
    // pass tried; a newer edit gets its own pass.
    if (!superseded() &&
        s.active &&
        _applied.isEmpty &&
        state.active &&
        state.mix == s.mix) {
      _halt();
    }
    // Silent and nothing loaded: close the output stream too.
    if (ref.mounted && !s.active && _applied.isEmpty && !state.active) {
      await _engine.shutdown();
    }
  }

  bool _failedBefore(SoundLayer layer) {
    final failed = _unplayable[layer.soundId];
    return failed != null && SoundLayer.paramsEqual(failed, layer.params);
  }

  Future<void> _holdKeepAlive(bool hold) async {
    if (hold == _held) return;
    _held = hold;
    if (hold) {
      final text = _notification;
      final held = await _keepAlive.hold(
        title: text.title,
        text: text.text,
        stopLabel: text.stop,
      );
      // Refused (the app was not in the foreground): try again on the next
      // change rather than believe it held.
      if (!held) _held = false;
    } else {
      await _keepAlive.release();
    }
  }
}

/// What a chooser found when it opened, to put back as it closes.
class _Audition {
  const _Audition(this.before, this.token, this.kind);

  /// The same, with what played before it silenced: a Stop while the
  /// chooser was open.
  _Audition stopped() => _Audition(
    before.copyWith(playing: false, owner: SoundscapeOwner.none),
    token,
    kind,
  );

  final SoundscapeState before;

  /// The session token then: a different one means a session started or
  /// ended while the chooser was open.
  final int token;

  /// The sessions the chooser chooses for: their level is the draft's.
  final SoundscapeSessionKind kind;
}
