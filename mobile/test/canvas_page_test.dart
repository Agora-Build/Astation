import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/canvas.dart';
import 'package:astation_mobile/src/canvas_blocks.dart';
import 'package:astation_mobile/src/canvas_card.dart';
import 'package:astation_mobile/src/canvas_painting.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/chat_files.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/earlier.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart' hide Ink;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

const _codex = PreviewGateway.codex;
const _white = Color(0xFFFFFFFF);

class _Phone extends PreviewGateway {
  _Phone([this.folder]) : super(signedIn: true);

  /// Where the canvases are kept.
  final Directory? folder;

  @override
  Future<String?> earlierFolder() async => folder?.path;
}

/// The pixels of a picture.
class _Seen {
  _Seen(this.width, this.height, this._bytes);
  final int width, height;
  final ByteData _bytes;

  static Future<_Seen> of(ui.Image image) async =>
      _Seen(image.width, image.height, (await image.toByteData())!);

  static Future<_Seen> png(Uint8List bytes) async =>
      of((await (await ui.instantiateImageCodec(bytes)).getNextFrame()).image);

  /// At a point of the paper, in parts of its width.
  Color at(double x, double y) {
    final start = ((y * width).floor() * width + (x * width).floor()) * 4;
    return Color(_bytes.getUint32(start) >> 8 | 0xFF000000);
  }

  int alpha(double x, double y) => _bytes.getUint8(
    ((y * width).floor() * width + (x * width).floor()) * 4 + 3,
  );
}

