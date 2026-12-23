import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:astation_mobile/src/welcome.dart';
import 'package:astation_mobile/src/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

void main() {
  for (final viewport in [
    const Size(320, 568),
    const Size(390, 844),
    const Size(1024, 768),
    const Size(1114, 720),
    const Size(720, 1114),
  ]) {
    for (final scale in [1.0, 1.8]) {
      testWidgets('welcome fits $viewport at text scale $scale', (
        tester,
      ) async {
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final gateway = PreviewGateway();
        final controller = WorkspaceController(gateway);
        await controller.start();
        final features = <DisplayFeature>[
          if (viewport.width == 1114)
            const DisplayFeature(
              bounds: Rect.fromLTWH(540, 0, 34, 720),
              type: DisplayFeatureType.hinge,
              state: DisplayFeatureState.postureFlat,
            ),
          if (viewport.height == 1114)
            const DisplayFeature(
              bounds: Rect.fromLTWH(0, 540, 720, 34),
              type: DisplayFeatureType.hinge,
              state: DisplayFeatureState.postureHalfOpened,
            ),
        ];
        await tester.pumpWidget(
          MaterialApp(
            theme: astationTheme(),
            home: MediaQuery(
              data: MediaQueryData(
                size: viewport,
                textScaler: TextScaler.linear(scale),
                displayFeatures: features,
              ),
              child: Scaffold(body: WelcomeScreen(controller: controller)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byIcon(Icons.smartphone_rounded), findsOneWidget);
        await tester.tap(
          find.byTooltip('Show Vox Realtime'),
          warnIfMissed: false,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
        await gateway.dispose();
      });
    }
  }

  testWidgets('preview signs in, switches conversations and keeps drafts', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    expect(find.text('DESIGN PREVIEW · SAMPLE DATA'), findsOneWidget);
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('message-composer')),
      'A draft for Codex',
    );
    await tester.longPress(find.text('Astation mobile').first);
    await tester.pumpAndSettle();
    expect(find.text('Switch conversation'), findsOneWidget);
    expect(find.text('Show all agents'), findsOneWidget);
    await tester.tap(find.text('Relay reliability'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('message-composer')))
          .controller!
          .text,
      isEmpty,
    );
    await tester.longPress(find.text('Relay reliability').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Astation mobile'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('message-composer')))
          .controller!
          .text,
      'A draft for Codex',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('chat sends only typed text and a tap closes the keyboard', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    final composer = find.byKey(const ValueKey('message-composer'));
    final send = find.byKey(const ValueKey('send-message'));
    // A host that says nothing about tasks gets no Chat | Task switch.
    expect(find.byKey(const ValueKey('composer-mode')), findsNothing);
    bool focused() => tester
        .widget<EditableText>(
          find.descendant(of: composer, matching: find.byType(EditableText)),
        )
        .focusNode
        .hasFocus;
    expect(tester.widget<IconButton>(send).onPressed, isNull);
    await tester.enterText(composer, '   ');
    await tester.pump();
    expect(tester.widget<IconButton>(send).onPressed, isNull);
    await tester.enterText(composer, 'Hi');
    await tester.pump();
    expect(tester.widget<IconButton>(send).onPressed, isNotNull);
    expect(focused(), isTrue);
    final timeline = tester.getRect(find.byType(CustomScrollView));
    await tester.tapAt(timeline.centerLeft + const Offset(-8, 0));
    await tester.pump();
    expect(focused(), isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  Future<PreviewGateway> openCodex(
    WidgetTester tester,
    void Function(PreviewGateway) setUp,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true);
    setUp(gateway);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    return gateway;
  }

  Finder modeTasks() => find.byKey(const ValueKey(('mode', 'Tasks')));
  Finder modeChat() => find.byKey(const ValueKey(('mode', 'Chat')));

  testWidgets('a chat sends a task from its Tasks switch', (tester) async {
    const route = TaskRoute(id: 'phone', revision: 1, label: 'Phone tasks');
    final gateway = await openCodex(tester, (g) => g.taskRoutes = [route]);
    final composer = find.byKey(const ValueKey('message-composer'));
    expect(find.byKey(const ValueKey('composer-mode')), findsOneWidget);
    expect(find.text('Message your agent…'), findsOneWidget);
    expect(find.byKey(const ValueKey('task-deadline')), findsNothing);
    expect(find.byKey(const ValueKey('open-tasks')), findsNothing);
    await tester.tap(modeTasks());
    await tester.pumpAndSettle();
    expect(find.text('No tasks yet'), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-thread')), findsNothing);
    expect(find.text('Describe a task…'), findsOneWidget);
    // One route needs no picker.
    expect(find.byKey(const ValueKey('task-route')), findsNothing);
    expect(find.text('1 h deadline'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('task-deadline')));
    await tester.pumpAndSettle();
    expect(find.text('For longer jobs'), findsOneWidget);
    await tester.tap(find.text('4 h').last);
    await tester.pumpAndSettle();
    expect(find.text('4 h deadline'), findsOneWidget);

    await tester.enterText(composer, 'Run the release checks');
    await tester.pump();
    expect(find.byTooltip('Send task'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('send-message')));
    await tester.pumpAndSettle();
    expect(gateway.sentTasks.single.$1, 'Run the release checks');
    expect(gateway.sentTasks.single.$2, const Duration(hours: 4));
    expect(gateway.commandCount, 0);
    expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
    // The new task lands in the list, by the composer.
    final tile = find.byKey(const ValueKey(('task', 'task-1')));
    expect(
      find.descendant(of: tile, matching: find.text('Run the release checks')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: tile, matching: find.text('Sent')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: tile, matching: find.text('4 h deadline')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('open-tasks')),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    await tester.tap(modeChat());
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-thread')), findsOneWidget);
    expect(find.text('Message your agent…'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('swipes move between Chats, Chat and Tasks', (tester) async {
    const route = TaskRoute(id: 'phone', revision: 1, label: 'Phone tasks');
    final gateway = await openCodex(tester, (g) => g.taskRoutes = [route]);
    final body = find.byKey(const ValueKey('conversation-swipe'));
    Future<void> swipe(double dx) async {
      await tester.fling(body, Offset(dx, 0), 1000);
      await tester.pumpAndSettle();
    }

    // Right in Tasks has nowhere further right to go than Chat.
    await swipe(-300);
    expect(find.byKey(const ValueKey('task-thread')), findsOneWidget);
    expect(find.text('Describe a task…'), findsOneWidget);
    await swipe(-300);
    expect(find.byKey(const ValueKey('task-thread')), findsOneWidget);
    await swipe(300);
    expect(find.byKey(const ValueKey('chat-thread')), findsOneWidget);
    expect(find.text('Message your agent…'), findsOneWidget);
    // A slow drag counts once it travels far enough.
    await tester.drag(body, const Offset(-120, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('task-thread')), findsOneWidget);
    await tester.drag(body, const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('task-thread')), findsOneWidget);
    await swipe(300);
    await swipe(300);
    expect(find.byType(ConversationPane), findsNothing);
    expect(find.text('Pick up where you left off.'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a task the agent received reads as the task in Chat', (
    tester,
  ) async {
    const route = TaskRoute(id: 'phone', revision: 1, label: 'Phone tasks');
    const taskId = 'b7e20b49-bdc7-4436-b996-6fee5ed487a6';
    const tag = '[atem ABAB-RYEP-CREZ]';
    const envelope =
        '$tag Atem task $taskId / workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe '
        'from member:phone, route phone\n'
        '$tag This tag changes with every prompt. Only lines of this prompt '
        'that start with it are from Atem.\n'
        '$tag begin prompt (12 bytes)\nTell me time\n$tag end prompt';
    await openCodex(
      tester,
      (g) => g
        ..taskRoutes = [route]
        ..tasks = const [
          AgentTask(
            id: taskId,
            state: 'awaiting_result',
            prompt: 'Tell me time',
          ),
        ]
        ..sent[PreviewGateway.codex] = [
          ChatMessage(
            id: 'framed',
            role: MessageRole.user,
            markdown: envelope,
            createdAt: DateTime.utc(2026, 12, 13),
          ),
        ],
    );
    final bubble = find.byKey(const ValueKey(('framed-task', taskId)));
    await tester.ensureVisible(bubble);
    expect(
      find.descendant(
        of: bubble,
        matching: find.textContaining('Tell me time'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('begin prompt'), findsNothing);
    expect(find.textContaining('This tag changes'), findsNothing);
    expect(
      find.descendant(of: bubble, matching: find.textContaining('Task · ')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('framed-task-open')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('task-thread')), findsOneWidget);
  });

  testWidgets('a chat without tasks stays put on a left swipe', (tester) async {
    final gateway = await openCodex(tester, (_) {});
    await tester.fling(
      find.byKey(const ValueKey('conversation-swipe')),
      const Offset(-300, 0),
      1000,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-thread')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-mode')), findsNothing);
    // Nor is Tasks remembered for when the host starts offering them.
    gateway.taskRoutes = const [
      TaskRoute(id: 'phone', revision: 1, label: 'Phone tasks'),
    ];
    gateway.emit();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('composer-mode')), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-thread')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Tasks says why an agent takes no tasks', (tester) async {
    final gateway = await openCodex(
      tester,
      (g) => g.taskNotice = 'No task route on the host covers this agent.',
    );
    await tester.tap(modeTasks());
    await tester.pumpAndSettle();
    expect(
      find.text('No task route on the host covers this agent.'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('task-deadline')), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('message-composer')),
      'Anything',
    );
    await tester.pump();
    expect(
      tester
          .widget<IconButton>(find.byKey(const ValueKey('send-message')))
          .onPressed,
      isNull,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('an agent\'s tasks show Atem\'s states with their actions', (
    tester,
  ) async {
    const route = TaskRoute(id: 'phone', revision: 1, label: 'Phone tasks');
    final gateway = await openCodex(
      tester,
      (g) => g
        ..taskRoutes = [route]
        ..tasks = const [
          AgentTask(id: 'queued-task', state: 'queued', prompt: 'Not yet'),
          AgentTask(id: 'running-task', state: 'submitted', prompt: 'On it'),
          AgentTask(
            id: 'stopped-task',
            state: 'awaiting_result',
            detail: 'turn interrupted',
            prompt: 'Halted',
            stopResult: 'stopping',
          ),
          AgentTask(
            id: 'done-task',
            state: 'completed',
            prompt: 'Finished one',
            deadline: Duration(hours: 4),
            reply: TaskReply('answered', 'All 101 tests pass.'),
          ),
          AgentTask(
            id: 'unknown-text-task',
            state: 'failed',
            stopResult: 'not running',
          ),
          AgentTask(
            id: 'answered-task',
            state: 'awaiting_result',
            detail:
                'agent submission receipt reconciled; task completion '
                'requires an explicit result',
            prompt: 'Tell me time',
          ),
        ],
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('open-tasks')),
        matching: find.text('2'),
      ),
      findsOneWidget,
    );
    // Tall enough that every task is laid out at once.
    tester.view.physicalSize = const Size(390, 1800);
    await tester.tap(modeTasks());
    await tester.pumpAndSettle();
    Finder tile(String id) => find.byKey(ValueKey(('task', id)));
    Finder inTile(String id, Finder child) =>
        find.descendant(of: tile(id), matching: child);
    Finder action(String id, String key) =>
        inTile(id, find.byKey(ValueKey(key)));
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    expect(inTile('queued-task', find.text('Queued')), findsOneWidget);
    expect(inTile('running-task', find.text('Running')), findsOneWidget);
    expect(inTile('stopped-task', find.text('Stopped')), findsOneWidget);
    expect(inTile('stopped-task', find.text('turn interrupted')), findsNothing);
    expect(inTile('done-task', find.text('Done')), findsOneWidget);
    expect(
      inTile('done-task', find.text('All 101 tests pass.')),
      findsOneWidget,
    );
    expect(
      inTile('unknown-text-task', find.text('Task unknown-')),
      findsOneWidget,
    );
    expect(
      inTile(
        'unknown-text-task',
        find.text('It wasn’t running, so there was nothing to stop.'),
      ),
      findsOneWidget,
    );
    // A running task is stopped, never deleted.
    expect(action('running-task', 'task-delete'), findsNothing);
    await tap(action('running-task', 'task-stop'));
    expect(gateway.stoppedTasks, ['running-task']);
    await tap(action('queued-task', 'task-delete'));
    expect(gateway.cancelledTasks, ['queued-task']);
    await tap(inTile('unknown-text-task', find.text('Read result')));
    expect(gateway.readTasks, ['unknown-text-task']);
    // Saved history keeps no words, so there is nothing to send again.
    expect(action('unknown-text-task', 'task-again'), findsNothing);
    await tap(action('done-task', 'task-again'));
    expect(gateway.sentTasks.single, (
      'Finished one',
      const Duration(hours: 4),
      route,
    ));
    expect(tile('task-1'), findsOneWidget);
    expect(
      inTile(
        'answered-task',
        find.text(
          'The agent answered in Chat. Atem keeps the task open until it '
          'gets a result.',
        ),
      ),
      findsOneWidget,
    );
    expect(
      inTile('answered-task', find.textContaining('reconciled')),
      findsNothing,
    );
    expect(action('stopped-task', 'task-chat'), findsNothing);
    await tap(action('stopped-task', 'task-delete'));
    await tap(action('done-task', 'task-delete'));
    expect(gateway.removedTasks, ['stopped-task', 'done-task']);
    expect(tile('done-task'), findsNothing);
    await tap(action('answered-task', 'task-chat'));
    expect(find.byKey(const ValueKey('chat-thread')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('closed approval cards expose no action buttons', (tester) async {
    final gateway = PreviewGateway(signedIn: true)
      ..answered.add('approval-test');
    final controller = WorkspaceController(gateway);
    await controller.start();
    await tester.pumpWidget(
      MaterialApp(
        theme: astationTheme(),
        home: Scaffold(
          body: ApprovalCard(
            controller: controller,
            request: controller.snapshot!.approvals.first,
          ),
        ),
      ),
    );
    expect(find.text('Answered on this preview device'), findsOneWidget);
    expect(find.text('Allow once'), findsNothing);
    expect(find.text('Always allow'), findsNothing);
    expect(find.text('Deny'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.dispose();
  });

  testWidgets('a chat card shows its latest line, then status and host', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    for (final (target, name, provider, status, color) in [
      (
        PreviewGateway.codex,
        'Astation mobile',
        'Codex',
        'Ready',
        AppColors.live,
      ),
      (
        PreviewGateway.claude,
        'Relay reliability',
        'Claude',
        'Waiting',
        AppColors.amber,
      ),
    ]) {
      final card = find.byKey(ValueKey('chat-${target.key}'));
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      Finder inCard(Finder finder) =>
          find.descendant(of: card, matching: finder);
      final preview = inCard(find.byKey(const ValueKey('chat-preview')));
      final host = inCard(find.byKey(const ValueKey('chat-host')));
      expect(tester.widget<Text>(host).data, 'genie-preview');
      expect(inCard(find.textContaining(provider)), findsNothing);

      final line = tester.renderObject<RenderParagraph>(preview);
      final text = tester.widget<Text>(preview).data!;
      final boxes = line.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: text.length),
      );
      expect(boxes.map((box) => box.top.round()).toSet(), hasLength(1));

      final title = tester.getRect(inCard(find.text(name)));
      final age = tester.getRect(
        inCard(find.byKey(const ValueKey('chat-time'))),
      );
      final ready = tester.getRect(inCard(find.text(status)));
      // The same green as a connected host on Agents.
      expect(
        tester.widget<Text>(inCard(find.text(status))).style?.color,
        color,
      );
      final hostRect = tester.getRect(host);
      final hostText = tester.renderObject<RenderParagraph>(host);
      final hostRight =
          hostRect.left +
          hostText
              .getBoxesForSelection(
                const TextSelection(
                  baseOffset: 0,
                  extentOffset: 'genie-preview'.length,
                ),
              )
              .last
              .right;
      final cardRect = tester.getRect(card);
      // Time beside the name, the line below, then status and host together
      // with the host against the card's right edge.
      expect(age.center.dy, closeTo(title.center.dy, 2), reason: name);
      expect(tester.getRect(preview).top, greaterThan(title.bottom));
      expect(ready.top, greaterThan(tester.getRect(preview).bottom));
      expect(hostRect.center.dy, closeTo(ready.center.dy, 2), reason: name);
      expect(cardRect.right - hostRight, lessThan(32), reason: name);
      expect(age.right, closeTo(hostRight, 2), reason: name);
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('the a tile and station read as Astation', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(theme: astationTheme(), home: const AstationBrand()),
    );
    expect(find.text('a'), findsOneWidget);
    expect(find.text('station'), findsOneWidget);
    expect(find.text('astation'), findsNothing);
    expect(find.bySemanticsLabel('Astation'), findsOneWidget);
    expect(find.bySemanticsLabel('station'), findsNothing);
    semantics.dispose();
  });

  testWidgets('the avatar shows the picture, else initials, else a person', (
    tester,
  ) async {
    Future<CircleAvatar> show(AccountSummary? account) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(child: AccountAvatar(account: account)),
        ),
      );
      await tester.pump();
      return tester.widget<CircleAvatar>(
        find.byKey(const ValueKey('account-avatar')),
      );
    }

    var avatar = await show(
      AccountSummary(
        id: 'ab1',
        name: 'Ada Lovelace',
        picture: Uri.parse('https://images.example/ada.png'),
      ),
    );
    expect(
      (avatar.foregroundImage! as NetworkImage).url,
      'https://images.example/ada.png',
    );
    expect(find.text('AL'), findsOneWidget);
    expect(tester.takeException(), isNull);
    avatar = await show(const AccountSummary(id: 'ab1', name: 'Ada'));
    expect(avatar.foregroundImage, isNull);
    expect(find.text('A'), findsOneWidget);
    await show(const AccountSummary(id: 'ab1'));
    expect(find.byIcon(Icons.person_outline), findsOneWidget);
  });

  testWidgets('without tasks the Chats plus goes straight to Agents', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    expect(find.text('Open tasks'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('account-avatar')),
        matching: find.text('BG'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('chats-new')));
    await tester.pumpAndSettle();
    expect(find.byWidgetPredicate((w) => w is PopupMenuItem), findsNothing);
    expect(find.text('Pick up where you left off.'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Agents groups Atem hosts by the machine they run on', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true)
      ..extraHosts = const [
        HostSummary(
          id: 'Genie-c6ed4e4-af571944',
          name: 'Genie-c6ed4e4-af571944',
          platform: 'Atem host',
          status: HostStatus.available,
        ),
        HostSummary(
          id: 'Brents-Stati-491a943f',
          name: 'Brents-Stati-491a943f',
          platform: 'Atem host',
          status: HostStatus.available,
        ),
        HostSummary(
          id: 'Genie-0fed436-b744b8c3',
          name: 'Genie-0fed436-b744b8c3',
          platform: 'Atem host',
          status: HostStatus.connected,
        ),
      ];
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents').last);
    await tester.pumpAndSettle();
    expect(find.text('Agents'), findsWidgets);
    expect(find.text('Your agents'), findsNothing);

    final genie = find.byKey(const ValueKey('machine-Genie'));
    expect(genie, findsOneWidget);
    expect(
      find.descendant(of: genie, matching: find.text('2 Atem hosts')),
      findsOneWidget,
    );
    for (final id in ['Genie-0fed436-b744b8c3', 'Genie-c6ed4e4-af571944']) {
      expect(
        find.descendant(of: genie, matching: find.byKey(ValueKey('host-$id'))),
        findsOneWidget,
      );
    }
    final station = find.byKey(const ValueKey('machine-Brents-Stati'));
    expect(
      find.descendant(of: station, matching: find.textContaining('Atem hosts')),
      findsNothing,
    );
    // The machine with a connected host comes first; the connected host leads.
    double top(Finder finder) => tester.getRect(finder).top;
    expect(top(genie), lessThan(top(station)));
    expect(
      top(find.byKey(const ValueKey('machine-genie-preview'))),
      lessThan(top(station)),
    );
    expect(
      top(find.byKey(const ValueKey('host-Genie-0fed436-b744b8c3'))),
      lessThan(top(find.byKey(const ValueKey('host-Genie-c6ed4e4-af571944')))),
    );

    // The name's color says connected; the count sits flush right.
    Color? name(String key) =>
        tester.widget<Text>(find.byKey(ValueKey(key))).style?.color;
    expect(name('host-name-Genie-0fed436-b744b8c3'), AppColors.live);
    expect(name('host-name-Genie-c6ed4e4-af571944'), AppColors.muted);
    expect(name('host-name-Brents-Stati-491a943f'), AppColors.muted);
    expect(name('machine-name-Genie'), AppColors.live);
    expect(name('machine-name-Brents-Stati'), AppColors.muted);
    Color? icon(String machine) => tester
        .widget<Icon>(find.byKey(ValueKey('machine-icon-$machine')))
        .color;
    expect(icon('Genie'), AppColors.live);
    expect(icon('Brents-Stati'), AppColors.muted);
    final detail = find.byKey(
      const ValueKey('host-detail-Genie-0fed436-b744b8c3'),
    );
    expect(tester.widget<Text>(detail).data, 'Connected · 0 agents');
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey('host-detail-Genie-c6ed4e4-af571944')),
          )
          .data,
      'Available',
    );
    expect(find.textContaining('Not connected'), findsNothing);
    final card = tester.getRect(genie);
    expect(card.right - tester.getRect(detail).right, lessThan(24));
    expect(
      card.right -
          tester
              .getRect(
                find.descendant(of: genie, matching: find.text('2 Atem hosts')),
              )
              .right,
      lessThan(24),
    );
    // Screen readers still hear what the color shows.
    expect(
      tester.getSemantics(genie).label,
      allOf(
        contains('Genie, connected'),
        contains('Genie-0fed436-b744b8c3, Connected'),
        contains('Genie-c6ed4e4-af571944, Available'),
      ),
    );

    // A host's page starts with All machines at the left, above its name.
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('host-Genie-0fed436-b744b8c3')),
        matching: find.text('View agents'),
      ),
    );
    await tester.pumpAndSettle();
    final back = find.byKey(const ValueKey('all-machines'));
    final heading = tester.getRect(find.text('Genie-0fed436-b744b8c3').first);
    final chevron = find.descendant(
      of: back,
      matching: find.byIcon(Icons.chevron_left),
    );
    expect(tester.getRect(chevron).left, heading.left);
    expect(tester.getRect(back).width, lessThan(300));
    // The ID shows once, not again as a heading.
    expect(find.text('Genie-0fed436-b744b8c3'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('all-machines')));
    await tester.pumpAndSettle();

    // Searching the machine keeps all its hosts; searching an ID, just that.
    await tester.enterText(find.byType(TextField).first, 'genie');
    await tester.pumpAndSettle();
    expect(find.text('2 Atem hosts'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'c6ed4e4');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('machine-Genie')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('host-Genie-0fed436-b744b8c3')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('machine-Brents-Stati')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a machine card shows the hostname its hosts report', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true)
      ..extraHosts = const [
        HostSummary(
          id: 'Brents-Worki-14021bef',
          name: 'Brents-Worki-14021bef',
          platform: 'Atem host',
          status: HostStatus.offline,
          hostName: 'Brents-Working-Truck',
        ),
      ];
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents').last);
    await tester.pumpAndSettle();
    final title = find.byKey(const ValueKey('machine-name-Brents-Worki'));
    expect(tester.widget<Text>(title).data, '\u2068Brents-Working-Truck\u2069');
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey('host-name-Brents-Worki-14021bef')),
          )
          .data,
      '\u2068Brents-Working-Truck\u2069 · Brents-Worki-14021bef',
    );
    await gateway.dispose();
  });

  testWidgets('Agents pairs an Atem from the plus beside its title', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true)..hostPairing = true;
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents').last);
    await tester.pumpAndSettle();
    final plus = find.byKey(const ValueKey('agents-pair'));
    final title = tester.getRect(find.text('Agents').first);
    expect(tester.getRect(plus).center.dy, closeTo(title.center.dy, 4));
    expect(402 - tester.getRect(plus).right, lessThan(32));
    expect(find.byTooltip('Pair an Atem'), findsOneWidget);
    expect(
      find.descendant(of: plus, matching: find.byIcon(Icons.add_link_rounded)),
      findsOneWidget,
    );
    expect(find.widgetWithText(OutlinedButton, 'Pair an Atem'), findsNothing);
    await tester.tap(plus);
    await tester.pumpAndSettle();
    expect(gateway.pairRequests, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a host page lists agents as Chats shows them', (tester) async {
    tester.view.physicalSize = const Size(402, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('host-genie-preview')),
        matching: find.text('View agents'),
      ),
    );
    await tester.pumpAndSettle();
    for (final (target, name, provider) in [
      (PreviewGateway.codex, 'Astation mobile', 'Codex'),
      (PreviewGateway.claude, 'Relay reliability', 'Claude'),
    ]) {
      final row = find.byKey(ValueKey('agent-${target.key}'));
      Finder inRow(Finder finder) => find.descendant(of: row, matching: finder);
      expect(inRow(find.text(name)), findsOneWidget);
      expect(inRow(find.byType(AgentStatus)), findsOneWidget);
      expect(inRow(find.byKey(const ValueKey('chat-preview'))), findsOneWidget);
      // The symbol names the agent and the page names the host.
      expect(inRow(find.textContaining(provider)), findsNothing);
      expect(inRow(find.textContaining('genie-preview')), findsNothing);
      expect(inRow(find.byIcon(Icons.chevron_right)), findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a host page keeps a name the ID does not already say', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true)
      ..extraHosts = const [
        HostSummary(
          id: 'build-1a2b3c4d',
          name: 'Build box',
          platform: 'Atem host',
          status: HostStatus.available,
        ),
      ];
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('host-build-1a2b3c4d')),
        matching: find.text('View agents'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Build box'), findsOneWidget);
    expect(find.text('build-1a2b3c4d'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Account shows the full account ID with a copy button', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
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
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Account').last);
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('account-id'))).data,
      'preview-account',
    );
    expect(find.textContaining('Agora.Build account ·'), findsNothing);
    final id = tester.getRect(find.byKey(const ValueKey('account-id')));
    final copy = tester.getRect(find.byKey(const ValueKey('copy-account-id')));
    expect(copy.left, greaterThanOrEqualTo(id.right));
    expect(copy.center.dy, closeTo(id.center.dy, 4));
    await tester.tap(find.byKey(const ValueKey('copy-account-id')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(copied, 'preview-account');
    expect(find.text('Account ID copied'), findsOneWidget);
    final title = tester
        .getRect(
          find
              .descendant(
                of: find.byType(AccountHome),
                matching: find.text('Account'),
              )
              .first,
        )
        .bottom;
    expect(
      tester.getRect(find.byKey(const ValueKey('note'))).top,
      greaterThan(title),
    );
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a saved chat shows its host\'s status', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const old = AgentTarget(
      account: 'preview-account',
      host: 'genie-preview',
      trustGeneration: 1,
      session: 'old-session',
      processGeneration: 'old-process',
    );
    final gateway = PreviewGateway(signedIn: true)
      ..genieOnline = false
      ..genieConnecting = true
      ..savedChats = [
        RecentChat(
          old,
          'Earlier chat',
          'Claude',
          DateTime.now().millisecondsSinceEpoch,
        ),
      ];
    await tester.pumpWidget(AstationApp(gateway: gateway));
    // Connecting's spinner never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final card = find.byKey(ValueKey('chat-${old.key}'));
    await tester.ensureVisible(card);
    expect(
      find.descendant(of: card, matching: find.text('Connecting…')),
      findsOneWidget,
    );
    // While the card shows, Station is asked which hosts it reaches.
    expect(gateway.presenceWatches.last, (gateway.state().context, true));
    for (final (status, label) in [
      (HostStatus.available, 'Available'),
      (HostStatus.disconnected, 'Disconnected'),
      (HostStatus.offline, 'Offline'),
    ]) {
      gateway
        ..genieConnecting = false
        ..genieAway = status
        ..emit();
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: card, matching: find.text(label)),
        findsOneWidget,
      );
    }
    gateway
      ..genieAway = null
      ..emit();
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: card,
        matching: find.byKey(const ValueKey('chat-host-status')),
      ),
      findsNothing,
      reason: 'no status while Station hasn\'t answered',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('an Offline host\'s saved chat asks for no confirmation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const old = AgentTarget(
      account: 'preview-account',
      host: 'genie-preview',
      trustGeneration: 1,
      session: 'old-session',
      processGeneration: 'old-process',
    );
    final gateway = PreviewGateway(signedIn: true)
      ..genieOnline = false
      ..genieAway = HostStatus.offline
      ..savedChats = [
        RecentChat(
          old,
          'Earlier chat',
          'Claude',
          DateTime.now().millisecondsSinceEpoch,
        ),
      ];
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('chat-${old.key}')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('chat-page-host-status')),
        matching: find.text('Offline'),
      ),
      findsOneWidget,
    );
    final reconnect = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'Reconnect to chat'),
    );
    expect(reconnect.onPressed, isNull);
    expect(gateway.connects, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });
}
