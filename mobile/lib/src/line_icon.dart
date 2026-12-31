import 'package:flutter/material.dart';

import 'theme.dart';

/// The design's own icons, which Flutter doesn't have.
class LineIcon extends CustomPainter {
  const LineIcon(
    this.path, {
    this.color = AppColors.ink,
    this.width = 2,
    this.square = 24,
  });

  /// On a [square] of this size.
  final Path Function() path;
  final double square;
  final Color color;
  final double width;

  static Path turn() => Path()
    ..addRRect(RRect.fromLTRBR(4, 8.5, 12, 20.5, const Radius.circular(1.5)))
    ..moveTo(12, 13.5)
    ..relativeLineTo(6.5, 0)
    ..arcToPoint(const Offset(20, 15), radius: const Radius.circular(1.5))
    ..relativeLineTo(0, 4)
    ..arcToPoint(const Offset(18.5, 20.5), radius: const Radius.circular(1.5))
    ..lineTo(12, 20.5)
    ..moveTo(11, 4.5)
    ..relativeLineTo(4, 0)
    ..relativeArcToPoint(const Offset(3, 3), radius: const Radius.circular(3))
    ..lineTo(18, 10)
    ..moveTo(15.7, 8)
    ..relativeLineTo(2.3, 2.3)
    ..lineTo(20.3, 8);

  static Path face() {
    const round = Radius.circular(2);
    return Path()
      ..moveTo(4, 8)
      ..lineTo(4, 6)
      ..relativeArcToPoint(const Offset(2, -2), radius: round)
      ..relativeLineTo(2, 0)
      ..moveTo(16, 4)
      ..relativeLineTo(2, 0)
      ..relativeArcToPoint(const Offset(2, 2), radius: round)
      ..relativeLineTo(0, 2)
      ..moveTo(20, 16)
      ..relativeLineTo(0, 2)
      ..relativeArcToPoint(const Offset(-2, 2), radius: round)
      ..relativeLineTo(-2, 0)
      ..moveTo(8, 20)
      ..lineTo(6, 20)
      ..relativeArcToPoint(const Offset(-2, -2), radius: round)
      ..relativeLineTo(0, -2)
      ..moveTo(9, 9.5)
      ..relativeLineTo(0, 1.5)
      ..moveTo(15, 9.5)
      ..relativeLineTo(0, 1.5)
      ..moveTo(12, 9.5)
      ..relativeLineTo(0, 3.5)
      ..relativeLineTo(-1, 0)
      ..moveTo(9.3, 15.5)
      ..relativeCubicTo(1.6, 1.3, 3.8, 1.3, 5.4, 0);
  }

  static Path canvas() => Path()
    ..addRRect(
      RRect.fromLTRBR(3.5, 4.5, 20.5, 16.5, const Radius.circular(1.5)),
    )
    ..moveTo(7, 13)
    ..relativeCubicTo(1.5, -4, 3, -4, 4, -1.5)
    ..relativeCubicTo(1, 2.5, 2.5, 2, 5.5, -2.5)
    ..moveTo(9, 20)
    ..relativeLineTo(1.5, -3.5)
    ..moveTo(15, 20)
    ..relativeLineTo(-1.5, -3.5);

  static Path hide() => Path()
    ..moveTo(5.5, 12)
    ..lineTo(18.5, 12);

  static Path small() => _corners(const [
    Offset(4.5, 10),
    Offset(10, 10),
    Offset(10, 4.5),
  ], const Offset(4.5, 4.5));

  static Path large() => _corners(const [
    Offset(14, 4.5),
    Offset(19.5, 4.5),
    Offset(19.5, 10),
  ], const Offset(13.5, 10.5));

  /// An arrow's head with its tail, and the same from the opposite corner.
  static Path _corners(List<Offset> head, Offset tail) {
    final path = Path();
    for (final Offset Function(Offset) at in [
      (point) => point,
      (point) => const Offset(24, 24) - point,
    ]) {
      path
        ..addPolygon([...head.map(at)], false)
        ..addPolygon([at(head[1]), at(tail)], false);
    }
    return path;
  }

