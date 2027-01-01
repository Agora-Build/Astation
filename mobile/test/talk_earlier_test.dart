import 'dart:async';
import 'dart:io';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/earlier.dart';
import 'package:astation_mobile/src/earlier_talks.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'support/talk.dart';

const claude = PreviewGateway.claude, codex = PreviewGateway.codex;

TalkEntry _user(int id, String text) => TalkEntry(id, TalkEntryKind.user, text);
TalkEntry _voice(int id, String text) =>
    TalkEntry(id, TalkEntryKind.voice, text);

/// Questions [from] to [to], each answered.
KeptTalk _asked(int from, int to, DateTime at) =>
    KeptTalk(at, Duration(minutes: to - from), [
      for (var n = from; n <= to; n++) ...[
        _user(2 * n, 'Question $n'),
        _voice(2 * n + 1, 'Answer $n'),
      ],
    ]);

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await (FontLoader(
      'PlexSans',
    )..addFont(rootBundle.load('assets/fonts/PlexSans.ttf'))).load();
  });

  group('what is kept', () {
    final at = DateTime(2026, 12, 30, 8, 50);

    test('a round is the owner’s words and all of the answer', () {
      final talk = KeptTalk(at, Duration.zero, [
        _voice(0, 'What do you want to talk about?'),
        _user(1, 'Is it tested?'),
        _user(2, 'The restore.'),
        const TalkEntry(3, TalkEntryKind.asked, 'Asked Claude: “Tested?”'),
        const TalkEntry(4, TalkEntryKind.news, 'Claude answered: No.'),
        _voice(5, 'Not yet.'),
        card(TalkCardState.sent, id: 6),
        _voice(7, 'It is sent.'),
        _user(8, 'Thanks.'),
        const TalkEntry(9, TalkEntryKind.news, 'Claude finished'),
      ]);
      expect(talk.rounds.map((round) => round.said), [
        (user: 'Is it tested?\nThe restore.', voice: 'Not yet.\nIt is sent.'),
        (user: 'Thanks.', voice: ''),
      ]);
      expect(
        [
          for (final round in talk.rounds)
            [for (final line in round.lines) line.id],
        ],
        [
          [0, 1, 2, 3, 4, 5, 6, 7],
          [8, 9],
        ],
      );
    });

    test('guests are in it with their names', () {
      TalkEntry guest(int id, String name, String text) =>
          TalkEntry(id, TalkEntryKind.guest, text, name: name);
      final lines = [
        guest(0, 'Mina', 'Why is it red?'),
        _voice(1, 'It asks for a permission.'),
        guest(2, 'Tom', 'Can Claude move it?'),
      ];
      KeptTalk? kept(List<TalkEntry> entries) => KeptTalk.of(
        TalkState(
          id: 1,
          phase: TalkPhase.on,
          startedAt: at,
          entries: [...entries, invite],
        ),
        'Claude',
        at,
      );
      expect(kept(lines)!.rounds, hasLength(2), reason: 'only guests spoke');
      final talk = kept([...lines, _user(3, 'Do it.'), _voice(4, 'Written.')])!;
      for (final talk in [talk, KeptTalk.fromJson(talk.toJson())]) {
        expect(talk.lines.map((line) => line.name), [
          'Mina',
          '',
          'Tom',
          '',
          '',
        ]);
        expect(talk.rounds.map((round) => round.said), [
          (user: 'Mina: Why is it red?', voice: 'It asks for a permission.'),
          (user: 'Tom: Can Claude move it?\nDo it.', voice: 'Written.'),
        ]);
      }
    });

    test('its lines, without troubles, questions and what wasn’t sent', () {
      TalkState state(List<TalkEntry> entries) => TalkState(
        id: 1,
        phase: TalkPhase.on,
        startedAt: at,
        entries: entries,
      );
      final now = at.add(const Duration(minutes: 4));
      expect(KeptTalk.of(state([_voice(0, 'Hello.')]), 'Codex', now), isNull);
      expect(KeptTalk.of(state([_user(0, ' ')]), 'Codex', now), isNull);
      final talk = KeptTalk.of(
        state([
          _user(0, 'Hi'),
          card(TalkCardState.sent, id: 1, agent: 'Claude'),
          card(TalkCardState.open, id: 2),
          card(TalkCardState.failed, id: 3),
          const TalkEntry(4, TalkEntryKind.trouble, 'It couldn’t.'),
          const TalkEntry(5, TalkEntryKind.allow, '', chat: 'Atem'),
          TalkEntry(
            6,
            TalkEntryKind.switched,
            '',
            chat: 'Atem',
            agent: 'Codex',
            knownUpTo: at,
          ),
          const TalkEntry(
            7,
            TalkEntryKind.card,
            'Draw it.',
            card: TalkCardState.sent,
            hasCanvas: true,
          ),
          const TalkEntry(
            8,
            TalkEntryKind.drawing,
            '',
            drawing: (isDone: true, drawn: 2, leftOut: 0),
          ),
        ]),
        'Codex',
        now,
      )!;
      final again = KeptTalk.fromJson(talk.toJson());
      for (final kept in [talk, again]) {
        expect((kept.startedAt, kept.length.inMinutes), (at, 4));
        expect(
          [
            for (final line in kept.lines)
              (line.kind, line.text, line.agent, line.hasCanvas, line.chat),
          ],
          [
            (TalkEntryKind.user, 'Hi', null, false, ''),
            (TalkEntryKind.card, work, 'Claude', false, ''),
            (TalkEntryKind.switched, '', null, false, 'Atem'),
            (TalkEntryKind.card, 'Draw it.', 'Codex', true, ''),
            (TalkEntryKind.drawing, '', null, false, ''),
          ],
        );
      }
    });

    test(
      'per chat and account, the latest 50, gone after a sign-out',
      () async {
        final folder = await Directory.systemTemp.createTemp('earlier');
        addTearDown(() => folder.delete(recursive: true));
        Earlier earlier(String account) =>
            Earlier(() async => folder.path)..open(account);
        Future<List<KeptTalk>> kept(String account, AgentTarget chat) async {
          final own = earlier(account);
          await own.read(chat);
          return own.talks(chat);
        }

        final own = earlier('a');
        for (var n = 0; n < 51; n++) {
          own.keepTalk([claude], _asked(n, n, at.add(Duration(hours: n))));
        }
        final both = at.add(const Duration(days: 9));
        own.keepTalk([claude, codex], _asked(60, 60, both));
        // It goes on.
        own.keepTalk([claude, codex], _asked(60, 61, both));
        await own.read(codex);
        expect(own.talks(claude), hasLength(50));
        final talks = await kept('a', claude);
        expect(talks, hasLength(50));
        expect(talks.first.lines.first.text, 'Question 2');
        expect(talks.last.rounds, hasLength(2));
        expect((await kept('a', codex)).single.startedAt, both);

        // What is said before the file was read comes after what it has.
        final next = earlier(
          'a',
        )..keepTalk([codex], _asked(70, 70, both.add(const Duration(days: 1))));
        await next.read(codex);
        expect(
          [for (final talk in next.talks(codex)) talk.lines.first.text],
          ['Question 60', 'Question 70'],
        );

        // A broken file, or a broken row in it.
        final file =
            (await Directory('${folder.path}/')
                  .list(recursive: true)
                  .where((file) => file.path.endsWith('.discussions'))
                  .cast<File>()
                  .asyncMap(
                    (file) async => (file, (await file.readAsString()).length),
                  )
                  .toList())
              ..sort((a, b) => a.$2.compareTo(b.$2));
        final text = await file.first.$1.readAsString();
        await file.first.$1.writeAsString(text.replaceFirst('"lines"', '"x"'));
        expect(
          [for (final talk in await kept('a', codex)) talk.lines.first.text],
          ['Question 70'],
        );
        await file.first.$1.writeAsString('[{');
        expect(await kept('a', codex), isEmpty);

        await own.clear();
        expect(await folder.list().isEmpty, isTrue);
        expect(await kept('a', claude), isEmpty);
      },
    );
  });

  final wave = find.byTooltip('Real-time discussion');
  final title = find.text('Earlier discussions');
  final load = find.text('Load earlier discussion');

  // Its bars and its clock never settle.
  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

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
    return gateway;
  }

  WorkspaceController controller(WidgetTester tester) => tester
      .widget<ConversationPane>(
        find.byType(ConversationPane, skipOffstage: false),
      )
      .controller;

  Future<void> start(WidgetTester tester, PreviewGateway gateway) async {
    await tester.tap(wave);
    await tester.pumpAndSettle();
    final allow = find.text('Allow and start');
    if (allow.evaluate().isNotEmpty) {
      await tester.ensureVisible(allow);
      await tester.pumpAndSettle();
      await tester.tap(allow);
    }
    await pump(tester);
  }

  Future<void> hold(WidgetTester tester) async {
    final finger = await tester.startGesture(tester.getCenter(wave));
    await tester.pump(const Duration(milliseconds: 460));
    await finger.up();
    await pump(tester);
  }

  Future<void> close(WidgetTester tester, PreviewGateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  testWidgets('holding the wave starts nothing, a tap still does', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final gateway = await open(tester);
    expect(
      tester.getSemantics(wave),
      isSemantics(
        tooltip: 'Real-time discussion',
        isButton: true,
        hasTapAction: true,
        customActions: const [
          CustomSemanticsAction(label: 'Earlier discussions'),
        ],
      ),
    );
    await hold(tester);
    expect(title, findsOneWidget);
    expect(
      find.text('What you and the voice AI said about Relay reliability.'),
      findsOneWidget,
    );
    expect(find.text('No discussions yet.'), findsOneWidget);
    expect(find.text('Allow and start'), findsNothing);
    expect(gateway.talks, isEmpty);
    expect(gateway.talkCalls, isEmpty);
    expect(controller(tester).talk.page, isNull);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(title, findsNothing);

    await tester.tap(wave);
    await tester.pumpAndSettle();
    expect(find.text('Allow and start'), findsOneWidget);
    await tester.tap(find.text('Allow and start'));
    await pump(tester);
    gateway.tell();
    await pump(tester);
    // While one runs, holding is a tap.
    await tester.fling(wave, const Offset(0, 500), 2000);
    await tester.tapAt(const Offset(195, 20));
    await pump(tester);
    expect(find.text('Listening'), findsNothing);
    await hold(tester);
    expect(find.text('Listening'), findsOneWidget);
    expect(title, findsNothing);
    await close(tester, gateway);
    semantics.dispose();
  });

  testWidgets('it is kept while it runs, at its end and under every chat', (
    tester,
  ) async {
    final gateway = await open(tester);
    final workspace = controller(tester);
    int kept(AgentTarget chat) =>
        workspace.earlier.talks(chat).expand((talk) => talk.lines).length;
    await start(tester, gateway);
    final began = DateTime.now();
    void tell(int lines, [AgentTarget target = claude]) => gateway.tell(
      startedAt: began,
      target: target,
      entries: talked.sublist(0, lines),
    );
    tell(1);
    await tester.pump(const Duration(seconds: 11));
    expect(kept(claude), 0);
    tell(2);
    await tester.pump(const Duration(seconds: 9));
    expect(kept(claude), 0);
    tell(3);
    await tester.pump(const Duration(seconds: 2));
    expect(kept(claude), 3);
    // It isn't among those to load.
    expect(load, findsNothing);

    unawaited(gateway.talkAsks!.open(codex, allowed: true));
    await pump(tester);
    tell(4, codex);
    await pump(tester);
    await tester.tap(roundButton('End'));
    await tester.pumpAndSettle();
    for (final chat in [claude, codex]) {
      expect(kept(chat), 4);
      expect(workspace.earlier.talks(chat), hasLength(1));
    }

    // Signing out while one runs leaves nothing.
    await start(tester, gateway);
    tell(4, codex);
    await pump(tester);
    await workspace.signOut();
    await tester.pumpAndSettle();
    expect(gateway.talkCalls.last, 'end');
    expect((kept(claude), kept(codex)), (0, 0));
    await close(tester, gateway);
  });

  testWidgets('25 rounds in three steps, and the place stays', (tester) async {
    final gateway = await open(tester);
    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);
    controller(tester).earlier
      ..keepTalk([claude], _asked(1, 7, DateTime(2025, 3, 4, 16, 10)))
      ..keepTalk([
        claude,
      ], _asked(8, 20, today.subtract(const Duration(hours: 5))))
      ..keepTalk([claude], _asked(21, 25, today));
    await start(tester, gateway);
    expect(
      tester.widget<OutlinedButton>(
        find.ancestor(of: load, matching: find.byType(OutlinedButton)),
      ),
      isA<OutlinedButton>().having((it) => it.onPressed, 'pressed', isNull),
    );
    gateway.tell();
    await pump(tester);
    await tester.ensureVisible(load);
    await pump(tester);
    await tester.tap(load);
    await pump(tester);
    expect(load, findsNothing);
    List<String> heard() => [
      for (final round in gateway.remembered.last) round.user,
    ];
    expect(heard(), [for (var n = 16; n <= 25; n++) 'Question $n']);
    expect(gateway.remembered.single.last.voice, 'Answer 25');
    gateway.tell(remembers: 10);
    await pump(tester);
    expect(find.text('Also knows our last 10 rounds'), findsOneWidget);
    // The end of what was loaded is in sight above "Now".
    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(find.text('Answer 25').hitTestable(), findsOneWidget);
    expect(top('Answer 25'), lessThan(top('Now')));
    expect(find.text('Today, 12:00 AM · 4 min'), findsOneWidget);
    expect(find.text('Yesterday, 7:00 PM · 12 min'), findsOneWidget);

    final list = find.byType(CustomScrollView).last;
    final position = tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        )
        .position;
    Future<void> toTop() async {
      position.jumpTo(40);
      await pump(tester);
      final before = top('Question ${heard().first.split(' ').last}');
      final length = heard().length;
      final first = heard().first;
      final finger = await tester.startGesture(tester.getCenter(list));
      await finger.moveBy(const Offset(0, 25));
      await finger.moveBy(const Offset(0, 25));
      await tester.pump();
      await tester.pump();
      expect(heard().length, greaterThan(length));
      // As far as the finger went.
      expect(top(first) - before, inInclusiveRange(5, 50));
      await finger.up();
      await pump(tester);
    }

    await toTop();
    expect(heard(), [for (var n = 6; n <= 25; n++) 'Question $n']);
    // Once, though the discussion came in two parts.
    expect(find.text('Yesterday, 7:00 PM · 12 min'), findsOneWidget);
    await toTop();
    expect(heard(), [for (var n = 1; n <= 25; n++) 'Question $n']);
    expect(find.text('Mar 4, 4:10 PM · 6 min'), findsOneWidget);
    position.jumpTo(0);
    await pump(tester);
    expect(gateway.remembered, hasLength(3));

    // New words don't move it.
    position.jumpTo(300);
    await pump(tester);
    final place = top('Question 5');
    gateway.tell(remembers: 20, entries: [...talked, _voice(9, 'More words.')]);
    await pump(tester);
    expect(top('Question 5'), place);
    position.jumpTo(position.maxScrollExtent);
    await pump(tester);
    expect(find.text('Also knows our last 20 rounds'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('what was loaded stays after a switch, without a second button', (
    tester,
  ) async {
    final gateway = await open(tester);
    final earlier = controller(tester).earlier
      ..keepTalk([codex], _asked(1, 1, DateTime(2026, 12, 1)));
    await start(tester, gateway);
    gateway.tell();
    await pump(tester);
    expect(load, findsNothing);
    unawaited(gateway.talkAsks!.open(codex, allowed: true));
    await pump(tester);
    gateway.tell(target: codex);
    await pump(tester);
    await tester.ensureVisible(load);
    await pump(tester);
    await tester.tap(load);
    await pump(tester);
    expect(gateway.remembered.single.single.user, 'Question 1');
    gateway.tell(target: codex, remembers: 1);
    await pump(tester);
    expect(find.text('Also knows our last round'), findsOneWidget);

    earlier.keepTalk([claude], _asked(2, 2, DateTime(2026, 12, 2)));
    unawaited(gateway.talkAsks!.open(claude, allowed: true));
    await pump(tester);
    gateway.tell(target: claude, remembers: 1);
    await pump(tester);
    expect(find.text('Question 1'), findsOneWidget);
    expect(load, findsNothing);
    await close(tester, gateway);
  });

  for (final (size, text) in [
    (const Size(320, 568), 1.0),
    (const Size(320, 568), 3.0),
    (const Size(844, 390), 1.0),
  ]) {
    testWidgets('they fit ${size.width} by ${size.height}, text $text', (
      tester,
    ) async {
      final gateway = await open(tester, size: size, text: text);
      controller(tester).earlier
        ..keepTalk([claude], _asked(1, 12, DateTime(2026, 12, 1)))
        ..keepTalk([
          claude,
        ], KeptTalk(DateTime(2026, 12, 2), const Duration(seconds: 20), talked))
        ..keepTalk(
          [claude],
          KeptTalk(DateTime(2026, 12, 3), const Duration(seconds: 20), [
            _user(0, 'Send it.'),
            card(TalkCardState.sent, id: 1, agent: 'Codex'),
          ]),
        );
      await hold(tester);
      // The newest end is in sight.
      expect(find.text(work), findsOneWidget);
      expect(
        tester.getBottomLeft(find.text(work)).dy,
        lessThanOrEqualTo(size.height),
      );
      expect(find.text('Sent to Codex'), findsOneWidget);
      expect(find.text('Dec 3, 12:00 AM · 1 min'), findsOneWidget);
      expect(find.text('Question 12'), findsOneWidget);
      expect(find.text('Question 1'), findsNothing);
      final list = find.byType(CustomScrollView).last;
      for (var n = 0; n < 30; n++) {
        await tester.drag(list, const Offset(0, 300));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
      expect(find.text('Question 1').hitTestable(), findsOneWidget);
      expect(gateway.remembered, isEmpty);
      await close(tester, gateway);
    });
  }
}
