import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/chat_files.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/drawing.dart';
import 'package:astation_mobile/src/earlier.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

const _codex = PreviewGateway.codex;
const _white = Color(0xFFFFFFFF);

class _Phone extends PreviewGateway {
  _Phone([this.folder]) : super(signedIn: true);

  /// Where the drawings are kept.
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

  Future<void> board(WidgetTester tester) async {
    await tester.tap(clip);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Whiteboard'));
    await tester.pumpAndSettle();
  }

  WorkspaceController controller(WidgetTester tester) => tester
      .widget<ConversationPane>(
        find.byType(ConversationPane, skipOffstage: false),
      )
      .controller;
  Drawing drawing(WidgetTester tester) =>
      controller(tester).earlier.drawing(_codex);
  List<Pen> pens(WidgetTester tester) => [
    for (final line in drawing(tester).lines) line.pen,
  ];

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

  Future<void> send(WidgetTester tester) async {
    await tester.tap(sendToCodex);
    await tester.pump();
    final box = controller(tester);
    await work(tester, () => box.pickingFiles == null && !box.busy);
  }

  /// What the paper shows.
  Future<_Seen> look(WidgetTester tester) async {
    final lines = tester.renderObject<RenderRepaintBoundary>(
      find.descendant(of: paper, matching: find.byType(RepaintBoundary)).last,
    );
    return (await tester.runAsync(
      () async => _Seen.of(await lines.toImage()),
    ))!;
  }

  testWidgets('stands last under the paperclip', (tester) async {
    final gateway = await open(tester);
    await tester.tap(clip);
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('Whiteboard')).dy,
      greaterThan(tester.getTopLeft(find.text('Files')).dy),
    );
    await tester.tap(find.text('Whiteboard'));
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
      'Black pen',
      'Red pen',
      'Blue pen',
      'Green pen',
      'Eraser',
      'Clear',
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
    final line = drawing(tester).lines.single;
    expect(line.points, hasLength(3));
    final y = box.height / 2 / box.width;
    expect(line.points.every((point) => (point.dy - y).abs() < .001), isTrue);

