import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/commands.dart';
import 'package:astation_mobile/src/discussion.dart';
import 'package:astation_mobile/src/earlier.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/message_status.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/talk.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'support/talk.dart';

/// Its voice reads for as long as it takes.
class _Phone extends PreviewGateway {
  _Phone() : super(signedIn: true);

  @override
  Future<bool> speak(
    String text, {
    required String language,
    required double speed,
  }) => Completer<bool>().future;
}

class _Paper implements TalkCanvas, TalkAsks {
  final drawn = <String>[];
  final asked = <AgentTarget>[];
  bool refuses = false;
  @override
  TalkCanvas canvas(AgentTarget target) {
    asked.add(target);
    return this;
  }

  @override
  Future<TalkAbout?> open(AgentTarget target, {required bool allowed}) async =>
      refuses
      ? throw const GatewayFailure(
          'not_opened',
          'Atem couldn’t be opened. Try again.',
        )
      : allowed
      ? (agent: 'Codex', chat: 'Atem', repo: 'Atem', host: 'Genie')
      : null;
  @override
  Future<String> see() async => '{"things":[]}';
  @override
  void draw(String changes) => drawn.add(changes);
  @override
  ({int drawn, int out}) finish() => (drawn: 6, out: 1);
  @override
  Future<List<String>> files() async => refuses
      ? throw const GatewayFailure(
          'canvas',
          'Open Astation to send the canvas.',
        )
      : ['picture', 'list'];
}

