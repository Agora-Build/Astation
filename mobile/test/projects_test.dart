import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/account_widgets.dart';
import 'package:astation_mobile/src/chat.dart' show ConversationPane;
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/device_access.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/projects.dart';
import 'package:astation_mobile/src/scoped_item.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart'
    show ManagerGateway, controllerOf, launch, tapTab;
import 'support/preview_gateway.dart';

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

/// A manager's gateway that keeps the ID of each project sent.
class _SentGateway extends ManagerGateway {
  final sentIds = <String>[];

  @override
  Future<void> setAccountProject(
    String context,
    String account,
    AccountProject project,
    String reason,
    String revision,
  ) {
    sentIds.add(project.id);
    return super.setAccountProject(context, account, project, reason, revision);
  }
}

/// A manager's gateway whose project change and reads wait for the test.
class _HeldGateway extends ManagerGateway {
  /// The next project change waits for this.
  Completer<void>? hold;

  /// When set, each read of the projects waits here, in the order begun.
  List<Completer<AccountProjects>>? reads;

  @override
  Future<void> setAccountProject(
    String context,
    String account,
    AccountProject project,
    String reason,
    String revision,
  ) async {
    await hold?.future;
    return super.setAccountProject(context, account, project, reason, revision);
  }

  @override
  Future<AccountProjects> accountProjects(String context, String account) {
    final reads = this.reads;
    if (reads == null) return super.accountProjects(context, account);
    final read = Completer<AccountProjects>();
    reads.add(read);
    return read.future;
  }
}

