import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'theme.dart';

/// The agent's terminal with a face: it looks at the reader, types, hammers, and smiles.
class WorkingFace extends StatefulWidget {
  const WorkingFace({super.key});

  @override
  State<WorkingFace> createState() => _WorkingFaceState();
}

class _WorkingFaceState extends State<WorkingFace>
    with SingleTickerProviderStateMixin {
  late final _round = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: WorkingFacePainter.all),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _round.value = WorkingFacePainter.still / WorkingFacePainter.all;
    } else if (!_round.isAnimating) {
      _round.repeat();
    }
  }

  @override
  void dispose() {
    _round.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      size: const Size.square(26),
      painter: WorkingFacePainter(_round),
    ),
  );
}

/// The twin of the Mac's `WorkingFace`, on a square of 32.
class WorkingFacePainter extends CustomPainter {
  WorkingFacePainter(this.round) : super(repaint: round);

  /// From 0 to 1 through all of them.
  final Animation<double> round;

  /// How long each of them shows, in milliseconds.
  static const look = 1500, type = 2000, tool = 2000, smile = 1500;
  static const all = look + type + tool + smile;

  /// Where it stands with less motion: it looks at the reader.
  static const still = 700;

  static double _ease(double x) => x * x * (3 - 2 * x);

  static Paint _line(double width) => Paint()
    ..color = AppColors.deep
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  static void _bar(
    Canvas canvas,
    double left,
    double top,
    double width,
    double height,
    double radius,
  ) => canvas.drawRRect(
    RRect.fromRectAndRadius(
      Rect.fromLTWH(left, top, width, height),
      Radius.circular(radius),
    ),
    Paint()..color = AppColors.deep,
  );

  static void _across(Canvas canvas, double from, double to, double y) =>
      canvas.drawLine(Offset(from, y), Offset(to, y), _line(2.2));

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / 32)
      ..drawRRect(
        RRect.fromLTRBR(3.2, 4.2, 28.8, 25.2, const Radius.circular(4.4)),
        _line(2.4),
      );
    _bar(canvas, 11, 28, 10, 2, 1);
    var at = round.value * all;
    if (at < look) {
      _look(canvas, at);
    } else if ((at -= look) < type) {
      _type(canvas, at);
    } else if ((at -= type) < tool) {
      _hammer(canvas, at % (tool / 3));
    } else {
      _smile(canvas, at - tool);
    }
    canvas.restore();
  }

  /// From the side to the reader, and a blink.
  void _look(Canvas canvas, double at) {
    final aside = -2.6 * (1 - _ease(((at - 250) / 250).clamp(0, 1)));
    final open = ((at - 1000).abs() / 90).clamp(.12, 1.0);
    for (final eye in const [11.6, 20.4]) {
      _bar(
        canvas,
        eye + aside - 1.55,
        12.6 - 2.7 * open,
        3.1,
        5.4 * open,
        math.min(1.55, 2.7 * open),
      );
    }
    _across(canvas, 14 + aside * .6, 18 + aside * .6, 19.4);
  }

  /// Letter by letter, seven in each of two lines.
  void _type(Canvas canvas, double at) {
    final letters = math.min(14, at ~/ 115);
    final one = math.min(letters, 7), two = letters - one;
    canvas.drawPath(
      Path()..addPolygon(const [
        Offset(8, 9),
        Offset(10.9, 11.8),
        Offset(8, 14.6),
      ], false),
      _line(2.3),
    );
    if (one > 0) _across(canvas, 14.4, 14.4 + one * 1.4, 11.8);
    if (two > 0) _across(canvas, 8.2, 8.2 + two * 1.5, 19.4);
    if (letters == 14 && at % 360 >= 200) return;
    if (one < 7) {
      final cursor = one == 0 ? 13.4 : 16 + one * 1.4;
      _bar(canvas, cursor, 9.8, 2.2, 4, .6);
    } else {
      final cursor = two == 0 ? 7.2 : 10.4 + two * 1.5;
      _bar(canvas, cursor, 17.4, 2.2, 4, .6);
    }
  }

  /// It lifts, strikes at 520, and sparks fly.
  void _hammer(Canvas canvas, double at) {
    final up = at < 400
        ? _ease(at / 400)
        : at < 520
        ? 1 - math.pow((at - 400) / 120, 2)
        : 0;
    _bar(canvas, 15.5, 20.2, 10.5, 2.5, 1.2);
    if (at >= 520) {
      final far = (at - 520) / 147 * 1.6;
      canvas
        ..drawLine(
          Offset(25 + far, 16.6 - far),
          Offset(25.4 + far, 16.2 - far),
          _line(1.5),
        )
        ..drawLine(
          Offset(22.6, 14.6 - far),
          Offset(22.6, 14 - far),
          _line(1.5),
        );
    }
    canvas
      ..translate(8.6, 20.6)
      ..rotate((62 - 58 * up) * math.pi / 180);
    _bar(canvas, -1.25, -11.4, 2.5, 12.4, 1.25);
    _bar(canvas, -3.6, -13.2, 8, 4.6, 1.4);
  }

  /// And nods twice.
  void _smile(Canvas canvas, double at) {
    canvas.translate(0, .4 - .9 * math.sin(at / smile * math.pi * 2).abs());
    for (final x in const [9.5, 18.3]) {
      canvas.drawPath(
        Path()
          ..moveTo(x, 13.4)
          ..quadraticBezierTo(x + 2.1, 8.6, x + 4.2, 13.4),
        _line(2.3),
      );
    }
    final mouth = Path()
      ..moveTo(11, 16.8)
      ..cubicTo(13, 21.4, 19, 21.4, 21, 16.8)
      ..close();
    canvas
      ..drawPath(mouth, Paint()..color = AppColors.deep)
      ..drawPath(mouth, _line(2.3));
  }

  @override
  bool shouldRepaint(WorkingFacePainter old) => old.round != round;
}