  static Path eraser() {
    const round = Radius.circular(1.5);
    return Path()
      ..moveTo(8.5, 19.5)
      ..relativeLineTo(-4.3, -4.3)
      ..relativeArcToPoint(const Offset(0, -2.1), radius: round)
      ..relativeLineTo(8.3, -8.3)
      ..relativeArcToPoint(const Offset(2.1, 0), radius: round)
      ..relativeLineTo(4.6, 4.6)
      ..relativeArcToPoint(const Offset(0, 2.1), radius: round)
      ..relativeLineTo(-8, 8)
      ..close()
      ..moveTo(8.5, 9)
      ..relativeLineTo(6.5, 6.5)
      ..moveTo(8.5, 19.5)
      ..lineTo(19, 19.5);
  }

  @override
  void paint(Canvas canvas, Size size) => canvas
    ..scale(size.width / square)
    ..drawPath(
      path(),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );

  @override
  bool shouldRepaint(LineIcon old) =>
      path != old.path || color != old.color || width != old.width;
}

/// The canvas's tools, on a square of 20.
abstract final class CanvasIcons {
  /// Each row is a line through its points: x, y, x, y.
  static Path _lines(List<List<double>> lines) {
    final path = Path();
    for (final line in lines) {
      path.addPolygon([
        for (var i = 0; i < line.length; i += 2) Offset(line[i], line[i + 1]),
      ], false);
    }
    return path;
  }

  static Path select() => Path()
    ..addPolygon(const [
      Offset(5, 3),
      Offset(15.5, 9.2),
      Offset(10.8, 10.4),
      Offset(8.4, 14.8),
    ], true);

  static Path box() => Path()
    ..addRRect(
      RRect.fromLTRBR(2.5, 4.5, 17.5, 15.5, const Radius.circular(1.5)),
    );

  static Path circle() =>
      Path()..addOval(const Rect.fromLTRB(2.5, 3.8, 17.5, 16.2));

  static Path arrow() => _lines(const [
    [4, 16, 16, 4],
    [10, 4, 16, 4, 16, 10],
  ]);

  static Path text() => _lines(const [
    [4, 6, 4, 4, 16, 4, 16, 6],
    [10, 4, 10, 16],
    [7.5, 16, 12.5, 16],
  ]);

  static Path emoji() => Path()
    ..addOval(const Rect.fromLTRB(2.5, 2.5, 17.5, 17.5))
    ..moveTo(6.8, 12)
    ..relativeCubicTo(1.6, 2.3, 4.8, 2.3, 6.4, 0)
    ..moveTo(7.4, 7.8)
    ..relativeLineTo(0, .1)
    ..moveTo(12.6, 7.8)
    ..relativeLineTo(0, .1);

  static Path elbow() => _lines(const [
    [3, 5, 10, 5, 10, 15, 17, 15],
    [14, 12, 17, 15, 14, 18],
  ]);

  static Path doubleHeaded() => _lines(const [
    [4, 16, 16, 4],
    [10, 4, 16, 4, 16, 10],
    [10, 16, 4, 16, 4, 10],
  ]);

  static Path twoWay() => _lines(const [
    [3, 7, 17, 7],
    [14, 4, 17, 7, 14, 10],
    [17, 13, 3, 13],
    [6, 10, 3, 13, 6, 16],
  ]);

  static Path circular() => Path()
    ..moveTo(16.4, 8)
    ..arcToPoint(
      const Offset(17, 11),
      radius: const Radius.circular(7),
      largeArc: true,
      clockwise: false,
    )
    ..moveTo(17, 3.5)
    ..lineTo(17, 8)
    ..lineTo(12.5, 8);

  static Path solid() => _lines(const [
    [2.5, 10, 17.5, 10],
  ]);

  static Path dashed() => _lines(const [
    // Their round ends are longer.
    [2.5, 10, 4, 10],
    [9.2, 10, 10.8, 10],
    [16, 10, 17.5, 10],
  ]);

  static Path dotted() => _lines(const [
    [2.5, 10, 2.6, 10],
    [6.3, 10, 6.4, 10],
    [10, 10, 10.1, 10],
    [13.7, 10, 13.8, 10],
    [17.4, 10, 17.5, 10],
  ]);
}