ManagerGateway _gateway({
  List<AccountProject> projects = const [],
  ManagerGateway? gateway,
}) => (gateway ?? ManagerGateway())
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

    test('shows a GitHub repo without its host, and any other in full', () {
      expect(AccountProject.shortName(_astation), 'agora-build/astation');
      expect(AccountProject.shortName('gitlab.com/a/b'), 'gitlab.com/a/b');
    });

    test('the repos are read by key and saved as Git spells them', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('build.agora.astation/mobile.v1');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        AccountProject.repoLabels = const {};
      });
      Object? sent;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setAccountProject') {
          sent = (call.arguments as Map)['project'];
          return null;
        }
        return {
          'projects': [_project().toJson()],
          'keys': <String>[],
          'repos': [_atem],
          'names': {
            _atem: 'github.com/Agora-Build/Atem',
            _astation: 'github.com/Agora-Build/Astation',
          },
          'revision': 'r1',
        };
      });
      final read = await const NativeGateway().accountProjects('c', 'a');
      expect(AccountProject.shortName(_astation), 'Agora-Build/Astation');
      expect(
        AccountProject.shortName('github.com/agora-build/vox'),
        'agora-build/vox',
      );
      expect(read.repos, [_atem]);
      expect(read.projects.single.repos, [_astation]);

      const vox = 'github.com/agora-build/vox';
      final project = read.projects.single.copyWith(repos: [_astation, vox]);
      await const NativeGateway().setAccountProject(
        'c',
        'a',
        project,
        'Change the repos',
        read.revision,
      );
      expect(sent, {
        ...project.toJson(),
        'repos': ['github.com/Agora-Build/Astation', vox],
      });
    });

    test('a repo key is what the gateway makes of a remote', () async {
      final gateway = ManagerGateway();
      const key = 'github.com/agora-build/atem';
      for (final remote in const [
        // The contract's example.
        'git@github.com:Agora-Build/Atem.git',
        'https://GitHub.com/Agora-Build/Atem.git',
        'https://owner:hunter2@github.com/Agora-Build/Atem.git',
        'ssh://git@github.com:22/Agora-Build/Atem.git',
        'https://github.com:443/agora-build/atem',
        'github.com/agora-build/atem/',
        'github.com/agora-build/atem.git/',
        'github.com/agora-build/atem.git/.git//',
      ]) {
        expect(await gateway.repoKey(remote), key, reason: remote);
      }
      for (final remote in const [
        '',
        'atem',
        'github.com',
        'github.com/',
        'not a repo',
        'github.com/agora build/atem',
        'github.com/agora-build/atem\n',
        'github.com/agora-build/\u200Batem',
        'local:0f3a',
        'Local:0f3a/atem',
        'https://',
        'https://github.com:atem/agora-build',
        'https://github.com/agora-build/atem?x=1#frag',
        'github.com/agora-build/atem@v1',
      ]) {
        expect(await gateway.repoKey(remote), isNull, reason: remote);
      }
      await gateway.dispose();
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
      final sealed = AccountProject.fromJson({
        ...project.toJson(),
        'repos': null,
      });
      expect((sealed.repos, sealed.reposHidden), (const <String>[], true));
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

    test(
      'repos take the ticked ones and a typed one’s key, once and sorted',
      () {
        final edit = ProjectRules.repos(_project(), const [_astation], _atem);
        expect(edit.project!.repos, [_astation, _atem]);
        expect(edit.text, 'Change the repos in truck-genie');
        expect(
          ProjectRules.repos(_project(), const [
            _astation,
          ], _astation).project!.repos,
          [_astation],
        );
        expect(ProjectRules.repos(_project(), const []).project!.repos, []);
      },
    );

    test('a change past the device list’s bounds is refused in a sentence', () {
      ProjectEdit create({
        String name = 'Portal',
        int hosts = 0,
        int repos = 0,
        int projects = 1,
      }) => ProjectRules.create(
        name: name,
        hosts: [for (var i = 0; i < hosts; i++) 'host-$i'],
        repos: [for (var i = 0; i < repos; i++) 'github.com/o/r$i'],
        messaging: false,
        existing: [
          for (var i = 0; i < projects; i++)
            _project(id: 'p$i', name: 'project $i'),
        ],
      );
      expect(create(hosts: 64, repos: 256, projects: 63).project, isNotNull);
      expect(create(projects: 64).text, ProjectRules.tooManyProjects);
      expect(create(hosts: 65).text, ProjectRules.tooManyHosts);
      expect(create(repos: 257).text, ProjectRules.tooManyRepos);
      final many = [for (var i = 0; i < 65; i++) 'host-$i'];
      expect(
        ProjectRules.hosts(_project(), many).text,
        ProjectRules.tooManyHosts,
      );
      expect(ProjectRules.hosts(_project(), many).project, isNull);
      final repos = [for (var i = 0; i < 256; i++) 'github.com/o/r$i'];
      expect(ProjectRules.repos(_project(), repos).project, isNotNull);
      expect(
        ProjectRules.repos(_project(), repos, _atem).text,
        ProjectRules.tooManyRepos,
      );

      // A name: 1 to 64 characters, 256 bytes, no control character.
      expect(create(name: 'a' * 64).project, isNotNull);
      expect(create(name: 'a' * 65).text, ProjectRules.nameTooLong);
      expect(
        create(name: 'a${'👨‍👩‍👧‍👦' * 11}').text,
        ProjectRules.nameTooLong,
      );
      expect(create(name: 'Portal\nrelease').text, ProjectRules.badName);
      expect(create(name: 'Por\u0085tal').text, ProjectRules.badName);
      expect(
        ProjectRules.rename(_project(), 'a' * 65, const []).text,
        ProjectRules.nameTooLong,
      );
    });

    test('hosts that leave are told what they could read', () {
      expect(
        ProjectRules.leaving(const ['Truck'], const ['FISH_AUDIO_API_KEY']),
        'Truck could read FISH_AUDIO_API_KEY. You can change it at its provider.',
      );
      expect(
        ProjectRules.leaving(const ['Truck', 'Genie'], const ['A', 'B', 'C']),
        'Truck and Genie could read A, B and C. You can change them at their provider.',
      );
      expect(
        ProjectRules.leaving(const ['Truck'], null),
        'Truck leaves the project. It stays paired.',
      );
      expect(
        ProjectRules.leaving(const ['Truck', 'Genie'], null),
        'Truck and Genie leave the project. They stay paired.',
      );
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
    final gateway = _gateway()
      ..repoLabels = {_atem: 'github.com/Agora-Build/Atem'};
    await _open(tester, gateway);
    await _tap(tester, _key('add-project'));
    expect(find.text('Add project'), findsNWidgets(2));
    expect(_in(_key('tick-host-$_genie'), 'Connected'), findsOneWidget);
    expect(_in(_key('tick-repo-$_atem'), 'Seen on your hosts'), findsOneWidget);
    // Shown as Git spells it, and saved below by its key.
    expect(_in(_key('tick-repo-$_atem'), 'Agora-Build/Atem'), findsOneWidget);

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
    // What isn't a remote is refused, as in the project's own Repos sheet.
    await tester.enterText(_key('project-repo'), 'the portal repo');
    await _tap(tester, _saveButton);
    expect(find.text(ProjectRules.noRepoKey), findsOneWidget);
    expect(gateway.projects, isEmpty);
    await tester.enterText(
      _key('project-repo'),
      'git@github.com:Agora-Build/Portal.git',
    );
    await _tap(tester, _saveButton);
    expect(gateway.projectReasons, ['Create Portal release']);
    final saved = gateway.projects.single;
    expect(saved.name, 'Portal release');
    expect(saved.address, 'Portal-release');
    expect(saved.hosts, [_genie, _truck]);
    expect(saved.repos, [_atem, 'github.com/agora-build/portal']);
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

  testWidgets('a phone that isn’t a manager reads projects and changes none', (
    tester,
  ) async {
    final gateway = _gateway(
      projects: [
        _project(),
        const AccountProject(
          id: 'p2',
          name: 'Portal',
          address: 'Portal',
          hosts: [_genie],
          messaging: false,
          reposHidden: true,
        ),
      ],
    )..managesList = false;
    await _open(tester, gateway);
    expect(_key('add-project'), findsNothing);

    await _tap(tester, _key('project-p1'));
    expect(_in(_key('project-host-$_truck'), 'Truck'), findsOneWidget);
    expect(_key('project-repo-$_astation'), findsOneWidget);
    expect(_key('project-messaging'), findsOneWidget);
    for (final change in const [
      'project-more',
      'messaging-off',
      'change-hosts',
      'change-repos',
    ]) {
      expect(_key(change), findsNothing);
    }
    expect(find.text('Credentials'), findsNothing);

    await _tap(tester, _key('projects-back'));
    await _tap(tester, _key('project-p2'));
    expect(find.text(ProjectRules.reposHidden), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Account says why a phone that isn’t a manager shows less', (
    tester,
  ) async {
    final gateway = _gateway(projects: [_project()])
      ..managesList = false
      ..managerRequest = true
      ..listLoaded = false;
    await launch(tester, gateway, null);
    await tapTab(tester, 'Account');
    // Not known yet: a manager's list may still be on its way.
    expect(find.byType(ManagerAccessCard), findsNothing);
    gateway.listLoaded = true;
    gateway.emit();
    await tester.pumpAndSettle();
    expect(find.text('This phone isn’t a manager'), findsOneWidget);
    expect(find.text('Credentials'), findsNothing);
    expect(find.text('Connections'), findsNothing);
    await _tap(tester, _key('manager-access'));
    expect(gateway.actions, ['requestManagerAccess']);
    await _tap(tester, find.text('Projects'));
    expect(_key('project-p1'), findsOneWidget);

    gateway.managesList = true;
    gateway.emit();
    await tester.pumpAndSettle();
    expect(find.text('Go back and open Projects again.'), findsOneWidget);
    await _tap(tester, _key('projects-back'));
    expect(find.byType(ManagerAccessCard), findsNothing);
    expect(find.text('Credentials'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Back goes up one page, and each page opens at its top', (
    tester,
  ) async {
    final gateway = _gateway(projects: [_project()]);
    await launch(tester, gateway, null, size: const Size(390, 520));
    await tapTab(tester, 'Account');
    var left = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemNavigator.pop') left++;
        return null;
      },
    );
    Future<void> back() async {
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }

    await _tap(tester, find.text('Projects'));
    await tester.tap(_key('project-p1'));
    await tester.pumpAndSettle();
    final page = tester.state<ScrollableState>(
      find
          .ancestor(
            of: _key('projects-back'),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(page.position.maxScrollExtent, greaterThan(0));
    expect(page.position.pixels, 0);
    expect(_key('projects-back').hitTestable(), findsOneWidget);
    await back();
    expect(_key('project-p1'), findsOneWidget);
    await back();
    expect(find.byType(ProjectsPage), findsNothing);

    for (final (row, link) in const [
      ('Credentials', 'credentials-back'),
      ('Connections', 'connections-back'),
      ('Devices and Security', 'back-to-account'),
    ]) {
      await _tap(tester, find.text(row));
      expect(_key(link), findsOneWidget);
      await back();
      expect(_key(link), findsNothing);
      expect(find.text('Account').hitTestable(), findsWidgets);
    }
    expect(left, 0);
    await back();
    expect(left, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Back closes a chat beside a page first', (tester) async {
    final gateway = _gateway(projects: [_project()]);
    await launch(tester, gateway, null, size: const Size(1024, 768));
    await tapTab(tester, 'Account');
    await _tap(tester, find.text('Projects'));
    final controller = controllerOf(tester);
    unawaited(controller.selectConversation(PreviewGateway.claude));
    // A chat being read animates, so nothing settles beside it.
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(ConversationPane), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ConversationPane), findsNothing);
    expect(find.byType(ProjectsPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ProjectsPage), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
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
      TrustedDevice device(String id, {String name = '', bool on = false}) =>
          TrustedDevice(
            '1' * 64,
            '2' * 64,
            id,
            const ['view'],
            name: name,
            online: on,
          );
      final gateway = _gateway(projects: [_project(messaging: false)])
        ..devices = [
          device('dev-mac', name: 'Mac mini', on: true),
          device('dev-tablet'),
        ];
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
      // This phone, then your other devices.
      Finder at(String id) => _key('change-device-$id');
      expect(_in(at('preview-device'), 'This device'), findsOneWidget);
      expect(_in(at('preview-device'), 'Ready'), findsOneWidget);
      expect(_in(at('dev-mac'), 'Mac mini'), findsOneWidget);
      expect(_in(at('dev-mac'), 'Ready'), findsOneWidget);
      expect(_in(at('dev-tablet'), 'dev-tablet'), findsOneWidget);
      expect(
        _in(at('dev-tablet'), 'Offline · catches up later'),
        findsOneWidget,
      );
      expect(gateway.projectReasons, isEmpty);
      await tester.ensureVisible(_saveButton);
      await tester.pumpAndSettle();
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
    // What isn't a remote is refused, and nothing is signed.
    await tester.enterText(_key('project-repo'), 'the portal repo');
    await _tap(tester, _saveButton);
    expect(
      tester.widget<Text>(_key('sheet-problem')).data,
      ProjectRules.noRepoKey,
    );
    expect(gateway.projectReasons, isEmpty);

    // The key has no credentials, and neither has anything the page says.
    await tester.enterText(
      _key('project-repo'),
      'https://owner:hunter2@github.com/Agora-Build/Portal.git',
    );
    await _tap(tester, _saveButton);
    expect(gateway.projects.single.repos, [
      _atem,
      'github.com/agora-build/portal',
    ]);
    expect(gateway.projectReasons, ['Change the repos in truck-genie']);
    expect(find.textContaining('hunter2'), findsNothing);
    expect(find.textContaining('owner'), findsNothing);
    expect(_key('project-repo-$_astation'), findsNothing);
    expect(
      _in(
        _key('project-repo-github.com/agora-build/portal'),
        'agora-build/portal',
      ),
      findsOneWidget,
    );
    await tester.pumpAndSettle(const Duration(seconds: 2));

    // A repo typed again in another spelling is still listed once.
    await tester.tap(_key('change-repos'));
    await tester.pumpAndSettle();
    await tester.enterText(
      _key('project-repo'),
      'git@github.com:Agora-Build/Atem.git',
    );
    await _tap(tester, _saveButton);
    expect(gateway.projects.single.repos, [
      _atem,
      'github.com/agora-build/portal',
    ]);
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
    expect(
      find.text(
        'Its hosts stay paired and its repos aren’t touched. Its credentials are deleted.',
      ),
      findsOneWidget,
    );
    // Its memory and vaults move to Global unless the owner picks otherwise.
    RadioGroup<bool> choice() => tester.widget(find.byType(RadioGroup<bool>));
    expect(
      _in(_key('delete-move'), 'Move its memory and vaults to Global'),
      findsOneWidget,
    );
    expect(
      _in(_key('delete-all'), 'Delete its memory and vaults too'),
      findsOneWidget,
    );
    expect(choice().groupValue, isTrue);
    expect(find.text('Delete with $deviceCheck'), findsOneWidget);
    await _tap(tester, _saveButton);
    expect(gateway.projects.map((row) => row.id), ['p2']);
    expect(gateway.projectReasons.last, 'Delete Night shift');
    expect(gateway.projectRemovals, [true]);
    // Back on the list, without the deleted project.
    expect(_key('project-p1'), findsNothing);
    expect(_key('project-p2'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 2));

    await _tap(tester, _key('project-p2'));
    await tester.tap(_key('project-more'));
    await tester.pumpAndSettle();
    await tester.tap(_key('project-delete'));
    await tester.pumpAndSettle();
    await _tap(tester, _key('delete-all'));
    expect(choice().groupValue, isFalse);
    await _tap(tester, _saveButton);
    expect(gateway.projects, isEmpty);
    expect(gateway.projectRemovals, [true, false]);
    await gateway.dispose();
  });

  testWidgets('Add project sends one project however often it is sent', (
    tester,
  ) async {
    final gateway = _SentGateway();
    await _open(tester, gateway);
    await _tap(tester, _key('add-project'));
    await tester.enterText(_key('project-name'), 'Portal release');
    await _tap(tester, _key('project-messaging-tick'));
    gateway.projectFailure = 'Station didn’t answer.';
    await _tap(tester, _saveButton);
    gateway.projectFailure = null;
    await _tap(tester, _saveButton);
    expect(gateway.sentIds, [
      gateway.projects.single.id,
      gateway.sentIds.first,
    ]);

    await _tap(tester, _key('projects-back'));
    await _tap(tester, _key('add-project'));
    await tester.enterText(_key('project-name'), 'Night shift');
    await _tap(tester, _key('project-messaging-tick'));
    await _tap(tester, _saveButton);
    expect(gateway.sentIds.last, isNot(gateway.sentIds.first));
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

  testWidgets(
    'a read that fails after a save shows, and changes wait for one',
    (tester) async {
      final gateway = _gateway(projects: [_project()]);
      await _open(tester, gateway);
      await _tap(tester, _key('project-p1'));
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      await _tap(tester, _key('tick-host-$_truck'));
      gateway.projectReadFailure = 'Station didn’t answer.';
      await _tap(tester, _saveButton);

      // The change was saved, but the page still shows the read before it.
      expect(gateway.projects.single.hosts, [_genie]);
      expect(_saveButton, findsNothing);
      expect(find.text('Station didn’t answer.'), findsOneWidget);
      expect(_key('project-host-$_truck'), findsOneWidget);
      TextButton button(String key) => tester.widget(_key(key));
      expect(button('change-hosts').onPressed, isNull);
      expect(button('change-repos').onPressed, isNull);
      expect(button('messaging-off').onPressed, isNull);
      expect(tester.widget<IconButton>(_key('project-more')).onPressed, isNull);

      gateway.projectReadFailure = null;
      await _tap(tester, find.text('Try again'));
      expect(find.text('Station didn’t answer.'), findsNothing);
      expect(find.text('Try again'), findsNothing);
      expect(_key('project-host-$_truck'), findsNothing);
      expect(button('change-hosts').onPressed, isNotNull);
      await gateway.dispose();
    },
  );

  testWidgets('an older read’s answer never replaces a newer one’s', (
    tester,
  ) async {
    final gateway = _HeldGateway()
      ..projectReadFailure = 'Station didn’t answer.';
    await _open(tester, _gateway(gateway: gateway));
    final reads = gateway.reads = [];
    await tester.tap(find.text('Try again'));
    await tester.tap(find.text('Try again'));
    expect(reads, hasLength(2));
    AccountProjects answer(String name) => (
      projects: [_project(name: name)],
      keys: const {},
      repos: const [],
      revision: name,
    );
    reads[1].complete(answer('newer'));
    await tester.pumpAndSettle();
    expect(_in(_key('project-p1'), 'newer'), findsOneWidget);
    reads[0].complete(answer('older'));
    await tester.pumpAndSettle();
    expect(_in(_key('project-p1'), 'newer'), findsOneWidget);
    expect(find.text('older'), findsNothing);

    // Nor does an older read's failure hide what the newer one gave.
    await tester.pumpWidget(const SizedBox.shrink());
    final failing = _HeldGateway()
      ..projectReadFailure = 'Station didn’t answer.';
    await _open(tester, _gateway(gateway: failing));
    final next = failing.reads = [];
    await tester.tap(find.text('Try again'));
    await tester.tap(find.text('Try again'));
    next[1].complete(answer('newer'));
    next[0].completeError(const FormatException('late'));
    await tester.pumpAndSettle();
    expect(_in(_key('project-p1'), 'newer'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    await gateway.dispose();
    await failing.dispose();
  });

  testWidgets(
    'a change based on an old read isn’t saved: the page reads again and says so',
    (tester) async {
      final gateway = _gateway(projects: [_project()]);
      await _open(tester, gateway);
      await _tap(tester, _key('project-p1'));

      // Another device adds a repo; then this one turns messaging off.
      var theirs = _project(repos: const [_astation, _atem]);
      gateway
        ..projects = [theirs]
        ..projectRevision += 1;
      await tester.tap(_key('messaging-off'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.projects.single, theirs);
      expect(gateway.projectReasons, isEmpty);
      expect(_in(_key('note'), changedElsewhere), findsOneWidget);
      expect(
        changedElsewhere,
        'This changed on another device. Check it and try again.',
      );
      expect(_key('project-repo-$_atem'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      // The same from a sheet, which held the old state: it closes.
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      await _tap(tester, _key('tick-host-$_truck'));
      theirs = _project(repos: const [_atem]);
      gateway
        ..projects = [theirs]
        ..projectRevision += 1;
      await tester.tap(_saveButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.projects.single, theirs);
      expect(gateway.projectReasons, isEmpty);
      expect(_in(_key('note'), changedElsewhere), findsOneWidget);
      expect(_saveButton, findsNothing);
      expect(_key('project-repo-$_astation'), findsNothing);
      expect(_key('project-host-$_truck'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      // Made again on what the page now shows, the change is saved.
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      await _tap(tester, _key('tick-host-$_truck'));
      await _tap(tester, _saveButton);
      expect(gateway.projects.single.hosts, [_genie]);
      expect(gateway.projects.single.repos, [_atem]);
      await gateway.dispose();
    },
  );

  testWidgets(
    'a project saved without its credentials closes its sheet and says so',
    (tester) async {
      const said = 'The project was saved. The credentials weren’t changed.';
      final gateway = _gateway(projects: [_project()])
        ..projectCredentialsUnchanged = true;
      await _open(tester, gateway);
      await _tap(tester, _key('project-p1'));

      Future<void> changeHosts(String host) async {
        await tester.tap(_key('change-hosts'));
        await tester.pumpAndSettle();
        await _tap(tester, _key('tick-host-$host'));
        await tester.tap(_saveButton);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }

      // Turning messaging off says it once, and not that it is off.
      await tester.tap(_key('messaging-off'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.projects.single.messaging, isFalse);
      expect(_in(_key('note'), said), findsOneWidget);
      expect(find.text('Messaging is off.'), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      await changeHosts(_truck);
      expect(gateway.projects.single.hosts, [_genie]);
      expect(_in(_key('note'), said), findsOneWidget);
      expect(_saveButton, findsNothing);
      expect(_key('project-host-$_truck'), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      // The page holds what was saved, so the next change is saved too.
      gateway.projectCredentialsUnchanged = false;
      await changeHosts(_truck);
      expect(gateway.projects.single.hosts, unorderedEquals([_genie, _truck]));
      expect(find.text(changedElsewhere), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));
      await gateway.dispose();
    },
  );

  testWidgets('nothing closes a sheet while its save runs', (tester) async {
    final gateway = _HeldGateway();
    await _open(tester, _gateway(projects: [_project()], gateway: gateway));
    await _tap(tester, _key('project-p1'));
    await tester.tap(_key('change-hosts'));
    await tester.pumpAndSettle();
    await _tap(tester, _key('tick-host-$_truck'));
    final hold = gateway.hold = Completer();
    await tester.tap(_saveButton);
    await tester.pump();

    final cancel = _key('sheet-cancel');
    expect(tester.widget<TextButton>(cancel).onPressed, isNull);
    await tester.tap(cancel, warnIfMissed: false);
    // The scrim, the back button and a drag down.
    await tester.tapAt(const Offset(195, 40));
    await tester.binding.handlePopRoute();
    await tester.dragFrom(
      tester.getTopLeft(find.text('Hosts in truck-genie')),
      const Offset(0, 600),
    );
    await tester.pumpAndSettle();
    expect(find.text('Hosts in truck-genie'), findsOneWidget);
    expect(gateway.projects.single.hosts, [_genie, _truck]);

    hold.complete();
    await tester.pumpAndSettle();
    expect(find.text('Hosts in truck-genie'), findsNothing);
    expect(gateway.projects.single.hosts, [_genie]);
    expect(_key('project-host-$_truck'), findsNothing);

    // With no save running, each of them closes it.
    for (final close in <Future<void> Function()>[
      () => tester.tap(cancel),
      () => tester.tapAt(const Offset(195, 40)),
      () => tester.binding.handlePopRoute(),
      () => tester.dragFrom(
        tester.getTopLeft(find.text('Hosts in truck-genie')),
        const Offset(0, 600),
      ),
    ]) {
      await tester.pumpAndSettle(const Duration(seconds: 2));
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      expect(find.text('Hosts in truck-genie'), findsOneWidget);
      await close();
      await tester.pumpAndSettle();
      expect(find.text('Hosts in truck-genie'), findsNothing);
    }
    await gateway.dispose();
  });

  testWidgets(
    'unticking a host names the project’s credentials it could read',
    (tester) async {
      const key = ConnectionItem(
        id: 'k1',
        name: 'Demo',
        ref: 'Agora:Demo',
        places: [ConnectionPlace.project('p1')],
      );
      final gateway = _gateway(projects: [_project()])
        ..connections = const [
          AccountConnection(
            id: 'agora',
            source: 'Agora Console',
            service: 'Agora',
            only: {'k1'},
            items: [key],
          ),
        ]
        ..scoped = const [
          ScopedItem(
            id: 's1',
            kind: ScopedKind.credential,
            name: 'FISH_AUDIO_API_KEY',
            scope: ConnectionPlace.project('p1'),
          ),
          ScopedItem(
            id: 's2',
            kind: ScopedKind.credential,
            name: 'NOTARY_KEY',
            scope: ConnectionPlace.repo(_astation),
          ),
          // Not the project's: the host keeps these.
          ScopedItem(
            id: 's3',
            kind: ScopedKind.credential,
            name: 'OTHER_PROJECT',
            scope: ConnectionPlace.project('p2'),
          ),
          ScopedItem(
            id: 's4',
            kind: ScopedKind.credential,
            name: 'EVERYWHERE',
            scope: ConnectionPlace.global,
          ),
          ScopedItem(
            id: 's5',
            kind: ScopedKind.fact,
            name: 'A fact',
            scope: ConnectionPlace.project('p1'),
          ),
        ];
      await _open(tester, gateway);
      await _tap(tester, _key('project-p1'));
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      expect(_key('hosts-leaving'), findsNothing);
      await _tap(tester, _key('tick-host-$_truck'));
      expect(
        tester.widget<Text>(_key('hosts-leaving')).data,
        'Truck could read Agora: Demo, FISH_AUDIO_API_KEY and NOTARY_KEY. You can change them at their provider.',
      );
      await _tap(tester, _key('tick-host-$_truck'));
      expect(_key('hosts-leaving'), findsNothing);
      await tester.tap(_key('sheet-cancel'));
      await tester.pumpAndSettle();

      // With no credentials of its own, the sheet adds nothing.
      gateway
        ..connections = const []
        ..scoped = const [];
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      await _tap(tester, _key('tick-host-$_truck'));
      expect(_key('hosts-leaving'), findsNothing);
      await gateway.dispose();
    },
  );

  testWidgets('the Hosts sheet opens without what didn’t load', (tester) async {
    final gateway = _gateway(projects: [_project()])
      ..scoped = const [
        ScopedItem(
          id: 's1',
          kind: ScopedKind.credential,
          name: 'NOTARY_KEY',
          scope: ConnectionPlace.project('p1'),
        ),
      ]
      ..connectionReadFailure = 'Station didn’t answer.';
    await _open(tester, gateway);
    await _tap(tester, _key('project-p1'));
    // Without the connections, the named values are listed.
    await _tap(tester, _key('change-hosts'));
    await _tap(tester, _key('tick-host-$_truck'));
    expect(
      tester.widget<Text>(_key('hosts-leaving')).data,
      'Truck could read NOTARY_KEY. You can change it at its provider.',
    );
    await _tap(tester, _key('sheet-cancel'));

    // Without the credentials, the sheet says which hosts leave.
    gateway.scopedReadFailure = 'Station didn’t answer.';
    await _tap(tester, _key('change-hosts'));
    expect(_key('note'), findsNothing);
    await _tap(tester, _key('tick-host-$_truck'));
    expect(
      tester.widget<Text>(_key('hosts-leaving')).data,
      'Truck leaves the project. It stays paired.',
    );
    await _tap(tester, _saveButton);
    expect(gateway.projects.single.hosts, [_genie]);
    await gateway.dispose();
  });
}
