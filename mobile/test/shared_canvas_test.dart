import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/canvas.dart';
import 'package:astation_mobile/src/canvas_session.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/shared_canvas.dart';
import 'package:flutter/material.dart' hide Ink;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'support/signaling.dart';
import 'support/talk.dart';

const _owner = 1201, _other = 1202, _tom = 1301;

CanvasPlace _place(
  int uid, {
  int? keeper = _owner,
  String channel = 'c1',
  Set<int> owners = const {_owner},
}) => CanvasPlace(
  appId: 'app',
  uid: uid,
  channel: channel,
  key: 'key',
  token: 't',
  keeper: keeper,
  owners: owners,
);

/// The guest Tom, who draws circles.
class _Tom {
  _Tom(this.net)
    : follower = CanvasFollower(
        _place(_tom),
        line: net.wire(),
        changed: () {},
        now: () => net.now,
      );
  final MadeUpSignaling net;
  final CanvasFollower follower;

  List<String>? get ids =>
      follower.sheet?.things.map((thing) => thing.id).toList();

  void draw(String id, double x, {String ink = 'orange'}) {
    final sheet = follower.sheet!.copy()
      ..draw([
        {
          ...{'do': 'add', 'id': id, 'kind': 'circle', 'ink': ink},
          ...{'x': x, 'y': 340, 'w': 180, 'h': 160},
        },
      ], Author.guest(_tom));
    follower.change(sheet);
    net.run(1);
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await (FontLoader(
      'PlexSans',
    )..addFont(rootBundle.load('assets/fonts/PlexSans.ttf'))).load();
  });

  ChatCanvas paper([List<Object?> things = const []]) =>
      ChatCanvas.of((height: 1200, text: 40, things: things));
  const box = {
    ...{'id': 'b', 'kind': 'box', 'by': 'owner'},
    ...{'x': 100, 'y': 100, 'w': 300, 'h': 200},
  };
  List<String> ids(ChatCanvas canvas) => [
    for (final thing in canvas.things) thing.id,
  ];
  SharedCanvas sharedBy(MadeUpSignaling net) {
    final shared = SharedCanvas(net.wire, now: () => net.now);
    addTearDown(shared.dispose);
    return shared;
  }

  test('the phone that keeps it has all of it on its canvas', () {
    final net = MadeUpSignaling(), shared = sharedBy(net), tom = _Tom(net);
    final canvas = paper([box]);
    shared.draw(_place(_owner), canvas);
    net.run(1);
    expect((canvas.isShared, shared.canvas), (true, canvas));
    expect(tom.ids, ['b']);

    tom.draw('1301-a', 500);
    expect(ids(canvas), ['b', '1301-a']);
    expect(shared.newest, {Author.guest(_tom): '1301-a'});
    canvas.put(
      Thing(
        canvas.newId(),
        ThingKind.box,
        place: const Rect.fromLTWH(9, 9, 99, 99),
      ),
    );
    net.run(1);
    expect(tom.ids, ['b', '1301-a', '1']);
    // A step back is about the owner's own steps.
    canvas.goBack();
    net.run(1);
    expect(tom.ids, ['b', '1301-a']);
    canvas
      ..drawForVoice([
        {
          'do': 'add',
          'kind': 'words',
          'id': 'w1',
          'x': 500,
          'y': 20,
          'words': 'Lower',
        },
      ])
      ..endForVoice();
    net.run(1);
    expect(tom.ids, ['b', '1301-a', 'w1']);
    expect(tom.follower.sheet!.get('w1')!.by, Author.voice);
    expect(shared.newest[Author.voice], 'w1');

    shared.end();
    net.run(1);
    expect(tom.ids, isNull);
    expect((canvas.isShared, shared.canvas), (false, null));
    expect(shared.newest, isEmpty);
    expect(ids(canvas), ['b', '1301-a', 'w1'], reason: 'all of it stays');
    net.sent.clear();
    canvas.clear();
    net.run(1);
    expect(net.sent.whereType<DrawnMessage>(), isEmpty);
  });

  test('nobody gets another chat’s canvas by themselves', () {
    final net = MadeUpSignaling(), shared = sharedBy(net), tom = _Tom(net);
    shared.draw(_place(_owner), paper([box]));
    net.run(1);
    final other = paper([
      box,
      {...box, 'id': 'secret'},
    ]);
    shared.draw(_place(_owner), other);
    net.run(1);
    expect((tom.ids, shared.canvas, other.isShared), (null, null, false));
    shared.draw(_place(_owner), other);
    net.run(1);
    expect(tom.ids, ['b', 'secret'], reason: 'asked for');
  });

  test('one that another device keeps waits for it, and is kept after it', () {
    final net = MadeUpSignaling();
    const owners = {_owner, _other};
    final mac = sharedBy(net), phone = sharedBy(net);
    final there = paper([box]), here = paper()..join(_other, isOwner: true);
    phone.draw(_place(_other, owners: owners), here);
    expect(here.isWaiting, isTrue);
    mac.draw(_place(_owner, owners: owners), there);
    net.run(1);
    expect((here.isWaiting, here.isShared), (false, true));
    expect(ids(here), ['b']);
    final id = here.newId();
    expect(id, startsWith('o1202-'));
    here.put(
      Thing(id, ThingKind.box, place: const Rect.fromLTWH(9, 9, 99, 99)),
    );
    expect(ids(here), ['b', id], reason: 'at once');
    net.run(1);
    expect(ids(there), ['b', id]);

    // The Mac goes to sleep.
    net.wires.first.leave();
    phone.draw(_place(_other, keeper: null, owners: owners), here);
    expect(here.isWaiting, isTrue);
    phone.draw(_place(_other, keeper: _other, owners: owners), here);
    expect(here.isWaiting, isFalse);
    expect(ids(here), ['b', id]);
    here.erase('b');
    net.run(1);
    expect(ids(here), [id]);
  });

  test('a project without Signaling', () {
    final net = MadeUpSignaling(), shared = sharedBy(net);
    shared.draw(_place(_owner), paper());
    expect(shared.isRefused, isFalse);
    net.wires.single.refused(true);
    expect(shared.isRefused, isTrue);
    expect(shared.canvas, isNotNull);
    net.wires.single.refused(false);
    expect(shared.isRefused, isFalse);
    net.wires.single.refused(true);
    shared.end();
    expect(shared.isRefused, isFalse);
  });

  group('in a discussion', () {
    final board = find.byKey(const ValueKey('paper'));
    final together = find.widgetWithText(TextButton, 'Draw Together');
    final alone = find.widgetWithText(TextButton, 'Draw Alone');
    final onlyYou = find.text('Only you see this canvas');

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

    ChatCanvas canvas(WidgetTester tester) => tester
        .widget<ConversationPane>(
          find.byType(ConversationPane, skipOffstage: false),
        )
        .controller
        .earlier
        .canvas(PreviewGateway.claude);

    /// The canvas of a discussion that has begun.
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
      await tester.tap(find.byTooltip('Real-time discussion'));
      await tester.pumpAndSettle();
      await tap(tester, find.text('Allow and start'));
      gateway.tell();
      await pump(tester);
      await tap(tester, find.byTooltip('Canvas'));
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = text;
      await pump(tester);
      gateway.talkCalls.clear();
      return gateway;
    }

    Future<void> close(WidgetTester tester, PreviewGateway gateway) async {
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await gateway.dispose();
    }

    testWidgets('the owner decides who draws', (tester) async {
      final gateway = await open(tester), net = gateway.signaling;
      expect(onlyYou, findsNothing);
      expect(together, findsNothing, reason: 'nobody else can be there');
      gateway.tell(people: const [mina, tom]);
      await pump(tester);
      expect(onlyYou, findsOneWidget);
      final size = tester.getSize(board);
      await tap(tester, together);
      expect(gateway.talkCalls, contains('draw together'));
      gateway.tell(people: const [mina, tom], startsCanvas: true);
      await pump(tester);
      expect(tester.widget<TextButton>(together).onPressed, isNull);
      gateway.tell(
        people: const [mina, tom],
        canvasTrouble: 'Agora can’t be reached. Try again.',
      );
      await pump(tester);
      expect(find.text('Agora can’t be reached. Try again.'), findsOneWidget);
      expect(tester.widget<TextButton>(together).onPressed, isNotNull);

      final guest = _Tom(net);
      gateway.tell(people: const [mina, tom], canvas: _place(_owner));
      await pump(tester);
      net.run(1);
      await pump(tester);
      expect(guest.ids, isEmpty);
      expect(canvas(tester).isShared, isTrue);
      for (final name in const ['You', 'Mina', 'Tom', 'Voice AI']) {
        expect(find.text(name), findsWidgets, reason: name);
      }
      expect(
        tester.getSize(board).height,
        closeTo(size.height, .1),
        reason: 'the line is as high',
      );

      // His name stands at what he drew last, in its colour.
      final names = find.descendant(of: board, matching: find.text('Tom'));
      expect(names, findsNothing);
      guest.draw('1301-a', 200);
      await pump(tester);
      final sheet = tester.getRect(board);
      Offset at() => (tester.getTopLeft(names) - sheet.topLeft) / sheet.width;
      expect(at().dx, closeTo(.38, .03));
      expect(at().dy, closeTo(.42, .03));
      guest.draw('1301-b', 860);
      await pump(tester);
      expect(
        tester.getRect(names).right,
        lessThan(sheet.right),
        reason: 'none goes over the edge',
      );
      expect(find.text('Voice AI'), findsOneWidget);
      gateway.tell(
        people: const [mina, tom],
        canvas: _place(_owner),
        voiceAI: TalkVoiceAI.gone,
      );
      await pump(tester);
      expect(find.text('Voice AI'), findsNothing, reason: 'it is gone');

      net.wires.last.refused(true);
      await pump(tester);
      expect(find.text(SharedCanvas.refusal), findsOneWidget);
      net.wires.last.refused(false);
      await pump(tester);

      await tap(tester, alone);
      expect(gateway.talkCalls.last, 'draw alone');
      gateway.tell(people: const [mina, tom]);
      await pump(tester);
      net.run(1);
      expect(guest.ids, isNull);
      expect(onlyYou, findsOneWidget);
      expect(names, findsNothing);
      expect(canvas(tester).things, hasLength(2), reason: 'all of it stays');
      await close(tester, gateway);
    });

    testWidgets('a turned phone shows the same paper', (tester) async {
      final gateway = await open(tester);
      gateway.tell(people: const [tom]);
      await pump(tester);
      gateway.tell(people: const [tom], canvas: _place(_owner));
      await pump(tester);
      final height = canvas(tester).height;
      expect(tester.getSize(board).width, closeTo(390, .1));
      tester.view.physicalSize = const Size(844, 390);
      await pump(tester);
      expect(canvas(tester).height, height);
      final Size(width: wide, height: high) = tester.getSize(board);
      expect(high / wide * 1000, closeTo(height, .5));
      tester.view.physicalSize = const Size(390, 844);
      await pump(tester);
      expect(tester.getSize(board).width, closeTo(390, .1));

      // The end is the end for all.
      gateway.tell(phase: TalkPhase.over, why: 'The discussion ended.');
      await pump(tester);
      expect(canvas(tester).isShared, isFalse);
      await close(tester, gateway);
    });

    for (final (size, text) in const [
      (Size(390, 844), 1.0),
      (Size(320, 568), 2.0),
      (Size(844, 390), 1.0),
      (Size(568, 320), 2.0),
    ]) {
      testWidgets('its people fit '
          '${size.width.round()}×${size.height.round()}, ×$text', (
        tester,
      ) async {
        final gateway = await open(tester, size: size, text: text);
        final people = [
          for (var i = 1; i < 8; i++) (id: 1300 + i, name: 'Christina Lee $i'),
        ];
        gateway.tell(
          people: people,
          canvasTrouble: 'Agora.Build can’t be reached. Try again.',
        );
        await pump(tester);
        expect(tester.takeException(), isNull);
        expect(together.hitTestable(), findsOneWidget);
        gateway.tell(people: people, canvas: _place(_owner));
        await pump(tester);
        expect(tester.takeException(), isNull);
        expect(alone.hitTestable(), findsOneWidget);
        gateway.signaling.wires.last.refused(true);
        await pump(tester);
        expect(alone.hitTestable(), findsOneWidget);
        await close(tester, gateway);
      });
    }
  });
}