void main() {
  // The test font's letters are twice as wide as the app's.
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await (FontLoader(
      'PlexSans',
    )..addFont(rootBundle.load('assets/fonts/PlexSans.ttf'))).load();
  });

  const claude = PreviewGateway.claude, codex = PreviewGateway.codex;
  final composer = find.byKey(const ValueKey('message-composer'));
  final send = find.byKey(const ValueKey('send-message'));
  final wave = find.byTooltip('Real-time discussion');
  final title = find.text('Real-time discussion');
  final allow = find.text('Allow and start');
  final field = find.byKey(const ValueKey('discussion-card'));
  final bar = find.byKey(const ValueKey('talk-pill'));
  final paper = find.byKey(const ValueKey('paper'));

  // Its bars and its clock never settle.
  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<PreviewGateway> open(
    WidgetTester tester, {
    void Function(PreviewGateway)? setUp,
    String chat = 'Relay reliability',
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gateway = _Phone();
    setUp?.call(gateway);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(chat).last);
    await tester.tap(find.text(chat).last);
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> close(WidgetTester tester, PreviewGateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  /// Starts one for the first time and lets it talk.
  Future<void> start(WidgetTester tester, PreviewGateway gateway) async {
    await tester.tap(wave);
    await tester.pumpAndSettle();
    await tester.tap(allow);
    await pump(tester);
    gateway.tell();
    await pump(tester);
  }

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

  Discussion talkOf(WidgetTester tester) => tester
      .widget<ConversationPane>(find.byType(ConversationPane))
      .controller
      .talk;

  void leave(WidgetTester tester) => tester.binding
    ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
    ..handleAppLifecycleStateChanged(AppLifecycleState.hidden)
    ..handleAppLifecycleStateChanged(AppLifecycleState.paused);
  void comeBack(WidgetTester tester) => tester.binding
    ..handleAppLifecycleStateChanged(AppLifecycleState.hidden)
    ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
    ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);

  Color? colour(WidgetTester tester, Finder button) => tester
      .widget<IconButton>(
        find.ancestor(of: button, matching: find.byType(IconButton)).first,
      )
      .style
      ?.backgroundColor
      ?.resolve({});

  testWidgets(
    'the sound wave stands where Send stands while the box is empty',
    (tester) async {
      final gateway = await open(tester, chat: 'Astation mobile');
      final place = tester.getCenter(wave);
      expect(send, findsNothing);
      await tester.enterText(composer, ' ');
      await tester.pump();
      expect(send, findsNothing);
      await tester.enterText(composer, 'Hi');
      await tester.pump();
      expect(wave, findsNothing);
      expect(tester.getCenter(send), place);
      await tester.enterText(composer, '');
      await tester.pump();
      expect(send, findsNothing);
      expect(wave, findsOneWidget);

      await tester.tap(find.byTooltip('Voice input'));
      await pump(tester);
      expect(wave, findsNothing);
      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();
      expect(wave, findsOneWidget);

      gateway.picks = [
        (
          file: const ChatFile(
            id: 'a',
            name: 'a.log',
            size: 84000,
            mediaType: 'text/plain',
          ),
          refusal: null,
        ),
      ];
      await tester.tap(find.byTooltip('Add photos or files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Files'));
      await tester.pumpAndSettle();
      expect(wave, findsNothing);
      expect(send, findsOneWidget);
      await close(tester, gateway);
    },
  );

  testWidgets('it is off where nothing can be sent, and not among tasks', (
    tester,
  ) async {
    final gateway = await open(
      tester,
      chat: 'Astation mobile',
      setUp: (gateway) => gateway
        ..canSendTask = true
        ..access = DeviceAccess.view,
    );
    IconButton button() =>
        tester.widget<IconButton>(find.byKey(const ValueKey('discussion')));
    expect(button().onPressed, isNull);
    gateway
      ..access = DeviceAccess.control
      ..emit();
    await tester.pumpAndSettle();
    expect(button().onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey(('mode', 'Tasks'))));
    await tester.pumpAndSettle();
    expect(wave, findsNothing);
    expect(send, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a chat whose repo is unknown is allowed by itself', (
    tester,
  ) async {
    final gateway = await open(tester)
      ..repo = null;
    await start(tester, gateway);
    expect(gateway.talks.single.about.repo, 'Relay reliability');
    await tester.tap(find.byTooltip('End'));
    await tester.pumpAndSettle();
    await tester.tap(wave);
    await pump(tester);
    expect(allow, findsNothing);
    await tester.tap(find.byTooltip('End'));
    await tester.pumpAndSettle();

    gateway.repo = 'Relay reliability';
    await tester.tap(wave);
    await tester.pumpAndSettle();
    expect(allow, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('the owner is asked once per repo', (tester) async {
    final gateway = await open(tester);
    await tester.tap(wave);
    await tester.pumpAndSettle();
    expect(title, findsOneWidget);
    expect(
      find.text('In any language. The agents don’t hear it.'),
      findsOneWidget,
    );
    expect(
      find.text(
        'Talk about the work in any language. When you decide something, the '
        'voice AI gives it to Claude. It goes on when you leave Astation, '
        'until you end it.',
      ),
      findsOneWidget,
    );
    expect(find.text('From this repo, Atem will share:'), findsOneWidget);
    expect(find.text('•  This chat'), findsOneWidget);

    // Not a yes.
    await tester.fling(title, const Offset(0, 500), 2000);
    await tester.pumpAndSettle();
    expect(gateway.talks, isEmpty);
    await tester.tap(wave);
    await tester.pumpAndSettle();
    await tester.tap(allow);
    await pump(tester);
    expect(gateway.talks.single.target, claude);
    expect(gateway.talks.single.about, (
      agent: 'Claude',
      chat: 'Relay reliability',
      repo: 'Astation',
      host: 'Genie',
    ));
    expect(find.text('Starting…'), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);
    await tester.tap(find.byTooltip('End'));
    await tester.pumpAndSettle();
    expect(gateway.talkCalls, ['end']);
    expect(title, findsNothing);

    await tester.tap(wave);
    await pump(tester);
    expect(allow, findsNothing);
    expect(gateway.talks, hasLength(2));
    expect(gateway.talks.last.id, isNot(gateway.talks.first.id));
    await close(tester, gateway);
  });

  testWidgets('the panel says why it can’t start', (tester) async {
    final gateway = await open(tester, setUp: (g) => g.voice = false);
    await tester.tap(wave);
    await tester.pumpAndSettle();
    expect(
      find.text('Voice isn’t set up on your Station yet.'),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(title, findsNothing);

    gateway.voice = true;
    gateway.speech.allowed = false;
    await tester.tap(wave);
    await tester.pumpAndSettle();
    await tester.tap(allow);
    await tester.pumpAndSettle();
    expect(
      find.text('Allow microphone access in Settings to start a discussion.'),
      findsOneWidget,
    );
    // Neither the Station nor Agora heard of it.
    expect(gateway.talks, isEmpty);
    expect(gateway.awakeFor, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('pulled down only the sound wave shows it and brings it back', (
    tester,
  ) async {
    final gateway = await open(tester);
    expect(colour(tester, wave), AppColors.sage);
    await start(tester, gateway);
    expect(
      find.textContaining('Knows Claude’s latest: this chat up to'),
      findsOneWidget,
    );
    expect(
      find.text('Not yet. The backup works, but a restore was never tried.'),
      findsOneWidget,
    );
    await sweepDown(tester);
    expect(gateway.talkCalls, isEmpty);
    expect(bar, findsNothing);
    expect(colour(tester, wave), AppColors.deep);
    expect(find.byTooltip('Voice input'), findsNothing);
    expect(find.byTooltip('Listen'), findsNothing);

    // The way back stays when something is in the box.
    await tester.enterText(composer, 'Meanwhile');
    await tester.pump();
    expect(send, findsOneWidget);
    gateway.tell(activity: TalkActivity.asking);
    // Beside it and Android's Back are ways down too.
    for (final close in [
      () => tester.tapAt(const Offset(195, 20)),
      tester.binding.handlePopRoute,
    ]) {
      await tester.tap(wave);
      await pump(tester);
      expect(find.text('Asking Claude'), findsOneWidget);
      await close();
      await pump(tester);
      expect(title, findsNothing);
      expect(bar, findsNothing);
      expect(composer, findsOneWidget);
    }
    expect(gateway.talks, hasLength(1));
    expect(gateway.talkCalls, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('the bar’s dash hides it everywhere', (tester) async {
    final gateway = await open(tester);
    final dash = find.byTooltip('Hide');
    await tester.tap(wave);
    await tester.pumpAndSettle();
    expect(dash, findsNothing);
    await tester.tap(allow);
    await pump(tester);
    gateway.tell();
    await pump(tester);
    expect(dash, findsNothing);
    await makeSmall(tester);
    final buttons = [
      for (final name in ['Mute', 'Hide', 'Make it large', 'End'])
        tester.getCenter(find.byTooltip(name)).dx,
    ];
    expect(buttons, [...buttons]..sort());
    await tester.tap(dash);
    await pump(tester);
    expect(bar, findsNothing);
    expect(colour(tester, wave), AppColors.deep);

    Future<void> canvas() async {
      await tester.tap(find.byTooltip('Add photos or files'));
      await pump(tester);
      await tester.tap(find.text('Canvas'));
      await pump(tester);
      await pump(tester);
      expect(paper, findsOneWidget);
      expect(find.byType(TalkBar), findsNothing);
      expect(bar, findsNothing);
      await tester.tap(find.byTooltip('Close'));
      await pump(tester);
    }

    await canvas();
    await tester.tap(find.byTooltip('Back to chats'));
    await tester.pump(const Duration(seconds: 1));
    for (final tab in ['Agents', 'Account', 'Chats']) {
      await tester.tap(find.text(tab).last);
      await pump(tester);
      expect(bar, findsNothing, reason: tab);
    }
    await tester.tap(find.text('Astation mobile').last);
    await pump(tester);
    expect(bar, findsNothing);
    await canvas();
    expect(gateway.talkCalls, isNot(contains('end')));

    // Large again, over its own chat.
    await tester.tap(wave);
    await pump(tester);
    expect(title, findsOneWidget);
    expect(gateway.watched.last, claude);
    expect(gateway.talks, hasLength(1));
    await makeSmall(tester);
    expect(bar, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('hidden, it comes back small when it needs the owner', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    await sweepDown(tester);
    final waits = find.descendant(
      of: bar,
      matching: find.text('Waiting for you'),
    );
    Future<void> tell(TalkEntry entry) async {
      gateway.tell(entries: [...talked, entry]);
      await pump(tester);
    }

    await tell(const TalkEntry(8, TalkEntryKind.voice, 'And now?'));
    expect(bar, findsNothing);
    await tell(card(TalkCardState.open));
    expect(title, findsNothing);
    expect(waits, findsOneWidget);
    // Hidden again, it stays so while the same one waits.
    await tester.tap(find.byTooltip('Hide'));
    await tell(card(TalkCardState.open, text: 'Test a restore.'));
    expect(bar, findsNothing);
    await tell(const TalkEntry(9, TalkEntryKind.allow, '', chat: 'Atem'));
    expect(waits, findsOneWidget);
    // After that it is the bar as before.
    await tell(card(TalkCardState.sent));
    expect(waits, findsNothing);
    expect(
      find.descendant(of: bar, matching: find.text('Discussion')),
      findsOneWidget,
    );
    await close(tester, gateway);
  });

  testWidgets('hidden, it comes back when it ended by itself', (tester) async {
    const quiet = 'The discussion ended because it was quiet.';
    for (final why in [quiet, '']) {
      final gateway = await open(tester);
      await start(tester, gateway);
      await sweepDown(tester);
      gateway.tell(phase: TalkPhase.over, why: why);
      await tester.pumpAndSettle();
      // The owner said goodbye.
      expect(bar, why.isEmpty ? findsNothing : findsOneWidget);
      expect(find.byTooltip('Hide'), findsNothing);
      expect(colour(tester, wave), AppColors.sage);
      if (why.isNotEmpty) {
        await tester.tap(find.text('The discussion ended'));
        await pump(tester);
        expect(find.text(why), findsOneWidget);
        // Then there is nothing to hide.
        await sweepDown(tester);
        expect(bar, findsNothing);
        expect(talkOf(tester).page, isNull);
      }
      await close(tester, gateway);
    }
  });

  for (final (size, text, hasLarge) in const [
    (Size(320, 568), 1.0, false),
    (Size(320, 568), 2.0, false),
    (Size(360, 780), 1.0, true),
    (Size(390, 844), 1.0, true),
    (Size(390, 844), 2.0, true),
  ]) {
    testWidgets('the bar’s words fit ${size.width.round()} px, text ×$text', (
      tester,
    ) async {
      final gateway = await open(tester);
      await start(tester, gateway);
      await makeSmall(tester);
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = text;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      gateway.tell(entries: [...talked, card(TalkCardState.open)]);
      await pump(tester);
      expect(tester.takeException(), isNull);
      final words = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.text('Waiting for you'),
          matching: find.byType(RichText),
        ),
      );
      expect(words.didExceedMaxLines, isFalse);
      expect(
        words.size.width,
        greaterThanOrEqualTo(words.getMaxIntrinsicWidth(double.infinity)),
      );
      for (final name in ['Mute', 'Hide', 'End']) {
        expect(find.byTooltip(name).hitTestable(), findsOneWidget);
      }
      expect(find.byTooltip('Make it large'), findsNWidgets(hasLarge ? 1 : 0));
      await tester.tap(find.text('Waiting for you'));
      await pump(tester);
      expect(title, findsOneWidget);
      await close(tester, gateway);
    });
  }

  testWidgets('it ends the reading aloud', (tester) async {
    final gateway = await open(tester);
    await tester.tap(find.byTooltip('Listen'));
    await pump(tester);
    expect(find.text('Reading aloud'), findsOneWidget);
    final reading = gateway.awakeFor.single;
    await tester.tap(wave);
    await tester.pumpAndSettle();
    expect(gateway.awakeFor, {reading});
    await tester.tap(allow);
    await pump(tester);
    expect(find.text('Reading aloud'), findsNothing);
    expect(gateway.awakeFor, hasLength(1));
    expect(gateway.awakeFor, isNot(contains(reading)));
    await close(tester, gateway);
  });

  testWidgets('it can be reached while its host is away', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    await makeSmall(tester);
    gateway.drop();
    await pump(tester);
    expect(find.byKey(const ValueKey('chat-host-away')), findsOneWidget);
    await tester.tap(find.text('Discussion'));
    await pump(tester);
    expect(title, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('the card is sent, edited or put away', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    void show(TalkCardState state, {String text = work, String? problem}) =>
        gateway.tell(
          activity: TalkActivity.confirming,
          entries: [
            ...talked,
            card(state, text: text, problem: problem),
          ],
        );
    show(TalkCardState.open);
    await pump(tester);
    expect(find.text('Send this to Claude?'), findsOneWidget);
    expect(find.text('Say “send it”'), findsOneWidget);

    await tester.tap(find.text('Edit'));
    await pump(tester);
    expect(gateway.talkCalls, ['edit']);
    expect(tester.widget<TextField>(field).controller!.text, work);
    await tester.enterText(field, '/clear');
    show(
      TalkCardState.open,
      text: '/clear',
      problem: 'A message can’t start with / or !',
    );
    await pump(tester);
    expect(find.text('A message can’t start with / or !'), findsOneWidget);
    await tester.tap(find.text('Send'), warnIfMissed: false);
    expect(gateway.talkCalls, ['edit', 'edit /clear']);
    await tester.enterText(field, 'Test a restore.');
    show(TalkCardState.open, text: 'Test a restore.');
    await pump(tester);
    await tester.tap(find.text('Send'));
    expect(gateway.talkCalls.skip(2), ['edit Test a restore.', 'send']);

    show(TalkCardState.sending, text: 'Test a restore.');
    await pump(tester);
    expect(field, findsNothing);
    expect(find.text('Sending to Claude'), findsOneWidget);
    show(TalkCardState.sent);
    await pump(tester);
    expect(find.text('Sent to Claude'), findsOneWidget);
    show(TalkCardState.failed, problem: 'Another device controls this agent.');
    await pump(tester);
    expect(find.text('Not sent to Claude'), findsOneWidget);
    expect(
      find.text('Another device controls this agent. It waits in the chat.'),
      findsOneWidget,
    );
    show(TalkCardState.open);
    await pump(tester);
    gateway.talkCalls.clear();
    await tester.tap(find.text('Not now'));
    expect(gateway.talkCalls, ['drop']);
    await close(tester, gateway);
  });

  testWidgets('a new card comes into sight, the reader’s place stays else', (
    tester,
  ) async {
    final gateway = await open(tester);
    tester.view.physicalSize = const Size(390, 520);
    await tester.pumpAndSettle();
    await start(tester, gateway);
    final scroll = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(BottomSheet),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    expect(scroll.extentAfter, 0);
    // The end stays in sight as words come.
    gateway.tell(
      entries: [
        ...talked,
        const TalkEntry(8, TalkEntryKind.voice, 'I read the chat again.'),
      ],
    );
    await pump(tester);
    expect(scroll.extentAfter, 0);
    await tester.drag(find.byType(BottomSheet), const Offset(0, 120));
    await pump(tester);
    final read = scroll.pixels;
    expect(scroll.extentAfter, greaterThan(50));
    gateway.tell(
      entries: [
        ...talked,
        const TalkEntry(8, TalkEntryKind.voice, 'I read the chat again. And'),
        const TalkEntry(9, TalkEntryKind.user, 'OK'),
      ],
    );
    await pump(tester);
    expect(scroll.pixels, read);
    gateway.tell(entries: [...talked, card(TalkCardState.open)]);
    await pump(tester);
    expect(scroll.extentAfter, 0);
    await close(tester, gateway);
  });

  testWidgets('mute, unmute and the time', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    gateway.tell(
      startedAt: DateTime.now().subtract(const Duration(seconds: 83)),
    );
    await pump(tester);
    // The chat's times may be 1:20 AM.
    expect(find.textContaining(RegExp(r'^1:2\d$')), findsOneWidget);
    await tester.tap(find.byTooltip('Mute'));
    gateway.tell(activity: TalkActivity.muted);
    await pump(tester);
    expect(find.text('Muted'), findsOneWidget);
    await tester.tap(find.byTooltip('Unmute'));
    expect(gateway.talkCalls, ['mute true', 'mute false']);
    await close(tester, gateway);
  });

  testWidgets('small, it has the time, Mute, large and End', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    expect(find.byTooltip('Close'), findsNothing);
    await tester.tap(find.byTooltip('Make it small'));
    gateway.tell(
      startedAt: DateTime.now().subtract(const Duration(seconds: 83)),
    );
    await pump(tester);
    expect(title, findsNothing);
    expect(gateway.awakeFor, hasLength(1));
    Finder there(Finder what) => find.descendant(of: bar, matching: what);
    expect(there(find.text('Discussion')), findsOneWidget);
    expect(there(find.textContaining('1:2')), findsOneWidget);
    await tester.tap(there(find.byTooltip('Mute')));
    gateway.tell(activity: TalkActivity.muted);
    await pump(tester);
    expect(there(find.byTooltip('Unmute')), findsOneWidget);

    // The same words as before.
    await tester.tap(there(find.byTooltip('Make it large')));
    await pump(tester);
    expect(bar, findsNothing);
    expect(find.text('那先测恢复，缓存放到后面。'), findsOneWidget);
    await tester.tap(find.byTooltip('Make it small'));
    await pump(tester);
    await tester.tap(there(find.byTooltip('End')));
    await pump(tester);
    expect(bar, findsNothing);
    expect(gateway.talkCalls, ['mute true', 'end']);
    expect(gateway.awakeFor, isEmpty);
    expect(gateway.talks, hasLength(1));
    await close(tester, gateway);
  });

  testWidgets('it stands on every page and comes back at its own chat', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    await makeSmall(tester);
    await tester.tap(find.byTooltip('Back to chats'));
    await tester.pump(const Duration(seconds: 1));
    for (final tab in ['Agents', 'Account', 'Chats']) {
      await tester.tap(find.text(tab).last);
      await pump(tester);
      expect(bar, findsOneWidget, reason: tab);
    }

    await tester.tap(find.text('Astation mobile').last);
    await pump(tester);
    expect(find.byTooltip('Back to chats'), findsOneWidget);
    expect(bar, findsOneWidget);
    expect(find.byTooltip('Voice input'), findsNothing);
    // It hides neither the page's header nor the message box.
    final place = tester.getRect(bar);
    expect(
      place.top,
      greaterThan(tester.getRect(find.byTooltip('Back to chats')).bottom),
    );
    expect(place.bottom, lessThan(tester.getRect(composer).top));

    await tester.tap(wave);
    await pump(tester);
    expect(title, findsOneWidget);
    expect(
      find.text('Did it ever test a restore from backup?'),
      findsOneWidget,
    );
    expect(gateway.talks, hasLength(1));
    expect(gateway.talkCalls, isEmpty);
    await makeSmall(tester);
    expect(find.text('Relay reliability'), findsOneWidget);
    expect(find.text('Astation mobile'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('it stands over Tasks and CMD, clear of the first row', (
    tester,
  ) async {
    final gateway = await open(
      tester,
      chat: 'Astation mobile',
      setUp: (gateway) => gateway
        ..canSendTask = true
        ..tasks = [PreviewGateway.task('one', MessageStatus.sent, n: 0)],
    );
    gateway.commands.states.add(
      const CommandsState(
        hosts: {
          'genie-preview': CommandSwitch(on: true, ready: true, manages: true),
        },
      ),
    );
    await start(tester, gateway);
    await makeSmall(tester);
    double above() =>
        tester.widget<ChatTimeline>(find.byType(ChatTimeline)).above;
    final page = find.byKey(const ValueKey('conversation-swipe'));
    final ground = find.ancestor(
      of: bar,
      matching: find.byWidgetPredicate(
        (widget) => widget is ColoredBox && widget.color == AppColors.surface,
      ),
    );
    for (final tab in ['Tasks', 'CMD', 'Chat']) {
      await tester.tap(find.byKey(ValueKey(('mode', tab))));
      await pump(tester);
      expect(bar, findsOneWidget, reason: tab);
      expect(above(), greaterThan(tester.getSize(bar).height), reason: tab);
      // No message shows around it.
      final under = tester.getRect(ground.first);
      expect(under.topLeft, tester.getRect(page).topLeft, reason: tab);
      expect(under.right, tester.getRect(page).right, reason: tab);
      expect(under.bottom, greaterThan(tester.getRect(bar).bottom));
    }
    await tester.tap(find.byTooltip('End'));
    await pump(tester);
    expect(above(), 0);
    await close(tester, gateway);
  });

  testWidgets(
    'it stands over another chat’s canvas, and large it closes that',
    (tester) async {
      final gateway = await open(tester);
      await start(tester, gateway);
      await makeSmall(tester);
      Future<void> openCanvas() async {
        await tester.tap(find.byTooltip('Add photos or files'));
        await pump(tester);
        await tester.tap(find.text('Canvas'));
        await pump(tester);
        await pump(tester);
        expect(paper, findsOneWidget);
      }

      // Its own chat's canvas has the bar with its words.
      await openCanvas();
      expect(find.byType(TalkBar), findsOneWidget);
      expect(bar.hitTestable(), findsNothing);
      await tester.tap(find.byTooltip('Close'));
      await pump(tester);

      await tester.tap(find.byTooltip('Back to chats'));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Astation mobile').last);
      await pump(tester);
      await openCanvas();
      expect(find.byType(TalkBar), findsNothing);
      expect(bar.hitTestable(), findsOneWidget);
      expect(
        tester.getRect(bar.hitTestable()).bottom,
        lessThanOrEqualTo(tester.getRect(paper).top),
      );
      expect(gateway.talkCalls, isNot(contains('end')));
      await tester.tap(find.text('Discussion').hitTestable());
      await pump(tester);
      await pump(tester);
      expect(paper, findsNothing);
      expect(title, findsOneWidget);
      expect(gateway.watched.last, claude);
      await close(tester, gateway);
    },
  );

  testWidgets('signing out or losing access ends it, small or large', (
    tester,
  ) async {
    for (final (small, signedIn) in [
      (true, false),
      (false, false),
      (true, true),
      (false, true),
    ]) {
      final gateway = await open(tester);
      await start(tester, gateway);
      if (small) await makeSmall(tester);
      gateway
        ..signedIn = signedIn
        ..access = DeviceAccess.revoked
        ..emit();
      await tester.pumpAndSettle();
      expect(title, findsNothing);
      expect(bar, findsNothing);
      expect(gateway.talkCalls, ['end']);
      expect(gateway.awakeFor, isEmpty);
      await close(tester, gateway);
    }
  });

  for (final why in [
    'The discussion ended because it was quiet.',
    'This phone couldn’t listen, so the discussion ended.',
    'The connection to your Station was lost.',
  ]) {
    testWidgets('it stays with its words: $why', (tester) async {
      final gateway = await open(tester);
      await start(tester, gateway);
      gateway.tell(phase: TalkPhase.over, why: why);
      await tester.pumpAndSettle();
      expect(find.text(why), findsOneWidget);
      expect(find.byTooltip('Mute'), findsNothing);
      // What was said is still there to read.
      expect(find.text('那先测恢复，缓存放到后面。'), findsOneWidget);
      expect(gateway.awakeFor, isEmpty);
      expect(gateway.talkCalls, isEmpty);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(title, findsNothing);

      // The next one is new.
      await tester.tap(wave);
      await pump(tester);
      expect(find.text(why), findsNothing);
      expect(gateway.talks, hasLength(2));
      await close(tester, gateway);
    });
  }

  testWidgets('it goes on when Astation is left, with the same panel', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    leave(tester);
    await tester.idle();
    expect(gateway.talkCalls, isEmpty);
    expect(gateway.awakeFor, hasLength(1));
    gateway.tell(
      entries: [
        ...talked,
        const TalkEntry(8, TalkEntryKind.voice, 'I read the chat again.'),
      ],
    );
    await tester.idle();
    comeBack(tester);
    await pump(tester);
    expect(find.text('I read the chat again.'), findsOneWidget);
    expect(find.byTooltip('End'), findsOneWidget);
    expect(gateway.talks, hasLength(1));
    expect(gateway.talkCalls, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('ended from its notification, nothing is left of it', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    leave(tester);
    gateway.tell(phase: TalkPhase.over);
    await tester.idle();
    comeBack(tester);
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(colour(tester, wave), AppColors.sage);
    expect(gateway.awakeFor, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('it doesn’t start once Astation was left', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    await tester.tap(find.byTooltip('End'));
    await tester.pumpAndSettle();
    final repo = gateway.repoBarrier = Completer<void>();
    await tester.tap(wave);
    await tester.pump();
    leave(tester);
    repo.complete();
    await tester.idle();
    comeBack(tester);
    await pump(tester);
    expect(
      find.text('The discussion couldn’t start. Try again.'),
      findsOneWidget,
    );
    expect(gateway.talks, hasLength(1));
    await close(tester, gateway);
  });

  testWidgets('one that ended small waits there with its reason', (
    tester,
  ) async {
    const why = 'The discussion ended because it was quiet.';
    for (final way in ['Make it large', 'Close', 'Real-time discussion']) {
      final gateway = await open(tester);
      await start(tester, gateway);
      await makeSmall(tester);
      leave(tester);
      gateway.tell(phase: TalkPhase.over, why: why);
      await tester.idle();
      comeBack(tester);
      await tester.pumpAndSettle();
      expect(find.text('The discussion ended'), findsOneWidget);
      expect(find.byTooltip('Mute'), findsNothing);
      expect(colour(tester, wave), AppColors.sage);
      expect(gateway.awakeFor, isEmpty);
      await tester.tap(find.byTooltip(way));
      await pump(tester);
      expect(bar, findsNothing);
      expect(find.text(why), findsNWidgets(way == 'Make it large' ? 1 : 0));
      expect(gateway.talks, hasLength(way == 'Real-time discussion' ? 2 : 1));
      if (way == 'Make it large') {
        await tester.tap(find.byTooltip('Close'));
        await tester.pumpAndSettle();
        expect(title, findsNothing);
        expect(bar, findsNothing);
      }
      expect(gateway.talkCalls, isEmpty);
      await close(tester, gateway);
    }
  });

  testWidgets('one that ended small gives its reason over its own chat', (
    tester,
  ) async {
    const why = 'The discussion ended because it was quiet.';
    final gateway = await open(tester);
    await start(tester, gateway);
    await makeSmall(tester);
    final workspace = tester
        .widget<ConversationPane>(find.byType(ConversationPane))
        .controller;
    workspace.selected = codex;
    gateway
      ..tell(phase: TalkPhase.over, why: why)
      ..emit();
    await pump(tester);
    expect(workspace.selected, codex);
    await tester.tap(find.text('The discussion ended'));
    await pump(tester);
    expect(find.text(why), findsOneWidget);
    expect(workspace.selected, claude);
    await close(tester, gateway);
  });

  testWidgets('an older one’s late words are dropped', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    await tester.tap(find.byTooltip('End'));
    await tester.pumpAndSettle();
    gateway.tell(phase: TalkPhase.over, why: 'Late');
    await tester.pumpAndSettle();
    expect(find.text('Late'), findsNothing);
    await tester.tap(wave);
    await pump(tester);
    gateway.talkStates.add(
      TalkState(id: gateway.talks.first.id, phase: TalkPhase.over, why: 'Late'),
    );
    await pump(tester);
    expect(find.text('Late'), findsNothing);
    expect(find.text('Starting…'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('what it sent says so', (tester) async {
    final gateway = await open(
      tester,
      chat: 'Astation mobile',
      setUp: (gateway) => gateway
        ..sent[PreviewGateway.codex] = [
          ChatMessage(
            id: 'sent',
            role: MessageRole.user,
            markdown: 'Test a restore.',
            createdAt: DateTime(2026, 12, 30, 8, 52),
            discussed: true,
          ),
        ]
        ..sending = const [
          SendingMessage(
            requestId: 'r',
            text: 'Then cache the dependencies.',
            files: [],
            state: SendingState.sent,
            sent: 0,
            total: 0,
            discussed: true,
          ),
        ],
    );
    expect(find.textContaining('From your discussion · '), findsNWidgets(2));
    await close(tester, gateway);
  });

  for (final dark in [false, true]) {
    for (final (size, text, keyboard) in const [
      (Size(320, 568), 1.0, 0.0),
      (Size(320, 568), 2.0, 0.0),
      (Size(390, 844), 3.0, 336.0),
      (Size(667, 375), 1.0, 0.0),
      (Size(667, 375), 1.0, 200.0),
      (Size(667, 375), 2.0, 0.0),
    ]) {
      testWidgets(
        'nothing overflows at ${size.width.round()}×${size.height.round()}, '
        'text ×$text, keyboard $keyboard${dark ? ', dark' : ''}',
        (tester) async {
          tester.platformDispatcher.platformBrightnessTestValue = dark
              ? Brightness.dark
              : Brightness.light;
          addTearDown(tester.platformDispatcher.clearAllTestValues);
          final gateway = await open(
            tester,
            setUp: (gateway) => gateway.claudeActivity = AgentActivity.ready,
          );
          tester.view.physicalSize = size;
          tester.platformDispatcher.textScaleFactorTestValue = text;
          await tester.pumpAndSettle();
          await tester.tap(wave);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          await tester.ensureVisible(allow);
          await tester.pumpAndSettle();
          await tester.tap(allow);
          await pump(tester);
          gateway.tell(activity: TalkActivity.asking);
          await pump(tester);
          expect(tester.takeException(), isNull);
          talkOf(tester).shrink();
          tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
          await pump(tester);
          expect(tester.takeException(), isNull);
          // What there is no room for is behind the message box.
          await tester.tap(composer);
          await pump(tester);
          expect(title, findsNothing);
          tester.view.viewInsets = FakeViewPadding.zero;
          await pump(tester);
          await tester.tap(
            find.descendant(of: bar, matching: find.text('Discussion')),
          );
          gateway.tell(
            activity: TalkActivity.confirming,
            entries: [...talked, card(TalkCardState.open)],
          );
          await pump(tester);
          await tester.ensureVisible(find.text('Edit'));
          await pump(tester);
          await tester.tap(find.text('Edit'));
          tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
          await pump(tester);
          expect(tester.takeException(), isNull);
          final bottom = size.height - keyboard;
          expect(
            tester.getRect(find.byTooltip('End')).bottom,
            lessThanOrEqualTo(bottom),
          );
          if (text == 1) {
            final buttons = tester.getRect(find.text('Send'));
            expect(
              buttons.bottom,
              lessThanOrEqualTo(tester.getRect(find.byTooltip('End')).top),
            );
          }
          tester.view.viewInsets = FakeViewPadding.zero;
          gateway.tell(
            phase: TalkPhase.over,
            why: 'The discussion ended because it was quiet.',
          );
          await tester.pumpAndSettle();
          await close(tester, gateway);
        },
      );
    }
  }

  test('the repos are kept per account and gone after a sign-out', () async {
    final folder = await Directory.systemTemp.createTemp('talks');
    addTearDown(() => folder.delete(recursive: true));
    Earlier earlier() => Earlier(() async => folder.path);
    var kept = earlier()..open('a');
    expect(await kept.mayTalkAbout('Portal'), isFalse);
    kept.allowTalkAbout('Portal');
    expect(await kept.mayTalkAbout('Portal'), isTrue);
    expect(await kept.mayTalkAbout('Vox'), isFalse);
    kept = earlier()..open('a');
    expect(await kept.mayTalkAbout('Portal'), isTrue);
    kept.open('b');
    expect(await kept.mayTalkAbout('Portal'), isFalse);
    kept.allowTalkAbout('Vox');
    await kept.clear();
    expect(await folder.list().isEmpty, isTrue);
    kept = earlier()..open('b');
    expect(await kept.mayTalkAbout('Vox'), isFalse);
  });

  group('the channel', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('build.agora.astation/mobile.v1');
    const events = EventChannel('build.agora.astation/talk.v1');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late List<(String, Object?)> calls;
    Object? Function(MethodCall) answer = (_) => null;
    setUp(() {
      calls = [];
      answer = (_) => null;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add((call.method, call.arguments));
        return answer(call);
      });
    });
    tearDown(() {
      messenger
        ..setMockMethodCallHandler(channel, null)
        ..setMockStreamHandler(events, null);
    });

    test('carries a discussion as both phones read it', () async {
      const gateway = NativeGateway();
      final canvas = _Paper();
      answer = (call) => switch (call.method) {
        'talkRepo' => 'Portal',
        'offersTalk' => true,
        _ => null,
      };
      expect(await gateway.talkRepo('genie', 'portal-2'), 'Portal');
      expect(await gateway.offersTalk('context'), isTrue);
      await gateway.startTalk(
        'context',
        7,
        claude,
        (agent: 'Claude', chat: 'portal-2', repo: 'Portal', host: 'Genie'),
        agents: [
          (target: claude, chat: 'portal-2', about: 'Claude on Genie'),
          (target: codex, chat: 'atem', about: 'Codex on Genie'),
        ],
        asks: canvas,
        language: 'zh-CN',
      );
      await gateway.tellTalkAgents([
        (target: claude, chat: 'portal-2', about: 'Claude on Genie'),
      ]);
      await gateway.switchTalk(codex);
      await gateway.allowTalkChat(true);
      await gateway.rememberTalk([(user: 'Tested?', voice: '')]);
      await gateway.muteTalk(true);
      await gateway.editTalkCard();
      await gateway.editTalkCard('Yes');
      await gateway.sendTalkCard();
      await gateway.dropTalkCard();
      await gateway.useTalkCanvas();
      await gateway.leaveOutTalkCanvas();
      await gateway.endTalk();
      expect(calls.map((call) => call.$1), [
        'talkRepo', 'offersTalk', 'startTalk', 'tellTalkAgents', //
        'switchTalk', 'allowTalkChat', 'rememberTalk', 'muteTalk', //
        'editTalkCard', 'editTalkCard', 'sendTalkCard', 'dropTalkCard', //
        'useTalkCanvas', 'leaveOutTalkCanvas', 'endTalk',
      ]);
      expect(calls.first.$2, {'host': 'genie', 'folder': 'portal-2'});
      expect(calls[2].$2, {
        'context': 'context',
        'id': 7,
        'target': claude.toJson(),
        'about': {
          'agent': 'Claude',
          'chat': 'portal-2',
          'repo': 'Portal',
          'host': 'Genie',
        },
        'agents': [
          {
            'target': claude.toJson(),
            'chat': 'portal-2',
            'about': 'Claude on Genie',
          },
          {'target': codex.toJson(), 'chat': 'atem', 'about': 'Codex on Genie'},
        ],
        'language': 'zh-CN',
      });
      expect(calls[3].$2, {
        'agents': [
          {
            'target': claude.toJson(),
            'chat': 'portal-2',
            'about': 'Claude on Genie',
          },
        ],
      });
      expect(calls[4].$2, {'target': codex.toJson()});
      expect(calls[5].$2, {'allowed': true});
      expect(calls[6].$2, {
        'rounds': [
          {'user': 'Tested?', 'voice': ''},
        ],
      });
      expect(calls[8].$2, isEmpty);
      expect(calls[9].$2, {'text': 'Yes'});

      // The other way: the native side asks for a chat and its canvas.
      Future<Object?> ask(String method, [Map<String, Object?>? more]) async {
        const codec = StandardMethodCodec();
        final answer = Completer<ByteData?>();
        await messenger.handlePlatformMessage(
          'build.agora.astation/talk-asks.v1',
          codec.encodeMethodCall(
            MethodCall(method, {'target': codex.toJson(), ...?more}),
          ),
          answer.complete,
        );
        return codec.decodeEnvelope((await answer.future)!);
      }

      expect(await ask('see'), '{"things":[]}');
      expect(await ask('draw', {'changes': '[null]'}), isNull);
      expect(await ask('finish'), [6, 1]);
      expect(await ask('files'), ['picture', 'list']);
      expect(await ask('open', {'allowed': false}), isNull);
      expect(await ask('open', {'allowed': true}), {
        'agent': 'Codex',
        'chat': 'Atem',
        'repo': 'Atem',
        'host': 'Genie',
      });
      canvas.refuses = true;
      for (final (method, why) in [
        ('files', 'Open Astation to send the canvas.'),
        ('open', 'Atem couldn’t be opened. Try again.'),
      ]) {
        await expectLater(
          ask(method),
          throwsA(
            isA<PlatformException>().having(
              (failure) => failure.message,
              'message',
              why,
            ),
          ),
        );
      }
      expect(canvas.drawn, ['[null]']);
      expect(canvas.asked, everyElement(codex));

      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(
          onListen: (_, sink) => sink.success({
            'id': 7,
            'target': claude.toJson(),
            'agent': 'Claude',
            'firstAgent': 'Claude',
            'state': 'over',
            'why': 'Gone.',
            'activity': 'listening',
            'muted': false,
            'entries': <Object?>[],
          }),
        ),
      );
      final state = await gateway.talk.first;
      expect((state.id, state.phase, state.why), (7, TalkPhase.over, 'Gone.'));
    });

    test('carries what the voice AI draws', () {
      final json = jsonDecode(
        File(
          '../native-remote/Tests/AstationRemoteTests/Fixtures/'
          'talk-canvas.json',
        ).readAsStringSync(),
      );
      final state = TalkState.fromJson({
        ...json as Map<String, Object?>,
        'id': 1,
        'target': claude.toJson(),
      });
      expect(state.activity, TalkActivity.drawing);
      expect(state.entries.map((entry) => entry.drawing), [
        (isDone: true, drawn: 6, leftOut: 1),
        null,
        (isDone: false, drawn: 0, leftOut: 0),
      ]);
      expect(state.entries.map((entry) => entry.hasCanvas), [
        false,
        true,
        false,
      ]);
    });

    test('carries the switch to another chat', () {
      final json = jsonDecode(
        File(
          '../native-remote/Tests/AstationRemoteTests/Fixtures/'
          'talk-switch.json',
        ).readAsStringSync(),
      );
      final state = TalkState.fromJson({
        ...json as Map<String, Object?>,
        'id': 1,
        'target': codex.toJson(),
        'remembers': 3,
      });
      expect((state.activity, state.remembers), (TalkActivity.ending, 3));
      expect((state.target, state.firstAgent), (codex, 'Claude'));
      final time = DateTime.fromMillisecondsSinceEpoch(60000);
      expect(
        [
          for (final entry in state.entries)
            (entry.kind, entry.chat, entry.agent, entry.knownUpTo),
        ],
        [
          (TalkEntryKind.card, '', 'Claude', null),
          (TalkEntryKind.switched, 'Atem', 'Codex', time),
          (TalkEntryKind.allow, 'Vox', null, null),
        ],
      );
    });

    test('one use doesn’t switch the screen off for another', () async {
      const gateway = NativeGateway();
      await gateway.keepAwake('voice input', true);
      await gateway.keepAwake('discussion', true);
      await gateway.keepAwake('voice input', false);
      await gateway.keepAwake('voice input', false);
      expect(calls, hasLength(1));
      await gateway.keepAwake('discussion', false);
      expect(calls.map((call) => call.$2), [
        {'on': true},
        {'on': false},
      ]);
    });
  });
}
