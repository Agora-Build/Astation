import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/account_widgets.dart';
import 'package:astation_mobile/src/connections.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/integrations.dart'
    show continueToPortal, portalConsent;
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/scoped_item.dart';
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
  hosts: [],
  messaging: false,
  repos: [_atem],
);
const _projects = [_truckGenie, _app];
const _hosts = {_genie: 'Genie', _studio: 'Studio', _truck: 'Truck'};

const _dev = ConnectionItem(
  id: 'a1',
  name: 'Astation dev',
  ref: 'Agora:Astation dev',
  description: 'Test calls for Astation',
  places: [ConnectionPlace.project('p1')],
  isDefault: true,
);
const _playground = ConnectionItem(
  id: 'a2',
  name: 'Playground',
  ref: 'Agora:Playground',
  description: 'Demos and experiments',
  places: [ConnectionPlace.host(_genie)],
  defaultIn: ['p2'],
);
const _production = ConnectionItem(
  id: 'a3',
  name: 'Production',
  ref: 'Agora:Production',
);
const _billing = ConnectionItem(
  id: 'a4',
  name: 'Billing',
  ref: 'Agora:Billing',
  description: 'Invoices for live customers',
);

const _every = {'a1', 'a2', 'a3', 'a4'};

AccountConnection _agora({
  Set<String> only = const {'a1', 'a2', 'a3'},
  List<ConnectionItem> items = const [_dev, _playground, _production, _billing],
  bool needsSignIn = false,
}) => AccountConnection(
  id: 'agora',
  source: 'Agora Console',
  service: 'Agora',
  does: 'Get RTC and RTM tokens',
  only: only,
  items: items,
  needsSignIn: needsSignIn,
);

/// The page as Account would show it, on a manager phone with Genie, Studio
/// and Truck.
class _Page extends StatefulWidget {
  const _Page(this.gateway, this.backs);
  final ManagerGateway gateway;
  final List<String> backs;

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
                : ConnectionsPage(
                    controller: controller,
                    reviewed: opened,
                    onBack: () => widget.backs.add('account'),
                  );
          },
        ),
      ),
    ),
  );
}

ManagerGateway _gateway({List<AccountConnection>? connections}) =>
    ManagerGateway()
      ..extraHosts = const [
        HostSummary(
          id: _truck,
          name: 'Truck',
          platform: 'macOS',
          status: HostStatus.available,
        ),
      ]
      ..projects = _projects
      ..connections = connections ?? [_agora()];

Future<List<String>> _open(WidgetTester tester, ManagerGateway gateway) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final backs = <String>[];
  await tester.pumpWidget(_Page(gateway, backs));
  await tester.pumpAndSettle();
  return backs;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Taps the sheet's button and stops while the note a save leaves still
