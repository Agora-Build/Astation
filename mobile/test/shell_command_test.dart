import 'package:astation_mobile/src/canvas.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/commands.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch;
import 'support/preview_gateway.dart';

const _codex = PreviewGateway.codex;
const _genie = 'genie-preview';
const _on = CommandSwitch(on: true, ready: true, manages: true);

class _Gateway extends ManagerGateway {
  final prompts = <String>[];

  @override
  Future<void> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    List<String> files = const [],
  }) {
    prompts.add(text);
    return super.sendPrompt(context, target, text, files: files);
  }
}

CommandsState _state({
  CommandSwitch host = _on,
  CommandQuestion? question,
  CommandAnswer? answer,
}) => CommandsState(hosts: {_genie: host}, question: question, answer: answer);

CommandQuestion _question(String id, String text) =>
    (host: _genie, id: id, text: text, length: null, confirming: false);

SendingMessage _sending(
  String text, {
  SendingState state = SendingState.failed,
  String? detail,
  List<ChatFile> files = const [],
}) => SendingMessage(
  requestId: 'request',
  text: text,
  files: files,
  state: state,
  detail: detail,
  canCancel: true,
);

void main() {
  final box = find.byKey(const ValueKey('message-composer'));
  final send = find.byKey(const ValueKey('send-message'));
  final line = find.byKey(const ValueKey('shell-line'));
  final confirm = find.byKey(const ValueKey('confirm-command'));
  final cancel = find.byKey(const ValueKey('cancel-command'));

  Future<_Gateway> open(WidgetTester tester, {CommandSwitch host = _on}) async {
    final gateway = _Gateway();
    await launch(tester, gateway, null);
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    gateway.commands.states.add(_state(host: host));
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> close(WidgetTester tester, _Gateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  WorkspaceController controller(WidgetTester tester) =>
      tester.widget<ConversationPane>(find.byType(ConversationPane)).controller;
  String written(WidgetTester tester) =>
      tester.widget<TextField>(box).controller!.text;
  String? font(WidgetTester tester) =>
      tester.widget<TextField>(box).style?.fontFamily;

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(box, text);
    await tester.pumpAndSettle();
  }

  /// Types and sends it. The question comes, and with a yes [answer].
  Future<void> ask(
    WidgetTester tester,
    _Gateway gateway,
    String text, {
    CommandAnswer answer = (id: 'q', sent: true, why: null),
  }) async {
    gateway.commands
      ..asked = _state(
        question: _question('q', text.trim()),
        answer: (id: 'q', sent: false, why: null),
      )
      ..answered = _state(answer: answer);
    await type(tester, text);
    await tester.tap(send);
    await tester.pumpAndSettle();
  }

  testWidgets('the box says what a ! does, while it does it', (tester) async {
    final gateway = await open(tester);
    await type(tester, 'ls');
    expect(line, findsNothing);
    expect(font(tester), isNull);
    await type(tester, '!git status --short');
    expect(
      tester.widget<Text>(line).data,
      'Shell command on Genie, run by Codex',
    );
    expect(font(tester), 'PlexMono');
    expect(find.byTooltip('Add photos or files'), findsOneWidget);
    expect(find.byTooltip('Voice input'), findsOneWidget);
    expect(find.text('Polish'), findsNothing);
    // `--` stays two dashes.
    final field = tester.widget<TextField>(box);
    expect(field.smartDashesType, SmartDashesType.disabled);
    expect(field.smartQuotesType, SmartQuotesType.disabled);
    await type(tester, 'git status !');
    expect(line, findsNothing);
    expect(font(tester), isNull);

    await type(tester, ' !ls');
    expect(line, findsOneWidget);
    for (final host in const [
      CommandSwitch(on: false, ready: true, manages: true),
      CommandSwitch(on: true, manages: true),
      CommandSwitch(),
    ]) {
      gateway.commands.states.add(_state(host: host));
      await tester.pumpAndSettle();
      expect(line, findsNothing, reason: 'it wouldn’t be taken as one');
    }
    await close(tester, gateway);
  });

  testWidgets('it goes once the owner says yes', (tester) async {
    final gateway = await open(tester);
    await ask(tester, gateway, '  !cargo test  --all \n');
    expect(gateway.commands.calls, ['ask Codex on Genie: !cargo test  --all']);
    expect(find.text('Run this on Genie?'), findsOneWidget);
    expect(find.text('!cargo test  --all'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('command-note'))).data,
      'Codex runs it. It keeps the output for your next message.',
    );
    expect(written(tester), '  !cargo test  --all \n');

    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(
      gateway.commands.calls.last,
      'confirm q on Genie in Astation mobile',
    );
    expect(confirm, findsNothing);
    expect(written(tester), isEmpty);
    expect(controller(tester).draft(_codex), isEmpty);
    expect(gateway.prompts, isEmpty, reason: 'the native side sends it');
    expect(
      controller(tester).earlier.messages(_codex).first.text,
      '!cargo test  --all',
    );
    await close(tester, gateway);
  });

  testWidgets('Claude reads what it prints', (tester) async {
    final gateway = await open(tester);
    await tester.tap(find.byTooltip('Back to chats'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Relay reliability').last);
    await tester.pumpAndSettle();
    final claude = controller(tester).selected!;
    gateway.commands
      ..states.add(CommandsState(hosts: {claude.host: _on}))
      ..asked = CommandsState(
        hosts: {claude.host: _on},
        question: (
          host: claude.host,
          id: 'q',
          text: '!ls',
          length: null,
          confirming: false,
        ),
      );
    await type(tester, '!ls');
    expect(tester.widget<Text>(line).data, endsWith('run by Claude'));
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(find.text('Claude runs it and reads the output.'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('Cancel and a no leave it in the box and say nothing', (
    tester,
  ) async {
    final gateway = await open(tester);
    await ask(tester, gateway, '!ls');
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(gateway.commands.calls.last, 'cancel $_genie');
    expect(written(tester), '!ls');
    expect(line, findsOneWidget);

    await ask(
      tester,
      gateway,
      '!ls',
      answer: (id: 'q', sent: false, why: null),
    );
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(confirm, findsNothing);
    expect(written(tester), '!ls');
    expect(line, findsOneWidget);
    expect(gateway.prompts, isEmpty);
    expect(
      controller(tester).earlier.messages(_codex).map((kept) => kept.text),
      isNot(contains('!ls')),
    );
    await close(tester, gateway);
  });

  testWidgets('why it can’t go stands above the box', (tester) async {
    final gateway = await open(tester);
    const why = 'A ! command runs only while Codex is ready.';
    gateway.commands.refused = why;
    await type(tester, '!ls');
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(find.text(why), findsOneWidget);
    expect(line, findsNothing);
    expect(confirm, findsNothing);
    expect(written(tester), '!ls');
    // Until the box says something else.
    await type(tester, '!ls -la');
    expect(find.text(why), findsNothing);
    expect(line, findsOneWidget);

    // The connection went while the owner read it.
    gateway.commands.refused = null;
    await ask(
      tester,
      gateway,
      '!ls',
      answer: (
        id: 'q',
        sent: false,
        why: 'The connection was lost before this ran.',
      ),
    );
    gateway.commands.states.add(gateway.commands.answered!);
    await tester.pumpAndSettle();
    expect(confirm, findsNothing);
    expect(
      find.text('The connection was lost before this ran.'),
      findsOneWidget,
    );
    expect(written(tester), '!ls');
    expect(gateway.prompts, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('files are told of', (tester) async {
    final gateway = await open(tester);
    gateway.picks = [
      (
        file: const ChatFile(
          id: 'a',
          name: 'a.txt',
          size: 1,
          mediaType: 'text/plain',
        ),
        refusal: null,
      ),
    ];
    await controller(tester).addFiles(_codex, FileSource.files);
    gateway.commands.refused = 'A ! command can’t have files.';
    await type(tester, '!ls');
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(gateway.commands.calls.last, 'ask Codex on Genie: !ls with files');
    expect(find.text('A ! command can’t have files.'), findsOneWidget);
    expect(controller(tester).files(_codex), hasLength(1));
    await close(tester, gateway);
  });

  testWidgets('the canvas stays when the box has a command', (tester) async {
    final gateway = await open(tester);
    final work = controller(tester);
    work.earlier.canvas(_codex).put(const Thing('1', ThingKind.box));
    gateway.commands.refused = 'A ! command can’t have files.';
    await tester.enterText(box, '!ls');
    await tester.runAsync(() => work.sendCanvas(_codex));
    await tester.pumpAndSettle();
    expect(work.fileNotes(_codex), ['A ! command can’t have files.']);
    expect(work.files(_codex), isEmpty);
    expect(work.earlier.canvas(_codex).things, hasLength(1));
    expect(written(tester), '!ls');
    expect(gateway.prompts, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('taking over comes before the question', (tester) async {
    final gateway = await open(tester);
    gateway.commands.asked = null;
    await type(tester, '!ls');
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(gateway.commands.calls, ['ask Codex on Genie: !ls']);
    expect(confirm, findsNothing);
    expect(written(tester), isEmpty, reason: 'it waits in the chat');
    expect(gateway.prompts, isEmpty);

    gateway
      ..sending = [_sending('!ls', state: SendingState.held)]
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('Another device controls this agent.'), findsOneWidget);
    gateway.commands.asked = _state(question: _question('q', '!ls'));
    await tester.tap(find.text('Take Over and Send'));
    await tester.pumpAndSettle();
    expect(
      gateway.commands.calls.last,
      'ask Codex on Genie: !ls again request',
    );
    expect(confirm, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('Try Again and Take Over ask the owner again', (tester) async {
    final gateway = await open(tester);
    const why = 'The connection was lost before this ran.';
    gateway
      ..sending = [_sending('!ls *.txt *.md', detail: why)]
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text(why), findsOneWidget);
    expect(
      tester.widget<Text>(find.text('!ls *.txt *.md')).style?.fontFamily,
      'PlexMono',
    );
    await type(tester, 'something else');
    gateway.commands
      ..asked = _state(question: _question('q', '!ls *.txt *.md'))
      ..answered = _state(answer: (id: 'q', sent: true, why: null));
    await tester.tap(find.text('Try Again'));
    await tester.pumpAndSettle();
    expect(gateway.commands.calls, [
      'ask Codex on Genie: !ls *.txt *.md again request',
    ]);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(confirm, findsNothing);
    expect(written(tester), 'something else');
    expect(gateway.retried, isEmpty);

    // Why it can't stands at the message, not at the box.
    gateway.commands.refused = 'Not connected to Genie.';
    await tester.tap(find.text('Try Again'));
    await tester.pumpAndSettle();
    expect(find.text('Not connected to Genie.'), findsNothing);
    expect(confirm, findsNothing);
    gateway.commands.refused = 'A ! command can’t have files.';

    // A discussion's message may have some.
    const file = ChatFile(id: 'a', name: 'a', size: 1, mediaType: 'text/plain');
    gateway
      ..sending = [
        _sending('!ls', files: const [file]),
      ]
      ..emit();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try Again'));
    await tester.pumpAndSettle();
    expect(
      gateway.commands.calls.last,
      'ask Codex on Genie: !ls with files again request',
    );
    gateway.commands.refused = null;

    gateway
      ..sending = [_sending('!ls', state: SendingState.held)]
      ..emit();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Take Over and Send'));
    await tester.pumpAndSettle();
    expect(confirm, findsOneWidget);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(gateway.retried, isEmpty);

    // Another message goes again as before.
    gateway
      ..sending = [_sending('Look!')]
      ..emit();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try Again'));
    await tester.pumpAndSettle();
    expect(gateway.retried, [('request', false)]);
    await close(tester, gateway);
  });

  testWidgets('other messages go as they did', (tester) async {
    final gateway = await open(tester);
    for (final text in ['Look at this!', '/compact', '//links', 'Why !ls?']) {
      await type(tester, text);
      await tester.tap(send);
      await tester.pumpAndSettle();
    }
    expect(gateway.prompts, [
      'Look at this!',
      '/compact',
      '/links',
      'Why !ls?',
    ]);
    expect(gateway.commands.calls, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('what the native side says of it is read', (tester) async {
    CommandAnswer? answer(Object? json) =>
        CommandsState.fromJson({'hosts': <Object?, Object?>{}, 'answer': json})
            .answer;
    expect(answer(null), isNull);
    expect(answer({'id': 'q', 'sent': true, 'why': null}), (
      id: 'q',
      sent: true,
      why: null,
    ));
    expect(answer({'id': 'q', 'sent': false, 'why': 'Why'})?.why, 'Why');
  });
}