    final seen = await look(tester);
    expect(seen.at(.5, y), Pen.black.color);
    expect(seen.alpha(20 / box.width, 40 / box.width), 0);
    await close(tester, gateway);
  });

  testWidgets('a tap makes a dot, in the pen’s colour', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    for (final (index, (name, pen)) in const [
      ('Red pen', Pen.red),
      ('Blue pen', Pen.blue),
      ('Green pen', Pen.green),
      ('Black pen', Pen.black),
    ].indexed) {
      await tap(tester, name);
      final x = .2 + index * .2;
      await draw(tester, [Offset(x, .5)]);
      final seen = await look(tester);
      expect(seen.at(x, .5), pen.color, reason: name);
      expect(seen.alpha(x + .01, .5), 0, reason: name);
    }
    expect(drawing(tester).lines, hasLength(4));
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
    expect(pens(tester), [Pen.black]);
    await tap(tester, 'One step forward');
    expect(pens(tester), [Pen.black, Pen.red]);
    expect(on(tester, 'One step forward'), isFalse);

    await tap(tester, 'Clear');
    expect(hint, findsOneWidget);
    expect(canSend(tester), isFalse);
    expect(on(tester, 'Clear'), isFalse);
    expect((await look(tester)).alpha(.5, .3), 0);
    await tap(tester, 'One step back');
    expect(pens(tester), [Pen.black, Pen.red]);
    expect((await look(tester)).at(.5, .3), Pen.black.color);
    await tap(tester, 'One step forward');
    expect(pens(tester), isEmpty);

    // A new line is what comes next, so there is nothing to go forward to.
    await tap(tester, 'One step back');
    await tap(tester, 'One step back');
    await draw(tester, lower);
    expect(on(tester, 'One step forward'), isFalse);
    expect(pens(tester), [Pen.black, Pen.red]);
    await close(tester, gateway);
  });

  testWidgets('the eraser paints white, and alone it is no drawing', (
    tester,
  ) async {
    final gateway = await open(tester);
    await board(tester);
    await tap(tester, 'Eraser');
    await draw(tester, across);
    expect(hint, findsOneWidget);
    expect(canSend(tester), isFalse);

    await tap(tester, 'Blue pen');
    await draw(tester, across);
    await tap(tester, 'Eraser');
    await draw(tester, const [Offset(.5, .2), Offset(.5, .4)]);
    final seen = await look(tester);
    expect(seen.at(.3, .3), Pen.blue.color);
    expect(seen.at(.5, .3), _white);
    // It is wider than a pen.
    expect(seen.at(.48, .3), _white);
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
    expect(seen.at(.5, .1), Pen.red.color);

    size(tester, const Size(390, 844));
    await tester.pumpAndSettle();
    seen = await look(tester);
    expect(seen.at(.5, .1), Pen.red.color);
    expect(seen.at(.5, .3), Pen.black.color);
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
    expect(turned.height / turned.width, moreOrLessEquals(1.2 + Drawing.edge));
    expect(turned.center.dx, 422);
    // Its last row of pixels.
    expect((await look(tester)).at(.5, 1.195), Pen.black.color);

    // A line ends at the paper's edge, and doesn't change its size.
    await draw(tester, const [Offset(.5, .1), Offset(-.4, .1), Offset(.5, 9)]);
    expect(tester.getRect(paper), turned);
    final points = drawing(tester).lines.last.points;
    expect(points[1].dx, Drawing.edge);
    expect(points.last.dy, moreOrLessEquals(1.2, epsilon: .0001));

    // The keyboard covers it, with no smaller lines meanwhile.
    await tester.showKeyboard(words);
    tester.view.viewInsets = const FakeViewPadding(bottom: 209);
    await tester.pumpAndSettle();
    expect(tester.getSize(paper).width, moreOrLessEquals(turned.width));
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(tester.getRect(paper), turned);

    await tap(tester, 'Clear');
    expect(tester.getSize(paper).width, 844);
    await close(tester, gateway);
  });

  testWidgets('a quick stroke has no corners', (tester) async {
    final gateway = await open(tester);
    await board(tester);
    await draw(tester, const [Offset(.2, .6), Offset(.5, .2), Offset(.8, .6)]);
    final seen = await look(tester);
    // From the middle of the one side to the middle of the other in a bow.
    expect(seen.alpha(.5, .201), 0);
    expect([
      for (var y = .25; y < .5; y += .002) seen.alpha(.5, y),
    ], contains(255));
    await close(tester, gateway);
  });

  group('stays', () {
    late Directory folder;
    setUp(() => folder = Directory.systemTemp.createTempSync('whiteboard'));
    tearDown(() => folder.deleteSync(recursive: true));

    List<File> drawings() => [
      for (final file in folder.listSync(recursive: true))
        if (file is File && file.path.endsWith('.drawing')) file,
    ];

    testWidgets('with its chat, also after a restart', (tester) async {
      var gateway = await open(tester, _Phone(folder));
      await work(tester);
      await board(tester);
      await draw(tester, across);
      await tap(tester, 'Green pen');
      await draw(tester, const [Offset(.4, .9)]);
      final before = await look(tester);
      // Not closed, only left: a crash loses nothing either.
      await tester.pump(const Duration(milliseconds: 500));
      await work(tester, () => drawings().isNotEmpty);

      await close(tester, gateway);
      gateway = await open(tester, _Phone(folder));
      await work(tester, () => !drawing(tester).isEmpty);
      await board(tester);
      expect(pens(tester), [Pen.black, Pen.green]);
      final after = await look(tester);
      expect(after.at(.5, .3), before.at(.5, .3));
      expect(after.at(.4, .9), Pen.green.color);
      expect(on(tester, 'One step back'), isTrue);

      // The other chat has its own.
      await tap(tester, 'Close');
      await tap(tester, 'Back to chats');
      await tester.tap(find.text('Relay reliability').last);
      await tester.pumpAndSettle();
      await board(tester);
      expect(hint, findsOneWidget);
      await close(tester, gateway);
    });

    testWidgets('until it is cleared or the owner signs out', (tester) async {
      final gateway = await open(tester, _Phone(folder));
      await work(tester);
      final kept = controller(tester);
      Future<void> files(int count) async {
        await tester.pump(const Duration(milliseconds: 500));
        await work(tester, () => drawings().length == count);
        expect(drawings(), hasLength(count));
      }

      await board(tester);
      await draw(tester, across);
      await files(1);
      await tap(tester, 'Clear');
      await files(0);

      await draw(tester, lower);
      await files(1);
      unawaited(kept.signOut());
      await work(tester, () => folder.listSync().isEmpty);
      expect(folder.listSync(), isEmpty);
      expect(kept.earlier.drawing(_codex).isEmpty, isTrue);
      expect(find.byTooltip('Black pen'), findsNothing);
      await close(tester, gateway);
    });

    testWidgets('until its host no longer lists the session', (tester) async {
      final gateway = await open(tester, _Phone(folder));
      await work(tester);
      await board(tester);
      await draw(tester, across);
      await tester.pump(const Duration(milliseconds: 500));
      await work(tester, () => drawings().isNotEmpty);

      // The host is only away: the drawing goes on, and Send waits.
      gateway.drop();
      await tester.pumpAndSettle();
      expect(canSend(tester), isFalse);
      await draw(tester, lower);
      expect(pens(tester), hasLength(2));
      gateway.back();
      await work(tester, () => canSend(tester));
      expect(canSend(tester), isTrue);

      final kept = controller(tester);
      gateway
        ..codexEnded = true
        ..emit();
      await work(tester, () => drawings().isEmpty);
      expect(find.byTooltip('Black pen'), findsNothing);
      expect(kept.earlier.drawing(_codex).isEmpty, isTrue);
      await close(tester, gateway);
    });

    test('and one that can’t be read counts as empty', () async {
      Earlier store() => Earlier(() async => folder.path)..open('account');
      for (final broken in [
        '[["black",1000,',
        '{"black": 1}',
        '[["pink",1,2],["red",3],["blue","x",4],[],7]',
      ]) {
        final first = store()
          ..drawing(_codex).add(Line(Pen.red, [Offset.zero]));
        first.saveTyped();
        await first.read();
        await drawings().single.writeAsString(broken);
        final again = store();
        await again.read(_codex);
        expect(again.drawing(_codex).isEmpty, isTrue, reason: broken);
      }
    });

    test('and what was drawn before it was read goes on top', () async {
      Earlier store() => Earlier(() async => folder.path)..open('account');
      final first = store()..drawing(_codex).add(Line(Pen.red, [Offset.zero]));
      first.saveTyped();
      await first.read();
      final again = store();
      again.drawing(_codex).add(Line(Pen.blue, [Offset.zero]));
      again.saveTyped();
      await again.read();
      for (final earlier in [again, store()]) {
        await earlier.read(_codex);
        expect(earlier.drawing(_codex).lines.map((line) => line.pen), [
          Pen.red,
          Pen.blue,
        ]);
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
    await tester.enterText(words, 'Move this down');
    final shape = tester.getSize(paper);
    await send(tester);

    final message = gateway.sending.single;
    expect(message.text, 'Move this down');
    expect(message.files.map((file) => file.name), ['a.log', 'Whiteboard.png']);
    expect(paper, findsNothing);
    expect(tester.widget<TextField>(composer).controller!.text, '');
    expect(tester.widget<FilesToSend>(find.byType(FilesToSend)).files, isEmpty);
    expect(drawing(tester).canGoBack, isFalse);

    final seen = (await tester.runAsync(
      () => _Seen.png(gateway.made.values.single),
    ))!;
    expect(seen.width, 1200);
    expect(seen.height, (1200 * shape.height / shape.width).round());
    expect(seen.at(.5, .3), Pen.black.color);
    for (final corner in [
      const Offset(0, 0),
      Offset(.999, (seen.height - 1) / 1200),
    ]) {
      expect(seen.at(corner.dx, corner.dy), _white);
      expect(seen.alpha(corner.dx, corner.dy), 255);
    }

    await board(tester);
    expect(hint, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('goes without words, and as high as its lowest line', (
    tester,
  ) async {
    final gateway = await open(tester);
    await board(tester);
    await draw(tester, const [Offset(.2, 1.7), Offset(.8, 1.7)]);
    size(tester, const Size(844, 390));
    await tester.pumpAndSettle();
    await send(tester);
    expect(gateway.sending.single.text, '');
    final seen = (await tester.runAsync(
      () => _Seen.png(gateway.made.values.single),
    ))!;
    expect(seen.width, 1200);
    expect(seen.height, (1200 * (1.7 + Drawing.edge)).round());
    expect(seen.at(.5, 1.703), Pen.black.color);
    expect(seen.at(.5, 1.69), _white);
    await close(tester, gateway);
  });

  test('a very high drawing is smaller, never cut', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final drawing = Drawing()
      ..add(Line(Pen.red, [const Offset(.5, 0), Offset(.5, 8 - Drawing.edge)]));
    final seen = await _Seen.png(await drawing.picture(const Size(390, 600)));
    expect((seen.width, seen.height), (500, 4000));
    expect(seen.at(.5, 7.99), Pen.red.color);
  });

  testWidgets('what can’t be sent says why, and nothing is lost', (
    tester,
  ) async {
    final gateway = await open(tester);
    final box = controller(tester);
    void stays(String why) {
      expect(find.text(why), findsOneWidget, reason: why);
      expect(pens(tester), [Pen.black], reason: why);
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

    box.removeFile(_codex, box.files(_codex).first);
    gateway.addRefusal = 'Whiteboard.png can’t be read.';
    await send(tester);
    stays('Whiteboard.png can’t be read.');

    gateway.addRefusal = null;
    gateway.sendBarrier = Completer()
      ..future.ignore()
      ..completeError(StateError('gone'));
    await send(tester);
    stays('The connection changed. Reconnect and try again.');
    // The picture isn't in the box as well.
    expect(box.files(_codex), hasLength(9));
    expect(gateway.droppedFiles, contains('made-1'));

    gateway.sendBarrier = null;
    await send(tester);
    expect(gateway.sending.single.files, hasLength(10));
    expect(gateway.sending.single.files.last.name, 'Whiteboard.png');
    await close(tester, gateway);
  });

  testWidgets('words that are too long keep the drawing', (tester) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'é' * 16385);
    await board(tester);
    await draw(tester, across);
    await send(tester);
    expect(find.text('This message is too long.'), findsOneWidget);
    expect(pens(tester), [Pen.black]);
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
    expect(pens(tester), [Pen.black]);
    await work(tester, () => gateway.made.isNotEmpty);
    gateway.sendBarrier!.complete();
    await work(tester, () => paper.evaluate().isEmpty);
    expect(drawing(tester).isEmpty, isTrue);
    await close(tester, gateway);
  });

  testWidgets('the back button closes it and keeps the drawing', (
    tester,
  ) async {
    final gateway = await open(tester);
    await board(tester);
    await draw(tester, across);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(paper, findsNothing);
    expect(composer, findsOneWidget);
    await board(tester);
    expect(pens(tester), [Pen.black]);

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
    expect(pens(tester), [Pen.black, Pen.black]);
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
      expect(drawing(tester).lines.single.points.last.dx, greaterThan(.8));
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
        expect((await look(tester)).at(.5, .02), Pen.black.color);

        // Drawing on closes the keyboard, and what stood there is back.
        await draw(tester, const [Offset(.3, .01), Offset(.4, .01)]);
        expect(tester.testTextInput.isVisible, isFalse);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(tester.getSize(paper), whole);
        expect(pens(tester), hasLength(2));
        await close(tester, gateway);
      });
    }
  }
}
