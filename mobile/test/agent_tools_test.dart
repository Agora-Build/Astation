import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_widgets.dart';
import 'package:astation_mobile/src/agent_tool.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, controllerOf;
import 'support/agent_tools_data.dart';

const _hosts = {genie: 'Genie', truck: 'Truck'};
const _all = AgentTools(
  revision: '0',
  version: 2,
  entries: [...builtIn, gh],
  hosts: {
    truck: (version: 2, missing: {}),
    genie: (version: 2, missing: {'dialf', 'audictl'}),
  },
);

AgentTools _tools(Map<String, HostTools> hosts) =>
    AgentTools(revision: '0', version: 2, entries: _all.entries, hosts: hosts);

ManagerGateway _gateway([AgentTools tools = _all]) =>
    managerPhone()..tools = tools;

Future<void> _open(WidgetTester tester, ManagerGateway gateway) =>
    openAccountPage(tester, gateway, 'Agent Tools');

Finder _switch(AgentTool tool) => find.descendant(
  of: byKey('switch-${tool.id}'),
  matching: find.byType(CupertinoSwitch),
);

Finder _in(AgentTool tool, String text) =>
    find.descendant(of: byKey('tool-${tool.id}'), matching: find.text(text));

bool _enabled(WidgetTester tester, String key) =>
    tester.widget<ButtonStyleButton>(byKey(key)).onPressed != null;

