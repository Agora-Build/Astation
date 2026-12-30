import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_widgets.dart';
import 'package:astation_mobile/src/agent_request.dart';
import 'package:astation_mobile/src/agent_tool.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/mcp_server.dart';
import 'package:astation_mobile/src/session_access.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch, tapTab;
import 'support/agent_tools_data.dart';

const _agora = AccountConnection(
  id: 'agora',
  source: 'Agora Console',
  service: 'Agora',
  only: {'a1'},
  items: [
    ConnectionItem(
      id: 'a1',
      name: 'Astation dev',
      ref: 'Agora:Astation dev',
      places: [ConnectionPlace.global],
    ),
  ],
);
const _search = McpServer(
  ref: 'MCP:Search',
  name: 'Search',
  url: 'https://search.example.com/mcp',
  keys: [McpKey(McpKeyKind.header, 'X-Team'), McpKey(McpKeyKind.query, '')],
);

ManagerGateway _gateway([
  List<McpServer> servers = const [github, playwright],
]) => managerPhone()
  ..connections = const [_agora]
  ..servers = [...servers];

Future<void> _open(WidgetTester tester, ManagerGateway gateway) =>
    openAccountPage(tester, gateway, 'Connections');

Finder _switch(McpServer server) => find.descendant(
  of: byKey('switch-${server.ref}'),
  matching: find.byType(CupertinoSwitch),
);

Finder _in(String key, String text) =>
    find.descendant(of: byKey(key), matching: find.text(text));

bool _canSave(WidgetTester tester) =>
    tester.widget<FilledButton>(byKey('sheet-save')).onPressed != null;

/// What the last change sent.
Map<String, Object?> _sent(ManagerGateway gateway) =>
    gateway.serverChanges.last.$2;

const _authorization = {'kind': 'header', 'name': 'Authorization'};
const _everywhere = [
  {'scope': 'global'},
];

