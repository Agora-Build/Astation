import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import 'canvas.dart';

// The app's font has a thin cross of its own for this emoji.
const _cross = '❌';

TextPainter _text(
  String words,
  double size, {
  Color color = const Color(0xFF000000),
  TextAlign align = TextAlign.center,
  double width = double.infinity,
}) => TextPainter(
  text: TextSpan(
    style: TextStyle(fontSize: size, height: 28 / 22, color: color),
    children: [
      for (final (index, part) in words.split(_cross).indexed) ...[
        if (index > 0) const TextSpan(text: _cross),
        TextSpan(
          text: part,
          style: const TextStyle(fontFamily: 'PlexSans'),
        ),
      ],
    ],
  ),
  textAlign: align,
  textDirection: TextDirection.ltr,
  // A line with an emoji is as high as the others.
  strutStyle: StrutStyle(
    fontFamily: 'PlexSans',
    fontSize: size,
    height: 28 / 22,
    forceStrutHeight: true,
  ),
)..layout(maxWidth: width);

final _widths = <String, double>{};

double textWidth(String line, double size) {
  if (_widths.length > 500) _widths.clear();
  final width = _widths[line] ??= () {
    final painter = _text(line, 100);
    final width = painter.width;
    painter.dispose();
    return width;
  }();
  return width * size / 100;
}

/// Where the words of a thing stand. On their own [ground] they hide the line
/// under them.
typedef PlacedWords = ({Rect place, double width, bool ground});

/// The things no finger changes, as one picture, so that with hundreds of them
/// only the one under the finger is drawn anew.
class FinishedThings {
  FinishedThings(this._canvas);
  final ChatCanvas _canvas;
  ui.Image? _picture;
  Object? _of;

  /// Null of an empty canvas. [part] of the paper is as wide as [size].
  ui.Image? picture(Size size, double pixels, {Rect? part}) {
    final of = (_canvas.version, size, pixels, part);
    if (of == _of) return _picture;
    drop();
    _of = of;
    if (_canvas.isEmpty) return null;
    final wide = part?.width ?? 1000, start = part?.topLeft ?? Offset.zero;
    final recorder = ui.PictureRecorder();
    final on = ui.Canvas(recorder)
      ..scale(size.width * pixels / wide)
      ..translate(-start.dx, -start.dy);
    _canvas.paint(on, 1000, _canvas.shown.where(_canvas.isDone));
    final things = recorder.endRecording();
    _picture = things.toImageSync(
      (size.width * pixels).ceil(),
      (size.height * pixels).ceil(),
    );
    things.dispose();
    return _picture;
  }

  void paint(ui.Canvas on, Size size, double pixels, {Rect? part}) {
    final picture = this.picture(size, pixels, part: part);
    if (picture == null) return;
    on
      ..save()
      ..scale(1 / pixels)
      ..drawImage(picture, Offset.zero, Paint())
      ..restore();
  }

  void drop() {
    _picture?.dispose();
    _picture = null;
    _of = null;
  }
}

extension CanvasPainting on ChatCanvas {
  /// The part of the paper that has something on it, 5 : 3 as a card shows it.
  Rect get used {
    Rect? all;
    for (final thing in things) {
      var place = rect(thing).inflate(stroke(thing) / 2);
      if (placedWords(thing) case final words?) {
        place = place.expandToInclude(words.place);
      }
      all = all?.expandToInclude(place) ?? place;
    }
    final Rect(:center, :width, :height) =
        (all ?? Rect.fromLTWH(0, 0, 1000, this.height)).inflate(30 * k);
    final wide = all == null
        ? 1000.0
        : math.max(555.0, math.max(width, height * 5 / 3));
    return Rect.fromCenter(center: center, width: wide, height: wide * 3 / 5);
  }

  /// Paints [things], or all of them, on a paper that is [width] wide.
  void paint(ui.Canvas on, double width, [Iterable<Thing>? things]) {
    on
      ..save()
      ..scale(width / 1000);
    for (final thing in things ?? shown) {
      _paint(on, thing);
    }
    on.restore();
  }

  void _paint(ui.Canvas on, Thing thing) {
    final path = ui.Path();
    switch (thing.kind) {
      case ThingKind.words:
        break;
      case ThingKind.box:
        path.addRRect(
          RRect.fromRectAndRadius(thing.place, Radius.circular(6 * k)),
        );
      case ThingKind.circle:
        path.addOval(thing.place);
      case ThingKind.line:
        final points = thing.points;
        if (points.length == 1) {
          return on.drawCircle(
            points.single,
            stroke(thing) / 2,
            Paint()..color = thing.color.color,
          );
        }
        path.moveTo(points.first.dx, points.first.dy);
        for (final (:bend, :to) in smooth(points)) {
          bend == null
              ? path.lineTo(to.dx, to.dy)
              : path.quadraticBezierTo(bend.dx, bend.dy, to.dx, to.dy);
        }
      case ThingKind.arrow:
        final route = this.route(thing);
        for (final line in route.lines) {
          path.addPolygon(line, false);
        }
        final heads = ui.Path();
        for (final from in route.heads) {
          heads.addPolygon(head(from, thing.wide), false);
        }
        on.drawPath(heads, _pen(thing));
    }
    if (thing.kind != ThingKind.words) _drawLine(on, thing, path);
    final placed = placedWords(thing);
    if (placed == null) return;
    final place = placed.place;
    if (placed.ground) {
      on.drawRect(
        Rect.fromLTRB(
          place.left - 4 * k,
          place.top,
          place.right + 4 * k,
          place.bottom,
        ),
        Paint()..color = const Color(0xFFFFFFFF),
      );
    }
    _text(
        thing.words,
        thing.size ?? text,
        color: thing.color.color,
        align: thing.kind == ThingKind.words
            ? TextAlign.left
            : TextAlign.center,
        width: placed.width,
      )
      ..paint(on, place.topLeft)
      ..dispose();
  }

