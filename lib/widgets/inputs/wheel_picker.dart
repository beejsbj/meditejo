import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:medito/constants/theme/expressive_typography.dart';
import 'package:medito/constants/theme/tokens.dart';
import 'package:medito/l10n/app_localizations.dart';

AppLocalizations _words(BuildContext context) =>
    AppLocalizations.of(context) ?? lookupAppLocalizations(const Locale('en'));

/// One value a [WheelPicker] can land on, with the words it shows ("6 min",
/// "Off", "Halfway") and, optionally, longer words for a screen reader.
class WheelOption<T> {
  const WheelOption(
    this.value,
    this.label, {
    this.semanticsLabel,
    this.scale = 1,
  });

  final T value;
  final String label;
  final String? semanticsLabel;

  /// Draws [label] larger: a lone symbol (∞) that the font sets small.
  final double scale;
}

/// Lets a parent wait for the wheels beneath it to come to rest. A wheel
/// reports only when it settles, so an action that reads the setting at once
/// (a Start button) would read the value from before a fling. Put a
/// [WheelSettleScope] above the wheels and `await group.settled()` first.
class WheelSettleGroup {
  final _wheels = <WheelPickerState<dynamic>>{};

  /// Longest [settled] waits: a finger still holding a wheel must not leave
  /// the caller waiting for ever.
  static const patience = Duration(seconds: 2);

  /// A wheel here is still turning (a finger on it, a fling, or a move).
  bool get moving => _wheels.any((wheel) => wheel._moving);

  /// Completes once every wheel here is at rest and has reported its value,
  /// including a wheel that starts turning while this waits for another.
  Future<void> settled() => Future.doWhile(() async {
    await Future.wait([for (final wheel in _wheels.toList()) wheel.settled()]);
    return moving;
  }).timeout(patience, onTimeout: () {});
}

/// Provides a [WheelSettleGroup] to the [WheelPicker]s below it.
class WheelSettleScope extends InheritedWidget {
  const WheelSettleScope({
    super.key,
    required this.group,
    required super.child,
  });

  final WheelSettleGroup group;

  static WheelSettleGroup? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WheelSettleScope>()?.group;

  @override
  bool updateShouldNotify(WheelSettleScope oldWidget) =>
      group != oldWidget.group;
}

/// A scroll-wheel picker (BRIEF decision 18): the chosen value centred on a
/// tonal band, its neighbours fading and shrinking above and below, as in the
/// iOS time picker. It snaps to a value, ticks under the finger, and reports
/// the value once the wheel comes to rest, so a flick through twenty values
/// writes one setting, not twenty.
///
/// Tapping a neighbour moves to it. With [parseEntry], tapping the centred
/// value (or a long press anywhere) asks for an exact value instead. A screen
/// reader gets one adjustable control: "Interval, 6 min", swipe up or down to
/// step, plus a "Type a value" action when typing is offered.
class WheelPicker<T> extends StatefulWidget {
  const WheelPicker({
    super.key,
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
    this.parseEntry,
    this.entryHint,
    this.entryText,
    this.visibleItems = 5,
    this.itemExtent = 40,
    this.enabled = true,
    this.large = false,
    this.followAnimated = false,
  }) : assert(visibleItems >= 3 && visibleItems % 2 == 1);

  /// What the wheel sets, for the screen reader and the typing dialog.
  final String label;
  final List<WheelOption<T>> options;
  final T value;
  final ValueChanged<T> onChanged;

  /// Turns typed text into a value (null: not one of [options]). Null: the
  /// wheel offers no typing; short lists do not need it.
  final T? Function(String text)? parseEntry;

  /// Shown under the typing field, e.g. "1 to 299 minutes".
  final String? entryHint;

  /// The typing field's starting text for a value. Default: a whole number
  /// value as it is (never digits scraped from a label such as "1 h 35 min",
  /// which would read as 135), and nothing for a negative one (a sentinel
  /// such as Halfway).
  final String Function(T value)? entryText;

  static String _defaultEntryText(Object? value) =>
      value is num && value >= 0 ? value.round().toString() : '';

  /// Rows on show, the centred one included.
  final int visibleItems;

  /// One row's height at 1× text; it grows with the text size.
  final double itemExtent;

  /// Off: the wheel shows its value, dimmed, and cannot be turned (a drag
  /// on it scrolls whatever is around it).
  final bool enabled;

  /// A sheet's one main wheel: its values are set larger.
  final bool large;

  /// A value set from outside (a button beside the wheel) is turned to
  /// rather than jumped to.
  final bool followAnimated;

  @override
  State<WheelPicker<T>> createState() => WheelPickerState<T>();
}

