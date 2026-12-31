import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

ChatMessage _message(
  String id,
  MessageRole role,
  String markdown, [
  List<ToolActivity> tools = const [],
]) => ChatMessage(
  id: id,
  role: role,
  markdown: markdown,
  createdAt: DateTime(2026, 12, 28, 12, 51),
  tools: tools,
);

/// Shows [messages] as one chat; the answer closes it.
Future<Future<void> Function()> _show(
  WidgetTester tester,
  List<ChatMessage> messages, {
  void Function(PreviewGateway gateway)? onGateway,
}) async {
  final gateway = PreviewGateway(signedIn: true);
  onGateway?.call(gateway);
  final controller = WorkspaceController(gateway);
  await controller.start();
  await tester.pumpWidget(
    MaterialApp(
      theme: astationTheme(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: Column(
            children: [
              for (final (index, message) in messages.indexed)
                MessageView(
                  message: message,
                  previous: index == 0 ? null : messages[index - 1],
                  next: index + 1 < messages.length
                      ? messages[index + 1]
                      : null,
                  provider: 'claude',
                  controller: controller,
                ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return () async {
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.dispose();
  };
}

void main() {
  const command = 'grep "welcomed member" ~/.config/atem/runtime.log | tail -3';

  testWidgets('a command of the agent’s own is a small line', (tester) async {
    final close = await _show(tester, [
      ChatMessage.fromJson({
        'id': 'one',
        'role': 'user',
        'markdown': '/compact',
        'createdAt': '2026-12-30T10:24:00.000',
        'tools': <Object?>[],
        'discussed': false,
        'command': true,
      }),
      _message('two', MessageRole.assistant, 'Done.'),
    ]);
    final line = tester.widget<Text>(find.textContaining('You sent /compact'));
    expect(
      line.textSpan!.toPlainText(),
      startsWith('You sent /compact to Claude · '),
    );
    expect(find.text('/compact'), findsNothing, reason: 'it has no bubble');
    await close();
  });

  testWidgets('an agent\'s steps read as one reply, each tool with a preview', (
    tester,
  ) async {
    final close = await _show(tester, [
      _message('u', MessageRole.user, 'Why is it disconnected?'),
      _message('a', MessageRole.assistant, 'I will look at the log.', const [
        ToolActivity(title: 'Bash', detail: command),
      ]),
      _message('b', MessageRole.assistant, '', const [
        ToolActivity(title: 'Read', detail: '/home/dev/app/lib/src/chat.dart'),
        ToolActivity(title: 'TodoWrite', detail: ''),
        ToolActivity(
          title: 'Shell',
          detail: 'cd /home/dev/app && A=1; ls /home/dev/app/lib',
        ),
        ToolActivity(title: 'Zsh', detail: 'cd /srv/app'),
      ]),
      _message('c', MessageRole.assistant, 'Fixed.'),
    ]);
    // One heading and one copy button, for the answer.
    expect(find.text('Claude'), findsOneWidget);
    expect(find.byTooltip('Copy'), findsOneWidget);
    expect(find.text(command), findsOneWidget);
    expect(find.text('…/src/chat.dart'), findsOneWidget);
    // A command without the folder it moves to, unless that is all it does.
    expect(find.text('ls ~/app/lib'), findsOneWidget);
    expect(find.text('cd /srv/app'), findsOneWidget);
    // The tools of both messages are rows of one panel, one right after another.
    final bash = tester.getRect(find.text('Bash'));
    final read = tester.getRect(find.text('Read'));
    final todo = tester.getRect(find.text('TodoWrite'));
    expect(read.top - bash.top, lessThan(40));
    expect(todo.top - read.top, read.top - bash.top);

    await tester.tap(find.text('Read'));
    await tester.pumpAndSettle();
    expect(find.text('/home/dev/app/lib/src/chat.dart'), findsOneWidget);
    expect(find.text('…/src/chat.dart'), findsNothing);
    await tester.tap(find.text('Read'));
    await tester.pumpAndSettle();
    expect(find.text('…/src/chat.dart'), findsOneWidget);
    await close();
  });

  test('an MCP server\'s tool reads in words', () {
    const raw = 'mcp__atem_agora_docs_mcp__algolia_search_index_docs_portal_en';
    const use = 'Algolia search index docs portal en';
    for (final (tool, summary, name, detail) in [
      (raw, raw, 'Agora Docs MCP', use),
      (raw, '', 'Agora Docs MCP', use),
      (raw, 'token server', 'Agora Docs MCP', 'token server\n$use'),
      ('mcp__github__create__issue', '', 'Github', 'Create issue'),
      ('mcp__atem-portal__list-projects', '', 'Portal', 'List projects'),
      ('mcp__atem__status', '', 'Atem', 'Status'),
      ('Bash', 'npm test', 'Bash', 'npm test'),
      ('mcp__github', '', 'mcp__github', ''),
      ('mcp____x', 'a', 'mcp____x', 'a'),
      ('my__mcp__tool', '', 'my__mcp__tool', ''),
    ]) {
      final shown = ToolActivity.fromJson({'title': tool, 'detail': summary});
      expect([shown.title, shown.detail], [name, detail], reason: tool);
    }
  });

  testWidgets('what an MCP server was asked stands beside its name', (
    tester,
  ) async {
    final close = await _show(tester, [
      _message('u', MessageRole.user, 'Search the docs'),
      _message('a', MessageRole.assistant, 'I will search.', [
        ToolActivity.fromJson(const {
          'title': 'mcp__atem_agora_docs_mcp__search_docs',
          'detail': 'token server',
        }),
      ]),
    ]);
    final name = find.text('Agora Docs MCP');
    expect(name, findsOneWidget);
    expect(tester.getSize(name).height, lessThan(24));
    final asked = find.textContaining('token server');
    expect(tester.widget<Text>(asked).maxLines, 1);
    await tester.tap(name);
    await tester.pumpAndSettle();
    expect(find.text('token server\nSearch docs'), findsOneWidget);
    await close();
  });

  testWidgets('a note from Claude Code is a line, not the owner\'s message', (
    tester,
  ) async {
    ChatMessage note(String id, String words) => _message(
      id,
      MessageRole.user,
      '<task-notification>\n<task-id>b4e36numz</task-id>\n'
      '<status>completed</status>\n<summary>CI is done</summary>\n'
      '</task-notification>$words',
    ).withoutNotes!;
    final close = await _show(tester, [
      note('n', ''),
      note('m', '\nMerge it'),
      _message('a', MessageRole.assistant, 'Merged.'),
    ]);
    expect(find.textContaining('CI is done · '), findsNWidgets(2));
    expect(find.bySemanticsLabel('Completed'), findsNWidgets(2));
    expect(find.textContaining('b4e36numz'), findsNothing);
    // Only the words somebody wrote stand in a bubble.
    expect(find.byType(MarkdownBody), findsNWidgets(2));
    expect(find.text('Merge it'), findsOneWidget);
    expect(find.text('Claude'), findsOneWidget);
    await close();
  });

  testWidgets('a tapped address opens, one behind other words is shown first', (
    tester,
  ) async {
    Future<Uri?> tap(String markdown, String words, {String? confirm}) async {
      late PreviewGateway gateway;
      final close = await _show(tester, [
        _message('a', MessageRole.assistant, markdown),
      ], onGateway: (value) => gateway = value);
      await tester.tap(find.text(words, findRichText: true).first);
      await tester.pumpAndSettle();
      expect(
        find.text('Open in browser?'),
        confirm == null ? findsNothing : findsOneWidget,
      );
      if (confirm != null) {
        expect(gateway.lastExternal, isNull);
        expect(find.text(confirm), findsOneWidget);
        await tester.tap(find.text('Open link'));
        await tester.pumpAndSettle();
      }
      await close();
      return gateway.lastExternal;
    }

    const page = 'https://example.org/a_b';
    const lan = 'http://10.0.0.5:8080/x?y=1';
    expect(await tap(page, page), Uri.parse(page));
    expect(await tap('`$lan`', lan), Uri.parse(lan));
    expect(await tap('[a file](file:///etc/passwd)', 'a file'), isNull);
    expect(
      await tap('[the page]($page)', 'the page', confirm: page),
      Uri.parse(page),
    );
  });

  group('a shell command', () {
    ChatMessage ran(String text, [ShellOutput? output]) => ChatMessage(
      id: text,
      role: MessageRole.user,
      markdown: text,
      createdAt: DateTime(2026, 12, 28, 12, 51),
      command: true,
      output: output,
    );
    final red = const Color(0xFFF2A79D);
    Color? colour(WidgetTester tester, String text) =>
        tester.widget<Text>(find.text(text)).style?.color;

    testWidgets('shows as one, not as the owner’s message', (tester) async {
      final close = await _show(tester, [
        ran(
          '!bash ~/x/check.sh',
          const ShellOutput('Started.\nIt takes\t4 minutes.\n\n', exitCode: 0),
        ),
        _message('a', MessageRole.assistant, 'I will wait.'),
        ran('! make', ShellOutput('${'line\n' * 11}the end', exitCode: 1)),
      ]);
      // Only the agent's answer is a message.
      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(find.textContaining('You sent'), findsNothing);
      expect(find.bySemanticsLabel('Command'), findsNWidgets(2));
      expect(find.text('bash ~/x/check.sh'), findsOneWidget);
      expect(find.text('Started.\nIt takes        4 minutes.'), findsOneWidget);
      expect(find.text('make'), findsOneWidget);
      expect(colour(tester, 'Exit 1'), red);
      expect(find.text('Exit 0'), findsNothing);

      expect(find.textContaining('the end'), findsNothing);
      await tester.tap(find.text('Show all'));
      await tester.pumpAndSettle();
      expect(find.textContaining('the end'), findsOneWidget);
      await close();
    });

    testWidgets(
      'says when it printed nothing, and stands alone when that isn’t '
      'known',
      (tester) async {
        final close = await _show(tester, [
          ran('!true', const ShellOutput('')),
          ran('!false', const ShellOutput('\n  \n', exitCode: 1)),
          ran('!wc', const ShellOutput('\n  12  a.txt\n\n')),
          ran('!sleep 100'),
        ]);
        expect(find.text('No output'), findsNWidgets(2));
        expect(find.text('Exit 1'), findsOneWidget);
        expect(find.text('  12  a.txt'), findsOneWidget);
        expect(find.text('sleep 100'), findsOneWidget);
        expect(find.text('Running'), findsNothing);
        await close();
      },
    );

    testWidgets('runs until its output is there', (tester) async {
      Future<void> show(ChatMessage message) async {
        final gateway = PreviewGateway(signedIn: true);
        final controller = WorkspaceController(gateway);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MessageView(
                message: message,
                provider: 'claude',
                controller: controller,
                writing: true,
              ),
            ),
          ),
        );
        addTearDown(() async {
          controller.dispose();
          await gateway.dispose();
        });
      }

      await show(ran('!cargo test'));
      expect(find.text('Running'), findsOneWidget);
      // The agent answers now.
      await show(ran('!cargo test', const ShellOutput('ok')));
      expect(find.text('Running'), findsNothing);
      expect(find.text('ok'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('a long message starts folded', (tester) async {
    final long = '${'word ' * 400}end of it';
    final close = await _show(tester, [
      _message('u', MessageRole.user, long),
      _message('v', MessageRole.user, 'A short one'),
    ]);
    expect(find.textContaining('end of it'), findsNothing);
    expect(find.text('Show all'), findsOneWidget);
    await tester.tap(find.text('Show all'));
    await tester.pumpAndSettle();
    expect(find.textContaining('end of it'), findsOneWidget);
    await tester.ensureVisible(find.text('Show less'));
    await tester.tap(find.text('Show less'));
    await tester.pumpAndSettle();
    expect(find.textContaining('end of it'), findsNothing);
    await close();
  });

  testWidgets('another agent\'s message shows its sender and words only', (
    tester,
  ) async {
    const tag = '[atem ABAB-RYEP-CREZ]';
    final close = await _show(tester, [
      _message(
        'u',
        MessageRole.user,
        '$tag Atem message b7e20b49-bdc7-4436-b996-6fee5ed487a6 '
            '/ workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe from host:far-away\n'
            '$tag This tag changes with every prompt.\n'
            '$tag begin prompt (12 bytes)\nTell me time\n$tag end prompt',
      ),
    ]);
    expect(find.text('Message from far-away'), findsOneWidget);
    expect(find.text('Tell me time'), findsOneWidget);
    expect(find.textContaining('This tag changes'), findsNothing);
    await close();
  });
}