  Paint _pen(Thing thing) => Paint()
    ..color = thing.color.color
    ..style = PaintingStyle.stroke
    ..strokeWidth = stroke(thing)
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  void _drawLine(ui.Canvas on, Thing thing, ui.Path path) {
    final pen = _pen(thing), thick = thing.wide == LineWidth.thick;
    if (thing.dash == LineStyle.solid) return on.drawPath(path, pen);
    for (final part in path.computeMetrics()) {
      // With its round ends a thick line needs larger gaps.
      if (thing.dash == LineStyle.dotted) {
        final gap = (thick ? 16 : 10) * k;
        on.drawPoints(ui.PointMode.points, [
          for (var at = 0.0; at <= part.length; at += gap)
            ?part.getTangentForOffset(at)?.position,
        ], pen);
      } else {
        final (dash, gap) = thick ? (18 * k, 17 * k) : (15 * k, 11 * k);
        for (var at = 0.0; at < part.length; at += dash + gap) {
          on.drawPath(part.extractPath(at, at + dash), pen);
        }
      }
    }
  }

  /// Null of a thing without words.
  PlacedWords? placedWords(Thing thing) {
    if (thing.words.isEmpty) return null;
    if (thing.kind == ThingKind.words) {
      return (place: rect(thing), width: double.infinity, ground: false);
    }
    if (thing.kind == ThingKind.arrow) return _arrowWords(thing);
    final place = thing.place;
    final width = math.max(
      text,
      thing.kind == ThingKind.box ? place.width - 12 * k : place.width * .75,
    );
    final painter = _text(thing.words, text, width: width);
    final size = painter.size;
    painter.dispose();
    return (
      place: Rect.fromCenter(
        center: place.center,
        width: size.width,
        height: size.height,
      ),
      width: size.width,
      ground: false,
    );
  }

  /// On the arrow when there is room, else beside it.
  PlacedWords _arrowWords(Thing arrow) {
    final (:lines, heads: _, :middle) = route(arrow);
    final size = wordsSize(arrow), line = lines.first, form = arrow.form;
    // An elbow's words stand at its middle piece.
    final way = form == ArrowForm.elbow
        ? line[2] - line[1]
        : line.last - line.first;
    final flat = form == ArrowForm.circular || way.dx.abs() > way.dy.abs();
    final twoWay = form == ArrowForm.twoWay;
    final on =
        !twoWay &&
        (form == ArrowForm.circular ||
            way.distance > (flat ? size.width + 60 * k : 90 * k));
    final by = on
        ? Offset.zero
        : flat
        ? Offset(0, -(twoWay ? 16 : 6) * k - size.height / 2)
        : Offset((twoWay ? 20 : 14) * k + size.width / 2, 0);
    return (
      place: Rect.fromCenter(
        center: middle + by,
        width: size.width,
        height: size.height,
      ),
      width: size.width,
      ground: on,
    );
  }

  /// [words] on as many lines as they need on the paper.
  String wrapped(String words, double size) {
    final painter = _text(words, size, align: TextAlign.left, width: 1000);
    final lines = <String>[];
    for (var at = 0; at <= words.length;) {
      final end = math.max(
        at,
        painter.getLineBoundary(TextPosition(offset: at)).end,
      );
      lines.add(words.substring(at, end).trimRight());
      // A line that was too long goes on without a break of its own.
      at = end < words.length && words[end] != '\n' && end > at ? end : end + 1;
    }
    painter.dispose();
    return lines.join('\n');
  }

  /// The list of its things, for the agent.
  Uint8List get file => utf8.encode(jsonEncode(list()));

  /// A PNG of the white paper, [wide] pixels or less.
  Future<Uint8List> picture([double wide = 1200]) async {
    final high = math.max(height, lowest) / 1000;
    final width = math.min(wide, 4000 / high);
    final recorder = ui.PictureRecorder();
    final on = ui.Canvas(recorder)
      ..drawColor(const Color(0xFFFFFFFF), BlendMode.src);
    paint(on, width, things);
    final drawing = recorder.endRecording();
    final image = await drawing.toImage(width.round(), (width * high).round());
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    drawing.dispose();
    image.dispose();
    return bytes!.buffer.asUint8List();
  }
}
