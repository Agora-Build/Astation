import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:astation_mobile/src/canvas.dart';
import 'package:astation_mobile/src/canvas_session.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'support/session.dart';
import 'support/talk.dart' show NativeTalk;

/// The session this phone is in, as the Mac's `OpenSessionTests` have it.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await (FontLoader(
      'PlexSans',
    )..addFont(rootBundle.load('assets/fonts/PlexSans.ttf'))).load();
  });

  late PreviewGateway gateway;
  late WorkspaceController controller;
  late OpenSession open;
  ChatCanvas canvas() => open.canvas!;

  /// The timers and the answers of the made-up phone.
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  setUp(() async {
    gateway = PreviewGateway(signedIn: true);
    controller = WorkspaceController(gateway, now: () => gateway.signaling.now);
    await controller.start();
    open = controller.session..paper = 1400;
  });
  tearDown(() async {
    controller.dispose();
    await gateway.dispose();
  });

  Future<void> tell(void Function() tell) async {
    tell();
    await settle();
    await settle();
    gateway.signaling.run(1);
  }

  Future<void> start({List<SessionPerson> people = const []}) async {
    unawaited(open.start());
    open.show();
    await settle();
    await settle();
    await tell(() => gateway.tellSession(people: people));
  }

  CanvasFollower follower(int uid, {int keeper = 1201}) {
    final net = gateway.signaling;
    final one = CanvasFollower(
      livePlace(uid, keeper: keeper),
      line: net.wire(),
      changed: () {},
      now: () => net.now,
    );
    net.run(1);
    return one;
  }

  void draw(CanvasFollower who, String id, {String kind = 'circle'}) {
    final by = Author.guest(int.parse(id.split('-').first));
    who.change(
      who.sheet!.copy()..draw([
        {
          ...{'do': 'add', 'id': id, 'kind': kind},
          ...{'x': 40, 'y': 40, 'w': 80, 'h': 60},
        },
      ], by),
    );
    gateway.signaling.run(1);
  }

  Thing box(
    ChatCanvas canvas, [
    Rect place = const Rect.fromLTWH(9, 9, 99, 99),
  ]) => Thing(canvas.newId(), ThingKind.box, place: place);

  AgentTarget kept(String session) => AgentTarget(
    account: controller.snapshot!.account!.id,
    host: 'session',
    trustGeneration: 0,
    session: session,
    processGeneration: '',
  );
  List<Thing> keptThings(String session) =>
      controller.earlier.canvas(kept(session)).things;
  List<String> ids(ChatCanvas canvas) => [
    for (final thing in canvas.things) thing.id,
  ];

  test('a new one', () async {
    unawaited(open.start());
    expect(open.page, SessionPage.looking);
    open.show();
    await settle();
    await settle();
    expect(gateway.sessionCalls, ['find']);
    expect(gateway.sessions.single.door, const SessionDoor.start());
    expect(gateway.sessions.single.muted, isFalse);
    expect(open.page, SessionPage.session);
    expect(open.running.value, isTrue);
    expect(open.isOn, isFalse);
    expect(gateway.awakeFor, {open});

    await tell(() => gateway.tellSession());
    expect(open.isOn, isTrue);
    expect(open.stage, SessionStage.faces);
    expect(canvas().height, 1400);
    expect(canvas().isWaiting, isFalse);

    // The menu again changes nothing.
    await open.start();
    expect(gateway.sessionCalls, ['find']);
    expect(gateway.sessions, hasLength(1));

    // Nobody is in it and nothing is drawn, so there is nothing to ask.
    expect(open.question, isNull);
    open.end();
    expect(gateway.sessionCalls.last, 'endSession');
    expect(open.page, isNull);
    expect(open.shown, isFalse);
    expect(open.running.value, isFalse);
    expect(gateway.awakeFor, isEmpty);
  });

  test('the canvas is everybody’s from the start', () async {
    await start(people: [mina]);
    final guest = follower(mina.id);
    expect(guest.sheet?.things, isEmpty);
    canvas().put(box(canvas()));
    gateway.signaling.run(1);
    expect(guest.sheet?.things.single.id, startsWith('o1201-'));
    expect(guest.sheet?.things.single.by, Author.owner);
    draw(guest, '1301-a');
    expect(canvas().things.map((thing) => thing.by), [
      Author.owner,
      Author.guest(1301),
    ]);
    expect(open.shared.newest, {Author.guest(1301): '1301-a'});
    expect(keptThings('d1'), hasLength(2), reason: 'for a restart');

    // It says what goes away.
    expect(open.question, (
      title: 'End the session for everybody?',
      text: 'The canvas goes away with it. You can save it as a picture first.',
      canLeave: false,
    ));
    await tell(() => gateway.tellSession());
    expect(open.question?.title, 'End the session?');
    open.end();
    gateway.signaling.run(1);
    expect(guest.sheet, isNull);
    expect(keptThings('d1'), isEmpty);

    // The next one starts empty.
    await start();
    expect(open.canvas!.things, isEmpty);
  });

  test('one that is open already', () async {
    gateway.openSession = (session: 'd0', voiceAI: false, people: 2);
    unawaited(open.start());
    open.show();
    await settle();
    expect(open.page, SessionPage.there);
    expect(open.found?.people, 2);
    unawaited(open.goIn());
    await settle();
    expect(gateway.sessions.single.door, const SessionDoor.open('d0'));
    const device = (id: 1202, name: 'Lee', isOwner: true, place: 0);
    CanvasPlace here(int? keeper) =>
        livePlace(1201, keeper: keeper, owners: {1201, 1202});
    await tell(
      () => gateway.tellSession(
        session: 'd0',
        people: [device, mina],
        canvas: here(1202),
      ),
    );
    expect(canvas().isWaiting, isTrue, reason: 'it isn’t here yet');

    // The other device keeps it.
    final net = gateway.signaling;
    final theirs = ChatCanvas()
      ..height = 640
      ..draw([
        {
          ...{'do': 'add', 'id': '1', 'kind': 'words', 'words': 'Hi'},
          ...{'x': 40, 'y': 40},
        },
      ], Author.owner)
      ..drawTogether();
    final keeper = CanvasKeeper(
      livePlace(1202, keeper: 1202, owners: {1201, 1202}),
      theirs,
      line: net.wire(),
      drew: (_, _) {},
      now: () => net.now,
    );
    theirs.onChange = keeper.changed;
    void tick() => keeper.tick();
    net.ticks.add(tick);
    net.run(2);
    expect(canvas().isWaiting, isFalse);
    expect(canvas().height, 640);
    expect(ids(canvas()), ['1']);

    // As the owner, with IDs of its own.
    canvas().put(box(canvas()));
    net.run(1);
    expect(ids(theirs).last, startsWith('o1201-'));
    expect(theirs.things.last.by, Author.owner);
    canvas().goBack();
    canvas().erase('1');
    net.run(1);
    expect(theirs.things, isEmpty);
    expect(open.question?.canLeave, isTrue);

    // Nobody keeps it for a moment, then this phone does.
    net.ticks.remove(tick);
    await tell(
      () => gateway.tellSession(
        session: 'd0',
        people: [mina],
        canvas: here(null),
      ),
    );
    expect(canvas().isWaiting, isTrue);
    await tell(
      () => gateway.tellSession(
        session: 'd0',
        people: [mina],
        canvas: here(1201),
      ),
    );
    expect(canvas().isWaiting, isFalse);
    expect(canvas().height, 640);
  });

  test('the user’s other device goes on', () async {
    gateway.openSession = (session: 'd0', voiceAI: false, people: 1);
    unawaited(open.start());
    await settle();
    unawaited(open.endAndStartNew());
    await settle();
    await settle();
    await settle();
    expect(gateway.sessionCalls, ['find', 'end d0']);
    await tell(
      () => gateway.tellSession(
        people: [(id: 1202, name: 'Lee', isOwner: true, place: 0)],
      ),
    );
    expect(open.question?.canLeave, isTrue);
    expect(open.question?.text, '');
    open.leave();
    expect(gateway.sessionCalls.last, 'leaveSession');
    expect(open.page, isNull);
  });

  test('why there is none', () async {
    gateway.openSession = (session: 'd0', voiceAI: true, people: 3);
    await open.start();
    expect(open.page, SessionPage.refused);
    expect(
      open.refusal,
      'You already have a session or a discussion with other people. End it '
      'there, or try again in 5 minutes.',
    );
    gateway
      ..openSession = null
      ..sessionRefusal = const GatewayFailure('x', 'Choose a project first.');
    await open.start();
    expect(open.refusal, 'Choose a project first.');
    expect(gateway.sessions, isEmpty);
    // Closed while it asks, nothing comes of it.
    gateway
      ..sessionRefusal = null
      ..sessionBarrier = Completer();
    unawaited(open.start());
    open.end();
    gateway.sessionBarrier!.complete();
    await settle();
    await settle();
    expect(open.page, isNull);
    expect(gateway.sessions, isEmpty);

    // It starts only in front.
    await controller.setForeground(false);
    await open.start();
    expect(open.refusal, 'The session couldn’t start. Try again.');
  });

  test('not beside a discussion', () async {
    final talk = controller.talk;
    await talk.open(PreviewGateway.claude);
    talk.allow();
    await settle();
    gateway.tell();
    await open.start();
    expect(open.refusal, 'End your real-time discussion first.');
    open.end();
    await open.join('https://agora.build/stoa/j/q8ZtV4mKx7bN2');
    await settle();
    open.fill(name: 'Mina');
    await open.joinIt();
    expect(open.problem, 'End your real-time discussion first.');
    expect(gateway.sessions, isEmpty);
    talk.close();

    await open.joinIt();
    expect(gateway.sessions, hasLength(1));
    await talk.open(PreviewGateway.claude);
    expect(talk.refusal, 'End your session first.');
    expect(controller.isTalking, isTrue);
  });

  test('the microphone', () async {
    gateway.speech.allowed = false;
    await start();
    expect(gateway.sessions.single.muted, isTrue, reason: 'it goes on muted');
    expect(open.notice, 'Allow microphone access in Settings to talk.');
    await tell(() => gateway.tellSession(muted: true));
    await open.mute();
    expect(gateway.sessionCalls, isNot(contains('muteSession false')));
    gateway.speech.allowed = true;
    await open.mute();
    expect(gateway.sessionCalls.last, 'muteSession false');
    await tell(() => gateway.tellSession());
    await open.mute();
    expect(gateway.sessionCalls.last, 'muteSession true');
  });

  test('a screen comes into sight', () async {
    await start(people: [mina]);
    open.toggle(SessionStage.canvas);
    await tell(() => gateway.tellSession(people: [mina], sharesScreen: true));
    expect(open.stage, SessionStage.screen);
    open.toggle(SessionStage.canvas);
    await tell(() => gateway.tellSession(people: [mina], sharesScreen: true));
    expect(open.stage, SessionStage.canvas, reason: 'it isn’t new');
    await tell(() => gateway.tellSession(people: [mina]));
    expect(open.stage, SessionStage.canvas);
    open.toggle(SessionStage.canvas);
    expect(open.stage, SessionStage.faces);
    await tell(() => gateway.tellSession(people: [lee], screen: 1202));
    expect(open.stage, SessionStage.screen);
    await tell(() => gateway.tellSession(people: [lee]));
    expect(open.stage, SessionStage.faces);
  });

  group('a guest', () {
    /// Mina joins Lee's, where Tom is already.
    Future<void> join({bool hasVoiceAI = true, int? keeper = 1201}) async {
      unawaited(open.join('astation://stoa/j/q8ZtV4mKx7bN2'));
      open
        ..show()
        ..fill(name: ' Mina ');
      unawaited(open.joinIt());
      await settle();
      await tell(
        () => gateway.tellSession(
          isGuest: true,
          hasVoiceAI: hasVoiceAI,
          people: [lee, tom],
          canvas: livePlace(1303, keeper: keeper),
        ),
      );
    }

    /// Lee's device.
    CanvasKeeper leeKeeps(ChatCanvas canvas) {
      final net = gateway.signaling;
      canvas
        ..height = 640
        ..draw([
          {
            ...{'do': 'add', 'id': '1', 'kind': 'box'},
            ...{'x': 100, 'y': 100, 'w': 200, 'h': 200},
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
      return keeper;
    }

    test('fills in the form', () async {
      gateway.lastSessionName = 'Lee';
      await open.join();
      expect(open.page, SessionPage.join);
      expect(open.name, 'Lee');
      expect(open.isWhole, isFalse);
      await open.joinIt();
      expect(gateway.sessions, isEmpty);
      for (final (link, token) in const [
        ('https://agora.build/stoa/j/q8ZtV4mKx7bN2', 'q8ZtV4mKx7bN2'),
        (' agora.build/stoa/j/q8ZtV4mKx7bN2?x=1#y ', 'q8ZtV4mKx7bN2'),
        ('astation://stoa/j/q8Zt-4mK_7bN2/', 'q8Zt-4mK_7bN2'),
        ('q8ZtV4mKx7bN2', 'q8ZtV4mKx7bN2'),
        ('https://agora.build/stoa/j/short', null),
        ('https://agora.build/other/q8ZtV4mKx7bN2', null),
        ('', null),
      ]) {
        open.fill(link: link);
        expect(open.token, token, reason: link);
      }
      open.fill(link: 'q8ZtV4mKx7bN2', name: 'é' * 50);
      expect(open.shortName.runes, hasLength(40));
      open.fill(name: '  ');
      expect(open.isWhole, isFalse);
      open.fill(name: ' Mina ', hasMicrophone: false);
      await open.joinIt();
      expect(
        gateway.sessions.single.door,
        const SessionDoor.join('q8ZtV4mKx7bN2', 'Mina'),
      );
      expect(gateway.sessions.single.muted, isTrue);

      // It goes back to the form, to try again.
      await tell(
        () => gateway.tellSession(
          phase: SessionPhase.over,
          why: 'Choose another name.',
          isGuest: true,
          session: '',
        ),
      );
      expect(open.page, SessionPage.session, reason: 'it was made small');
      open
        ..end()
        ..show();
      unawaited(open.join());
      unawaited(open.joinIt());
      await settle();
      open.show();
      await tell(
        () => gateway.tellSession(
          phase: SessionPhase.over,
          why: 'Choose another name.',
          isGuest: true,
          session: '',
        ),
      );
      expect(open.page, SessionPage.join);
      expect(open.problem, 'Choose another name.');
      expect(open.link, 'q8ZtV4mKx7bN2');
      expect(open.running.value, isFalse);
    });

    test(
      'draws with a pen of their own, on a canvas nobody keeps here',
      () async {
        await join();
        expect(Ink.own(0), Ink.green);
        expect(Ink.own(8), Ink.orange);
        final theirs = ChatCanvas();
        final keeper = leeKeeps(theirs);
        expect(ids(canvas()), ['1']);
        expect(canvas().mayChange(canvas().things.single), isFalse);
        open.toggle(SessionStage.canvas);
        canvas().put(box(canvas()));
        gateway.signaling.run(1);
        expect(ids(theirs).last, startsWith('1303-'));
        expect(theirs.things.last.by, Author.guest(1303));
        expect(keptThings('d1'), isEmpty);

        // Lee draws alone again, and takes everything along.
        gateway.signaling.ticks.clear();
        keeper.end();
        gateway.signaling.run(1);
        expect(canvas().things, isEmpty);
        expect(canvas().isWaiting, isTrue);
        await tell(
          () => gateway.tellSession(
            isGuest: true,
            hasVoiceAI: true,
            people: [lee, tom],
            draws: false,
          ),
        );
        expect(open.canvas, isNull);
        expect(open.stage, SessionStage.faces);

        expect(open.question, isNull, reason: 'the others go on');
      },
    );

    test('can still save the canvas of one that is over', () async {
      await join(hasVoiceAI: false);
      final keeper = leeKeeps(ChatCanvas());
      gateway.signaling.ticks.clear();
      keeper.end();
      gateway.signaling.run(1);
      await tell(
        () => gateway.tellSession(
          phase: SessionPhase.over,
          why: 'You were taken out of the session.',
          isGuest: true,
        ),
      );
      expect(open.page, SessionPage.session);
      expect(open.state?.why, 'You were taken out of the session.');
      expect(canvas().things, hasLength(1));
    });

    test('has nothing to do with the account', () async {
      await join();
      await controller.signOut();
      expect(open.running.value, isTrue);
      expect(gateway.sessionCalls, isNot(contains('endSession')));
      unawaited(open.join('q8ZtV4mKx7bN3'));
      expect(
        open.notice,
        'You’re in a session already. Leave it first, then open the link '
        'again.',
      );
      expect(open.running.value, isTrue);
      open.end();

      await controller.signIn();
      await start();
      await controller.signOut();
      expect(open.page, isNull, reason: 'the user’s own goes');
      expect(gateway.sessionCalls.last, 'endSession');

      // One that another device of the user's is in goes on there.
      await controller.signIn();
      await start();
      await tell(() => gateway.tellSession(people: const [lee, tom]));
      await controller.signOut();
      expect(gateway.sessionCalls.last, 'leaveSession');
    });
  });

  test('its end says why, and its canvas waits for this phone', () async {
    await start();
    canvas().put(box(canvas()));
    await tell(
      () => gateway.tellSession(
        phase: SessionPhase.over,
        why: 'The connection to the session was lost.',
        isLost: true,
      ),
    );
    expect(open.page, SessionPage.session);
    expect(open.running.value, isFalse);
    expect(canvas().things, hasLength(1), reason: 'to save as a picture');
    expect(keptThings('d1'), hasLength(1));

    // The session itself still runs.
    gateway.openSession = (session: 'd1', voiceAI: false, people: 0);
    unawaited(open.start());
    await settle();
    unawaited(open.goIn());
    await settle();
    await tell(() => gateway.tellSession());
    expect(canvas().things, hasLength(1));
    await tell(
      () => gateway.tellSession(
        phase: SessionPhase.over,
        why: 'The session ended.',
      ),
    );
    expect(keptThings('d1'), isEmpty);
    expect(canvas().things, hasLength(1));
    open.end();
    expect(open.page, isNull);

    // The user's own end, heard from the phone's native side, needs no words.
    gateway.openSession = null;
    await start();
    await tell(() => gateway.tellSession(phase: SessionPhase.over));
    expect(open.page, isNull);
  });

  test('it is read as the phones’ native side has it', () {
    final states = [
      for (final fields in jsonDecode(
        File(
          '../native-remote/Tests/AstationRemoteTests/Fixtures/'
          'session-state.json',
        ).readAsStringSync(),
      ) as List)
        SessionState.fromJson({
          ...fields as Map<String, Object?>,
          'id': 3,
          'sharing': false,
        }),
    ];
    final [starting, guest, owner, over, asking, refused] = states;
    expect(starting.phase, SessionPhase.starting);
    expect(starting.isGuest, isTrue);
    expect(starting.session, '');
    expect(guest.owner, 'Lee');
    expect(guest.place, 1);
    expect(guest.screen, 1201);
    expect(guest.speaking, {1201});
    expect(guest.answering, isTrue);
    expect(
      [
        for (final SessionState(:hears, :asks, :wasRefused) in states)
          (hears, asks, wasRefused),
      ],
      [
        for (final state in states)
          switch (state) {
            _ when state == guest => (1302, false, false),
            _ when state == asking => (1201, true, false),
            _ when state == refused => (1201, false, true),
            _ => (null, false, false),
          },
      ],
    );
    expect(guest.people, [
      (id: 1201, name: 'Lee', isOwner: true, place: 0),
      (id: 1301, name: 'Tom', isOwner: false, place: 0),
    ]);
    expect(guest.words, [
      (
        id: 1,
        by: SessionSpeaker.person,
        name: 'Lee',
        text: 'Where does it go?',
      ),
      (id: 2, by: SessionSpeaker.me, name: '', text: 'Under the button.'),
      (id: 3, by: SessionSpeaker.voiceAI, name: '', text: 'I wrote it down.'),
    ]);
    expect(owner.canvas?.keeper, 1201);
    expect(owner.link, 'https://agora.build/stoa/j/1');
    expect(owner.trouble, 'No microphone.');
    expect(over.phase, SessionPhase.over);
    expect(over.isLost, isTrue);
    expect(over.why, 'The connection to the session was lost.');
  });
}