/// Public so tests (and callers that need it) can find the wheel's state.
class WheelPickerState<T> extends State<WheelPicker<T>> {
  late FixedExtentScrollController _controller;
  late int _selected;
  late T _reported;

  /// A finger (or its fling) is moving the wheel: those ticks buzz.
  bool _userDriven = false;

  WheelSettleGroup? _group;

  /// Waiting callers; completed when the wheel next comes to rest.
  final _atRest = <Completer<void>>[];

  // Computed once: the token re-runs its spring simulation on every read.
  static final _settle = MeditejoMotion.standardSpatial.duration;
  static final _settleCurve = MeditejoMotion.standardSpatial.curve;

  int get selectedIndex => _selected;

  int _indexOf(T value) {
    final i = widget.options.indexWhere((o) => o.value == value);
    return i < 0 ? 0 : i;
  }

  @override
  void initState() {
    super.initState();
    _selected = _indexOf(widget.value);
    _reported = widget.value;
    _controller = FixedExtentScrollController(initialItem: _selected);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final group = WheelSettleScope.maybeOf(context);
    if (group == _group) return;
    _group?._wheels.remove(this);
    _group = group?.._wheels.add(this);
  }

  @override
  void didUpdateWidget(WheelPicker<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final target = _indexOf(widget.value);
    _reported = widget.value;
    // The value changed elsewhere (or the options did): follow it, unless the
    // user is in the middle of turning the wheel.
    if (!_moving && target != _selected) {
      _selected = target;
      if (!_controller.hasClients) return;
      if (widget.followAnimated && !MediaQuery.of(context).disableAnimations) {
        unawaited(
          _controller.animateToItem(
            target,
            duration: _settle,
            curve: _settleCurve,
          ),
        );
      } else {
        _controller.jumpToItem(target);
      }
    }
  }

  @override
  void dispose() {
    _group?._wheels.remove(this);
    _releaseWaiters();
    _controller.dispose();
    super.dispose();
  }

  bool get _moving =>
      _controller.hasClients && _controller.position.isScrollingNotifier.value;

  /// Completes once the wheel is at rest and has reported where it landed:
  /// at once when it is already still, else when the motion ends.
  Future<void> settled() {
    if (!_moving) {
      _report(_selected);
      return Future.value();
    }
    final waiting = Completer<void>();
    _atRest.add(waiting);
    return waiting.future;
  }

  void _releaseWaiters() {
    for (final waiting in _atRest) {
      if (!waiting.isCompleted) waiting.complete();
    }
    _atRest.clear();
  }

  void _report(int index) {
    final value = widget.options[index].value;
    if (value == _reported) return;
    _reported = value;
    widget.onChanged(value);
  }

  /// Moves to [index] and reports it at once (not when the motion ends, so a
  /// sheet closed mid-motion still keeps the choice).
  void moveTo(int index) {
    final i = index.clamp(0, widget.options.length - 1);
    _report(i);
    if (!_controller.hasClients) return;
    if (MediaQuery.of(context).disableAnimations) {
      _controller.jumpToItem(i);
    } else {
      unawaited(
        _controller.animateToItem(i, duration: _settle, curve: _settleCurve),
      );
    }
  }

  Future<void> typeEntry() async {
    final parse = widget.parseEntry;
    if (parse == null) return;
    final value = await showDialog<T>(
      context: context,
      builder: (_) => _EntryDialog<T>(
        label: widget.label,
        hint: widget.entryHint,
        initial:
            widget.entryText?.call(widget.options[_selected].value) ??
            WheelPicker._defaultEntryText(widget.options[_selected].value),
        parse: parse,
      ),
    );
    if (!mounted || value == null) return;
    final index = widget.options.indexWhere((o) => o.value == value);
    if (index >= 0) moveTo(index);
  }