void main() {
  final composer = find.byKey(const ValueKey('message-composer'));
  final clip = find.byTooltip('Add photos or files');
  final paper = find.byKey(const ValueKey('paper'));
  final hint = find.text('Draw here');
  final sendToCodex = find.widgetWithText(FilledButton, 'Send to Codex');
  final words = find.widgetWithText(TextField, 'What should Codex do?');
  final typing = find.widgetWithText(TextField, 'Words on the canvas');

  void size(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Future<_Phone> open(WidgetTester tester, [_Phone? phone]) async {
    size(tester, const Size(390, 844));
    final gateway = phone ?? _Phone();
    await tester.pumpWidget(AstationApp(key: UniqueKey(), gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> close(WidgetTester tester, _Phone gateway) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  WorkspaceController controller(WidgetTester tester) => tester
      .widget<ConversationPane>(
        find.byType(ConversationPane, skipOffstage: false),
      )
      .controller;
  ChatCanvas canvas(WidgetTester tester) =>
      controller(tester).earlier.canvas(_codex);
  List<Ink> inks(WidgetTester tester) => [
    for (final thing in canvas(tester).things) thing.color,
  ];
  List<String> ids(WidgetTester tester) => [
    for (final thing in canvas(tester).things) thing.id,
  ];
  Thing thing(WidgetTester tester, String id) => canvas(tester).get(id)!;

  /// A line through [at], in parts of the paper's width.
  Future<void> draw(
    WidgetTester tester,
    List<Offset> at, {
    int pointer = 7,
  }) async {
    final box = tester.getRect(paper);
    Offset on(Offset point) => box.topLeft + point * box.width;
    final finger = await tester.startGesture(on(at.first), pointer: pointer);
    for (final point in at.skip(1)) {
      await finger.moveTo(on(point));
    }
    await finger.up();
    await tester.pumpAndSettle();
  }

  /// The same in the canvas's units.
  Future<void> drag(WidgetTester tester, List<Offset> at) =>
      draw(tester, [for (final point in at) point / 1000]);

  /// One press, which is not the first half of a double tap.
  Future<void> press(WidgetTester tester, Offset at) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 430)),
    );
    await drag(tester, [at]);
  }

  Future<void> twice(WidgetTester tester, Offset at) async {
    await press(tester, at);
    await drag(tester, [at]);
  }

  const across = [Offset(.2, .3), Offset(.5, .3), Offset(.8, .3)];
  const lower = [Offset(.2, .6), Offset(.5, .6), Offset(.8, .6)];

  Future<void> tap(WidgetTester tester, String name) async {
    await tester.tap(find.byTooltip(name));
    await tester.pumpAndSettle();
  }

  bool on(WidgetTester tester, String name) =>
      tester
          .widget<IconButton>(
            find.ancestor(
              of: find.byTooltip(name),
              matching: find.byType(IconButton),
            ),
          )
          .onPressed !=
      null;
  bool canSend(WidgetTester tester) =>
      tester.widget<FilledButton>(sendToCodex).onPressed != null;

  /// Files and pictures need the time of the real world.
  Future<void> work(WidgetTester tester, [bool Function()? until]) async {
    for (var i = 0; i < 400; i++) {
      if (until?.call() ?? i == 40) break;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    // Long enough for a page to come or go, and a note stays longer.
    await tester.pump(const Duration(milliseconds: 600));
  }

  Future<void> board(WidgetTester tester) async {
    await tester.tap(clip);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Canvas'));
    await tester.pumpAndSettle();
    // It opens once what was kept is read, which needs real time.
    if (paper.evaluate().isEmpty) {
      await work(tester, () => paper.evaluate().isNotEmpty);
    }
  }

  Future<void> send(WidgetTester tester) async {
    await tester.tap(sendToCodex);
    await tester.pump();
    await work(tester, () => paper.evaluate().isEmpty || canSend(tester));
  }

  /// What the paper shows.
  Future<_Seen> look(WidgetTester tester) async {
    final things = tester.renderObject<RenderRepaintBoundary>(
      find.descendant(of: paper, matching: find.byType(RepaintBoundary)).last,
    );
    return (await tester.runAsync(
      () async => _Seen.of(await things.toImage()),
    ))!;
  }

  testWidgets('stands last under the paperclip', (tester) async {
    final gateway = await open(tester);
    await tester.tap(clip);
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('Canvas')).dy,
      greaterThan(tester.getTopLeft(find.text('Files')).dy),
    );
    await tester.tap(find.text('Canvas'));
    await tester.pumpAndSettle();
    expect(hint, findsOneWidget);
    // The phone's own windows have nothing to do with it.
    expect(gateway.pickedFrom, isEmpty);
    await tap(tester, 'Close');
    expect(hint, findsNothing);
    expect(composer, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('its buttons have names, and the pen in use is selected', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final gateway = await open(tester);
    await board(tester);
    await tap(tester, 'Red pen');
    for (final name in [
      'Close',
      'One step back',
      'One step forward',
      'Select',
      'Black pen',
      'Red pen',
      'Blue pen',
      'Green pen',
      'Line',
      'Eraser',
      'Clear',
      'Rectangle',
      'Circle',
      'Arrow',
      'Text',
      'Emoji',
    ]) {
      final button = tester.getSemantics(find.byTooltip(name));
      expect(button.tooltip, name);
      expect(button.flagsCollection.isButton, isTrue, reason: name);
      expect(
        button.flagsCollection.isSelected == ui.Tristate.isTrue,
        name == 'Red pen',
        reason: name,
      );
    }
    expect(find.bySemanticsLabel(RegExp('^Drawing')), findsOneWidget);
    await close(tester, gateway);
    semantics.dispose();
  });

  testWidgets('one finger draws, a second one does nothing', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    final box = tester.getRect(paper);
    final one = await tester.startGesture(box.center, pointer: 1);
    await tester.pump();
    expect(hint, findsNothing);
    final two = await tester.startGesture(
      box.topLeft + const Offset(20, 20),
      pointer: 2,
    );
    await one.moveBy(const Offset(40, 0));
    await two.moveBy(const Offset(0, 60));
    await one.moveBy(const Offset(40, 0));
    // The first one is what draws, also once it is gone.
    await one.up();
    await two.moveBy(const Offset(0, 60));
    await two.up();
    await tester.pumpAndSettle();
    final line = canvas(tester).things.single;
    // Straight, so its ends say it all.
    expect(line.points, hasLength(2));
    final y = box.height / 2 / box.width;
    expect(line.points.every((at) => (at.dy / 1000 - y).abs() < .001), isTrue);

    final seen = await look(tester);
    expect(seen.at(.5, y), Ink.black.color);
    expect(seen.alpha(20 / box.width, 40 / box.width), 0);
    await close(tester, gateway);
  });

  testWidgets('a tap makes a dot, in the pen’s colour', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    for (final (index, (name, pen)) in const [
      ('Red pen', Ink.red),
      ('Blue pen', Ink.blue),
      ('Green pen', Ink.green),
      ('Black pen', Ink.black),
    ].indexed) {
      await tap(tester, name);
      final x = .2 + index * .2;
      await draw(tester, [Offset(x, .5)]);
      final seen = await look(tester);
      expect(seen.at(x, .5), pen.color, reason: name);
      expect(seen.alpha(x + .01, .5), 0, reason: name);
    }
    expect(canvas(tester).things, hasLength(4));
    await close(tester, gateway);
  });

  testWidgets('goes back and forward, over Clear too', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    for (final name in ['One step back', 'One step forward', 'Clear']) {
      expect(on(tester, name), isFalse, reason: name);
    }
    await draw(tester, across);
    await tap(tester, 'Red pen');
    await draw(tester, lower);
    await tap(tester, 'One step back');
    expect(inks(tester), [Ink.black]);
    await tap(tester, 'One step forward');
    expect(inks(tester), [Ink.black, Ink.red]);
    expect(on(tester, 'One step forward'), isFalse);

    await tap(tester, 'Clear');
    expect(hint, findsOneWidget);
    expect(canSend(tester), isFalse);
    expect(on(tester, 'Clear'), isFalse);
    expect((await look(tester)).alpha(.5, .3), 0);
    await tap(tester, 'One step back');
    expect(inks(tester), [Ink.black, Ink.red]);
    expect((await look(tester)).at(.5, .3), Ink.black.color);
    await tap(tester, 'One step forward');
    expect(inks(tester), isEmpty);

    // A new line is what comes next, so there is nothing to go forward to.
    await tap(tester, 'One step back');
    await tap(tester, 'One step back');
    await draw(tester, lower);
    expect(on(tester, 'One step forward'), isFalse);
    expect(inks(tester), [Ink.black, Ink.red]);
    await close(tester, gateway);
  });

  testWidgets('the eraser takes away whole things, a stroke at a time', (
    tester,
  ) async {
    final gateway = await open(tester);
    await board(tester);
    final it = canvas(tester)
      ..put(
        const Thing(
          '1',
          ThingKind.box,
          place: Rect.fromLTWH(100, 300, 200, 90),
        ),
      )
      ..put(
        const Thing(
          '2',
          ThingKind.circle,
          place: Rect.fromLTWH(600, 300, 200, 90),
        ),
      )
      ..put(const Thing('3', ThingKind.arrow, from: '1', to: '2'));
    it.take(
      '{"do":"add","kind":"words","id":"c1","x":100,"y":600,"words":"Hi"}',
    );
    await tap(tester, 'Eraser');
    // A quick stroke has few points. It touches what is between them too.
    final box = tester.getRect(paper);
    final finger = await tester.startGesture(
      box.topLeft + Offset(.2 * box.width, .2 * box.width),
      pointer: 7,
    );
    await finger.moveTo(box.topLeft + Offset(.2 * box.width, .8 * box.width));
    await tester.pump();
    // Gone at once, under the finger.
    expect((await look(tester)).alpha(.102, .35), 0);
    await finger.up();
    await tester.pumpAndSettle();
    expect(ids(tester), ['2', '3']);
    // The arrow stays where it was.
    expect(thing(tester, '3').from, const Offset(200, 345));
    await tap(tester, 'One step back');
    expect(ids(tester), ['1', '2', '3', 'c1']);
    expect(thing(tester, '3').from, '1');

    // Beside everything it does nothing.
    final steps = it.version;
    await drag(tester, const [Offset(500, 900), Offset(600, 900)]);
    expect(ids(tester), hasLength(4));
    expect(on(tester, 'One step forward'), isTrue);
    expect(it.version, greaterThanOrEqualTo(steps));
    await close(tester, gateway);
  });

  testWidgets('a stroke inside a box doesn’t erase it', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    canvas(tester).put(
      const Thing('1', ThingKind.box, place: Rect.fromLTWH(100, 200, 700, 600)),
    );
    await tap(tester, 'Eraser');
    await drag(tester, const [Offset(300, 400), Offset(600, 600)]);
    expect(ids(tester), ['1']);
    await drag(tester, const [Offset(600, 600), Offset(950, 600)]);
    expect(ids(tester), isEmpty);
    await close(tester, gateway);
  });

  testWidgets('all of a thing’s choices fit on a phone', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    for (final (wide, all) in const [(402.0, true), (320.0, false)]) {
      size(tester, Size(wide, 844));
      await tester.pumpAndSettle();
      for (final (kind, choices) in const [
        ('Rectangle', ['Words', 'Thin', 'Thick', 'Solid Line', 'Dotted Line']),
        ('Arrow', ['Words', 'Arrow', 'Circular Arrow', 'Thin', 'Dotted Line']),
      ]) {
        await tap(tester, kind);
        final bin = tester.getRect(find.byTooltip('Delete').hitTestable());
        expect(bin.right, lessThanOrEqualTo(wide));
        for (final choice in choices) {
          final at = tester.getRect(find.byTooltip(choice));
          expect(at.left, greaterThanOrEqualTo(0));
          if (all) expect(at.right, lessThanOrEqualTo(bin.left));
        }
        await tap(tester, 'Delete');
      }
    }
    await close(tester, gateway);
  });

  testWidgets('shapes come by a press, one beside the other', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    await tap(tester, 'Red pen');
    await tap(tester, 'Line');
    await tester.tap(find.text('Thick'));
    await tester.tap(find.text('Dashed'));
    await tester.pumpAndSettle();
    final k = canvas(tester).k;
    await tap(tester, 'Rectangle');
    final box = thing(tester, '1');
    expect(
      (box.color, box.wide, box.dash),
      (Ink.red, LineWidth.thick, LineStyle.dashed),
    );
    expect(box.place.width, moreOrLessEquals(180 * k, epsilon: 1));
    expect(box.place.height, moreOrLessEquals(100 * k, epsilon: 1));
    expect(box.place.contains(Offset(500, canvas(tester).height / 2)), isTrue);
    // It is selected, so its choices stand in place of the shapes.
    expect(find.byTooltip('Delete'), findsOneWidget);
    expect(find.byTooltip('Circle'), findsNothing);

    for (final (name, kind) in const [
      ('Circle', ThingKind.circle),
      ('Arrow', ThingKind.arrow),
    ]) {
      await press(tester, const Offset(980, 20));
      await tap(tester, name);
      expect(canvas(tester).things.last.kind, kind);
      expect(canvas(tester).things.last.color, Ink.red);
    }
    expect(
      thing(tester, '2').place.center.dy,
      greaterThan(box.place.center.dy),
    );
    final (from, to) = canvas(tester).ends(thing(tester, '3'));
    expect(to.dx - from.dx, moreOrLessEquals(180 * k, epsilon: 1));
    await close(tester, gateway);
  });

  testWidgets('or are dragged onto the paper', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    final box = tester.getRect(paper);
    Future<void> carry(Finder tool, Offset to) async {
      final finger = await tester.startGesture(
        tester.getCenter(tool),
        pointer: 7,
      );
      await finger.moveBy(const Offset(0, -10));
      await finger.moveTo(box.center);
      await tester.pump();
      await finger.moveTo(to);
      await finger.up();
      await tester.pumpAndSettle();
    }

    Offset on(double x, double y) =>
        box.topLeft + Offset(x, y) * (box.width / 1000);
    await carry(find.byTooltip('Rectangle'), on(300, 300));
    expect(
      (thing(tester, '1').place.center - const Offset(300, 300)).distance,
      lessThan(2),
    );
    expect(find.byTooltip('Delete'), findsOneWidget);
    await tap(tester, 'One step back');
    expect(canvas(tester).isEmpty, isTrue);

    // Beside the paper there is nothing, and on its edge all of it shows.
    await carry(find.byTooltip('Circle'), Offset(200, box.top - 20));
    expect(canvas(tester).isEmpty, isTrue);
    await carry(find.byTooltip('Circle'), on(5, 5));
    expect(canvas(tester).things.single.place.left, greaterThan(0));
    expect(canvas(tester).things.single.place.top, greaterThan(0));

    await press(tester, const Offset(500, 900));
    await tap(tester, 'Emoji');
    await carry(find.text('🚀'), on(500, 500));
    final emoji = canvas(tester).things.last;
    expect((emoji.kind, emoji.words), (ThingKind.words, '🚀'));
    expect(emoji.size, moreOrLessEquals(72 * canvas(tester).k, epsilon: 1));
    expect(find.text('🚀'), findsNothing);

    // Text is typed where it lands.
    await press(tester, const Offset(500, 1400));
    await carry(find.byTooltip('Text'), on(500, 1000));
    await tester.enterText(typing, 'Here');
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    final words = canvas(tester).things.last;
    expect(words.words, 'Here');
    expect(words.place.top, greaterThan(900));
    await close(tester, gateway);
  });

  testWidgets('an emoji comes by a press too', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    await tap(tester, 'Emoji');
    await tester.tap(find.text('✅'));
    await tester.pumpAndSettle();
    expect(canvas(tester).things.single.words, '✅');
    expect(find.text('✅'), findsNothing);
    expect(find.byTooltip('Change Words'), findsOneWidget);
    expect(find.byTooltip('Thick'), findsNothing);
    await close(tester, gateway);
  });

  group('Select', () {
    const box = Thing(
      '1',
      ThingKind.box,
      place: Rect.fromLTWH(100, 300, 300, 200),
    );

    testWidgets('moves what the finger is on', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      canvas(tester).put(box);
      await tap(tester, 'Select');
      final shows = tester.getRect(paper);
      final finger = await tester.startGesture(
        shows.topLeft + const Offset(.25, .4) * shows.width,
        pointer: 7,
      );
      await finger.moveBy(const Offset(1, 0));
      expect(canvas(tester).held, isNull);
      await finger.moveBy(Offset(.2 * shows.width - 1, .1 * shows.width));
      await tester.pump();
      // It is under the finger at once.
      expect((await look(tester)).at(.301, .5), Ink.black.color);
      await finger.up();
      await tester.pumpAndSettle();
      expect(
        thing(tester, '1').place,
        rectMoreOrLessEquals(
          const Rect.fromLTWH(300, 400, 300, 200),
          epsilon: .2,
        ),
      );
      // All of it stays on the paper.
      await drag(tester, const [Offset(450, 500), Offset(990, -500)]);
      final place = thing(tester, '1').place;
      expect(place.right, lessThanOrEqualTo(1000));
      expect(place.top, greaterThanOrEqualTo(0));

      await tap(tester, 'One step back');
      await tap(tester, 'One step back');
      expect(thing(tester, '1').place, box.place);
      expect(on(tester, 'One step back'), isTrue);

      // A press on empty paper selects nothing.
      expect(find.byTooltip('Delete'), findsOneWidget);
      await press(tester, const Offset(800, 900));
      expect(find.byTooltip('Delete'), findsNothing);
      expect(find.byTooltip('Rectangle'), findsOneWidget);
      await press(tester, const Offset(250, 400));
      await tester.tap(find.byTooltip('Delete'));
      await tester.pumpAndSettle();
      expect(canvas(tester).isEmpty, isTrue);
      expect(find.byTooltip('Rectangle'), findsOneWidget);
      await close(tester, gateway);
    });

    testWidgets('resizes by the corners', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      final it = canvas(tester);
      await tap(tester, 'Select');
      for (final (one, corner) in const [
        (box, Offset(400, 500)),
        (
          Thing(
            '2',
            ThingKind.circle,
            place: Rect.fromLTWH(100, 300, 300, 200),
          ),
          Offset(400, 500),
        ),
        (
          Thing(
            '3',
            ThingKind.line,
            points: [Offset(100, 300), Offset(400, 500)],
          ),
          Offset(400, 500),
        ),
      ]) {
        it.put(one);
        await tester.pumpAndSettle();
        await press(tester, const Offset(250, 400));
        // A finger is less exact than the corner is small.
        final near = corner + const Offset(35, 30);
        await drag(tester, [near, near + const Offset(200, 100)]);
        final now = it.rect(it.get(one.id)!);
        expect(now.topLeft, it.rect(one).topLeft, reason: one.kind.name);
        expect(
          now.bottomRight,
          offsetMoreOrLessEquals(const Offset(600, 600), epsilon: .3),
          reason: one.kind.name,
        );
        await tap(tester, 'One step back');
        expect(it.rect(it.get(one.id)!), it.rect(one));
        it.erase(one.id);
      }

      // Words and emoji get larger as a whole.
      it.put(
        const Thing(
          '4',
          ThingKind.words,
          place: Rect.fromLTWH(100, 300, 0, 0),
          words: 'Slow here',
        ),
      );
      await tester.pumpAndSettle();
      final before = it.rect(it.get('4')!);
      await press(tester, before.center);
      await drag(tester, [
        before.bottomRight,
        before.bottomRight + Offset(before.width, 0),
      ]);
      expect(it.get('4')!.size, moreOrLessEquals(80, epsilon: .5));
      expect(it.get('4')!.place.topLeft, const Offset(100, 300));
      await close(tester, gateway);
    });

    testWidgets('and still moves a small thing', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      final it = canvas(tester)
        ..put(
          const Thing(
            '1',
            ThingKind.box,
            place: Rect.fromLTWH(480, 480, 50, 50),
          ),
        );
      await tap(tester, 'Select');
      await press(tester, const Offset(505, 505));
      await drag(tester, const [Offset(507, 503), Offset(607, 503)]);
      expect(it.get('1')!.place.width, 50);
      expect(it.get('1')!.place.left, moreOrLessEquals(580, epsilon: .3));
      await close(tester, gateway);
    });

    testWidgets('ties an arrow’s end, which then follows', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      final it = canvas(tester)
        ..put(box)
        ..put(
          const Thing(
            '2',
            ThingKind.arrow,
            from: Offset(700, 1200),
            to: Offset(700, 900),
          ),
        );
      await tap(tester, 'Select');
      await press(tester, const Offset(700, 1050));
      await drag(tester, const [
        Offset(700, 880),
        Offset(500, 600),
        Offset(250, 380),
      ]);
      expect(it.get('2')!.to, '1');
      expect(it.get('2')!.from, const Offset(700, 1200));

      // Its other end can’t be tied to the same box.
      await drag(tester, const [Offset(700, 1220), Offset(250, 440)]);
      expect(it.get('2')!.from, isA<Offset>());
      await tap(tester, 'One step back');

      final end = it.ends(it.get('2')!).$2;
      await press(tester, const Offset(250, 340));
      await drag(tester, const [Offset(250, 400), Offset(650, 400)]);
      expect(it.get('2')!.to, '1');
      expect(it.ends(it.get('2')!).$2, isNot(end));

      // Moved itself, it is tied no more.
      final (from, to) = it.ends(it.get('2')!);
      final middle = (from + to) / 2;
      await press(tester, middle);
      await drag(tester, [middle, middle + const Offset(0, 60)]);
      expect(it.get('2')!.to, isA<Offset>());
      await tap(tester, 'One step back');
      expect(it.get('2')!.to, '1');
      await close(tester, gateway);
    });

    testWidgets('changes the colour, the width and the style', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      final it = canvas(tester);
      bool marked(String name) =>
          tester
              .widget<IconButton>(
                find.ancestor(
                  of: find.byTooltip(name),
                  matching: find.byType(IconButton),
                ),
              )
              .isSelected ??
          false;
      await tap(tester, 'Select');
      for (final one in const [
        box,
        Thing('2', ThingKind.circle, place: Rect.fromLTWH(100, 300, 300, 200)),
        Thing(
          '3',
          ThingKind.line,
          points: [Offset(100, 300), Offset(400, 500)],
        ),
        Thing(
          '4',
          ThingKind.arrow,
          from: Offset(100, 300),
          to: Offset(400, 500),
        ),
        Thing(
          '5',
          ThingKind.words,
          place: Rect.fromLTWH(200, 380, 0, 0),
          words: 'Slow here',
        ),
      ]) {
        final why = one.kind.name;
        it.put(one);
        await tester.pumpAndSettle();
        await press(tester, const Offset(250, 400));
        expect(marked('Black pen'), isTrue, reason: why);
        await tap(tester, 'Blue pen');
        expect(marked('Select'), isTrue, reason: why);
        expect(marked('Blue pen'), isTrue, reason: why);
        expect(marked('Black pen'), isFalse, reason: why);
        if (one.kind == ThingKind.words) {
          expect(find.byTooltip('Thick'), findsNothing);
        } else {
          expect(marked('Medium'), isTrue, reason: why);
          for (final name in ['Thick', 'Dotted Line']) {
            await tester.ensureVisible(find.byTooltip(name));
            await tap(tester, name);
            expect(marked(name), isTrue, reason: why);
          }
        }
        final now = it.get(one.id)!;
        expect(now.color, Ink.blue, reason: why);
        if (one.kind != ThingKind.words) {
          expect((now.wide, now.dash), (LineWidth.thick, LineStyle.dotted));
        }
        await tap(tester, 'One step back');
        it.erase(one.id);
      }

      // The last choice is the next thing's too.
      await tap(tester, 'Blue pen');
      await drag(tester, const [Offset(100, 800), Offset(300, 800)]);
      final line = it.things.single;
      expect(
        (line.color, line.wide, line.dash),
        (Ink.blue, LineWidth.thick, LineStyle.dotted),
      );
      await close(tester, gateway);
    });

    testWidgets('gives an arrow its five looks', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      final it = canvas(tester);
      await tap(tester, 'Arrow');
      for (final (name, form) in const [
        ('Elbow Arrow', ArrowForm.elbow),
        ('Double-headed Arrow', ArrowForm.doubleHeaded),
        ('Two-way Arrows', ArrowForm.twoWay),
        ('Circular Arrow', ArrowForm.circular),
        ('Arrow', ArrowForm.straight),
      ]) {
        await tap(tester, name);
        expect(it.things.single.form, form);
      }
      await close(tester, gateway);
    });
  });

  group('Text', () {
    testWidgets('is typed where the paper is pressed', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      await tap(tester, 'Green pen');
      await tap(tester, 'Text');
      await press(tester, const Offset(300, 1500));
      expect(tester.testTextInput.isVisible, isTrue);
      tester.view.viewInsets = const FakeViewPadding(bottom: 336);
      await tester.enterText(typing, 'Only encrypted\nmessages');
      await tester.pumpAndSettle();
      // The paper shows it as it is typed, over the keyboard.
      final it = canvas(tester), shows = tester.getRect(paper);
      final low = it.rect(it.held!).bottom / 1000 * shows.width + shows.top;
      expect(low, lessThan(tester.getRect(typing).top));
      expect(it.isEmpty, isTrue);
      await tester.tap(find.text('Done'));
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isFalse);
      final words = it.things.single;
      expect(words.words, 'Only encrypted\nmessages');
      expect((words.color, words.size), (Ink.green, null));
      expect(words.place.left, 300);
      expect(words.place.top, lessThan(1500));
      expect(find.byTooltip('Change Words'), findsOneWidget);

      expect(ids(tester), ['1']);
      await close(tester, gateway);
    });

    testWidgets('that is empty leaves nothing', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      await tap(tester, 'Text');
      await press(tester, const Offset(300, 300));
      await tester.enterText(typing, '  \n ');
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(canvas(tester).isEmpty, isTrue);
      expect(on(tester, 'One step back'), isFalse);
      expect(hint, findsOneWidget);

      // Emptied, it goes, as a step of its own.
      await press(tester, const Offset(300, 300));
      await tester.enterText(typing, 'Here');
      // A press on the paper is Done too.
      await press(tester, const Offset(800, 1200));
      expect(canvas(tester).things.single.words, 'Here');
      await tester.tap(find.byTooltip('Change Words'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(typing).controller!.text, 'Here');
      await tester.enterText(typing, '');
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(canvas(tester).isEmpty, isTrue);
      await tap(tester, 'One step back');
      expect(canvas(tester).things.single.words, 'Here');
      await close(tester, gateway);
    });

    testWidgets('goes into what is pressed twice', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      final it = canvas(tester)
        ..put(
          const Thing(
            '1',
            ThingKind.box,
            place: Rect.fromLTWH(100, 300, 300, 200),
          ),
        )
        ..put(
          const Thing(
            '2',
            ThingKind.arrow,
            from: Offset(100, 900),
            to: Offset(700, 900),
          ),
        )
        ..put(
          const Thing(
            '3',
            ThingKind.line,
            points: [Offset(100, 1200), Offset(700, 1200)],
          ),
        );
      await tap(tester, 'Select');
      for (final (id, at, words) in const [
        ('1', Offset(250, 400), 'Phone'),
        ('2', Offset(400, 900), 'keys'),
        ('1', Offset(250, 400), 'Mac\nand phone'),
      ]) {
        await twice(tester, at);
        await tester.enterText(typing, words);
        await tester.tap(find.text('Done'));
        await tester.pumpAndSettle();
        expect(it.get(id)!.words, words);
      }
      // A pen line has none.
      await twice(tester, const Offset(400, 1200));
      expect(typing, findsNothing);
      expect(find.byTooltip('Words'), findsNothing);
      // Two presses with time between them are two presses.
      await press(tester, const Offset(250, 400));
      await press(tester, const Offset(250, 400));
      expect(typing, findsNothing);

      await tap(tester, 'One step back');
      expect(it.get('1')!.words, 'Phone');
      await close(tester, gateway);
    });

    testWidgets('that is long goes on in another line', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      await tap(tester, 'Text');
      await press(tester, const Offset(900, 300));
      await tester.enterText(typing, 'one two three four five ' * 6);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      final it = canvas(tester), words = it.things.single;
      expect(words.words, contains('\n'));
      expect(
        words.words.replaceAll('\n', ' '),
        ('one two three four five ' * 6).trim(),
      );
      expect(it.rect(words).left, greaterThanOrEqualTo(0));
      expect(it.rect(words).right, lessThanOrEqualTo(1000));
      await close(tester, gateway);
    });
  });

  testWidgets('hundreds of lines are painted once', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    final it = canvas(tester);
    for (var i = 0; i < 300; i++) {
      it.put(
        Thing(
          it.newId(),
          ThingKind.line,
          points: [
            for (var x = 0; x < 40; x++)
              Offset(20.0 + x * 20, 20.0 + i * 4 + x % 3 * 5),
          ],
        ),
      );
    }
    await tester.pumpAndSettle();
    final box = tester.getRect(paper), version = it.version;
    final finger = await tester.startGesture(box.center, pointer: 7);
    for (var i = 0; i < 30; i++) {
      await finger.moveBy(const Offset(3, 1));
      await tester.pump();
      expect(it.version, version);
    }
    await finger.up();
    await tester.pumpAndSettle();
    expect(it.version, greaterThan(version));
    expect(it.things, hasLength(301));
    await close(tester, gateway);
  });

  testWidgets('a line has the time it took', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    final before = DateTime.now().millisecondsSinceEpoch;
    final box = tester.getRect(paper);
    final finger = await tester.startGesture(box.center, pointer: 7);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 60)),
    );
    await finger.moveBy(const Offset(60, 0));
    await finger.up();
    await tester.pumpAndSettle();
    final line = canvas(tester).things.single;
    expect(line.at, inInclusiveRange(before, before + 5000));
    expect(line.took, inInclusiveRange(50, 5000));
    await close(tester, gateway);
  });

  testWidgets('lines keep their place when the phone is turned', (
    tester,
  ) async {
    final gateway = await open(tester);
    await board(tester);
    await draw(tester, across);
    final upright = tester.getSize(paper);
    size(tester, const Size(844, 390));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getSize(paper).width, greaterThan(upright.width));
    // Drawn on the paper as it is now.
    await tap(tester, 'Red pen');
    await draw(tester, const [Offset(.1, .1), Offset(.9, .1)]);
    var seen = await look(tester);
    expect(seen.at(.5, .1), Ink.red.color);

    size(tester, const Size(390, 844));
    await tester.pumpAndSettle();
    seen = await look(tester);
    expect(seen.at(.5, .1), Ink.red.color);
    expect(seen.at(.5, .3), Ink.black.color);
    await close(tester, gateway);
  });

  testWidgets('and all of them are in sight then', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    await draw(tester, const [Offset(.2, 1.2), Offset(.8, 1.2)]);
    expect(tester.getSize(paper).width, 390);
    size(tester, const Size(844, 390));
    await tester.pumpAndSettle();
    final turned = tester.getRect(paper);
    expect(turned.height / turned.width, moreOrLessEquals(1.204));
    expect((await look(tester)).at(.5, 1.2), Ink.black.color);

    // A line ends at the paper's edge, and doesn't change its size.
    await draw(tester, const [Offset(.5, .1), Offset(-.4, .1), Offset(.5, 9)]);
    expect(tester.getRect(paper), turned);
    final points = canvas(tester).things.last.points;
    expect(points[1].dx, 9);
    expect(points.last.dy, moreOrLessEquals(1195, epsilon: .1));

    // The keyboard covers it, with no smaller lines meanwhile.
    await tester.showKeyboard(words);
    tester.view.viewInsets = const FakeViewPadding(bottom: 209);
    await tester.pumpAndSettle();
    expect(tester.getSize(paper).width, moreOrLessEquals(turned.width));
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(tester.getRect(paper), turned);

    await tap(tester, 'Clear');
    expect(tester.getSize(paper).width, greaterThan(650));
    await close(tester, gateway);
  });

  group('turned', () {
    const upright = Size(390, 844), side = Size(844, 390);
    Future<void> turn(WidgetTester tester, Size to) async {
      size(tester, to);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    testWidgets('its tools stand beside the paper', (tester) async {
      for (final to in const [side, Size(568, 320)]) {
        final gateway = await open(tester);
        await board(tester);
        await turn(tester, to);
        final shows = tester.getRect(paper);
        for (final name in ['Close', 'One step back', 'One step forward']) {
          expect(tester.getCenter(find.byTooltip(name)).dx, lessThan(54));
        }
        for (final (left, right) in const [
          ('Select', 'Black pen'),
          ('Red pen', 'Blue pen'),
          ('Green pen', 'Line'),
          ('Eraser', 'Clear'),
          ('Rectangle', 'Circle'),
          ('Arrow', 'Text'),
        ]) {
          final a = tester.getCenter(find.byTooltip(left).hitTestable());
          final b = tester.getCenter(find.byTooltip(right).hitTestable());
          expect(a.dy, b.dy);
          expect(a.dx, inExclusiveRange(shows.right, b.dx));
        }
        expect(find.byTooltip('Emoji').hitTestable(), findsOneWidget);
        expect(shows.top, 0);
        expect(shows.bottom, lessThan(tester.getRect(sendToCodex).top));
        expect(find.text('Canvas'), findsNothing);
        await close(tester, gateway);
      }
    });

    testWidgets('while a finger draws, its line stays', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      final box = tester.getRect(paper);
      final finger = await tester.startGesture(box.center, pointer: 7);
      await finger.moveBy(const Offset(60, 0));
      await turn(tester, side);
      await finger.moveBy(const Offset(-200, -200));
      await finger.up();
      await tester.pumpAndSettle();
      final line = canvas(tester).things.single;
      expect(line.points, hasLength(2));
      expect(line.points.last.dy, line.points.first.dy);
      await draw(tester, const [Offset(.1, .1), Offset(.3, .1)]);
      expect(canvas(tester).things, hasLength(2));
      await close(tester, gateway);
    });

    testWidgets('a selected thing stays selected', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      await tap(tester, 'Rectangle');
      final place = thing(tester, '1').place;
      await turn(tester, side);
      expect(thing(tester, '1').place, place);
      expect(find.byTooltip('Delete').hitTestable(), findsOneWidget);
      expect(find.byTooltip('Rectangle'), findsNothing);
      // It can still be moved where it shows now.
      await drag(tester, [place.center, place.center - const Offset(0, 300)]);
      expect(
        thing(tester, '1').place.top,
        moreOrLessEquals(place.top - 300, epsilon: .3),
      );
      await turn(tester, upright);
      expect(find.byTooltip('Delete'), findsOneWidget);
      await close(tester, gateway);
    });

    testWidgets('while words are typed, they go on', (tester) async {
      final gateway = await open(tester);
      await board(tester);
      await drag(tester, const [Offset(100, 1600), Offset(500, 1600)]);
      await tap(tester, 'Text');
      await press(tester, const Offset(200, 1300));
      tester.view.viewInsets = const FakeViewPadding(bottom: 336);
      await tester.enterText(typing, 'Up and');
      await tester.pumpAndSettle();
      for (final (to, keyboard) in const [(side, 209.0), (upright, 336.0)]) {
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await turn(tester, to);
        expect(tester.testTextInput.isVisible, isTrue);
        expect(tester.widget<TextField>(typing).controller!.text, 'Up and');
        // It shows between the top and the field.
        final it = canvas(tester), shows = tester.getRect(paper);
        final words = it.rect(it.held!);
        final scale = shows.width / 1000;
        expect(shows.top + words.top * scale, greaterThanOrEqualTo(0));
        expect(
          shows.top + words.bottom * scale,
          lessThan(tester.getRect(typing).top),
        );
      }
      await tester.enterText(typing, 'Up and down');
      await tester.tap(find.text('Done'));
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      final words = canvas(tester).things.last;
      expect(words.words, 'Up and down');
      expect(words.place.left, 200);
      expect(canvas(tester).things.first.points.first, const Offset(100, 1600));
      await close(tester, gateway);
    });
  });

  group('Turn', () {
    const up = 'DeviceOrientation.portraitUp';
    const side = [
      'DeviceOrientation.landscapeLeft',
      'DeviceOrientation.landscapeRight',
    ];
    final asked = <List<Object?>>[];

    /// The phone turns as it is asked to.
    Future<_Phone> held(WidgetTester tester) async {
      asked.clear();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'SystemChrome.setPreferredOrientations') {
            asked.add(call.arguments as List);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final gateway = await open(tester);
      await board(tester);
      expect(asked, isEmpty);
      return gateway;
    }

    Future<void> press(WidgetTester tester, Size to) async {
      await tap(tester, 'Turn the canvas');
      size(tester, to);
      await tester.pumpAndSettle();
    }

    testWidgets('turns only the canvas, and back', (tester) async {
      final gateway = await held(tester);
      await draw(tester, across);
      await press(tester, const Size(844, 390));
      expect(asked, [side]);
      expect(ids(tester), ['1']);
      expect(tester.getCenter(find.byTooltip('Turn the canvas')).dx, 26);
      await press(tester, const Size(390, 844));
      expect(asked, [
        side,
        [up],
      ]);
      await tap(tester, 'Close');
      // Then the phone turns as it likes.
      expect(asked.skip(2), [
        [up],
        isEmpty,
      ]);
      await close(tester, gateway);
    });

    testWidgets('gives the phone back however the canvas is closed', (
      tester,
    ) async {
      for (final leave in <Future<void> Function(_Phone)>[
        (_) => tap(tester, 'Close'),
        (_) => tester.binding.handlePopRoute(),
        (_) async {
          await draw(tester, const [Offset(.1, .1), Offset(.3, .1)]);
          await send(tester);
        },
        (_) => controller(tester).signOut(),
        (gateway) async => gateway
          ..codexEnded = true
          ..emit(),
      ]) {
        final gateway = await held(tester);
        await press(tester, const Size(844, 390));
        await leave(gateway);
        await work(tester, () => paper.evaluate().isEmpty);
        expect(paper, findsNothing);
        expect(asked, [
          side,
          [up],
          isEmpty,
        ]);
        await close(tester, gateway);
      }
    });

    testWidgets('leaves a phone alone that turned by itself', (tester) async {
      final gateway = await held(tester);
      size(tester, const Size(844, 390));
      await tester.pumpAndSettle();
      await tap(tester, 'Close');
      expect(asked, isEmpty);
      await close(tester, gateway);
    });
  });

  group('stays', () {
    late Directory folder;
    setUp(() => folder = Directory.systemTemp.createTempSync('canvas'));
    tearDown(() => folder.deleteSync(recursive: true));

    List<File> kept() => [
      for (final file in folder.listSync(recursive: true))
        if (file is File && file.path.endsWith('.canvas')) file,
    ];

    testWidgets('with its chat, also after a restart', (tester) async {
      var gateway = await open(tester, _Phone(folder));
      await work(tester);
      await board(tester);
      await draw(tester, across);
      await tap(tester, 'Green pen');
      await tap(tester, 'Rectangle');
      final before = await look(tester);
      // Not closed, only left: a crash loses nothing either, and not what is
      // being typed.
      await tester.tap(find.byTooltip('Words'));
      await tester.pumpAndSettle();
      await tester.enterText(typing, 'Phone');
      await tester.pump(const Duration(milliseconds: 500));
      await work(tester, () => kept().isNotEmpty);

      await close(tester, gateway);
      gateway = await open(tester, _Phone(folder));
      await work(tester, () => !canvas(tester).isEmpty);
      await board(tester);
      await work(tester, () => paper.evaluate().isNotEmpty);
      expect(inks(tester), [Ink.black, Ink.green]);
      expect(thing(tester, '2').words, 'Phone');
      final after = await look(tester);
      expect(after.at(.5, .3), before.at(.5, .3));
      // The next one has another ID.
      await draw(tester, lower);
      expect(ids(tester), ['1', '2', '3']);

      // The other chat has its own.
      await tap(tester, 'Close');
      await tap(tester, 'Back to chats');
      await tester.tap(find.text('Relay reliability').last);
      await tester.pumpAndSettle();
      await board(tester);
      await work(tester, () => paper.evaluate().isNotEmpty);
      expect(hint, findsOneWidget);
      await close(tester, gateway);
    });

    testWidgets('until it is cleared or the owner signs out', (tester) async {
      final gateway = await open(tester, _Phone(folder));
      await work(tester);
      final box = controller(tester);
      Future<void> files(int count) async {
        await tester.pump(const Duration(milliseconds: 500));
        await work(tester, () => kept().length == count);
        expect(kept(), hasLength(count));
      }

      await board(tester);
      await draw(tester, across);
      await files(1);
      await tap(tester, 'Clear');
      await files(0);

      await draw(tester, lower);
      await files(1);
      unawaited(box.signOut());
      await work(tester, () => folder.listSync().isEmpty);
      expect(folder.listSync(), isEmpty);
      expect(box.earlier.canvas(_codex).isEmpty, isTrue);
      expect(find.byTooltip('Black pen'), findsNothing);
      await close(tester, gateway);
    });

    testWidgets('until its host no longer lists the session', (tester) async {
      final gateway = await open(tester, _Phone(folder));
      await work(tester);
      await board(tester);
      await draw(tester, across);
      await tester.pump(const Duration(milliseconds: 500));
      await work(tester, () => kept().isNotEmpty);

      // The host is only away: drawing goes on, and Send waits.
      gateway.drop();
      await tester.pumpAndSettle();
      expect(canSend(tester), isFalse);
      await draw(tester, lower);
      expect(inks(tester), hasLength(2));
      gateway.back();
      await work(tester, () => canSend(tester));
      expect(canSend(tester), isTrue);

      final box = controller(tester);
      gateway
        ..codexEnded = true
        ..emit();
      await work(tester, () => kept().isEmpty);
      expect(find.byTooltip('Black pen'), findsNothing);
      expect(box.earlier.canvas(_codex).isEmpty, isTrue);
      await close(tester, gateway);
    });

    testWidgets('and signing out while a finger draws leaves nothing', (
      tester,
    ) async {
      for (final typed in const [false, true]) {
        final gateway = await open(tester, _Phone(folder));
        await work(tester);
        final box = controller(tester);
        await board(tester);
        if (typed) {
          await tap(tester, 'Text');
          await press(tester, const Offset(300, 300));
          await tester.enterText(typing, 'Secret');
        } else {
          final finger = await tester.startGesture(
            tester.getCenter(paper),
            pointer: 7,
          );
          await finger.moveBy(const Offset(50, 0));
        }
        unawaited(box.signOut());
        await work(tester, () => paper.evaluate().isEmpty);
        await tester.pump(const Duration(milliseconds: 600));
        await work(tester);
        expect(kept(), isEmpty);
        expect(box.earlier.canvas(_codex).isEmpty, isTrue);
        await close(tester, gateway);
      }
    });

    test('and one that can’t be read counts as empty', () async {
      Earlier store() => Earlier(() async => folder.path)..open('account');
      const line = Thing('1', ThingKind.line, points: [Offset.zero]);
      for (final broken in [
        '{"things":[{"id":"1"',
        '[["black",1000,2]]',
        '{"things":[{"id":"1","kind":"star","by":"owner"}],"count":1}',
      ]) {
        final first = store();
        await first.read(_codex);
        first.canvas(_codex).put(line);
        first.saveTyped();
        await first.read();
        await kept().single.writeAsString(broken);
        final again = store();
        await again.read(_codex);
        expect(again.canvas(_codex).isEmpty, isTrue, reason: broken);
        again.canvas(_codex).put(line);
        again.saveTyped();
        await again.read();
        await kept().single.delete();
      }
    });
  });

  testWidgets('its line and the message box hold the same words', (
    tester,
  ) async {
    final gateway = await open(tester);
    String line() => tester.widget<TextField>(words).controller!.text;
    String box() => tester.widget<TextField>(composer).controller!.text;
    await tester.enterText(composer, 'Move this\nunder that');
    await board(tester);
    expect(line(), 'Move this\nunder that');
    await tester.enterText(words, 'Move this\nunder the title');
    await tap(tester, 'Close');
    expect(box(), 'Move this\nunder the title');

    await board(tester);
    await tester.enterText(words, 'Make it wider');
    await tap(tester, 'Close');
    expect(box(), 'Make it wider');

    // Something else can fill the box meanwhile, as Reply with AI does.
    await board(tester);
    controller(tester).fillBox(_codex, 'From the AI');
    await tester.pumpAndSettle();
    expect(line(), 'From the AI');
    await close(tester, gateway);
  });

  testWidgets('goes as one message, after the files in the box', (
    tester,
  ) async {
    final gateway = await open(tester);
    gateway.picks = [
      (
        file: const ChatFile(
          id: 'log',
          name: 'a.log',
          size: 10,
          mediaType: 'text/plain',
        ),
        refusal: null,
      ),
    ];
    await tester.tap(clip);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Files'));
    await tester.pumpAndSettle();
    await board(tester);
    expect(canSend(tester), isFalse);
    await draw(tester, across);
    await tap(tester, 'Rectangle');
    await tester.enterText(words, 'Move this down');
    await tester.pumpAndSettle();
    final shape = tester.getSize(paper), it = canvas(tester);
    final list = it.list(), place = thing(tester, '2').place;
    await send(tester);

    final message = gateway.sending.single;
    expect(message.text, 'Move this down');
    expect(message.files.map((file) => file.name), [
      'a.log',
      canvasPicture,
      canvasList,
    ]);
    expect(jsonDecode(utf8.decode(gateway.made.values.last)), list);
    expect(paper, findsNothing);
    expect(tester.widget<TextField>(composer).controller!.text, '');
    expect(tester.widget<FilesToSend>(find.byType(FilesToSend)).files, isEmpty);
    // The owner sees the picture only.
    expect(find.textContaining('Canvas.json'), findsNothing);
    expect(find.textContaining('3 files'), findsNothing);

    final seen = (await tester.runAsync(
      () => _Seen.png(gateway.made.values.first),
    ))!;
    expect(seen.width, 1200);
    expect(seen.height, (1200 * shape.height / shape.width).round());
    expect(seen.at(.5, .3), Ink.black.color);
    // White paper, and the box is selected only on the phone.
    for (final at in [
      Offset.zero,
      Offset(.999, (seen.height - 1) / 1200),
      place.topLeft / 1000 - const Offset(.02, .02),
    ]) {
      expect(seen.at(at.dx, at.dy), _white);
      expect(seen.alpha(at.dx, at.dy), 255);
    }

    // The canvas goes on, and its line is empty.
    await board(tester);
    expect(ids(tester), ['1', '2']);
    expect(tester.widget<TextField>(words).controller!.text, '');
    expect(on(tester, 'One step back'), isTrue);
    await close(tester, gateway);
  });

  testWidgets('an empty paper goes with words', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    expect(canSend(tester), isFalse);
    await tester.enterText(words, '  ');
    await tester.pump();
    expect(canSend(tester), isFalse);
    await tester.enterText(words, 'Draw how the phone reaches the host');
    await tester.pump();
    expect(canSend(tester), isTrue);
    await send(tester);
    final message = gateway.sending.single;
    expect(message.text, 'Draw how the phone reaches the host');
    expect(message.files.map((file) => file.name), [canvasPicture, canvasList]);
    final list = jsonDecode(utf8.decode(gateway.made.values.last)) as Map;
    expect(list['things'], isEmpty);
    final seen = (await tester.runAsync(
      () => _Seen.png(gateway.made.values.first),
    ))!;
    expect(seen.at(.5, .5), _white);
    await close(tester, gateway);
  });

  testWidgets('goes without words, and as high as its lowest thing', (
    tester,
  ) async {
    final gateway = await open(tester);
    await board(tester);
    await draw(tester, const [Offset(.2, 1.6), Offset(.8, 1.6)]);
    size(tester, const Size(844, 390));
    await tester.pumpAndSettle();
    await send(tester);
    expect(gateway.sending.single.text, '');
    final seen = (await tester.runAsync(
      () => _Seen.png(gateway.made.values.first),
    ))!;
    expect(seen.width, 1200);
    expect(seen.height, (1200 * 1.604).round());
    expect(seen.at(.5, 1.602), Ink.black.color);
    expect(seen.at(.5, 1.59), _white);
    await close(tester, gateway);
  });

  test('a very high canvas is smaller, never cut', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final it = ChatCanvas()
      ..put(
        const Thing(
          '1',
          ThingKind.line,
          ink: Ink.red,
          points: [Offset(500, 0), Offset(500, 7996)],
        ),
      );
    final seen = await _Seen.png(await it.picture());
    expect((seen.width, seen.height), (500, 4000));
    expect(seen.at(.5, 7.99), Ink.red.color);
  });

  group('the agent', () {
    const box =
        '{"do":"add","kind":"box","id":"c1","x":100,"y":300,"w":300,"h":200}';
    const arrow =
        '{"do":"add","kind":"arrow","id":"c2","from":"c1","to":[800,400]}';
    String block(List<String> lines, {bool whole = true}) =>
        'Like this:\n```canvas\n${lines.join('\n')}${whole ? '\n```' : ''}';

    /// The message is in the chat, with these answers of the agent.
    Future<void> answers(
      WidgetTester tester,
      _Phone gateway,
      List<String> texts, {
      bool working = false,
      bool settle = true,
    }) async {
      final asked = gateway.sending.firstOrNull;
      gateway.sent[_codex] = [
        gateway.sent[_codex]?.first ??
            ChatMessage(
              id: 'asked',
              role: MessageRole.user,
              markdown: 'Draw it',
              createdAt: gateway.clock,
              files: asked!.files,
            ),
        for (final (i, text) in texts.indexed)
          ChatMessage(
            id: 'answer-$i',
            role: MessageRole.assistant,
            markdown: text,
            createdAt: gateway.clock.add(Duration(seconds: i + 1)),
          ),
      ];
      gateway
        ..sending = []
        ..codexActivity = working ? AgentActivity.working : AgentActivity.ready
        ..emit();
      if (!settle) return;
      // Something moves all the time while it works.
      await tester.pump();
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<_Phone> sent(WidgetTester tester) async {
      final gateway = await open(tester);
      await board(tester);
      await draw(tester, lower);
      await send(tester);
      await answers(tester, gateway, const []);
      return gateway;
    }

    final takeBack = find.text('Take Back');

    testWidgets('draws on the open canvas, and it can be taken back', (
      tester,
    ) async {
      final gateway = await sent(tester);
      await board(tester);
      expect(takeBack, findsNothing);
      final whole = tester.getSize(paper);
      await answers(tester, gateway, [
        block([box, '{"do":"add","ki'], whole: false),
      ], working: true);
      expect(find.text('Codex is drawing'), findsOneWidget);
      expect(takeBack, findsNothing);
      expect(ids(tester), ['1']);

      await answers(tester, gateway, [
        block([box, arrow]),
      ]);
      expect(ids(tester), ['1', 'c1', 'c2']);
      expect(find.text('Codex drew 2 things'), findsOneWidget);
      expect((await look(tester)).at(.101, .4), Ink.purple.color);

      // The owner erases one of them.
      await tap(tester, 'Eraser');
      await draw(tester, const [Offset(.6, .4)]);
      expect(find.text('Codex drew 1 thing'), findsOneWidget);
      await tester.tap(takeBack);
      await tester.pumpAndSettle();
      expect(ids(tester), ['1']);
      expect(takeBack, findsNothing);
      expect(tester.getSize(paper), whole);
      await tap(tester, 'One step back');
      expect(find.text('Codex drew 1 thing'), findsOneWidget);
      await tap(tester, 'Close');
      expect(find.textContaining('Like this:'), findsOneWidget);
      expect(find.textContaining('"do"'), findsNothing);
      await close(tester, gateway);
    });

    testWidgets('has the canvas in its answer', (tester) async {
      final gateway = await sent(tester);
      final card = find.byType(CanvasCard), lines = find.byType(CanvasLine);
      await answers(tester, gateway, [
        block([box, '{"do":"add"'], whole: false),
      ], working: true);
      expect(card, findsOneWidget);
      expect(find.text('Codex is drawing'), findsOneWidget);
      final picture = find.descendant(
        of: card,
        matching: find.byType(AspectRatio),
      );
      final shape = tester.getSize(picture);
      expect(shape.width / shape.height, closeTo(5 / 3, .001));

      final first = block([box, arrow, box, '{"do":"remove","id":"1"}']);
      await answers(tester, gateway, [first]);
      expect(
        find.text('Codex drew 2 things. 2 changes didn’t fit.'),
        findsOneWidget,
      );
      expect(tester.getSize(picture), shape);
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(ids(tester), ['1', 'c1', 'c2']);

      // The card changes with the canvas.
      await draw(tester, across);
      await tap(tester, 'Close');
      expect(find.text('Codex hasn’t seen your changes'), findsOneWidget);
      await board(tester);
      await tester.enterText(words, 'And now?');
      await send(tester);
      expect(find.textContaining('hasn’t seen'), findsNothing);

      // One card only: the newest.
      final second = block(['{"do":"change","id":"c1","ink":"red"}']);
      await answers(tester, gateway, [first, second]);
      expect(card, findsOneWidget);
      expect(find.text('Codex drew 1 thing'), findsOneWidget);
      expect(lines, findsOneWidget);
      expect(find.text('Drew on the canvas'), findsOneWidget);
      expect(find.text('Open'), findsNWidgets(2));
      await tester.ensureVisible(lines);
      await tester.pump();
      await tester.tap(lines);
      await tester.pumpAndSettle();
      expect(paper, findsOneWidget);

      // Another canvas is there now.
      await tap(tester, 'Clear');
      await tap(tester, 'Close');
      expect(card, findsNothing);
      expect(find.text('Codex drew on a canvas.'), findsNWidgets(2));
      expect(find.text('Open'), findsNothing);
      await close(tester, gateway);
    });

    testWidgets('has the sent canvas open with a tap', (tester) async {
      final gateway = await sent(tester);
      final picture = find.byType(MessageFiles);
      await tester.tap(picture);
      await tester.pumpAndSettle();
      expect(ids(tester), ['1']);
      await tap(tester, 'Clear');
      await tap(tester, 'Close');
      await tester.tap(picture);
      await tester.pump();
      expect(
        find.text('This canvas was cleared, or is on another device.'),
        findsOneWidget,
      );
      expect(paper, findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 1));
      await close(tester, gateway);
    });

    testWidgets('says so when there is nothing to show', (tester) async {
      final gateway = await open(tester);
      gateway.sent[_codex] = [
        for (final (i, text) in [
          block([box]),
          block([box, 'And a box.']),
        ].indexed)
          ChatMessage(
            id: 'answer-$i',
            role: MessageRole.assistant,
            markdown: text,
            createdAt: gateway.clock,
          ),
      ];
      gateway.emit();
      await tester.pumpAndSettle();
      // Another device has that canvas.
      expect(find.text('Codex drew on a canvas.'), findsOneWidget);
      expect(find.text('Codex’s drawing couldn’t be read.'), findsOneWidget);
      expect(find.text('Open'), findsNothing);
      expect(find.byType(CanvasCard), findsNothing);
      await close(tester, gateway);
    });

    String many(int count) => block([
      for (var i = 0; i < count; i++)
        '{"do":"add","kind":"box","id":"c$i","x":${i * 20},"y":300,'
            '"w":100,"h":50}',
    ]);
    int shows(WidgetTester tester) =>
        canvas(tester).shown.where((one) => one.by == Author.agent).length;

    testWidgets('draws one thing after the other', (tester) async {
      final gateway = await sent(tester);
      final ends = tester.getBottomLeft(find.byType(ChatTimeline)).dy;
      await answers(tester, gateway, [many(4)], settle: false);
      await tester.pump();
      expect(canvas(tester).things, hasLength(5));
      expect(shows(tester), 0);
      final card = find.byType(CanvasCard);
      final place = tester.getRect(card);
      expect(place.bottom, lessThan(ends));
      for (final count in [1, 2, 3]) {
        await tester.pump(const Duration(milliseconds: 150));
        expect(shows(tester), count);
        expect(find.text('Codex is drawing'), findsOneWidget);
        // The chat keeps its place.
        expect(tester.getRect(card), place);
      }
      await tester.pump(const Duration(milliseconds: 150));
      expect(shows(tester), 4);
      expect(find.text('Codex drew 4 things'), findsOneWidget);

      // Many take two seconds, and the open canvas shows the same.
      await tester.pumpAndSettle();
      await board(tester);
      await answers(tester, gateway, [
        many(4),
        many(44).replaceAll('"id":"c', '"id":"d'),
      ], settle: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1000));
      expect(shows(tester), inInclusiveRange(20, 30));
      expect(find.text('Codex is drawing'), findsOneWidget);
      // The owner draws on: then all of it is there.
      await draw(tester, across);
      expect(shows(tester), 48);
      await close(tester, gateway);
    });

    testWidgets('or all at once', (tester) async {
      // Another chat is open, or the owner reads further up.
      var gateway = await sent(tester);
      await tap(tester, 'Back to chats');
      await answers(tester, gateway, [many(4)], settle: false);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Astation mobile').last);
      await tester.pumpAndSettle();
      expect(shows(tester), 4);
      expect(find.text('Codex drew 4 things'), findsOneWidget);
      await close(tester, gateway);

      // The phone moves nothing.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      gateway = await sent(tester);
      await answers(tester, gateway, [many(4)], settle: false);
      await tester.pump();
      expect(shows(tester), 4);
      await close(tester, gateway);
    });

    testWidgets('has a card that scrolls without being painted again', (
      tester,
    ) async {
      final gateway = await sent(tester);
      await answers(tester, gateway, [
        for (var i = 0; i < 300; i++) 'Step $i\n\nis done.',
        many(30),
      ]);
      final card = find.byType(CanvasCard);
      final picture = tester.renderObject<RenderRepaintBoundary>(
        find.descendant(of: card, matching: find.byType(RepaintBoundary)).last,
      )..debugResetMetrics();
      final list = find.byType(ChatTimeline);
      final before = tester.getRect(card);
      for (var i = 0; i < 10; i++) {
        await tester.drag(list, const Offset(0, 30));
        await tester.pump();
      }
      expect(tester.getRect(card).top, greaterThan(before.top));
      expect(picture.debugSymmetricPaintCount, 0);
      await tester.fling(list, const Offset(0, 6000), 9000);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await close(tester, gateway);
    });

    testWidgets('moves no paper under a finger', (tester) async {
      final gateway = await sent(tester);
      await board(tester);
      final shows = tester.getRect(paper);
      final finger = await tester.startGesture(shows.center, pointer: 7);
      await finger.moveBy(const Offset(30, 0));
      await answers(tester, gateway, [
        block([box]),
      ]);
      expect(tester.getRect(paper), shows);
      expect(ids(tester), ['1', 'c1']);
      await finger.moveBy(const Offset(30, 0));
      await finger.up();
      await tester.pumpAndSettle();
      expect(ids(tester), ['1', 'c1', '2']);
      expect(thing(tester, '2').points, hasLength(2));
      expect(takeBack, findsOneWidget);
      await close(tester, gateway);
    });

    testWidgets('draws while the canvas is closed, in its own chat only', (
      tester,
    ) async {
      final gateway = await sent(tester);
      await answers(tester, gateway, [
        block([box]),
        '```canvas\n$arrow\n```',
      ]);
      await tap(tester, 'Back to chats');
      expect(find.textContaining('Drew on the canvas'), findsOneWidget);
      expect(find.textContaining('"do"'), findsNothing);
      await tester.tap(find.text('Relay reliability').last);
      await tester.pumpAndSettle();
      await board(tester);
      expect(hint, findsOneWidget);
      await tap(tester, 'Close');
      await tap(tester, 'Back to chats');
      await tester.tap(find.text('Astation mobile').last);
      await tester.pumpAndSettle();
      await board(tester);
      expect(ids(tester), ['1', 'c1', 'c2']);
      await close(tester, gateway);
    });
  });

  testWidgets('what can’t be sent says why, and nothing is lost', (
    tester,
  ) async {
    final gateway = await open(tester);
    final box = controller(tester);
    void stays(String why) {
      expect(find.text(why), findsOneWidget, reason: why);
      expect(inks(tester), [Ink.black], reason: why);
      expect(tester.widget<TextField>(words).controller!.text, 'See this');
      expect(gateway.sending, isEmpty, reason: why);
      expect(canSend(tester), isTrue, reason: why);
    }

    gateway.picks = [
      for (var i = 0; i < 10; i++)
        (
          file: ChatFile(
            id: '$i',
            name: '$i.log',
            size: 10,
            mediaType: 'text/plain',
          ),
          refusal: null,
        ),
    ];
    await tester.tap(clip);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Files'));
    await tester.pumpAndSettle();
    await board(tester);
    await draw(tester, across);
    await tester.enterText(words, 'See this');
    await send(tester);
    stays('A message can have up to 10 files.');
    expect(gateway.made, isEmpty);
    expect(box.files(_codex), hasLength(10));

    // It takes two places.
    box.removeFile(_codex, box.files(_codex).first);
    await send(tester);
    stays('A message can have up to 10 files.');
    expect(box.files(_codex), hasLength(9));

    box.removeFile(_codex, box.files(_codex).first);
    gateway.addRefusal = 'Canvas.png can’t be read.';
    await send(tester);
    stays('Canvas.png can’t be read.');

    gateway.addRefusal = null;
    gateway.sendBarrier = Completer()
      ..future.ignore()
      ..completeError(StateError('gone'));
    await send(tester);
    stays('The connection changed. Reconnect and try again.');
    // The picture isn't in the box as well.
    expect(box.files(_codex), hasLength(8));
    expect(gateway.droppedFiles, containsAll(['made-1', 'made-2']));

    gateway.sendBarrier = null;
    await send(tester);
    expect(gateway.sending.single.files, hasLength(10));
    expect(gateway.sending.single.files.last.name, canvasList);
    await close(tester, gateway);
  });

  testWidgets('words that are too long keep the canvas', (tester) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'é' * 16385);
    await board(tester);
    await draw(tester, across);
    await send(tester);
    expect(find.text('This message is too long.'), findsOneWidget);
    expect(inks(tester), [Ink.black]);
    expect(controller(tester).files(_codex), isEmpty);
    await close(tester, gateway);
  });

  testWidgets('takes no line while it is being sent', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    await draw(tester, across);
    gateway.sendBarrier = Completer();
    await tester.tap(sendToCodex);
    await tester.pump();
    expect(canSend(tester), isFalse);
    expect(on(tester, 'Clear'), isFalse);
    await draw(tester, lower);
    expect(inks(tester), [Ink.black]);
    await work(tester, () => gateway.made.isNotEmpty);
    gateway.sendBarrier!.complete();
    await work(tester, () => paper.evaluate().isEmpty);
    expect(inks(tester), [Ink.black]);
    await close(tester, gateway);
  });

  testWidgets('the back button closes it and keeps the canvas', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    await draw(tester, across);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(paper, findsNothing);
    expect(composer, findsOneWidget);
    await board(tester);
    expect(inks(tester), [Ink.black]);

    // Not under a finger, and not by the back swipe that Android makes of a
    // line from the edge.
    final finger = await tester.startGesture(tester.getRect(paper).centerLeft);
    await finger.moveBy(const Offset(30, 0));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(paper, findsOneWidget);
    await finger.cancel();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(paper, findsOneWidget);
    expect(inks(tester), [Ink.black, Ink.black]);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(paper, findsNothing);
    await close(tester, gateway);
  });

  testWidgets(
    'a line from the iPhone’s edge doesn’t close it',
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    (tester) async {
      final gateway = await open(tester);
      await board(tester);
      await draw(tester, [for (var x = .001; x < .9; x += .05) Offset(x, .5)]);
      expect(paper, findsOneWidget);
      expect(canvas(tester).things.single.points.last.dx, greaterThan(800));
      await close(tester, gateway);
    },
  );

  for (final (viewport, keyboard) in const [
    (Size(320, 568), 253.0),
    (Size(568, 320), 200.0),
    (Size(390, 844), 336.0),
    (Size(844, 390), 209.0),
  ]) {
    for (final scale in const [1.0, 3.0]) {
      testWidgets('fits $viewport with text at $scale', (tester) async {
        final gateway = await open(tester);
        await board(tester);
        tester.platformDispatcher
          ..textScaleFactorTestValue = scale
          ..platformBrightnessTestValue = Brightness.dark;
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        size(tester, viewport);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final whole = tester.getSize(paper);
        expect(whole.height, greaterThan(80));
        expect(sendToCodex.hitTestable(), findsOneWidget);
        expect(find.byTooltip('Clear').hitTestable(), findsOneWidget);

        await draw(tester, const [Offset(.2, .02), Offset(.8, .02)]);
        await tester.showKeyboard(words);
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(tester.testTextInput.isVisible, isTrue);
        expect(
          tester.getRect(words).bottom,
          lessThanOrEqualTo(viewport.height - keyboard),
        );
        expect(sendToCodex.hitTestable(), findsOneWidget);
        // The paper is white in dark mode too.
        expect((await look(tester)).at(.5, .02), Ink.black.color);

        // Drawing on closes the keyboard, and what stood there is back.
        await draw(tester, const [Offset(.3, .01), Offset(.4, .01)]);
        expect(tester.testTextInput.isVisible, isFalse);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(tester.getSize(paper), whole);
        expect(inks(tester), hasLength(2));
        await close(tester, gateway);
      });
    }
  }
}
