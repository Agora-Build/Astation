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
    for (final font in ['PlexSans', 'PlexSerif', 'PlexMono']) {
      await (FontLoader(
        font,
      )..addFont(rootBundle.load('assets/fonts/$font.ttf'))).load();
    }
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
    await tester.tap(roundButton('End'));
    await tester.pumpAndSettle();
    await tester.tap(wave);
    await pump(tester);
    expect(allow, findsNothing);
    await tester.tap(roundButton('End'));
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
    await tester.tap(roundButton('End'));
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
                of: find.descendant(
                  of: find.byType(BottomSheet),
                  matching: find.byType(CustomScrollView),
                ),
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
    // The link comes into sight like a card.
    await tester.drag(find.byType(BottomSheet), const Offset(0, 120));
    await pump(tester);
    expect(scroll.extentAfter, greaterThan(50));
    gateway.tell(
      entries: [
        ...talked,
        card(TalkCardState.open),
        const TalkEntry(9, TalkEntryKind.invite, ''),
      ],
    );
    await pump(tester);
    expect(scroll.extentAfter, 0);
    await close(tester, gateway);
  });

  testWidgets('people are added with a link', (tester) async {
    final gateway = await open(tester);
    Future<void> tell(List<TalkEntry> entries) async {
      gateway.tell(entries: entries, inRoom: true);
      await pump(tester);
    }

    await tester.tap(wave);
    await tester.pumpAndSettle();
    final add = roundButton('Add People');
    expect(add, findsNothing);
    await tester.tap(allow);
    await pump(tester);
    // Not before it has begun.
    await tester.tap(add);
    expect(gateway.talkCalls, isEmpty);
    gateway.tell();
    await pump(tester);
    await tester.tap(add);
    expect(gateway.talkCalls, ['add people']);

    await tell([...talked, const TalkEntry(8, TalkEntryKind.invite, '')]);
    expect(find.text('Making a link…'), findsOneWidget);
    // Only over the link: the button stays in its row, not beside the names.
    expect(find.text('Add people'), findsOneWidget);
    await tester.tap(add);
    expect(gateway.talkCalls, ['add people', 'add people']);
    gateway.talkCalls.removeLast();
    for (final button in ['Copy Link', 'Share…', 'Turn link off']) {
      await tester.tap(find.text(button));
    }
    expect(gateway.talkCalls, ['add people']);
    expect(
      find.textContaining(
        'It hears one person at a time, and you choose whom. They can’t send '
        'anything to Claude.',
      ),
      findsOneWidget,
    );

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    await tell([
      ...talked,
      const TalkEntry(8, TalkEntryKind.invite, '', link: link),
    ]);
    expect(find.text(link), findsOneWidget);
    await tester.tap(find.text('Copy Link'));
    await pump(tester);
    expect(copied, link);
    expect(find.text('Copied'), findsOneWidget);
    // Another link isn't copied yet.
    await tell([
      ...talked,
      const TalkEntry(8, TalkEntryKind.invite, '', link: '${link}2'),
    ]);
    expect(find.text('Copy Link'), findsOneWidget);
    await tester.tap(find.text('Share…'));
    expect(gateway.shared, ['${link}2']);
    await tester.tap(find.text('Turn link off'));
    expect(gateway.talkCalls, ['add people', 'link off']);
    await tell([
      ...talked,
      const TalkEntry(
        9,
        TalkEntryKind.news,
        'The link is off. Nobody new can join.',
      ),
    ]);
    expect(find.text('Copy Link'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('with others there it says who they are and who asked', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    gateway.tell(people: const [mina, tom], entries: together);
    await pump(tester);
    expect(find.text('You'), findsOneWidget);
    expect(find.text('Mina and Tom joined'), findsOneWidget);
    // Beside the names on top, over their words.
    expect(find.text('Mina'), findsNWidgets(2));
    expect(find.text('Voice AI'), findsNWidgets(2));
    expect(find.text('Send this to Claude?'), findsOneWidget);
    expect(
      find.text('Tom asked for it. Only you can send it.'),
      findsOneWidget,
    );
    expect(find.text('Say “send it”'), findsNothing);
    await makeSmall(tester);
    expect(find.text('Waiting for you'), findsOneWidget);
    final said = together.sublist(0, 5);
    gateway.tell(people: const [mina, tom], entries: said);
    await pump(tester);
    expect(find.text('With 2 others'), findsOneWidget);
    gateway.tell(people: const [tom], entries: said);
    await pump(tester);
    expect(find.text('With 1 other'), findsOneWidget);
    gateway.tell(inRoom: true, entries: said);
    await pump(tester);
    expect(find.text('Discussion'), findsOneWidget);
    // Its end says why, in the bar and in the panel.
    const why = 'The connection to the discussion was lost.';
    gateway.tell(phase: TalkPhase.over, why: why, entries: together);
    await pump(tester);
    expect(find.text('The discussion ended'), findsOneWidget);
    await tester.tap(find.byTooltip('Make it large'));
    await pump(tester);
    expect(find.text(why), findsOneWidget);
    expect(roundButton('Add People'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('who comes and goes doesn’t show a hidden one, a card does', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    gateway.tell(people: const [mina]);
    await pump(tester);
    await sweepDown(tester);
    for (final (people, news) in const [
      ([mina, tom], 'Tom joined'),
      ([tom], 'Mina left'),
    ]) {
      gateway.tell(
        people: people,
        entries: [...talked, TalkEntry(8, TalkEntryKind.news, news)],
      );
      await pump(tester);
      expect(bar, findsNothing);
    }
    // Tom's question waits for the owner's tap.
    gateway.tell(people: const [tom], entries: together);
    await pump(tester);
    expect(bar, findsOneWidget);
    expect(find.text('Waiting for you'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('the owner chooses whom the voice AI hears', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    Future<void> tell({
      List<TalkGuest> people = const [mina, tom],
      int? hears,
      bool changing = false,
      TalkVoiceAI voiceAI = TalkVoiceAI.here,
    }) async {
      gateway.tell(
        people: people,
        inRoom: true,
        hears: hears,
        isChanging: changing,
        voiceAI: voiceAI,
      );
      await pump(tester);
    }

    Future<void> choose(String name, String what) async {
      await tester.tap(find.byTooltip('$name: more'));
      await pump(tester);
      await tester.tap(find.text(what).last);
      await pump(tester);
    }

    final back = find.text('Talk to It Myself');
    final wave = find.descendant(
      of: find.byType(PersonName),
      matching: find.byIcon(Icons.graphic_eq_rounded),
    );
    await tell();
    expect(find.text('The voice AI hears you.'), findsOneWidget);
    expect(back, findsNothing);
    expect(wave, findsNothing);
    await choose('Mina', 'Let the Voice AI Hear Mina');
    expect(gateway.talkCalls, ['hear ${mina.id}']);

    await tell(hears: mina.id, changing: true);
    expect(find.text('The voice AI is changing to Mina…'), findsOneWidget);
    await tell(hears: mina.id);
    expect(find.text('The voice AI hears Mina.'), findsOneWidget);
    expect(wave, findsOneWidget);
    await tester.tap(back);
    await choose('Mina', 'Talk to It Myself');
    await choose('Tom', 'Let the Voice AI Hear Tom');
    await choose('Tom', 'Take Tom Out');
    expect(gateway.talkCalls.sublist(1), [
      'hear me',
      'hear me',
      'hear ${tom.id}',
      'take out ${tom.id}',
    ]);
    await tell(changing: true);
    expect(find.text('The voice AI is changing to you…'), findsOneWidget);
    expect(back, findsNothing);

    // Nothing of it without others, nor without the voice AI.
    await tell(people: const []);
    expect(find.textContaining('The voice AI hears'), findsNothing);
    await tell(voiceAI: TalkVoiceAI.gone);
    expect(find.textContaining('The voice AI hears'), findsNothing);
    await tester.tap(find.byTooltip('Mina: more'));
    await pump(tester);
    expect(find.text('Let the Voice AI Hear Mina'), findsNothing);
    expect(find.text('Take Mina Out'), findsOneWidget);
    // The menu goes with the panel.
    talkOf(tester).shrink();
    await pump(tester);
    expect(find.text('Take Mina Out'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('a guest asks for the voice AI, and the owner decides', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    void tell(List<TalkEntry> more, {int? hears}) => gateway.tell(
      people: const [mina, tom],
      hears: hears,
      entries: [...talked, ...more],
    );
    tell([]);
    await pump(tester);
    await sweepDown(tester);
    expect(bar, findsNothing);
    final wishes = [
      for (final (id, guest) in const [(8, mina), (9, tom)])
        TalkEntry(
          id,
          TalkEntryKind.wish,
          '',
          name: guest.name,
          person: guest.id,
        ),
    ];
    tell(wishes);
    await pump(tester);
    expect(bar, findsOneWidget, reason: 'it needs the owner');
    await tester.tap(find.byTooltip('Make it large'));
    await pump(tester);
    for (final name in ['Mina', 'Tom']) {
      expect(find.text('$name wants to talk to the voice AI'), findsOneWidget);
      expect(
        find.text(
          'It then hears $name and not you, until $name is done or you talk to '
          'it yourself. Only you can send something to Claude.',
        ),
        findsOneWidget,
      );
    }
    await tester.tap(find.text('Not Now').last);
    await tester.ensureVisible(find.text('Allow').first);
    await pump(tester);
    await tester.tap(find.text('Allow').first);
    expect(gateway.talkCalls, ['not now ${tom.id}', 'hear ${mina.id}']);
    tell(wishes.sublist(1), hears: mina.id);
    await pump(tester);
    expect(
      find.textContaining('It then hears Tom and not Mina, until'),
      findsOneWidget,
    );
    // They cancelled it.
    tell([]);
    await pump(tester);
    expect(find.text('Allow'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('a guest’s wish leaves the card in place that is written in', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    final entries = [
      for (var id = 10; id < 30; id++)
        TalkEntry(id, TalkEntryKind.voice, 'Line $id'),
      card(TalkCardState.open),
      for (var id = 30; id < 40; id++)
        TalkEntry(id, TalkEntryKind.voice, 'Line $id'),
    ];
    gateway.tell(people: const [mina], entries: entries);
    await pump(tester);
    await tester.ensureVisible(find.text('Edit'));
    await pump(tester);
    await tester.tap(find.text('Edit'));
    await pump(tester);
    final place = tester.getCenter(field);
    gateway.tell(
      people: const [mina],
      entries: [
        ...entries,
        TalkEntry(40, TalkEntryKind.wish, '', name: 'Mina', person: mina.id),
      ],
    );
    await pump(tester);
    expect(tester.getCenter(field), place);
    await close(tester, gateway);
  });

  testWidgets('the voice AI can go and come back', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    const why = 'The voice AI left after 30 minutes.';
    void tell(TalkVoiceAI voiceAI, [String why = '']) => gateway.tell(
      activity: voiceAI == TalkVoiceAI.here
          ? TalkActivity.listening
          : TalkActivity.talking,
      people: const [tom],
      voiceAI: voiceAI,
      voiceAIWhy: why,
    );
    tell(TalkVoiceAI.gone, why);
    await pump(tester);
    expect(find.text(why), findsOneWidget);
    expect(find.text('Talking'), findsOneWidget);
    await tester.tap(find.text('Bring it back'));
    expect(gateway.talkCalls, ['bring back']);
    tell(TalkVoiceAI.coming);
    await pump(tester);
    expect(find.text('The voice AI is coming back…'), findsOneWidget);
    expect(find.text('Bring it back'), findsNothing);
    tell(TalkVoiceAI.here);
    await pump(tester);
    expect(find.text('The voice AI is coming back…'), findsNothing);
    expect(find.text('Listening'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('the screen is shared after a question, until Stop', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    final share = roundButton('Share Screen');
    Future<void> tell({bool shares = false, String? trouble}) async {
      gateway.tell(
        people: const [mina, tom],
        sharesScreen: shares,
        screenTrouble: trouble,
        startedAt: DateTime.now().subtract(const Duration(seconds: 83)),
      );
      await pump(tester);
    }

    await tell();
    for (final answer in [
      find.text('Cancel'),
      find.widgetWithText(FilledButton, 'Share Screen'),
    ]) {
      expect(gateway.talkCalls, isEmpty);
      await tester.tap(share);
      await pump(tester);
      expect(find.text('Share your whole screen?'), findsOneWidget);
      expect(find.textContaining('also notifications'), findsOneWidget);
      await tester.tap(answer);
      await pump(tester);
      expect(find.text('Share your whole screen?'), findsNothing);
    }
    expect(gateway.talkCalls, ['share screen']);

    const seen = 'The others see your screen';
    expect(find.text(seen), findsNothing, reason: 'the system asks too');
    double shade() => tester
        .widget<Opacity>(
          find.descendant(of: share, matching: find.byType(Opacity)),
        )
        .opacity;
    expect(shade(), 1);
    await tell(shares: true);
    expect(find.text(seen), findsOneWidget);
    expect(shade(), lessThan(.5));
    await tester.tap(share, warnIfMissed: false);
    await pump(tester);
    expect(find.text('Share your whole screen?'), findsNothing);
    await tester.tap(find.byTooltip('Make it small'));
    await pump(tester);
    expect(find.textContaining('Sharing your screen · 1:2'), findsOneWidget);
    await tester.tap(find.byTooltip('Make it large'));
    await pump(tester);
    await tester.tap(find.text('Stop'));
    expect(gateway.talkCalls, ['share screen', 'stop screen']);

    const trouble = 'The others don’t see your screen any more.';
    await tell(trouble: trouble);
    expect(find.text(seen), findsNothing);
    expect(find.text(trouble).hitTestable(), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets(
    'before anybody is there, sharing the screen offers to add people',
    (tester) async {
      final gateway = await open(tester);
      await tester.tap(wave);
      await tester.pumpAndSettle();
      await tester.tap(allow);
      await pump(tester);
      final share = find.text('Share Screen');
      const nobody = 'Nobody else is here yet';
      await tester.tap(share);
      await pump(tester);
      expect(find.text(nobody), findsNothing, reason: 'it has not begun');

      gateway.tell();
      await pump(tester);
      for (final (answer, calls) in [
        (find.text('Cancel'), isEmpty),
        (find.widgetWithText(FilledButton, 'Add People'), ['add people']),
      ]) {
        await tester.tap(share);
        await pump(tester);
        expect(find.text(nobody), findsOneWidget);
        expect(
          find.text('Add people first. Then they can see your screen.'),
          findsOneWidget,
        );
        await tester.tap(answer);
        await pump(tester);
        expect(find.text(nobody), findsNothing);
        expect(gateway.talkCalls, calls);
      }
      await close(tester, gateway);
    },
  );

  for (final size in const [
    Size(320, 568),
    Size(360, 640),
    Size(390, 844),
    Size(430, 932),
    Size(667, 375),
    Size(844, 390),
  ]) {
    testWidgets('the five buttons fit at '
        '${size.width.round()}×${size.height.round()}', (tester) async {
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      final gateway = await open(
        tester,
        setUp: (gateway) => gateway.claudeActivity = AgentActivity.ready,
      );
      await start(tester, gateway);
      tester.view.physicalSize = size;
      const names = ['Add People', 'Share Screen', 'Canvas', 'Mute', 'End'];
      // ×2 is too much for the list of chats that stands behind it at 844.
      for (final text in [1.0, 1.3, if (size.width < 800) 2.0]) {
        tester.platformDispatcher.textScaleFactorTestValue = text;
        for (final people in const [
          <TalkGuest>[],
          [mina, tom],
        ]) {
          for (final keyboard in [0.0, if (size.height > 800) 336.0]) {
            tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
            gateway.tell(people: people, activity: TalkActivity.asking);
            await pump(tester);
            final why = '×$text, ${people.length} others, keyboard $keyboard';
            expect(tester.takeException(), isNull, reason: why);
            final places = [
              for (final name in names)
                tester.getRect(roundButton(name).hitTestable()),
            ];
            for (final (i, place) in places.indexed) {
              expect(place.width, greaterThanOrEqualTo(44), reason: why);
              expect(place.left, greaterThanOrEqualTo(0), reason: why);
              expect(place.right, lessThanOrEqualTo(size.width), reason: why);
              expect(place.top, closeTo(places.first.top, .1), reason: why);
              if (i > 0) {
                expect(place.left, greaterThan(places[i - 1].right - 1));
              }
            }
            final doing = tester.getRect(find.text('Asking Claude'));
            expect(doing.left, greaterThanOrEqualTo(0), reason: why);
            final named = size.height > size.width && keyboard == 0;
            if (named && text == 1) {
              for (final name in names) {
                expect(find.text(name), findsOneWidget, reason: why);
              }
              expect(doing.bottom, lessThan(places.first.top), reason: why);
            }
            if (!named) {
              expect(find.text('Share Screen'), findsNothing, reason: why);
              expect(find.byTooltip('Share Screen'), findsOneWidget);
            }
          }
        }
      }
      tester.view.viewInsets = FakeViewPadding.zero;
      await close(tester, gateway);
    });
  }

  testWidgets('a shared screen has its sign, always', (tester) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    Future<void> tell({required bool shares}) async {
      gateway.tell(people: const [mina, tom], sharesScreen: shares);
      await pump(tester);
    }

    // The system's question was answered after the panel was pulled down.
    await tell(shares: false);
    await sweepDown(tester);
    expect(bar, findsNothing);
    await tell(shares: true);
    expect(bar, findsOneWidget);
    expect(find.byTooltip('Hide'), findsNothing);
    // Pulled down, it leaves the bar.
    await tester.tap(find.byTooltip('Make it large'));
    await pump(tester);
    expect(bar, findsNothing);
    await sweepDown(tester);
    expect(bar, findsOneWidget);
    expect(find.textContaining('Sharing your screen'), findsOneWidget);

    await tell(shares: false);
    expect(bar, findsOneWidget);
    expect(find.textContaining('Sharing your screen'), findsNothing);
    await tester.tap(find.byTooltip('Hide'));
    await pump(tester);
    expect(bar, findsNothing);
    await close(tester, gateway);
  });

  testWidgets('the question for the screen goes with the discussion', (
    tester,
  ) async {
    final gateway = await open(tester);
    await start(tester, gateway);
    gateway.tell(people: const [mina, tom]);
    await pump(tester);
    await tester.tap(roundButton('Share Screen'));
    await pump(tester);
    gateway.tell(phase: TalkPhase.over);
    await tester.pumpAndSettle();
    expect(find.text('Share your whole screen?'), findsNothing);
    expect(title, findsNothing);
    expect(wave, findsOneWidget, reason: 'the chat stays');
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
    await tester.tap(roundButton('Mute'));
    gateway.tell(activity: TalkActivity.muted);
    await pump(tester);
    expect(find.text('Muted'), findsOneWidget);
    await tester.tap(roundButton('Unmute'));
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
    await tester.tap(there(roundButton('Mute')));
    gateway.tell(activity: TalkActivity.muted);
    await pump(tester);
    expect(there(roundButton('Unmute')), findsOneWidget);

    // The same words as before.
    await tester.tap(there(find.byTooltip('Make it large')));
    await pump(tester);
    expect(bar, findsNothing);
    expect(find.text('那先测恢复，缓存放到后面。'), findsOneWidget);
    await tester.tap(find.byTooltip('Make it small'));
    await pump(tester);
    await tester.tap(there(roundButton('End')));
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
    await tester.tap(roundButton('End'));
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
      expect(roundButton('Mute'), findsNothing);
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
    expect(roundButton('End'), findsOneWidget);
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
    await tester.tap(roundButton('End'));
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
      expect(roundButton('Mute'), findsNothing);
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
    await tester.tap(roundButton('End'));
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

  for (final size in const [
    Size(320, 568),
    Size(360, 640),
    Size(390, 844),
    Size(667, 375),
  ]) {
    testWidgets('Stop and End are in sight once the screen is shared at '
        '${size.width.round()}×${size.height.round()}', (tester) async {
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      final gateway = await open(tester);
      await start(tester, gateway);
      tester.view.physicalSize = size;
      const long = (id: 1, name: 'Somebody with quite a long name');
      final words = [
        for (var id = 1; id < 20; id++)
          TalkEntry(id, TalkEntryKind.voice, 'Line $id, which is a long one.'),
      ];
      for (final text in [1.0, 1.3, 1.4, 1.6, 2.0]) {
        tester.platformDispatcher.textScaleFactorTestValue = text;
        for (final isHere in [true, false]) {
          for (final shares in [false, true]) {
            gateway.tell(
              people: const [long, mina],
              hears: isHere ? long.id : null,
              voiceAI: isHere ? TalkVoiceAI.here : TalkVoiceAI.gone,
              voiceAIWhy: isHere ? '' : 'The voice AI left after 30 minutes.',
              sharesScreen: shares,
              entries: words,
            );
            await pump(tester);
            await tester.pump(const Duration(seconds: 1));
            expect(tester.takeException(), isNull, reason: '×$text');
            final end = roundButton('End').hitTestable();
            expect(tester.getRect(end).bottom, lessThanOrEqualTo(size.height));
            if (shares) {
              expect(find.text('Stop').hitTestable(), findsOneWidget);
            } else {
              // The owner reads further up.
              await tester.drag(
                find
                    .ancestor(
                      of: find.textContaining('Line ').first,
                      matching: find.byType(Scrollable),
                    )
                    .first,
                const Offset(0, 3000),
              );
              await pump(tester);
            }
          }
        }
      }
      await close(tester, gateway);
    });
  }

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
          void crowd(List<TalkEntry> entries) => gateway.tell(
            people: [
              mina,
              for (var id = 1; id < 7; id++)
                (id: id, name: 'Somebody with quite a long name $id'),
            ],
            voiceAI: TalkVoiceAI.gone,
            voiceAIWhy: 'The voice AI left after 30 minutes.',
            entries: entries,
          );
          crowd([...together, const TalkEntry(9, TalkEntryKind.invite, '')]);
          await pump(tester);
          expect(tester.takeException(), isNull);
          const long = (id: 1, name: 'Somebody with quite a long name');
          for (final changing in [true, false]) {
            gateway.tell(
              people: const [long, mina],
              hears: long.id,
              isChanging: changing,
              entries: [
                TalkEntry(
                  8,
                  TalkEntryKind.wish,
                  '',
                  name: long.name,
                  person: long.id,
                ),
              ],
            );
            await pump(tester);
            expect(tester.takeException(), isNull);
          }
          await tester.ensureVisible(find.byTooltip('${long.name}: more'));
          await pump(tester);
          await tester.tap(find.byTooltip('${long.name}: more'));
          await pump(tester);
          expect(tester.takeException(), isNull);
          await tester.tap(find.text('Take ${long.name} Out'));
          await pump(tester);
          crowd([...together]);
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
            find.descendant(of: bar, matching: find.text('Waiting for you')),
          );
          crowd([...together, card(TalkCardState.open)]);
          await pump(tester);
          expect(tester.takeException(), isNull);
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
            tester.getRect(roundButton('End')).bottom,
            lessThanOrEqualTo(bottom),
          );
          if (text == 1) {
            final buttons = tester.getRect(find.text('Send'));
            expect(
              buttons.bottom,
              lessThanOrEqualTo(tester.getRect(roundButton('End')).top),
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
      await gateway.addTalkPeople();
      await gateway.takeOutOfTalk(1401);
      await gateway.hearInTalk(1401);
      await gateway.hearInTalk(null);
      await gateway.refuseTalkWish(1301);
      await gateway.turnTalkLinkOff();
      await gateway.bringVoiceAIBack();
      await gateway.shareTalkScreen();
      await gateway.stopTalkScreen();
      await gateway.drawTogether();
      await gateway.drawAlone();
      await gateway.endTalk();
      expect(calls.map((call) => call.$1), [
        'talkRepo', 'offersTalk', 'startTalk', 'tellTalkAgents', //
        'switchTalk', 'allowTalkChat', 'rememberTalk', 'muteTalk', //
        'editTalkCard', 'editTalkCard', 'sendTalkCard', 'dropTalkCard', //
        'useTalkCanvas', 'leaveOutTalkCanvas', 'addTalkPeople', //
        'takeOutOfTalk', 'hearInTalk', 'hearInTalk', 'refuseTalkWish', //
        'turnTalkLinkOff', 'bringVoiceAIBack', //
        'shareTalkScreen', 'stopTalkScreen', 'drawTogether', 'drawAlone', //
        'endTalk',
      ]);
      expect(calls.sublist(15, 19).map((call) => call.$2), [
        {'person': 1401},
        {'person': 1401},
        {'person': null},
        {'person': 1301},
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
            'people': <Object?>[],
            'inRoom': false,
            'voiceAI': 'here',
            'sharing': false,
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
        'sharing': false,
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

    test('carries who draws on the canvas', () {
      List<Object?> read(String name) => jsonDecode(
        File('../native-remote/Tests/AstationRemoteTests/Fixtures/$name')
            .readAsStringSync(),
      ) as List;
      final states = [
        for (final canvas in [null, ...read('talk-together.json')])
          TalkState.fromJson({
            ...read('talk-state.json')[5]! as Map<String, Object?>,
            'id': 1,
            'target': claude.toJson(),
            'sharing': false,
            'canvas': canvas,
          }),
      ];
      expect(
        [
          for (final TalkState(:canvas, :startsCanvas, :canvasTrouble)
              in states)
            (canvas?.channel, startsCanvas, canvasTrouble),
        ],
        [
          (null, false, null),
          (null, false, 'Agora.Build can’t be reached. Try again.'),
          (null, true, null),
          ('c-1', false, null),
        ],
      );
      expect(
        states.last.canvas,
        const CanvasPlace(
          appId: 'room-app',
          uid: 1201,
          channel: 'c-1',
          key: 'key-1',
          token: '007c2',
          keeper: 1201,
          owners: {1201},
        ),
      );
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
        'sharing': false,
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
