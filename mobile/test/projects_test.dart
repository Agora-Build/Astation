import 'dart:async';

import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/projects.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway;

const _truck = 'Truck-1a2b3c4d';
const _genie = 'genie-preview';
const _studio = 'studio-preview';
const _astation = 'github.com/agora-build/astation';
const _atem = 'github.com/agora-build/atem';

AccountProject _project({
  String id = 'p1',
  String name = 'truck-genie',
  List<String> hosts = const [_genie, _truck],
  bool messaging = true,
  List<String> repos = const [_astation],
}) => AccountProject(
  id: id,
  name: name,
  address: AccountProject.addressFrom(name)!,
  hosts: hosts,
  messaging: messaging,
  repos: repos,
);

/// The page as Account would show it, on a manager phone with Genie
/// (connected), Studio (offline) and Truck (available).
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
                : ProjectsPage(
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

ManagerGateway _gateway({List<AccountProject> projects = const []}) =>
    ManagerGateway()
      ..extraHosts = const [
        HostSummary(
          id: _truck,
          name: 'Truck',
          platform: 'macOS',
          status: HostStatus.available,
          pairedOn: 'this phone',
        ),
      ]
      ..projects = projects
      ..seenRepos = [_astation, _atem];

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

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _in(Finder row, String text) =>
    find.descendant(of: row, matching: find.text(text));
final _saveButton = _key('sheet-save');
CheckboxListTile _tickBox(WidgetTester tester, Finder tick) => tester.widget(
  find.descendant(of: tick, matching: find.byType(CheckboxListTile)),
);

void main() {
  group('a project', () {
    test('says how many hosts it has and whether messaging is on', () {
      expect(_project().summary, '2 hosts · Messaging on');
      expect(
        _project(hosts: const [_genie], messaging: false).summary,
        '1 host · Messaging off',
      );
    });

    test('gets its address from the name’s ASCII letters and digits', () {
      expect(AccountProject.addressFrom('truck-genie'), 'truck-genie');
      expect(AccountProject.addressFrom('Astation app'), 'Astation-app');
      expect(
        AccountProject.addressFrom('  Portal — release #2 '),
        'Portal-release-2',
      );
      expect(AccountProject.addressFrom('私のプロジェクト'), isNull);
      expect(AccountProject.addressFrom('Astation'), isNull);
      final long = AccountProject.addressFrom('${'a' * 31} b c')!;
      expect(long, 'a' * 31);
    });

    test('keeps a remote without its scheme or .git, in lowercase', () {
      expect(
        AccountProject.repo(' https://GitHub.com/Agora-Build/Astation.git '),
        _astation,
      );
      expect(AccountProject.repo('   '), isNull);
      expect(AccountProject.shortName(_astation), 'agora-build/astation');
      expect(AccountProject.shortName('gitlab.com/a/b'), 'gitlab.com/a/b');
    });

    test('gets a random lowercase UUID', () {
      final id = AccountProject.newId();
      expect(
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(id),
        isTrue,
        reason: id,
      );
      expect(AccountProject.newId(), isNot(id));
    });

    test('reads back what it writes, and refuses anything else', () {
      final project = _project();
      expect(AccountProject.fromJson(project.toJson()), project);
      for (final bad in [
        {...project.toJson(), 'id': ''},
        {...project.toJson(), 'messaging': 'yes'},
        {
          ...project.toJson(),
          'hosts': [1],
        },
        {...project.toJson()}..remove('repos'),
      ]) {
        expect(() => AccountProject.fromJson(bad), throwsFormatException);
      }
    });
  });

  group('the page’s rules', () {
    final existing = [_project()];

    test('a new project needs a name that gives a free address', () {
      ProjectEdit create(String name, {List<String> hosts = const []}) =>
          ProjectRules.create(
            name: name,
            hosts: hosts,
            repos: const [],
            messaging: false,
            existing: existing,
          );
      expect(create('  ').text, ProjectRules.noName);
      expect(create('プロジェクト').text, ProjectRules.noAddress);
      expect(create('astation').text, ProjectRules.noAddress);
      expect(create('Truck-Genie').text, ProjectRules.nameTaken);
      expect(create('truck genie').text, ProjectRules.nameTaken);
      for (final refused in [create('  '), create('Truck-Genie')]) {
        expect(refused.project, isNull);
      }
    });

    test('a new project keeps its hosts, sorts its repos and says Create', () {
      final edit = ProjectRules.create(
        name: ' Portal release ',
        hosts: const [_truck, _genie],
        repos: const [_atem, _astation],
        messaging: true,
        existing: existing,
        id: 'p2',
      );
      expect(
        edit.project,
        const AccountProject(
          id: 'p2',
          name: 'Portal release',
          address: 'Portal-release',
          hosts: [_truck, _genie],
          messaging: true,
          repos: [_astation, _atem],
        ),
      );
      expect(edit.text, 'Create Portal release');
    });

    test('messaging needs two hosts', () {
      final edit = ProjectRules.create(
        name: 'Solo',
        hosts: const [_genie],
        repos: const [],
        messaging: true,
        existing: existing,
      );
      expect(edit.project, isNull);
      expect(edit.text, ProjectRules.needsTwoHosts);
      final fewer = ProjectRules.hosts(_project(), const [_genie]);
      expect(fewer.project!.messaging, isFalse);
      expect(fewer.project!.hosts, [_genie]);
      expect(fewer.text, 'Change the hosts in truck-genie');
      expect(
        ProjectRules.hosts(_project(), const [
          _genie,
          _studio,
        ]).project!.messaging,
        isTrue,
      );
    });

    test('a rename keeps the ID and moves the address with the name', () {
      final other = _project(id: 'p2', name: 'Astation app');
      final edit = ProjectRules.rename(_project(), 'Night shift', [
        _project(),
        other,
      ]);
      expect(edit.project!.id, 'p1');
      expect(edit.project!.name, 'Night shift');
      expect(edit.project!.address, 'Night-shift');
      expect(edit.text, 'Rename truck-genie');
      // Its own name in another case is free; another project's isn't.
      expect(
        ProjectRules.rename(_project(), 'Truck-Genie', [
          _project(),
          other,
        ]).project,
        isNotNull,
      );
      expect(
        ProjectRules.rename(_project(), 'astation APP', [
          _project(),
          other,
        ]).text,
        ProjectRules.nameTaken,
      );
    });

    test('repos take the ticked ones and a typed one, once and sorted', () {
      final edit = ProjectRules.repos(_project(), const [
        _astation,
      ], 'https://github.com/Agora-Build/Atem.git');
      expect(edit.project!.repos, [_astation, _atem]);
      expect(edit.text, 'Change the repos in truck-genie');
      expect(
        ProjectRules.repos(_project(), const [
          _astation,
        ], _astation).project!.repos,
        [_astation],
      );
      expect(ProjectRules.repos(_project(), const [], ' ').project!.repos, []);
    });

    test('the Messaging row says who can message, or what is missing', () {
      expect(
        ProjectRules.messaging(_project(), const ['Genie', 'Truck']),
        'Genie and Truck can send each other messages and tasks',
      );
      expect(
        ProjectRules.messaging(_project(messaging: false), const []),
        'These hosts can’t message each other',
      );
      expect(
        ProjectRules.messaging(
          _project(hosts: const [_genie], messaging: false),
          const [],
        ),
        'Add at least two hosts first',
      );
      expect(ProjectRules.names(const ['A', 'B', 'C']), 'A, B and C');
      expect(
        ProjectRules.enable(_project(), const ['Genie', 'Truck']).text,
        'Let Genie and Truck message each other',
      );
      expect(
        ProjectRules.turnOff(_project()).text,
        'Turn off messaging in truck-genie',
      );
    });
  });

  testWidgets('the list names each project, and Account is one tap back', (
    tester,
  ) async {
    final gateway = _gateway();
    final backs = await _open(tester, gateway);
    expect(find.text('Projects'), findsOneWidget);
    expect(find.text(ProjectRules.lead), findsOneWidget);
    expect(find.text(ProjectRules.noProjects), findsOneWidget);

    await _tap(tester, _key('projects-back'));
    expect(backs, ['account']);
    await gateway.dispose();

    final filled = _gateway(
      projects: [
        _project(),
        _project(id: 'p2', name: 'Astation app', messaging: false),
      ],
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await _open(tester, filled);
    expect(find.text(ProjectRules.noProjects), findsNothing);
    expect(_in(_key('project-p1'), 'truck-genie'), findsOneWidget);
    expect(_in(_key('project-p1'), '2 hosts · Messaging on'), findsOneWidget);
    expect(_in(_key('project-p2'), '2 hosts · Messaging off'), findsOneWidget);
    await filled.dispose();
  });

  testWidgets('Add project saves one change and opens the new project', (
    tester,
  ) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    await _tap(tester, _key('add-project'));
    expect(find.text('Add project'), findsNWidgets(2));
    expect(_in(_key('tick-host-$_genie'), 'Connected'), findsOneWidget);
    expect(_in(_key('tick-repo-$_atem'), 'Seen on your hosts'), findsOneWidget);

    // Nothing is saved without a name, or with messaging and one host.
    await _tap(tester, _saveButton);
    expect(find.text(ProjectRules.noName), findsOneWidget);
    await tester.enterText(_key('project-name'), 'Portal release');
    await _tap(tester, _key('tick-host-$_genie'));
    await _tap(tester, _saveButton);
    expect(find.text(ProjectRules.needsTwoHosts), findsOneWidget);
    expect(gateway.projects, isEmpty);

    await _tap(tester, _key('tick-host-$_truck'));
    await _tap(tester, _key('tick-repo-$_atem'));
    await _tap(tester, _saveButton);
    expect(gateway.projectReasons, ['Create Portal release']);
    final saved = gateway.projects.single;
    expect(saved.name, 'Portal release');
    expect(saved.address, 'Portal-release');
    expect(saved.hosts, [_genie, _truck]);
    expect(saved.repos, [_atem]);
    expect(saved.messaging, isTrue);

    // The sheet is gone and the new project's page shows.
    expect(_saveButton, findsNothing);
    expect(find.text('Portal release'), findsOneWidget);
    expect(
      _in(
        _key('project-messaging'),
        'Genie and Truck can send each other messages and tasks',
      ),
      findsOneWidget,
    );
    await gateway.dispose();
  });

  testWidgets('a host Station doesn’t reach joins only with its key on file', (
    tester,
  ) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    await _tap(tester, _key('add-project'));
    final studio = _key('tick-host-$_studio');
    expect(_in(studio, 'Offline · ${ProjectRules.cannotJoin}'), findsOneWidget);
    expect(_tickBox(tester, studio).onChanged, isNull);
    await gateway.dispose();

    final keyed = _gateway()..projectKeys = {_studio};
    await tester.pumpWidget(const SizedBox.shrink());
    await _open(tester, keyed);
    await _tap(tester, _key('add-project'));
    expect(_in(studio, 'Offline'), findsOneWidget);
    expect(_tickBox(tester, studio).onChanged, isNotNull);
    await keyed.dispose();
  });

  testWidgets('a project’s page shows its messaging, hosts and repos', (
    tester,
  ) async {
    final gateway = _gateway(projects: [_project()]);
    await _open(tester, gateway);
    await _tap(tester, _key('project-p1'));
    expect(find.text('truck-genie'), findsOneWidget);
    expect(find.text('Projects'), findsOneWidget); // the way back
    final truck = _key('project-host-$_truck');
    expect(_in(truck, 'Truck'), findsOneWidget);
    expect(_in(truck, 'Paired on this phone'), findsOneWidget);
    expect(_in(truck, 'Available'), findsOneWidget);
    expect(_in(_key('project-host-$_genie'), 'Connected'), findsOneWidget);
    final repo = _key('project-repo-$_astation');
    expect(_in(repo, 'agora-build/astation'), findsOneWidget);
    expect(_in(repo, 'Hosts use their own checkout'), findsOneWidget);
    // It opens on Overview, beside what its agents can use and its activity.
    for (final tab in const [
      'Overview',
      'Credentials',
      'Memory',
      'Vault',
      'Activity',
    ]) {
      expect(find.text(tab), findsOneWidget);
    }

    await _tap(tester, _key('projects-back'));
    expect(_key('project-p1'), findsOneWidget);
    await gateway.dispose();
  });

  test('a host says which device paired it, and its short name', () {
    HostSummary host(Map<String, Object?> more) => HostSummary.fromJson({
      'id': _truck,
      'name': 'Truck',
      'platform': 'macOS',
      ...more,
    });
    expect(host({}).pairedOn, isNull);
    expect(host({}).shortName, 'Truck');
    final named = host({'pairedOn': 'iPhone', 'hostName': 'Studio Mac'});
    expect(named.pairedOn, 'iPhone');
    expect(named.shortName, '\u2068Studio Mac\u2069');
  });

  testWidgets('two hosts with one name show their IDs', (tester) async {
    final gateway =
        _gateway(
            projects: [
              _project(hosts: const [_truck, 'x']),
            ],
          )
          ..extraHosts = const [
            HostSummary(
              id: _truck,
              name: 'Truck',
              platform: 'macOS',
              status: null,
            ),
            HostSummary(
              id: 'x',
              name: 'Truck',
              platform: 'macOS',
              status: null,
            ),
          ];
    await _open(tester, gateway);
    await _tap(tester, _key('project-p1'));
    expect(_in(_key('project-host-$_truck'), _truck), findsOneWidget);
    expect(_in(_key('project-host-x'), 'Truck · x'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets(
    'messaging turns on from its sheet and off with the check alone',
    (tester) async {
      final gateway = _gateway(projects: [_project(messaging: false)]);
      await _open(tester, gateway);
      await _tap(tester, _key('project-p1'));
      expect(
        _in(_key('project-messaging'), 'These hosts can’t message each other'),
        findsOneWidget,
      );
      await tester.tap(_key('messaging-on'));
      await tester.pumpAndSettle();
      expect(find.text('Enable messaging?'), findsOneWidget);
      expect(
        find.text(ProjectRules.enableText(const ['Genie', 'Truck'])),
        findsOneWidget,
      );
      expect(gateway.projectReasons, isEmpty);
      await tester.tap(_saveButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.projects.single.messaging, isTrue);
      expect(gateway.projectReasons, [
        'Let Genie and Truck message each other',
      ]);
      expect(find.text('Messaging is on.'), findsOneWidget);
      await tester.pumpAndSettle();

      await tester.tap(_key('messaging-off'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.projects.single.messaging, isFalse);
      expect(gateway.projectReasons.last, 'Turn off messaging in truck-genie');
      expect(find.text('Messaging is off.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(_key('messaging-on'), findsOneWidget);
      await gateway.dispose();
    },
  );

  testWidgets('unticking down to one host turns messaging off', (tester) async {
    final gateway = _gateway(projects: [_project()]);
    await _open(tester, gateway);
    await _tap(tester, _key('project-p1'));
    await tester.tap(_key('change-hosts'));
    await tester.pumpAndSettle();
    expect(find.text('Hosts in truck-genie'), findsOneWidget);
    expect(find.text(ProjectRules.hostsText), findsOneWidget);
    await _tap(tester, _key('tick-host-$_truck'));
    await _tap(tester, _saveButton);
    final saved = gateway.projects.single;
    expect(saved.hosts, [_genie]);
    expect(saved.messaging, isFalse);
    expect(gateway.projectReasons, ['Change the hosts in truck-genie']);
    expect(_key('project-host-$_truck'), findsNothing);
    expect(
      _in(_key('project-messaging'), 'Add at least two hosts first'),
      findsOneWidget,
    );
    expect(_key('messaging-on'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('repos are ticked from the hosts’ own, or typed', (tester) async {
    final gateway = _gateway(projects: [_project()]);
    await _open(tester, gateway);
    await _tap(tester, _key('project-p1'));
    await tester.tap(_key('change-repos'));
    await tester.pumpAndSettle();
    expect(find.text('Repos in truck-genie'), findsOneWidget);
    await _tap(tester, _key('tick-repo-$_astation'));
    await _tap(tester, _key('tick-repo-$_atem'));
    await tester.enterText(
      _key('project-repo'),
      'https://github.com/Agora-Build/Portal.git',
    );
    await _tap(tester, _saveButton);
    expect(gateway.projects.single.repos, [
      _atem,
      'github.com/agora-build/portal',
    ]);
    expect(gateway.projectReasons, ['Change the repos in truck-genie']);
    expect(_key('project-repo-$_astation'), findsNothing);
    expect(
      _in(
        _key('project-repo-github.com/agora-build/portal'),
        'agora-build/portal',
      ),
      findsOneWidget,
    );
    await gateway.dispose();
  });

  testWidgets('rename and delete are under More', (tester) async {
    final gateway = _gateway(
      projects: [
        _project(),
        _project(id: 'p2', name: 'Astation app'),
      ],
    );
    await _open(tester, gateway);
    await _tap(tester, _key('project-p1'));
    await tester.tap(_key('project-more'));
    await tester.pumpAndSettle();
    await tester.tap(_key('project-rename'));
    await tester.pumpAndSettle();
    expect(find.text(ProjectRules.renameText), findsOneWidget);
    await tester.enterText(_key('project-name'), 'astation app');
    await _tap(tester, _saveButton);
    expect(find.text(ProjectRules.nameTaken), findsOneWidget);
    await tester.enterText(_key('project-name'), 'Night shift');
    await _tap(tester, _saveButton);
    expect(gateway.projects.first.id, 'p1');
    expect(gateway.projects.first.name, 'Night shift');
    expect(gateway.projects.first.address, 'Night-shift');
    expect(gateway.projectReasons, ['Rename truck-genie']);
    expect(find.text('Night shift'), findsOneWidget);

    await tester.tap(_key('project-more'));
    await tester.pumpAndSettle();
    await tester.tap(_key('project-delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete Night shift?'), findsOneWidget);
    expect(find.text(ProjectRules.deleteText), findsOneWidget);
    await _tap(tester, _saveButton);
    expect(gateway.projects.map((row) => row.id), ['p2']);
    expect(gateway.projectReasons.last, 'Delete Night shift');
    // Back on the list, without the deleted project.
    expect(_key('project-p1'), findsNothing);
    expect(_key('project-p2'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a change that isn’t confirmed stays on its sheet, unsaved', (
    tester,
  ) async {
    final gateway = _gateway(projects: [_project()])
      ..projectFailure = 'Nothing was signed.';
    await _open(tester, gateway);
    await _tap(tester, _key('project-p1'));
    await tester.tap(_key('change-hosts'));
    await tester.pumpAndSettle();
    await _tap(tester, _key('tick-host-$_truck'));
    await _tap(tester, _saveButton);
    expect(
      tester.widget<Text>(_key('sheet-problem')).data,
      'Nothing was signed.',
    );
    expect(gateway.projects.single, _project());

    // The same sheet saves once the check passes.
    gateway.projectFailure = null;
    await _tap(tester, _saveButton);
    expect(gateway.projects.single.hosts, [_genie]);
    expect(_saveButton, findsNothing);
    await gateway.dispose();
  });
}
