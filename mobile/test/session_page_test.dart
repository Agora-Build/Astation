import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/canvas.dart';
import 'package:astation_mobile/src/canvas_session.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/session.dart';
import 'package:astation_mobile/src/shared_canvas.dart';
import 'package:astation_mobile/src/welcome.dart';
import 'package:astation_mobile/src/workspace.dart';
import 'package:flutter/material.dart' hide Ink;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'support/session.dart';

/// The pages of a session.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    for (final font in const ['PlexSans', 'PlexSerif']) {
      await (FontLoader(
        font,
      )..addFont(rootBundle.load('assets/fonts/$font.ttf'))).load();
    }
  });

  final plus = find.byKey(const ValueKey('chats-new'));
  final paper = find.byKey(const ValueKey('paper'));
  final bar = find.byKey(const ValueKey('talk-pill'));
  final canvasButton = find.text('Canvas');

  // The small bar of a session never settles.
  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> tap(WidgetTester tester, Finder at) async {
    await tester.tap(at);
    await pump(tester);
  }

  OpenSession sessionOf(WidgetTester tester) => tester
      .widget<ChatsHome>(find.byType(ChatsHome, skipOffstage: false))
      .controller
      .session;

  /// The list of chats.
  Future<PreviewGateway> open(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double text = 1,
    FakeViewPadding? covered,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = text;
    if (covered != null) {
      tester.view.padding = tester.view.viewPadding = covered;
    }
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> choose(WidgetTester tester, String what) async {
    await tap(tester, plus);
    await tap(tester, find.text(what));
  }

  /// A session of this phone's that has begun.
  Future<PreviewGateway> start(
    WidgetTester tester, {
    List<SessionPerson> people = const [mina, tom],
    Size size = const Size(390, 844),
    double text = 1,
    FakeViewPadding? covered,
  }) async {
    final gateway = await open(
      tester,
      size: size,
      text: text,
      covered: covered,
    );
    await choose(tester, 'New Session');
    gateway.tellSession(people: people);
    await pump(tester);
    return gateway;
  }

  /// Somebody else's, as Mina, where Tom is already.
  Future<PreviewGateway> join(
    WidgetTester tester, {
    bool hasVoiceAI = false,
    List<SessionWords> words = const [],
    int? screen,
    int? keeper = 1201,
  }) async {
    final gateway = await open(tester);
    await choose(tester, 'Join Session…');
    await tester.enterText(
      find.byType(TextField).first,
      'https://agora.build/stoa/j/q8ZtV4mKx7bN2',
    );
    await tester.enterText(find.byType(TextField).last, 'Mina');
    await pump(tester);
    await tap(tester, find.widgetWithText(FilledButton, 'Join'));
    gateway.tellSession(
      isGuest: true,
      hasVoiceAI: hasVoiceAI,
      words: words,
      screen: screen,
      people: [lee, tom],
      canvas: livePlace(1303, keeper: keeper),
    );
    await pump(tester);
    return gateway;
  }

  Future<void> close(WidgetTester tester, PreviewGateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  /// What Lee's device sends of his canvas.
  void leeKeeps(WidgetTester tester, PreviewGateway gateway) {
    final net = gateway.signaling;
    final canvas = ChatCanvas()
      ..height = 1400
      ..draw([
        {
          ...{'do': 'add', 'id': '1', 'kind': 'box'},
          ...{'x': 100, 'y': 100, 'w': 300, 'h': 300},
        },
      ], Author.owner)
      ..drawTogether();
    final keeper = CanvasKeeper(
      livePlace(1201),
      canvas,
      line: net.wire(),
      drew: (_, _) {},
      now: () => net.now,
    );
    canvas.onChange = keeper.changed;
    net
      ..ticks.add(keeper.tick)
      ..run(2);
  }

  Future<void> drawLine(WidgetTester tester, Offset from, Offset by) async {
    final at = tester.getTopLeft(paper) + from;
    final finger = await tester.startGesture(at);
    for (var i = 1; i <= 5; i++) {
      await finger.moveTo(at + by * (i / 5));
    }
    await finger.up();
    await pump(tester);
  }

  testWidgets('New Session', (tester) async {
    final gateway = await open(tester);
    await tap(tester, plus);
    expect(find.text('New Agent'), findsOneWidget);
    await tap(tester, find.text('New Session'));
    expect(gateway.sessionCalls, ['find']);
    expect(find.text('Starting…'), findsOneWidget);
    expect(find.byTooltip('Close'), findsOneWidget);

    gateway.tellSession();
    await pump(tester);
    expect(find.text('You'), findsNWidgets(2));
    gateway.tellSession(people: [mina, tom], speaking: {mina.id});
    await pump(tester);
    expect(find.text('Mina'), findsNWidgets(2));
    expect(find.text('M'), findsOneWidget);
    final speaks = find
        .bySemanticsLabel('Mina')
        .evaluate()
        .where((face) => face.renderObject!.debugSemantics?.value == 'speaks');
    expect(speaks, hasLength(1));

    await tap(tester, find.byTooltip('Take Tom out'));
    expect(gateway.sessionCalls.last, 'takeOutOfSession 1302');
    await tap(tester, find.text('Mute'));
    expect(gateway.sessionCalls.last, 'muteSession true');
    gateway.tellSession(people: [mina], muted: true);
    await pump(tester);
    expect(find.text('Unmute'), findsOneWidget);

    await tap(tester, find.text('Add people'));
    expect(gateway.sessionCalls.last, 'addSessionPeople');
    expect(find.text('Making a link…'), findsOneWidget);
    gateway.tellSession(
      people: [mina],
      muted: true,
      link: 'https://agora.build/stoa/j/q8ZtV4mKx7bN2',
    );
    await pump(tester);
    expect(
      find.text(
        'Anyone with the link can join until this session ends. They need no '
        'account.',
      ),
      findsOneWidget,
    );
    await tap(tester, find.text('Share…'));
    expect(gateway.shared, ['https://agora.build/stoa/j/q8ZtV4mKx7bN2']);
    await tap(tester, find.text('Turn link off'));
    expect(gateway.sessionCalls.last, 'turnSessionLinkOff');
    expect(find.text('Share…'), findsNothing);

    await tap(tester, find.text('End'));
    expect(find.text('End the session for everybody?'), findsOneWidget);
    expect(find.text('Leave on This Phone Only'), findsNothing);
    await tap(tester, find.text('Cancel'));
    expect(gateway.sessionCalls, isNot(contains('endSession')));
    await tap(tester, find.text('End'));
    await tap(tester, find.text('End Session'));
    expect(gateway.sessionCalls.last, 'endSession');
    await tester.pumpAndSettle();
    expect(plus, findsOneWidget);
    expect(bar, findsNothing);
    await close(tester, gateway);
  });

  testWidgets('no more than eight', (tester) async {
    final gateway = await start(
      tester,
      people: [
        for (var i = 0; i < 7; i++)
          (id: 1301 + i, name: 'P$i', isOwner: false, place: i),
      ],
    );
    await tester.dragUntilVisible(
      find.text('Add people'),
      find.text('P1').first,
      const Offset(-100, 0),
    );
    final add = tester.widget<TextButton>(
      find.ancestor(
        of: find.text('Add people'),
        matching: find.bySubtype<TextButton>(),
      ),
    );
    expect(add.onPressed, isNull);
    await close(tester, gateway);
  });

  testWidgets('everybody draws', (tester) async {
    final gateway = await start(tester);
    expect(paper, findsNothing);
    await tap(tester, canvasButton);
    expect(find.text('Draw here'), findsOneWidget);
    // It was made as large as it is here.
    final sheet = tester.getSize(paper);
    expect(sheet.width, closeTo(390, 1));

    final net = gateway.signaling;
    final guest = CanvasFollower(
      livePlace(mina.id),
      line: net.wire(),
      changed: () {},
      now: () => net.now,
    );
    net.run(1);
    await drawLine(tester, const Offset(60, 60), const Offset(100, 0));
    net.run(1);
    expect(guest.sheet?.things.single.kind, ThingKind.line);
    guest.change(
      guest.sheet!.copy()..draw([
        {
          ...{'do': 'add', 'id': '1301-a', 'kind': 'circle', 'ink': 'green'},
          ...{'x': 400, 'y': 400, 'w': 200, 'h': 200},
        },
      ], Author.guest(mina.id)),
    );
    net.run(1);
    await pump(tester);
    expect(
      find.descendant(
        of: find.byType(CanvasNames),
        matching: find.text('Mina'),
      ),
      findsOneWidget,
    );
    expect(find.byType(InkDot), findsNWidgets(2));
    expect(find.text('Draw here'), findsNothing);

    await tester.runAsync(
      () async => tester.tap(find.byTooltip('Save as a picture')),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    final (name, picture) = gateway.savedPictures.single;
    expect(name, 'Canvas.png');
    expect(picture.sublist(1, 4), 'PNG'.codeUnits);

    // Words that are typed are there for the others when the canvas goes.
    await tap(tester, find.byTooltip('Text'));
    await tester.tapAt(tester.getTopLeft(paper) + const Offset(60, 300));
    await pump(tester);
    expect(canvasButton, findsNothing);
    await tester.enterText(find.byType(TextField), 'Bigger?');
    gateway.tellSession(people: [mina, tom], sharesScreen: true);
    await pump(tester);
    expect(paper, findsNothing);
    net.run(1);
    expect(guest.sheet?.things.last.words, 'Bigger?');
    expect(find.text('Your screen. The others see it.'), findsOneWidget);

    await tap(tester, find.text('Stop'));
    expect(gateway.sessionCalls.last, 'stopSessionScreen');
    await tap(tester, canvasButton);
    await tap(tester, find.byTooltip('Clear'));
    net.run(1);
    expect(guest.sheet?.things, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('a guest draws only on what is their own', (tester) async {
    final gateway = await join(tester);
    expect(
      gateway.sessions.single.door,
      const SessionDoor.join('q8ZtV4mKx7bN2', 'Mina'),
    );
    expect(find.text('Add people'), findsNothing);
    expect(find.text('Share Screen'), findsNothing);
    expect(find.byTooltip('Take Tom out'), findsNothing);
    await tap(tester, canvasButton);
    // Lee's canvas isn't here yet.
    expect(find.text('Draw here'), findsNothing);
    expect(
      tester
          .widget<IconButton>(
            find.ancestor(
              of: find.byTooltip('Red pen'),
              matching: find.byType(IconButton),
            ),
          )
          .onPressed,
      isNull,
    );
    await drawLine(tester, const Offset(60, 200), const Offset(100, 0));
    leeKeeps(tester, gateway);
    await pump(tester);
    final canvas = sessionOf(tester).canvas!;
    expect(canvas.things.map((thing) => thing.id), ['1']);

    expect(find.byTooltip('Clear'), findsNothing);
    expect(find.byTooltip('Blue pen'), findsOneWidget);
    await drawLine(tester, const Offset(60, 200), const Offset(100, 0));
    final own = canvas.things.last;
    expect(own.ink, Ink.blue, reason: 'the third guest’s own');

    // The box of Lee's can't be selected or wiped out, the own line can.
    final width = tester.getSize(paper).width;
    Offset at(Offset spot) => tester.getTopLeft(paper) + spot * (width / 1000);
    await tap(tester, find.byTooltip('Select'));
    await tester.tapAt(at(const Offset(250, 100)));
    await pump(tester);
    expect(find.byTooltip('Delete'), findsNothing);
    await tap(tester, find.byTooltip('Eraser'));
    await tester.tapAt(at(const Offset(250, 100)));
    await pump(tester);
    expect(canvas.things, hasLength(2));
    await tester.tapAt(at(own.points[1]));
    await pump(tester);
    expect(canvas.things.map((thing) => thing.id), ['1']);

    // Lee's device is away.
    gateway.tellSession(
      isGuest: true,
      people: [tom],
      canvas: livePlace(1303, keeper: null),
    );
    await pump(tester);
    expect(find.text('Drawing waits until Lee is back.'), findsOneWidget);
    await tap(tester, find.text('Leave'));
    expect(gateway.sessionCalls.last, 'endSession');
    await tester.pumpAndSettle();
    expect(plus, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a guest sees the screen and reads the words', (tester) async {
    final gateway = await join(
      tester,
      hasVoiceAI: true,
      screen: lee.id,
      words: const [
        (
          id: 1,
          by: SessionSpeaker.person,
          name: 'Lee',
          text: 'I’m drawing where the red message should go.',
        ),
        (id: 2, by: SessionSpeaker.me, name: '', text: 'Make it wider.'),
        (id: 3, by: SessionSpeaker.voiceAI, name: '', text: 'I wrote it down.'),
      ],
    );
    expect(find.byKey(const ValueKey('screen')), findsOneWidget);
    expect(find.text('Lee’s screen'), findsOneWidget);
    expect(find.text('Make it wider.'), findsOneWidget);
    await tap(tester, find.text('Screen'));
    expect(find.byKey(const ValueKey('screen')), findsNothing);
    expect(find.text('Voice AI'), findsNWidgets(3));
    await tap(tester, canvasButton);
    expect(find.text('Make it wider.'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('a guest asks to talk to the voice AI', (tester) async {
    final gateway = await join(tester, hasVoiceAI: true);
    final ask = find.text('Ask to Talk to It');
    Future<void> tell({
      int? hears,
      bool asks = false,
      bool wasRefused = false,
      bool hasVoiceAI = true,
      bool isGuest = true,
    }) async {
      gateway.tellSession(
        isGuest: isGuest,
        hasVoiceAI: hasVoiceAI,
        hears: hears,
        asks: asks,
        wasRefused: wasRefused,
        people: [lee, tom],
      );
      await pump(tester);
    }

    expect(find.text('The voice AI isn’t here right now.'), findsOneWidget);
    expect(ask, findsNothing);
    for (final (hears, asks, wasRefused, line, button, call) in [
      (
        lee.id,
        false,
        false,
        'The voice AI hears Lee.',
        'Ask to Talk to It',
        true,
      ),
      (
        lee.id,
        true,
        false,
        'You asked to talk to the voice AI. Lee decides.',
        'Cancel',
        false,
      ),
      (lee.id, false, true, 'Lee said not now.', 'Ask to Talk to It', true),
      (
        1303,
        false,
        false,
        'The voice AI hears you. So do the others.',
        'Done',
        false,
      ),
      (
        tom.id,
        false,
        false,
        'The voice AI hears Tom.',
        'Ask to Talk to It',
        true,
      ),
    ]) {
      await tell(hears: hears, asks: asks, wasRefused: wasRefused);
      expect(find.text(line), findsOneWidget);
      await tap(tester, find.text(button));
      expect(gateway.sessionCalls.last, 'askInSession $call');
    }
    // Also over the canvas.
    await tap(tester, canvasButton);
    expect(find.text('The voice AI hears Tom.'), findsOneWidget);

    await tell(hasVoiceAI: false);
    expect(find.textContaining('The voice AI'), findsNothing);
    await tell(hears: lee.id, isGuest: false);
    expect(find.textContaining('The voice AI'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('the form', (tester) async {
    final gateway = await open(tester);
    await choose(tester, 'Join Session…');
    final joins = find.widgetWithText(FilledButton, 'Join');
    bool can() => tester.widget<FilledButton>(joins).onPressed != null;
    expect(find.text('Join a session'), findsOneWidget);
    expect(
      find.textContaining(
        'The voice AI hears one person at a time. You can ask to talk to it.',
      ),
      findsOneWidget,
    );
    expect(can(), isFalse);
    await tester.enterText(find.byType(TextField).first, 'hello');
    await pump(tester);
    expect(find.text('This isn’t the link of a session.'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'q8ZtV4mKx7bN2');
    await pump(tester);
    expect(find.text('This isn’t the link of a session.'), findsNothing);
    // The account's name stands there.
    expect(can(), isTrue);
    await tap(tester, find.text('Start with my microphone on'));
    await tap(tester, joins);
    expect(gateway.sessions.single.muted, isTrue);
    gateway.tellSession(
      phase: SessionPhase.over,
      why: 'The session is full. Up to 8 people can be in it.',
      isGuest: true,
      session: '',
    );
    await pump(tester);
    expect(
      find.text('The session is full. Up to 8 people can be in it.'),
      findsOneWidget,
    );
    expect(can(), isTrue);
    await tap(tester, find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Join a session'), findsNothing);
    await close(tester, gateway);
  });

  group('a link', () {
    const link = 'astation://stoa/j/q8ZtV4mKx7bN2';
    final form = find.text('Join a session');
    String field(WidgetTester tester, Finder at) =>
        tester.widget<TextField>(at).controller!.text;
    Future<void> follow(WidgetTester tester, String link) async {
      await tester.binding.handlePushRoute(link);
      await pump(tester);
    }

    testWidgets('fills in the form and joins nothing', (tester) async {
      final gateway = await open(tester);
      gateway.lastSessionName = 'Noor';
      for (final other in ['astation://stoa/x', 'astation://', '/chats']) {
        await follow(tester, other);
      }
      expect(form, findsNothing);

      await follow(tester, link);
      expect(form, findsOneWidget);
      expect(field(tester, find.byType(TextField).first), link);
      expect(field(tester, find.byType(TextField).last), 'Noor');
      expect(gateway.sessions, isEmpty);
      // Another one while the form is open.
      await follow(tester, '${link}Zz');
      expect(form, findsOneWidget);
      expect(field(tester, find.byType(TextField).first), '${link}Zz');

      await tap(tester, find.widgetWithText(FilledButton, 'Join'));
      expect(
        gateway.sessions.single.door,
        const SessionDoor.join('q8ZtV4mKx7bN2Zz', 'Noor'),
      );
      await close(tester, gateway);
    });

    testWidgets('waits while one is in a session', (tester) async {
      final gateway = await start(tester);
      await tap(tester, find.byTooltip('Make it small'));
      await follow(tester, link);
      expect(form, findsNothing);
      expect(
        find.text(
          'You’re in a session already. Leave it first, then open the link '
          'again.',
        ),
        findsOneWidget,
      );
      expect(gateway.sessions, hasLength(1));
      await tester.pump(const Duration(seconds: 8));
      await close(tester, gateway);
    });

    testWidgets('starts the app, and needs no account', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.defaultRouteNameTestValue = link;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      final gateway = PreviewGateway();
      await tester.pumpWidget(AstationApp(gateway: gateway));
      await pump(tester);
      expect(tester.takeException(), isNull);
      expect(field(tester, find.byType(TextField).first), link);
      expect(field(tester, find.byType(TextField).last), isEmpty);
      await tester.enterText(find.byType(TextField).last, 'Noor');
      await pump(tester);
      await tap(tester, find.widgetWithText(FilledButton, 'Join'));
      gateway.tellSession(isGuest: true, people: [lee, mina]);
      await pump(tester);
      expect(find.text('Lee'), findsWidgets);

      // The welcome page has the small bar.
      await tap(tester, find.byTooltip('Make it small'));
      expect(find.byType(WelcomeScreen), findsOneWidget);
      await tap(tester, find.text('With 2 others'));
      expect(find.text('Lee'), findsWidgets);
      await tap(tester, find.byTooltip('Make it small'));
      await tap(tester, find.byTooltip('Leave'));
      expect(gateway.sessionCalls.last, 'endSession');
      expect(bar, findsNothing);
      await close(tester, gateway);
    });
  });

  testWidgets('one that is open already', (tester) async {
    final gateway = await open(tester);
    gateway.openSession = (session: 'd0', voiceAI: false, people: 2);
    await choose(tester, 'New Session');
    expect(find.text('You already have a session open.'), findsOneWidget);
    expect(
      find.text('2 people are in it. You can have one at a time.'),
      findsOneWidget,
    );
    await tap(tester, find.text('Open It'));
    expect(gateway.sessions.single.door, const SessionDoor.open('d0'));
    gateway.tellSession(
      session: 'd0',
      people: const [(id: 1202, name: 'Lee', isOwner: true, place: 0)],
    );
    await pump(tester);
    await tap(tester, find.text('End'));
    await tap(tester, find.text('Leave on This Phone Only'));
    expect(gateway.sessionCalls.last, 'leaveSession');
    await tester.pumpAndSettle();

    await choose(tester, 'New Session');
    await tap(tester, find.text('End It and Start a New One'));
    expect(gateway.sessionCalls.sublist(2), ['find', 'end d0']);
    expect(gateway.sessions.last.door, const SessionDoor.start());
    await close(tester, gateway);
  });

  testWidgets('made small, it goes on', (tester) async {
    final gateway = await start(tester);
    await tap(tester, canvasButton);
    await tap(tester, find.byTooltip('Make it small'));
    expect(paper, findsNothing);
    Finder on(String words) =>
        find.descendant(of: bar, matching: find.text(words));
    expect(on('With 2 others'), findsOneWidget);
    expect(find.byTooltip('Hide'), findsNothing);
    expect(gateway.sessionCalls, ['find']);

    gateway.tellSession(people: [mina], sharesScreen: true);
    await pump(tester);
    expect(on('With 1 other'), findsOneWidget);
    expect(on('Sharing your screen'), findsOneWidget);
    await tap(tester, find.byTooltip('Mute'));
    expect(gateway.sessionCalls.last, 'muteSession true');

    // In a chat too.
    await tester.tap(find.text('Relay reliability').last);
    await pump(tester);
    expect(on('With 1 other'), findsOneWidget);
    await tap(tester, on('With 1 other'));
    expect(find.text('Your screen. The others see it.'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await pump(tester);
    expect(on('With 1 other'), findsOneWidget);

    gateway.tellSession(
      phase: SessionPhase.over,
      why: 'The connection to the session was lost.',
      isLost: true,
    );
    await pump(tester);
    expect(on('The session ended'), findsOneWidget);
    await tap(tester, find.byTooltip('Make it large'));
    expect(
      find.text('The connection to the session was lost.'),
      findsOneWidget,
    );
    expect(find.text('Join Again'), findsNothing);
    await tap(tester, find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(bar, findsNothing);
    await close(tester, gateway);
  });

  testWidgets('it turns as the chat’s canvas does', (tester) async {
    final turns = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemChrome.setPreferredOrientations') {
          turns.add(call.arguments);
        }
        return null;
      },
    );
    final gateway = await start(tester);
    expect(find.byTooltip('Turn the canvas'), findsNothing);
    await tap(tester, canvasButton);
    await tap(tester, find.byTooltip('Turn the canvas'));
    expect(turns.single, [
      'DeviceOrientation.landscapeLeft',
      'DeviceOrientation.landscapeRight',
    ]);
    tester.view.physicalSize = const Size(844, 390);
    await pump(tester);
    // All of it stands beside the paper.
    final sheet = tester.getRect(paper);
    for (final button in ['Mute', 'End', 'Canvas', 'Share Screen']) {
      expect(tester.getRect(find.byTooltip(button)).right, lessThan(60));
    }
    expect(tester.getRect(find.byTooltip('Emoji')).left, greaterThan(750));
    expect(sheet.bottom, lessThanOrEqualTo(390));
    await tap(tester, find.byTooltip('Canvas'));
    expect(turns.sublist(1), [
      ['DeviceOrientation.portraitUp'],
      <Object?>[],
    ]);
    await close(tester, gateway);
  });

  for (final (size, text, keyboard) in const [
    (Size(390, 844), 1.0, 336.0),
    (Size(320, 568), 2.0, 260.0),
    (Size(667, 375), 1.0, 200.0),
    (Size(568, 320), 2.0, 180.0),
  ]) {
    testWidgets(
      'nothing overflows at ${size.width.round()}×${size.height.round()}, '
      'text ×$text',
      (tester) async {
        final gateway = await open(tester, size: size, text: text);
        void clean() => expect(tester.takeException(), isNull);
        gateway.openSession = (session: 'd0', voiceAI: false, people: 2);
        await tester.ensureVisible(plus);
        await choose(tester, 'New Session');
        clean();
        await tester.ensureVisible(find.text('Open It'));
        await tap(tester, find.text('Open It'));
        final crowd = [
          for (var i = 0; i < 7; i++)
            (
              id: 1301 + i,
              name: i == 2 ? 'Somebody with a long name' : 'Guest $i',
              isOwner: false,
              place: i,
            ),
        ];
        void tellAll({bool shares = false}) => gateway.tellSession(
          people: crowd,
          speaking: {1201, 1303},
          hasVoiceAI: true,
          sharesScreen: shares,
          trouble: 'The voice channel’s login couldn’t be renewed. Try again.',
        );
        tellAll();
        await pump(tester);
        clean();
        tellAll(shares: true);
        await pump(tester);
        clean();
        for (final (hears, asks) in [(1201, true), (1303, false)]) {
          gateway.tellSession(
            isGuest: true,
            me: 1309,
            hasVoiceAI: true,
            hears: hears,
            asks: asks,
            people: crowd,
            trouble: 'Agora.Build can’t be reached. Try again.',
          );
          await pump(tester);
          clean();
        }
        tellAll(shares: true);
        await pump(tester);
        final turned = size.width > size.height;
        final button = turned ? find.byTooltip('Canvas') : canvasButton;
        await tap(tester, button);
        clean();
        gateway.signaling.wires.last.refused(true);
        await pump(tester);
        clean();
        gateway.signaling.wires.last.refused(false);
        await tap(tester, find.byTooltip('Line'));
        clean();
        await tester.ensureVisible(find.byTooltip('Emoji'));
        await tap(tester, find.byTooltip('Emoji'));
        clean();
        await tap(tester, find.byTooltip('Emoji'));
        await tester.ensureVisible(find.byTooltip('Text'));
        await tap(tester, find.byTooltip('Text'));
        await tester.tapAt(tester.getCenter(paper));
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await pump(tester);
        clean();
        await tester.enterText(find.byType(TextField), 'Hi');
        await tap(tester, find.text('Done'));
        tester.view.viewInsets = FakeViewPadding.zero;
        await pump(tester);
        clean();
        await tap(tester, find.byTooltip('Make it small'));
        clean();
        expect(bar, findsOneWidget);
        await close(tester, gateway);
      },
    );
  }

  testWidgets('the paper has the room there is', (tester) async {
    for (final (size, text, covered) in const [
      (Size(390, 844), 1.0, FakeViewPadding(top: 47, bottom: 34)),
      (Size(320, 568), 2.0, FakeViewPadding(top: 20)),
      (Size(844, 390), 1.0, FakeViewPadding(left: 47, right: 47, bottom: 21)),
    ]) {
      final gateway = await start(
        tester,
        size: size,
        text: text,
        covered: covered,
      );
      await tap(
        tester,
        size.width > size.height ? find.byTooltip('Canvas') : canvasButton,
      );
      final sheet = tester.getRect(paper);
      final room = tester.getRect(
        find.ancestor(of: paper, matching: find.byType(ClipRect)).first,
      );
      expect(sheet.width, closeTo(room.width, 2), reason: '$size');
      expect(sheet.height, closeTo(room.height, 2), reason: '$size');
      await close(tester, gateway);
      tester.view.reset();
      tester.platformDispatcher.clearAllTestValues();
    }
  });
}