/// shows.
Future<void> _save(WidgetTester tester) async {
  await tester.ensureVisible(_saveButton);
  await tester.pumpAndSettle();
  await tester.tap(_saveButton);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _in(Finder row, String text) =>
    find.descendant(of: row, matching: find.text(text));
final _saveButton = _key('sheet-save');
CheckboxListTile _tickBox(WidgetTester tester, Finder tick) => tester.widget(
  find.descendant(of: tick, matching: find.byType(CheckboxListTile)),
);

void main() {
  group('a connection', () {
    test('shows only what Atem sees', () {
      final connection = _agora();
      expect(
        [for (final item in connection.shown) item.name],
        ['Astation dev', 'Playground', 'Production'],
      );
      expect(connection.hiddenLine, 'Hidden from Atem: Billing');
      expect(connection.fullName(_dev), 'Agora: Astation dev');

      expect(_agora(only: _every).shown, hasLength(4));
      expect(_agora(only: _every).hiddenLine, isNull);
      final none = _agora(only: const {});
      expect(none.shown, isEmpty);
      expect(
        none.hiddenLine,
        'Hidden from Atem: Astation dev, Playground, Production, Billing',
      );
    });

    test('lets Atem see only what it can refer to', () {
      const twin = ConnectionItem(
        id: 'a5',
        name: 'astation DEV',
        ref: 'agora:astation DEV',
      );
      const unnamed = ConnectionItem(id: 'a6', name: 'Bad\u0007name');
      final connection = _agora(
        only: const {'a1', 'a5', 'a6', 'a4'},
        items: const [_dev, twin, unnamed, _billing],
      );
      // References that differ only in ASCII case are one: the first keeps it.
      expect(connection.nameable, {'a1', 'a4'});
      expect([for (final item in connection.shown) item.id], ['a1', 'a4']);
      expect(connection.sees(twin), isFalse);

      final pick = ConnectionPick([connection]);
      // The connection's own tick is on, and its line counts what Atem sees.
      expect(pick.all(connection), isTrue);
      expect(pick.say(connection), '2 of 4. New ones stay hidden');
      // A tick on one Atem can't refer to doesn't count.
      pick.tick(connection, twin, true);
      expect(pick.ticked(connection, twin), isFalse);
      expect(pick.apply(connection).only, {'a1', 'a4'});
      pick.tick(connection, _billing, false);
      expect(pick.apply(connection).only, {'a1'});

      // Only other letters differing isn't a repeat.
      const accented = ConnectionItem(id: 'a7', name: 'É', ref: 'Agora:É');
      const lower = ConnectionItem(id: 'a8', name: 'é', ref: 'Agora:é');
      expect(_agora(items: const [accented, lower]).nameable, {'a7', 'a8'});

      // One with nothing to tick yet keeps what it had.
      final nothing = _agora(only: const {'gone'}, items: const [unnamed]);
      expect(ConnectionPick([nothing]).apply(nothing), nothing);
    });

    test('hides an item with its access and its defaults', () {
      final connection = _agora().see(const {'a2', 'a4'});
      expect(
        [for (final item in connection.shown) item.name],
        ['Playground', 'Billing'],
      );
      expect(
        connection.items[0],
        const ConnectionItem(
          id: 'a1',
          name: 'Astation dev',
          ref: 'Agora:Astation dev',
          description: 'Test calls for Astation',
        ),
      );
      expect(connection.items[1], _playground);
      expect(ConnectionNames([connection]).defaults, [
        {'service': 'Agora', 'ref': 'Agora:Playground', 'project_id': 'p2'},
      ]);
    });

    test('has one default everywhere and one in each project', () {
      var connection = _agora().makeDefault('a3');
      expect(
        [for (final item in connection.items) item.isDefault],
        [false, false, true, false],
      );
      // A project's own default stays.
      expect(connection.items[1].defaultIn, ['p2']);

      connection = connection
          .makeDefault('a1', project: 'p2')
          .makeDefault('a1', project: 'p1')
          .makeDefault('a1', project: 'p1');
      expect(
        [for (final item in connection.items) item.defaultIn],
        [
          ['p2', 'p1'],
          <String>[],
          <String>[],
          <String>[],
        ],
      );
      expect(ConnectionNames([connection]).defaults, [
        {'service': 'Agora', 'ref': 'Agora:Astation dev', 'project_id': 'p2'},
        {'service': 'Agora', 'ref': 'Agora:Astation dev', 'project_id': 'p1'},
        {'service': 'Agora', 'ref': 'Agora:Production'},
      ]);

      connection = connection.update(
        'a3',
        (item) => item.copyWith(description: 'Live calls'),
      );
      expect(connection.items[2].description, 'Live calls');
    });

    test('hands over a name for each item Atem sees, and the defaults', () {
      final everywhere = _playground.copyWith(
        places: const [
          ConnectionPlace.global,
          ConnectionPlace.project('p1'),
          ConnectionPlace.host(_genie),
          ConnectionPlace.repo(_atem),
        ],
      );
      final names = ConnectionNames([
        _agora(items: [_dev, everywhere, _production, _billing]),
      ]);
      // Billing isn't ticked, so it has no entry.
      expect(names.toJson(), {
        'entries': [
          {
            'ref': 'Agora:Astation dev',
            'description': 'Test calls for Astation',
            'scopes': [
              {'scope': 'project', 'id': 'p1'},
            ],
          },
          {
            'ref': 'Agora:Playground',
            'description': 'Demos and experiments',
            'scopes': [
              {'scope': 'global'},
              {'scope': 'project', 'id': 'p1'},
              {'scope': 'host', 'id': _genie},
              {'scope': 'repo', 'id': _atem},
            ],
          },
          {'ref': 'Agora:Production', 'description': '', 'scopes': <Object?>[]},
        ],
        'defaults': [
          {'service': 'Agora', 'ref': 'Agora:Astation dev'},
          {'service': 'Agora', 'ref': 'Agora:Playground', 'project_id': 'p2'},
        ],
      });
      expect(ConnectionNames([_agora(only: const {})]).toJson(), {
        'entries': <Object?>[],
        'defaults': <Object?>[],
      });
    });

    test('lists every place and default, also ones this phone doesn’t', () {
      final item = _playground.copyWith(
        places: const [
          ConnectionPlace.project('p1'),
          ConnectionPlace.project('unlisted'),
          ConnectionPlace.host('Gone-0000'),
          ConnectionPlace.repo('git.example.com/team/tool'),
        ],
        isDefault: true,
        defaultIn: const ['unlisted', 'p2'],
      );
      final names = ConnectionNames([
        _agora(items: [item]),
      ]);
      expect(names.entries.single['scopes'], [
        {'scope': 'project', 'id': 'p1'},
        {'scope': 'project', 'id': 'unlisted'},
        {'scope': 'host', 'id': 'Gone-0000'},
        {'scope': 'repo', 'id': 'git.example.com/team/tool'},
      ]);
      expect(names.defaults, [
        {'service': 'Agora', 'ref': 'Agora:Playground'},
        {
          'service': 'Agora',
          'ref': 'Agora:Playground',
          'project_id': 'unlisted',
        },
        {'service': 'Agora', 'ref': 'Agora:Playground', 'project_id': 'p2'},
      ]);
    });

    test('lists each description within Atem’s bounds', () {
      final names = ConnectionNames([
        _agora(
          only: _every,
          items: [
            _dev.copyWith(description: 'Test\u0000 calls\nfor\u200B Astation '),
            _playground.copyWith(description: '語' * 200),
            // Longer than the sheet takes, and still within Atem's rule.
            _production.copyWith(description: 'a' * 200),
            _billing,
          ],
        ),
      ]);
      expect(
        [for (final entry in names.entries) entry['description']],
        [
          'Test calls for Astation',
          '語' * 85,
          'a' * 200,
          'Invoices for live customers',
        ],
      );
    });

    test('a service has one default, whichever connection brings it', () {
      const other = ConnectionItem(
        id: 'b1',
        name: 'Second account',
        ref: 'agora:Second account',
        isDefault: true,
        defaultIn: ['p1', 'p2'],
      );
      const key = ConnectionItem(
        id: 'o1',
        name: 'Main',
        ref: 'OpenRouter:Main',
        isDefault: true,
        defaultIn: ['p1'],
      );
      // Its service differs from Agora only in ASCII case.
      const second = AccountConnection(
        id: 'agora-2',
        source: 'Agora Console',
        service: 'agora',
        only: {'b1'},
        items: [other],
      );
      const router = AccountConnection(
        id: 'openrouter',
        source: 'OpenRouter',
        service: 'OpenRouter',
        only: {'o1'},
        items: [key],
      );
      final all = [_agora(), second, router];

      var next = AccountConnection.withDefault(all, all[0], 'a3');
      expect(
        [for (final item in next[0].items) item.isDefault],
        [false, false, true, false],
      );
      expect(next[1].items.single.isDefault, isFalse);
      // A project's own default stays, and so does another service's.
      expect(next[1].items.single.defaultIn, ['p1', 'p2']);
      expect(next[2], router);

      next = AccountConnection.withDefault(all, all[0], 'a3', project: 'p2');
      expect(next[0].items[1].defaultIn, isEmpty);
      expect(next[0].items[2].defaultIn, ['p2']);
      expect(next[1].items.single.defaultIn, ['p1']);
      expect(next[1].items.single.isDefault, isTrue);
      expect(next[0].items[0].isDefault, isTrue);
      expect(next[2], router);
      expect(
        [
          for (final row in ConnectionNames(next).defaults)
            if (row['project_id'] == 'p2') row['ref'],
        ],
        ['Agora:Production'],
      );

      expect(sameService('Fish Audio', 'fish audio'), isTrue);
      expect(sameService('É', 'é'), isFalse);
    });

    test('reads back what it writes, and refuses anything else', () {
      for (final connection in [_agora(), _agora(only: const {})]) {
        expect(AccountConnection.fromJson(connection.toJson()), connection);
      }
      final json = _agora().toJson();
      expect(
        AccountConnection.fromJson({...json, 'needsSignIn': true}),
        _agora(needsSignIn: true),
      );
      // What Atem sees is the ticked items by ID, and nothing else.
      expect({...json}..remove('items'), {
        'id': 'agora',
        'source': 'Agora Console',
        'service': 'Agora',
        'does': 'Get RTC and RTM tokens',
        'only': ['a1', 'a2', 'a3'],
      });
      Map<String, Object?> item(Map<String, Object?> change) => {
        ...json,
        'items': [
          {..._dev.toJson(), ...change},
        ],
      };
      for (final bad in [
        {...json, 'id': ''},
        {...json, 'only': null},
        {
          ...json,
          'only': [1],
        },
        {...json}..remove('items'),
        item({'isDefault': 'yes'}),
        item({'ref': 7}),
        item({
          'places': [
            {'scope': 'session', 'id': 'ses-1'},
          ],
        }),
        item({
          'places': [
            {'scope': 'host'},
          ],
        }),
        item({
          'places': [
            {'scope': 'global', 'id': 'x'},
          ],
        }),
      ]) {
        expect(() => AccountConnection.fromJson(bad), throwsFormatException);
      }
    });
  });

  group('the page’s rules', () {
    test('a row says where it is the default', () {
      expect(ConnectionRules.pills(_dev, _projects, _hosts), ['Default']);
      expect(ConnectionRules.pills(_playground, _projects, _hosts), [
        'Default in Astation app',
      ]);
      // A deleted project isn't named.
      expect(
        ConnectionRules.pills(_playground, const [_truckGenie], _hosts),
        isEmpty,
      );
      expect(ConnectionRules.pills(_production, _projects, _hosts), isEmpty);
      // The default everywhere says only that.
      expect(
        ConnectionRules.pills(
          _dev.copyWith(defaultIn: const ['p2']),
          _projects,
          _hosts,
        ),
        ['Default'],
      );

      expect(
        ConnectionRules.defaultLine(_dev, _projects),
        'Agents get this one when they don’t name one',
      );
      expect(
        ConnectionRules.defaultLine(_playground, _projects),
        'Only in Astation app',
      );
      expect(
        ConnectionRules.defaultLine(_production, _projects),
        'Agents have to ask for it by name',
      );
    });

    test('a host can use what its projects, their repos, it and every host '
        'have', () {
      ConnectionItem at(String id, List<ConnectionPlace> places) =>
          ConnectionItem(id: id, name: id, ref: 'Agora:$id', places: places);
      final items = [
        at('project', [const ConnectionPlace.project('p1')]),
        at('repo', [const ConnectionPlace.repo(_astation)]),
        at('host', [const ConnectionPlace.host(_genie)]),
        at('every', [ConnectionPlace.global]),
        at('none', const []),
        at('elsewhere', [
          const ConnectionPlace.project('p2'),
          const ConnectionPlace.repo(_atem),
          const ConnectionPlace.host(_studio),
        ]),
        at('hidden', [ConnectionPlace.global]),
      ];
      final connections = [
        _agora(
          items: items,
          only: {
            for (final item in items)
              if (item.id != 'hidden') item.id,
          },
        ),
      ];
      expect(ConnectionRules.ofHost(_genie, connections, _projects), [
        'Agora: project',
        'Agora: repo',
        'Agora: host',
        'Agora: every',
      ]);
      expect(ConnectionRules.ofHost('new', connections, _projects), [
        'Agora: every',
      ]);
    });

    test('a row says which hosts set it as their own default', () {
      const connection = AccountConnection(
        id: 'agora',
        source: 'Agora Console',
        service: 'Agora',
        only: {'a1', 'a2'},
        items: [_dev, _playground],
      );
      final shown = connection.withHostDefaults([
        {'host': _genie, 'ref': 'agora:PLAYGROUND', 'project': 'p1'},
        {'host': _truck, 'ref': 'Agora:Playground', 'project': null},
        {'host': _truck, 'ref': 'Agora:Playground', 'project': 'gone'},
        {'host': 'gone', 'ref': 'Agora:Playground'},
        {'host': _truck, 'ref': 'Other:Playground'},
      ]);
      expect(ConnectionRules.pills(shown.items[1], _projects, _hosts), [
        'Default in Astation app',
        'Default in truck-genie, on Genie',
        'Default on Truck',
      ]);
      expect(shown.items[0], _dev);
      // A save doesn't carry it.
      expect(shown.toJson(), connection.toJson());
    });

    test(
      'a row lists its places by scope and leaves out ones that are gone',
      () {
        expect(ConnectionRules.places(_production, _projects, _hosts), isEmpty);
        expect(
          ConnectionRules.summary(_production, _projects, _hosts),
          'No access yet',
        );
        expect(
          ConnectionRules.summary(_dev, _projects, _hosts),
          'Test calls for Astation · truck-genie',
        );

        final item = _production.copyWith(
          places: const [
            ConnectionPlace.global,
            ConnectionPlace.host(_studio),
            ConnectionPlace.host('Gone-0000'),
            ConnectionPlace.project('p2'),
            ConnectionPlace.project('deleted'),
            ConnectionPlace.repo(_astation),
            ConnectionPlace.host(_truck),
            ConnectionPlace.repo('git.example.com/team/tool'),
          ],
        );
        final places = ConnectionRules.places(item, _projects, _hosts);
        expect(
          [
            for (final place in places)
              ConnectionRules.placeTitle(place, _projects, _hosts),
          ],
          [
            'Git repo: agora-build/astation',
            'Git repo: git.example.com/team/tool',
            'Project: Astation app',
            'Host: Studio',
            'Host: Truck',
            'Every host',
          ],
        );
        expect(
          [
            for (final place in places)
              ConnectionRules.who(place, _projects, _hosts),
          ],
          [
            'Truck and Genie',
            'No hosts yet: add the repo to a project',
            'No hosts yet',
            'Only Studio',
            'Only Truck',
            'All agents on your account',
          ],
        );
        expect(
          ConnectionRules.summary(item, _projects, _hosts),
          'agora-build/astation, git.example.com/team/tool, Astation app, Studio, Truck, Every host',
        );
      },
    );

    test('a pick sheet nobody touched saves nothing', () {
      final connection = _agora(only: _every);
      final pick = ConnectionPick([connection]);
      expect(pick.all(connection), isTrue);
      expect(pick.say(connection), 'All 4. New ones stay hidden');
      expect(pick.apply(connection), connection);

      // Ticked again one by one, it is the same four.
      pick
        ..tick(connection, _billing, false)
        ..tick(connection, _billing, true);
      expect(pick.say(connection), 'All 4. New ones stay hidden');
      expect(pick.apply(connection), connection);

      final other = ConnectionPick([connection])
        ..tick(connection, _billing, false)
        ..tick(connection, _billing, true)
        ..tick(connection, _billing, false);
      expect(other.apply(connection).only, {'a1', 'a2', 'a3'});
    });

    test('the pick sheet starts from what Atem sees now', () {
      final connection = _agora();
      final pick = ConnectionPick([connection]);
      expect(
        [for (final item in connection.items) pick.ticked(connection, item)],
        [true, true, true, false],
      );
      expect(pick.all(connection), isNull);
      expect(pick.say(connection), '3 of 4. New ones stay hidden');
      expect(pick.note([connection], _projects, _hosts), '');
      expect(pick.apply(connection), connection);
      expect(ConnectionPick.reason, 'Change what Atem can see');
    });

    test('ticking a whole connection ticks what it has now', () {
      final connection = _agora();
      final pick = ConnectionPick([connection])
        ..tick(connection, _billing, true);
      expect(pick.all(connection), isTrue);
      expect(pick.say(connection), 'All 4. New ones stay hidden');
      expect(pick.apply(connection).only, _every);

      pick.tickAll(connection, false);
      expect(pick.all(connection), isFalse);
      expect(pick.say(connection), 'Hidden from Atem');
      expect(pick.apply(connection).only, isEmpty);
      expect(pick.apply(connection).items[0].places, isEmpty);

      pick.tickAll(connection, true);
      expect(pick.say(connection), 'All 4. New ones stay hidden');
      // The save names each one, so it can't cover one that comes later.
      expect(pick.apply(connection).toJson()['only'], ['a1', 'a2', 'a3', 'a4']);
      expect(pick.apply(connection).toJson().containsKey('all'), isFalse);
    });

    test('an item a wholly ticked connection gains later stays hidden', () {
      final before = _agora(items: const [_dev, _playground, _production]);
      final pick = ConnectionPick([before])..tickAll(before, true);
      expect(pick.say(before), 'All 3. New ones stay hidden');
      final saved = pick.apply(before).toJson();

      // Agora Console now has Billing too.
      final connection = AccountConnection.fromJson({
        ...saved,
        'items': [...saved['items']! as List, _billing.toJson()],
      });
      expect(connection.sees(_billing), isFalse);
      expect(connection.hiddenLine, 'Hidden from Atem: Billing');
      expect(ConnectionNames([connection]).entries, hasLength(3));
      final next = ConnectionPick([connection]);
      expect(next.ticked(connection, _billing), isFalse);
      expect(next.all(connection), isNull);
      expect(next.say(connection), '3 of 4. New ones stay hidden');
    });

    test('the pick sheet says what unticking takes away', () {
      final connection = _agora();
      final pick = ConnectionPick([connection])
        ..tick(connection, _playground, false);
      expect(
        pick.note([connection], _projects, _hosts),
        'Agents lose Agora: Playground.',
      );
      pick.tick(connection, _dev, false);
      expect(
        pick.note([connection], _projects, _hosts),
        'Agents lose Agora: Astation dev. Agents lose Agora: Playground. Agora will have no default.',
      );
      // With nothing left there is no default to miss.
      pick.tick(connection, _production, false);
      expect(
        pick.note([connection], _projects, _hosts),
        'Agents lose Agora: Astation dev. Agents lose Agora: Playground.',
      );
      // Nobody could use Production.
      final unused = ConnectionPick([connection])
        ..tick(connection, _production, false);
      expect(unused.note([connection], _projects, _hosts), '');
    });

    test('a pick row says where it is used, else its description', () {
      expect(
        ConnectionPick.detail(
          _dev.copyWith(
            places: const [
              ConnectionPlace.global,
              ConnectionPlace.project('p1'),
            ],
          ),
          _projects,
          _hosts,
        ),
        'Used in truck-genie, every host',
      );
      expect(
        ConnectionPick.detail(_playground, _projects, _hosts),
        'Used in Genie',
      );
      expect(
        ConnectionPick.detail(_billing, _projects, _hosts),
        'Invoices for live customers',
      );
      expect(
        ConnectionPick.detail(_production, _projects, _hosts),
        'No description',
      );
    });

    test('Change access lists every host, the projects, hosts and repos', () {
      final access = ConnectionAccess(_dev, _agora(), _projects, _hosts);
      expect(access.title, 'Access for Agora: Astation dev');
      expect(access.reason, 'Change where agents can use Agora: Astation dev');
      expect(
        [for (final group in access.groups) group.title],
        ['', 'Projects', 'Hosts', 'Git repos'],
      );
      expect(access.groups[0].rows, [
        (
          place: ConnectionPlace.global,
          title: 'Every host',
          detail: 'All agents on your account',
        ),
      ]);
      expect(access.groups[1].rows, [
        (
          place: const ConnectionPlace.project('p1'),
          title: 'truck-genie',
          detail: 'Truck and Genie',
        ),
        (
          place: const ConnectionPlace.project('p2'),
          title: 'Astation app',
          detail: 'No hosts yet',
        ),
      ]);
      expect(
        [for (final row in access.groups[2].rows) row.title],
        ['Genie', 'Studio', 'Truck'],
      );
      expect(access.groups[3].rows, [
        (
          place: const ConnectionPlace.repo(_astation),
          title: 'agora-build/astation',
          detail: 'Agents working in this repo',
        ),
        (
          place: const ConnectionPlace.repo(_atem),
          title: 'agora-build/atem',
          detail: 'Agents working in this repo',
        ),
      ]);

      // A group with nothing to tick isn't listed.
      final bare = ConnectionAccess(_dev, _agora(), const [], const {});
      expect(bare.groups, hasLength(1));
    });

    test('Change access starts from the places still on offer', () {
      final item = _dev.copyWith(
        places: const [
          ConnectionPlace.project('p1'),
          ConnectionPlace.project('deleted'),
          ConnectionPlace.host('Gone-0000'),
          ConnectionPlace.repo('git.example.com/team/tool'),
        ],
      );
      final access = ConnectionAccess(item, _agora(), _projects, _hosts);
      expect(access.ticked(item), {
        const ConnectionPlace.project('p1'),
        const ConnectionPlace.repo('git.example.com/team/tool'),
      });
      // A repo it already has stays on the list.
      expect(
        [for (final row in access.groups[3].rows) row.title],
        [
          'git.example.com/team/tool',
          'agora-build/astation',
          'agora-build/atem',
        ],
      );
      // What the list doesn't offer stays, unless Every host covers it.
      expect(access.places({const ConnectionPlace.host(_genie)}), const [
        ConnectionPlace.host(_genie),
        ConnectionPlace.project('deleted'),
        ConnectionPlace.host('Gone-0000'),
      ]);
      expect(access.places({ConnectionPlace.global}), const [
        ConnectionPlace.global,
      ]);
    });

    test('Change access saves what is ticked, and Every host alone', () {
      final access = ConnectionAccess(_dev, _agora(), _projects, _hosts);
      expect(
        access.places({
          const ConnectionPlace.repo(_astation),
          const ConnectionPlace.host(_genie),
          const ConnectionPlace.project('p2'),
        }),
        const [
          ConnectionPlace.project('p2'),
          ConnectionPlace.host(_genie),
          ConnectionPlace.repo(_astation),
        ],
      );
      // Every host covers the rest.
      expect(
        access.places({
          ConnectionPlace.global,
          const ConnectionPlace.project('p1'),
          const ConnectionPlace.host(_truck),
        }),
        const [ConnectionPlace.global],
      );
      expect(access.places({}), isEmpty);
    });

    test('Change access takes up to 64 places', () {
      final hosts = {for (var i = 0; i < 70; i++) 'host-$i': 'Host $i'};
      final item = _dev.copyWith(places: const []);
      final access = ConnectionAccess(item, _agora(), const [], hosts);
      Set<ConnectionPlace> ticked(int count) => {
        for (var i = 0; i < count; i++) ConnectionPlace.host('host-$i'),
      };
      expect(access.refusal(ticked(64)), isNull);
      expect(access.refusal(ticked(65)), ConnectionAccess.tooMany);
      // Every host is one place, whatever else is ticked.
      expect(access.refusal({...ticked(70), ConnectionPlace.global}), isNull);
    });

    test('Make default offers everywhere or one project', () {
      final choice = ConnectionDefault(
        _playground,
        _agora(),
        _projects,
        _hosts,
      );
      expect(choice.title, 'Make Playground the default Agora?');
      expect(
        choice.text,
        'Agents that ask for Agora without a name get the default. They still need access to it.',
      );
      expect(choice.rows, [
        (
          project: null,
          title: 'Everywhere',
          detail: 'Unless a project has its own',
          reason: 'Make Playground the default Agora',
        ),
        (
          project: 'p1',
          title: 'Only in truck-genie',
          detail: 'Truck and Genie',
          reason: 'Make Playground the default Agora in truck-genie',
        ),
        (
          project: 'p2',
          title: 'Only in Astation app',
          detail: 'No hosts yet',
          reason: 'Make Playground the default Agora in Astation app',
        ),
      ]);
    });

    test('a description is one line within Atem’s bounds', () {
      expect(
        ConnectionDescription.reason(_dev, _agora()),
        'Change the description of Agora: Astation dev',
      );
      expect(
        ConnectionDescription.clean('  Test calls for Astation \n'),
        'Test calls for Astation',
      );
      expect(
        ConnectionDescription.clean('Demos\nand\texperiments'),
        'Demos and experiments',
      );
      expect(ConnectionDescription.clean('a' * 130), 'a' * 120);
      expect(ConnectionDescription.clean('   '), '');
      // No control or format character.
      expect(
        ConnectionDescription.clean('Live\u0000 calls\u200B\u007F'),
        'Live calls',
      );
      // At most 256 bytes, cut between characters.
      expect(ConnectionDescription.clean('語' * 120), '語' * 85);
      expect(ConnectionDescription.clean('🇯🇵' * 40), '🇯🇵' * 32);
    });
  });

  testWidgets('the list names what Atem sees, and Account is one tap back', (
    tester,
  ) async {
    final gateway = _gateway();
    final backs = await _open(tester, gateway);
    expect(find.text('Connections'), findsOneWidget);
    expect(find.text(ConnectionRules.lead), findsOneWidget);
    expect(find.text('AGORA'), findsOneWidget);
    final dev = _key('connection-agora-a1');
    expect(_in(dev, 'Astation dev'), findsOneWidget);
    expect(_in(dev, 'Default'), findsOneWidget);
    expect(_in(dev, 'Test calls for Astation · truck-genie'), findsOneWidget);
    final playground = _key('connection-agora-a2');
    expect(_in(playground, 'Default in Astation app'), findsOneWidget);
    expect(_in(playground, 'Demos and experiments · Genie'), findsOneWidget);
    expect(_in(_key('connection-agora-a3'), 'No access yet'), findsOneWidget);
    expect(_key('connection-agora-a4'), findsNothing);
    expect(find.text('Hidden from Atem: Billing'), findsOneWidget);
    expect(find.text(ConnectionRules.footer), findsOneWidget);
    expect(find.text(ConnectionRules.empty), findsNothing);

    await _tap(tester, _key('connections-back'));
    expect(backs, ['account']);
    await gateway.dispose();

    final none = _gateway(connections: const []);
    await tester.pumpWidget(const SizedBox.shrink());
    await _open(tester, none);
    expect(find.text(ConnectionRules.empty), findsOneWidget);
    expect(tester.widget<FilledButton>(_key('choose-seen')).onPressed, isNull);
    // With none, as while Agora Console isn't connected, Agora.Build is
    // still one tap away.
    await _tap(tester, _key('add-connection'));
    expect(none.lastExternal, Uri.parse('https://dev.agora.build/account/'));
    await none.dispose();
  });

  testWidgets('a connection whose sign-in ended shows what is saved, and '
      'nothing changes until you sign in again', (tester) async {
    const items = [_dev, _playground];
    final gateway = _gateway(
      connections: [
        _agora(only: {'a1', 'a2'}, items: items, needsSignIn: true),
      ],
    );
    await _open(tester, gateway);
    expect(find.text('Needs sign-in'), findsOneWidget);
    expect(
      find.text(ConnectionRules.signedOut('Agora Console')),
      findsOneWidget,
    );
    expect(find.text(ConnectionRules.empty), findsNothing);
    final dev = _key('connection-agora-a1');
    expect(_in(dev, 'Test calls for Astation · truck-genie'), findsOneWidget);
    expect(tester.widget<FilledButton>(_key('choose-seen')).onPressed, isNull);

    await _tap(tester, dev);
    expect(
      tester.widget<TextButton>(_key('change-description')).onPressed,
      isNull,
    );
    await _tap(tester, _key('connections-back'));

    // Signed in again in the browser: the page reads again once it is back.
    await _tap(tester, _key('sign-in-agora'));
    expect(gateway.lastExternal, Uri.parse('https://dev.agora.build/account/'));
    gateway.connections = [_agora()];
    final controller = tester.state<_PageState>(find.byType(_Page)).controller;
    await controller.setForeground(false);
    await tester.pumpAndSettle();
    await controller.setForeground(true);
    await tester.pumpAndSettle();
    expect(find.text('Needs sign-in'), findsNothing);
    expect(
      tester.widget<FilledButton>(_key('choose-seen')).onPressed,
      isNotNull,
    );
    expect(gateway.connections, [_agora()]);
    await gateway.dispose();
  });

  testWidgets('an item’s page shows its description, default, key and access', (
    tester,
  ) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    await _tap(tester, _key('connection-agora-a1'));
    expect(find.text('Agora: Astation dev'), findsOneWidget);
    expect(find.text('Connections'), findsOneWidget); // the way back
    expect(find.text('Get RTC and RTM tokens.'), findsOneWidget);
    expect(
      _in(_key('connection-description'), 'Test calls for Astation'),
      findsOneWidget,
    );
    final isDefault = _key('connection-default');
    expect(_in(isDefault, 'Default Agora'), findsOneWidget);
    expect(
      _in(isDefault, 'Agents get this one when they don’t name one'),
      findsOneWidget,
    );
    expect(_in(isDefault, 'Yes'), findsOneWidget);
    expect(_key('make-default'), findsNothing);
    expect(
      _in(
        _key('connection-key'),
        'Comes from Agora Console. Agents never see it.',
      ),
      findsOneWidget,
    );
    final place = _key('place-project-p1');
    expect(_in(place, 'Project: truck-genie'), findsOneWidget);
    expect(_in(place, 'Truck and Genie'), findsOneWidget);

    await _tap(tester, _key('connections-back'));
    await _tap(tester, _key('connection-agora-a3'));
    expect(find.text('Agora: Production'), findsOneWidget);
    expect(
      _in(_key('connection-description'), ConnectionRules.noDescription),
      findsOneWidget,
    );
    expect(
      _in(_key('connection-default'), 'Agents have to ask for it by name'),
      findsOneWidget,
    );
    expect(_key('make-default'), findsOneWidget);
    expect(find.text(ConnectionRules.noAccess), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Choose what Atem sees saves every tick in one change', (
    tester,
  ) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    await _tap(tester, _key('choose-seen'));
    expect(find.text(ConnectionPick.title), findsOneWidget);
    expect(find.text(ConnectionPick.text), findsOneWidget);
    final all = _key('see-agora');
    expect(_in(all, 'Agora Console'), findsOneWidget);
    expect(_in(all, '3 of 4. New ones stay hidden'), findsOneWidget);
    expect(_tickBox(tester, all).value, isNull);
    expect(_in(_key('see-agora-a1'), 'Used in truck-genie'), findsOneWidget);
    expect(
      _in(_key('see-agora-a4'), 'Invoices for live customers'),
      findsOneWidget,
    );
    expect(_key('pick-note'), findsNothing);

    await _tap(tester, _key('see-agora-a2'));
    await _tap(tester, _key('see-agora-a4'));
    expect(
      tester.widget<Text>(_key('pick-note')).data,
      'Agents lose Agora: Playground.',
    );
    expect(gateway.connectionReasons, isEmpty);
    await _save(tester);
    expect(gateway.connectionReasons, ['Change what Atem can see']);
    final saved = gateway.connections.single;
    expect(saved.only, {'a1', 'a3', 'a4'});
    // Playground is hidden, so it lost its access and its default.
    expect(saved.items[1].places, isEmpty);
    expect(saved.items[1].defaultIn, isEmpty);
    expect(
      [
        for (final entry in gateway.connectionNames!['entries'] as List)
          entry['ref'],
      ],
      ['Agora:Astation dev', 'Agora:Production', 'Agora:Billing'],
    );

    expect(_saveButton, findsNothing);
    expect(find.text(ConnectionPick.saved), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_key('connection-agora-a2'), findsNothing);
    expect(_key('connection-agora-a4'), findsOneWidget);
    expect(find.text('Hidden from Atem: Playground'), findsOneWidget);

    // The connection's own tick takes everything it has now.
    await _tap(tester, _key('choose-seen'));
    await _tap(tester, _key('see-agora'));
    expect(_tickBox(tester, _key('see-agora')).value, isTrue);
    expect(
      _in(_key('see-agora'), 'All 4. New ones stay hidden'),
      findsOneWidget,
    );
    await _tap(tester, _saveButton);
    expect(gateway.connections.single.only, _every);
    await tester.pumpAndSettle();
    expect(find.textContaining('Hidden from Atem'), findsNothing);

    await gateway.dispose();
  });

  testWidgets('an item a wholly ticked connection gained isn’t ticked', (
    tester,
  ) async {
    const staging = ConnectionItem(
      id: 'a5',
      name: 'Staging',
      ref: 'Agora:Staging',
    );
    final gateway = _gateway(
      connections: [
        _agora(
          only: _every,
          items: const [_dev, _playground, _production, _billing, staging],
        ),
      ],
    );
    await _open(tester, gateway);
    expect(find.text('Hidden from Atem: Staging'), findsOneWidget);
    expect(_key('connection-agora-a5'), findsNothing);
    await _tap(tester, _key('choose-seen'));
    expect(_tickBox(tester, _key('see-agora-a5')).value, isFalse);
    expect(_tickBox(tester, _key('see-agora')).value, isNull);
    expect(
      _in(_key('see-agora'), '4 of 5. New ones stay hidden'),
      findsOneWidget,
    );

    // Ticking the connection takes the new one with the rest.
    await _tap(tester, _key('see-agora'));
    expect(
      _in(_key('see-agora'), 'All 5. New ones stay hidden'),
      findsOneWidget,
    );
    await _save(tester);
    expect(gateway.connections.single.only, {..._every, 'a5'});
    await tester.pumpAndSettle();
    expect(_key('connection-agora-a5'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an item Atem can’t refer to can’t be ticked', (tester) async {
    const twin = ConnectionItem(
      id: 'a5',
      name: 'astation DEV',
      ref: 'Agora:astation DEV',
    );
    final gateway = _gateway(
      connections: [
        _agora(items: const [_dev, _playground, _production, _billing, twin]),
      ],
    );
    await _open(tester, gateway);
    expect(
      find.text('Hidden from Atem: Billing, astation DEV'),
      findsOneWidget,
    );
    await _tap(tester, _key('choose-seen'));
    final tick = _tickBox(tester, _key('see-agora-a5'));
    expect(tick.value, isFalse);
    expect(tick.onChanged, isNull);
    expect(
      _in(_key('see-agora'), '3 of 5. New ones stay hidden'),
      findsOneWidget,
    );
    await gateway.dispose();
  });

  testWidgets('Change access saves the ticked places, and Every host alone', (
    tester,
  ) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    await _tap(tester, _key('connection-agora-a1'));
    await _tap(tester, _key('change-access'));
    expect(find.text('Access for Agora: Astation dev'), findsOneWidget);
    expect(find.text(ConnectionAccess.text), findsOneWidget);
    expect(_tickBox(tester, _key('access-project-p1')).value, isTrue);
    expect(
      _in(_key('access-host-$_truck'), 'All agents on this host'),
      findsOneWidget,
    );
    expect(
      _in(_key('access-repo-$_atem'), 'Agents working in this repo'),
      findsOneWidget,
    );

    await _tap(tester, _key('access-host-$_truck'));
    await _tap(tester, _key('access-repo-$_atem'));
    await _save(tester);
    expect(gateway.connectionReasons, [
      'Change where agents can use Agora: Astation dev',
    ]);
    expect(gateway.connections.single.items[0].places, const [
      ConnectionPlace.project('p1'),
      ConnectionPlace.host(_truck),
      ConnectionPlace.repo(_atem),
    ]);
    expect(find.text(ConnectionAccess.saved), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_in(_key('place-host-$_truck'), 'Host: Truck'), findsOneWidget);
    expect(_in(_key('place-host-$_truck'), 'Only Truck'), findsOneWidget);
    expect(
      _in(_key('place-repo-$_atem'), 'No hosts yet: add the repo to a project'),
      findsOneWidget,
    );

    // Every host covers the rest: the others can't be changed, and aren't
    // saved.
    await _tap(tester, _key('change-access'));
    await _tap(tester, _key('access-global-'));
    expect(_tickBox(tester, _key('access-project-p1')).onChanged, isNull);
    expect(_tickBox(tester, _key('access-global-')).onChanged, isNotNull);
    await _tap(tester, _saveButton);
    expect(gateway.connections.single.items[0].places, const [
      ConnectionPlace.global,
    ]);
    await tester.pumpAndSettle();
    final everywhere = _key('place-global-');
    expect(_in(everywhere, 'Every host'), findsOneWidget);
    expect(_in(everywhere, 'All agents on your account'), findsOneWidget);
    expect(_key('place-project-p1'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('Make default sets it everywhere, or in one project', (
    tester,
  ) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    await _tap(tester, _key('connection-agora-a3'));
    await _tap(tester, _key('make-default'));
    expect(find.text('Make Production the default Agora?'), findsOneWidget);
    expect(
      _in(_key('default-in-'), 'Unless a project has its own'),
      findsOneWidget,
    );
    expect(_in(_key('default-in-p1'), 'Truck and Genie'), findsOneWidget);
    await _tap(tester, _key('default-in-p2'));
    await _save(tester);
    expect(gateway.connectionReasons, [
      'Make Production the default Agora in Astation app',
    ]);
    var items = gateway.connections.single.items;
    expect(items[2].defaultIn, ['p2']);
    // The project has one default, and the one everywhere stays.
    expect(items[1].defaultIn, isEmpty);
    expect(items[0].isDefault, isTrue);
    expect(find.text(ConnectionDefault.saved), findsOneWidget);
    await tester.pumpAndSettle();
    expect(
      _in(_key('connection-default'), 'Only in Astation app'),
      findsOneWidget,
    );

    // Everywhere is picked until a project is.
    await _tap(tester, _key('make-default'));
    await _tap(tester, _saveButton);
    expect(gateway.connectionReasons.last, 'Make Production the default Agora');
    items = gateway.connections.single.items;
    expect(
      [for (final item in items) item.isDefault],
      [false, false, true, false],
    );
    expect(gateway.connectionNames!['defaults'], [
      {'service': 'Agora', 'ref': 'Agora:Production'},
      {'service': 'Agora', 'ref': 'Agora:Production', 'project_id': 'p2'},
    ]);
    await tester.pumpAndSettle();
    expect(_in(_key('connection-default'), 'Yes'), findsOneWidget);
    expect(_key('make-default'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a description is saved as one trimmed line', (tester) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    await _tap(tester, _key('connection-agora-a3'));
    await _tap(tester, _key('change-description'));
    expect(find.text(ConnectionDescription.text), findsOneWidget);
    expect(find.text(ConnectionDescription.placeholder), findsOneWidget);
    await tester.enterText(
      _key('connection-description-field'),
      '  Live calls for customers ',
    );
    await _save(tester);
    expect(gateway.connectionReasons, [
      'Change the description of Agora: Production',
    ]);
    expect(
      gateway.connections.single.items[2].description,
      'Live calls for customers',
    );
    expect(find.text(ConnectionDescription.saved), findsOneWidget);
    await tester.pumpAndSettle();
    expect(
      _in(_key('connection-description'), 'Live calls for customers'),
      findsOneWidget,
    );
    await gateway.dispose();
  });

  testWidgets('a change that isn’t confirmed stays on its sheet, unsaved', (
    tester,
  ) async {
    final gateway = _gateway()..connectionFailure = 'Nothing was saved.';
    await _open(tester, gateway);
    await _tap(tester, _key('connection-agora-a1'));
    await _tap(tester, _key('change-access'));
    await _tap(tester, _key('access-host-$_truck'));
    await _tap(tester, _saveButton);
    expect(
      tester.widget<Text>(_key('sheet-problem')).data,
      'Nothing was saved.',
    );
    expect(gateway.connections.single, _agora());

    // The same sheet saves once the check passes.
    gateway.connectionFailure = null;
    await _tap(tester, _saveButton);
    expect(gateway.connections.single.items[0].places, hasLength(2));
    expect(_saveButton, findsNothing);
    await tester.pumpAndSettle();

    // Saving with nothing changed asks for no check.
    await _tap(tester, _key('change-access'));
    await _save(tester);
    expect(gateway.connectionReasons, hasLength(1));
    expect(find.text(ConnectionAccess.saved), findsNothing);
    await tester.pumpAndSettle();
    expect(_saveButton, findsNothing);
    await gateway.dispose();
  });

  testWidgets('a pick sheet nobody touched asks for no check', (tester) async {
    final connection = _agora(only: _every);
    final gateway = _gateway(connections: [connection]);
    await _open(tester, gateway);
    await _tap(tester, _key('choose-seen'));
    expect(_tickBox(tester, _key('see-agora')).value, isTrue);
    expect(
      _in(_key('see-agora'), 'All 4. New ones stay hidden'),
      findsOneWidget,
    );
    await _save(tester);
    expect(gateway.connectionReasons, isEmpty);
    expect(gateway.connections.single, connection);
    expect(find.text(ConnectionPick.saved), findsNothing);
    await tester.pumpAndSettle();
    expect(_saveButton, findsNothing);
    await gateway.dispose();
  });

  testWidgets('a save keeps the places this phone doesn’t list', (
    tester,
  ) async {
    final item = _dev.copyWith(
      places: const [
        ConnectionPlace.project('p1'),
        ConnectionPlace.project('deleted'),
        ConnectionPlace.host('Gone-0000'),
        ConnectionPlace.host(_truck),
        ConnectionPlace.repo('git.example.com/team/tool'),
      ],
      defaultIn: const ['unlisted'],
    );
    final gateway = _gateway(
      connections: [
        _agora(items: [item, _playground, _production, _billing]),
      ],
    );
    await _open(tester, gateway);
    await _tap(tester, _key('connection-agora-a3'));
    await _tap(tester, _key('change-description'));
    await tester.enterText(_key('connection-description-field'), 'Live calls');
    await _save(tester);
    List<Object?> scopes() =>
        (gateway.connectionNames!['entries'] as List).first['scopes'] as List;
    expect(scopes(), [
      {'scope': 'project', 'id': 'p1'},
      {'scope': 'project', 'id': 'deleted'},
      {'scope': 'host', 'id': 'Gone-0000'},
      {'scope': 'host', 'id': _truck},
      {'scope': 'repo', 'id': 'git.example.com/team/tool'},
    ]);
    expect(
      gateway.connectionNames!['defaults'],
      contains(
        equals({
          'service': 'Agora',
          'ref': 'Agora:Astation dev',
          'project_id': 'unlisted',
        }),
      ),
    );

    // They aren't shown, and a change of access keeps them too.
    await _tap(tester, _key('connections-back'));
    await _tap(tester, _key('connection-agora-a1'));
    expect(_key('place-project-p1'), findsOneWidget);
    expect(_key('place-project-deleted'), findsNothing);
    expect(_key('place-host-Gone-0000'), findsNothing);
    await _tap(tester, _key('change-access'));
    await _tap(tester, _key('access-project-p1'));
    await _save(tester);
    expect(scopes(), [
      {'scope': 'host', 'id': _truck},
      {'scope': 'repo', 'id': 'git.example.com/team/tool'},
      {'scope': 'project', 'id': 'deleted'},
      {'scope': 'host', 'id': 'Gone-0000'},
    ]);
    await tester.pumpAndSettle();
    await gateway.dispose();
  });

  testWidgets('Make default takes it from the service’s other keys', (
    tester,
  ) async {
    const second = AccountConnection(
      id: 'agora-2',
      source: 'Agora Console',
      service: 'Agora',
      only: {'b1'},
      items: [ConnectionItem(id: 'b1', name: 'Second', ref: 'Agora:Second')],
    );
    // A key added by hand for the same service, in another case.
    const spare = ScopedItem(
      id: 'n1',
      kind: ScopedKind.credential,
      name: 'AGORA_SPARE_KEY',
      scope: ConnectionPlace.global,
      service: 'agora',
      isDefault: true,
    );
    final gateway = _gateway(connections: [_agora(), second])
      ..scoped = const [spare];
    await _open(tester, gateway);
    expect(_in(_key('connection-agora-a1'), 'Default'), findsOneWidget);
    await _tap(tester, _key('connection-agora-2-b1'));
    await _tap(tester, _key('make-default'));
    await _save(tester);
    expect(gateway.connectionReasons, ['Make Second the default Agora']);
    expect(gateway.connections[0].items[0].isDefault, isFalse);
    expect(gateway.connections[1].items[0].isDefault, isTrue);
    expect(gateway.scoped.single, spare.copyWith(isDefault: false));
    expect(gateway.connectionNames!['defaults'], [
      {'service': 'Agora', 'ref': 'Agora:Playground', 'project_id': 'p2'},
      {'service': 'Agora', 'ref': 'Agora:Second'},
    ]);
    await tester.pumpAndSettle();
    await _tap(tester, _key('connections-back'));
    expect(_in(_key('connection-agora-a1'), 'Default'), findsNothing);
    expect(_in(_key('connection-agora-2-b1'), 'Default'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets(
    'a read that fails after a save shows, and changes wait for one',
    (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await _tap(tester, _key('connection-agora-a3'));
      await _tap(tester, _key('change-description'));
      await tester.enterText(
        _key('connection-description-field'),
        'Live calls',
      );
      gateway.connectionReadFailure = 'Station didn’t answer.';
      await _save(tester);
      await tester.pumpAndSettle();

      // The change was saved, but the page still shows the read before it.
      expect(gateway.connections.single.items[2].description, 'Live calls');
      expect(_saveButton, findsNothing);
      expect(find.text('Station didn’t answer.'), findsOneWidget);
      expect(
        _in(_key('connection-description'), ConnectionRules.noDescription),
        findsOneWidget,
      );
      TextButton button(String key) => tester.widget(_key(key));
      expect(button('change-description').onPressed, isNull);
      expect(button('make-default').onPressed, isNull);
      expect(button('change-access').onPressed, isNull);

      gateway.connectionReadFailure = null;
      await _tap(tester, find.text('Try again'));
      expect(find.text('Station didn’t answer.'), findsNothing);
      expect(_in(_key('connection-description'), 'Live calls'), findsOneWidget);
      expect(button('change-description').onPressed, isNotNull);
      await _tap(tester, _key('connections-back'));
      expect(
        tester.widget<FilledButton>(_key('choose-seen')).onPressed,
        isNotNull,
      );
      await gateway.dispose();
    },
  );

  testWidgets(
    'a save based on an old read isn’t made: the page reads again and says so',
    (tester) async {
      final gateway = _gateway();
      await _open(tester, gateway);
      await _tap(tester, _key('connection-agora-a1'));
      await _tap(tester, _key('change-access'));
      await _tap(tester, _key('access-host-$_truck'));

      // Another device hides Playground meanwhile.
      final theirs = _agora(only: const {'a1', 'a3'});
      gateway
        ..connections = [theirs]
        ..connectionRevision += 1;
      await _save(tester);
      expect(gateway.connections.single, theirs);
      expect(gateway.connectionReasons, isEmpty);
      expect(_in(_key('note'), changedElsewhere), findsOneWidget);
      // The sheet, which held the old state, is gone.
      expect(_saveButton, findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));
      await _tap(tester, _key('connections-back'));
      expect(_key('connection-agora-a2'), findsNothing);

      // Made again on what the page now shows, the change is saved.
      await _tap(tester, _key('connection-agora-a1'));
      await _tap(tester, _key('change-access'));
      await _tap(tester, _key('access-host-$_truck'));
      await _save(tester);
      expect(gateway.connections.single.only, {'a1', 'a3'});
      expect(gateway.connections.single.items[0].places, hasLength(2));
      await tester.pumpAndSettle();
      await gateway.dispose();
    },
  );

  testWidgets('Add a connection and Manage open Agora.Build', (tester) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    final account = Uri.parse('https://dev.agora.build/account/');
    await _tap(tester, _key('add-connection'));
    expect(gateway.lastExternal, account);
    gateway.lastExternal = null;
    await _tap(tester, _key('connection-agora-a1'));
    await _tap(tester, _key('manage-connection'));
    expect(gateway.lastExternal, account);
    await gateway.dispose();
  });

  testWidgets('connections no device can open are started over', (
    tester,
  ) async {
    final gateway = _gateway()..credentialsLost = true;
    await _open(tester, gateway);
    expect(find.text(StartOver.text), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(_key('choose-seen'), findsNothing);

    await _tap(tester, _key('start-over'));
    await _tap(tester, _key('confirm-start-over'));
    expect(find.text(StartOver.text), findsNothing);
    // Every item waits to be ticked again.
    expect(_key('connection-agora-a1'), findsNothing);
    expect(_key('hidden-agora'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(_key('choose-seen')).onPressed,
      isNotNull,
    );
    await gateway.dispose();
  });

  group('a phone not yet allowed to use Agora.Build', () {
    final proceed = _key('continue-to-portal');

    testWidgets('offers to continue there, then lists the connections', (
      tester,
    ) async {
      final gateway = _gateway()..portalAllowed = false;
      await _open(tester, gateway);
      // The page's own words, whatever the phone's native side says.
      expect(find.text(portalConsent), findsOneWidget);
      expect(find.text('Allow this phone on Agora.Build.'), findsNothing);
      expect(_in(proceed, continueToPortal), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      expect(find.text(ConnectionRules.lead), findsNothing);
      expect(_key('choose-seen'), findsNothing);
      expect(gateway.portalRequests, 0);

      await _tap(tester, proceed);
      expect(gateway.portalRequests, 1);
      expect(find.text(portalConsent), findsNothing);
      expect(proceed, findsNothing);
      expect(_key('connection-agora-a1'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(_key('choose-seen')).onPressed,
        isNotNull,
      );
      await gateway.dispose();
    });

    testWidgets('says why it wasn’t allowed, and offers it again', (
      tester,
    ) async {
      final gateway = _gateway()
        ..portalAllowed = false
        ..portalFailure = 'Account sign-in was cancelled.';
      await _open(tester, gateway);
      await _tap(tester, proceed);
      expect(find.text('Account sign-in was cancelled.'), findsOneWidget);
      expect(find.text(portalConsent), findsNothing);
      expect(proceed, findsNothing);
      expect(_key('connection-agora-a1'), findsNothing);

      await _tap(tester, find.text('Try again'));
      expect(find.text('Account sign-in was cancelled.'), findsNothing);
      expect(find.text(portalConsent), findsOneWidget);
      expect(gateway.portalRequests, 1);

      gateway.portalFailure = null;
      await _tap(tester, proceed);
      expect(gateway.portalRequests, 2);
      expect(_key('connection-agora-a1'), findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('another failure shows its message with Try again', (
      tester,
    ) async {
      final gateway = _gateway()
        ..connectionReadFailure = 'Station didn’t answer.';
      await _open(tester, gateway);
      expect(find.text('Station didn’t answer.'), findsOneWidget);
      expect(proceed, findsNothing);
      expect(gateway.portalRequests, 0);

      gateway.connectionReadFailure = null;
      await _tap(tester, find.text('Try again'));
      expect(find.text('Station didn’t answer.'), findsNothing);
      expect(_key('connection-agora-a1'), findsOneWidget);
      await gateway.dispose();
    });
  });

  group('Account’s Connections row', () {
    final row = find.widgetWithText(ListTile, 'Connections');

    testWidgets('opens Connections on a manager phone, and Account again', (
      tester,
    ) async {
      final gateway = _gateway();
      await launch(tester, gateway, null);
      await tapTab(tester, 'Account');
      expect(row, findsOneWidget);
      // Under Credentials.
      expect(
        tester.getTopLeft(row).dy,
        tester.getBottomLeft(find.widgetWithText(ListTile, 'Credentials')).dy,
      );
      await _tap(tester, row);
      expect(row, findsNothing);
      expect(find.text(ConnectionRules.lead), findsOneWidget);
      expect(_key('connection-agora-a1'), findsOneWidget);

      await _tap(tester, _key('connections-back'));
      expect(_key('connections-back'), findsNothing);
      expect(row, findsOneWidget);

      // Leaving the tab closes the page.
      await _tap(tester, row);
      await tapTab(tester, 'Chats');
      await tapTab(tester, 'Account');
      expect(_key('connections-back'), findsNothing);
      expect(row, findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('a connection’s row in Credentials opens its page', (
      tester,
    ) async {
      final gateway = _gateway();
      await launch(tester, gateway, null);
      await tapTab(tester, 'Account');
      await _tap(tester, find.widgetWithText(ListTile, 'Credentials'));
      await _tap(tester, _key('connected-agora-a1'));
      expect(_key('connected-agora-a1'), findsNothing);
      expect(find.text(ConnectionRules.lead), findsNothing);
      expect(_key('connection-description'), findsOneWidget);

      await _tap(tester, _key('connections-back'));
      expect(_key('connection-agora-a1'), findsOneWidget);
      await _tap(tester, _key('connections-back'));
      expect(row, findsOneWidget);

      // Account's own row still opens the list.
      await _tap(tester, row);
      expect(_key('connection-agora-a1'), findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('Projects is the row above Credentials, and opens', (
      tester,
    ) async {
      final gateway = _gateway();
      await launch(tester, gateway, null);
      await tapTab(tester, 'Account');
      final projects = find.widgetWithText(ListTile, 'Projects');
      expect(
        tester.getBottomLeft(projects).dy,
        tester.getTopLeft(find.widgetWithText(ListTile, 'Credentials')).dy,
      );
      await _tap(tester, projects);
      expect(_key('projects-back'), findsOneWidget);
      expect(row, findsNothing);

      await _tap(tester, _key('projects-back'));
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
      expect(find.text('Go back and open Connections again.'), findsOneWidget);
      await _tap(tester, _key('connections-back'));
      expect(row, findsNothing);
      await gateway.dispose();
    });
  });
}
