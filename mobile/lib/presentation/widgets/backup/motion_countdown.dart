import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

class MotionCountdown extends HookWidget {
  final DateTime deadline;
  final String? label;

  const MotionCountdown(this.deadline, {this.label, super.key});

  @override
  Widget build(BuildContext context) {
    int remaining() => max(0, (deadline.difference(DateTime.now()).inMilliseconds / 1000).ceil());
    final start = useMemoized(remaining, [deadline]);
    final ticks = useMemoized(
      () => Stream.periodic(const Duration(seconds: 1), (i) => min(start - i - 1, remaining())).take(start),
      [deadline],
    );
    final seconds = useStream(ticks, initialData: start, preserveState: false).data!;
    final time = '00:${seconds.toString().padLeft(2, '0')}';
    return Text(label == null ? time : '$label ($time)');
  }
}
