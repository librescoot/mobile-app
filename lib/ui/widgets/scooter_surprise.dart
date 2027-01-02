import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../domain/scooter_colors.dart';

/// Tapping the scooter often enough dresses it in one of the limited colors for
/// a while. It starts to shake on the way there.
class ScooterSurprise extends StatefulWidget {
  const ScooterSurprise({
    super.key,
    required this.look,
    required this.enabled,
    required this.builder,
    this.onChanged,
    this.random,
    this.thresholds = const [42, 69, 83],
    this.duration,
  });

  /// What the scooter wears otherwise. A new one ends the surprise.
  final ScooterColorSelection look;
  final bool enabled;
  final Widget Function(BuildContext context, ScooterColorSelection look) builder;

  /// Called with the limited color, and with null once it is over.
  final ValueChanged<int?>? onChanged;
  final Random? random;
  final List<int> thresholds;
  final Duration? duration;

  @override
  State<ScooterSurprise> createState() => _ScooterSurpriseState();
}

class _ScooterSurpriseState extends State<ScooterSurprise> with SingleTickerProviderStateMixin {
  late final Random _random = widget.random ?? Random();
  late final AnimationController _shake =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 180));
  late int _threshold = _nextThreshold();
  double _strength = 0;
  int _taps = 0;
  int? _color;
  Timer? _end;

  int _nextThreshold() => widget.thresholds[_random.nextInt(widget.thresholds.length)];

  @override
  void didUpdateWidget(covariant ScooterSurprise oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.look == oldWidget.look && (widget.enabled || !oldWidget.enabled)) return;
    if (_color != null) WidgetsBinding.instance.addPostFrameCallback((_) => widget.onChanged?.call(null));
    _reset();
  }

  @override
  void dispose() {
    _end?.cancel();
    _shake.dispose();
    super.dispose();
  }

  void _reset() {
    _end?.cancel();
    _shake.reset();
    _color = null;
    _taps = 0;
    _strength = 0;
    _threshold = _nextThreshold();
  }

  void _tap() {
    if (!widget.enabled || _color != null) return;
    _taps++;
    final quiet = (_threshold * 0.55).floor();
    if (_taps >= quiet) {
      _strength = 0.5 + 7.5 * ((_taps - quiet) / (_threshold - quiet)).clamp(0, 1);
      _shake.forward(from: 0);
    }
    if (_taps >= _threshold) _surprise();
  }

  void _surprise() {
    final choices = [7, 8, 9]..remove(widget.look.paint == null ? widget.look.color : null);
    setState(() => _color = choices[_random.nextInt(choices.length)]);
    widget.onChanged?.call(_color);
    HapticFeedback.mediumImpact();
    _end = Timer(widget.duration ?? Duration(seconds: 10 + _random.nextInt(21)), () {
      setState(_reset);
      widget.onChanged?.call(null);
    });
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
        excludeFromSemantics: true,
        behavior: HitTestBehavior.translucent,
        onTap: _tap,
        child: AnimatedBuilder(
          animation: _shake,
          child: widget.builder(context, _color == null ? widget.look : ScooterColorSelection(_color!)),
          builder: (context, child) {
            final offset = sin(_shake.value * pi * 4) * _strength * (1 - _shake.value);
            return Transform.translate(
              key: const ValueKey('scooter-shake'),
              offset: Offset(offset, 0),
              child: Transform.rotate(angle: offset * 0.0025, child: child),
            );
          },
        ),
      );
}