void main() {
  group('an entry', () {
    test('is read as the phone gives it, and nothing else', () {
      final json = {
        'id': 'my-0123456789ab',
        'kind': 'tool',
        'builtIn': false,
        'textChanged': false,
        'on': true,
        'places': [
          {'scope': 'group', 'id': 'p1'},
        ],
        'name': gh.name,
        'command': 'gh',
        'text': gh.text,
      };
      expect(AgentTool.fromJson(json), gh);
      for (final bad in [
        {...json, 'kind': 'other'},
        {...json, 'on': null},
        {...json, 'places': null},
        {...json, 'text': 7},
        {...json, 'id': ''},
      ]) {
        expect(() => AgentTool.fromJson(bad), throwsFormatException);
      }
    });

    test('of Atem’s is saved with its words only while they are changed', () {
      const places = [
        {'scope': 'global'},
      ];
      expect(dialf.toJson(), {
        'id': 'dialf',
        'kind': 'tool',
        'on': false,
        'places': places,
      });
      final changed = dialf.told('Use dialf.');
      expect(changed.toJson()['text'], 'Use dialf.');
      expect(changed.toJson(), isNot(contains('name')));
      expect(changed.told(null).toJson(), dialf.toJson());
      expect(gh.toJson(), containsPair('name', gh.name));
      expect(gh.toJson(), containsPair('command', 'gh'));
      expect(gh.toJson(), containsPair('text', gh.text));
    });

    test('of the owner’s gets an ID of its own', () {
      final one = AgentTool.own(
        kind: ToolKind.rule,
        name: ' One agent merges ',
        text: ' Only Truck merges. ',
      );
      expect(one.id, matches(RegExp(r'^my-[0-9a-f]{12}$')));
      expect(one.id, isNot(AgentTool.newId()));
      expect(one.toJson(), {
        'id': one.id,
        'kind': 'rule',
        'on': true,
        'places': [
          {'scope': 'global'},
        ],
        'name': 'One agent merges',
        'text': 'Only Truck merges.',
      });
    });
  });

  test('a row says where the program is, of what the hosts say', () {
    String? line(AgentTool tool, Map<String, HostTools> hosts) =>
        ToolRules.line(tool, _tools(hosts), const [portal], _hosts);
    const has = (version: 2, missing: <String>{});
    const hasNot = (version: 2, missing: {'dialf', 'my-0123456789ab'});
    const old = (version: 1, missing: <String>{});

    // Atem does it itself, so it is everywhere.
    expect(line(files, const {}), 'On all your hosts');
    expect(line(dialf, const {truck: has, genie: has}), 'On all your hosts');
    expect(line(dialf, const {truck: has, genie: hasNot}), 'Only on Truck');
    expect(line(dialf, const {truck: has}), 'On Truck');
    expect(
      line(dialf, const {truck: hasNot, genie: hasNot}),
      'Not on your hosts yet',
    );
    expect(line(dialf, const {genie: hasNot}), 'Not on Genie yet');
    expect(line(dialf, const {}), isNull);
    // A host that isn't paired any more says nothing.
    expect(line(dialf, const {'gone': has}), isNull);

    // A host looks for the owner's own once it has read the list it is in.
    expect(line(dialf, const {truck: old, genie: old}), 'On all your hosts');
    expect(
      line(gh, const {truck: old, genie: old}),
      'Atem is looking for it on your hosts.',
    );
    expect(line(gh, const {truck: has, genie: old}), 'On Truck');
    expect(line(gh, const {}), isNull);

    expect(line(review, const {}), 'For Every host');
    expect(
      line(
        review.copyWith(
          places: const [
            ConnectionPlace.host(genie),
            ConnectionPlace.group('p1'),
          ],
        ),
        const {},
      ),
      'For Portal, Genie',
    );
    expect(
      ToolRules.told(dialf, _all, _hosts),
      'Only on Truck. This is what Atem tells an agent when it starts.',
    );
  });

  test('each refusal has its words', () {
    String words(String code, [ToolKind? kind, int? index]) =>
        ToolRules.refusal(
          (code: code, kind: kind, index: index),
          [
            ..._all.entries,
            AgentTool.own(kind: ToolKind.tool, name: 'n' * 65, text: 't'),
          ],
        );
    expect(words('command', ToolKind.tool, 4), ToolRules.badCommand);
    expect(words('text', ToolKind.tool, 4), 'Up to 300 characters.');
    expect(words('text', ToolKind.rule, 0), 'Up to 1,000 characters.');
    expect(words('total'), startsWith('The texts of all that is ticked'));
    expect(
      words('count', ToolKind.tool),
      'There can be 32 tools and 32 rules.',
    );
    expect(
      words('name', ToolKind.tool, 5),
      'Use a name of up to 64 characters.',
    );
    expect(
      words('name', ToolKind.tool, 4),
      'Use a name on one line, with no control characters.',
    );
    expect(words('unknown_id', ToolKind.tool, 9), ToolRules.unsaved);
  });

  test('the phone reads and saves them over its channel', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('build.agora.astation/mobile.v1');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Object? sent;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'saveAgentTools') {
        sent = call.arguments;
        throw PlatformException(
          code: 'tools_refused',
          details: {'code': 'command', 'kind': 'tool', 'index': 1},
        );
      }
      expect(call.method, 'agentTools');
      return {
        'revision': '7',
        'version': 2,
        'needsUpdate': false,
        'entries': [
          {
            'id': 'files',
            'kind': 'tool',
            'builtIn': true,
            'textChanged': false,
            'on': true,
            'places': [
              {'scope': 'global'},
            ],
            'name': files.name,
            'text': files.text,
          },
        ],
        'hosts': {
          truck: {
            'version': 2,
            'missing': ['dialf'],
          },
        },
      };
    });
    final read = await const NativeGateway().agentTools('c', 'a');
    expect(read.entries, [files]);
    expect(read.revision, '7');
    expect(read.hosts[truck]!.version, 2);
    expect(read.hosts[truck]!.missing, {'dialf'});

    await expectLater(
      const NativeGateway().saveAgentTools('c', 'a', [files, gh], '7'),
      throwsA(
        isA<GatewayFailure>()
            .having((failure) => failure.code, 'code', 'tools_refused')
            .having((failure) => failure.message, 'text', ToolRules.badCommand),
      ),
    );
    expect(sent, {
      'context': 'c',
      'account': 'a',
      'revision': '7',
      'entries': [files.toJson(), gh.toJson()],
    });
  });

  group('the page', () {
    testWidgets('shows both parts, in the owner’s words', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      expect(
        find.text('What your agents know from the start.'),
        findsOneWidget,
      );
      expect(find.text('ON YOUR HOSTS'), findsOneWidget);
      expect(find.text('WORKING TOGETHER'), findsOneWidget);
      expect(
        _in(files, 'Agents show you a page, picture or folder as a link.'),
        findsOneWidget,
      );
      expect(_in(dialf, 'Only on Truck'), findsOneWidget);
      expect(_in(gh, gh.text!), findsOneWidget);
      expect(_in(review, 'For Every host'), findsOneWidget);
      expect(tester.widget<CupertinoSwitch>(_switch(files)).value, isTrue);
      expect(tester.widget<CupertinoSwitch>(_switch(dialf)).value, isFalse);
      await gateway.dispose();
    });

    testWidgets('a switch saves at once, one after another', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tester.ensureVisible(_switch(audictl));
      await tester.pumpAndSettle();
      // The second is tapped before the first is saved.
      await tester.tap(_switch(dialf));
      await tester.tap(_switch(audictl));
      await tester.pump();
      expect(tester.widget<CupertinoSwitch>(_switch(dialf)).value, isTrue);
      expect(tester.widget<CupertinoSwitch>(_switch(audictl)).value, isTrue);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('New agents get Audio devices.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(gateway.toolSaves, hasLength(2));
      expect(gateway.tools.entries, [
        for (final tool in _all.entries)
          tool == dialf || tool == audictl ? tool.copyWith(on: true) : tool,
      ]);
      await gateway.dispose();
    });

    testWidgets('a switch goes back when it isn’t saved', (tester) async {
      final gateway = _gateway()
        ..toolFailure = const GatewayFailure(
          GatewayFailure.toolsRefused,
          ToolRules.tooLong,
        );
      await _open(tester, gateway);
      await tester.tap(_switch(dialf));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text(ToolRules.tooLong), findsOneWidget);
      expect(tester.widget<CupertinoSwitch>(_switch(dialf)).value, isFalse);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await gateway.dispose();
    });

    testWidgets('what changed on another device is read again', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      gateway.tools = AgentTools(
        revision: 'theirs',
        version: 3,
        entries: [review, files.copyWith(on: false), memory, dialf, audictl],
      );
      await tapOn(tester, byKey('tool-dialf'));
      await type(tester, 'tool-text', 'Use dialf.');
      await tapSave(tester);
      expect(find.text(changedElsewhere), findsOneWidget);
      await tester.pumpAndSettle();
      // The sheet closed, and nothing of theirs is lost.
      expect(byKey('tool-text'), findsNothing);
      expect(tester.widget<CupertinoSwitch>(_switch(files)).value, isFalse);
      expect(gateway.tools.revision, 'theirs');
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await gateway.dispose();
    });

    testWidgets('new words are saved, and put back', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tapOn(tester, byKey('tool-dialf'));
      expect(byKey('tool-remove'), findsNothing);
      expect(byKey('tool-original'), findsNothing);
      expect(find.text('Save with $deviceCheck'), findsOneWidget);
      // Nothing changed yet.
      expect(_enabled(tester, 'sheet-save'), isFalse);
      await type(tester, 'tool-text', 'Use dialf.\nAsk first. ');
      await tapSave(tester);
      expect(find.text(ToolRules.saved), findsOneWidget);
      await tester.pumpAndSettle();
      expect(
        gateway.toolSaves.single[3].toJson()['text'],
        'Use dialf.\nAsk first.',
      );

      await tapOn(tester, byKey('tool-dialf'));
      await tapOn(tester, byKey('tool-original'));
      expect(gateway.toolSaves.last[3].toJson(), dialf.toJson());
      await gateway.dispose();
    });

    testWidgets('the one Atem writes has no text to change', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tapOn(tester, byKey('tool-memory'));
      expect(find.text(ToolRules.written), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(byKey('sheet-save'), findsNothing);
      expect(byKey('tool-access'), findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('access saves at once and needs a place', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tapOn(tester, byKey('tool-dialf'));
      await type(tester, 'tool-text', 'Half written');
      await tapOn(tester, byKey('tool-access'));
      expect(find.text('Access for Phone control'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Save'), findsOneWidget);
      await tapOn(tester, byKey('access-global-'));
      await tapSave(tester);
      expect(find.text('Tick at least one place.'), findsOneWidget);
      expect(gateway.toolSaves, isEmpty);
      await tapOn(tester, byKey('access-group-p1'));
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(gateway.toolSaves.single[3].places, const [
        ConnectionPlace.group('p1'),
      ]);
      // Its sheet is still there with what was typed, and shows the place.
      expect(find.text('Half written'), findsOneWidget);
      expect(find.text('Group: Portal'), findsOneWidget);
      await tapSave(tester);
      await tester.pumpAndSettle();
      expect(gateway.toolSaves.last[3].text, 'Half written');
      expect(gateway.toolSaves.last[3].places, const [
        ConnectionPlace.group('p1'),
      ]);
      await gateway.dispose();
    });

    testWidgets('a tool is added once its fields are filled', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tapOn(tester, byKey('add-tool'));
      expect(
        find.text('A program that is on one of your hosts already.'),
        findsOneWidget,
      );
      await type(tester, 'tool-name', 'Kubernetes');
      await type(tester, 'tool-command', 'kubectl get');
      expect(_enabled(tester, 'sheet-save'), isFalse);
      await type(tester, 'tool-text', 'For clusters, use kubectl.');
      gateway.toolFailure = const GatewayFailure(
        GatewayFailure.toolsRefused,
        ToolRules.badCommand,
      );
      await tapSave(tester);
      await tester.pumpAndSettle();
      // The words are at the field they are about, and only there.
      expect(find.text(ToolRules.badCommand), findsOneWidget);
      expect(byKey('sheet-problem'), findsNothing);
      gateway.toolFailure = null;
      await type(tester, 'tool-command', 'kubectl');
      expect(find.text(ToolRules.badCommand), findsNothing);
      await tapSave(tester);
      await tester.pumpAndSettle();
      final added = gateway.tools.entries.last;
      expect(gateway.tools.entries, [..._all.entries, added]);
      expect(added.command, 'kubectl');
      expect(added.places, const [ConnectionPlace.global]);
      expect(added.on, isTrue);
      expect(
        _in(added, 'Atem is looking for it on your hosts.'),
        findsOneWidget,
      );
      await gateway.dispose();
    });

    testWidgets('a rule is added, and removed once asked', (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await tapOn(tester, byKey('add-rule'));
      expect(byKey('tool-command'), findsNothing);
      await type(tester, 'tool-name', 'One agent merges');
      await type(tester, 'tool-text', 'Only the agent on Truck merges.');
      await tapSave(tester);
      await tester.pumpAndSettle();
      final rule = gateway.tools.entries.last;
      expect(rule.kind, ToolKind.rule);
      expect(rule.command, isNull);

      await tapOn(tester, byKey('tool-${rule.id}'));
      await tapOn(tester, byKey('tool-remove'));
      expect(find.text('Remove One agent merges?'), findsOneWidget);
      expect(gateway.toolSaves, hasLength(1));
      await tapSave(tester);
      expect(find.text('One agent merges is removed.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(gateway.tools.entries, _all.entries);
      await gateway.dispose();
    });

    testWidgets('a newer Astation’s list isn’t written over', (tester) async {
      final gateway = _gateway(
        const AgentTools(revision: '0', version: 5, needsUpdate: true),
      );
      await _open(tester, gateway);
      expect(find.text(ToolRules.needsUpdate), findsOneWidget);
      expect(byKey('add-tool'), findsNothing);
      expect(find.byType(CupertinoSwitch), findsNothing);
      await gateway.dispose();
    });

    testWidgets('a host’s news is read as it comes', (tester) async {
      final gateway = _gateway(_tools(const {}));
      await _open(tester, gateway);
      expect(_in(dialf, 'Not on your hosts yet'), findsNothing);
      gateway.tools = _tools(const {
        truck: (version: 2, missing: {'dialf'}),
        genie: (version: 2, missing: {'dialf'}),
      });
      gateway.lockRevision++;
      gateway.emit();
      await tester.pumpAndSettle();
      expect(_in(dialf, 'Not on your hosts yet'), findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('it closes to changes once the phone stops managing', (
      tester,
    ) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      gateway.managesList = false;
      await controllerOf(tester).refresh();
      await tester.pumpAndSettle();
      expect(find.text(ToolRules.reopen), findsOneWidget);
      expect(find.byType(CupertinoSwitch), findsNothing);
      await tapOn(tester, byKey('agent-tools-back'));
      expect(find.text('Agent Tools'), findsNothing);
      await gateway.dispose();
    });
  });
}
