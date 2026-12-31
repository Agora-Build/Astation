import 'dart:async';

import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/message_status.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'support/talk.dart';

void main() {
  final clock = DateTime.utc(2026, 11, 3, 12);
  late PreviewGateway gateway;
  late WorkspaceController controller;
  setUp(() async {
    gateway = PreviewGateway(signedIn: true, clock: clock);
    controller = WorkspaceController(gateway, now: () => clock);
    await controller.start();
  });
  tearDown(() async {
    controller.dispose();
    await gateway.dispose();
  });

  test(
    'opening conversations keeps activity order and separate drafts',
    () async {
      final order = controller.recentAgents.map((item) => item.target).toList();
      controller.saveDraft(PreviewGateway.codex, 'Codex draft');
      controller.saveDraft(PreviewGateway.claude, 'Claude draft');
      await controller.selectConversation(PreviewGateway.claude);
      await controller.selectConversation(PreviewGateway.codex);
      expect(controller.recentAgents.map((item) => item.target), order);
      expect(controller.draft(PreviewGateway.claude), 'Claude draft');
      expect(controller.draft(PreviewGateway.codex), 'Codex draft');
    },
  );

  test('send clears only the admitted target draft', () async {
    controller.saveDraft(PreviewGateway.codex, 'Please review');
    controller.saveDraft(PreviewGateway.claude, 'Keep me');
    expect(await controller.send(PreviewGateway.codex), isTrue);
    expect(controller.draft(PreviewGateway.codex), isEmpty);
    expect(controller.draft(PreviewGateway.claude), 'Keep me');
    expect(gateway.commandCount, 1);
  });

  test('a message the host refuses comes back to the box', () async {
    gateway.holds = SendingState.failed;
    controller.saveDraft(PreviewGateway.codex, 'Please review');
    expect(await controller.send(PreviewGateway.codex), isTrue);
    expect(controller.draft(PreviewGateway.codex), isEmpty);
    controller.saveDraft(PreviewGateway.codex, 'And the tests');
    await controller.selectConversation(PreviewGateway.codex);
    final waiting = controller
        .conversation(PreviewGateway.codex)!
        .sending
        .single;
    expect(waiting.text, 'Please review');
    await controller.cancelFiles(PreviewGateway.codex, waiting);
    expect(
      controller.draft(PreviewGateway.codex),
      'Please review\nAnd the tests',
    );
  });

  test('a message that can’t go stays in the box', () async {
    gateway.sendBarrier = Completer<void>();
    controller.saveDraft(PreviewGateway.codex, 'Run once');
    final sent = controller.send(PreviewGateway.codex);
    gateway.sendBarrier!.completeError(
      const GatewayFailure('request_unavailable', 'Check the connection.'),
    );
    expect(await sent, isFalse);
    expect(controller.draft(PreviewGateway.codex), 'Run once');
    expect(controller.error, 'Check the connection.');
  });

  test('double tap cannot submit a prompt twice', () async {
    gateway.sendBarrier = Completer<void>();
    controller.saveDraft(PreviewGateway.codex, 'Run once');
    final first = controller.send(PreviewGateway.codex);
    expect(await controller.send(PreviewGateway.codex), isFalse);
    expect(gateway.commandCount, 1);
    gateway.sendBarrier!.complete();
    await first;
    expect(controller.draft(PreviewGateway.codex), isEmpty);
  });

  test('sign out fences an in-flight command immediately', () async {
    gateway.sendBarrier = Completer<void>();
    controller.saveDraft(PreviewGateway.codex, 'Run once');
    final pending = controller.send(PreviewGateway.codex);
    await controller.signOut();
    expect(controller.snapshot?.account, isNull);
    expect(controller.busy, isFalse);
    expect(controller.draft(PreviewGateway.codex), isEmpty);
    gateway.sendBarrier!.complete();
    expect(await pending, isFalse);
    expect(controller.snapshot?.account, isNull);
    expect(controller.error, isNull);
  });

  test('server change signs out and clears selection and drafts', () async {
    controller.saveDraft(PreviewGateway.codex, 'Sensitive draft');
    await controller.selectConversation(PreviewGateway.codex);
    await controller.selectEnvironment(ServerEnvironment.production);
    expect(controller.snapshot?.environment, ServerEnvironment.production);
    expect(controller.snapshot?.account, isNull);
    expect(controller.selected, isNull);
    expect(controller.draft(PreviewGateway.codex), isEmpty);
  });

  test('login alone cannot operate, view permission cannot mutate', () async {
    final review = controller.workspaceBrowseScope(PreviewGateway.codex.host)!;
    final catalog = await controller.listWorkspaces(review);
    for (final access in [
      DeviceAccess.notEnrolled,
      DeviceAccess.view,
      DeviceAccess.revoked,
    ]) {
      gateway.access = access;
      gateway.emit();
      await Future<void>.delayed(Duration.zero);
      controller.saveDraft(PreviewGateway.codex, 'Must not send');
      expect(await controller.send(PreviewGateway.codex), isFalse);
      expect(
        await controller.launch(
          controller.snapshot!.profiles.first,
          catalog.workspaces.first,
          review,
        ),
        isNull,
      );
      expect(
        await controller.answer(
          controller.snapshot!.approvals.first,
          'allowOnce',
        ),
        isNull,
      );
    }
    expect(gateway.commandCount, 0);
  });

  test(
    'backgrounding fences mutations and returning refreshes state',
    () async {
      await controller.setForeground(false);
      controller.saveDraft(PreviewGateway.codex, 'Wait');
      expect(await controller.send(PreviewGateway.codex), isFalse);
      expect(gateway.commandCount, 0);
      await controller.setForeground(true);
      expect(controller.canOperate(PreviewGateway.codex), isTrue);
      expect(controller.draft(PreviewGateway.codex), 'Wait');
    },
  );

  test('the host open when the app left reconnects on return', () async {
    await controller.selectHost(controller.host('genie-preview')!);
    expect(gateway.connects, ['genie-preview']);
    await controller.setForeground(false);
    gateway.genieOnline = false;
    gateway.emit();
    await Future<void>.delayed(Duration.zero);
    await controller.setForeground(true);
    expect(gateway.connects, ['genie-preview', 'genie-preview']);

    // A host still connected is left as it is.
    gateway.genieOnline = true;
    gateway.emit();
    await Future<void>.delayed(Duration.zero);
    await controller.setForeground(false);
    await controller.setForeground(true);
    expect(gateway.connects, ['genie-preview', 'genie-preview']);
  });

  test(
    'approval answers use host-offered exact rules without taking a lease',
    () async {
      final request = controller.snapshot!.approvals.first;
      const wrong = ApprovalRule(
        id: 'rule-test',
        label: 'Allow everything',
        scope: 'account',
      );
      expect(
        await controller.answer(request, 'allowAlways', rule: wrong),
        isNull,
      );
      expect(gateway.commandCount, 0);
      expect(
        (await controller.answer(
          request,
          'allowAlways',
          rule: request.rules.first,
        ))?.status,
        'completed',
      );
      expect(gateway.lastRule, 'rule-test');
      expect(gateway.lastDecision, 'allowAlways');
      await Future<void>.delayed(Duration.zero);
      expect(await controller.answer(request, 'allowOnce'), isNull);
      expect(gateway.commandCount, 1);
      await controller.revokeRule(controller.snapshot!.rules.single);
      expect(gateway.rules, isEmpty);
    },
  );

  test('expiry refuses an otherwise pending approval', () async {
    final request = controller.snapshot!.approvals.first;
    final expired = ApprovalRequest(
      id: request.id,
      target: request.target,
      summary: request.summary,
      command: request.command,
      expiresAt: clock,
      reviewId: request.reviewId,
      canAnswer: true,
      state: ApprovalState.pending,
      rules: request.rules,
    );
    expect(await controller.answer(expired, 'allowOnce'), isNull);
    expect(gateway.commandCount, 0);
  });

  test('only approved host profiles can launch', () async {
    const arbitrary = LaunchProfile(
      host: 'genie-preview',
      id: 'arbitrary-command',
      name: 'Shell',
      provider: 'shell',
      revision: 1,
    );
    final review = controller.workspaceBrowseScope(PreviewGateway.codex.host)!;
    final workspace = (await controller.listWorkspaces(review))
        .workspaces
        .first;
    expect(await controller.launch(arbitrary, workspace, review), isNull);
    expect(gateway.commandCount, 0);
    final receipt = await controller.launch(
      controller.snapshot!.profiles.first,
      workspace,
      review,
    );
    expect(receipt?.status, 'started');
    await Future<void>.delayed(Duration.zero);
    expect(controller.agent(receipt?.target)?.name, workspace.path);
    expect(gateway.commandCount, 1);
  });

  test('unsafe links never reach the native browser', () async {
    for (final uri in [
      'javascript:alert(1)',
      'file:///etc/passwd',
      'https://user:pass@example.org',
    ]) {
      await controller.openExternal(Uri.parse(uri));
    }
    expect(gateway.lastExternal, isNull);
    await controller.openExternal(Uri.parse('http://10.0.0.5:8080'));
    expect(gateway.lastExternal?.host, '10.0.0.5');
    await controller.openSignIn(Uri.parse('http://example.org'));
    expect(gateway.lastExternal?.host, '10.0.0.5');
    expect(controller.error, 'This link cannot be opened safely.');
    await controller.openExternal(Uri.parse('https://vox.agora.build'));
    expect(gateway.lastExternal?.host, 'vox.agora.build');
  });

  group('agent sign-in and models', () {
    late WorkspaceBrowseScope scope;
    late LaunchWorkspace workspace;
    LaunchProfile profile(String id) =>
        controller.snapshot!.profiles.firstWhere((item) => item.id == id);
    Future<LaunchReceipt?> query(LaunchReceipt receipt) => controller
        .queryLaunch(controller.snapshot!.context, 'genie-preview', 1, receipt);
    setUp(() async {
      scope = controller.workspaceBrowseScope(PreviewGateway.codex.host)!;
      workspace = (await controller.listWorkspaces(scope)).workspaces.first;
    });

    test(
      'a launch passes only the profile\'s offered mode and model',
      () async {
        final claude = profile('claude');
        for (final (chosen, auth, model) in [
          (claude, 'none', null),
          (claude, null, 'haiku'),
          (profile('codex'), 'env', null),
          (profile('codex'), null, 'sonnet'),
        ]) {
          expect(
            await controller.launch(
              chosen,
              workspace,
              scope,
              auth: auth,
              model: model,
            ),
            isNull,
          );
        }
        expect(gateway.commandCount, 0);
        final receipt = await controller.launch(
          claude,
          workspace,
          scope,
          auth: 'env',
          model: 'opus',
        );
        expect(gateway.lastAuth, 'env');
        expect(gateway.lastModel, 'opus');
        expect(receipt?.status, 'started');
        expect(receipt?.report?.check, 'key');
        expect(receipt?.report?.model, 'opus');
      },
    );

    test('sign-in steps follow the host\'s sign-in state', () async {
      final context = controller.snapshot!.context;
      var receipt = (await controller.launch(
        profile('claude'),
        workspace,
        scope,
        auth: 'oauth',
      ))!;
      expect(receipt.status, 'starting');
      expect(receipt.signingIn, isTrue);
      expect(receipt.report?.signIn?.state, 'choose');
      expect(
        await controller.signInCode(context, 'genie-preview', 1, receipt, 'x'),
        isNull,
      );
      expect(
        await controller.signInStart(
          context,
          'genie-preview',
          1,
          receipt,
          'bedrock',
        ),
        isNull,
      );
      expect(gateway.lastSignInKind, isNull);
      receipt = (await controller.signInStart(
        context,
        'genie-preview',
        1,
        receipt,
        'console',
      ))!;
      expect(gateway.lastSignInKind, 'console');
      expect(receipt.report?.signIn?.url?.host, 'claude.ai');
      for (final code in ['   ', 'abc def', 'abc\u0007', 'x' * 4097]) {
        expect(
          await controller.signInCode(
            context,
            'genie-preview',
            1,
            receipt,
            code,
          ),
          isNull,
        );
        expect(gateway.lastSignInCode, isNull);
      }
      expect(controller.error, contains('Paste the code'));
      receipt = (await controller.signInCode(
        context,
        'genie-preview',
        1,
        receipt,
        ' abc#123\n',
      ))!;
      expect(gateway.lastSignInCode, 'abc#123');
      expect(receipt.report?.signIn?.state, 'verifying');
      receipt = (await query(receipt))!;
      expect(receipt.status, 'started');
      expect(receipt.report?.check, 'signed_in');
      await Future<void>.delayed(Duration.zero);
      expect(controller.agent(receipt.target)?.model, 'sonnet');
    });

    test('canceling a sign-in ends the launch', () async {
      final receipt = (await controller.launch(
        profile('claude'),
        workspace,
        scope,
      ))!;
      expect(gateway.lastAuth, isNull);
      expect(receipt.report?.mode, 'oauth');
      final canceled = await controller.signInCancel(
        controller.snapshot!.context,
        'genie-preview',
        1,
        receipt,
      );
      expect(gateway.signInCancels, 1);
      expect(canceled?.pending, isFalse);
      expect(canceled?.report?.refusal, 'sign_in_canceled');
      expect(
        await controller.signInCancel(
          controller.snapshot!.context,
          'genie-preview',
          1,
          canceled!,
        ),
        isNull,
      );
      expect(gateway.signInCancels, 1);
    });

    test('a model switch needs an offered model and an idle agent', () async {
      const claude = PreviewGateway.claude;
      expect(await controller.setModel(claude, 'opus'), isNull);
      await controller.selectConversation(claude);
      expect(await controller.setModel(claude, 'haiku'), isNull);
      gateway
        ..claudeActivity = AgentActivity.working
        ..emit();
      await Future<void>.delayed(Duration.zero);
      expect(controller.canSetModel(claude), isFalse);
      expect(await controller.setModel(claude, 'opus'), isNull);
      expect(gateway.lastSetModel, isNull);
      gateway
        ..claudeActivity = AgentActivity.ready
        ..emit();
      await Future<void>.delayed(Duration.zero);
      expect((await controller.setModel(claude, 'opus'))?.status, 'completed');
      expect(gateway.lastSetModel, 'opus');
      await Future<void>.delayed(Duration.zero);
      expect(controller.agent(claude)?.model, 'opus');
      await controller.selectConversation(PreviewGateway.codex);
      expect(await controller.setModel(PreviewGateway.codex, 'opus'), isNull);
      expect(gateway.commandCount, 1);
    });
  });

  group('chat card lines', () {
    const codex = PreviewGateway.codex;
    const claude = PreviewGateway.claude;
    Future<void> emit() async {
      gateway.emit();
      await Future<void>.delayed(Duration.zero);
    }

    test('a card keeps the last line seen after its chat closes', () async {
      gateway.hostPreviews = false;
      await emit();
      expect(
        controller.chatPreview(codex),
        startsWith(
          'The layout is in place. Here is what I would build next. '
          'Keep the phone composer within reach. Put approvals',
        ),
      );
      expect(
        controller.chatPreview(claude),
        'The relay changes are ready. '
        'I need your approval to run the test suite.',
      );
      controller.saveDraft(codex, 'Run the tests');
      await controller.send(codex);
      expect(controller.chatPreview(codex), 'You: Run the tests');

      gateway.openChats = {};
      await emit();
      expect(controller.chatPreview(codex), 'You: Run the tests');

      // A closed chat shows the host's line when the host has one; the open
      // chat shows what the phone sees.
      gateway.hostPreviews = true;
      await emit();
      expect(
        controller.chatPreview(codex),
        'The layout is in place. Ready to run the mobile tests.',
      );
      gateway.openChats = {codex};
      await emit();
      expect(controller.chatPreview(codex), 'You: Run the tests');
    });

    test('a line goes when its session ends', () async {
      gateway.hostPreviews = false;
      await emit();
      expect(controller.chatPreview(codex), isNotEmpty);
      gateway.codexEnded = true;
      await emit();
      gateway.codexEnded = false;
      gateway.openChats = {};
      await emit();
      expect(controller.chatPreview(codex), isEmpty);
      expect(controller.chatPreview(claude), isNotEmpty);
    });

    test('lines are forgotten with the account', () async {
      gateway.hostPreviews = false;
      await emit();
      expect(controller.chatPreview(codex), isNotEmpty);
      await controller.selectEnvironment(ServerEnvironment.production);
      gateway.openChats = {};
      await controller.signIn();
      expect(controller.snapshot?.agents, isNotEmpty);
      expect(controller.chatPreview(codex), isEmpty);
    });

    test('a line is plain text from the newest message with words', () {
      ChatMessage message(
        String markdown, {
        MessageRole role = MessageRole.assistant,
        List<ToolActivity> tools = const [],
      }) => ChatMessage(
        id: markdown,
        role: role,
        markdown: markdown,
        createdAt: clock,
        tools: tools,
      );
      expect(
        latestLine([
          message(
            '## Done\n\n- **Fixed** the `relay` test\n'
            '> see [the PR](https://example.com/1)\n'
            '```sh\nmake test\n```\n*All* green',
          ),
        ]),
        'Done Fixed the relay test see the PR make test All green',
      );
      expect(
        latestLine([
          message('Earlier'),
          message('Check it', role: MessageRole.user),
          message(' \n '),
        ]),
        'You: Check it',
      );
      expect(
        latestLine([
          message(
            '[atem ABAB-RYEP-CREZ] Atem task b7e20b49-bdc7-4436-b996-6fee5ed487a6 '
            '/ workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe from member:a, '
            'route r\n[atem ABAB-RYEP-CREZ] begin prompt (12 bytes)\n'
            'Tell me time\n[atem ABAB-RYEP-CREZ] end prompt',
            role: MessageRole.user,
          ),
        ]),
        'Task: Tell me time',
      );
      expect(
        latestLine([
          message(
            '',
            tools: const [ToolActivity(title: 'Bash', detail: 'echo hi')],
          ),
        ]),
        'Bash: echo hi',
      );
      expect(
        latestLine([
          message('Done.'),
          ChatMessage(
            id: 'shell',
            role: MessageRole.user,
            markdown: '!echo hi',
            createdAt: clock,
            command: true,
          ),
        ]),
        'Command: echo hi',
      );
      expect(
        latestLine([
          ChatMessage(
            id: 'shell',
            role: MessageRole.user,
            markdown: '!echo hi',
            createdAt: clock,
            command: true,
            output: const ShellOutput('hi\nthere\n', exitCode: 0),
          ),
        ]),
        'Output: hi there',
      );
      expect(
        latestLine([message('!important', role: MessageRole.user)]),
        'You: !important',
      );
      expect(
        latestLine([message('2*3 and snake_case_name')]),
        '2*3 and snake_case_name',
      );
      expect(latestLine([message('x' * 400)]).length, 240);
      expect(latestLine(const []), isEmpty);
    });
  });

  group('reconnecting without a tap', () {
    late DateTime time;
    setUp(() => time = clock);

    Future<(PreviewGateway, WorkspaceController)> launch(
      void Function(PreviewGateway) setup,
    ) async {
      final launched = PreviewGateway(signedIn: true, clock: clock);
      setup(launched);
      final app = WorkspaceController(launched, now: () => time);
      await app.start();
      await Future<void>.delayed(Duration.zero);
      addTearDown(() async {
        app.dispose();
        await launched.dispose();
      });
      return (launched, app);
    }

    test('a launch connects the newest chat\'s host', () async {
      final (launched, _) = await launch((g) => g.genieOnline = false);
      expect(launched.connects, ['genie-preview']);
      // Nothing to do when it is already up.
      expect(gateway.connects, isEmpty);
    });

    test('a launch connects once the saved sign-in is back, once', () async {
      final (launched, _) = await launch(
        (g) => g
          ..signedIn = false
          ..genieOnline = false,
      );
      expect(launched.connects, isEmpty);
      launched
        ..signedIn = true
        ..emit();
      await Future<void>.delayed(Duration.zero);
      expect(launched.connects, ['genie-preview']);
      launched.emit();
      await Future<void>.delayed(Duration.zero);
      expect(launched.connects, ['genie-preview']);
    });

    HostSummary machine(String id, HostStatus status) => HostSummary(
      id: id,
      name: id,
      platform: 'Atem host',
      trustGeneration: 1,
      status: status,
    );

    test('a launch connects every host Station reaches', () async {
      final (launched, app) = await launch(
        (g) => g
          ..genieOnline = false
          ..extraHosts = [
            machine('Truck-1', HostStatus.available),
            machine('Away-1', HostStatus.offline),
            machine('Mini-1', HostStatus.available),
          ],
      );
      // The newest chat's host last, so it is the last to give way to a sixth.
      expect(launched.connects, ['Mini-1', 'Truck-1', 'genie-preview']);
      expect(app.error, isNull);
    });

    test(
      'a return connects five at most, those connected last first',
      () async {
        List<HostSummary> machines(Set<int> up) => [
          for (var i = 1; i <= 7; i++)
            machine(
              'Host-$i',
              up.contains(i) ? HostStatus.connected : HostStatus.available,
            ),
        ];
        final (launched, app) = await launch(
          (g) => g.extraHosts = machines({4, 5, 6, 7}),
        );
        expect(launched.connects, isEmpty, reason: 'five are open already');
        await app.setForeground(false);
        launched
          ..genieOnline = false
          ..extraHosts = machines({})
          ..emit();
        await Future<void>.delayed(Duration.zero);
        await app.setForeground(true);
        await pumpEventQueue();
        expect(launched.connects, [
          'Host-7',
          'Host-6',
          'Host-5',
          'Host-4',
          'genie-preview',
        ]);
      },
    );

    test('a return brings back the hosts that were connected', () async {
      gateway
        ..extraHosts = const [
          HostSummary(
            id: 'Truck-1234567-89abcdef',
            name: 'Truck-1234567-89abcdef',
            platform: 'Atem host',
            trustGeneration: 1,
            status: HostStatus.connected,
          ),
        ]
        ..emit();
      await Future<void>.delayed(Duration.zero);
      await controller.setForeground(false);
      gateway
        ..genieOnline = false
        ..extraHosts = const [
          HostSummary(
            id: 'Truck-1234567-89abcdef',
            name: 'Truck-1234567-89abcdef',
            platform: 'Atem host',
            trustGeneration: 1,
            status: HostStatus.available,
          ),
        ]
        ..emit();
      await Future<void>.delayed(Duration.zero);
      await controller.setForeground(true);
      await pumpEventQueue();
      expect(gateway.connects, ['Truck-1234567-89abcdef', 'genie-preview']);
    });

    test('a return passes over a chosen host Station doesn\'t reach', () async {
      const old = 'Old-1234567-89abcdef';
      final (launched, app) = await launch(
        (g) => g.extraHosts = const [
          HostSummary(
            id: old,
            name: old,
            platform: 'Atem host',
            trustGeneration: 1,
            status: HostStatus.offline,
          ),
        ],
      );
      // Genie is up at launch, so it is the last one connected.
      await app.selectHost(app.host(old)!);
      expect(app.selectedHost, old);
      await app.setForeground(false);
      launched
        ..genieOnline = false
        ..emit();
      await Future<void>.delayed(Duration.zero);
      await app.setForeground(true);
      expect(launched.connects, ['genie-preview']);
    });

    test('a return waits for a host Station doesn\'t reach', () async {
      final (launched, app) = await launch((_) {});
      await app.setForeground(false);
      launched
        ..genieOnline = false
        ..genieAway = HostStatus.offline
        ..emit();
      await Future<void>.delayed(Duration.zero);
      await app.setForeground(true);
      expect(launched.connects, isEmpty);
      expect(launched.presenceWatches.last.$2, isTrue);
      launched
        ..genieAway = HostStatus.available
        ..emit();
      await pumpEventQueue();
      expect(launched.connects, ['genie-preview']);
    });

    test('a return doesn\'t wait for Station\'s first answer', () async {
      final (launched, app) = await launch((_) {});
      final context = launched.state().context;
      await app.setForeground(false);
      launched
        ..genieOnline = false
        ..genieAway = null
        ..emit();
      await Future<void>.delayed(Duration.zero);
      final returning = app.setForeground(true);
      expect(launched.connects, ['genie-preview']);
      await returning;
      expect(launched.presenceWatches.last, (context, true));
      launched.back();
      await pumpEventQueue();
      expect(launched.connects, ['genie-preview']);
      expect(launched.presenceWatches.last, (context, false));
    });

    test('a launch tries hosts at once, and once more if it fails', () async {
      final (launched, _) = await launch(
        (g) => g
          ..genieOnline = false
          ..genieAway = null,
      );
      final context = launched.state().context;
      expect(launched.connects, ['genie-preview']);
      expect(launched.presenceWatches.last, (context, true));
      time = time.add(const Duration(seconds: 15));
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, hasLength(2));
      time = time.add(const Duration(minutes: 1));
      launched.emit();
      await pumpEventQueue();
      expect(launched.connects, hasLength(2));
      expect(launched.presenceWatches.last, (context, false));
    });

    test('a launch doesn\'t wait for a host that isn\'t there', () async {
      final (launched, _) = await launch(
        (g) => g
          ..genieOnline = false
          ..genieAway = null,
      );
      final context = launched.state().context;
      launched.drop();
      await pumpEventQueue();
      expect(launched.presenceWatches.last, (context, false));
      time = time.add(const Duration(minutes: 1));
      launched.drop(HostStatus.available);
      await pumpEventQueue();
      expect(launched.connects, hasLength(1));
    });

    test('closing Pair host brings the host back', () async {
      final (launched, app) = await launch((_) {});
      expect(launched.connects, isEmpty);
      // Opening one closes the host connection.
      launched
        ..nativeScreen = true
        ..genieOnline = false
        ..emit();
      await Future<void>.delayed(Duration.zero);
      expect(launched.connects, isEmpty);
      launched
        ..nativeScreen = false
        ..emit();
      await Future<void>.delayed(Duration.zero);
      expect(launched.connects, ['genie-preview']);
      // Once only.
      launched.emit();
      await Future<void>.delayed(Duration.zero);
      expect(launched.connects, ['genie-preview']);
      expect(app.error, isNull);
    });

    test('a host that drops in front is brought back, once', () async {
      final (launched, app) = await launch((_) {});
      final context = launched.state().context;
      launched.drop();
      await pumpEventQueue();
      expect(launched.connects, isEmpty, reason: 'Station doesn’t reach it');
      expect(launched.presenceWatches.last, (context, true));
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, ['genie-preview']);
      expect(launched.presenceWatches.last, (context, true));
      launched.back();
      await pumpEventQueue();
      expect(launched.presenceWatches.last, (context, false));
      time = time.add(const Duration(minutes: 1));
      launched.emit();
      await pumpEventQueue();
      expect(launched.connects, ['genie-preview']);
      expect(app.error, isNull);
    });

    test('a host that drops during a talk comes back also outside', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final (launched, app) = await launch((_) {});
      final context = launched.state().context;
      const chat = PreviewGateway.claude;
      await app.selectConversation(chat);
      await app.talk.open(chat);
      app.talk.allow();
      await pumpEventQueue();
      expect(app.talk.running.value, isTrue);
      app.showHostList(true);
      await app.setForeground(false);
      expect(launched.presenceWatches.last, (context, false));
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, ['genie-preview']);
      expect(launched.presenceWatches.last, (context, true));
      launched.back();
      await pumpEventQueue();
      expect(app.selected, chat, reason: 'the talk stays with its chat');
      expect(launched.talkCalls, isEmpty);

      // Over, it is as without one.
      launched.tell(phase: TalkPhase.over, why: 'It was quiet.');
      await pumpEventQueue();
      time = time.add(const Duration(minutes: 1));
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, ['genie-preview']);
      await app.setForeground(true);
      expect(launched.connects, hasLength(2));
    });

    test('a host that drops outside without a talk waits', () async {
      final (launched, app) = await launch((_) {});
      await app.setForeground(false);
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, isEmpty);
      expect(launched.presenceWatches, isEmpty);
    });

    test('a try that fails is made once more, by a newer answer', () async {
      final (launched, _) = await launch((_) {});
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, hasLength(1));
      time = time.add(const Duration(seconds: 14));
      launched.emit();
      await pumpEventQueue();
      expect(launched.connects, hasLength(1));
      time = time.add(const Duration(seconds: 1));
      // The app's own clock does it: nothing else may change meanwhile.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(launched.connects, hasLength(2));
      for (var i = 0; i < 3; i++) {
        time = time.add(const Duration(minutes: 1));
        launched.emit();
        await pumpEventQueue();
      }
      expect(launched.connects, hasLength(2));
      expect(launched.presenceWatches.last.$2, isFalse);
    });

    test('a host that was away meanwhile starts over', () async {
      final (launched, _) = await launch((_) {});
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, hasLength(1));
      for (var tries = 2; tries < 4; tries++) {
        launched.drop();
        await pumpEventQueue();
        time = time.add(const Duration(minutes: 1));
        launched.drop(HostStatus.disconnected);
        await pumpEventQueue();
        expect(launched.connects, hasLength(tries));
      }
    });

    test('a host the owner declined asks no more', () async {
      final (launched, _) = await launch((_) {});
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      launched
        ..genieConnecting = true
        ..emit();
      await pumpEventQueue();
      launched
        ..genieConnecting = false
        ..drop(HostStatus.available);
      await pumpEventQueue();
      time = time.add(const Duration(minutes: 1));
      launched.drop();
      await pumpEventQueue();
      launched.drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, hasLength(1));
      expect(launched.presenceWatches.last.$2, isFalse);
    });

    test('a host the owner connects again themselves isn’t one', () async {
      final (launched, _) = await launch((_) {});
      launched
        ..genieConnecting = true
        ..emit();
      await pumpEventQueue();
      launched
        ..genieConnecting = false
        ..drop(HostStatus.available);
      await pumpEventQueue();
      expect(launched.connects, isEmpty);
    });

    test('a host that keeps dropping waits between tries', () async {
      final (launched, _) = await launch((_) {});
      for (var i = 0; i < 4; i++) {
        launched.drop(HostStatus.disconnected);
        await pumpEventQueue();
        launched.back();
        await pumpEventQueue();
        time = time.add(const Duration(seconds: 5));
      }
      expect(launched.connects, hasLength(2));
    });

    test('only a dropped connection counts as one', () async {
      final four = [
        for (var i = 1; i <= 4; i++) machine('Host-$i', HostStatus.connected),
      ];
      final (launched, app) = await launch((g) => g.extraHosts = four);
      // A sixth host took its place.
      launched
        ..extraHosts = [
          machine('Host-1', HostStatus.available),
          ...four.skip(1),
          machine('Host-5', HostStatus.connecting),
        ]
        ..emit();
      await pumpEventQueue();
      expect(launched.connects, isEmpty);
      expect(launched.presenceWatches, isEmpty);
      // Host-2 was removed, and Host-3 paired again.
      launched
        ..extraHosts = [
          const HostSummary(
            id: 'Host-3',
            name: 'Host-3',
            platform: 'Atem host',
            trustGeneration: 2,
            status: HostStatus.available,
          ),
          four.last,
        ]
        ..emit();
      await pumpEventQueue();
      expect(launched.connects, isEmpty);
      // Leaving the app closes them.
      launched.extraHosts = const [];
      await app.setForeground(false);
      launched.drop();
      await pumpEventQueue();
      expect(launched.presenceWatches, isEmpty);
      // The one connected last is waited for.
      await app.setForeground(true);
      await pumpEventQueue();
      expect(launched.connects, isEmpty);
      expect(launched.presenceWatches.last.$2, isTrue);
      // Signing out closes them too.
      launched.back();
      await pumpEventQueue();
      launched.drop();
      await pumpEventQueue();
      expect(launched.presenceWatches.last.$2, isTrue);
      launched.signedIn = false;
      await app.signOut();
      launched
        ..signedIn = true
        ..drop(HostStatus.disconnected);
      await pumpEventQueue();
      expect(launched.connects, isEmpty);
    });

    test('a host that is connecting is left as it is', () async {
      final (launched, _) = await launch(
        (g) => g
          ..genieOnline = false
          ..extraHosts = const [
            HostSummary(
              id: 'Truck-1234567-89abcdef',
              name: 'Truck-1234567-89abcdef',
              platform: 'Atem host',
              trustGeneration: 1,
              status: HostStatus.connecting,
            ),
          ],
      );
      expect(launched.connects, ['genie-preview']);
    });

    test(
      'a failed automatic connect stays on the cards, not a banner',
      () async {
        final (launched, app) = await launch(
          (g) => g
            ..genieOnline = false
            ..connectFailure = const GatewayFailure(
              'unreachable',
              'Host is away.',
            ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(launched.connects, ['genie-preview']);
        expect(app.error, isNull);
      },
    );
  });

  group('tasks', () {
    const codex = PreviewGateway.codex;

    test('a task goes by the chosen deadline', () async {
      gateway.canSendTask = true;
      await controller.selectConversation(codex);
      gateway.emit();
      await pumpEventQueue();
      expect(controller.taskDeadline(codex), const Duration(hours: 1));
      controller.openChatTab(codex, ChatTab.tasks);
      expect(controller.chatTab(codex), ChatTab.tasks);
      controller.setTaskDeadline(codex, const Duration(minutes: 30));
      expect(controller.taskDeadline(codex), const Duration(hours: 1));
      controller.setTaskDeadline(codex, const Duration(hours: 4));
      controller.saveDraft(codex, '  Run the release checks  ');
      expect(await controller.sendTask(codex), 'task-1');
      expect(gateway.sentTasks.single, (
        'Run the release checks',
        const Duration(hours: 4),
      ));
      expect(controller.draft(codex), isEmpty);
      expect(gateway.commandCount, 0);
    });

    test('a task needs a host that takes it, an open chat and words', () async {
      controller.saveDraft(codex, 'Do it');
      expect(await controller.sendTask(codex), isNull);
      await controller.selectConversation(codex);
      expect(controller.canSendTask(codex), isFalse);
      expect(await controller.sendTask(codex), isNull);
      gateway.canSendTask = true;
      gateway.emit();
      await pumpEventQueue();
      controller.saveDraft(codex, '   ');
      expect(await controller.sendTask(codex), isNull);
      expect(controller.error, 'Describe the task first.');
      controller.saveDraft(codex, 'a' * (17 * 1024 + 1));
      expect(await controller.sendTask(codex), isNull);
      expect(
        controller.error,
        'This task is too large. Shorten it and try again.',
      );
      expect(gateway.sentTasks, isEmpty);
    });

    test('a decision is one the task offers, sent to its host', () async {
      gateway.tasks = [
        PreviewGateway.task('working', MessageStatus.working),
        PreviewGateway.task(
          'halted',
          MessageStatus.paused,
          reason: 'interrupted',
        ),
        PreviewGateway.task('done', MessageStatus.completed),
      ];
      await controller.decideTask(codex, 'working', MessageAction.cancel);
      expect(gateway.workRequests, isEmpty, reason: 'its chat is not open');
      await controller.selectConversation(codex);
      gateway.emit();
      await pumpEventQueue();
      await controller.decideTask(codex, 'working', MessageAction.resume);
      await controller.decideTask(codex, 'done', MessageAction.cancel);
      await controller.decideTask(codex, 'gone', MessageAction.cancel);
      expect(gateway.workRequests, isEmpty);
      await controller.decideTask(codex, 'working', MessageAction.cancel);
      await controller.decideTask(codex, 'halted', MessageAction.resume);
      await controller.decideTask(codex, 'halted', MessageAction.markDone);
      expect(gateway.workRequests, [
        (codex.host, 'working', WorkRequest.cancel),
        (codex.host, 'halted', WorkRequest.resume),
        (codex.host, 'halted', WorkRequest.done),
      ]);
      gateway.workFailure = 'The host didn’t answer. Try again.';
      await controller.decideTask(codex, 'working', MessageAction.cancel);
      expect(controller.error, 'The host didn’t answer. Try again.');
    });

    test('delete is for a completed or cancelled task', () async {
      gateway.tasks = [
        PreviewGateway.task('delivered', MessageStatus.delivered),
        PreviewGateway.task('halted', MessageStatus.paused, reason: 'failed'),
        PreviewGateway.task('done', MessageStatus.completed),
        PreviewGateway.task(
          'over',
          MessageStatus.cancelled,
          reason: 'by sender',
        ),
      ];
      await controller.selectConversation(codex);
      gateway.emit();
      await pumpEventQueue();
      for (final id in ['delivered', 'halted', 'done', 'over', 'gone']) {
        await controller.removeTask(codex, id);
      }
      expect(gateway.removedTasks, ['done', 'over']);
    });

    test('send again goes by the deadline chosen now', () async {
      gateway.canSendTask = true;
      await controller.selectConversation(codex);
      gateway.emit();
      await pumpEventQueue();
      controller.saveDraft(codex, 'Keep this draft');
      expect(await controller.sendTaskAgain(codex, 'Run the checks'), 'task-1');
      controller.setTaskDeadline(codex, const Duration(hours: 4));
      expect(await controller.sendTaskAgain(codex, 'Run the checks'), 'task-2');
      expect(gateway.sentTasks, [
        ('Run the checks', const Duration(hours: 1)),
        ('Run the checks', const Duration(hours: 4)),
      ]);
      expect(controller.draft(codex), 'Keep this draft');
      gateway.canSendTask = false;
      gateway.emit();
      await pumpEventQueue();
      expect(await controller.sendTaskAgain(codex, 'Run the checks'), isNull);
    });

    test('task choices go with the account', () async {
      gateway.canSendTask = true;
      await controller.selectConversation(codex);
      gateway.emit();
      await pumpEventQueue();
      controller.openChatTab(codex, ChatTab.tasks);
      controller.setTaskDeadline(codex, const Duration(hours: 24));
      // A new native context alone clears them.
      gateway.generation++;
      gateway.emit();
      await pumpEventQueue();
      expect(controller.chatTab(codex), ChatTab.chat);
      expect(controller.taskDeadline(codex), const Duration(hours: 1));
      await controller.selectConversation(codex);
      controller.openChatTab(codex, ChatTab.tasks);
      controller.setTaskDeadline(codex, const Duration(hours: 24));
      await controller.selectEnvironment(ServerEnvironment.production);
      await controller.signIn();
      expect(controller.chatTab(codex), ChatTab.chat);
      expect(controller.taskDeadline(codex), const Duration(hours: 1));
    });
  });
}
