import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// What a line is drawn with, and its width in parts of the paper's.
enum Pen {
  black(Color(0xFF1D1D1F), .008),
  red(Color(0xFFC22A20), .008),
  blue(Color(0xFF0A63E0), .008),
  green(Color(0xFF249A3F), .008),
  eraser(Color(0xFFFFFFFF), .05);

  const Pen(this.color, this.width);
  final Color color;
  final double width;
}

/// A line, or a dot. Its points are in parts of the paper's width, so that it
/// fits every size.
class Line {
  Line(this.pen, this.points);
  final Pen pen;
  final List<Offset> points;

  /// False when [at] is where the line already ends.
  bool goTo(Offset at) {
    if ((at - points.last).distance < .002) return false;
    points.add(at);
    return true;
  }

  void paint(Canvas canvas, double paperWidth) {
    final paint = Paint()..color = pen.color;
    final width = pen.width * paperWidth;
    final at = [for (final point in points) point * paperWidth];
    if (at.length == 1) return canvas.drawCircle(at.single, width / 2, paint);
    final path = Path()..moveTo(at.first.dx, at.first.dy);
    // Bent by the points from middle to middle, a quick stroke has no corners.
    for (var i = 1; i < at.length - 1; i++) {
      final middle = (at[i] + at[i + 1]) / 2;
      path.quadraticBezierTo(at[i].dx, at[i].dy, middle.dx, middle.dy);
    }
    path.lineTo(at.last.dx, at.last.dy);
    canvas.drawPath(
      path,
      paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }
}

/// What the owner draws for one chat, with the steps back and forward.
class Drawing extends ChangeNotifier {
  Drawing([this._changed]);

  /// It isn't as it was kept any more.
  final VoidCallback? _changed;

  /// Lines stay so far from the paper's ends that none is cut.
  static final edge = Pen.black.width / 2;

  /// The height it needs, in parts of the paper's width.
  double get height => _height;
  double _height = edge;

  // A null cleared the paper.
  final _steps = <Line?>[], _undone = <Line?>[];

  /// Another one for other [lines].
  int get version => _version;
  int _version = 0;

  Iterable<Line> get lines =>
      _steps.skip(_steps.lastIndexOf(null) + 1).whereType<Line>();

  /// Nothing to see: there may be lines of the eraser.
  bool get isEmpty => lines.every((line) => line.pen == Pen.eraser);
  bool get canGoBack => _steps.isNotEmpty;
  bool get canGoForward => _undone.isNotEmpty;

  void add(Line line) => _step(line);
  void clear() => _step(null);

  void _step(Line? step) {
    _steps.add(step);
    _undone.clear();
    _change();
  }

  void goBack() {
    _undone.add(_steps.removeLast());
    _change();
  }

  void goForward() {
    _steps.add(_undone.removeLast());
    _change();
  }

  /// Starts over, with nothing to go back to.
  void reset() {
    if (_steps.isEmpty && _undone.isEmpty) return;
    _steps.clear();
    _undone.clear();
    _change();
  }

  void _change() {
    _changed?.call();
    _show();
  }

  void _show() {
    _version++;
    _height = edge;
    for (final line in lines) {
      if (line.pen == Pen.eraser) continue;
      for (final point in line.points) {
        _height = math.max(_height, point.dy + edge);
      }
    }
    notifyListeners();
  }

  void paint(Canvas canvas, double paperWidth) {
    for (final line in lines) {
      line.paint(canvas, paperWidth);
    }
  }

  /// A PNG of the paper, as high as [paper] or as the lowest line needs.
  Future<Uint8List> picture(Size paper) async {
    final height = math.max(paper.height / paper.width, this.height);
    final width = math.min(1200.0, 4000 / height);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)
      ..drawColor(const Color(0xFFFFFFFF), BlendMode.src);
    paint(canvas, width);
    final picture = recorder.endRecording();
    final image = await picture.toImage(
      width.round(),
      (width * height).round(),
    );
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    picture.dispose();
    image.dispose();
    return bytes!.buffer.asUint8List();
  }

  // Finer than a phone shows, and short.
  static const _parts = 10000;

  List<Object> toSave() => [
    for (final line in lines)
      [
        line.pen.name,
        for (final point in line.points) ...[
          (point.dx * _parts).round(),
          (point.dy * _parts).round(),
        ],
      ],
  ];

  /// Puts what was kept under what was drawn since.
  void addSaved(Object? saved) {
    if (saved is! List) return;
    final pens = Pen.values.asNameMap();
    _steps.insertAll(0, [
      for (final row in saved)
        if (row case [final String pen, ...final List rest])
          if ((pens[pen], rest.whereType<int>().toList())
              case (final pen?, final at) when at.length > 1)
            Line(pen, [
              for (var i = 0; i + 1 < at.length; i += 2)
                Offset(at[i] / _parts, at[i + 1] / _parts),
            ]),
    ]);
    _show();
  }
}