void main() {
  group('a command on one line', () {
    test('is split at spaces, and quotes keep theirs', () {
      const lines = {
        'npx @playwright/mcp': ['npx', '@playwright/mcp'],
        '  uvx   server  ': ['uvx', 'server'],
        'run "two words" \'and "more"\'': ['run', 'two words', 'and "more"'],
        'run --name="a b"c \'d\'"e"': ['run', '--name=a bc', 'de'],
        'run "" \'\'': ['run', '', ''],
        r'run $HOME ~ *.js a\ b': ['run', r'$HOME', '~', '*.js', r'a\', 'b'],
        'run "声 🙂"': ['run', '声 🙂'],
        '': <String>[],
      };
      for (final MapEntry(key: line, value: words) in lines.entries) {
        expect(CommandLine.split(line), words, reason: line);
      }
      expect(CommandLine.split('run "open'), isNull);
      expect(CommandLine.split("run it's"), isNull);
    });

    test('is shown so that it splits into the same words', () {
      expect(
        CommandLine.join(['npx', '-y', '@example/files']),
        'npx -y @example/files',
      );
      expect(CommandLine.join(['run', 'a b', '']), 'run "a b" ""');
      for (final words in [
        ['a b', "it's", '"', '"quoted"', '''both ' and " here''', ''],
        ['tab\there', r'\', r'$X', 'line\nbreak'],
      ]) {
        expect(CommandLine.split(CommandLine.join(words)), words);
      }
    });
  });

  test('a server is read as the phone gives it, and nothing else', () {
    final json = {
      'ref': 'MCP:GitHub',
      'name': 'GitHub',
      'on': true,
      'places': [
        {'scope': 'group', 'id': 'p1'},
      ],
      'url': 'https://api.example.com/mcp/',
      'args': <String>[],
      'keys': [_authorization],
    };
    expect(McpServer.fromJson(json), github);
    // With no new values every key stays, and none has a value to send.
    expect(github.toJson(), json);
    for (final bad in [
      {...json, 'ref': ''},
      {...json, 'url': null},
      {...json, 'command': 'npx'},
      {
        ...json,
        'keys': [
          {'kind': 'cookie', 'name': 'a'},
        ],
      },
      {
        ...json,
        'args': [1],
      },
    ]) {
      expect(() => McpServer.fromJson(bad), throwsFormatException);
    }
  });

  test('no value is ever in what is printed', () {
    const key = McpKeyEdit(McpKey(McpKeyKind.header, 'X-Key'), 'not-a-key');
    const pasted = PastedServer(name: 'a', keys: [key]);
    expect('$key $pasted', isNot(contains('not-a-key')));
  });

  test('each refusal has its words', () {
    String words(String code, [String? member, String? name]) =>
        McpRules.refusal((code: code, member: member, name: name));
    expect(
      words('placeholder', 'headers', 'Authorization'),
      r'Put the key itself in place of ${…}: headers › Authorization.',
    );
    expect(
      words('placeholder', 'url'),
      r'Put the key itself in place of ${…}: url.',
    );
    expect(words('name_twice'), 'Another server has this name.');
    expect(words('member', 'cwd'), contains('“cwd”'));
    expect(words('member', '𝒙' * 5000), contains('“${'𝒙' * 40}…”'));
    // An empty address is refused as its length.
    expect(words('length', 'url'), McpRules.badAddress);
    expect(words('length', 'headers'), McpRules.tooLong);
    for (final code in [
      'name', 'address', 'url', 'command', 'args', 'headers', 'query', 'env',
      'sse', 'not_object', 'size', 'json', 'servers', //
    ]) {
      expect(words(code), isNot(McpRules.unsaved), reason: code);
    }
    expect(words('new_one'), McpRules.unsaved);
  });

  test('an agent’s request names a server as one', () {
    AgentRequest request(String ref) => AgentRequest(
      id: '1',
      kind: AgentRequestKind.connection,
      ref: ref,
      why: 'Read issues',
      host: genie,
      session: 's',
    );
    expect(request('MCP:GitHub').asks, 'Asks for MCP server GitHub');
    expect(request('Agora:Dev').asks, 'Asks for Agora:Dev');
    final review = AgentRequestReview(
      request('MCP:GitHub'),
      const [portal],
      const {genie: 'Genie'},
    );
    expect(review.title, 'Let agents use MCP server GitHub?');
    // A session that runs already never gets it.
    expect(review.choices.map((choice) => choice.answer), [
      AgentAnswer.host,
      AgentAnswer.global,
    ]);
    expect(review.initial, isNull);
    expect(
      review.hint,
      'Every agent you start there afterwards gets it, until you remove it.',
    );
    const access = SessionAccess(id: '1', name: 'MCP:GitHub', host: genie);
    expect(
      access.removed(const {genie: 'Genie'}),
      'Genie can’t use MCP server GitHub any more.',
    );
  });

  test('the phone reads and saves them over its channel', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('build.agora.astation/mobile.v1');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'mcpServers' => {
          'revision': '4',
          'servers': [github.toJson()],
        },
        'readMcpSettings' => {
          'servers': [
            {
              'name': 'sentry',
              'nameRefusal': 'name',
              'command': 'npx',
              'args': ['-y'],
              'keys': [
                {'kind': 'variable', 'name': 'KEY', 'value': 'not-a-key'},
              ],
            },
            {
              'name': 'old',
              'args': <String>[],
              'keys': <Object>[],
              'refusal': {'code': 'sse'},
            },
          ],
        },
        'saveMcpServer' => throw PlatformException(
          code: 'mcp_refused',
          details: {'code': 'url'},
        ),
        _ => null,
      };
    });
    const gateway = NativeGateway();
    final read = await gateway.mcpServers('c', 'a');
    expect(read.servers, [github]);
    expect(read.revision, '4');

    await expectLater(
      gateway.saveMcpServer(
        'c',
        'a',
        github,
        '4',
        keys: const [
          McpKeyEdit(McpKey(McpKeyKind.header, 'Authorization'), 'not-a-key'),
        ],
      ),
      throwsA(
        isA<GatewayFailure>()
            .having((failure) => failure.code, 'code', 'mcp_refused')
            .having((failure) => failure.message, 'text', McpRules.badAddress),
      ),
    );
    expect((calls.last.arguments as Map)['server'], {
      ...github.toJson(),
      'keys': [
        {..._authorization, 'value': 'not-a-key'},
      ],
    });

    await gateway.changeMcpKey(
      'c',
      'a',
      github,
      const McpKeyEdit(McpKey(McpKeyKind.header, 'Authorization'), 'not-a-key'),
      '4',
    );
    expect(calls.last.arguments, {
      'context': 'c',
      'account': 'a',
      'revision': '4',
      'ref': 'MCP:GitHub',
      ..._authorization,
      'value': 'not-a-key',
    });
    await gateway.deleteMcpServer('c', 'a', github, '4');
    expect(calls.last.arguments, containsPair('ref', 'MCP:GitHub'));

    final pasted = await gateway.readMcpSettings('{}');
    expect(pasted.refusal, isNull);
    final [sentry, old] = pasted.servers;
    expect(sentry.nameRefusal, 'name');
    expect(sentry.keys.single.value, 'not-a-key');
    expect(old.refusal!.code, 'sse');
  });

  group('in Connections', () {
    testWidgets('each server says what it is and for whom', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      expect(find.text('Services your agents can use.'), findsOneWidget);
      expect(find.text('Astation dev'), findsOneWidget);
      const row = 'server-MCP:GitHub';
      expect(_in(row, 'Web address · has a key'), findsOneWidget);
      expect(_in(row, 'For Portal'), findsOneWidget);
      const other = 'server-MCP:Playwright';
      expect(_in(other, 'Runs on the host · no key'), findsOneWidget);
      expect(_in(other, 'For Genie'), findsOneWidget);
      expect(find.text(McpRules.hint), findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('they are there while Agora can’t be read', (tester) async {
      final gateway = _gateway(const [])
        ..connectionReadFailure = 'Agora projects are unavailable.';
      await _open(tester, gateway);
      expect(find.text('Agora projects are unavailable.'), findsOneWidget);
      expect(find.text('None yet.'), findsOneWidget);
      await tapOn(tester, byKey('add-server'));
      expect(find.text('Add an MCP server'), findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('a read that failed says so and is tried again', (
      tester,
    ) async {
      final gateway = _gateway()..serverReadFailure = 'Station is away.';
      await _open(tester, gateway);
      expect(find.text('Astation dev'), findsOneWidget);
      expect(find.text('Station is away.'), findsOneWidget);
      gateway.serverReadFailure = null;
      await tapOn(tester, byKey('reload-servers'));
      expect(byKey('server-MCP:GitHub'), findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('a switch saves at once and keeps the keys', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tester.ensureVisible(_switch(github));
      await tester.pumpAndSettle();
      await tester.tap(_switch(github));
      await tester.pump();
      expect(tester.widget<CupertinoSwitch>(_switch(github)).value, isFalse);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('New agents no longer get GitHub.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(_sent(gateway), {...github.toJson(), 'on': false});

      // The page's own list was read again, so its next save isn't stale.
      expect(gateway.connectionRevision, 1);
      await tapOn(tester, byKey('choose-seen'));
      await tapOn(tester, byKey('see-agora-a1'));
      await tapSave(tester);
      expect(gateway.connections.single.only, isEmpty);
      await tester.pumpAndSettle();
      // And so were the servers after it.
      await tapOn(tester, _switch(github));
      expect(gateway.servers.first.on, isTrue);
      await gateway.dispose();
    });

    testWidgets('a server on the web is added with its key', (tester) async {
      final gateway = _gateway(const []);
      await _open(tester, gateway);
      await tapOn(tester, byKey('add-server'));
      expect(_canSave(tester), isFalse);
      await type(tester, 'server-name', ' GitHub ');
      await type(tester, 'server-address', 'https://api.example.com/mcp?a=b');
      expect(_canSave(tester), isTrue);
      await type(tester, 'key-value-0', 'Bearer not-a-key');
      // A second header with no value is left out.
      await tapOn(tester, byKey('add-key'));
      await type(tester, 'key-name-1', 'X-Team');
      await tapSave(tester);
      expect(find.text(ToolRules.saved), findsOneWidget);
      await tester.pumpAndSettle();
      expect(_sent(gateway), {
        'name': 'GitHub',
        'on': true,
        'places': _everywhere,
        'url': 'https://api.example.com/mcp?a=b',
        'args': <String>[],
        'keys': [
          {..._authorization, 'value': 'Bearer not-a-key'},
        ],
      });
      expect(byKey('server-MCP:GitHub'), findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('a command is added with its variable, for one group', (
      tester,
    ) async {
      final gateway = _gateway(const []);
      await _open(tester, gateway);
      await tapOn(tester, byKey('add-server'));
      await tapOn(tester, find.text('Command'));
      expect(find.text(McpRules.commandNote), findsOneWidget);
      expect(find.text(McpRules.variableHint), findsOneWidget);
      await type(tester, 'server-name', 'Files');
      await type(tester, 'server-command', 'npx -y "@example/my files');
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(find.text(McpRules.openQuote), findsOneWidget);
      expect(gateway.serverChanges, isEmpty);
      await type(tester, 'server-command', 'npx -y "@example/my files"');
      await type(tester, 'key-name-0', 'FILES_KEY');
      await type(tester, 'key-value-0', 'not-a-key');
      await tapOn(tester, byKey('server-place'));
      await tapOn(tester, find.text('Group: Portal').last);
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(_sent(gateway), {
        'name': 'Files',
        'on': true,
        'places': [
          {'scope': 'group', 'id': 'p1'},
        ],
        'command': 'npx',
        'args': ['-y', '@example/my files'],
        'keys': [
          {'kind': 'variable', 'name': 'FILES_KEY', 'value': 'not-a-key'},
        ],
      });
      await gateway.dispose();
    });

    testWidgets('what the core refuses shows at its field', (tester) async {
      final gateway = _gateway()
        ..serverFailure = const GatewayFailure(
          GatewayFailure.mcpRefused,
          McpRules.nameTaken,
        );
      await _open(tester, gateway);
      await tapOn(tester, byKey('add-server'));
      await type(tester, 'server-name', 'git hub');
      await type(tester, 'server-address', 'http://example.com');
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(find.text(McpRules.nameTaken), findsOneWidget);
      expect(byKey('sheet-problem'), findsNothing);
      gateway.serverFailure = const GatewayFailure(
        GatewayFailure.mcpRefused,
        McpRules.badHeaders,
      );
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(byKey('sheet-problem')).data,
        McpRules.badHeaders,
      );
      await gateway.dispose();
    });

    testWidgets('a stored key stays until it is typed or removed', (
      tester,
    ) async {
      final gateway = _gateway(const [_search]);
      await _open(tester, gateway);
      await tapOn(tester, byKey('server-MCP:Search'));
      expect(find.text('Edit Search'), findsOneWidget);
      expect(find.text('In the address'), findsOneWidget);
      expect(find.text('Saved'), findsOneWidget);
      // Nothing changed yet.
      expect(_canSave(tester), isFalse);
      await type(tester, 'server-name', 'Search 2');
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(_sent(gateway), {
        ..._search.toJson(),
        'name': 'Search 2',
        'keys': [
          {'kind': 'query', 'name': ''},
          {'kind': 'header', 'name': 'X-Team'},
        ],
      });

      await tapOn(tester, byKey('server-MCP:Search 2'));
      await type(tester, 'key-value-0', 'not-a-key');
      await tester.tap(
        find.descendant(
          of: byKey('server-query'),
          matching: find.byTooltip('Remove key'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('In the address'), findsNothing);
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(_sent(gateway)['keys'], [
        {'kind': 'header', 'name': 'X-Team', 'value': 'not-a-key'},
      ]);
      await gateway.dispose();
    });

    testWidgets('a new address with its own key replaces the stored one', (
      tester,
    ) async {
      final gateway = _gateway(const [_search]);
      await _open(tester, gateway);
      await tapOn(tester, byKey('server-MCP:Search'));
      await type(tester, 'server-address', 'https://new.example.com/mcp?k=v');
      expect(find.text('In the address'), findsNothing);
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(_sent(gateway)['url'], 'https://new.example.com/mcp?k=v');
      expect(_sent(gateway)['keys'], [
        {'kind': 'header', 'name': 'X-Team'},
      ]);
      await gateway.dispose();
    });

    testWidgets('its access is ticked on a sheet, with a check', (
      tester,
    ) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tapOn(tester, byKey('server-MCP:GitHub'));
      await tapOn(tester, byKey('server-access'));
      expect(find.text('Access for GitHub'), findsOneWidget);
      expect(
        find.descendant(
          of: byKey('sheet-save').last,
          matching: find.text('Save with $deviceCheck'),
        ),
        findsOneWidget,
      );
      await tapOn(tester, byKey('access-group-p1'));
      await tapSave(tester);
      expect(find.text('Tick at least one place.'), findsOneWidget);
      await tapOn(tester, byKey('access-host-$genie'));
      await tapOn(tester, byKey('access-host-$truck'));
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(gateway.servers.first.places, const [
        ConnectionPlace.host(genie),
        ConnectionPlace.host(truck),
      ]);
      expect(_sent(gateway)['keys'], [_authorization]);
      // Back on the form, which shows both.
      expect(
        find.text('2 places now. Change them all under Access.'),
        findsOneWidget,
      );
      await gateway.dispose();
    });

    testWidgets('one is removed once asked', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tapOn(tester, byKey('server-MCP:GitHub'));
      await tapOn(tester, byKey('server-remove'));
      expect(find.text('Remove GitHub?'), findsOneWidget);
      expect(gateway.serverChanges, isEmpty);
      await tapSave(tester);
      expect(find.text('GitHub is removed.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(gateway.servers, [playwright]);
      await gateway.dispose();
    });

    testWidgets('what changed on another device is read again', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tapOn(tester, byKey('server-MCP:GitHub'));
      await type(tester, 'server-name', 'Mine');
      gateway.servers = [playwright];
      gateway.connectionRevision++;
      await tapSave(tester);
      expect(find.text(changedElsewhere), findsOneWidget);
      await tester.pumpAndSettle();
      expect(byKey('server-name'), findsNothing);
      expect(byKey('server-MCP:GitHub'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await gateway.dispose();
    });
  });

  group('pasted JSON', () {
    const sentry = PastedServer(
      name: 'sentry',
      url: 'https://mcp.example.com/sentry',
      keys: [
        McpKeyEdit(McpKey(McpKeyKind.header, 'Authorization'), 'not-a-key'),
        McpKeyEdit(McpKey(McpKeyKind.query, ''), 'team=a'),
      ],
    );

    Future<ManagerGateway> paste(
      WidgetTester tester,
      List<PastedServer> servers, [
      McpRefusal? refusal,
    ]) async {
      final gateway = _gateway(const [])
        ..pasted = (servers: servers, refusal: refusal);
      await _open(tester, gateway);
      await tapOn(tester, byKey('add-server'));
      await tapOn(tester, find.text('Paste JSON'));
      expect(_canSave(tester), isFalse);
      await type(tester, 'server-json', '{"sentry":{}}');
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(gateway.pastedTexts, ['{"sentry":{}}']);
      return gateway;
    }

    testWidgets('fills the right tab in', (tester) async {
      final gateway = await paste(tester, const [sentry]);
      expect(find.text('Sentry'), findsOneWidget);
      expect(find.text('https://mcp.example.com/sentry'), findsOneWidget);
      expect(find.text(McpRules.pastedKeyHint), findsOneWidget);
      expect(find.text('In the address'), findsOneWidget);
      // The value is dots.
      expect(gateway.serverChanges, isEmpty);
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(_sent(gateway), {
        'name': 'Sentry',
        'on': true,
        'places': _everywhere,
        'url': 'https://mcp.example.com/sentry?team=a',
        'args': <String>[],
        'keys': [
          {..._authorization, 'value': 'not-a-key'},
        ],
      });
      await gateway.dispose();
    });

    testWidgets('of several servers fills in the one that is picked', (
      tester,
    ) async {
      final gateway = await paste(tester, const [
        sentry,
        PastedServer(
          name: 'my.files',
          nameRefusal: 'name',
          command: 'npx',
          args: ['-y', 'my files'],
          keys: [McpKeyEdit(McpKey(McpKeyKind.variable, 'EMPTY'), '')],
        ),
        PastedServer(
          name: 'old',
          refusal: (code: 'sse', member: null, name: null),
        ),
      ]);
      expect(find.text(McpRules.pick), findsOneWidget);
      expect(find.text(McpRules.sse), findsOneWidget);
      await tapOn(tester, byKey('found-old'));
      expect(byKey('server-json'), findsOneWidget);
      await tapOn(tester, byKey('found-my.files'));
      expect(find.text('npx -y "my files"'), findsOneWidget);
      // It needs another name, and keeps the rest.
      expect(find.text(McpRules.badName), findsOneWidget);
      await type(tester, 'server-name', 'Files');
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(_sent(gateway)['command'], 'npx');
      expect(_sent(gateway)['keys'], [
        {'kind': 'variable', 'name': 'EMPTY', 'value': ''},
      ]);
      await gateway.dispose();
    });

    testWidgets('says what it can’t take', (tester) async {
      final gateway = await paste(tester, const [
        PastedServer(
          name: 'a',
          refusal: (
            code: 'placeholder',
            member: 'headers',
            name: 'Authorization',
          ),
        ),
      ]);
      Text problem() => tester.widget<Text>(byKey('sheet-problem'));
      expect(
        problem().data,
        r'Put the key itself in place of ${…}: headers › Authorization.',
      );
      gateway.pasted = (
        servers: const [],
        refusal: (code: 'json', member: null, name: null),
      );
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(problem().data, McpRules.notJson);
      await gateway.dispose();
    });
  });

  group('in Credentials', () {
    testWidgets('each key has a row, to change its value alone', (
      tester,
    ) async {
      final gateway = _gateway(const [github, playwright, _search]);
      await openAccountPage(tester, gateway, 'Credentials');
      const row = 'mcp-MCP:GitHub-header-Authorization';
      expect(_in(row, 'Authorization'), findsOneWidget);
      expect(_in(row, 'GitHub · header'), findsOneWidget);
      expect(
        _in('mcp-MCP:Search-query-', 'Search · in the address'),
        findsOneWidget,
      );
      // Another change on the page made what this part read old.
      gateway.connectionRevision++;
      await tapOn(tester, _in(row, 'Change value'));
      expect(_canSave(tester), isFalse);
      await type(tester, 'scoped-value', 'Bearer not-a-key');
      await tapSave(tester);
      expect(find.text('Value changed.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(gateway.serverChanges.single.$1, 'key');
      expect(_sent(gateway), {
        'ref': 'MCP:GitHub',
        ..._authorization,
        'value': 'Bearer not-a-key',
      });
      await gateway.dispose();
    });

    testWidgets('with no key there is no such part', (tester) async {
      final gateway = _gateway(const [playwright]);
      await openAccountPage(tester, gateway, 'Credentials');
      expect(find.text('MCP servers'), findsNothing);
      await gateway.dispose();
    });
  });

  testWidgets('every page and form fits a small phone with large text', (
    tester,
  ) async {
    // The test font is wider than any real one.
    for (final font in ['PlexSans', 'PlexSerif', 'PlexMono']) {
      await (FontLoader(
        font,
      )..addFont(rootBundle.load('assets/fonts/$font.ttf'))).load();
    }
    final gateway = _gateway(const [github, playwright, _search])
      ..tools = const AgentTools(revision: '0', entries: [...builtIn, gh]);
    await launch(tester, gateway, null, size: const Size(320, 568), scale: 1.6);
    await tapTab(tester, 'Account');
    await tapOn(tester, find.text('Agent Tools'));
    for (final row in ['tool-my-0123456789ab', 'add-tool']) {
      await tapOn(tester, byKey(row));
      await tapOn(tester, byKey('sheet-cancel'));
    }
    await tapOn(tester, byKey('agent-tools-back'));
    await tapOn(tester, find.text('Connections'));
    for (final row in ['server-MCP:Search', 'server-MCP:Playwright']) {
      await tapOn(tester, byKey(row));
      await tapOn(tester, byKey('sheet-cancel'));
    }
    await tapOn(tester, byKey('connections-back'));
    await tapOn(tester, find.text('Credentials'));
    await tester.ensureVisible(byKey('mcp-MCP:Search-query-'));
    expect(tester.takeException(), isNull);
    await gateway.dispose();
  });
}
