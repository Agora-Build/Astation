import 'dart:convert';
import 'dart:ui' as ui;

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/canvas.dart';
import 'package:astation_mobile/src/canvas_card.dart';
import 'package:astation_mobile/src/canvas_blocks.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/talk.dart';
import 'package:flutter/material.dart' hide Ink;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'support/talk.dart';

const _box =
    '{"do":"add","kind":"box","id":"v1","x":100,"y":150,"w":300,"h":100}';
const _arrow =
    '{"do":"add","kind":"arrow","id":"v2","from":"v1","to":[800,300]}';

/// The canvas of a discussion.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await (FontLoader(
      'PlexSans',
    )..addFont(rootBundle.load('assets/fonts/PlexSans.ttf'))).load();
  });

  const claude = PreviewGateway.claude;
  final title = find.text('Real-time discussion');
  final openCanvas = find.byTooltip('Canvas');
  final paper = find.byKey(const ValueKey('paper'));
  final bar = find.byType(TalkBar);
  final picture = find.byType(CanvasCard);
  final takeBack = find.text('Take Back');

  // The bars of a discussion never settle.
  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> tap(WidgetTester tester, Finder at) async {
    await tester.tap(at);
    await pump(tester);
  }

  /// The chat with a discussion that has begun.
  Future<PreviewGateway> open(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double text = 1,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    final gateway = PreviewGateway(signedIn: true)
      ..claudeActivity = AgentActivity.ready;
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Relay reliability').last);
    await tester.pumpAndSettle();
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = text;
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Real-time discussion'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Allow and start'));
    await tester.pumpAndSettle();
    await tap(tester, find.text('Allow and start'));
    gateway.tell();
    await pump(tester);
    return gateway;
  }

  Future<void> close(WidgetTester tester, PreviewGateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  ChatCanvas canvas(WidgetTester tester) => tester
      .widget<ConversationPane>(
        find.byType(ConversationPane, skipOffstage: false),
      )
      .controller
      .earlier
      .canvas(claude);
  List<String> ids(WidgetTester tester) => [
    for (final thing in canvas(tester).things) thing.id,
  ];

  /// With the pen, in parts of the paper's width.
  Future<void> draw(WidgetTester tester, List<Offset> at) async {
    final box = tester.getRect(paper);
    final finger = await tester.startGesture(
      box.topLeft + at.first * box.width,
    );
    for (final point in at.skip(1)) {
      await finger.moveTo(box.topLeft + point * box.width);
    }
    await finger.up();
    await pump(tester);
  }

  const across = [Offset(.2, .1), Offset(.8, .1)];

  /// What the phone's native side does with a call of the voice AI's.
  Future<void> voiceDraws(
    WidgetTester tester,
    PreviewGateway gateway,
    List<String> changes,
  ) async {
    gateway.talkCanvas!.draw('[${changes.join(',')}]');
    await pump(tester);
  }

  /// What the voice AI sees, in the time of the real world.
  Future<Map<String, Object?>> seen(
    WidgetTester tester,
    PreviewGateway gateway,
  ) async =>
      jsonDecode((await tester.runAsync(gateway.talkCanvas!.see))!)
          as Map<String, Object?>;

  TalkEntry drawing({bool isDone = true, int id = 20, int out = 0}) =>
      TalkEntry(
        id,
        TalkEntryKind.drawing,
        '',
        drawing: (isDone: isDone, drawn: 6, leftOut: out),
      );

  testWidgets('its button stands beside Mute and opens the canvas', (
    tester,
  ) async {
    final gateway = await open(tester);
    double left(String name) => tester.getRect(find.byTooltip(name)).left;
    expect(left('Canvas'), lessThan(left('Mute')));
    expect(left('Mute'), lessThan(left('End')));
    await tap(tester, openCanvas);
    expect(paper, findsOneWidget);
    expect(gateway.talkCalls, ['use canvas']);
    expect(
      tester.getRect(bar).top,
      greaterThan(tester.getRect(find.byTooltip('Close')).bottom - 1),
    );
    expect(tester.getRect(bar).bottom, lessThan(tester.getRect(paper).top));

    // Drawing says that the owner is there.
    await draw(tester, across);
    expect(gateway.talkCalls, ['use canvas', 'use canvas']);
    await tap(tester, find.byTooltip('Close'));
    expect(title, findsOneWidget);
    expect(paper, findsNothing);
    await close(tester, gateway);
  });

  testWidgets('the canvas has no bar without a discussion', (tester) async {
    final gateway = await open(tester);
    await tap(tester, find.byTooltip('End'));
    await tap(tester, find.byTooltip('Add photos or files'));
    await tap(tester, find.text('Canvas'));
    expect(paper, findsOneWidget);
    expect(bar, findsNothing);
    await draw(tester, across);
    expect(gateway.talkCalls, ['end']);
    await close(tester, gateway);
  });

  testWidgets('hidden, its bar comes back when it needs the owner', (
    tester,
  ) async {
    final gateway = await open(tester);
    await tester.fling(title, const Offset(0, 500), 2000);
    await pump(tester);
    await tap(tester, find.byTooltip('Add photos or files'));
    await tap(tester, find.text('Canvas'));
    expect(paper, findsOneWidget);
    expect(bar, findsNothing);
    gateway.tell(
      activity: TalkActivity.confirming,
      entries: [...talked, card(TalkCardState.open)],
    );
    await pump(tester);
    expect(bar, findsOneWidget);
    expect(find.text('Say “send it”'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('its bar over the canvas says what goes on', (tester) async {
    final gateway = await open(tester);
    await tap(tester, openCanvas);
    Finder says(String words) =>
        find.descendant(of: bar, matching: find.text(words));
    // The newest words are the owner's.
    expect(says('Listening'), findsOneWidget);
    final entries = [
      ...talked,
      const TalkEntry(8, TalkEntryKind.voice, 'It drops at the last arrow.'),
    ];
    final size = tester.getSize(paper);
    for (final (activity, words) in const [
      (TalkActivity.speaking, 'It drops at the last arrow.'),
      (TalkActivity.listening, 'It drops at the last arrow.'),
      (TalkActivity.drawing, 'It drops at the last arrow.'),
      (TalkActivity.asking, 'Asking Claude'),
      (TalkActivity.muted, 'Muted'),
    ]) {
      gateway.tell(activity: activity, entries: entries);
      await pump(tester);
      expect(says(words), findsOneWidget, reason: '$activity');
      expect(tester.getSize(paper), size);
    }
    gateway.talkCalls.clear();
    await tap(tester, find.byTooltip('Unmute'));
    expect(gateway.talkCalls, contains('mute false'));

    // Of many words the last ones are in sight.
    final long = List.filled(40, 'It drops at the last arrow.').join(' ');
    gateway.tell(
      activity: TalkActivity.speaking,
      entries: [TalkEntry(9, TalkEntryKind.voice, long)],
    );
    await pump(tester);
    expect(tester.getSize(paper), size);
    expect(
      tester.getRect(says(long)).bottom,
      lessThanOrEqualTo(tester.getRect(bar).bottom),
    );
    final name = tester.getRect(says('Voice AI '));
    expect(name.top, greaterThan(tester.getRect(bar).top));
    expect(name.bottom, lessThan(tester.getRect(bar).center.dy + 1));
    expect(name.right, lessThanOrEqualTo(tester.getRect(says(long)).left));
    expect(tester.takeException(), isNull);

    // The canvas stays open, and the panel under it is gone.
    await tap(tester, find.byTooltip('End'));
    expect(gateway.talkCalls.last, 'end');
    expect(paper, findsOneWidget);
    expect(bar, findsNothing);
    await tap(tester, find.byTooltip('Close'));
    expect(title, findsNothing);
    expect(find.byKey(const ValueKey('message-composer')), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('one that ends by itself leaves the canvas open', (tester) async {
    final gateway = await open(tester);
    await tap(tester, openCanvas);
    await draw(tester, across);
    const why = 'The discussion ended because it was quiet.';
    gateway.tell(phase: TalkPhase.over, why: why);
    await pump(tester);
    expect(paper, findsOneWidget);
    expect(bar, findsNothing);
    expect(ids(tester), ['1']);
    await tap(tester, find.byTooltip('Close'));
    expect(find.text(why), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('the voice AI draws, whether the canvas is open or not', (
    tester,
  ) async {
    final gateway = await open(tester);
    expect((await seen(tester, gateway))['things'], isEmpty);
    gateway.tell(
      activity: TalkActivity.drawing,
      entries: [...talked, drawing(isDone: false)],
    );
    await voiceDraws(tester, gateway, [_box]);
    expect(find.text('The voice AI is drawing'), findsOneWidget);
    expect(find.text('Drawing'), findsOneWidget);

    // Opened in between.
    await tester.tap(picture);
    await pump(tester);
    expect(ids(tester), ['v1']);
    expect(find.text('The voice AI is drawing'), findsOneWidget);
    expect(takeBack, findsNothing);
    await voiceDraws(tester, gateway, [_arrow]);
    expect(gateway.talkCanvas!.finish(), (drawn: 2, out: 0));
    gateway.tell(entries: [...talked, drawing(out: 1)]);
    await pump(tester);
    expect(ids(tester), ['v1', 'v2']);
    expect(find.text('The voice AI drew 2 things'), findsOneWidget);

    // The owner's step back doesn't take the voice AI's things.
    await draw(tester, across);
    expect(ids(tester), ['v1', 'v2', '1']);
    await tap(tester, find.byTooltip('One step back'));
    expect(ids(tester), ['v1', 'v2']);
    await draw(tester, across);
    await tap(tester, takeBack);
    expect(ids(tester), ['2']);
    expect(takeBack, findsNothing);
    await tap(tester, find.byTooltip('One step back'));
    expect(ids(tester), ['v1', 'v2', '2']);
    await tap(tester, find.byTooltip('Close'));
    expect(
      find.text('The voice AI drew 6 things. 1 change didn’t fit.'),
      findsOneWidget,
    );
    await close(tester, gateway);
  });

  testWidgets('only the newest drawing has the card', (tester) async {
    final gateway = await open(tester);
    await voiceDraws(tester, gateway, [_box]);
    gateway.talkCanvas!.finish();
    gateway.tell(entries: [drawing(), ...talked, drawing(id: 21)]);
    await pump(tester);
    expect(picture, findsOneWidget);
    expect(find.text('The voice AI drew 6 things'), findsOneWidget);
    expect(
      find.textContaining('Drew on the canvas', skipOffstage: false),
      findsOneWidget,
    );

    // An empty canvas has nothing to show.
    await tap(tester, picture);
    await tap(tester, find.byTooltip('Clear'));
    await tap(tester, find.byTooltip('Close'));
    expect(picture, findsNothing);
    expect(find.textContaining('Drew on the canvas'), findsWidgets);
    await close(tester, gateway);
  });

  testWidgets('a message goes with the canvas, or without', (tester) async {
    final gateway = await open(tester);
    await tap(tester, openCanvas);
    await draw(tester, across);
    await tap(tester, find.byTooltip('Close'));
    void show(TalkCardState state, {bool hasCanvas = true}) => gateway.tell(
      activity: TalkActivity.confirming,
      entries: [
        ...talked,
        TalkEntry(
          8,
          TalkEntryKind.card,
          work,
          card: state,
          hasCanvas: hasCanvas,
        ),
      ],
    );
    show(TalkCardState.open);
    await pump(tester);
    final leaveOut = find.text('Leave It Out');
    expect(picture, findsOneWidget);
    expect(find.text('With the canvas'), findsOneWidget);
    await tester.ensureVisible(leaveOut);
    gateway.talkCalls.clear();
    await tap(tester, leaveOut);
    expect(gateway.talkCalls, ['leave out']);
    expect(paper, findsNothing);
    show(TalkCardState.open, hasCanvas: false);
    await pump(tester);
    expect(picture, findsNothing);
    expect(find.text('With the canvas'), findsNothing);

    show(TalkCardState.open);
    await pump(tester);
    await tester.ensureVisible(picture);
    await tap(tester, picture);
    expect(paper, findsOneWidget);
    await tap(tester, find.byTooltip('Close'));

    // While the owner writes only the words say so.
    await tester.ensureVisible(find.text('Edit'));
    await tap(tester, find.text('Edit'));
    expect(picture, findsNothing);
    expect(find.textContaining('With the canvas'), findsOneWidget);
    show(TalkCardState.sent);
    await pump(tester);
    expect(find.text('Sent to Claude'), findsOneWidget);
    expect(picture, findsNothing);
    expect(find.textContaining('With the canvas'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('what it sends are the canvas’s two files', (tester) async {
    final gateway = await open(tester);
    await tap(tester, openCanvas);
    await draw(tester, across);
    expect(canvas(tester).isUnseen, isTrue);
    final files = await tester.runAsync(gateway.talkCanvas!.files);
    expect(files, [for (final file in gateway.made.keys) file.id]);
    expect(
      [for (final file in gateway.made.keys) file.name],
      [canvasPicture, canvasList],
    );
    final MapEntry(value: list) = gateway.made.entries.last;
    expect(
      (jsonDecode(utf8.decode(list)) as Map<String, Object?>)['things'],
      hasLength(1),
    );
    expect(canvas(tester).isUnseen, isFalse);

    // They stay the canvas's when Atem can't take them.
    gateway.addRefusal = 'Files can’t be sent now.';
    await draw(tester, across);
    await expectLater(
      tester.runAsync(gateway.talkCanvas!.files),
      completion(isNull),
    );
    expect(tester.takeException(), isA<GatewayFailure>());
    expect(canvas(tester).isUnseen, isTrue);
    await close(tester, gateway);
  });

  testWidgets('it sees a picture only of what the owner drew by hand', (
    tester,
  ) async {
    final gateway = await open(tester);
    await voiceDraws(tester, gateway, [_box]);
    gateway.talkCanvas!.finish();
    var canvas = await seen(tester, gateway);
    expect(canvas['picture'], isNull);
    expect(canvas['things'], hasLength(1));

    await tap(tester, openCanvas);
    await draw(tester, across);
    canvas = await seen(tester, gateway);
    expect(canvas['things'], hasLength(2));
    final bytes = base64Decode(canvas['picture']! as String);
    final image = await tester.runAsync(
      () async =>
          (await (await ui.instantiateImageCodec(bytes)).getNextFrame()).image,
    );
    expect(image!.width, 800);
    await close(tester, gateway);
  });

  for (final (size, text) in const [
    (Size(320, 568), 1.0),
    (Size(320, 568), 3.0),
    (Size(390, 844), 1.0),
    (Size(568, 320), 1.0),
    (Size(568, 320), 2.0),
    (Size(844, 390), 1.0),
    (Size(667, 375), 2.0),
  ]) {
    testWidgets('fits ${size.width.round()}×${size.height.round()}, ×$text', (
      tester,
    ) async {
      final gateway = await open(tester, size: size, text: text);
      expect(tester.takeException(), isNull);
      // What the voice AI is told is the paper this phone opens.
      final told = (await seen(tester, gateway))['canvas']! as String;
      final high = double.parse(
        RegExp(r'and (\d+) high').firstMatch(told)![1]!,
      );
      await tap(tester, openCanvas);
      expect(tester.takeException(), isNull);
      final Size(:width, :height) = tester.getSize(paper);
      expect(high, closeTo(1000 * height / width, 40));
      expect(tester.getRect(bar).left, closeTo(tester.getRect(paper).left, 2));
      for (final name in ['Mute', 'End']) {
        expect(
          find
              .descendant(of: bar, matching: find.byTooltip(name))
              .hitTestable(),
          findsOneWidget,
        );
      }

      await voiceDraws(tester, gateway, [_box, _arrow]);
      gateway.talkCanvas!.finish();
      await pump(tester);
      expect(tester.takeException(), isNull);
      expect(takeBack.hitTestable(), findsOneWidget);
      expect(tester.getSize(paper).height, greaterThan(60));
      await tap(tester, find.byTooltip('Close'));
      gateway.tell(
        activity: TalkActivity.confirming,
        entries: [
          ...talked,
          drawing(),
          const TalkEntry(
            21,
            TalkEntryKind.card,
            work,
            card: TalkCardState.open,
            hasCanvas: true,
          ),
        ],
      );
      await pump(tester);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Leave It Out'));
      await pump(tester);
      expect(
        tester.getRect(find.text('Leave It Out')).right,
        lessThanOrEqualTo(size.width),
      );
      await close(tester, gateway);
    });
  }

  test('what a drawing did, in words', () {
    expect(
      [
        for (final block in const [
          (things: 1, out: 0),
          (things: 5, out: 1),
          (things: 0, out: 0),
          (things: 0, out: 3),
        ])
          drew('Claude', block),
      ],
      [
        'Claude drew 1 thing',
        'Claude drew 5 things. 1 change didn’t fit.',
        // It only took things away.
        'Claude changed the canvas',
        '3 changes didn’t fit.',
      ],
    );
  });
}
