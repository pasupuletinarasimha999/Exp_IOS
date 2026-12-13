import 'package:flutter/material.dart';

/// Swipe left for the next month and right for the previous month. Vertical scrolling and
/// child controls (including the month strip) keep their own gestures.
class MonthSwipe extends StatefulWidget {
  final Widget child;
  final ValueChanged<int> onMonthShift;

  const MonthSwipe({
    super.key,
    required this.child,
    required this.onMonthShift,
  });

  @override
  State<MonthSwipe> createState() => _MonthSwipeState();
}

class _MonthSwipeState extends State<MonthSwipe> {
  double _distance = 0;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onHorizontalDragStart: (_) => _distance = 0,
    onHorizontalDragUpdate: (details) => _distance += details.delta.dx,
    onHorizontalDragCancel: () => _distance = 0,
    onHorizontalDragEnd: (details) {
      final velocity = details.primaryVelocity ?? 0;
      if (_distance.abs() >= 48 || velocity.abs() >= 250) {
        final direction = _distance.abs() >= 48 ? _distance : velocity;
        widget.onMonthShift(direction > 0 ? -1 : 1);
      }
      _distance = 0;
    },
    child: widget.child,
  );
}
