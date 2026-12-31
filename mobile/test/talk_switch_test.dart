import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'support/talk.dart';

const claude = PreviewGateway.claude, codex = PreviewGateway.codex;
const atem = AgentTarget(
  account: 'preview-account',
  host: 'truck-preview',
  trustGeneration: 1,
  session: 'atem-preview',
  processGeneration: 'process-atem-1',
);

/// Atem runs on a host of its own, in a repo of its own.
class _Phone extends PreviewGateway {
  _Phone() : super(signedIn: true) {
    claudeActivity = AgentActivity.ready;
    truck();
    moreAgents = [
      AgentSummary(
        target: atem,
        name: 'Atem',
        provider: 'Claude',
        activity: AgentActivity.working,
        lifecycle: AgentLifecycle.running,
        updatedAt: clock.subtract(const Duration(minutes: 20)),
        connected: true,
      ),
    ];
  }

  void truck({HostStatus status = HostStatus.connected}) => extraHosts = [
    HostSummary(
      id: 'truck-preview',
      name: 'Truck',
      platform: 'macOS',
      status: status,
      trustGeneration: 1,
    ),
  ];

  @override
  Future<String?> talkRepo(String host, String folder) async =>
      folder == 'Atem' ? 'Atem' : super.talkRepo(host, folder);
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await (FontLoader(
      'PlexSans',
    )..addFont(rootBundle.load('assets/fonts/PlexSans.ttf'))).load();
  });

  final title = find.text('Real-time discussion');
  final wave = find.byTooltip('Real-time discussion');
  final row = find.byKey(const ValueKey('discussion-chats'));
  final pill = find.byKey(const ValueKey('talk-pill'));
  final question = find.text('Let the voice AI read Atem’s chat?');

  // Its bars and its clock never settle.
  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<_Phone> open(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double text = 1,
    void Function(_Phone)? setUp,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    final gateway = _Phone();
    setUp?.call(gateway);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Relay reliability').last);
    await tester.pumpAndSettle();
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = text;
    await tester.pumpAndSettle();
    await tester.tap(wave);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Allow and start'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Allow and start'));
    await pump(tester);
    gateway.tell(target: claude);
    await pump(tester);
    return gateway;
  }

  Future<void> close(WidgetTester tester, _Phone gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  WorkspaceController controller(WidgetTester tester) => tester
      .widget<ConversationPane>(
        find.byType(ConversationPane, skipOffstage: false),
      )
      .controller;

  /// What the native side asks for, and the words of a refusal.
  Future<Object?> asks(_Phone gateway, AgentTarget chat, {bool yes = false}) =>
      gateway.talkAsks!
          .open(chat, allowed: yes)
          .then<Object?>(
            (about) => about,
            onError: (Object failure) => (failure as GatewayFailure).message,
          );

  Future<void> makeSmall(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Make it small'));
    await pump(tester);
    expect(title, findsNothing);
  }

  Future<void> sweepDown(WidgetTester tester) async {
    await tester.fling(title, const Offset(0, 500), 2000);
    await pump(tester);
    expect(title, findsNothing);
  }

  void away(WidgetTester tester) => tester.binding
    ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
    ..handleAppLifecycleStateChanged(AppLifecycleState.hidden)
    ..handleAppLifecycleStateChanged(AppLifecycleState.paused);
  void front(WidgetTester tester) => tester.binding
    ..handleAppLifecycleStateChanged(AppLifecycleState.hidden)
    ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
    ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);

  const inAtem = (agent: 'Claude', chat: 'Atem', repo: 'Atem', host: 'Truck');
  final switched = [
    ...talked,
    TalkEntry(
      9,
      TalkEntryKind.switched,
      '',
      chat: 'Atem',
      agent: 'Claude',
      knownUpTo: knownUpTo.add(const Duration(minutes: 2)),
    ),
  ];

  testWidgets('the row names the chat, and its menu the others', (
    tester,
  ) async {
    final gateway = await open(tester);
    expect(gateway.talkAgents, [
      (target: codex, chat: 'Astation mobile', about: 'Codex on Genie'),
      (target: claude, chat: 'Relay reliability', about: 'Claude on Genie'),
      (target: atem, chat: 'Atem', about: 'Claude on Truck'),
    ]);
    final names = find.descendant(of: row, matching: find.byType(Text));
    expect(tester.widgetList<Text>(names).map((text) => text.data), [
      'Relay reliability',
      'Claude on Genie',
    ]);
    await tester.tap(row);
    await pump(tester);
    expect(find.text('Working · Claude on Truck'), findsOneWidget);
    expect(find.textContaining(' · Codex on Genie'), findsOneWidget);
    expect(find.text('Ready · Claude on Genie'), findsNothing);
    await tester.tap(find.text('Working · Claude on Truck'));
    await pump(tester);
    expect(gateway.talkCalls, ['switch atem-preview']);
    // The native side has the say.
    expect(controller(tester).selected, claude);
    await close(tester, gateway);
  });

  testWidgets('without another agent it is only a name', (tester) async {
    final gateway = await open(tester);
    gateway
      ..codexEnded = true
      ..moreAgents = const []
      ..emit();
    await pump(tester);
    expect(gateway.talkAgents, [
      (target: claude, chat: 'Relay reliability', about: 'Claude on Genie'),
    ]);
    expect(row, findsNothing);
    expect(find.text('Claude on Genie'), findsOneWidget);
    expect(find.byIcon(Icons.keyboard_arrow_down_rounded), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('no chat opens before the owner’s yes, which is kept', (
    tester,
  ) async {
    final gateway = await open(tester);
    var answer = asks(gateway, atem);
    await pump(tester);
    expect(await answer, isNull);
    expect(controller(tester).selected, claude);
    expect(gateway.watched, [claude]);

    gateway.tell(
      target: claude,
      entries: [
        ...talked,
        const TalkEntry(8, TalkEntryKind.allow, '', chat: 'Atem'),
      ],
    );
    await pump(tester);
    expect(question, findsOneWidget);
    expect(
      find.text(
        'You are asked once per repo. Credentials, vaults and memory are never '
        'shared.',
      ),
      findsOneWidget,
    );
    expect(find.text('Waiting for you'), findsOneWidget);
    await tester.tap(find.text('Not now'));
    await tester.tap(find.text('Allow'));
    expect(gateway.talkCalls, ['allow false', 'allow true']);

    answer = asks(gateway, atem, yes: true);
    await pump(tester);
    expect(await answer, inAtem);
    expect(controller(tester).selected, atem);
    expect(await controller(tester).earlier.mayTalkAbout('Atem'), isTrue);
    await close(tester, gateway);
  });

  testWidgets('the chat changes under the panel, and the talk goes on', (
    tester,
  ) async {
    final gateway = await open(tester);
    final answer = asks(gateway, atem, yes: true);
    await pump(tester);
    expect(await answer, inAtem);
    gateway.tell(
      target: atem,
      firstAgent: 'Claude',
      entries: [
        card(TalkCardState.sent, agent: 'Codex'),
        ...switched,
        card(TalkCardState.open, id: 10),
      ],
    );
    await pump(tester);
    expect(title, findsOneWidget);
    expect(
      find.descendant(of: row, matching: find.text('Claude on Truck')),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Switched to Atem. Knows Claude’s latest: its chat up to',
      ),
      findsOneWidget,
    );
    expect(find.text('Sent to Codex'), findsOneWidget);
    expect(find.text('Send this to Claude?'), findsOneWidget);
    expect(gateway.talkCalls, isEmpty);

    // Back goes to the Chats list, where it goes on small.
    await makeSmall(tester);
    final workspace = controller(tester);
    await tester.tap(find.byTooltip('Back to chats'));
    await pump(tester);
    expect((workspace.selected, workspace.tab), (null, WorkspaceTab.chats));
    expect(pill, findsOneWidget);
    expect(gateway.talkCalls, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('a chat opened from Agents leaves for the Chats list', (
    tester,
  ) async {
    final gateway = await open(tester);
    controller(tester).tab = WorkspaceTab.agents;
    unawaited(asks(gateway, atem, yes: true));
    await pump(tester);
    expect(controller(tester).tab, WorkspaceTab.chats);
    await close(tester, gateway);
  });

  testWidgets('swept down, the sound wave brings the panel back in the other '
      'chat', (tester) async {
    final gateway = await open(tester);
    await sweepDown(tester);
    unawaited(asks(gateway, atem, yes: true));
    await pump(tester);
    gateway.tell(target: atem, entries: switched);
    await pump(tester);
    expect(title, findsNothing);
    expect(controller(tester).selected, atem);
    await tester.tap(wave);
    await pump(tester);
    expect(title, findsOneWidget);
    expect(gateway.talks, hasLength(1));
    expect(
      find.descendant(of: row, matching: find.text('Atem')),
      findsOneWidget,
    );
    await close(tester, gateway);
  });

  testWidgets('small, it leaves the owner where they are', (tester) async {
    final gateway = await open(tester);
    await makeSmall(tester);
    final workspace = controller(tester);
    await tester.tap(find.byTooltip('Back to chats'));
    await pump(tester);
    workspace.selected = codex;
    await pump(tester);
    gateway.tell(target: claude, activity: TalkActivity.speaking);
    await pump(tester);
    expect(workspace.selected, codex);

    // Not allowed yet, and then its host goes away before the chat is there.
    expect(await asks(gateway, atem), isNull);
    await pump(tester);
    expect(workspace.selected, codex);
    expect(title, findsNothing);
    gateway
      ..openChats = {claude, codex}
      ..emit();
    final answer = asks(gateway, atem, yes: true);
    await pump(tester);
    expect(workspace.selected, atem);
    gateway
      ..truck(status: HostStatus.offline)
      ..moreAgents = const []
      ..emit();
    await pump(tester);
    expect(await answer, 'Atem couldn’t be opened. Try again.');
    expect(workspace.selected, claude);
    expect(pill, findsOneWidget);
    expect(gateway.talkCalls, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('it goes on when its agent ends', (tester) async {
    final gateway = await open(tester);
    unawaited(asks(gateway, atem, yes: true));
    await pump(tester);
    gateway.tell(target: atem, entries: switched);
    await pump(tester);
    await makeSmall(tester);
    final workspace = controller(tester);
    gateway
      ..moreAgents = const []
      ..emit();
    await pump(tester);
    expect(workspace.selected, isNull);
    expect(workspace.talk.running.value, isTrue);
    expect(pill, findsOneWidget);
    // Large, there is no chat to open under it.
    await tester.tap(find.byTooltip('Make it large'));
    await pump(tester);
    expect(title, findsOneWidget);
    expect(find.text('Listening'), findsOneWidget);
    await tester.tap(find.byTooltip('End'));
    await pump(tester);
    expect(title, findsNothing);
    expect(gateway.talkCalls, ['end']);
    await close(tester, gateway);
  });

  testWidgets('it waits until the chat was read, at most 20 seconds', (
    tester,
  ) async {
    final gateway = await open(tester);
    gateway
      ..openChats = {claude, codex}
      ..emit();
    Object? answer = 'nothing';
    unawaited(asks(gateway, atem, yes: true).then((given) => answer = given));
    await tester.pump(const Duration(seconds: 5));
    expect(answer, 'nothing');
    expect(controller(tester).selected, atem);
    gateway
      ..openChats = null
      ..emit();
    await pump(tester);
    expect(answer, inAtem);
    gateway.tell(target: atem, entries: switched);
    await pump(tester);

    // The other way it isn't there in time.
    gateway
      ..openChats = {claude, atem}
      ..emit();
    unawaited(asks(gateway, codex).then((given) => answer = given));
    await pump(tester);
    expect(controller(tester).selected, codex);
    await tester.pump(const Duration(seconds: 20));
    await pump(tester);
    expect(answer, 'Astation mobile couldn’t be opened. Try again.');
    expect(controller(tester).selected, atem);
    expect(gateway.watched, [claude, atem, codex, atem]);
    expect(gateway.talkCalls, isEmpty);
    expect(title, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a host that goes away in the middle brings its own chat back', (
    tester,
  ) async {
    final gateway = await open(tester);
    gateway
      ..openChats = {claude, codex}
      ..emit();
    final answer = asks(gateway, atem, yes: true);
    await pump(tester);
    gateway
      ..truck(status: HostStatus.offline)
      ..moreAgents = const []
      ..emit();
    await pump(tester);
    expect(await answer, 'Atem couldn’t be opened. Try again.');
    expect(controller(tester).selected, claude);
    expect(gateway.talkCalls, isEmpty);
    expect(find.text('Listening'), findsOneWidget);
    // It is out of the menu too.
    expect(gateway.talkAgents.map((agent) => agent.target), [codex, claude]);
    expect(
      await asks(gateway, atem),
      'The chat couldn’t be opened. Try again.',
    );
    await close(tester, gateway);
  });

  testWidgets('of two quickly after each other the last one counts', (
    tester,
  ) async {
    final gateway = await open(tester);
    gateway
      ..openChats = {claude}
      ..emit();
    final first = asks(gateway, atem, yes: true);
    await pump(tester);
    final second = asks(gateway, codex);
    await pump(tester);
    gateway
      ..openChats = null
      ..emit();
    await pump(tester);
    expect(await first, 'Atem couldn’t be opened. Try again.');
    expect((await second as TalkAbout?)?.agent, 'Codex');
    expect(controller(tester).selected, codex);

    // The second one isn't allowed: it stays where it is.
    gateway.tell(target: codex);
    await pump(tester);
    gateway
      ..openChats = {codex}
      ..repo = 'Portal'
      ..emit();
    final third = asks(gateway, atem);
    await pump(tester);
    expect(controller(tester).selected, atem);
    expect(await Future.wait([asks(gateway, claude), third]), [
      null,
      'Atem couldn’t be opened. Try again.',
    ]);
    await pump(tester);
    expect(controller(tester).selected, codex);
    expect(gateway.talkCalls, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('the screen follows what the native side says', (tester) async {
    final gateway = await open(tester);
    unawaited(asks(gateway, atem, yes: true));
    await pump(tester);
    // The next one was refused before the first one was told.
    gateway.repo = null;
    unawaited(asks(gateway, codex));
    await pump(tester);
    expect(controller(tester).selected, claude);
    gateway.tell(target: atem, entries: switched);
    await pump(tester);
    expect(controller(tester).selected, atem);
    expect(gateway.talkCalls, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('its end in the middle of a switch', (tester) async {
    final gateway = await open(tester);
    gateway
      ..openChats = {claude}
      ..emit();
    final answer = asks(gateway, atem, yes: true);
    await pump(tester);
    final talk = controller(tester).talk;
    gateway.tell(target: claude, phase: TalkPhase.over);
    await pump(tester);
    expect(title, findsNothing);
    expect(talk.running.value, isFalse);
    gateway
      ..openChats = null
      ..emit();
    await pump(tester);
    expect(await answer, 'Atem couldn’t be opened. Try again.');
    expect(
      await asks(gateway, codex),
      'Astation mobile couldn’t be opened. Try again.',
    );
    await close(tester, gateway);
  });

  testWidgets('signing out in the middle of a switch', (tester) async {
    final gateway = await open(tester);
    gateway
      ..openChats = {claude}
      ..emit();
    final workspace = controller(tester);
    final answer = asks(gateway, atem, yes: true);
    await pump(tester);
    await gateway.signOut();
    await tester.pumpAndSettle();
    expect(await answer, 'Atem couldn’t be opened. Try again.');
    expect(gateway.talkCalls, ['end']);
    expect((workspace.selected, workspace.talk.running.value), (null, false));
    expect(title, findsNothing);
    await close(tester, gateway);
  });

  testWidgets('behind another app', (tester) async {
    final gateway = await open(tester);
    away(tester);
    final answer = asks(gateway, atem, yes: true);
    await pump(tester);
    expect(await answer, inAtem);
    gateway.tell(target: atem, entries: switched);
    await pump(tester);

    gateway
      ..openChats = {claude, atem}
      ..emit();
    final next = asks(gateway, codex);
    await tester.pump(const Duration(seconds: 21));
    expect(await next, 'Open Astation to switch to Astation mobile.');
    front(tester);
    await pump(tester);
    expect(controller(tester).selected, atem);
    expect(title, findsOneWidget);
    expect(gateway.talkCalls, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('an open canvas closes, and keeps what is on it', (tester) async {
    final gateway = await open(tester);
    final earlier = controller(tester).earlier;
    gateway.talkCanvas!
      ..draw(
        '[{"do":"add","kind":"box","id":"a","x":100,"y":100,"w":200,"h":100}]',
      )
      ..finish();
    await tester.tap(find.byTooltip('Canvas'));
    await pump(tester);
    expect(find.byKey(const ValueKey('paper')), findsOneWidget);
    // Its bar says so too when the panel behind it asks.
    gateway.tell(
      target: claude,
      entries: [
        ...talked,
        const TalkEntry(8, TalkEntryKind.allow, '', chat: 'Atem'),
      ],
    );
    await pump(tester);
    expect(find.text('Waiting for you'), findsWidgets);
    unawaited(asks(gateway, atem, yes: true));
    await pump(tester);
    expect(find.byKey(const ValueKey('paper')), findsNothing);
    expect(title, findsOneWidget);
    expect(earlier.canvas(claude).things, hasLength(1));

    // The earlier chat's drawing is only a line, the next chat's has its card.
    TalkEntry drawing(int id) => TalkEntry(
      id,
      TalkEntryKind.drawing,
      '',
      drawing: (isDone: true, drawn: 1, leftOut: 0),
    );
    gateway.tell(target: atem, entries: [drawing(20), ...switched]);
    await pump(tester);
    expect(find.text('Drew on the canvas'), findsOneWidget);
    expect(find.textContaining('The voice AI drew'), findsNothing);
    gateway.talkAsks!.canvas(atem)
      ..draw(
        '[{"do":"add","kind":"box","id":"b","x":100,"y":100,"w":200,"h":100}]',
      )
      ..finish();
    expect(earlier.canvas(claude).things.single.id, 'a');
    expect(earlier.canvas(atem).things.single.id, 'b');
    // As high as this phone's paper.
    expect(earlier.canvas(atem).height, greaterThan(1500));
    gateway.tell(
      target: atem,
      entries: [drawing(20), ...switched, drawing(21)],
    );
    await pump(tester);
    expect(find.text('Drew on the canvas'), findsOneWidget);
    expect(find.text('The voice AI drew 1 thing'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('hanging up says so, then all of it closes', (tester) async {
    final gateway = await open(tester);
    gateway.tell(target: claude, activity: TalkActivity.ending);
    await pump(tester);
    expect(find.text('Ending…'), findsOneWidget);
    // Also with the menu open.
    await tester.tap(row);
    await pump(tester);
    expect(find.text('Working · Claude on Truck'), findsOneWidget);
    gateway.tell(target: claude, phase: TalkPhase.over);
    await tester.pumpAndSettle();
    expect(find.text('Working · Claude on Truck'), findsNothing);
    expect(title, findsNothing);
    expect(controller(tester).selected, claude);

    // Small, its bar goes too.
    await tester.tap(wave);
    await pump(tester);
    gateway.tell(target: claude);
    await makeSmall(tester);
    gateway.tell(target: claude, phase: TalkPhase.over);
    await tester.pumpAndSettle();
    expect(pill, findsNothing);
    expect(controller(tester).talk.page, isNull);
    await close(tester, gateway);
  });

  for (final (size, text) in [
    (const Size(320, 568), 1.0),
    (const Size(320, 568), 3.0),
    (const Size(844, 390), 1.0),
  ]) {
    testWidgets('it fits ${size.width} by ${size.height}, text $text', (
      tester,
    ) async {
      final gateway = await open(tester, size: size, text: text);
      final name = find.descendant(
        of: row,
        matching: find.text('Relay reliability'),
      );
      final agent = find.descendant(
        of: row,
        matching: find.text('Claude on Genie'),
      );
      expect(
        tester.getRect(find.byIcon(Icons.keyboard_arrow_down_rounded)).right,
        lessThanOrEqualTo(size.width - 20),
      );
      // The name goes to "…" before "Claude on Genie" does.
      final whole = tester.renderObject<RenderBox>(agent);
      expect(whole.size.width, whole.getMaxIntrinsicWidth(double.infinity));
      expect(tester.getSize(name).width, greaterThan(40));
      gateway.tell(
        target: claude,
        entries: [
          ...talked,
          const TalkEntry(8, TalkEntryKind.allow, '', chat: 'Atem'),
        ],
      );
      await pump(tester);
      await tester.ensureVisible(find.text('Allow'));
      await pump(tester);
      await tester.tap(find.text('Allow').hitTestable());
      expect(gateway.talkCalls, ['allow true']);
      await tester.tap(row);
      await pump(tester);
      await tester.tap(find.text('Atem').hitTestable());
      await pump(tester);
      expect(gateway.talkCalls.last, 'switch atem-preview');
      await close(tester, gateway);
    });
  }
}
