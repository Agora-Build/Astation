import 'dart:ui'
    show
        DisplayFeature,
        DisplayFeatureState,
        DisplayFeatureType,
        GestureSettings;

import 'package:astation_mobile/src/adaptive.dart';
import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/message_status.dart';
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
    expect(find.text('Switch chat'), findsOneWidget);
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
    expect(send, findsNothing);
    await tester.enterText(composer, '   ');
    await tester.pump();
    expect(send, findsNothing);
    await tester.enterText(composer, 'Hi');
    await tester.pump();
    expect(tester.widget<IconButton>(send).onPressed, isNotNull);
    expect(focused(), isTrue);
    final timeline = tester.getRect(find.bySubtype<CustomScrollView>());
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
    final gateway = await openCodex(tester, (g) => g.canSendTask = true);
    final composer = find.byKey(const ValueKey('message-composer'));
    expect(find.byKey(const ValueKey('composer-mode')), findsOneWidget);
    expect(find.text('Message your agent…'), findsOneWidget);
    expect(find.byKey(const ValueKey('task-deadline')), findsNothing);
    expect(find.byKey(const ValueKey('open-tasks')), findsNothing);
    await tester.tap(modeTasks());
    await tester.pumpAndSettle();
    expect(find.text('No tasks yet'), findsOneWidget);
    expect(find.byKey(const ValueKey(ChatTab.chat)), findsNothing);
    expect(find.text('Describe a task…'), findsOneWidget);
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
      find.descendant(
        of: tile,
        matching: find.textContaining('from this phone'),
      ),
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
    expect(find.byKey(const ValueKey(ChatTab.chat)), findsOneWidget);
    expect(find.text('Message your agent…'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a chat and the tab bar colour the bottom edge of an iPhone', (
    tester,
  ) async {
    tester.view.padding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.resetPadding);
    final gateway = await openCodex(tester, (_) {});
    final bottom = tester.view.physicalSize.height;
    expect(tester.getRect(find.byType(ConversationPane)).bottom, bottom);
    expect(
      tester.getRect(find.byKey(const ValueKey('discussion'))).bottom,
      lessThanOrEqualTo(bottom - 34),
    );
    await tester.tap(find.byTooltip('Back to chats'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(NavigationBar)).bottom, bottom);
    expect(
      tester.getRect(find.text('Account')).bottom,
      lessThanOrEqualTo(bottom - 34),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('swipes move between Chats, Chat and Tasks', (tester) async {
    // A phone's own distance for a drag. Text to select waits for 18.
    tester.view.gestureSettings = GestureSettings(physicalTouchSlop: 8);
    addTearDown(tester.view.resetGestureSettings);
    final gateway = await openCodex(tester, (g) => g.canSendTask = true);
    final body = find.byKey(const ValueKey('conversation-swipe'));
    Future<void> swipe(double dx) async {
      await tester.fling(body, Offset(dx, 0), 1000);
      await tester.pumpAndSettle();
    }

    // Right in Tasks has nowhere further right to go than Chat.
    await swipe(-300);
    expect(find.byKey(const ValueKey(ChatTab.tasks)), findsOneWidget);
    expect(find.text('Describe a task…'), findsOneWidget);
    await swipe(-300);
    expect(find.byKey(const ValueKey(ChatTab.tasks)), findsOneWidget);
    await swipe(300);
    expect(find.byKey(const ValueKey(ChatTab.chat)), findsOneWidget);
    expect(find.text('Message your agent…'), findsOneWidget);
    // A slow drag counts once it travels far enough.
    await tester.timedDrag(
      body,
      const Offset(-120, 0),
      const Duration(milliseconds: 600),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(ChatTab.tasks)), findsOneWidget);
    await tester.timedDrag(
      body,
      const Offset(40, 0),
      const Duration(milliseconds: 600),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(ChatTab.tasks)), findsOneWidget);
    await swipe(300);
    await swipe(300);
    expect(find.byType(ConversationPane), findsNothing);
    expect(find.text('Pick up where you left off.'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('older messages load as the reader nears them, in place', (
    tester,
  ) async {
    List<ChatMessage> page(int from) => [
      for (var index = from; index < from + 20; index++)
        ChatMessage(
          id: 'old-$index',
          role: MessageRole.user,
          markdown: 'Older message $index',
          createdAt: DateTime.utc(2026, 12, 13),
        ),
    ];
    final gateway = await openCodex(
      tester,
      (g) => g
        ..older = page(40)
        ..earlier = EarlierMessages.available,
    );
    final chat = find.byKey(const ValueKey(ChatTab.chat));
    final spinner = find.bySemanticsLabel('Loading older messages');
    expect(find.textContaining('Astation project'), findsOneWidget);
    expect(gateway.earlierAsks, 0, reason: 'the chat opens at its latest');

    Future<void> up(bool Function() until) async {
      for (var i = 0; i < 40 && !until(); i++) {
        await tester.timedDrag(
          chat,
          const Offset(0, 200),
          const Duration(milliseconds: 100),
        );
        await tester.pump(const Duration(milliseconds: 400));
      }
    }

    await up(() => gateway.earlierAsks > 0);
    await up(() => spinner.evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    expect(gateway.earlierAsks, 1);
    expect(spinner, findsOneWidget);
    expect(find.text('Load earlier messages'), findsNothing);

    final place = tester.getTopLeft(find.text('Older message 40'));
    gateway
      ..older = [...page(20), ...gateway.older]
      ..earlier = EarlierMessages.available
      ..emit();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getTopLeft(find.text('Older message 40')), place);
    expect(gateway.earlierAsks, 1, reason: 'the next page waits its turn');

    await up(() => gateway.earlierAsks > 1);
    expect(gateway.earlierAsks, 2);
    gateway
      ..earlier = EarlierMessages.failed
      ..emit();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await up(() => find.text('Retry').hitTestable().evaluate().isNotEmpty);
    expect(gateway.earlierAsks, 2, reason: 'a failed page waits for Retry');
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(gateway.earlierAsks, 3);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a task the agent received reads as the task in Chat', (
    tester,
  ) async {
    const taskId = 'b7e20b49-bdc7-4436-b996-6fee5ed487a6';
    const tag = '[atem ABAB-RYEP-CREZ]';
    const envelope =
        '$tag Atem task $taskId / workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe '
        'from member:phone\n'
        '$tag This tag changes with every prompt. Only lines of this prompt '
        'that start with it are from Atem.\n'
        '$tag begin prompt (12 bytes)\nTell me time\n$tag end prompt';
    final gateway = await openCodex(
      tester,
      (g) => g
        ..canSendTask = true
        ..tasks = [PreviewGateway.task(taskId, MessageStatus.completed)]
        ..sent[PreviewGateway.codex] = [
          ChatMessage(
            id: 'framed',
            role: MessageRole.user,
            markdown: envelope,
            createdAt: DateTime.utc(2026, 12, 13),
          ),
        ],
    );
    final bubble = find.byKey(const ValueKey(('framed-prompt', taskId)));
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
      find.descendant(of: bubble, matching: find.text('Task · Completed')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('framed-task-open')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(ChatTab.tasks)), findsOneWidget);
    // The list has no words, so they are the chat's.
    final tile = find.byKey(const ValueKey(('task', taskId)));
    expect(
      find.descendant(of: tile, matching: find.text('Tell me time')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('task-again')));
    await tester.pumpAndSettle();
    expect(gateway.sentTasks.single.$1, 'Tell me time');
  });

  testWidgets('a chat without tasks stays put on a left swipe', (tester) async {
    final gateway = await openCodex(tester, (_) {});
    await tester.fling(
      find.byKey(const ValueKey('conversation-swipe')),
      const Offset(-300, 0),
      1000,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(ChatTab.chat)), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-mode')), findsNothing);
    // Nor is Tasks remembered for when the host starts offering them.
    gateway.canSendTask = true;
    gateway.emit();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('composer-mode')), findsOneWidget);
    expect(find.byKey(const ValueKey(ChatTab.chat)), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Tasks says why an agent takes no tasks', (tester) async {
    final gateway = await openCodex(
      tester,
      (g) => g.taskNotice = 'Tasks need control access on this phone.',
    );
    await tester.tap(modeTasks());
    await tester.pumpAndSettle();
    expect(
      find.text('Tasks need control access on this phone.'),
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

  testWidgets('an agent’s tasks show their status with what applies', (
    tester,
  ) async {
    const decision = 'aaaaaaaa-0000-4000-8000-000000000001';
    const failed = 'bbbbbbbb-0000-4000-8000-000000000002';
    const unknown = 'cccccccc-0000-4000-8000-000000000003';
    final gateway = await openCodex(
      tester,
      (g) => g
        ..canSendTask = true
        ..tasks = [
          PreviewGateway.task(
            'waiting',
            MessageStatus.delivered,
            reason: 'agent working',
            prompt: 'Not yet',
            mine: true,
          ),
          PreviewGateway.task(
            'working',
            MessageStatus.working,
            from: 'host:studio-preview',
            prompt: 'On it',
          ),
          PreviewGateway.task(
            'asking',
            MessageStatus.paused,
            reason: 'waiting for approval',
            prompt: 'May I',
          ),
          PreviewGateway.task(
            decision,
            MessageStatus.paused,
            reason: 'needs a decision',
          ),
          PreviewGateway.task(
            failed,
            MessageStatus.paused,
            reason: 'failed',
            prompt: 'Broke',
          ),
          PreviewGateway.task(
            'done',
            MessageStatus.completed,
            prompt: 'Finished one',
            mine: true,
          ),
          PreviewGateway.task(
            unknown,
            MessageStatus.cancelled,
            reason: 'expired',
          ),
        ],
    );
    // Five aren't Completed or Cancelled.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('open-tasks')),
        matching: find.text('5'),
      ),
      findsOneWidget,
    );
    // Tall enough that every task is laid out at once.
    tester.view.physicalSize = const Size(390, 1800);
    await tester.tap(modeTasks());
    await tester.pumpAndSettle();
    Finder tile(String id) => find.byKey(ValueKey(('task', id)));
    Finder inTile(String id, String text) =>
        find.descendant(of: tile(id), matching: find.text(text));
    List<String> buttons(String id) => [
      for (final button in tester.widgetList<TextButton>(
        find.descendant(of: tile(id), matching: find.bySubtype<TextButton>()),
      ))
        tester
            .widget<Text>(
              find.descendant(
                of: find.byWidget(button),
                matching: find.byType(Text),
              ),
            )
            .data!,
    ];
    Future<void> tap(String id, String text) async {
      await tester.tap(inTile(id, text));
      await tester.pumpAndSettle();
    }

    for (final (id, status, reason) in [
      ('waiting', 'Delivered', 'agent working'),
      ('working', 'Working', null),
      ('asking', 'Paused', 'waiting for approval'),
      (decision, 'Paused', 'needs a decision'),
      (failed, 'Paused', 'failed'),
      ('done', 'Completed', null),
      (unknown, 'Cancelled', 'expired'),
    ]) {
      expect(inTile(id, status), findsOneWidget, reason: id);
      if (reason != null) expect(inTile(id, reason), findsOneWidget);
    }
    Finder from(String id, String who) => find.descendant(
      of: tile(id),
      matching: find.textContaining('from $who · '),
    );
    expect(from('waiting', 'this phone'), findsOneWidget);
    expect(from('working', 'Studio'), findsOneWidget);
    expect(from('asking', 'Astation'), findsOneWidget);
    expect(inTile(decision, 'Task aaaaaaaa'), findsOneWidget);

    expect(buttons('waiting'), ['Stop']);
    expect(buttons('working'), ['Stop']);
    // Its turn goes on by itself once the approval is answered.
    expect(buttons('asking'), ['Stop']);
    expect(buttons(decision), ['Resume', 'Mark done', 'Cancel']);
    expect(buttons(failed), ['Try again', 'Cancel']);
    expect(buttons('done'), ['Send again', 'Delete']);
    // There are no words to send again.
    expect(buttons(unknown), ['Delete']);

    await tap('working', 'Stop');
    await tap(decision, 'Mark done');
    await tap(failed, 'Try again');
    const host = 'genie-preview';
    expect(gateway.workRequests, [
      (host, 'working', WorkRequest.cancel),
      (host, decision, WorkRequest.done),
      (host, failed, WorkRequest.resume),
    ]);
    await tap('done', 'Send again');
    expect(gateway.sentTasks.single, (
      'Finished one',
      const Duration(hours: 1),
    ));
    await tap('done', 'Delete');
    await tap(unknown, 'Delete');
    expect(gateway.removedTasks, ['done', unknown]);
    expect(tile('done'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a decision that didn’t go through says why, and the row stays', (
    tester,
  ) async {
    const problem = 'The host didn’t answer. Try again.';
    final gateway = await openCodex(
      tester,
      (g) => g
        ..canSendTask = true
        ..tasks = [
          PreviewGateway.task(
            'working',
            MessageStatus.working,
            prompt: 'On it',
          ),
        ]
        ..workFailure = problem
        ..taskFailure = problem,
    );
    await tester.tap(modeTasks());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stop'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(problem), findsOneWidget);
    expect(gateway.workRequests, isEmpty);
    expect(find.byKey(const ValueKey(('task', 'working'))), findsOneWidget);
    expect(find.text('Working'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));

    // A task the host refused isn't listed, and its words stay in the draft.
    final composer = find.byKey(const ValueKey('message-composer'));
    await tester.enterText(composer, 'Run the release checks');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('send-message')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(problem), findsOneWidget);
    expect(gateway.tasks, hasLength(1));
    expect(
      tester.widget<TextField>(composer).controller!.text,
      'Run the release checks',
    );
    await tester.pumpAndSettle(const Duration(seconds: 5));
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
      expect(tester.widget<Text>(host).data, 'Genie');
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
    expect(find.text('New Session'), findsOneWidget);
    expect(find.text('Join Session…'), findsOneWidget);
    await tester.tap(find.text('New Agent'));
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

    // A host's page starts with Agents at the left, above its name.
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('host-Genie-0fed436-b744b8c3')),
        matching: find.text('View agents'),
      ),
    );
    await tester.pumpAndSettle();
    final back = find.byKey(const ValueKey('host-back'));
    final heading = tester.getRect(find.text('Genie-0fed436-b744b8c3').first);
    final chevron = find.descendant(
      of: back,
      matching: find.byIcon(Icons.chevron_left),
    );
    expect(tester.getRect(chevron).left, heading.left);
    expect(tester.getRect(back).width, lessThan(300));
    // The ID shows once, not again as a heading.
    expect(find.text('Genie-0fed436-b744b8c3'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('host-back')));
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
    // Once: its ID is on its own page.
    expect(
      find.byKey(const ValueKey('host-name-Brents-Worki-14021bef')),
      findsNothing,
    );
    // Its own page is headed by the name too, over the ID.
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('host-Brents-Worki-14021bef')),
        matching: find.text('View agents'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('\u2068Brents-Working-Truck\u2069'), findsOneWidget);
    expect(find.text('Brents-Worki-14021bef'), findsOneWidget);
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
    expect(find.byTooltip('Pair host'), findsOneWidget);
    expect(
      find.descendant(of: plus, matching: find.byIcon(Icons.add_link_rounded)),
      findsOneWidget,
    );
    expect(find.widgetWithText(OutlinedButton, 'Pair host'), findsNothing);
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

  testWidgets('the chat shows how busy its host is', (tester) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gateway = PreviewGateway(signedIn: true)
      ..load = const HostLoad(
        cpu: 12,
        memory: 43,
        disks: {'codex-preview': 94, 'claude-preview': 94},
      );
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    final numbers = find.text('C12M43D94', findRichText: true);
    expect(numbers, findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('CPU 12 %, Memory 43 %, Disk 94 %')),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('Chat details'));
    await tester.pumpAndSettle();
    expect(
      find.text('CPU 12 % · Memory 43 % · Disk 94 %', findRichText: true),
      findsOneWidget,
    );
    await tester.tapAt(const Offset(160, 20));
    await tester.pumpAndSettle();

    gateway.drop();
    await tester.pumpAndSettle();
    expect(numbers, findsNothing, reason: 'they would be old');
  });

  testWidgets('an open chat stays while its host is away', (tester) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gateway = PreviewGateway(signedIn: true)
      ..earlier = EarlierMessages.failed;
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    final box = find.byKey(const ValueKey('message-composer'));
    final away = find.byKey(const ValueKey('chat-host-away'));
    final button = find.widgetWithText(OutlinedButton, 'Reconnect to chat');
    final words = find.textContaining('How does the mobile foundation look?');
    final older = find.textContaining('load older messages');
    Finder status(String label) =>
        find.descendant(of: away, matching: find.text(label));
    int hides() => tester.testTextInput.log
        .where((call) => call.method == 'TextInput.hide')
        .length;
    await tester.enterText(box, 'Half a mess');
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    final before = hides();
    expect(older, findsOneWidget);

    gateway.drop();
    await tester.pumpAndSettle();
    expect(find.text('Astation mobile'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('chat-header-host'))).data,
      'Genie',
    );
    expect(words, findsOneWidget);
    expect(older, findsNothing);
    expect(box, findsNothing);
    expect(status('Offline'), findsOneWidget);
    expect(button, findsNothing, reason: 'a tap would do nothing');
    expect(find.textContaining('Reconnecting.'), findsNothing);
    // It is hidden once more than Flutter does by itself, and again when iOS
    // may have put it back.
    expect(tester.testTextInput.isVisible, isFalse);
    expect(hides(), before + 2);
    tester.binding
      ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
      ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(hides(), before + 3);

    gateway.connectFailure = const GatewayFailure('host_changed', 'No.');
    gateway.drop(HostStatus.disconnected);
    await tester.pumpAndSettle();
    expect(status('Disconnected'), findsOneWidget);
    expect(gateway.connects, ['genie-preview']);
    gateway.connectFailure = null;
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(gateway.connects, ['genie-preview', 'genie-preview']);
    gateway
      ..genieConnecting = true
      ..emit();
    await tester.pump(const Duration(milliseconds: 300));
    expect(status('Connecting to host…'), findsOneWidget);
    expect(button, findsNothing);
    expect(words, findsOneWidget);

    // The host is there again, the chat is still on its way.
    gateway
      ..openChats = {}
      ..back();
    await tester.pumpAndSettle();
    expect(away, findsNothing);
    expect(words, findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.widget<TextField>(box).controller!.text, 'Half a mess');
    gateway
      ..openChats = null
      ..emit();
    await tester.pumpAndSettle();
    expect(words, findsOneWidget);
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

  testWidgets('opening a chat takes down the last failure\'s banner', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 62);
    addTearDown(tester.view.reset);
    const message = 'Reconnect to the host to open this chat.';
    final gateway = PreviewGateway(signedIn: true)
      ..watchFailure = const GatewayFailure('context_changed', message);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    final controller = tester
        .widget<WorkspaceMaster>(find.byType(WorkspaceMaster))
        .controller;
    final target = controller.snapshot!.agents
        .firstWhere((agent) => agent.canOpenChat)
        .target;
    await controller.selectConversation(target);
    await tester.pumpAndSettle();
    expect(controller.selected, isNull);
    final banner = find.byType(MaterialBanner);
    expect(
      find.descendant(of: banner, matching: find.text(message)),
      findsOneWidget,
    );
    expect(
      tester.getRect(find.byType(AdaptiveWorkspace)).top,
      tester.getRect(banner).bottom,
      reason: 'no second gap for the status bar under the banner',
    );
    gateway.watchFailure = null;
    await controller.selectConversation(target);
    await tester.pumpAndSettle();
    expect(controller.selected, target);
    expect(banner, findsNothing);
    expect(tester.getRect(find.byType(AdaptiveWorkspace)).top, 62);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });
}
