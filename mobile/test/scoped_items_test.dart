import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/projects.dart';
import 'package:astation_mobile/src/scoped_item.dart';
import 'package:astation_mobile/src/scoped_items.dart';
import 'package:astation_mobile/src/start_over.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch, tapTab;

const _truck = 'Truck-1a2b3c4d';
const _genie = 'genie-preview';
const _studio = 'studio-preview';
const _astation = 'github.com/agora-build/astation';
const _atem = 'github.com/agora-build/atem';
const _vox = 'github.com/agora-build/vox';

const _truckGenie = AccountProject(
  id: 'p1',
  name: 'truck-genie',
  address: 'truck-genie',
  hosts: [_truck, _genie],
  messaging: true,
  repos: [_astation],
);
const _app = AccountProject(
  id: 'p2',
  name: 'Astation app',
  address: 'Astation-app',
  hosts: [_truck, _studio],
  messaging: false,
  repos: [_astation, _atem],
);
const _projects = [_truckGenie, _app];
const _hosts = {_genie: 'Genie', _studio: 'Studio', _truck: 'Truck'};

const _onRepo = ConnectionPlace.repo(_astation);
const _inP1 = ConnectionPlace.project('p1');
const _inP2 = ConnectionPlace.project('p2');
const _onGenie = ConnectionPlace.host(_genie);
const _onTruck = ConnectionPlace.host(_truck);
const _global = ConnectionPlace.global;

ScopedItem _credential(
  String id,
  String name,
  ConnectionPlace scope, {
  String description = '',
  String detail = '',
  String? service,
  bool isDefault = false,
}) => ScopedItem(
  id: id,
  kind: ScopedKind.credential,
  name: name,
  description: description,
  detail: detail,
  scope: scope,
  service: service,
  isDefault: isDefault,
);

final _credentials = [
  _credential(
    'c1',
    'APPLE_NOTARY_KEY',
    _onRepo,
    description: 'Notarizes the Mac app',
    detail: 'version 1 · never fetched',
  ),
  _credential(
    'c2',
    'ANTHROPIC_API_KEY',
    _inP1,
    description: 'Claude Code in this project',
    detail: 'version 2 · last used by Genie at 21:40',
  ),
  _credential(
    'c8',
    'FISH_AUDIO_API_KEY',
    _inP1,
    service: 'Fish Audio',
    isDefault: true,
  ),
  _credential('c4', 'NPM_TOKEN', _inP2),
  _credential('c7', 'GENIE_PROXY_TOKEN', _onGenie),
  _credential('c9', 'FISH_AUDIO_DEMO_KEY', _onGenie, service: 'Fish Audio'),
  _credential(
    'c5',
    'ANTHROPIC_API_KEY',
    _global,
    description: 'Claude Code everywhere else',
  ),
  _credential(
    'c6',
    'OPENAI_API_KEY',
    _global,
    detail: 'version 1 · last used by Truck on Dec 20',
  ),
];

ScopedItem _fact(String id, String text, ConnectionPlace scope) => ScopedItem(
  id: id,
  kind: ScopedKind.fact,
  name: text,
  detail: 'Saved by Truck on Dec 18',
  scope: scope,
);

final _facts = [
  _fact('m1', 'Relay tests need Valkey on :56379', _onRepo),
  _fact(
    'm2',
    'Run the delegated tests with one test thread',
    const ConnectionPlace.repo(_atem),
  ),
  _fact('m3', 'Run tests before committing', _inP1),
  _fact('m4', 'Run tests before committing', _global),
];

const _vault = ScopedItem(
  id: 'v1',
  kind: ScopedKind.vault,
  name: 'Host messaging handoff',
  detail: '6 entries · last written by Genie at 22:10',
  scope: _inP1,
);

const _agora = AccountConnection(
  id: 'agora',
  source: 'Agora Console',
  service: 'Agora',
  only: {'a1', 'a2', 'a3'},
  items: [
    ConnectionItem(
      id: 'a1',
      name: 'Astation dev',
      ref: 'Agora:Astation dev',
      description: 'Test calls for Astation',
      places: [_inP1],
      isDefault: true,
    ),
    ConnectionItem(
      id: 'a2',
      name: 'Playground',
      ref: 'Agora:Playground',
      places: [ConnectionPlace.repo(_atem), ConnectionPlace.host(_studio)],
      defaultIn: ['p2'],
    ),
    ConnectionItem(id: 'a3', name: 'Production', ref: 'Agora:Production'),
    ConnectionItem(
      id: 'a4',
      name: 'Billing',
      ref: 'Agora:Billing',
      places: [_global],
    ),
  ],
);

List<ScopedGroup> _groups(
  List<ScopedItem> items, {
  AccountProject? project,
  ScopedKind kind = ScopedKind.credential,
}) => ScopedList.groups(
  kind,
  items,
  project: project,
  projects: _projects,
  hosts: _hosts,
);

ScopePick _add(
  ScopedKind kind, {
  AccountProject? project,
  List<AccountProject> projects = _projects,
  Map<String, String> hosts = _hosts,
}) => ScopePick.add(
  kind,
  project: project,
  projects: projects,
  hosts: hosts,
  repos: const [_vox],
);

ScopePick _move(ScopedItem item) =>
    ScopePick.move(item, projects: _projects, hosts: _hosts);

ScopePick _copy(ScopedItem item) =>
    ScopePick.copy(item, projects: _projects, hosts: _hosts);

/// A page as Account would show it, on a manager phone with Genie, Studio
/// and Truck.
class _Page extends StatefulWidget {
  const _Page(this.gateway, this.page);
  final ManagerGateway gateway;
  final Widget Function(WorkspaceController, WorkspaceSnapshot) page;

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  late final controller = WorkspaceController(widget.gateway);
  WorkspaceSnapshot? reviewed;

  @override
  void initState() {
    super.initState();
    unawaited(controller.start());
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: astationTheme(),
    home: Scaffold(
      body: SafeArea(
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            reviewed ??= controller.snapshot;
            final opened = reviewed;
            return opened == null
                ? const SizedBox.shrink()
                : widget.page(controller, opened);
          },
        ),
      ),
    ),
  );
}

ManagerGateway _gateway({List<ScopedItem>? items}) => ManagerGateway()
  ..extraHosts = const [
    HostSummary(
      id: _truck,
      name: 'Truck',
      platform: 'macOS',
      status: HostStatus.available,
    ),
  ]
  ..projects = _projects
  ..seenRepos = [_astation, _vox]
  ..connections = [_agora]
  ..scoped = items ?? [..._credentials, ..._facts, _vault];

Future<void> _pump(WidgetTester tester, Widget page) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(page);
  await tester.pumpAndSettle();
}

/// Account › Credentials. Gives what Back and a connection's row were asked
/// to open.
Future<List<String>> _openCredentials(
  WidgetTester tester,
  ManagerGateway gateway,
) async {
  final opened = <String>[];
  await _pump(
    tester,
    _Page(
      gateway,
      (controller, reviewed) => CredentialsPage(
        controller: controller,
        reviewed: reviewed,
        onBack: () => opened.add('account'),
        onConnection: (connection, item) => opened.add('$connection $item'),
      ),
    ),
  );
  return opened;
}