  bool _onScroll(ScrollNotification n) {
    if (n is ScrollStartNotification && n.dragDetails != null) {
      _userDriven = true;
    } else if (n is ScrollEndNotification) {
      _userDriven = false;
      _report(_selected);
      _releaseWaiters();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final type = context.typography;
    final extent = MediaQuery.textScalerOf(
      context,
    ).scale(widget.itemExtent).clamp(widget.itemExtent, double.infinity);
    final last = widget.options.length - 1;
    String spoken(int i) =>
        widget.options[i].semanticsLabel ?? widget.options[i].label;
    final centre =
        (widget.large
                ? type.emphasized.headlineLarge!
                : type.emphasized.titleLarge!)
            .copyWith(color: scheme.onSecondaryContainer);
    final neighbour =
        (widget.large ? type.baseline.titleLarge! : type.baseline.titleMedium!)
            .copyWith(color: scheme.onSurfaceVariant);

    final wheel = SizedBox(
      height: extent * widget.visibleItems,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // The band the chosen value sits on.
          Container(
            height: extent,
            decoration: BoxDecoration(
              color: scheme.secondaryContainer,
              borderRadius: BorderRadius.circular(MeditejoShapes.large),
            ),
          ),
          NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: ListWheelScrollView.useDelegate(
              controller: _controller,
              itemExtent: extent,
              physics: const FixedExtentScrollPhysics(),
              diameterRatio: 2.4,
              perspective: 0.002,
              onSelectedItemChanged: (i) {
                setState(() => _selected = i);
                if (_userDriven) unawaited(HapticFeedback.selectionClick());
              },
              childDelegate: ListWheelChildBuilderDelegate(
                childCount: widget.options.length,
                builder: (context, i) => GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: i == _selected ? typeEntry : () => moveTo(i),
                  onLongPress: widget.parseEntry == null ? null : typeEntry,
                  child: _WheelItem(
                    controller: _controller,
                    index: i,
                    extent: extent,
                    label: widget.options[i].label,
                    labelScale: widget.options[i].scale,
                    centre: centre,
                    neighbour: neighbour,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );

    final enabled = widget.enabled;
    return Semantics(
      label: widget.label,
      value: spoken(_selected),
      // Said only when off, so an ordinary wheel reads as before.
      enabled: enabled ? null : false,
      increasedValue: enabled && _selected < last
          ? spoken(_selected + 1)
          : null,
      decreasedValue: enabled && _selected > 0 ? spoken(_selected - 1) : null,
      onIncrease: enabled && _selected < last
          ? () => moveTo(_selected + 1)
          : null,
      onDecrease: enabled && _selected > 0 ? () => moveTo(_selected - 1) : null,
      customSemanticsActions: !enabled || widget.parseEntry == null
          ? null
          : {
              CustomSemanticsAction(label: _words(context).wheelTypeValue):
                  typeEntry,
            },
      // The rows are a run of loose labels to a screen reader; the control
      // above says which is chosen and what it sets.
      // The same widgets on or off, so turning it on keeps its scroll
      // view (and its controller on one view).
      child: ExcludeSemantics(
        child: IgnorePointer(
          ignoring: !enabled,
          child: Opacity(opacity: enabled ? 1 : 0.38, child: wheel),
        ),
      ),
    );
  }
}

/// One row, styled by its distance from the centre: the chosen value in the
/// emphasized style on the band, neighbours lighter, fainter and smaller.
class _WheelItem extends StatelessWidget {
  const _WheelItem({
    required this.controller,
    required this.index,
    required this.extent,
    required this.label,
    this.labelScale = 1,
    required this.centre,
    required this.neighbour,
  });

  final double labelScale;
  final FixedExtentScrollController controller;
  final int index;
  final double extent;
  final String label;
  final TextStyle centre, neighbour;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final at = controller.hasClients
            ? controller.offset / extent
            : controller.initialItem.toDouble();
        final distance = (at - index).abs();
        final t = distance.clamp(0.0, 1.0);
        return Center(
          child: Opacity(
            opacity: (1 - distance * 0.3).clamp(0.2, 1.0),
            child: Transform.scale(
              scale: (1 - distance.clamp(0.0, 2.0) * 0.07) * labelScale,
              // A narrow wheel (three in a row) shrinks a long value to fit
              // rather than cutting it.
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle.lerp(centre, neighbour, t),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _EntryDialog<T> extends StatefulWidget {
  const _EntryDialog({
    required this.label,
    required this.hint,
    required this.initial,
    required this.parse,
  });

  final String label;
  final String? hint;
  final String initial;
  final T? Function(String) parse;

  @override
  State<_EntryDialog<T>> createState() => _EntryDialogState<T>();
}

class _EntryDialogState<T> extends State<_EntryDialog<T>> {
  late final _text = TextEditingController(text: widget.initial)
    ..selection = TextSelection(
      baseOffset: 0,
      extentOffset: widget.initial.length,
    );
  bool _invalid = false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    final value = widget.parse(_text.text.trim());
    if (value == null) {
      setState(() => _invalid = true);
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final material = MaterialLocalizations.of(context);
    return AlertDialog(
      title: Text(widget.label),
      content: TextField(
        key: const ValueKey('wheel_picker_entry'),
        controller: _text,
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _submit(),
        onChanged: (_) => _invalid ? setState(() => _invalid = false) : null,
        decoration: InputDecoration(
          helperText: _invalid ? null : widget.hint,
          errorText: _invalid
              ? (widget.hint ?? _words(context).wheelInvalidValue)
              : null,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(material.cancelButtonLabel),
        ),
        TextButton(onPressed: _submit, child: Text(material.okButtonLabel)),
      ],
    );
  }
}
