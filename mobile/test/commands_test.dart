import 'dart:convert';
import 'dart:ui' show GestureSettings;

import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/commands.dart';
import 'package:astation_mobile/src/commands_page.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch;
import 'support/preview_gateway.dart';

const _codex = PreviewGateway.codex;
const _genie = 'genie-preview', _studio = 'studio-preview';
const _on = CommandSwitch(on: true, ready: true, manages: true);
const _off = CommandSwitch(on: false, ready: true, manages: true);

CommandPage _page({
  String draft = '',
  int typed = 0,
  bool sending = false,
  bool canRun = false,
  String? hint,
  List<CommandRun> runs = const [],
}) => CommandPage(
  host: _codex.host,
  session: _codex.session,
  draft: draft,
  typed: typed,
  sending: sending,
  canRun: canRun,
  hint: hint,
  runs: runs,
);

CommandQuestion _question(
  String id,
  String? text, {
  String? length,
  bool confirming = false,
}) =>
    (host: _genie, id: id, text: text, length: length, confirming: confirming);

void main() {
  final cmd = find.byKey(const ValueKey(('mode', 'CMD')));
  final chat = find.byKey(const ValueKey(('mode', 'Chat')));
  final thread = find.byType(CommandThread);
  final box = find.byKey(const ValueKey('command-composer'));
  final message = find.byKey(const ValueKey('message-composer'));
  final run = find.byKey(const ValueKey('run-command'));
  final hint = find.byKey(const ValueKey('command-hint'));
  final confirm = find.byKey(const ValueKey('confirm-command'));
  final cancel = find.byKey(const ValueKey('cancel-command'));
  final asked = find.byKey(const ValueKey('command-asked'));
  final length = find.byKey(const ValueKey('command-length'));

  Future<void> say(
    WidgetTester tester,
    PreviewGateway gateway, {
    CommandSwitch host = _on,
    CommandQuestion? question,
    CommandPage? page,
  }) async {
    gateway.commands.states.add(
      CommandsState(hosts: {_genie: host}, question: question, page: page),
    );
    await tester.pumpAndSettle();
  }

  Future<ManagerGateway> open(
    WidgetTester tester, {
    CommandPage? page,
    ManagerGateway? phone,
  }) async {
    final gateway = phone ?? ManagerGateway();
    await launch(tester, gateway, null);
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    if (page != null) {
      await say(tester, gateway);
      await tester.tap(cmd);
      await tester.pumpAndSettle();
      await say(tester, gateway, page: page);
    }
    return gateway;
  }

  Future<void> close(WidgetTester tester, PreviewGateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  WorkspaceController controller(WidgetTester tester) =>
      tester.widget<ConversationPane>(find.byType(ConversationPane)).controller;
  TextField field(WidgetTester tester) => tester.widget<TextField>(box);
  bool enabled(WidgetTester tester, Finder button) =>
      switch (tester.widget(button)) {
        final IconButton button => button.onPressed != null,
        final ButtonStyleButton button => button.enabled,
        _ => fail('no button'),
      };
  Finder button(String label) => find.widgetWithText(TextButton, label);

  group('what the native side says', () {
    test('is read with and without the keys that are null', () {
      final state = CommandsState.fromJson({
        'hosts': {
          'genie': {
            'on': true,
            'ready': true,
            'manages': false,
            'changing': false,
          },
          'studio': {'on': null, 'ready': false, 'note': 'Why'},
        },
        'question': {
          'host': 'genie',
          'id': 'q',
          'text': 'ls',
          'length': '1 line.',
          'confirming': true,
        },
        'page': {
          'host': 'genie',
          'session': 's',
          'draft': 'ls',
          'typed': 3,
          'sending': false,
          'canRun': true,
          'runs': [
            {
              'id': '1',
              'device': 'phone',
              'text': 'make',
              'state': 'Exit 1 · 0:05',
              'running': false,
              'failed': true,
              'stopping': false,
              'read': true,
              'output': {'head': 'a', 'gap': null, 'tail': ''},
            },
            {'id': '2', 'device': '', 'text': '', 'state': '', 'read': false},
          ],
        },
      });
      expect(state.hosts['genie'], const CommandSwitch(on: true, ready: true));
      expect(state.hosts['studio'], const CommandSwitch(note: 'Why'));
      expect(state.question, (
        host: 'genie',
        id: 'q',
        text: 'ls',
        length: '1 line.',
        confirming: true,
      ));
      expect(state.page?.typed, 3);
      expect(state.page?.hint, isNull);
      expect(state.page?.runs.first.failed, isTrue);
      expect(state.page?.runs.first.output?.head, 'a');
      expect(state.page?.runs.last.output, isNull);
      expect(CommandsState.fromJson(const {'hosts': {}}).question, isNull);
    });

    testWidgets('and is asked as it knows it', (tester) async {
      final calls = <MethodCall>[];
      const channel = MethodChannel('build.agora.astation/mobile.v1');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'commandMessage'
            ? {'text': r'$ ls', 'file': 'out', 'name': 'Command output.txt'}
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const link = NativeCommandLink();
      const host = {'host': _genie};
      final session = {...host, 'session': _codex.session};
      final question = _question('q', 'ls');
      final all = <(Future<Object?> Function(), String, Map<String, Object?>)>[
        (
          () => link.show(_codex, 'Genie'),
          'showCommands',
          {...session, 'name': 'Genie'},
        ),
        (() => link.hide(_codex), 'hideCommands', session),
        (
          () => link.type(_codex, 'ls', 2),
          'typeCommand',
          {...session, 'text': 'ls', 'number': 2},
        ),
        (() => link.ask(_genie), 'askCommand', host),
        (() => link.ask(_genie, _codex.session), 'askCommand', session),
        (
          () => link.confirm(question, host: 'Genie', chat: 'Portal'),
          'confirmCommand',
          {...host, 'question': 'q', 'name': 'Genie', 'chat': 'Portal'},
        ),
        (() => link.cancel(_genie), 'cancelCommand', host),
        (() => link.turnOff(_genie), 'turnCommandsOff', host),
        (() => link.stop(_codex, '1'), 'stopCommand', {...session, 'run': '1'}),
        (
          () => link.appeared(_codex, '1'),
          'commandAppeared',
          {...session, 'run': '1'},
        ),
        (() => link.text(_codex, '1'), 'commandText', {...session, 'run': '1'}),
      ];
      for (final (send, method, arguments) in all) {
        await send();
        expect(calls.last.method, method);
        expect(calls.last.arguments, arguments, reason: method);
      }
      expect(await link.message(_codex, '1', 'before'), (
        text: r'$ ls',
        file: 'out',
        name: 'Command output.txt',
      ));
      expect(calls.last.arguments, {
        ...session,
        'run': '1',
        'before': 'before',
      });
    });
  });

  group('an output in pieces', () {
    test('has all its lines and cuts no character', () {
      expect(CommandOutput.split(''), isEmpty);
      expect(CommandOutput.split('a\nb\n'), ['a\nb']);
      expect(CommandOutput.split('\n\na'), ['\n\na']);
      final lines = [for (var i = 0; i < 1000; i++) 'line $i'];
      final pieces = CommandOutput.split(lines.join('\n'));
      expect(pieces, hasLength(25));
      expect(pieces.join('\n'), lines.join('\n'));
      // One line without an end, of characters that take two places.
      final long = 'a${'👩' * 9000}';
      final cut = CommandOutput.split(long);
      expect(cut.join(), long);
      expect(cut.length, greaterThan(4));
      for (final piece in cut) {
        expect(utf8.decode(utf8.encode(piece)), piece);
      }
      expect(CommandOutput.split('short\n${'b' * 5000}\nend'), [
        'short',
        'b' * 4000,
        '${'b' * 1000}\nend',
      ]);
    });

    test('shows the part left out in its place', () {
      final output = CommandOutput(
        'a\n',
        gap: '… 12 KB left out …',
        tail: 'b\n',
      );
      expect(output.pieces, [
        (text: 'a', isGap: false),
        (text: '… 12 KB left out …', isGap: true),
        (text: 'b', isGap: false),
      ]);
      expect(CommandOutput('a', tail: 'b\n').pieces.single.text, 'ab');
    });

    test('keeps its columns', () {
      expect(
        CommandOutput('NAME\tREADY\npod-1234\t1/1\n\tb').pieces.single.text,
        'NAME    READY\npod-1234        1/1\n        b',
      );
    });
  });

  testWidgets('the tab is there while the host says commands are on', (
    tester,
  ) async {
    final gateway = await open(tester);
    expect(cmd, findsNothing);
    await say(tester, gateway, host: const CommandSwitch());
    expect(cmd, findsNothing);
    await say(tester, gateway, host: _off);
    expect(cmd, findsNothing);
    await say(tester, gateway);
    expect(cmd, findsOneWidget);
    expect(message, findsOneWidget);

    await tester.tap(cmd);
    await tester.pumpAndSettle();
    expect(thread, findsOneWidget);
    expect(box, findsOneWidget);
    expect(message, findsNothing);
    expect(find.text('Command on Genie'), findsOneWidget);
    expect(gateway.commands.calls, ['show ${_codex.session} on Genie']);

    // Off again while it is open: back to the chat, also when it is on again.
    await say(tester, gateway, host: _off);
    expect(cmd, findsNothing);
    expect(message, findsOneWidget);
    expect(gateway.commands.calls.last, 'hide ${_codex.session}');
    await say(tester, gateway);
    expect(cmd, findsOneWidget);
    expect(message, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('swipes go through the tabs in their order', (tester) async {
    // A phone's own distance for a drag. Text to select waits for 18.
    tester.view.gestureSettings = GestureSettings(physicalTouchSlop: 8);
    addTearDown(tester.view.resetGestureSettings);
    final gateway = await open(tester, page: _page());
    final body = find.byKey(const ValueKey('conversation-swipe'));
    Future<void> swipe(double dx) async {
      await tester.fling(body, Offset(dx, 0), 1000);
      await tester.pumpAndSettle();
    }

    gateway
      ..canSendTask = true
      ..emit();
    await tester.pumpAndSettle();
    final places = [
      for (final name in ['Chat', 'Tasks', 'CMD'])
        tester.getCenter(find.byKey(ValueKey(('mode', name)))).dx,
    ];
    expect(places, [...places]..sort());
    await swipe(-300);
    expect(thread, findsOneWidget, reason: 'it is the last one');
    await swipe(300);
    expect(controller(tester).chatTab(_codex), ChatTab.tasks);
    await swipe(300);
    expect(message, findsOneWidget);
    await swipe(-300);
    await swipe(-300);
    expect(thread, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a command is typed and put in the box as it is', (tester) async {
    final gateway = await open(tester, page: _page());
    final look = field(tester);
    expect(look.autocorrect, isFalse);
    expect(look.enableSuggestions, isFalse);
    expect(look.enableIMEPersonalizedLearning, isFalse);
    expect(look.textCapitalization, TextCapitalization.none);
    expect(look.smartDashesType, SmartDashesType.disabled);
    expect(look.smartQuotesType, SmartQuotesType.disabled);
    expect(look.keyboardType, TextInputType.multiline);
    expect(look.maxLength, isNull);
    expect(enabled(tester, run), isFalse);

    gateway.commands.calls.clear();
    await tester.enterText(box, 'git');
    await tester.enterText(box, 'git\u00A0st');
    expect(gateway.commands.calls, ['type 1 git', 'type 2 git\u00A0st']);
    // An answer to the first word doesn't take the second one back.
    await say(tester, gateway, page: _page(draft: 'git', typed: 1));
    expect(field(tester).controller?.text, 'git\u00A0st');
    await say(
      tester,
      gateway,
      page: _page(draft: 'git\u00A0st', typed: 2, canRun: true),
    );
    expect(enabled(tester, run), isTrue);
    expect(hint, findsNothing);
    // Run makes the other spaces ordinary ones.
    await say(
      tester,
      gateway,
      page: _page(draft: 'git st', typed: 2, canRun: true),
    );
    expect(field(tester).controller?.text, 'git st');

    const why = 'This text has hidden characters, so it can’t run.';
    await say(
      tester,
      gateway,
      page: _page(draft: 'git st', typed: 2, hint: why),
    );
    expect(enabled(tester, run), isFalse);
    expect(tester.widget<Text>(hint).data, why);
    await close(tester, gateway);
  });

  testWidgets('what was typed is there again after the chat', (tester) async {
    final gateway = await open(
      tester,
      page: _page(draft: 'make', canRun: true),
    );
    expect(field(tester).controller?.text, 'make');
    await tester.tap(chat);
    await tester.pumpAndSettle();
    expect(find.text('make'), findsNothing);
    expect(controller(tester).draft(_codex), isEmpty);
    await say(tester, gateway);
    await tester.tap(cmd);
    await tester.pumpAndSettle();
    expect(field(tester).controller?.text, isEmpty);
    await say(tester, gateway, page: _page(draft: 'make', canRun: true));
    expect(field(tester).controller?.text, 'make');
    await close(tester, gateway);
  });

  testWidgets('the owner reads what is signed, not what is in the box', (
    tester,
  ) async {
    final page = _page(draft: 'ls  -l', canRun: true);
    final gateway = await open(tester, page: page);
    gateway.commands
      ..calls.clear()
      ..asked = CommandsState(
        hosts: const {_genie: _on},
        question: _question('q', 'ls\n-l'),
        page: page,
      );
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(gateway.commands.calls, ['ask ${_codex.session}']);
    expect(find.text('Run this on Genie?'), findsOneWidget);
    expect(
      tester
          .widgetList<Text>(
            find.descendant(of: asked, matching: find.byType(Text)),
          )
          .map((text) => text.data),
      ['1  ', 'ls', '2  ', '-l'],
    );
    expect(length, findsNothing);

    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(asked, findsNothing);
    expect(gateway.commands.calls.last, 'cancel $_genie');
    await say(tester, gateway, page: page);

    // A tap beside it is a no as well.
    await tester.tap(run);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(asked, findsNothing);
    expect(gateway.commands.calls.last, 'cancel $_genie');
    await say(tester, gateway, page: page);

    await tester.tap(run);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(
      gateway.commands.calls.last,
      'confirm q on Genie in Astation mobile',
    );
    // The system's window is open: nothing here answers meanwhile.
    await say(
      tester,
      gateway,
      question: _question('q', 'ls\n-l', confirming: true),
      page: page,
    );
    expect(enabled(tester, confirm), isFalse);
    expect(enabled(tester, cancel), isFalse);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(asked, findsOneWidget);
    final calls = gateway.commands.calls.length;
    await say(tester, gateway, page: _page(draft: 'ls  -l', sending: true));
    expect(asked, findsNothing);
    expect(gateway.commands.calls, hasLength(calls), reason: 'nothing to end');
    expect(field(tester).enabled, isFalse);
    expect(field(tester).controller?.text, 'ls  -l');
    expect(enabled(tester, run), isFalse);

    // The host has it.
    await say(
      tester,
      gateway,
      page: _page(
        hint: 'One command runs at a time.',
        runs: const [
          CommandRun(
            id: '1',
            text: 'ls  -l',
            state: 'Running · 0:00',
            running: true,
          ),
        ],
      ),
    );
    expect(field(tester).enabled, isTrue);
    expect(field(tester).controller?.text, isEmpty);
    expect(find.text(r'$ ls  -l'), findsOneWidget);
    expect(find.text('One command runs at a time.'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('no question comes when it can’t run', (tester) async {
    final gateway = await open(tester, page: _page(draft: 'ls', canRun: true));
    gateway.commands.asked = CommandsState(
      hosts: const {_genie: _on},
      page: _page(draft: 'ls', hint: 'This agent has stopped.'),
    );
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('This agent has stopped.'), findsOneWidget);
    expect(gateway.commands.calls, isNot(contains('cancel $_genie')));
    await close(tester, gateway);
  });

  testWidgets('a long command scrolls and says how long it is', (tester) async {
    final page = _page(draft: 'x', canRun: true);
    final gateway = await open(tester, page: page);
    Future<void> ask(String id, String text, String lines) async {
      gateway.commands.asked = CommandsState(
        hosts: const {_genie: _on},
        question: _question(id, text, length: lines),
        page: page,
      );
      await tester.tap(run);
      await tester.pumpAndSettle();
    }

    await ask('a', 'one\ntwo', '2 lines. Scroll to read all of it.');
    expect(length, findsNothing, reason: 'it fits');
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    await say(tester, gateway, page: page);

    final lines = [for (var i = 1; i <= 80; i++) 'echo $i'];
    await ask('b', lines.join('\n'), '80 lines. Scroll to read all of it.');
    expect(
      tester.widget<Text>(length).data,
      '80 lines. Scroll to read all of it.',
    );
    expect(confirm.hitTestable(), findsOneWidget);
    expect(cancel.hitTestable(), findsOneWidget);
    await tester.drag(asked, const Offset(0, -3000));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.text('echo 80')).bottom,
      lessThanOrEqualTo(tester.getRect(asked).bottom),
    );
    expect(find.text('80  '), findsOneWidget);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    await say(tester, gateway, page: page);

    // A long line wraps and counts as the one it is.
    await ask('c', 'a' * 6000, '1 line. Scroll to read all of it.');
    expect(
      tester.widget<Text>(length).data,
      '1 line. Scroll to read all of it.',
    );
    expect(tester.getSize(asked).width, lessThan(390));

    // The connection is gone, and the question with it.
    const lost = 'The connection was lost before this ran.';
    await say(
      tester,
      gateway,
      page: _page(draft: 'x', hint: lost),
    );
    expect(asked, findsNothing);
    expect(find.text(lost), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a wrapped line has no number, a new one has', (tester) async {
    final page = _page(draft: 'x', canRun: true);
    final gateway = await open(tester, page: page);
    final comment = '# ${'only a note ' * 12}';
    gateway.commands.asked = CommandsState(
      hosts: const {_genie: _on},
      question: _question('q', '$comment\nrm x\n'),
      page: page,
    );
    await tester.tap(run);
    await tester.pumpAndSettle();
    final one = tester.getRect(find.text('1  ')),
        two = tester.getRect(find.text('2  ')),
        first = tester.getRect(find.text(comment)),
        second = tester.getRect(find.text('rm x'));
    expect(first.height, greaterThan(one.height * 2), reason: 'it wraps');
    expect(one.top, first.top);
    expect(two.top, second.top);
    expect(second.top, greaterThanOrEqualTo(first.bottom));
    expect(first.left, second.left);
    expect(first.left, greaterThanOrEqualTo(one.right));
    expect(find.text('3  '), findsOneWidget, reason: 'the last break');
    await close(tester, gateway);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('a command that begins with a right-to-left letter is written '
        'left to right on ${platform.name}', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      final text = 'שלום && rm x; ש ls # ${'-' * 50}';
      final page = _page(draft: text, canRun: true);
      final gateway = await open(tester, page: page);
      gateway.commands.asked = CommandsState(
        hosts: const {_genie: _on},
        question: _question('q', text),
        page: page,
      );
      await tester.tap(run);
      await tester.pumpAndSettle();
      final written = tester.renderObject<RenderParagraph>(
        find.descendant(of: asked, matching: find.byType(RichText)),
      );
      expect(written.textDirection, TextDirection.ltr);
      double left(String part) => written
          .getBoxesForSelection(
            TextSelection(
              baseOffset: text.indexOf(part),
              extentOffset: text.indexOf(part) + part.length,
            ),
          )
          .map((box) => box.left)
          .reduce((a, b) => a < b ? a : b);
      expect(left('שלום'), lessThan(1));
      expect(left('שלום'), lessThan(left('&&')));
      expect(left('&&'), lessThan(left('rm x')));
      expect(left('ls'), greaterThan(0));
      await close(tester, gateway);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets('a card says how a run went and whose it was', (tester) async {
    final gateway = await open(
      tester,
      phone: ManagerGateway()
        ..devices = [
          TrustedDevice('1' * 64, '2' * 64, 'mac', const [
            'control',
          ], name: 'Truck'),
        ],
      page: _page(
        runs: [
          CommandRun(
            id: '1',
            device: 'preview-device',
            text: 'make',
            state: 'Exit 2 · 0:05',
            failed: true,
            output: CommandOutput('no rule\n'),
          ),
          const CommandRun(
            id: '2',
            device: 'mac',
            text: 'cargo test',
            state: 'Running · 0:41',
            running: true,
            read: false,
          ),
          const CommandRun(
            id: '3',
            device: 'gone',
            text: 'ls',
            state: 'Stopped after 30 minutes',
          ),
        ],
      ),
    );
    final error = Theme.of(tester.element(thread)).colorScheme.error;
    expect(tester.widget<Text>(find.text('Exit 2 · 0:05')).style?.color, error);
    expect(find.text('no rule'), findsOneWidget);
    final other = find.text('from Truck · Running · 0:41');
    expect(tester.widget<Text>(other).style?.color, isNot(error));
    expect(find.text('Stopped after 30 minutes'), findsOneWidget);
    expect(
      gateway.commands.calls.where((call) => call.startsWith('appeared')),
      unorderedEquals(['appeared 1', 'appeared 2', 'appeared 3']),
      reason: 'each once',
    );
    expect(button('Stop'), findsOneWidget);
    expect(button('Copy'), findsNWidgets(2));

    await tester.tap(button('Stop'));
    expect(gateway.commands.calls.last, 'stop 2');
    CommandPage last({bool stopping = false, String? hint}) => _page(
      hint: hint,
      runs: [
        CommandRun(
          id: '2',
          text: 'cargo test',
          state: 'Running · 0:42',
          running: true,
          stopping: stopping,
        ),
      ],
    );
    await say(tester, gateway, page: last(stopping: true));
    expect(enabled(tester, button('Stop')), isFalse);
    expect(find.text('no rule'), findsNothing);
    // Connecting again.
    await say(
      tester,
      gateway,
      host: const CommandSwitch(on: true),
      page: last(hint: 'Not connected to Genie.'),
    );
    expect(thread, findsOneWidget);
    expect(enabled(tester, button('Stop')), isFalse);
    expect(find.text('Not connected to Genie.'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a run goes to the agent’s box, a long one as a file', (
    tester,
  ) async {
    const done = CommandRun(id: '1', text: 'ls', state: 'Done · 0:00');
    final gateway = await open(tester, page: _page(runs: const [done]));
    final chosen = controller(tester)..saveDraft(_codex, 'Why?');
    gateway.commands.sent = (
      text: '\$ ls\na\n\nWhy?',
      file: null,
      name: 'Command output.txt',
    );
    await tester.tap(button('Send to Agent'));
    await tester.pumpAndSettle();
    expect(gateway.commands.calls, contains('message 1 before Why?'));
    expect(thread, findsNothing);
    expect(
      tester.widget<TextField>(message).controller?.text,
      '\$ ls\na\n\nWhy?',
    );
    expect(gateway.made, isEmpty);

    Future<void> again() async {
      await tester.tap(cmd);
      await tester.pumpAndSettle();
      await say(tester, gateway, page: _page(runs: const [done]));
      gateway.commands.sent = (
        text: '\$ ls\n\nWhy?',
        file: 'out é\n',
        name: 'Command output.txt',
      );
      await tester.tap(button('Send to Agent'));
      await tester.pumpAndSettle();
    }

    chosen.saveDraft(_codex, 'Why?');
    await again();
    expect(gateway.made.keys.single.name, 'Command output.txt');
    expect(utf8.decode(gateway.made.values.single), 'out é\n');
    expect(chosen.files(_codex), gateway.made.keys);
    expect(tester.widget<TextField>(message).controller?.text, '\$ ls\n\nWhy?');

    // The file can't be made: the box stays, and the chat says why.
    chosen.saveDraft(_codex, 'Why?');
    gateway.addRefusal = 'The phone is full.';
    await again();
    expect(tester.widget<TextField>(message).controller?.text, 'Why?');
    expect(find.text('The phone is full.'), findsOneWidget);
    expect(chosen.files(_codex), hasLength(1));
    await close(tester, gateway);
  });

  testWidgets('Copy has the command and its output, once it is all here', (
    tester,
  ) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    CommandPage page({required bool read}) => _page(
      runs: [CommandRun(id: '1', text: 'ls', state: 'Done · 0:00', read: read)],
    );
    final gateway = await open(tester, page: page(read: false));
    expect(enabled(tester, button('Copy')), isFalse);
    expect(enabled(tester, button('Send to Agent')), isFalse);
    await say(tester, gateway, page: page(read: true));
    gateway.commands.copied = '\$ ls\na';
    await tester.tap(button('Copy'));
    await tester.pump();
    await tester.pump();
    expect(copied, '\$ ls\na');
    expect(button('Copied'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(button('Copy'), findsOneWidget);
    await close(tester, gateway);
  });

  group('256 KB of output', () {
    // As the host sends it: lines of all lengths, 64 KB at a time.
    final written = StringBuffer();
    for (var i = 0; written.length < 256 * 1024; i++) {
      written.writeln('$i ${'word ' * (i % 37)}');
    }
    final all = written.toString();
    CommandPage page(int size, {List<CommandRun> before = const []}) => _page(
      runs: [
        ...before,
        CommandRun(
          id: 'long',
          text: 'make',
          state: 'Running · 0:01',
          running: true,
          output: CommandOutput(all.substring(0, size)),
        ),
      ],
    );
    final parts = [for (var i = 1; i <= 4; i++) i * 64 * 1024];

    testWidgets('is followed at its end, and laid out only there', (
      tester,
    ) async {
      final gateway = await open(tester, page: page(0));
      final position = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.descendant(
                    of: thread,
                    matching: find.bySubtype<CustomScrollView>(),
                  ),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      final pieces = find.descendant(
        of: thread,
        matching: find.byType(SelectionArea),
      );
      for (final size in parts) {
        await say(tester, gateway, page: page(size));
        expect(position.extentAfter, 0, reason: '$size');
        expect(
          find.textContaining(all.substring(size - 60, size).split('\n').last),
          findsWidgets,
        );
        expect(button('Stop').hitTestable(), findsOneWidget);
        expect(
          pieces.evaluate().length,
          inInclusiveRange(1, 8),
          reason: 'only what is on the screen',
        );
      }
      final watch = Stopwatch()..start();
      for (var i = 0; i < 20; i++) {
        await say(tester, gateway, page: page(parts.last));
      }
      debugPrint('256 KB: ${watch.elapsedMilliseconds / 20} ms a change');
      await close(tester, gateway);
    });

    testWidgets('leaves the page where the owner reads', (tester) async {
      final before = [
        for (var i = 0; i < 6; i++)
          CommandRun(
            id: 'run-$i',
            text: 'command $i',
            state: 'Done · 0:01',
            output: CommandOutput('output of $i\n' * 12),
          ),
      ];
      final gateway = await open(tester, page: page(parts[0], before: before));
      // First inside the long output, then in a card above it.
      for (final (up, words) in [
        (300.0, 'word word'),
        (60000.0, 'output of'),
      ]) {
        await tester.drag(thread, Offset(0, up));
        await tester.pumpAndSettle();
        final row = find
            .descendant(of: thread, matching: find.textContaining(words))
            .first;
        final top = tester.getTopLeft(row);
        await say(tester, gateway, page: page(parts[1], before: before));
        await say(tester, gateway, page: page(parts[3], before: before));
        expect(tester.getTopLeft(row), top, reason: words);
      }
      await close(tester, gateway);
    });
  });

  testWidgets('after signing out nothing of it is left', (tester) async {
    final gateway = await open(
      tester,
      page: _page(
        draft: 'secret',
        runs: [
          CommandRun(
            id: '1',
            text: 'ls',
            state: 'Done · 0:00',
            output: CommandOutput('private\n'),
          ),
        ],
      ),
    );
    final commands = controller(tester).commands;
    expect(find.text('private'), findsOneWidget);
    gateway.commands.states.add(const CommandsState());
    await tester.pumpAndSettle();
    expect(thread, findsNothing);
    expect(find.text('private'), findsNothing);
    expect(commands.page, isNull);
    expect(commands.output('1'), isNull);
    expect(commands.switches.value, isEmpty);
    await close(tester, gateway);
  });

  group('the switch on a host’s page', () {
    final toggle = find.byKey(const ValueKey('run-commands'));
    bool value(WidgetTester tester) => tester
        .widget<CupertinoSwitch>(
          find.descendant(of: toggle, matching: find.byType(CupertinoSwitch)),
        )
        .value;

    Future<ManagerGateway> host(WidgetTester tester, String id) async {
      final gateway = ManagerGateway();
      await launch(
        tester,
        gateway,
        'paired-hosts',
        size: const Size(402, 2400),
      );
      await tester.tap(find.byKey(ValueKey('host-options-$id')));
      await tester.pumpAndSettle();
      return gateway;
    }

    testWidgets('is a manager’s, while the host says it', (tester) async {
      final gateway = await host(tester, _genie);
      expect(toggle, findsNothing);
      for (final state in const [
        CommandSwitch(),
        CommandSwitch(on: false, ready: true),
        CommandSwitch(on: true, manages: true),
      ]) {
        await say(tester, gateway, host: state);
        expect(toggle, findsNothing);
      }
      await say(tester, gateway, host: _off);
      expect(toggle, findsOneWidget);
      expect(find.text('Run Commands'), findsOneWidget);
      await close(tester, gateway);
    });

    testWidgets('isn’t on another host’s', (tester) async {
      final gateway = await host(tester, _studio);
      await say(tester, gateway);
      expect(toggle, findsNothing);
      await close(tester, gateway);
    });

    testWidgets('moves when the host has answered', (tester) async {
      final gateway = await host(tester, _genie);
      await say(tester, gateway, host: _off);
      expect(value(tester), isFalse);
      gateway.commands.asked = CommandsState(
        hosts: const {_genie: _off},
        question: _question('on', null),
      );
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(gateway.commands.calls, ['ask $_genie']);
      expect(find.text('Let Astation run commands on Genie?'), findsOneWidget);
      expect(asked, findsNothing);
      expect(value(tester), isFalse);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(gateway.commands.calls.last, 'confirm on on Genie in ');

      await say(
        tester,
        gateway,
        host: const CommandSwitch(
          on: false,
          ready: true,
          manages: true,
          changing: true,
        ),
      );
      expect(confirm, findsNothing);
      expect(value(tester), isFalse);
      await tester.tap(toggle, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(gateway.commands.calls, hasLength(2), reason: 'one at a time');
      await say(tester, gateway);
      expect(value(tester), isTrue);

      // Off asks nothing.
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(gateway.commands.calls.last, 'off $_genie');
      expect(confirm, findsNothing);
      expect(value(tester), isTrue);
      await say(tester, gateway, host: _off);
      expect(value(tester), isFalse);
      await close(tester, gateway);
    });

    testWidgets('says what integrations can do then', (tester) async {
      const words =
          'Integrations with all five permissions can then also run commands '
          'with ! in a chat, without asking you each time.';
      final gateway = await host(tester, _genie);
      await say(tester, gateway, host: _off);
      expect(find.textContaining(words), findsOneWidget);
      gateway.commands.asked = CommandsState(
        hosts: const {_genie: _off},
        question: _question('q', null),
      );
      await tester.tap(find.byKey(const ValueKey('run-commands')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('command-note'))).data,
        words,
      );
      await close(tester, gateway);
    });

    testWidgets('says why it didn’t change', (tester) async {
      final gateway = await host(tester, _genie);
      await say(
        tester,
        gateway,
        host: const CommandSwitch(
          on: false,
          ready: true,
          manages: true,
          note: 'Only a manager can turn this on.',
        ),
      );
      expect(find.text('Only a manager can turn this on.'), findsOneWidget);
      await close(tester, gateway);
    });

    for (final (platform, words) in [
      (TargetPlatform.iOS, 'Face ID'),
      (TargetPlatform.android, 'your fingerprint'),
    ]) {
      testWidgets('names the check of ${platform.name}', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        final gateway = await host(tester, _genie);
        await say(tester, gateway, host: _off);
        expect(
          find.textContaining('Each command you run asks for $words.'),
          findsOneWidget,
        );
        await close(tester, gateway);
        debugDefaultTargetPlatformOverride = null;
      });
    }
  });
}