/// truck-genie's page, on [tab].
Future<void> _openProject(
  WidgetTester tester,
  ManagerGateway gateway,
  String tab,
) async {
  await _pump(
    tester,
    _Page(
      gateway,
      (controller, reviewed) => ProjectsPage(
        controller: controller,
        reviewed: reviewed,
        onBack: () {},
      ),
    ),
  );
  await _tap(tester, _key('project-p1'));
  await _tap(tester, find.text(tab));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Taps the sheet's button and stops while the note a save leaves still
/// shows.
Future<void> _save(WidgetTester tester) => _noted(tester, _saveButton);

Future<void> _noted(WidgetTester tester, Finder button) async {
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Picks [name] from a scope's menu in the sheet.
Future<void> _choose(WidgetTester tester, String scope, String name) async {
  await _tap(tester, _key('scope-menu-$scope'));
  await _tap(tester, find.text(name).last);
}

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _in(Finder row, String text) =>
    find.descendant(of: row, matching: find.text(text));
final _saveButton = _key('sheet-save');
String? _problem(WidgetTester tester) =>
    tester.widget<Text>(_key('sheet-problem')).data;

void main() {
  group('a scoped item', () {
    test('is read as it is written, and nothing else', () {
      for (final item in [..._credentials, ..._facts, _vault]) {
        expect(ScopedItem.fromJson(item.toJson()), item);
      }
      expect(_credentials[2].toJson(), {
        'id': 'c8',
        'kind': 'credential',
        'name': 'FISH_AUDIO_API_KEY',
        'description': '',
        'detail': '',
        'scope': {'scope': 'project', 'id': 'p1'},
        'service': 'Fish Audio',
        'isDefault': true,
      });
      for (final bad in <Map<String, Object?>>[
        {'id': ''},
        {'kind': 'skill'},
        {'name': 1},
        {
          'scope': {'scope': 'team', 'id': 'x'},
        },
        {'service': 3},
        {'isDefault': null},
      ]) {
        expect(
          () => ScopedItem.fromJson({..._vault.toJson(), ...bad}),
          throwsFormatException,
        );
      }
    });

    test('a row says what it is for and what its store knows', () {
      expect(
        _credentials[0].summary,
        'Notarizes the Mac app · version 1 · never fetched',
      );
      expect(_credentials[2].summary, '');
      expect(_credentials[6].summary, 'Claude Code everywhere else');
    });

    test('a change is handed over whole, and never prints a value', () {
      final added = ScopedChange.add(
        const ScopedItem(
          kind: ScopedKind.credential,
          name: 'NPM_TOKEN',
          scope: _global,
        ),
        value: 'secret',
      );
      expect(added.toJson()['op'], 'add');
      expect(added.toJson()['value'], 'secret');
      expect(added.toJson().containsKey('to'), isFalse);
      expect('$added', isNot(contains('secret')));
      final moved = ScopedChange.move(_vault, _onGenie);
      expect(moved.toJson(), {
        'op': 'move',
        'item': _vault.toJson(),
        'to': {'scope': 'host', 'id': _genie},
      });
      expect(ScopedChange.copy(_vault, _global).toJson()['to'], {
        'scope': 'global',
      });
      expect(ScopedChange.makeDefault(_vault).toJson()['op'], 'makeDefault');
      expect(ScopedChange.delete(_vault).toJson()['op'], 'delete');

      final changed = ScopedChange.changeValue(_credentials[2], 'new-secret');
      expect(changed.toJson(), {
        'op': 'changeValue',
        'item': _credentials[2].toJson(),
        'value': 'new-secret',
      });
      expect('$changed', isNot(contains('new-secret')));
    });
  });

  group('the list’s rules', () {
    test('a scope applies to a project’s agents', () {
      const places = [
        _global,
        _inP1,
        _inP2,
        _onGenie,
        ConnectionPlace.host(_studio),
        _onRepo,
        ConnectionPlace.repo(_atem),
      ];
      expect(
        [for (final place in places) ScopedList.applies(place, _truckGenie)],
        [true, true, false, true, false, true, false],
      );
      expect(
        [for (final place in places) ScopedList.applies(place, _app)],
        [true, false, true, false, true, true, true],
      );
    });

    test('a scope has a label and a name', () {
      String name(ConnectionPlace place) =>
          ScopedList.name(place, _projects, _hosts);
      expect(name(_global), 'Everywhere');
      expect(name(_inP2), 'Astation app');
      expect(name(_onGenie), 'Genie');
      expect(name(_onRepo), 'agora-build/astation');
      expect(
        [
          for (final place in [_onRepo, _inP1, _onGenie, _global])
            ScopedList.label(place),
        ],
        ['Git repo', 'Project', 'Host', 'Global'],
      );
    });

    test('access follows the scope', () {
      String who(
        ConnectionPlace place, [
        ScopedKind kind = ScopedKind.credential,
      ]) => ScopedList.who(place, kind, _projects, _hosts);
      expect(who(_global), 'Every paired host');
      expect(who(_onGenie), 'Only Genie');
      expect(who(_inP1), 'Truck and Genie');
      // The hosts of every project that has the repo.
      expect(who(_onRepo), 'Truck, Genie and Studio');
      expect(
        who(const ConnectionPlace.repo(_vox)),
        'No hosts yet: add the repo to a project',
      );
      // A repo's facts and vaults go to any agent working in it.
      expect(who(_onRepo, ScopedKind.fact), 'Agents working in this repo');
      expect(who(_onRepo, ScopedKind.vault), 'Agents working in this repo');
      expect(who(_inP1, ScopedKind.fact), 'Truck and Genie');
      expect(who(_global, ScopedKind.vault), 'Every paired host');
      const empty = AccountProject(
        id: 'p3',
        name: 'Empty',
        address: 'Empty',
        hosts: [],
        messaging: false,
      );
      expect(
        ScopedList.who(
          const ConnectionPlace.project('p3'),
          ScopedKind.credential,
          const [empty],
          _hosts,
        ),
        'No hosts yet',
      );
    });

    test('a project’s list has what its agents can use, by scope', () {
      final groups = _groups(_credentials, project: _truckGenie);
      // Git repo, project, host, then Global. Truck has nothing of its own.
      expect(
        [for (final group in groups) group.place],
        [_onRepo, _inP1, _onGenie, _global],
      );
      expect(
        [for (final group in groups) group.title],
        ['agora-build/astation', 'truck-genie', 'Genie', 'Everywhere'],
      );
      expect(
        [for (final group in groups) group.who],
        [
          'Truck, Genie and Studio',
          'Truck and Genie',
          'Only Genie',
          'Every paired host',
        ],
      );
      // Another project's NPM_TOKEN isn't here.
      expect(
        [
          for (final group in groups)
            [for (final row in group.rows) row.item.id],
        ],
        [
          ['c1'],
          ['c2', 'c8'],
          ['c7', 'c9'],
          ['c5', 'c6'],
        ],
      );
      expect(
        groups[0].rows[0].detail,
        'Notarizes the Mac app · version 1 · never fetched',
      );
      expect(groups[1].rows[1].detail, '');
      expect(_groups(const [], project: _truckGenie), isEmpty);
    });

    test('the account’s list has every scope that holds something', () {
      final groups = _groups(_credentials);
      expect(
        [for (final group in groups) group.title],
        [
          'agora-build/astation',
          'truck-genie',
          'Astation app',
          'Genie',
          'Everywhere',
        ],
      );
      expect([for (final group in groups) group.rows.length], [1, 2, 1, 2, 2]);
      // Nothing is hidden outside a project.
      expect([
        for (final group in groups)
          for (final row in group.rows)
            if (row.unused) row.item.id,
      ], isEmpty);
      expect(groups[4].rows[0].detail, 'Claude Code everywhere else');
      // One whose project is gone, or whose host is no longer paired, isn't
      // listed.
      expect(
        _groups([
          _credential('x', 'OLD_KEY', const ConnectionPlace.project('gone')),
          _credential('y', 'OLD_KEY', const ConnectionPlace.host('unpaired')),
        ]),
        isEmpty,
      );
      // Only its own kind.
      expect(
        [
          for (final group in _groups([..._credentials, ..._facts, _vault]))
            group.rows.length,
        ],
        [1, 2, 1, 2, 2],
      );
    });

    test('facts and vaults show every scope that applies', () {
      final groups = _groups(
        _facts,
        project: _truckGenie,
        kind: ScopedKind.fact,
      );
      expect(
        [for (final group in groups) group.title],
        ['agora-build/astation', 'truck-genie', 'Everywhere'],
      );
      expect(
        [for (final group in groups) group.who],
        ['Agents working in this repo', 'Truck and Genie', 'Every paired host'],
      );
      // A closer scope hides no fact.
      for (final group in groups) {
        expect(group.rows.single.detail, 'Saved by Truck on Dec 18');
        expect(group.rows.single.unused, isFalse);
      }
    });

    test('a closer scope hides a credential of the same name', () {
      String? hidden(
        ScopedItem item,
        List<ScopedItem> items, [
        AccountProject project = _truckGenie,
      ]) => ScopedList.hidden(item, items, project, _hosts);
      final everywhere = _credential('g', 'ANTHROPIC_API_KEY', _global);
      // ASCII case doesn't count.
      final project = _credential('p', 'anthropic_api_key', _inP1);
      final onGenie = _credential('h', 'ANTHROPIC_API_KEY', _onGenie);
      final onTruck = _credential('t', 'ANTHROPIC_API_KEY', _onTruck);
      final repo = _credential('r', 'ANTHROPIC_API_KEY', _onRepo);
      final other = _credential(
        'o',
        'ANTHROPIC_API_KEY',
        const ConnectionPlace.repo(_atem),
      );

      const notUsed = 'Not used here: truck-genie has its own';
      const exceptRepo = 'Except in agora-build/astation: the repo has its own';
      expect(hidden(everywhere, [everywhere, project]), notUsed);
      expect(
        hidden(onGenie, [onGenie, project, repo]),
        'Not used here: agora-build/astation and truck-genie have their own',
      );
      // The project's wins over the host's and Global.
      expect(hidden(project, [everywhere, project, onGenie]), isNull);
      expect(hidden(project, [project, repo]), exceptRepo);
      // Every closer scope with its own is named, the repo first.
      expect(
        hidden(everywhere, [everywhere, onGenie, repo]),
        'Except in agora-build/astation and on Genie: each has its own',
      );
      expect(
        hidden(everywhere, [everywhere, onTruck, repo, onGenie]),
        'Except in agora-build/astation and on Truck and Genie: each has its own',
      );
      expect(
        hidden(everywhere, [everywhere, onGenie, repo, project]),
        'Not used here: agora-build/astation, truck-genie and Genie have their own',
      );
      expect(hidden(onGenie, [onGenie, repo]), exceptRepo);
      expect(
        hidden(everywhere, [everywhere, onGenie]),
        'Except on Genie: the host has its own',
      );
      expect(
        hidden(everywhere, [everywhere, onGenie, onTruck]),
        'Except on Genie and Truck: the host has its own',
      );
      // Nothing is closer than the repo.
      expect(hidden(repo, [everywhere, project, onGenie, repo]), isNull);
      expect(hidden(onGenie, [everywhere, onGenie]), isNull);
      // A repo the project doesn't have.
      expect(hidden(everywhere, [everywhere, other]), isNull);
      expect(
        hidden(everywhere, [everywhere, other, repo], _app),
        'Except in agora-build/atem and agora-build/astation: the repo has its own',
      );
      expect(
        hidden(everywhere, [
          everywhere,
          _credential('x', 'OPENAI_API_KEY', _inP1),
        ]),
        isNull,
      );
      expect(hidden(_facts[3], _facts), isNull);

      final rows = [
        for (final group in _groups(_credentials, project: _truckGenie))
          ...group.rows,
      ];
      expect(rows.firstWhere((row) => row.item.id == 'c5').detail, notUsed);
      // Only one that is never used is dimmed.
      expect(
        [
          for (final row in rows)
            if (row.unused) row.item.id,
        ],
        ['c5'],
      );
      final except = [
        for (final group in _groups([
          _credential('g', 'NPM_TOKEN', _global, description: 'Publishes'),
          _credential('h', 'NPM_TOKEN', _onGenie),
        ], project: _truckGenie))
          ...group.rows,
      ];
      expect(
        [for (final row in except) row.detail],
        ['', 'Except on Genie: the host has its own'],
      );
      expect([for (final row in except) row.unused], [false, false]);
    });

    test('what Atem sees of the connections comes first', () {
      List<ConnectedRow> connected([AccountProject? project]) =>
          ScopedList.connected(
            const [_agora],
            project: project,
            projects: _projects,
            hosts: _hosts,
          );
      final all = connected();
      // Not one hidden from Atem.
      expect(
        [for (final row in all) row.title],
        ['Agora: Astation dev', 'Agora: Playground', 'Agora: Production'],
      );
      // Its description, else where it works.
      expect(
        [for (final row in all) row.detail],
        [
          'Test calls for Astation',
          'agora-build/atem, Studio',
          'No access yet',
        ],
      );
      expect(
        [for (final row in all) row.pills],
        [
          ['Default'],
          ['Default in Astation app'],
          <String>[],
        ],
      );
      expect((all[0].connection, all[0].item), ('agora', 'a1'));
      // In a project, only what its agents can use.
      expect(
        [for (final row in connected(_truckGenie)) row.title],
        ['Agora: Astation dev'],
      );
      expect(
        [for (final row in connected(_app)) row.title],
        ['Agora: Playground'],
      );
    });

    test('an item’s sheet says where it is', () {
      expect(
        ScopedList.about(_credentials[1], _projects, _hosts),
        'Project: truck-genie. Claude Code in this project · version 2 · last used by Genie at 21:40',
      );
      expect(
        ScopedList.about(_credentials[2], _projects, _hosts),
        'Project: truck-genie.',
      );
      expect(
        ScopedList.about(_facts[3], _projects, _hosts),
        'Global: Everywhere. Saved by Truck on Dec 18',
      );
    });

    test('deleting and the default say what the check confirms', () {
      expect(
        ScopedList.deleteReason(_credentials[1]),
        'Delete ANTHROPIC_API_KEY',
      );
      // A fact or a vault is deleted at once.
      expect(ScopedList.deleteReason(_facts[0]), isNull);
      expect(ScopedList.deleteReason(_vault), isNull);
      expect(
        ScopedList.defaultReason(_credentials[5]),
        'Make FISH_AUDIO_DEMO_KEY the default for Fish Audio',
      );
      expect(
        ScopedList.defaultSaved(_credentials[5]),
        'FISH_AUDIO_DEMO_KEY is the default for Fish Audio.',
      );
    });
  });

  group('the scope sheet', () {
    test('says what it does', () {
      final key = _credentials[1], fact = _facts[3];
      final add = _add(ScopedKind.credential);
      expect(
        [add.title, add.text, add.button],
        ['Add credential', 'Pick where agents should find it.', 'Save'],
      );
      expect(add.checked, isTrue);
      expect(_add(ScopedKind.fact).title, 'Add fact');
      expect(_add(ScopedKind.fact).checked, isFalse);
      expect(_add(ScopedKind.vault).title, 'New vault');
      expect(_add(ScopedKind.vault).checked, isFalse);

      final move = _move(key);
      expect(
        [move.title, move.text, move.button],
        ['Change scope', 'ANTHROPIC_API_KEY', 'Save'],
      );
      expect(move.checked, isTrue);
      expect(_move(fact).checked, isFalse);

      final copy = _copy(key);
      expect(
        [copy.title, copy.text, copy.button],
        [
          'Copy ANTHROPIC_API_KEY to',
          'It stays where it is. The copy is separate, so changing one later doesn’t change the other.',
          'Copy',
        ],
      );
      expect(copy.checked, isTrue);
      expect(_copy(fact).checked, isFalse);

      expect(add.saved(_inP1), 'Saved in truck-genie.');
      expect(move.saved(_global), 'Saved in Everywhere.');
      expect(copy.saved(_onGenie), 'Copied to Genie.');
    });

    test('offers every repo, project and host, and Global', () {
      final add = _add(ScopedKind.credential);
      expect(
        [for (final row in add.rows) row.title],
        ['Git repo', 'Project', 'Host', 'Global'],
      );
      expect(
        [for (final row in add.rows) row.scope],
        ['repo', 'project', 'host', 'global'],
      );
      // Every project's repos and the ones the hosts report.
      expect(
        [
          for (final row in add.rows)
            [for (final choice in row.choices) choice.name],
        ],
        [
          ['agora-build/astation', 'agora-build/atem', 'agora-build/vox'],
          ['truck-genie', 'Astation app'],
          ['Genie', 'Studio', 'Truck'],
          ['Everywhere'],
        ],
      );
      expect(
        [
          for (final row in add.rows)
            [for (final choice in row.choices) choice.who],
        ],
        [
          [
            'Truck, Genie and Studio',
            'Truck and Studio',
            'No hosts yet: add the repo to a project',
          ],
          ['Truck and Genie', 'Truck and Studio'],
          ['Only Genie', 'Only Studio', 'Only Truck'],
          ['Every paired host'],
        ],
      );
      expect(
        _add(ScopedKind.fact).rows[0].choices.first.who,
        'Agents working in this repo',
      );
      // Each menu starts at its first choice.
      expect(
        [for (final row in add.rows) row.initial],
        [_onRepo, _inP1, _onGenie, _global],
      );
      // On a project's page, at that project.
      expect(_add(ScopedKind.credential, project: _app).rows[1].initial, _inP2);
      // And at the item's own, which is offered though no project has it.
      final stray = _credential(
        's',
        'VOX_KEY',
        const ConnectionPlace.repo('gitlab.com/a/b'),
      );
      expect(_move(stray).rows[0].initial, stray.scope);
      expect(_move(stray).rows[0].choices.last.name, 'gitlab.com/a/b');
      expect(_copy(_credentials[4]).rows[2].initial, _onGenie);

      // A row with nothing to choose can't be picked.
      final none = ScopePick.add(
        ScopedKind.credential,
        projects: const [],
        hosts: const {},
      );
      expect([for (final row in none.rows) row.choices.length], [0, 0, 0, 1]);
      expect(
        [for (final row in none.rows) row.empty],
        ['No repos yet', 'No projects yet', 'No hosts yet', ''],
      );
      expect(
        [for (final row in none.rows) row.initial],
        [null, null, null, _global],
      );
    });

    test('a new item starts in the project, else the host, never Global', () {
      expect(
        _add(ScopedKind.credential, project: _truckGenie).initial,
        'project',
      );
      expect(_add(ScopedKind.fact).initial, 'project');
      expect(_add(ScopedKind.vault, projects: const []).initial, 'host');
      // Nothing is picked rather than Global.
      expect(
        _add(
          ScopedKind.credential,
          projects: const [],
          hosts: const {},
        ).initial,
        isNull,
      );
      // Change scope starts at the item's own.
      expect(_move(_credentials[6]).initial, 'global');
      expect(_move(_credentials[4]).initial, 'host');
      // A copy waits for a scope to be picked.
      expect(_copy(_credentials[1]).initial, isNull);
    });

    test('adding a credential gives one change to confirm', () {
      final add = _add(ScopedKind.credential, project: _truckGenie);
      // The same name may exist in another project.
      expect(
        add.edit(
          name: ' NPM_TOKEN ',
          value: 'secret',
          description: ' Publishes\nthe packages ',
          to: _inP1,
          among: _credentials,
        ),
        const ScopedEdit.save(
          ScopedChange.add(
            ScopedItem(
              kind: ScopedKind.credential,
              name: 'NPM_TOKEN',
              description: 'Publishes the packages',
              scope: _inP1,
            ),
            value: 'secret',
          ),
          'Save NPM_TOKEN',
        ),
      );
      expect(
        add.edit(name: 'K', value: ' v ', to: _global, among: const []).change,
        const ScopedChange.add(
          ScopedItem(kind: ScopedKind.credential, name: 'K', scope: _global),
          value: ' v ',
        ),
      );
    });

    test('a credential needs a name, a value and a free name in its scope', () {
      final add = _add(ScopedKind.credential, project: _truckGenie);
      String? refused(
        String name, {
        String value = 'secret',
        String service = '',
        ConnectionPlace? to = _inP1,
      }) => add
          .edit(
            name: name,
            value: value,
            service: service,
            to: to,
            among: _credentials,
          )
          .refusal;
      expect(refused('  '), 'Write something first.');
      expect(refused('NPM_TOKEN', to: null), 'Pick a scope.');
      expect(refused('NPM TOKEN'), ScopePick.badName);
      expect(refused('-NPM'), ScopePick.badName);
      expect(refused('A' * 65), ScopePick.badName);
      expect(refused('A' * 64), isNull);
      expect(refused('Atem.Names'), ScopePick.nameReserved);
      expect(refused('NPM_TOKEN', value: ''), ScopePick.badValue);
      expect(refused('NPM_TOKEN', value: 'a\u0000b'), ScopePick.badValue);
      // Several lines are a value like any other.
      expect(refused('NPM_TOKEN', value: 'line 1\nline 2\n'), isNull);
      expect(refused('NPM_TOKEN', service: 'Fish/Audio'), ScopePick.badService);
      expect(refused('NPM_TOKEN', service: 'a' * 33), ScopePick.badService);
      expect(refused('NPM_TOKEN', service: 'Audio.'), ScopePick.badService);
      expect(refused('NPM_TOKEN', service: ' Fish Audio '), isNull);
      expect(refused('NPM_TOKEN', service: 'X'), isNull);
      // ASCII case doesn't count.
      expect(refused('anthropic_api_key'), 'It’s already in this scope.');
      expect(refused('ANTHROPIC_API_KEY', to: _global), ScopePick.inScope);
      // The same name may exist in several scopes.
      expect(refused('ANTHROPIC_API_KEY', to: _onGenie), isNull);
    });

    test(
      'a value is bounded as it is sealed, wrapping and escapes included',
      () {
        final add = _add(ScopedKind.credential);
        String? refused(String value) => add
            .edit(name: 'K', value: value, to: _global, among: const [])
            .refusal;
        const sealed = '{"v":1,"kind":"value","value":"secret"}';
        expect(ScopePick.sealedBytes('secret'), sealed.length);
        expect(ScopePick.sealedBytes(''), 33);
        // 65,536 bytes in all, so 65,503 of plain text.
        expect(ScopePick.sealedBytes('a' * 65503), 65536);
        expect(refused('a' * 65503), isNull);
        expect(refused('a' * 65504), ScopePick.longValue);
        expect(refused('a' * 65536), ScopePick.longValue);
        // UTF-8 bytes count, not characters.
        expect(refused('語' * 21834), isNull);
        expect(refused('語' * 21835), ScopePick.longValue);
        // A quote, a backslash or a line break takes two bytes sealed.
        expect(refused('"' * 32751), isNull);
        expect(refused('"' * 32752), ScopePick.longValue);
        expect(refused('a\n' * 21834), isNull);
        expect(refused('a\n' * 21835), ScopePick.longValue);
      },
    );

    test('the first key saved for a service is its default', () {
      final add = _add(ScopedKind.credential, project: _truckGenie);
      ScopedItem added(
        String service, {
        List<AccountConnection> connections = const [],
      }) => add
          .edit(
            name: 'NEW_KEY',
            value: 'secret',
            service: service,
            to: _inP1,
            among: _credentials,
            connections: connections,
          )
          .change!
          .item;
      expect(added(' ElevenLabs ').service, 'ElevenLabs');
      expect(added('ElevenLabs').isDefault, isTrue);
      // Fish Audio has its keys, whatever the case of its name.
      expect(added('Fish Audio').isDefault, isFalse);
      expect(added('fish audio').isDefault, isFalse);
      expect(added('').service, isNull);
      expect(added('').isDefault, isFalse);

      // A connection's keys count too, once Atem sees one.
      expect(added('Agora').isDefault, isTrue);
      expect(added('Agora', connections: const [_agora]).isDefault, isFalse);
      expect(added('agora', connections: const [_agora]).isDefault, isFalse);
      expect(
        added('ElevenLabs', connections: const [_agora]).isDefault,
        isTrue,
      );
      expect(
        added('Agora', connections: [_agora.see(const {})]).isDefault,
        isTrue,
      );
    });

    test('a fact or a vault is saved at once', () {
      // No reason, so no check.
      expect(
        _add(ScopedKind.fact, project: _truckGenie).edit(
          name: ' Node is under ~/.local/bin ',
          to: _onGenie,
          among: _facts,
        ),
        const ScopedEdit.save(
          ScopedChange.add(
            ScopedItem(
              kind: ScopedKind.fact,
              name: 'Node is under ~/.local/bin',
              scope: _onGenie,
            ),
          ),
        ),
      );
      expect(
        _add(ScopedKind.vault)
            .edit(name: 'Release notes draft', to: _inP1, among: const []),
        const ScopedEdit.save(
          ScopedChange.add(
            ScopedItem(
              kind: ScopedKind.vault,
              name: 'Release notes draft',
              scope: _inP1,
            ),
          ),
        ),
      );
      expect(
        _add(ScopedKind.fact).edit(name: ' ', to: _global, among: const []),
        const ScopedEdit.refused('Write something first.'),
      );
      expect(
        _add(ScopedKind.vault).edit(name: 'x', to: null, among: const []),
        const ScopedEdit.refused('Pick a scope.'),
      );
      // Only a credential's name is checked.
      expect(
        _add(ScopedKind.fact)
            .edit(
              name: 'Run tests before committing',
              to: _global,
              among: _facts,
            )
            .refusal,
        isNull,
      );
    });

    test('the vault Atem keeps repo names in is neither listed nor made', () {
      const directory = ScopedItem(
        id: 'v0',
        kind: ScopedKind.vault,
        name: 'atem.repos',
        scope: _global,
      );
      const fact = ScopedItem(
        id: 'm0',
        kind: ScopedKind.fact,
        name: 'atem.repos',
        scope: _global,
      );
      expect(
        [
          for (final group in _groups(const [
            directory,
            _vault,
            fact,
          ], kind: ScopedKind.vault))
            for (final row in group.rows) row.item.id,
        ],
        ['v1'],
      );
      expect(
        _groups(
          const [directory],
          kind: ScopedKind.vault,
          project: _truckGenie,
        ),
        isEmpty,
      );
      // A fact may say it.
      expect(_groups(const [fact], kind: ScopedKind.fact), hasLength(1));

      final add = _add(ScopedKind.vault);
      for (final name in const ['atem.repos', ' Atem.Repos ']) {
        for (final to in const [_global, _inP1]) {
          expect(
            add.edit(name: name, to: to, among: const []),
            const ScopedEdit.refused(ScopePick.vaultReserved),
          );
        }
      }
      expect(
        add.edit(name: 'atem.repos notes', to: _global, among: const []).change,
        isNotNull,
      );
      expect(
        _add(ScopedKind.fact)
            .edit(name: 'atem.repos', to: _global, among: const [])
            .change,
        isNotNull,
      );
    });

    test('Change scope moves the item', () {
      final key = _credentials[1], everywhere = _credentials[6];
      final fact = _facts[3];
      expect(
        _move(key).edit(to: _onGenie, among: _credentials),
        ScopedEdit.save(
          ScopedChange.move(key, _onGenie),
          'Save ANTHROPIC_API_KEY',
        ),
      );
      expect(
        _move(key).edit(to: _global, among: _credentials),
        const ScopedEdit.refused('It’s already in this scope.'),
      );
      expect(
        _move(everywhere).edit(to: _inP1, among: _credentials).refusal,
        ScopePick.inScope,
      );
      expect(
        _move(everywhere).edit(to: _inP2, among: _credentials).change,
        ScopedChange.move(everywhere, _inP2),
      );
      // A fact has no reason, so no check.
      expect(
        _move(fact).edit(to: _inP1, among: _facts),
        ScopedEdit.save(ScopedChange.move(fact, _inP1)),
      );
      // Its own scope again leaves nothing to save.
      expect(
        _move(key).edit(to: _inP1, among: _credentials),
        const ScopedEdit.unchanged(),
      );
      expect(
        _move(key).edit(to: null, among: _credentials).refusal,
        'Pick a scope.',
      );
    });

    test('Copy to makes a separate item', () {
      final key = _credentials[1], fact = _facts[3];
      expect(
        _copy(key).edit(to: _inP2, among: _credentials),
        ScopedEdit.save(
          ScopedChange.copy(key, _inP2),
          'Copy ANTHROPIC_API_KEY',
        ),
      );
      expect(
        _copy(key).edit(to: null, among: _credentials).refusal,
        'Pick a scope.',
      );
      expect(
        _copy(key).edit(to: _global, among: _credentials).refusal,
        'It’s already in this scope.',
      );
      expect(
        _copy(key).edit(to: _inP1, among: _credentials).refusal,
        ScopePick.inScope,
      );
      expect(
        _copy(fact).edit(to: _global, among: _facts).refusal,
        ScopePick.inScope,
      );
      expect(
        _copy(fact).edit(to: const ConnectionPlace.repo(_atem), among: _facts),
        ScopedEdit.save(
          ScopedChange.copy(fact, const ConnectionPlace.repo(_atem)),
        ),
      );
    });
  });

  test('a new value gives one change to confirm, or says why not', () {
    final key = _credentials[2];
    const lines = 'line 1\nline 2\n';
    final edit = ValueChange.edit(key, lines);
    expect(
      edit,
      ScopedEdit.save(
        ScopedChange.changeValue(key, lines),
        'Change the value of FISH_AUDIO_API_KEY',
      ),
    );
    // Its scope, name, description, service and default go as they are.
    expect(edit.change!.item, key);
    expect('$edit', isNot(contains('line 1')));
    expect(
      ValueChange.text(key),
      'FISH_AUDIO_API_KEY. The new value takes the place of the old one.',
    );

    // The same refusals as for a new credential's value.
    expect(
      ValueChange.edit(key, ''),
      const ScopedEdit.refused(ScopePick.badValue),
    );
    expect(ValueChange.edit(key, 'a\u0000b').refusal, ScopePick.badValue);
    expect(ValueChange.edit(key, 'a' * 65503).refusal, isNull);
    expect(ValueChange.edit(key, 'a' * 65504).refusal, ScopePick.longValue);
  });

  testWidgets('Credentials lists every credential by scope, under the '
      'connections', (tester) async {
    final gateway = _gateway();
    final opened = await _openCredentials(tester, gateway);
    expect(find.text('Credentials'), findsOneWidget);
    expect(find.text(ScopedList.allCredentials), findsOneWidget);
    expect(find.text('From connections'), findsOneWidget);
    expect(find.text('Agents use these and never see the key'), findsOneWidget);
    final dev = _key('connected-agora-a1');
    expect(_in(dev, 'Agora: Astation dev'), findsOneWidget);
    expect(_in(dev, 'Default'), findsOneWidget);
    expect(_in(dev, 'Test calls for Astation'), findsOneWidget);
    final playground = _key('connected-agora-a2');
    expect(_in(playground, 'Default in Astation app'), findsOneWidget);
    expect(_in(playground, 'agora-build/atem, Studio'), findsOneWidget);
    expect(_in(_key('connected-agora-a3'), 'No access yet'), findsOneWidget);
    expect(_key('connected-agora-a4'), findsNothing);
    expect(find.text('Named by you'), findsOneWidget);
    expect(find.text('Add credential'), findsOneWidget);

    final repo = _key('scope-repo-$_astation');
    expect(_in(repo, 'Git repo'), findsOneWidget);
    expect(_in(repo, 'agora-build/astation'), findsOneWidget);
    expect(_in(repo, 'Truck, Genie and Studio'), findsOneWidget);
    expect(_in(_key('scope-project-p1'), 'Truck and Genie'), findsOneWidget);
    expect(_in(_key('scope-project-p2'), 'Astation app'), findsOneWidget);
    expect(_in(_key('scope-host-$_genie'), 'Only Genie'), findsOneWidget);
    final global = _key('scope-global-');
    expect(_in(global, 'Global'), findsOneWidget);
    expect(_in(global, 'Everywhere'), findsOneWidget);
    expect(_in(global, 'Every paired host'), findsOneWidget);
    // Truck and Studio hold nothing.
    expect(_key('scope-host-$_truck'), findsNothing);

    expect(
      _in(
        _key('scoped-c1'),
        'Notarizes the Mac app · version 1 · never fetched',
      ),
      findsOneWidget,
    );
    expect(_in(_key('scoped-c8'), 'Default Fish Audio'), findsOneWidget);
    expect(_in(_key('scoped-c9'), 'Fish Audio'), findsOneWidget);
    expect(_in(_key('scoped-c4'), 'NPM_TOKEN'), findsOneWidget);
    // Outside a project nothing is hidden by a closer scope.
    expect(
      _in(_key('scoped-c5'), 'Claude Code everywhere else'),
      findsOneWidget,
    );
    // Only credentials.
    expect(_key('scoped-m1'), findsNothing);
    expect(_key('scoped-v1'), findsNothing);

    await _tap(tester, dev);
    await _tap(tester, _key('credentials-back'));
    expect(opened, ['agora a1', 'account']);
    await gateway.dispose();

    final none = _gateway(items: const [])..connections = [];
    await tester.pumpWidget(const SizedBox.shrink());
    await _openCredentials(tester, none);
    expect(find.text('From connections'), findsNothing);
    expect(find.text('Named by you'), findsNothing);
    expect(find.text('Nothing here yet.'), findsOneWidget);
    await none.dispose();
  });

  testWidgets('Credentials offers to finish a change that didn’t reach them', (
    tester,
  ) async {
    final gateway = _gateway()..unfinished = true;
    await _openCredentials(tester, gateway);
    expect(find.text(ScopedList.unfinished), findsOneWidget);

    gateway.finishFailure = 'Nothing was signed.';
    final update = _key('finish-credentials');
    await _noted(tester, update);
    expect(_in(_key('note'), 'Nothing was signed.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text(ScopedList.unfinished), findsOneWidget);

    gateway.finishFailure = null;
    await _tap(tester, update);
    expect(find.text(ScopedList.unfinished), findsNothing);
    expect(update, findsNothing);
    await gateway.dispose();

    // A project's own tab doesn't say it.
    final project = _gateway()..unfinished = true;
    await tester.pumpWidget(const SizedBox.shrink());
    await _openProject(tester, project, 'Credentials');
    expect(_key('scoped-c2'), findsOneWidget);
    expect(find.text(ScopedList.unfinished), findsNothing);
    await project.dispose();
  });

  testWidgets('credentials no device can open are started over', (
    tester,
  ) async {
    final gateway = _gateway()..credentialsLost = true;
    await _openCredentials(tester, gateway);
    // The page's own words, whatever the phone's native side says.
    expect(find.text(StartOver.text), findsOneWidget);
    expect(find.text('Lost.'), findsNothing);
    expect(find.text('Try again'), findsNothing);
    expect(_key('add-scoped'), findsNothing);

    // Cancel changes nothing.
    final start = _key('start-over'), confirm = _key('confirm-start-over');
    await _tap(tester, start);
    expect(find.text('Start over with credentials?'), findsOneWidget);
    expect(find.text(StartOver.consequence), findsOneWidget);
    await _tap(tester, find.text('Cancel'));
    expect(gateway.credentialsLost, isTrue);

    // Nor does the device's check, declined.
    gateway.startOverFailure = 'Authentication was cancelled.';
    await _tap(tester, start);
    await _noted(tester, confirm);
    expect(_in(_key('note'), 'Authentication was cancelled.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text(StartOver.text), findsOneWidget);

    gateway.startOverFailure = null;
    await _tap(tester, start);
    await _tap(tester, confirm);
    expect(find.text(StartOver.text), findsNothing);
    expect(start, findsNothing);
    expect(find.text('Nothing here yet.'), findsOneWidget);
    expect(
      tester.widget<OutlinedButton>(_key('add-scoped')).onPressed,
      isNotNull,
    );
    // Facts and vaults stay.
    expect(gateway.scoped, isNotEmpty);
    await gateway.dispose();

    // A project's own tab only says so: it would delete every scope's.
    final project = _gateway()..credentialsLost = true;
    await tester.pumpWidget(const SizedBox.shrink());
    await _openProject(tester, project, 'Credentials');
    expect(find.text(StartOver.inProject), findsOneWidget);
    expect(start, findsNothing);
    expect(find.text('Try again'), findsNothing);
    await project.dispose();
  });

  testWidgets('Credentials lists the named values when the connections '
      'can’t be read', (tester) async {
    // A phone not yet allowed to use Agora.Build, then one it didn't answer.
    for (final gateway in [
      _gateway()..portalAllowed = false,
      _gateway()..connectionReadFailure = 'Agora.Build didn’t answer.',
    ]) {
      await tester.pumpWidget(const SizedBox.shrink());
      await _openCredentials(tester, gateway);
      expect(find.text('From connections'), findsNothing);
      expect(find.text('Named by you'), findsNothing);
      expect(find.text('Try again'), findsNothing);
      expect(find.text('Agora.Build didn’t answer.'), findsNothing);
      expect(_in(_key('scoped-c4'), 'NPM_TOKEN'), findsOneWidget);
      expect(find.text('Add credential'), findsOneWidget);
      await gateway.dispose();
    }
  });

  testWidgets('a project’s tabs list what its agents can use', (tester) async {
    final gateway = _gateway();
    await _openProject(tester, gateway, 'Credentials');
    expect(_key('project-messaging'), findsNothing);
    // Only the connection the project's agents can use.
    expect(_key('connected-agora-a1'), findsOneWidget);
    expect(_key('connected-agora-a2'), findsNothing);
    // Not another project's.
    expect(_key('scoped-c4'), findsNothing);
    expect(_key('scope-project-p2'), findsNothing);
    expect(_in(_key('scoped-c2'), 'ANTHROPIC_API_KEY'), findsOneWidget);
    // Global's is dimmed: the project has its own.
    final hidden = _key('scoped-c5');
    expect(
      _in(hidden, 'Not used here: truck-genie has its own'),
      findsOneWidget,
    );
    Opacity dim(Finder row) => tester.widget(
      find.ancestor(of: row, matching: find.byType(Opacity)).first,
    );
    expect(dim(hidden).opacity, .55);
    expect(dim(_key('scoped-c6')).opacity, 1);

    await _tap(tester, find.text('Memory'));
    expect(find.text('From connections'), findsNothing);
    expect(find.text('Add fact'), findsOneWidget);
    expect(
      _in(_key('scope-repo-$_astation'), 'Agents working in this repo'),
      findsOneWidget,
    );
    expect(
      _in(_key('scoped-m1'), 'Relay tests need Valkey on :56379'),
      findsOneWidget,
    );
    // Another repo's isn't here, and a closer scope hides no fact.
    expect(_key('scoped-m2'), findsNothing);
    expect(_in(_key('scoped-m4'), 'Saved by Truck on Dec 18'), findsOneWidget);
    expect(dim(_key('scoped-m4')).opacity, 1);

    await _tap(tester, find.text('Vault'));
    expect(find.text('New vault'), findsOneWidget);
    expect(
      _in(_key('scoped-v1'), '6 entries · last written by Genie at 22:10'),
      findsOneWidget,
    );
    expect(_key('scoped-m1'), findsNothing);

    await _tap(tester, find.text('Overview'));
    expect(_key('project-messaging'), findsOneWidget);
    expect(_key('add-scoped'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('Add credential saves one checked change in the project', (
    tester,
  ) async {
    final gateway = _gateway();
    await _openProject(tester, gateway, 'Credentials');
    await _tap(tester, _key('add-scoped'));
    expect(find.text('Add credential'), findsNWidgets(2));
    expect(find.text('Pick where agents should find it.'), findsOneWidget);
    expect(find.text('Save with fingerprint'), findsOneWidget);
    // The page's project is picked, and never Global.
    final scopes = tester.widget<RadioGroup<String>>(
      find.byType(RadioGroup<String>),
    );
    expect(scopes.groupValue, 'project');
    expect(_in(_key('scope-project'), 'Truck and Genie'), findsOneWidget);
    expect(_in(_key('scope-global'), 'Every paired host'), findsOneWidget);
    expect(_key('scope-menu-global'), findsNothing);

    await _tap(tester, _saveButton);
    expect(_problem(tester), 'Write something first.');
    await tester.enterText(_key('scoped-name'), 'anthropic_api_key');
    await tester.enterText(_key('scoped-value'), 'secret');
    await _tap(tester, _saveButton);
    expect(_problem(tester), 'It’s already in this scope.');
    expect(gateway.scopedChanges, isEmpty);

    await tester.enterText(_key('scoped-name'), 'NPM_TOKEN');
    await tester.enterText(_key('scoped-description'), 'Publishes packages');
    await tester.enterText(_key('scoped-service'), 'npm');
    await _save(tester);
    expect(gateway.scopedReasons, ['Save NPM_TOKEN']);
    expect(
      gateway.scopedChanges.single,
      const ScopedChange.add(
        ScopedItem(
          kind: ScopedKind.credential,
          name: 'NPM_TOKEN',
          description: 'Publishes packages',
          scope: _inP1,
          service: 'npm',
          isDefault: true,
        ),
        value: 'secret',
      ),
    );
    expect(find.text('Saved in truck-genie.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_saveButton, findsNothing);
    final added = _key('scoped-new-1');
    expect(_in(added, 'NPM_TOKEN'), findsOneWidget);
    expect(_in(added, 'Default npm'), findsOneWidget);
    expect(_in(added, 'Publishes packages'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a value is dots on one line, and shown once it has several', (
    tester,
  ) async {
    final gateway = _gateway();
    await _openProject(tester, gateway, 'Credentials');
    await _tap(tester, _key('add-scoped'));
    final field = _key('scoped-value');
    String drawn() => tester
        .state<EditableTextState>(
          find.descendant(of: field, matching: find.byType(EditableText)),
        )
        .renderEditable
        .text!
        .toPlainText();
    TextField value() => tester.widget(field);

    await tester.enterText(_key('scoped-name'), 'SIGNING_KEY');
    await tester.enterText(field, 'secret');
    await tester.pump();
    expect(drawn(), '••••••');
    expect(_key('scoped-value-shown'), findsNothing);
    expect(value().keyboardType, TextInputType.visiblePassword);
    expect(value().textInputAction, TextInputAction.done);
    expect(value().autocorrect, isFalse);
    expect(value().enableSuggestions, isFalse);
    expect(value().enableIMEPersonalizedLearning, isFalse);
    expect(value().smartDashesType, SmartDashesType.disabled);
    expect(value().smartQuotesType, SmartQuotesType.disabled);

    // A pasted key keeps its line breaks, and says why it now shows.
    const key = '-----BEGIN KEY-----\nMIIB\n-----END KEY-----\n';
    await tester.enterText(field, key);
    await tester.pump();
    expect(drawn(), key);
    expect(
      tester.widget<Text>(_key('scoped-value-shown')).data,
      'This value has several lines, so it is shown while you edit it.',
    );
    expect(value().keyboardType, TextInputType.multiline);
    expect(value().textInputAction, TextInputAction.newline);

    // Back on one line, it is dots again.
    await tester.enterText(field, 'secret');
    await tester.pump();
    expect(drawn(), '••••••');
    expect(_key('scoped-value-shown'), findsNothing);

    await tester.enterText(field, key);
    await tester.pump();
    await _save(tester);
    expect(gateway.scopedChanges.single.value, key);
    await tester.pumpAndSettle();
    await gateway.dispose();
  });

  testWidgets('Change value saves a credential’s new value where it is', (
    tester,
  ) async {
    final gateway = _gateway();
    await _openCredentials(tester, gateway);
    await _tap(tester, _key('scoped-c8'));
    expect(find.text('Change value'), findsOneWidget);
    await _tap(tester, _key('item-changeValue'));
    expect(find.text('Change value'), findsOneWidget);
    expect(
      find.text(
        'FISH_AUDIO_API_KEY. The new value takes the place of the old one.',
      ),
      findsOneWidget,
    );
    expect(find.text('Save with fingerprint'), findsOneWidget);
    final field = _key('scoped-value');
    expect(tester.widget<TextField>(field).decoration!.hintText, 'New value');
    // Only the value: no name, and no scope to pick.
    expect(_key('scoped-name'), findsNothing);
    expect(find.byType(RadioGroup<String>), findsNothing);

    await _tap(tester, _saveButton);
    expect(_problem(tester), ScopePick.badValue);
    expect(gateway.scopedChanges, isEmpty);

    // A value with several lines, as the Add sheet takes one.
    const key = '-----BEGIN KEY-----\nMIIB\n-----END KEY-----\n';
    await tester.enterText(field, key);
    await tester.pump();
    expect(_key('scoped-value-shown'), findsOneWidget);
    gateway.scopedFailure = 'Nothing was saved.';
    await _tap(tester, _saveButton);
    expect(_problem(tester), 'Nothing was saved.');

    gateway.scopedFailure = null;
    await _save(tester);
    expect(gateway.scopedReasons, ['Change the value of FISH_AUDIO_API_KEY']);
    expect(
      gateway.scopedChanges.single,
      ScopedChange.changeValue(_credentials[2], key),
    );
    expect(find.text('Value changed.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_saveButton, findsNothing);
    // The credential is otherwise as it was.
    expect(gateway.scoped, [..._credentials, ..._facts, _vault]);
    expect(_in(_key('scoped-c8'), 'Default Fish Audio'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('only a credential offers Change value', (tester) async {
    final gateway = _gateway();
    await _openProject(tester, gateway, 'Credentials');
    Future<void> close() async {
      await tester.tapAt(const Offset(195, 40));
      await tester.pumpAndSettle();
    }

    await _tap(tester, _key('scoped-c2'));
    expect(_key('item-changeValue'), findsOneWidget);
    await close();
    // A connection's row has no sheet of its own.
    await _tap(tester, _key('connected-agora-a1'));
    expect(_key('item-about'), findsNothing);
    expect(_key('item-changeValue'), findsNothing);

    await _tap(tester, find.text('Memory'));
    await _tap(tester, _key('scoped-m3'));
    expect(_key('item-move'), findsOneWidget);
    expect(_key('item-changeValue'), findsNothing);
    await close();

    await _tap(tester, find.text('Vault'));
    await _tap(tester, _key('scoped-v1'));
    expect(_key('item-move'), findsOneWidget);
    expect(_key('item-changeValue'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a named key made the default takes it from a connection’s', (
    tester,
  ) async {
    final gateway = _gateway(
      items: [_credential('n1', 'AGORA_SPARE_KEY', _global, service: 'agora')],
    );
    await _openCredentials(tester, gateway);
    expect(_in(_key('connected-agora-a1'), 'Default'), findsOneWidget);
    await _tap(tester, _key('scoped-n1'));
    await _noted(tester, _key('item-makeDefault'));
    expect(gateway.scopedReasons, [
      'Make AGORA_SPARE_KEY the default for agora',
    ]);
    await tester.pumpAndSettle();
    // The service has one default, and a project's own stays.
    expect(_in(_key('scoped-n1'), 'Default agora'), findsOneWidget);
    expect(_in(_key('connected-agora-a1'), 'Default'), findsNothing);
    expect(gateway.connections.single.items[0].isDefault, isFalse);
    expect(gateway.connections.single.items[1].defaultIn, ['p2']);
    await gateway.dispose();
  });

  testWidgets('a read that fails after a change shows over the list', (
    tester,
  ) async {
    final gateway = _gateway();
    await _openCredentials(tester, gateway);
    await _tap(tester, _key('scoped-c7'));
    gateway.scopedReadFailure = 'Station didn’t answer.';
    await _noted(tester, _key('item-delete'));
    expect(find.text('Deleted.'), findsOneWidget);
    await tester.pumpAndSettle();

    // It was deleted, but the list still shows the read before it.
    expect(gateway.scoped.any((item) => item.id == 'c7'), isFalse);
    expect(find.text('Station didn’t answer.'), findsOneWidget);
    expect(_key('scoped-c7'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(_key('add-scoped')).onPressed, isNull);

    gateway.scopedReadFailure = null;
    await _tap(tester, find.text('Try again'));
    expect(find.text('Station didn’t answer.'), findsNothing);
    expect(_key('scoped-c7'), findsNothing);
    expect(
      tester.widget<OutlinedButton>(_key('add-scoped')).onPressed,
      isNotNull,
    );
    await gateway.dispose();
  });

  testWidgets('a fact or a vault is saved at once, in the scope picked', (
    tester,
  ) async {
    final gateway = _gateway();
    await _openProject(tester, gateway, 'Memory');
    await _tap(tester, _key('add-scoped'));
    expect(find.text('Save'), findsOneWidget);
    expect(_key('scoped-value'), findsNothing);
    await tester.enterText(_key('scoped-name'), 'Node is under ~/.local/bin');
    // Choosing from a row's menu picks the row.
    expect(_in(_key('scope-host'), 'Only Genie'), findsOneWidget);
    await _choose(tester, 'host', 'Truck');
    expect(_in(_key('scope-host'), 'Only Truck'), findsOneWidget);
    await _save(tester);
    expect(gateway.scopedReasons, [null]);
    expect(
      gateway.scopedChanges.single,
      const ScopedChange.add(
        ScopedItem(
          kind: ScopedKind.fact,
          name: 'Node is under ~/.local/bin',
          scope: _onTruck,
        ),
      ),
    );
    expect(find.text('Saved in Truck.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_in(_key('scope-host-$_truck'), 'Only Truck'), findsOneWidget);

    await _tap(tester, find.text('Vault'));
    await _tap(tester, _key('add-scoped'));
    await tester.enterText(_key('scoped-name'), 'Release notes draft');
    await _tap(tester, _key('scope-global'));
    await _save(tester);
    expect(gateway.scopedReasons, [null, null]);
    expect(gateway.scopedChanges.last.item.scope, _global);
    expect(find.text('Saved in Everywhere.'), findsOneWidget);
    await tester.pumpAndSettle();
    await gateway.dispose();
  });

  testWidgets('Change scope moves an item, and Copy to makes another', (
    tester,
  ) async {
    final gateway = _gateway();
    await _openCredentials(tester, gateway);
    await _tap(tester, _key('scoped-c2'));
    expect(
      tester.widget<Text>(_key('item-about')).data,
      'Project: truck-genie. Claude Code in this project · version 2 · last used by Genie at 21:40',
    );
    // No service, so no default to make.
    expect(_key('item-makeDefault'), findsNothing);
    await _tap(tester, _key('item-move'));
    expect(find.text('Change scope'), findsOneWidget);
    expect(find.text('Save with fingerprint'), findsOneWidget);
    expect(
      tester
          .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
          .groupValue,
      'project',
    );
    // Its own scope again saves nothing.
    await _tap(tester, _saveButton);
    expect(_saveButton, findsNothing);
    expect(gateway.scopedChanges, isEmpty);

    await _tap(tester, _key('scoped-c2'));
    await _tap(tester, _key('item-move'));
    await _tap(tester, _key('scope-global'));
    await _tap(tester, _saveButton);
    expect(_problem(tester), 'It’s already in this scope.');
    await _choose(tester, 'host', 'Truck');
    await _save(tester);
    expect(gateway.scopedReasons, ['Save ANTHROPIC_API_KEY']);
    expect(
      gateway.scopedChanges.single,
      ScopedChange.move(_credentials[1], _onTruck),
    );
    expect(find.text('Saved in Truck.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _key('scope-project-p1'),
        matching: find.text('truck-genie'),
      ),
      findsOneWidget,
    );
    expect(_in(_key('scope-host-$_truck'), 'Only Truck'), findsOneWidget);

    await _tap(tester, _key('scoped-c7'));
    await _tap(tester, _key('item-copy'));
    expect(find.text('Copy GENIE_PROXY_TOKEN to'), findsOneWidget);
    expect(find.text('Copy with fingerprint'), findsOneWidget);
    // A copy waits for a scope to be picked.
    expect(
      tester
          .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
          .groupValue,
      isNull,
    );
    await _tap(tester, _saveButton);
    expect(_problem(tester), 'Pick a scope.');
    await _tap(tester, _key('scope-host'));
    await _tap(tester, _saveButton);
    expect(_problem(tester), 'It’s already in this scope.');
    await _choose(tester, 'project', 'Astation app');
    await _save(tester);
    expect(gateway.scopedReasons.last, 'Copy GENIE_PROXY_TOKEN');
    expect(
      gateway.scopedChanges.last,
      ScopedChange.copy(_credentials[4], _inP2),
    );
    expect(find.text('Copied to Astation app.'), findsOneWidget);
    await tester.pumpAndSettle();
    // Both are listed.
    expect(_key('scoped-c7'), findsOneWidget);
    expect(_in(_key('scoped-new-2'), 'GENIE_PROXY_TOKEN'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Make default and Delete are checked for a credential', (
    tester,
  ) async {
    final gateway = _gateway();
    await _openProject(tester, gateway, 'Credentials');
    // The default has no default to make.
    await _tap(tester, _key('scoped-c8'));
    expect(_key('item-makeDefault'), findsNothing);
    await tester.tapAt(const Offset(195, 40));
    await tester.pumpAndSettle();

    await _tap(tester, _key('scoped-c9'));
    expect(find.text('Make default for Fish Audio'), findsOneWidget);
    await _noted(tester, _key('item-makeDefault'));
    expect(gateway.scopedReasons, [
      'Make FISH_AUDIO_DEMO_KEY the default for Fish Audio',
    ]);
    expect(
      find.text('FISH_AUDIO_DEMO_KEY is the default for Fish Audio.'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(_in(_key('scoped-c9'), 'Default Fish Audio'), findsOneWidget);
    expect(_in(_key('scoped-c8'), 'Fish Audio'), findsOneWidget);

    await _tap(tester, _key('scoped-c9'));
    await _noted(tester, _key('item-delete'));
    expect(gateway.scopedReasons.last, 'Delete FISH_AUDIO_DEMO_KEY');
    expect(gateway.scopedChanges.last.op, ScopedOp.delete);
    expect(find.text('Deleted.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_key('scoped-c9'), findsNothing);

    // A fact is deleted at once.
    await _tap(tester, find.text('Memory'));
    await _tap(tester, _key('scoped-m3'));
    await _noted(tester, _key('item-delete'));
    expect(gateway.scopedReasons.last, isNull);
    await tester.pumpAndSettle();
    expect(_key('scoped-m3'), findsNothing);
    expect(_key('scoped-m4'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a change that isn’t confirmed stays unsaved', (tester) async {
    final gateway = _gateway()..scopedFailure = 'Nothing was saved.';
    await _openCredentials(tester, gateway);
    await _tap(tester, _key('scoped-c7'));
    await _tap(tester, _key('item-move'));
    await _tap(tester, _key('scope-global'));
    await _tap(tester, _saveButton);
    expect(_problem(tester), 'Nothing was saved.');
    expect(gateway.scoped, [..._credentials, ..._facts, _vault]);

    // The same sheet saves once the check passes.
    gateway.scopedFailure = null;
    await _save(tester);
    expect(gateway.scoped[4].scope, _global);
    await tester.pumpAndSettle();
    expect(_saveButton, findsNothing);

    // A delete that isn't confirmed says why under the title.
    gateway.scopedFailure = 'Nothing was saved.';
    await _tap(tester, _key('scoped-c7'));
    await _noted(tester, _key('item-delete'));
    expect(find.text('Nothing was saved.'), findsOneWidget);
    expect(_key('scoped-c7'), findsOneWidget);
    await tester.pumpAndSettle();
    await gateway.dispose();
  });

  group('Account’s Credentials row', () {
    final row = find.widgetWithText(ListTile, 'Credentials');

    testWidgets('opens Credentials on a manager phone, and Account again', (
      tester,
    ) async {
      final gateway = _gateway();
      await launch(tester, gateway, null);
      await tapTab(tester, 'Account');
      expect(row, findsOneWidget);
      await _tap(tester, row);
      expect(row, findsNothing);
      expect(find.text(ScopedList.allCredentials), findsOneWidget);
      expect(_key('scoped-c1'), findsOneWidget);

      await _tap(tester, _key('credentials-back'));
      expect(_key('credentials-back'), findsNothing);
      expect(row, findsOneWidget);

      // Leaving the tab closes the page.
      await _tap(tester, row);
      await tapTab(tester, 'Chats');
      await tapTab(tester, 'Account');
      expect(_key('credentials-back'), findsNothing);
      expect(row, findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('isn’t shown on a phone that isn’t a manager', (tester) async {
      final gateway = _gateway()..managesList = false;
      await launch(tester, gateway, null);
      await tapTab(tester, 'Account');
      expect(find.text('YOUR ACCOUNT'), findsOneWidget);
      expect(row, findsNothing);
      await gateway.dispose();
    });

    testWidgets('a page left open when the phone stops managing says to go '
        'back', (tester) async {
      final gateway = _gateway();
      await launch(tester, gateway, null);
      await tapTab(tester, 'Account');
      await _tap(tester, row);
      gateway
        ..managesList = false
        ..emit();
      await tester.pumpAndSettle();
      expect(find.text('Go back and open Credentials again.'), findsOneWidget);
      await _tap(tester, _key('credentials-back'));
      expect(row, findsNothing);
      await gateway.dispose();
    });
  });
}
