import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_group.dart';
import 'package:astation_mobile/src/agent_auth.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/scoped_item.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:astation_mobile/src/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway;
import 'support/preview_gateway.dart';

void main() {
  late PreviewGateway gateway;
  late WorkspaceController controller;

  Future<void> setUpView(WidgetTester tester, {PreviewGateway? preview}) async {
    tester.view.physicalSize = const Size(430, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    gateway = preview ?? PreviewGateway(signedIn: true);
    controller = WorkspaceController(gateway);
    await controller.start();
  }

  Future<void> tearDownView(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    // Let a sheet poll scheduled before teardown expire.
    await tester.pump(const Duration(seconds: 3));
    controller.dispose();
    await gateway.dispose();
  }

  // The snapshot stream delivers in a microtask, before the next frame.
  Future<void> emit(WidgetTester tester) async {
    gateway.emit();
    await tester.pump();
    await tester.pump();
  }

  Future<void> openSheet(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: astationTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showLaunchAgent(
                context,
                controller,
                controller.host('genie-preview')!,
              ),
              child: const Text('Open launch'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open launch'));
    await tester.pumpAndSettle();
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.text(text));
    await tester.tap(find.text(text));
    await tester.pump();
  }

  Future<void> choose(WidgetTester tester, String profile) async {
    await tapText(tester, profile);
    await tester.pumpAndSettle();
    await tapText(tester, 'Agora.Build/Astation');
  }

  Future<void> closeSheet(WidgetTester tester) async {
    Navigator.of(tester.element(find.text('New agent'))).pop();
    await tester.pumpAndSettle();
  }

  testWidgets('sign-in and model choices appear only with two or more', (
    tester,
  ) async {
    await setUpView(tester);
    gateway.profiles = [
      ...gateway.profiles,
      const LaunchProfile(
        host: 'genie-preview',
        id: 'claude-oauth',
        name: 'Claude subscription',
        provider: 'claude',
        revision: 1,
        auth: ['oauth'],
        models: ['sonnet'],
      ),
      const LaunchProfile(
        host: 'genie-preview',
        id: 'claude-env',
        name: 'Claude key',
        provider: 'claude',
        revision: 1,
        auth: ['env'],
      ),
      const LaunchProfile(
        host: 'genie-preview',
        id: 'claude-own',
        name: 'Claude on Bedrock',
        provider: 'claude',
        revision: 1,
        auth: ['none'],
      ),
    ];
    await emit(tester);
    await openSheet(tester);
    await tapText(tester, 'Codex');
    expect(find.byKey(const ValueKey('launch-auth')), findsNothing);
    expect(find.byType(ChoiceChip), findsNothing);
    expect(find.textContaining('Model:'), findsNothing);
    expect(find.textContaining('signed in on the host'), findsNothing);

    await tapText(tester, 'Claude subscription');
    expect(find.byKey(const ValueKey('launch-auth')), findsNothing);
    expect(
      find.text('Your Claude account, signed in on the host'),
      findsOneWidget,
    );
    expect(find.text('Model: Sonnet (latest)'), findsOneWidget);
    expect(find.byType(ChoiceChip), findsNothing);
    await tapText(tester, 'Claude key');
    expect(
      find.text('The API key set for this profile on the host'),
      findsOneWidget,
    );
    await tapText(tester, 'Claude on Bedrock');
    expect(find.text('Claude as already set up on the host'), findsOneWidget);

    await tapText(tester, 'Claude');
    expect(find.byKey(const ValueKey('launch-auth')), findsOneWidget);
    expect(find.text('Claude sign-in'), findsOneWidget);
    expect(find.text('API key'), findsOneWidget);
    final chips = tester.widgetList<ChoiceChip>(find.byType(ChoiceChip));
    expect(chips.map((chip) => (chip.label as Text).data), [
      'Sonnet (latest)',
      'Opus (latest)',
    ]);
    expect(chips.map((chip) => chip.selected), [true, false]);

    await tapText(tester, 'API key');
    await tapText(tester, 'Opus (latest)');
    await tester.pumpAndSettle();
    await tapText(tester, 'Agora.Build/Astation');
    await tapText(tester, 'Create agent');
    expect(gateway.lastAuth, 'env');
    expect(gateway.lastModel, 'opus');
    expect(
      find.text("Using the host's API key · Model: Opus (latest)"),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(controller.selected?.session, startsWith('preview-session-'));
    await tearDownView(tester);
  });

  testWidgets('each sign-in refusal explains itself and allows a retry', (
    tester,
  ) async {
    await setUpView(tester);
    await openSheet(tester);
    await choose(tester, 'Claude');
    await tapText(tester, 'API key');
    for (final (refusal, message) in [
      (
        'no_key',
        "This host has no Claude key set. Add one to the profile's env file, or use Claude sign-in.",
      ),
      (
        'settings_key',
        "This host's Claude settings choose a key or another platform. Choose Host setup, or remove that setting.",
      ),
      (
        'settings_args',
        "This host's CLAUDE_CLI_ARGS passes --settings, which Atem reserves for chat and approvals. Remove --settings there, then launch again.",
      ),
      (
        'codex_args',
        "This host's CODEX_CLI_ARGS passes an option that would take Codex past Atem Credentials, such as -c, --profile or a subcommand. Remove it there, or choose another sign-in.",
      ),
      ('sign_in_failed', "Sign-in didn't finish. Try again."),
      ('sign_in_expired', 'Sign-in timed out. Launch again for a new link.'),
      (
        'sign_in_link_rejected',
        "The host's sign-in link pointed to an unexpected site, so it wasn't shown.",
      ),
      (
        'sign_in_canceled',
        'Sign-in stopped: it was canceled, or this phone disconnected while it waited.',
      ),
    ]) {
      gateway.launchRefusal = refusal;
      await tapText(tester, 'Create agent');
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget, reason: refusal);
      expect(find.textContaining('Model:'), findsNothing);
      await tapText(tester, 'Try again');
      expect(find.text(message), findsNothing);
    }
    expect(gateway.lastAuth, 'env');
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets('a failed launch shows why the host says it failed', (
    tester,
  ) async {
    await setUpView(tester);
    await openSheet(tester);
    await choose(tester, 'Claude');
    gateway.launchFailureDetail = "its workspace couldn't be created";
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    expect(
      find.text(
        "The agent failed to start: its workspace couldn't be created.",
      ),
      findsOneWidget,
    );
    await closeSheet(tester);
    await tearDownView(tester);
  });

  test('models read as people name them', () {
    expect(modelLabel('claude-opus-5-5'), 'Opus 5.5');
    expect(modelLabel('claude-sonnet-5-5-20261101'), 'Sonnet 5.5');
    expect(modelLabel('claude-sonnet-4-20250514'), 'Sonnet 4');
    expect(modelLabel('claude-3-5-haiku-20241022'), 'Haiku 3.5');
    expect(modelLabel('claude-fable-5-2'), 'Fable 5.2');
    expect(modelLabel('opus'), 'Opus (latest)');
    expect(modelLabel('opus[1m]'), 'Opus (latest) · 1M context');
    expect(modelLabel('claude-opus-5-5[1m]'), 'Opus 5.5 · 1M context');
    for (final name in [
      'gpt-5.5-codex',
      'opusplan',
      'claude-unknown-5-5',
      '',
    ]) {
      expect(modelLabel(name), name);
    }
  });

  test('report lines name how the launch signed in and its model', () {
    String? line(String mode, String check, [String? model]) =>
        launchReportSummary(
          LaunchReport(mode: mode, check: check, model: model),
          'Claude',
        );
    expect(
      line('oauth', 'signed_in', 'sonnet'),
      'Signed in with Claude · Model: Sonnet (latest)',
    );
    expect(line('env', 'key'), "Using the host's API key");
    expect(line('oauth', 'not_checked'), 'Sign-in not checked');
    expect(line('none', 'not_checked'), isNull);
    expect(line('none', 'not_checked', 'opus'), 'Model: Opus (latest)');
    expect(line('oauth', 'pending'), isNull);
    expect(
      launchReportSummary(
        const LaunchReport(mode: 'oauth', check: 'signed_in'),
        'codex',
      ),
      'Signed in with Codex',
    );
  });

  test('the credentials mode names its key and each refusal', () {
    expect(authModeLabel('credentials', 'claude'), 'Atem Credentials');
    expect(
      launchReportSummary(
        const LaunchReport(mode: 'credentials', check: 'key'),
        'claude',
      ),
      'Using your key from Atem Credentials',
    );
    expect(
      launchRefusalMessage('no_key', mode: 'credentials'),
      startsWith('Atem Credentials has no usable Anthropic key'),
    );
    expect(
      launchRefusalMessage('no_key', mode: 'env'),
      startsWith('This host has no Claude key set.'),
    );
    final messages = {
      for (final code in [
        'cred_locked',
        'cred_no_grant',
        'cred_integrity',
        'cred_unavailable',
      ])
        launchRefusalMessage(code, mode: 'credentials'),
    };
    expect(messages, hasLength(4));
    expect(messages, isNot(contains('The host refused this launch.')));
  });

  test('credentials texts name the provider\'s key', () {
    expect(
      authModeLine('credentials', 'claude'),
      "Your account's Anthropic key from Atem Credentials, never given to the agent",
    );
    expect(
      authModeLine('credentials', 'codex'),
      "Your account's OpenAI key from Atem Credentials, never given to the agent",
    );
    expect(
      launchRefusalMessage('no_key', mode: 'credentials', provider: 'codex'),
      'Atem Credentials has no usable OpenAI key for this workspace. Add one in Credentials, or choose another sign-in.',
    );
    expect(
      launchRefusalMessage(
        'cred_no_grant',
        mode: 'credentials',
        provider: 'codex',
      ),
      "This host doesn't have the account's OpenAI key yet. Open Credentials to see if a change still has to finish, then launch again.",
    );
    expect(
      launchRefusalMessage('cred_no_grant', mode: 'credentials'),
      "This host doesn't have the account's Anthropic key yet. Open Credentials to see if a change still has to finish, then launch again.",
    );
  });

  test('Codex refusals name its own key and setup', () {
    for (final code in ['no_key', 'cred_no_grant']) {
      final text = launchRefusalMessage(code, mode: 'none', provider: 'codex');
      expect(text, contains('Credentials'));
      expect(text, isNot(contains('OpenAI')), reason: 'It may be any key.');
    }
    expect(
      launchRefusalMessage('no_key', mode: 'env', provider: 'codex'),
      "This host has no OpenAI key set. Add one to the profile's env file, or use ChatGPT sign-in.",
    );
    expect(
      launchRefusalMessage(
        'settings_key',
        mode: 'credentials',
        provider: 'codex',
      ),
      "This host's Codex setup routes it elsewhere: an admin config in /etc/codex sets a provider or base URL, or the .env in CODEX_HOME sets a proxy. Choose Host setup, or remove that setting.",
    );
    expect(
      launchRefusalMessage(
        'settings_key',
        mode: 'credentials',
        provider: 'claude',
      ),
      "This host's Claude settings choose a key or another platform. Choose Host setup, or remove that setting.",
    );
  });

  testWidgets('a launch names one of the host\'s groups, or none', (
    tester,
  ) async {
    AccountGroup group(String id, String name, String host) => AccountGroup(
      id: id,
      name: name,
      address: name,
      hosts: [host],
      messaging: false,
    );
    await setUpView(tester, preview: ManagerGateway());
    gateway.groups = [
      group('one', 'truck-genie', 'genie-preview'),
      group('two', 'elsewhere', 'another-host'),
    ];
    await openSheet(tester);
    await choose(tester, 'Claude');
    expect(find.text('elsewhere'), findsNothing);
    expect(
      find.text(
        'Atem uses the group that holds the folder’s repo, if there is one.',
      ),
      findsOneWidget,
    );
    await tapText(tester, 'truck-genie');
    expect(find.textContaining('Uses this group’s'), findsOneWidget);
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    expect(gateway.lastGroup, 'one');
    await closeSheet(tester);

    gateway.groups = [group('two', 'elsewhere', 'another-host')];
    await openSheet(tester);
    await tapText(tester, 'Claude');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('launch-group')), findsNothing);
    await closeSheet(tester);
    await tearDownView(tester);
  });

  test('a launch names the closest scope with a key', () {
    // The host names a repo as Git spells it. Groups and scopes have its key.
    const label = 'github.com/Agora-Build/Atem';
    const repo = 'github.com/agora-build/atem';
    const scope = (
      context: 'c',
      generation: 1,
      host: 'truck',
      trust: 1,
      attachment: 'a',
      head: 'h',
    );
    LaunchWorkspace listed(String? name) => WorkspaceCatalog.fromJson(scope, {
      'kind': 'workspaces',
      'roots': ['~/Dev'],
      'workspaces': [
        {
          'id': 'ws-aaaaaaaaaaaa',
          'root': '~/Dev',
          'path': 'atem',
          'repo': ?name,
          'state': 'ready',
          'last_used': 1,
        },
      ],
      'more': false,
    }).workspaces.single;
    // A folder of a checkout is in the checkout's repo.
    final checkout = WorkspaceDirectory(
      scope,
      '~/Dev',
      '',
      const [],
    ).child(const WorkspaceFolder('atem', repo: label));
    final folder = WorkspaceDirectory(
      scope,
      '~/Dev',
      'atem',
      const [],
    ).child(const WorkspaceFolder('docs'), repo: checkout.repo);
    expect(folder.repo, label);

    const group = AccountGroup(
      id: 'p1',
      name: 'truck-genie',
      address: 'truck-genie',
      hosts: ['truck'],
      repos: [repo],
      messaging: false,
    );
    ScopedItem key(String name, ConnectionPlace scope) =>
        ScopedItem(kind: ScopedKind.credential, name: name, scope: scope);
    final everywhere = key('ANTHROPIC_API_KEY', ConnectionPlace.global);
    final onHost = key(
      'anthropic_auth_token',
      const ConnectionPlace.host('truck'),
    );
    final inGroup = key('ANTHROPIC_API_KEY', const ConnectionPlace.group('p1'));
    final inRepo = key('ANTHROPIC_API_KEY', const ConnectionPlace.repo(repo));
    String line(
      List<ScopedItem> items, {
      String provider = 'claude',
      LaunchWorkspace? workspace,
      String? picked,
      List<AccountGroup> groups = const [group],
    }) => launchKeyLine(
      provider,
      workspace ?? listed(label),
      'Truck',
      picked,
      groups,
      items,
    );
    String uses(String name, String from) =>
        'Uses $name from $from. The agent never sees the key.';

    final all = [everywhere, onHost, inGroup, inRepo];
    expect(line(all), uses('ANTHROPIC_API_KEY', 'agora-build/atem'));
    expect(
      line([everywhere, onHost, inGroup], workspace: folder),
      uses('ANTHROPIC_API_KEY', 'truck-genie'),
    );
    expect(line([everywhere, onHost]), uses('anthropic_auth_token', 'Truck'));
    expect(line([everywhere]), uses('ANTHROPIC_API_KEY', 'Global'));

    // Outside a group's repo there is only what is picked, then the host.
    for (final name in const [
      null,
      'local:Atem',
      'github.com/Agora-Build/Vox',
    ]) {
      expect(
        line(all, workspace: listed(name)),
        uses('anthropic_auth_token', 'Truck'),
      );
    }
    expect(line(all, groups: []), uses('anthropic_auth_token', 'Truck'));
    expect(
      line(all, workspace: listed(null), picked: 'p1'),
      uses('ANTHROPIC_API_KEY', 'truck-genie'),
    );

    // The host refuses these, and never goes on to the next scope.
    final none = launchRefusalMessage('no_key', mode: 'credentials');
    expect(line([]), none);
    expect(
      line([
        everywhere,
        key('ANTHROPIC_BASE_URL', const ConnectionPlace.host('truck')),
      ]),
      none,
    );
    expect(
      line([
        everywhere,
        onHost,
        key('ANTHROPIC_API_KEY', const ConnectionPlace.host('truck')),
      ]),
      none,
    );
    expect(
      line(all, provider: 'codex'),
      launchRefusalMessage('no_key', mode: 'credentials', provider: 'codex'),
    );
    expect(
      line([
        ...all,
        key('OPENAI_API_KEY', ConnectionPlace.global),
      ], provider: 'codex'),
      uses('OPENAI_API_KEY', 'Global'),
    );
  });

  testWidgets('New agent says where Atem Credentials’ key comes from', (
    tester,
  ) async {
    await setUpView(tester, preview: ManagerGateway());
    gateway
      ..profiles = [
        const LaunchProfile(
          host: 'genie-preview',
          id: 'claude',
          name: 'Claude',
          provider: 'Claude',
          revision: 1,
          auth: ['credentials', 'oauth'],
        ),
      ]
      ..groups = const [
        AccountGroup(
          id: 'p1',
          name: 'truck-genie',
          address: 'truck-genie',
          hosts: ['genie-preview'],
          repos: ['github.com/agora-build/astation'],
          messaging: false,
        ),
      ]
      ..scoped = const [
        ScopedItem(
          id: 'c1',
          kind: ScopedKind.credential,
          name: 'ANTHROPIC_API_KEY',
          scope: ConnectionPlace.group('p1'),
        ),
        ScopedItem(
          id: 'c2',
          kind: ScopedKind.credential,
          name: 'ANTHROPIC_API_KEY',
          scope: ConnectionPlace.global,
        ),
      ];
    await emit(tester);
    final unknown = find.text(authModeLine('credentials', 'claude'));
    await openSheet(tester);
    await tapText(tester, 'Claude');
    await tester.pumpAndSettle();
    expect(unknown, findsOneWidget, reason: 'no workspace is picked');
    await tapText(tester, 'Agora.Build/Astation');
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Uses ANTHROPIC_API_KEY from truck-genie. The agent never sees the key.',
      ),
      findsOneWidget,
    );
    await tapText(tester, 'Agora.Build/Atem');
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Uses ANTHROPIC_API_KEY from Global. The agent never sees the key.',
      ),
      findsOneWidget,
    );
    await closeSheet(tester);

    gateway.scopedReadFailure = 'No connection.';
    await openSheet(tester);
    await choose(tester, 'Claude');
    await tester.pumpAndSettle();
    expect(unknown, findsOneWidget);
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets('a folder shows its repo as the host spells it', (tester) async {
    await setUpView(tester);
    await openSheet(tester);
    await choose(tester, 'Claude');
    await tapText(tester, 'Browse folders');
    await tester.pumpAndSettle();
    // The sheet behind has it too.
    await tester.tap(find.text('Dev').last);
    await tester.pumpAndSettle();
    await tapText(tester, 'Agora.Build');
    await tester.pumpAndSettle();
    expect(
      find.text(
        'github.com/Agora-Build/Astation · Saved workspace · Agent running',
      ),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets('the sign-in card walks from choice to a started agent', (
    tester,
  ) async {
    await setUpView(tester);
    await openSheet(tester);
    await choose(tester, 'Claude');
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    expect(gateway.lastAuth, 'oauth');
    expect(gateway.lastModel, 'sonnet');
    expect(find.text('Sign in to Claude on Genie'), findsOneWidget);
    expect(find.text('Individual, Team or Enterprise'), findsOneWidget);
    expect(find.text('API usage billing'), findsOneWidget);
    expect(find.text('Use SSO'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    await tapText(tester, 'Claude subscription');
    await tester.pumpAndSettle();
    expect(gateway.lastSignInKind, 'claudeai');
    expect(find.text('Opens claude.ai'), findsOneWidget);
    expect(find.text('Claude subscription'), findsNothing);
    await tapText(tester, 'Open sign-in page');
    await tester.pumpAndSettle();
    expect(gateway.lastSignIn?.host, 'claude.ai');
    expect(gateway.lastExternal, isNull);

    final codeField = tester.widget<TextField>(
      find.byKey(const ValueKey('sign-in-code')),
    );
    expect(codeField.autocorrect, isFalse);
    expect(codeField.smartDashesType, SmartDashesType.disabled);
    expect(codeField.smartQuotesType, SmartQuotesType.disabled);

    final continueButton = find.widgetWithText(FilledButton, 'Continue');
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);
    await tester.enterText(
      find.byKey(const ValueKey('sign-in-code')),
      'c0de#1',
    );
    await tester.pump();
    await tapText(tester, 'Continue');
    expect(gateway.lastSignInCode, 'c0de#1');
    expect(find.text('Checking sign-in…'), findsOneWidget);
    // The code step fades out and takes no taps while it does.
    final leaving = tester.widget<IgnorePointer>(
      find
          .ancestor(
            of: find.byKey(const ValueKey('sign-in-code')),
            matching: find.byType(IgnorePointer),
          )
          .first,
    );
    expect(leaving.ignoring, isTrue);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('sign-in-code')), findsNothing);

    // The sheet keeps polling while signing in and opens the started agent.
    for (var i = 0; i < 4 && controller.selected == null; i++) {
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(controller.selected?.session, startsWith('preview-session-'));
    expect(find.text('Sign in to Claude on Genie'), findsNothing);
    await tearDownView(tester);
  });

  testWidgets('the sign-in card shows the link wait and can cancel', (
    tester,
  ) async {
    await setUpView(tester);
    gateway.openingStep = true;
    await openSheet(tester);
    await choose(tester, 'Claude');
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    await tapText(tester, 'Use SSO');
    expect(gateway.lastSignInKind, 'sso');
    expect(find.text('Getting the sign-in link…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('Opens claude.ai'), findsOneWidget);

    await tapText(tester, 'Cancel');
    await tester.pumpAndSettle();
    expect(gateway.signInCancels, 1);
    expect(
      find.text(
        'Sign-in stopped: it was canceled, or this phone disconnected while it waited.',
      ),
      findsOneWidget,
    );
    expect(find.text('Opens claude.ai'), findsNothing);
    expect(find.text('Try again'), findsOneWidget);
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets('a sign-in asks to reconnect once the host is gone', (
    tester,
  ) async {
    await setUpView(tester);
    await openSheet(tester);
    await choose(tester, 'Claude');
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    await tapText(tester, 'Claude subscription');
    await tester.pumpAndSettle();
    expect(find.text('Opens claude.ai'), findsOneWidget);

    gateway.genieOnline = false;
    await emit(tester);
    expect(find.text('Opens claude.ai'), findsNothing);
    expect(find.text('Sign in to finish starting the agent.'), findsNothing);
    expect(
      find.text('Reconnect to this host to check the sign-in.'),
      findsOneWidget,
    );
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets('a device sign-in shows the code to confirm and waits', (
    tester,
  ) async {
    await setUpView(tester);
    gateway.profiles = const [
      LaunchProfile(
        host: 'genie-preview',
        id: 'codex-oauth',
        name: 'Codex',
        provider: 'Codex',
        revision: 1,
        auth: ['oauth'],
      ),
    ];
    await emit(tester);
    await openSheet(tester);
    await choose(tester, 'Codex');
    expect(
      find.text('Your ChatGPT account, signed in on the host'),
      findsOneWidget,
    );
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    expect(find.text('Sign in to Codex on Genie'), findsOneWidget);
    expect(find.text('Opens auth.openai.com'), findsOneWidget);
    expect(find.text('WXYZ-1234'), findsOneWidget);
    expect(find.text('Confirm this code on the page'), findsOneWidget);
    expect(find.byKey(const ValueKey('sign-in-code')), findsNothing);
    // Waiting on the person outlasts the sheet's six ordinary checks.
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
    }
    expect(find.text('WXYZ-1234'), findsOneWidget);
    expect(find.text('Check launch'), findsNothing);
    gateway.deviceConfirmed = true;
    for (var i = 0; i < 4 && controller.selected == null; i++) {
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(controller.selected?.session, startsWith('preview-session-'));
    await tearDownView(tester);
  });

  Future<void> openChat(WidgetTester tester, AgentTarget target) async {
    await controller.selectConversation(target);
    await tester.pumpWidget(
      MaterialApp(
        theme: astationTheme(),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: controller,
            builder: (context, _) => ConversationPane(
              key: ValueKey(controller.selected),
              controller: controller,
              target: controller.selected!,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('the model chip switches models for sessions that offer them', (
    tester,
  ) async {
    await setUpView(tester);
    await openChat(tester, PreviewGateway.codex);
    expect(find.byKey(const ValueKey('model-chip')), findsNothing);

    await openChat(tester, PreviewGateway.claude);
    final chip = find.byKey(const ValueKey('model-chip'));
    expect(
      find.descendant(of: chip, matching: find.text('Sonnet (latest)')),
      findsOne,
    );
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Sonnet (latest)'),
        matching: find.byIcon(Icons.check),
      ),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(ListTile, 'Opus (latest)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(gateway.lastSetModel, 'opus');
    // A short note under the page title, not a toast at the bottom.
    final note = find.text('Switched to Opus (latest)');
    expect(note, findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.getRect(note).top, greaterThan(tester.getRect(chip).bottom));
    expect(
      tester.getRect(note).top,
      lessThan(tester.getRect(chip).bottom + 60),
    );

    // Switching again while it shows replaces it instead of queueing.
    await tester.tap(chip);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(note, findsOneWidget);
    await tester.tap(find.widgetWithText(ListTile, 'Sonnet (latest)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Switched to Sonnet (latest)'), findsOneWidget);
    expect(note, findsNothing);
    // Brief: gone within about 2 s.
    await tester.pump(const Duration(milliseconds: 2100));
    await tester.pump();
    expect(find.byKey(const ValueKey('note')), findsNothing);
    await tester.tap(chip);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Opus (latest)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.descendant(of: chip, matching: find.text('Opus (latest)')),
      findsOne,
    );

    gateway.claudeActivity = AgentActivity.working;
    await emit(tester);
    expect(tester.widget<ActionChip>(chip).onPressed, isNull);
    expect(find.byTooltip('Busy'), findsOneWidget);
    await tester.tap(chip, warnIfMissed: false);
    await tester.pump();
    expect(find.widgetWithText(ListTile, 'Sonnet (latest)'), findsNothing);
    expect(gateway.commandCount, 3);
    await tearDownView(tester);
  });

  testWidgets('a signed-out session shows a banner above the composer', (
    tester,
  ) async {
    await setUpView(tester);
    await openChat(tester, PreviewGateway.claude);
    expect(find.text("Claude isn't signed in on this host."), findsNothing);
    gateway.claudeSignInNeeded = true;
    await emit(tester);
    final banner = find.text("Claude isn't signed in on this host.");
    expect(banner, findsOneWidget);
    expect(
      tester.getRect(banner).bottom,
      lessThan(
        tester.getRect(find.byKey(const ValueKey('message-composer'))).top,
      ),
    );
    await tearDownView(tester);
  });

  testWidgets('three modes and the sign-in card fit a narrow phone', (
    tester,
  ) async {
    await setUpView(tester);
    tester.view.physicalSize = const Size(320, 900);
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    gateway.profiles = const [
      LaunchProfile(
        host: 'genie-preview',
        id: 'claude-all',
        name: 'Claude',
        provider: 'Claude',
        revision: 1,
        auth: ['oauth', 'env', 'none'],
        model: 'sonnet',
        models: ['sonnet', 'opus', 'opus[1m]', 'haiku'],
      ),
    ];
    await emit(tester);
    await openSheet(tester);
    await choose(tester, 'Claude');
    expect(find.text('Host setup'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    expect(find.text('Anthropic Console'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tapText(tester, 'Claude subscription');
    await tester.pumpAndSettle();
    expect(find.text('Opens claude.ai'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets('sign-in rows and model names stay on one line on an iPhone', (
    tester,
  ) async {
    await setUpView(tester);
    tester.view.physicalSize = const Size(402, 874);
    gateway.profiles = const [
      LaunchProfile(
        host: 'genie-preview',
        id: 'auth-test',
        name: 'Claude',
        provider: 'Claude',
        revision: 2,
        auth: ['oauth', 'env', 'none'],
        model: 'claude-sonnet-5-5',
        models: ['claude-sonnet-5-5', 'claude-opus-5-5', 'claude-haiku-5-5'],
      ),
    ];
    await emit(tester);
    await openSheet(tester);
    await choose(tester, 'Claude');
    int lines(String text) {
      final paragraph = tester.renderObject<RenderParagraph>(find.text(text));
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: text.length),
      );
      return boxes.map((box) => box.top.round()).toSet().length;
    }

    for (final title in [
      'Claude sign-in',
      'API key',
      'Host setup',
      'Sonnet 5.5',
      'Opus 5.5',
      'Haiku 5.5',
    ]) {
      expect(lines(title), 1, reason: title);
    }
    expect(find.text('claude-sonnet-5-5'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets('Create agent scrolls the sheet down to the launch progress', (
    tester,
  ) async {
    await setUpView(tester);
    tester.view.physicalSize = const Size(402, 700);
    gateway.profiles = const [
      LaunchProfile(
        host: 'genie-preview',
        id: 'auth-test',
        name: 'Claude',
        provider: 'Claude',
        revision: 2,
        auth: ['oauth', 'env', 'none'],
        model: 'claude-sonnet-5-5',
        models: ['claude-sonnet-5-5', 'claude-opus-5-5', 'claude-haiku-5-5'],
      ),
    ];
    await emit(tester);
    await openSheet(tester);
    await choose(tester, 'Claude');
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    final sheet = tester
        .widgetList<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .singleWhere((view) => view.controller != null);
    final position = sheet.controller!.position;
    expect(position.maxScrollExtent, greaterThan(0));
    expect(position.pixels, position.maxScrollExtent);
    expect(
      tester.getRect(find.text('Anthropic Console')).bottom,
      lessThanOrEqualTo(700),
    );
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets(
    'a poll keeps the sign-in usable and a late answer undoes nothing',
    (tester) async {
      await setUpView(tester);
      await openSheet(tester);
      await choose(tester, 'Claude');
      await tapText(tester, 'Create agent');
      await tester.pumpAndSettle();
      await tapText(tester, 'Claude subscription');
      await tester.pumpAndSettle();
      expect(find.text('Opens claude.ai'), findsOneWidget);

      // Only the replies themselves: a journal that has caught up would
      // mend an undone step anyway.
      gateway.journalLaunch = false;
      final gate = gateway.queryGate = Completer<void>();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(controller.busy, isFalse);
      final open = find.ancestor(
        of: find.text('Open sign-in page'),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      );
      expect(tester.widget<ButtonStyleButton>(open).onPressed, isNotNull);

      await tester.enterText(
        find.byKey(const ValueKey('sign-in-code')),
        'fake-code',
      );
      await tester.pump();
      await tapText(tester, 'Continue');
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Checking sign-in…'), findsOneWidget);

      // The poll sent before Continue answers now, with the code step.
      gateway.queryGate = null;
      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Checking sign-in…'), findsOneWidget);
      expect(find.byKey(const ValueKey('sign-in-code')), findsNothing);
      await closeSheet(tester);
      await tearDownView(tester);
    },
  );

  testWidgets('a new launch step never pulls the sheet from under a finger', (
    tester,
  ) async {
    await setUpView(tester);
    tester.view.physicalSize = const Size(402, 700);
    gateway.openingStep = true;
    await openSheet(tester);
    await choose(tester, 'Claude');
    await tapText(tester, 'Create agent');
    await tester.pumpAndSettle();
    await tapText(tester, 'Use SSO');
    expect(find.text('Getting the sign-in link…'), findsOneWidget);
    final finger = await tester.startGesture(
      tester.getCenter(find.text('Getting the sign-in link…')),
    );
    final sheet = tester
        .widgetList<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .singleWhere((view) => view.controller != null);
    final position = sheet.controller!.position;
    final before = position.pixels;
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('Opens claude.ai'), findsOneWidget);
    expect(position.pixels, before);
    expect(position.maxScrollExtent, greaterThan(before));
    await finger.up();
    await tester.pumpAndSettle();
    await closeSheet(tester);
    await tearDownView(tester);
  });

  testWidgets('a long model name fits the chat header on a narrow phone', (
    tester,
  ) async {
    await setUpView(tester);
    tester.view.physicalSize = const Size(320, 640);
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    gateway.claudeModel = 'claude-opus-4-1-20250805[1m]';
    await emit(tester);
    await openChat(tester, PreviewGateway.claude);
    expect(find.byKey(const ValueKey('model-chip')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tearDownView(tester);
  });
}
