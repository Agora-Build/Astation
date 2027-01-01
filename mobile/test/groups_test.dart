import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_group.dart';
import 'package:astation_mobile/src/account_widgets.dart';
import 'package:astation_mobile/src/chat.dart' show ConversationPane;
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/device_access.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/groups.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/scoped_item.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:astation_mobile/src/workspace.dart'
    show AgentListTile, AgentsHome, ChatCard;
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

AccountGroup _group({
  String id = 'p1',
  String name = 'truck-genie',
  List<String> hosts = const [_genie, _truck],
  bool messaging = true,
  List<String> repos = const [_astation],
}) => AccountGroup(
  id: id,
  name: name,
  address: AccountGroup.addressFrom(name)!,
  hosts: hosts,
  messaging: messaging,
  repos: repos,
);

/// Its connected host still reads its folders.
class _BusyGateway extends ManagerGateway {
  bool isBusy = true;
  int asked = 0;

  @override
  Future<WorkspaceCatalog> listWorkspaces(WorkspaceBrowseScope scope) {
    asked++;
    if (isBusy) throw const GatewayFailure('workspace_busy', 'Busy.');
    return super.listWorkspaces(scope);
  }
}

/// The Agents tab on a manager phone with Genie (connected), Studio (offline)
/// and Truck (available).
class _Page extends StatefulWidget {
  const _Page(this.gateway);
  final ManagerGateway gateway;

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  late final controller = WorkspaceController(widget.gateway);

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
          builder: (context, _) => controller.snapshot == null
              ? const SizedBox.shrink()
              : AgentsHome(controller: controller),
        ),
      ),
    ),
  );
}

/// A manager's gateway that keeps the ID of each group sent.
class _SentGateway extends ManagerGateway {
  final sentIds = <String>[];

  @override
  Future<void> setAccountGroup(
    String context,
    String account,
    AccountGroup group,
    String reason,
    String revision,
  ) {
    sentIds.add(group.id);
    return super.setAccountGroup(context, account, group, reason, revision);
  }
}

/// A manager's gateway whose group change and reads wait for the test.
class _HeldGateway extends ManagerGateway {
  /// The next group change waits for this.
  Completer<void>? hold;

  /// When set, each read of the groups waits here, in the order begun.
  List<Completer<AccountGroups>>? reads;

  @override
  Future<void> setAccountGroup(
    String context,
    String account,
    AccountGroup group,
    String reason,
    String revision,
  ) async {
    await hold?.future;
    return super.setAccountGroup(context, account, group, reason, revision);
  }

  @override
  Future<AccountGroups> accountGroups(String context, String account) {
    final reads = this.reads;
    if (reads == null) return super.accountGroups(context, account);
    final read = Completer<AccountGroups>();
    reads.add(read);
    return read.future;
  }
}

ManagerGateway _gateway({
  List<AccountGroup> groups = const [],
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
  ..groups = groups
  ..seenRepos = [_astation, _atem];

Future<void> _open(WidgetTester tester, ManagerGateway gateway) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_Page(gateway));
  await tester.pumpAndSettle();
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
  testWidgets('a long heading leaves its line some room', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SectionLabel(
            'Only in ${'a long group name ' * 4}',
            trailing: const Text('12'),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(Divider)).width, greaterThan(50));
  });

  group('a group', () {
    test('says how many hosts and repos it has', () {
      expect(_group().summary, '2 hosts · 1 repo');
      expect(
        _group(hosts: const [_genie], repos: const []).summary,
        '1 host · 0 repos',
      );
      const hidden = AccountGroup(
        id: 'p1',
        name: 'Portal',
        address: 'Portal',
        hosts: [_genie],
        messaging: false,
        reposHidden: true,
      );
      expect(hidden.summary, '1 host');
    });

    test('gets its address from the name’s ASCII letters and digits', () {
      expect(AccountGroup.addressFrom('truck-genie'), 'truck-genie');
      expect(AccountGroup.addressFrom('Astation app'), 'Astation-app');
      expect(
        AccountGroup.addressFrom('  Portal — release #2 '),
        'Portal-release-2',
      );
      expect(AccountGroup.addressFrom('私のプロジェクト'), isNull);
      expect(AccountGroup.addressFrom('Astation'), isNull);
      final long = AccountGroup.addressFrom('${'a' * 31} b c')!;
      expect(long, 'a' * 31);
    });

    test('shows a GitHub repo without its host, and any other in full', () {
      expect(AccountGroup.shortName(_astation), 'agora-build/astation');
      expect(AccountGroup.shortName('gitlab.com/a/b'), 'gitlab.com/a/b');
    });

    test('the repos are read by key and saved as Git spells them', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('build.agora.astation/mobile.v1');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        AccountGroup.repoLabels = const {};
      });
      Object? sent;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setAccountGroup') {
          sent = (call.arguments as Map)['group'];
          return null;
        }
        return {
          'groups': [_group().toJson()],
          'keys': <String>[],
          'repos': [_atem],
          'names': {
            _atem: 'github.com/Agora-Build/Atem',
            _astation: 'github.com/Agora-Build/Astation',
          },
          'revision': 'r1',
        };
      });
      final read = await const NativeGateway().accountGroups('c', 'a');
      expect(AccountGroup.shortName(_astation), 'Agora-Build/Astation');
      expect(
        AccountGroup.shortName('github.com/agora-build/vox'),
        'agora-build/vox',
      );
      expect(read.repos, [_atem]);
      expect(read.groups.single.repos, [_astation]);

      const vox = 'github.com/agora-build/vox';
      final group = read.groups.single.copyWith(repos: [_astation, vox]);
      await const NativeGateway().setAccountGroup(
        'c',
        'a',
        group,
        'Change the repos',
        read.revision,
      );
      expect(sent, {
        ...group.toJson(),
        'repos': ['github.com/Agora-Build/Astation', vox],
      });
    });

    test('a typed repo keeps its capitals', () {
      addTearDown(() => AccountGroup.repoLabels = const {});
      const key = 'github.com/agora-build/atem';
      const name = 'github.com/Agora-Build/Atem';
      for (final remote in const [
        name,
        'git@github.com:Agora-Build/Atem.git',
        'https://user:TOKEN@GitHub.com:443/Agora-Build/Atem.git/',
      ]) {
        AccountGroup.repoLabels = const {key: key};
        AccountGroup.learn(remote, key);
        expect(AccountGroup.repoLabels, {key: name}, reason: remote);
      }
      // One typed in lowercase doesn't undo it.
      AccountGroup.learn(key, key);
      expect(AccountGroup.label(key), name);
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
      final id = AccountGroup.newId();
      expect(
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(id),
        isTrue,
        reason: id,
      );
      expect(AccountGroup.newId(), isNot(id));
    });

    test('reads back what it writes, and refuses anything else', () {
      final group = _group();
      expect(AccountGroup.fromJson(group.toJson()), group);
      final sealed = AccountGroup.fromJson({...group.toJson(), 'repos': null});
      expect((sealed.repos, sealed.reposHidden), (const <String>[], true));
      for (final bad in [
        {...group.toJson(), 'id': ''},
        {...group.toJson(), 'messaging': 'yes'},
        {
          ...group.toJson(),
          'hosts': [1],
        },
        {...group.toJson()}..remove('repos'),
      ]) {
        expect(() => AccountGroup.fromJson(bad), throwsFormatException);
      }
    });
  });

  group('the page’s rules', () {
    final existing = [_group()];

    test('a new group needs a name that gives a free address', () {
      GroupEdit create(String name, {List<String> hosts = const []}) =>
          GroupRules.create(
            name: name,
            hosts: hosts,
            repos: const [],
            messaging: false,
            existing: existing,
          );
      expect(create('  ').text, GroupRules.noName);
      expect(create('プロジェクト').text, GroupRules.noAddress);
      expect(create('astation').text, GroupRules.noAddress);
      expect(create('Truck-Genie').text, GroupRules.nameTaken);
      expect(create('truck genie').text, GroupRules.nameTaken);
      for (final refused in [create('  '), create('Truck-Genie')]) {
        expect(refused.group, isNull);
      }
    });

    test('a new group keeps its hosts, sorts its repos and says Create', () {
      final edit = GroupRules.create(
        name: ' Portal release ',
        hosts: const [_truck, _genie],
        repos: const [_atem, _astation],
        messaging: true,
        existing: existing,
        id: 'p2',
      );
      expect(
        edit.group,
        const AccountGroup(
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
      final edit = GroupRules.create(
        name: 'Solo',
        hosts: const [_genie],
        repos: const [],
        messaging: true,
        existing: existing,
      );
      expect(edit.group, isNull);
      expect(edit.text, GroupRules.needsTwoHosts);
      final fewer = GroupRules.hosts(_group(), const [_genie]);
      expect(fewer.group!.messaging, isFalse);
      expect(fewer.group!.hosts, [_genie]);
      expect(fewer.text, 'Change the hosts in truck-genie');
      expect(
        GroupRules.hosts(_group(), const [_genie, _studio]).group!.messaging,
        isTrue,
      );
    });

    test('a rename keeps the ID and moves the address with the name', () {
      final other = _group(id: 'p2', name: 'Astation app');
      final edit = GroupRules.rename(_group(), 'Night shift', [
        _group(),
        other,
      ]);
      expect(edit.group!.id, 'p1');
      expect(edit.group!.name, 'Night shift');
      expect(edit.group!.address, 'Night-shift');
      expect(edit.text, 'Rename truck-genie');
      // Its own name in another case is free; another group's isn't.
      expect(
        GroupRules.rename(_group(), 'Truck-Genie', [_group(), other]).group,
        isNotNull,
      );
      expect(
        GroupRules.rename(_group(), 'astation APP', [_group(), other]).text,
        GroupRules.nameTaken,
      );
    });

    test(
      'repos take the ticked ones and a typed one’s key, once and sorted',
      () {
        final edit = GroupRules.repos(_group(), const [_astation], _atem);
        expect(edit.group!.repos, [_astation, _atem]);
        expect(edit.text, 'Change the repos in truck-genie');
        expect(
          GroupRules.repos(_group(), const [_astation], _astation).group!.repos,
          [_astation],
        );
        expect(GroupRules.repos(_group(), const []).group!.repos, []);
      },
    );

    test('a change past the device list’s bounds is refused in a sentence', () {
      GroupEdit create({
        String name = 'Portal',
        int hosts = 0,
        int repos = 0,
        int groups = 1,
      }) => GroupRules.create(
        name: name,
        hosts: [for (var i = 0; i < hosts; i++) 'host-$i'],
        repos: [for (var i = 0; i < repos; i++) 'github.com/o/r$i'],
        messaging: false,
        existing: [
          for (var i = 0; i < groups; i++) _group(id: 'p$i', name: 'group $i'),
        ],
      );
      expect(create(hosts: 64, repos: 256, groups: 63).group, isNotNull);
      expect(create(groups: 64).text, GroupRules.tooManyGroups);
      expect(create(hosts: 65).text, GroupRules.tooManyHosts);
      expect(create(repos: 257).text, GroupRules.tooManyRepos);
      final many = [for (var i = 0; i < 65; i++) 'host-$i'];
      expect(GroupRules.hosts(_group(), many).text, GroupRules.tooManyHosts);
      expect(GroupRules.hosts(_group(), many).group, isNull);
      final repos = [for (var i = 0; i < 256; i++) 'github.com/o/r$i'];
      expect(GroupRules.repos(_group(), repos).group, isNotNull);
      expect(
        GroupRules.repos(_group(), repos, _atem).text,
        GroupRules.tooManyRepos,
      );

      // A name: 1 to 64 characters, 256 bytes, no control character.
      expect(create(name: 'a' * 64).group, isNotNull);
      expect(create(name: 'a' * 65).text, GroupRules.nameTooLong);
      expect(
        create(name: 'a${'👨‍👩‍👧‍👦' * 11}').text,
        GroupRules.nameTooLong,
      );
      expect(create(name: 'Portal\nrelease').text, GroupRules.badName);
      expect(create(name: 'Por\u0085tal').text, GroupRules.badName);
      expect(
        GroupRules.rename(_group(), 'a' * 65, const []).text,
        GroupRules.nameTooLong,
      );
    });

    test('hosts that leave are told what they could read', () {
      expect(
        GroupRules.leaving(const ['Truck'], const ['FISH_AUDIO_API_KEY']),
        'Truck could read FISH_AUDIO_API_KEY. You can change it at its provider.',
      );
      expect(
        GroupRules.leaving(const ['Truck', 'Genie'], const ['A', 'B', 'C']),
        'Truck and Genie could read A, B and C. You can change them at their provider.',
      );
      expect(
        GroupRules.leaving(const ['Truck'], null),
        'Truck leaves the group. It stays paired.',
      );
      expect(
        GroupRules.leaving(const ['Truck', 'Genie'], null),
        'Truck and Genie leave the group. They stay paired.',
      );
    });

    test('the Messaging row says who can message, or what is missing', () {
      expect(
        GroupRules.messaging(_group(), const ['Genie', 'Truck']),
        'Genie and Truck can send each other messages and tasks',
      );
      expect(
        GroupRules.messaging(_group(messaging: false), const []),
        'These hosts can’t message each other',
      );
      expect(
        GroupRules.messaging(
          _group(hosts: const [_genie], messaging: false),
          const [],
        ),
        'Add at least two hosts first',
      );
      expect(GroupRules.names(const ['A', 'B', 'C']), 'A, B and C');
      expect(
        GroupRules.enable(_group(), const ['Genie', 'Truck']).text,
        'Let Genie and Truck message each other',
      );
      expect(
        GroupRules.turnOff(_group()).text,
        'Turn off messaging in truck-genie',
      );
    });
  });

  testWidgets('the row has a card for each group, then New group', (
    tester,
  ) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    // A manager has the row before the first group.
    expect(_key('add-group').hitTestable(), findsOneWidget);
    gateway.groups = [
      _group(),
      _group(id: 'p2', name: 'Astation app', messaging: false),
    ];
    await tester.pumpWidget(const SizedBox.shrink());
    await _open(tester, gateway);
    expect(_in(_key('group-p1'), 'truck-genie'), findsOneWidget);
    expect(_in(_key('group-p1'), '2 hosts · 1 repo'), findsOneWidget);
    expect(_in(_key('group-p1'), 'Messaging on'), findsOneWidget);
    expect(_in(_key('group-p2'), 'Messaging off'), findsOneWidget);
    double left(String key) => tester.getRect(_key(key)).left;
    expect(left('group-p1'), 22);
    expect(left('group-p2'), greaterThan(left('group-p1')));
    expect(left('add-group'), greaterThan(left('group-p2')));
    expect(_in(_key('add-group'), 'New group'), findsOneWidget);

    // The cards scroll sideways to both edges of the screen.
    expect(tester.getRect(_key('groups')).width, 390);
    await tester.dragFrom(
      tester.getRect(_key('groups')).centerRight - const Offset(4, 0),
      const Offset(-120, 0),
    );
    await tester.pumpAndSettle();
    expect(left('group-p1'), lessThan(0));
    await gateway.dispose();
  });

  testWidgets('Agents shows Find, then the groups, then the hosts', (
    tester,
  ) async {
    final gateway = _gateway(groups: [_group()]);
    await launch(tester, gateway, 'agents');
    expect(find.text('All your agents, working together.'), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.decoration!.hintText, 'Find your agents, groups, hosts');
    double top(Finder finder) => tester.getRect(finder).top;
    final order = [
      find.byType(TextField),
      find.text('GROUPS'),
      _key('group-p1'),
      find.text('HOSTS'),
      _key('host-$_genie'),
    ];
    for (final (index, finder) in order.indexed.skip(1)) {
      expect(top(order[index - 1]), lessThan(top(finder)));
    }
    expect(find.text('MACHINES'), findsNothing);
    // Each host names its groups.
    expect(_in(_key('host-groups-$_genie'), 'truck-genie'), findsOneWidget);
    expect(_key('host-groups-$_studio'), findsNothing);

    // The groups are here, and no longer in Account.
    await tapTab(tester, 'Account');
    expect(find.widgetWithText(ListTile, 'Credentials'), findsOneWidget);
    expect(find.text('Groups'), findsNothing);
    expect(find.text('Groups'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('the GROUPS heading folds the row, and the phone keeps it', (
    tester,
  ) async {
    final gateway = _gateway(groups: [_group()]);
    // Small enough to scroll.
    await launch(tester, gateway, 'agents', size: const Size(390, 520));
    final heading = _key('groups-fold');
    void folded(bool value) {
      expect(gateway.groupsFolded, value);
      expect(_key('groups'), value ? findsNothing : findsOneWidget);
      expect(
        tester.getSemantics(heading),
        isSemantics(
          label: 'GROUPS\n1',
          isButton: true,
          hasExpandedState: true,
          isExpanded: !value,
          hasTapAction: true,
        ),
      );
    }

    folded(false);
    // The heading's line runs to its count and arrow, at the right edge.
    expect(
      tester
          .getRect(find.descendant(of: heading, matching: find.byType(Icon)))
          .right,
      tester.getRect(heading).right,
    );
    await tester.tap(heading);
    await tester.pumpAndSettle();
    folded(true);
    expect(find.text('HOSTS'), findsOneWidget);

    // The app starts again.
    await tester.pumpWidget(const SizedBox.shrink());
    await launch(tester, gateway, 'agents', size: const Size(390, 520));
    folded(true);
    final before = tester.getRect(heading);
    await tester.tap(heading);
    await tester.pumpAndSettle();
    folded(false);
    expect(tester.getRect(heading), before);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Find looks in the agents, the groups and the hosts', (
    tester,
  ) async {
    final gateway = _gateway(
      groups: [
        _group(),
        _group(id: 'p2', name: 'Astation app'),
      ],
    );
    await launch(tester, gateway, 'agents', size: const Size(390, 1600));
    Future<void> type(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pumpAndSettle();
    }

    final agents = find.byType(ChatCard);
    double top(Finder finder) => tester.getRect(finder).top;
    expect(agents, findsNothing);

    await type('GENIE');
    expect(agents, findsNWidgets(2));
    expect(
      find.widgetWithText(SectionLabel, 'AGENTS').evaluate(),
      hasLength(1),
    );
    expect(_key('group-p1'), findsOneWidget);
    expect(_key('group-p2'), findsNothing);
    expect(_key('add-group'), findsNothing);
    expect(_key('host-$_genie'), findsOneWidget);
    expect(_key('host-$_studio'), findsNothing);
    expect(top(find.text('AGENTS')), lessThan(top(agents.first)));
    expect(top(agents.last), lessThan(top(find.text('GROUPS'))));
    expect(top(_key('group-p1')), lessThan(top(find.text('HOSTS'))));

    await type('studio');
    expect(agents, findsNothing);
    expect(find.text('GROUPS'), findsNothing);
    expect(_key('host-$_studio'), findsOneWidget);

    await type('nowhere');
    expect(find.text('Nothing found.'), findsOneWidget);
    expect(find.text('HOSTS'), findsNothing);

    // The words stay while a group shows.
    await type('astation app');
    await _tap(tester, _key('group-p2'));
    await _tap(tester, _key('groups-back'));
    expect(find.text('astation app'), findsOneWidget);
    expect(_key('group-p1'), findsNothing);

    await type('codex');
    final controller = controllerOf(tester);
    await tester.tap(agents);
    await tester.pump(const Duration(seconds: 1));
    expect(controller.selected, PreviewGateway.codex);
    expect(find.byType(ConversationPane), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a host’s page has its groups, and goes back where it opened', (
    tester,
  ) async {
    final gateway = _gateway(groups: [_group()]);
    await launch(tester, gateway, 'agents');
    await _tap(
      tester,
      find.descendant(
        of: _key('host-$_genie'),
        matching: find.text('View agents'),
      ),
    );
    expect(_in(_key('host-back'), 'Agents'), findsOneWidget);
    await _tap(tester, _key('host-group-p1'));
    expect(_in(_key('groups-back'), 'Genie'), findsOneWidget);

    // Truck, from the group: back to it, to Genie, then to the list.
    await _tap(tester, _key('group-host-$_truck'));
    expect(_in(_key('host-back'), 'truck-genie'), findsOneWidget);
    await _tap(tester, _key('host-back'));
    expect(_key('group-messaging'), findsOneWidget);
    await _tap(tester, _key('groups-back'));
    expect(_in(_key('host-back'), 'Agents'), findsOneWidget);

    // A chat takes the page's place, and gives it back.
    final controller = controllerOf(tester);
    await tester.tap(find.byType(AgentListTile).last);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(ConversationPane), findsOneWidget);
    controller.closeConversation();
    await tester.pumpAndSettle();
    expect(_key('host-group-p1'), findsOneWidget);
    await _tap(tester, _key('host-back'));
    expect(find.text('GROUPS'), findsOneWidget);

    // The tab goes back to its list from any page.
    await _tap(tester, _key('group-p1'));
    await tapTab(tester, 'Agents');
    expect(find.text('GROUPS'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets(
    'a phone that isn’t a manager has the row once there is a group',
    (tester) async {
      final gateway = _gateway()..managesList = false;
      await launch(tester, gateway, 'agents');
      expect(find.text('HOSTS'), findsOneWidget);
      expect(find.text('GROUPS'), findsNothing);

      gateway.groups = [_group()];
      await tester.pumpWidget(const SizedBox.shrink());
      await launch(tester, gateway, 'agents');
      expect(_key('group-p1'), findsOneWidget);
      expect(_key('add-group'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await gateway.dispose();
    },
  );

  testWidgets('a slow or failed read of the groups leaves the hosts', (
    tester,
  ) async {
    final gateway = _HeldGateway();
    _gateway(groups: [_group()], gateway: gateway);
    await launch(tester, gateway, null);
    final reads = gateway.reads = [];
    final connects = [...gateway.connects];
    await tapTab(tester, 'Agents');
    expect(reads, hasLength(1));
    expect(_key('host-$_genie'), findsOneWidget);
    expect(find.text('GROUPS'), findsNothing);
    reads.single.completeError(
      const GatewayFailure('preview', 'Station didn’t answer.'),
    );
    await tester.pumpAndSettle();
    expect(_key('host-$_genie'), findsOneWidget);
    expect(find.text('GROUPS'), findsNothing);
    expect(find.text('Station didn’t answer.'), findsNothing);
    expect(gateway.connects, connects);

    // The next one is made once the app is back, and a later failure keeps
    // what it gave.
    gateway.reads = null;
    final controller = controllerOf(tester);
    await controller.setForeground(false);
    await controller.setForeground(true);
    await tester.pumpAndSettle();
    expect(_key('group-p1'), findsOneWidget);
    gateway.groupReadFailure = 'Station didn’t answer.';
    await controller.setForeground(false);
    await controller.setForeground(true);
    await tester.pumpAndSettle();
    expect(controller.groupsProblem, 'Station didn’t answer.');
    expect(_key('group-p1'), findsOneWidget);
    expect(find.text('Station didn’t answer.'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets("a group's open page follows the other devices", (tester) async {
    final gateway = _gateway(groups: [_group()]);
    await launch(tester, gateway, 'agents');
    gateway.groupReadFailure = 'Another change is in progress.';
    await _tap(tester, _key('group-p1'));
    expect(find.text('Another change is in progress.'), findsOneWidget);
    TextButton turnOff() => tester.widget(_key('messaging-off'));
    expect(turnOff().onPressed, isNull);

    // A failed read is made again once the app is back.
    gateway.groupReadFailure = null;
    final controller = controllerOf(tester);
    await controller.setForeground(false);
    await controller.setForeground(true);
    await tester.pumpAndSettle();
    expect(find.text('Another change is in progress.'), findsNothing);
    expect(turnOff().onPressed, isNotNull);

    // Another device saves the group.
    gateway
      ..repoLabels = {_astation: 'github.com/Agora-Build/Astation'}
      ..listHead = '3' * 64
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('Agora-Build/Astation'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a group deleted on another device says so', (tester) async {
    final gateway = _gateway(groups: [_group()]);
    await launch(tester, gateway, 'agents');
    gateway.groups = [];
    await _tap(tester, _key('group-p1'));
    expect(find.text('This group was deleted.'), findsOneWidget);
    await _tap(tester, _key('groups-back'));
    expect(_key('group-p1'), findsNothing);
    expect(_key('add-group'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('New group saves one change and opens the new group', (
    tester,
  ) async {
    final gateway = _gateway()
      ..repoLabels = {_atem: 'github.com/Agora-Build/Atem'};
    await _open(tester, gateway);
    await _tap(tester, _key('add-group'));
    expect(find.text('New group'), findsNWidgets(2));
    expect(_in(_key('tick-host-$_genie'), 'Connected'), findsOneWidget);
    expect(_in(_key('tick-repo-$_atem'), 'Seen on your hosts'), findsOneWidget);
    // Shown as Git spells it, and saved below by its key.
    expect(_in(_key('tick-repo-$_atem'), 'Agora-Build/Atem'), findsOneWidget);

    // Nothing is saved without a name, or with messaging and one host.
    await _tap(tester, _saveButton);
    expect(find.text(GroupRules.noName), findsOneWidget);
    await tester.enterText(_key('group-name'), 'Portal release');
    await tester.pump();
    expect(find.text(GroupRules.noName), findsNothing);
    await _tap(tester, _key('tick-host-$_genie'));
    await _tap(tester, _saveButton);
    expect(find.text(GroupRules.needsTwoHosts), findsOneWidget);
    expect(gateway.groups, isEmpty);

    // The refusal goes with the next edit.
    await _tap(tester, _key('tick-host-$_truck'));
    expect(find.text(GroupRules.needsTwoHosts), findsNothing);
    await _tap(tester, _key('tick-repo-$_atem'));
    // What isn't a remote is refused, as in the group's own Repos sheet.
    await tester.enterText(_key('group-repo'), 'the portal repo');
    await _tap(tester, _saveButton);
    expect(find.text(GroupRules.noRepoKey), findsOneWidget);
    expect(gateway.groups, isEmpty);
    await tester.enterText(
      _key('group-repo'),
      'git@github.com:Agora-Build/Portal.git',
    );
    await _tap(tester, _saveButton);
    expect(gateway.groupReasons, ['Create Portal release']);
    final saved = gateway.groups.single;
    expect(saved.name, 'Portal release');
    expect(saved.address, 'Portal-release');
    expect(saved.hosts, [_genie, _truck]);
    expect(saved.repos, [_atem, 'github.com/agora-build/portal']);
    expect(gateway.repoLabels, {
      _atem: 'github.com/Agora-Build/Atem',
      'github.com/agora-build/portal': 'github.com/Agora-Build/Portal',
    });
    expect(saved.messaging, isTrue);

    // The sheet is gone and the new group's page shows.
    expect(_saveButton, findsNothing);
    expect(find.text('Portal release'), findsOneWidget);
    expect(
      _in(
        _key('group-messaging'),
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
    await _tap(tester, _key('add-group'));
    final studio = _key('tick-host-$_studio');
    expect(_in(studio, 'Offline · ${GroupRules.cannotJoin}'), findsOneWidget);
    expect(_tickBox(tester, studio).onChanged, isNull);
    await gateway.dispose();

    final keyed = _gateway()..groupKeys = {_studio};
    await tester.pumpWidget(const SizedBox.shrink());
    await _open(tester, keyed);
    await _tap(tester, _key('add-group'));
    expect(_in(studio, 'Offline'), findsOneWidget);
    expect(_tickBox(tester, studio).onChanged, isNotNull);
    await keyed.dispose();
  });

  testWidgets('a group’s page shows its messaging, hosts and repos', (
    tester,
  ) async {
    final gateway = _gateway(groups: [_group()]);
    await _open(tester, gateway);
    await _tap(tester, _key('group-p1'));
    expect(find.text('truck-genie'), findsOneWidget);
    expect(_in(_key('groups-back'), 'Agents'), findsOneWidget);
    final truck = _key('group-host-$_truck');
    expect(_in(truck, 'Truck'), findsOneWidget);
    expect(_in(truck, 'Paired on this phone'), findsOneWidget);
    expect(_in(truck, 'Available'), findsOneWidget);
    // A connected host says how many agents it has instead.
    expect(_in(_key('group-host-$_genie'), 'Connected'), findsOneWidget);
    expect(_in(_key('group-host-$_genie'), '2 agents'), findsOneWidget);
    final repo = _key('group-repo-$_astation');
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

    await _tap(tester, _key('groups-back'));
    expect(_key('group-p1'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a phone that isn’t a manager reads groups and changes none', (
    tester,
  ) async {
    final gateway = _gateway(
      groups: [
        _group(),
        const AccountGroup(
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
    expect(_key('add-group'), findsNothing);

    await _tap(tester, _key('group-p1'));
    expect(_in(_key('group-host-$_truck'), 'Truck'), findsOneWidget);
    expect(_key('group-repo-$_astation'), findsOneWidget);
    expect(_key('group-messaging'), findsOneWidget);
    for (final change in const [
      'group-more',
      'messaging-off',
      'change-hosts',
      'change-repos',
    ]) {
      expect(_key(change), findsNothing);
    }
    expect(find.text('Credentials'), findsNothing);
    const only = 'Only a manager can change this group.';
    expect(find.text(only), findsOneWidget);

    await _tap(tester, _key('groups-back'));
    await _tap(tester, _key('group-p2'));
    expect(find.text(GroupRules.reposHidden), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Account says why a phone that isn’t a manager shows less', (
    tester,
  ) async {
    final gateway = _gateway(groups: [_group()])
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
    await tapTab(tester, 'Agents');
    await _tap(tester, _key('group-p1'));

    gateway.managesList = true;
    gateway.emit();
    await tester.pumpAndSettle();
    expect(find.text('Go back and open this group again.'), findsOneWidget);
    await _tap(tester, _key('groups-back'));
    expect(_key('add-group'), findsOneWidget);
    await tapTab(tester, 'Account');
    expect(find.byType(ManagerAccessCard), findsNothing);
    expect(find.text('Credentials'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Back goes up one page, and each page opens at its top', (
    tester,
  ) async {
    final gateway = _gateway(groups: [_group()]);
    await launch(tester, gateway, null, size: const Size(390, 520));
    await tapTab(tester, 'Agents');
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

    await _tap(tester, _key('group-p1'));
    final page = tester.state<ScrollableState>(
      find
          .ancestor(of: _key('groups-back'), matching: find.byType(Scrollable))
          .first,
    );
    expect(page.position.maxScrollExtent, greaterThan(0));
    expect(page.position.pixels, 0);
    expect(_key('groups-back').hitTestable(), findsOneWidget);

    // A host opened from the group goes back to it.
    await _tap(tester, _key('group-host-$_genie'));
    expect(_in(_key('host-back'), 'truck-genie'), findsOneWidget);
    await back();
    expect(find.byType(GroupsPage), findsOneWidget);
    await back();
    expect(find.byType(GroupsPage), findsNothing);
    expect(_key('group-p1'), findsOneWidget);

    await tapTab(tester, 'Account');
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
    final gateway = _gateway(groups: [_group()]);
    await launch(tester, gateway, null, size: const Size(1024, 768));
    await tapTab(tester, 'Agents');
    await _tap(tester, _key('group-p1'));
    final controller = controllerOf(tester);
    unawaited(controller.selectConversation(PreviewGateway.claude));
    // A chat being read animates, so nothing settles beside it.
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(ConversationPane), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ConversationPane), findsNothing);
    expect(find.byType(GroupsPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(GroupsPage), findsNothing);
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

  testWidgets('two hosts with one name show the ends of their IDs', (
    tester,
  ) async {
    final gateway =
        _gateway(
            groups: [
              _group(hosts: const [_truck, 'x']),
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
    await _tap(tester, _key('group-p1'));
    expect(_in(_key('group-host-$_truck'), 'Truck · 1a2b3c4d'), findsOneWidget);
    expect(_in(_key('group-host-x'), 'Truck · x'), findsOneWidget);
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
      final gateway = _gateway(groups: [_group(messaging: false)])
        ..devices = [
          device('dev-mac', name: 'Mac mini', on: true),
          device('dev-tablet'),
        ];
      await _open(tester, gateway);
      await _tap(tester, _key('group-p1'));
      expect(
        _in(_key('group-messaging'), 'These hosts can’t message each other'),
        findsOneWidget,
      );
      await tester.tap(_key('messaging-on'));
      await tester.pumpAndSettle();
      expect(find.text('Enable messaging?'), findsOneWidget);
      expect(
        find.text(GroupRules.enableText(const ['Genie', 'Truck'])),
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
      expect(gateway.groupReasons, isEmpty);
      await tester.ensureVisible(_saveButton);
      await tester.pumpAndSettle();
      await tester.tap(_saveButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.groups.single.messaging, isTrue);
      expect(gateway.groupReasons, ['Let Genie and Truck message each other']);
      expect(find.text('Messaging is on.'), findsOneWidget);
      await tester.pumpAndSettle();

      await tester.tap(_key('messaging-off'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.groups.single.messaging, isFalse);
      expect(gateway.groupReasons.last, 'Turn off messaging in truck-genie');
      expect(find.text('Messaging is off.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(_key('messaging-on'), findsOneWidget);
      await gateway.dispose();
    },
  );

  testWidgets('unticking down to one host turns messaging off', (tester) async {
    final gateway = _gateway(groups: [_group()]);
    await _open(tester, gateway);
    await _tap(tester, _key('group-p1'));
    await tester.tap(_key('change-hosts'));
    await tester.pumpAndSettle();
    expect(find.text('Hosts in truck-genie'), findsOneWidget);
    expect(find.text(GroupRules.hostsText), findsOneWidget);
    await _tap(tester, _key('tick-host-$_truck'));
    await _tap(tester, _saveButton);
    final saved = gateway.groups.single;
    expect(saved.hosts, [_genie]);
    expect(saved.messaging, isFalse);
    expect(gateway.groupReasons, ['Change the hosts in truck-genie']);
    expect(_key('group-host-$_truck'), findsNothing);
    expect(
      _in(_key('group-messaging'), 'Add at least two hosts first'),
      findsOneWidget,
    );
    expect(_key('messaging-on'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('repos are ticked from the hosts’ own, or typed', (tester) async {
    final gateway = _gateway(groups: [_group()]);
    await _open(tester, gateway);
    await _tap(tester, _key('group-p1'));
    await tester.tap(_key('change-repos'));
    await tester.pumpAndSettle();
    expect(find.text('Repos in truck-genie'), findsOneWidget);
    await _tap(tester, _key('tick-repo-$_astation'));
    await _tap(tester, _key('tick-repo-$_atem'));
    // What isn't a remote is refused, and nothing is signed.
    await tester.enterText(_key('group-repo'), 'the portal repo');
    await _tap(tester, _saveButton);
    expect(
      tester.widget<Text>(_key('sheet-problem')).data,
      GroupRules.noRepoKey,
    );
    expect(gateway.groupReasons, isEmpty);

    // The key has no credentials, and neither has anything the page says.
    await tester.enterText(
      _key('group-repo'),
      'https://owner:hunter2@github.com/Agora-Build/Portal.git',
    );
    await _tap(tester, _saveButton);
    expect(gateway.groups.single.repos, [
      _atem,
      'github.com/agora-build/portal',
    ]);
    expect(gateway.groupReasons, ['Change the repos in truck-genie']);
    expect(find.textContaining('hunter2'), findsNothing);
    expect(find.textContaining('owner'), findsNothing);
    expect(_key('group-repo-$_astation'), findsNothing);
    expect(
      _in(
        _key('group-repo-github.com/agora-build/portal'),
        'Agora-Build/Portal',
      ),
      findsOneWidget,
    );
    await tester.pumpAndSettle(const Duration(seconds: 2));

    // A repo typed again in another spelling is still listed once.
    await tester.tap(_key('change-repos'));
    await tester.pumpAndSettle();
    await tester.enterText(
      _key('group-repo'),
      'git@github.com:Agora-Build/Atem.git',
    );
    await _tap(tester, _saveButton);
    expect(gateway.groups.single.repos, [
      _atem,
      'github.com/agora-build/portal',
    ]);
    // The page shows it as typed.
    expect(_in(_key('group-repo-$_atem'), 'Agora-Build/Atem'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a repo a host has by now is offered, also in an open sheet', (
    tester,
  ) async {
    const portal = 'github.com/agora-build/portal';
    final gateway =
        _gateway(groups: [_group()], gateway: _BusyGateway()) as _BusyGateway;
    await _open(tester, gateway);
    expect(gateway.asked, 0);
    await _tap(tester, _key('group-p1'));
    await tester.tap(_key('change-repos'));
    await tester.pumpAndSettle();
    expect(_key('tick-repo-$portal'), findsNothing);
    await _tap(tester, _key('tick-repo-$_atem'));
    // The host reads its folders first, then says what it has.
    gateway
      ..isBusy = false
      ..seenRepos = [_astation, _atem, portal];
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await _tap(tester, _key('tick-repo-$portal'));
    await _tap(tester, _saveButton);
    expect(gateway.groups.single.repos, [_astation, _atem, portal]);

    final asked = gateway.asked;
    await _tap(tester, _key('groups-back'));
    gateway.seenRepos = [_astation];
    await _tap(tester, _key('add-group'));
    expect(gateway.asked, asked + 1);
    expect(_key('tick-repo-$_astation'), findsOneWidget);
    expect(_key('tick-repo-$portal'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('rename and delete are under More', (tester) async {
    final gateway = _gateway(
      groups: [
        _group(),
        _group(id: 'p2', name: 'Astation app'),
      ],
    );
    await _open(tester, gateway);
    await _tap(tester, _key('group-p1'));
    await tester.tap(_key('group-more'));
    await tester.pumpAndSettle();
    await tester.tap(_key('group-rename'));
    await tester.pumpAndSettle();
    expect(find.text(GroupRules.renameText), findsOneWidget);
    await tester.enterText(_key('group-name'), 'astation app');
    await _tap(tester, _saveButton);
    expect(find.text(GroupRules.nameTaken), findsOneWidget);
    await tester.enterText(_key('group-name'), 'Night shift');
    await _tap(tester, _saveButton);
    expect(gateway.groups.first.id, 'p1');
    expect(gateway.groups.first.name, 'Night shift');
    expect(gateway.groups.first.address, 'Night-shift');
    expect(gateway.groupReasons, ['Rename truck-genie']);
    expect(find.text('Night shift'), findsOneWidget);

    await tester.tap(_key('group-more'));
    await tester.pumpAndSettle();
    await tester.tap(_key('group-delete'));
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
    expect(gateway.groups.map((row) => row.id), ['p2']);
    expect(gateway.groupReasons.last, 'Delete Night shift');
    expect(gateway.groupRemovals, [true]);
    // Back in Agents, without the deleted group.
    expect(_key('group-p1'), findsNothing);
    expect(_key('group-p2'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 2));

    await _tap(tester, _key('group-p2'));
    await tester.tap(_key('group-more'));
    await tester.pumpAndSettle();
    await tester.tap(_key('group-delete'));
    await tester.pumpAndSettle();
    await _tap(tester, _key('delete-all'));
    expect(choice().groupValue, isFalse);
    await _tap(tester, _saveButton);
    expect(gateway.groups, isEmpty);
    expect(gateway.groupRemovals, [true, false]);
    await gateway.dispose();
  });

  testWidgets('New group sends one group however often it is sent', (
    tester,
  ) async {
    final gateway = _SentGateway();
    await _open(tester, gateway);
    await _tap(tester, _key('add-group'));
    await tester.enterText(_key('group-name'), 'Portal release');
    await _tap(tester, _key('group-messaging-tick'));
    gateway.groupFailure = 'Station didn’t answer.';
    await _tap(tester, _saveButton);
    gateway.groupFailure = null;
    await _tap(tester, _saveButton);
    expect(gateway.sentIds, [gateway.groups.single.id, gateway.sentIds.first]);

    await _tap(tester, _key('groups-back'));
    await _tap(tester, _key('add-group'));
    await tester.enterText(_key('group-name'), 'Night shift');
    await _tap(tester, _key('group-messaging-tick'));
    await _tap(tester, _saveButton);
    expect(gateway.sentIds.last, isNot(gateway.sentIds.first));
    await gateway.dispose();
  });

  testWidgets('a change that isn’t confirmed stays on its sheet, unsaved', (
    tester,
  ) async {
    final gateway = _gateway(groups: [_group()])
      ..groupFailure = 'Nothing was signed.';
    await _open(tester, gateway);
    await _tap(tester, _key('group-p1'));
    await tester.tap(_key('change-hosts'));
    await tester.pumpAndSettle();
    await _tap(tester, _key('tick-host-$_truck'));
    await _tap(tester, _saveButton);
    expect(
      tester.widget<Text>(_key('sheet-problem')).data,
      'Nothing was signed.',
    );
    expect(gateway.groups.single, _group());

    // The same sheet saves once the check passes.
    gateway.groupFailure = null;
    await _tap(tester, _saveButton);
    expect(gateway.groups.single.hosts, [_genie]);
    expect(_saveButton, findsNothing);
    await gateway.dispose();
  });

  testWidgets(
    'a read that fails after a save shows, and changes wait for one',
    (tester) async {
      final gateway = _gateway(groups: [_group()]);
      await _open(tester, gateway);
      await _tap(tester, _key('group-p1'));
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      await _tap(tester, _key('tick-host-$_truck'));
      gateway.groupReadFailure = 'Station didn’t answer.';
      await _tap(tester, _saveButton);

      // The change was saved, but the page still shows the read before it.
      expect(gateway.groups.single.hosts, [_genie]);
      expect(_saveButton, findsNothing);
      expect(find.text('Station didn’t answer.'), findsOneWidget);
      expect(_key('group-host-$_truck'), findsOneWidget);
      TextButton button(String key) => tester.widget(_key(key));
      expect(button('change-hosts').onPressed, isNull);
      expect(button('change-repos').onPressed, isNull);
      expect(button('messaging-off').onPressed, isNull);
      expect(tester.widget<IconButton>(_key('group-more')).onPressed, isNull);

      gateway.groupReadFailure = null;
      await _tap(tester, find.text('Try again'));
      expect(find.text('Station didn’t answer.'), findsNothing);
      expect(find.text('Try again'), findsNothing);
      expect(_key('group-host-$_truck'), findsNothing);
      expect(button('change-hosts').onPressed, isNotNull);
      await gateway.dispose();
    },
  );

  test('an older read’s answer never replaces a newer one’s', () async {
    final gateway = _gateway(gateway: _HeldGateway()) as _HeldGateway;
    final controller = WorkspaceController(gateway);
    await controller.start();
    final reads = gateway.reads = [];
    AccountGroups answer(String name) => (
      groups: [_group(name: name)],
      keys: const {},
      repos: const [],
      revision: name,
    );
    unawaited(controller.readGroups());
    unawaited(controller.readGroups());
    reads[1].complete(answer('newer'));
    await pumpEventQueue();
    expect(controller.group('p1')?.name, 'newer');
    reads[0].complete(answer('older'));
    await pumpEventQueue();
    expect(controller.group('p1')?.name, 'newer');

    // Nor does an older read's failure hide what the newer one gave.
    unawaited(controller.readGroups());
    unawaited(controller.readGroups());
    reads[3].complete(answer('newest'));
    reads[2].completeError(const FormatException('late'));
    await pumpEventQueue();
    expect(controller.group('p1')?.name, 'newest');
    expect(controller.groupsProblem, isNull);

    // A read begun on another account gives nothing.
    unawaited(controller.readGroups());
    gateway
      ..accountId = 'other-account'
      ..emit();
    await pumpEventQueue();
    expect(controller.accountGroups, isNull);
    reads[4].complete(answer('theirs'));
    await pumpEventQueue();
    expect(controller.accountGroups, isNull);
    controller.dispose();
    await gateway.dispose();
  });

  testWidgets(
    'a change based on an old read isn’t saved: the page reads again and says so',
    (tester) async {
      final gateway = _gateway(groups: [_group()]);
      await _open(tester, gateway);
      await _tap(tester, _key('group-p1'));

      // Another device adds a repo; then this one turns messaging off.
      var theirs = _group(repos: const [_astation, _atem]);
      gateway
        ..groups = [theirs]
        ..groupRevision += 1;
      await tester.tap(_key('messaging-off'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.groups.single, theirs);
      expect(gateway.groupReasons, isEmpty);
      expect(_in(_key('note'), changedElsewhere), findsOneWidget);
      expect(
        changedElsewhere,
        'This changed on another device. Check it and try again.',
      );
      expect(_key('group-repo-$_atem'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      // The same from a sheet, which held the old state: it closes.
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      await _tap(tester, _key('tick-host-$_truck'));
      theirs = _group(repos: const [_atem]);
      gateway
        ..groups = [theirs]
        ..groupRevision += 1;
      await tester.tap(_saveButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gateway.groups.single, theirs);
      expect(gateway.groupReasons, isEmpty);
      expect(_in(_key('note'), changedElsewhere), findsOneWidget);
      expect(_saveButton, findsNothing);
      expect(_key('group-repo-$_astation'), findsNothing);
      expect(_key('group-host-$_truck'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      // Made again on what the page now shows, the change is saved.
      await tester.tap(_key('change-hosts'));
      await tester.pumpAndSettle();
      await _tap(tester, _key('tick-host-$_truck'));
      await _tap(tester, _saveButton);
      expect(gateway.groups.single.hosts, [_genie]);
      expect(gateway.groups.single.repos, [_atem]);
      await gateway.dispose();
    },
  );

  testWidgets(
    'a group saved without its credentials closes its sheet and says so',
    (tester) async {
      const said = 'The group was saved. The credentials weren’t changed.';
      final gateway = _gateway(groups: [_group()])
        ..groupCredentialsUnchanged = true;
      await _open(tester, gateway);
      await _tap(tester, _key('group-p1'));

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
      expect(gateway.groups.single.messaging, isFalse);
      expect(_in(_key('note'), said), findsOneWidget);
      expect(find.text('Messaging is off.'), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      await changeHosts(_truck);
      expect(gateway.groups.single.hosts, [_genie]);
      expect(_in(_key('note'), said), findsOneWidget);
      expect(_saveButton, findsNothing);
      expect(_key('group-host-$_truck'), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      // The page holds what was saved, so the next change is saved too.
      gateway.groupCredentialsUnchanged = false;
      await changeHosts(_truck);
      expect(gateway.groups.single.hosts, unorderedEquals([_genie, _truck]));
      expect(find.text(changedElsewhere), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));
      await gateway.dispose();
    },
  );

  testWidgets('a new group’s page opens without the keyboard', (tester) async {
    final gateway = _HeldGateway();
    await launch(
      tester,
      _gateway(gateway: gateway),
      'agents',
      size: const Size(390, 1600),
    );
    int hides() => tester.testTextInput.log
        .where((call) => call.method == 'TextInput.hide')
        .length;
    Future<void> faceID() async {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
    }

    await _tap(tester, _key('add-group'));
    await tester.enterText(_key('group-name'), 'Portal release');
    await _tap(tester, _key('group-messaging-tick'));
    expect(tester.testTextInput.isVisible, isTrue);
    final hold = gateway.hold = Completer();
    await tester.tap(_saveButton);
    await tester.pump();
    expect(tester.testTextInput.isVisible, isFalse, reason: 'before Face ID');

    // iOS may put it back as Face ID goes.
    final before = hides();
    await faceID();
    expect(hides(), before + 1);
    hold.complete();
    await tester.pumpAndSettle();
    expect(_key('groups-back'), findsOneWidget);
    expect(tester.testTextInput.isVisible, isFalse);

    // A field that is typed in keeps it over Face ID.
    await _tap(tester, _key('groups-back'));
    final search = find.byType(TextField);
    await tester.enterText(search, 'p');
    await tester.pumpAndSettle();
    await faceID();
    expect(tester.testTextInput.isVisible, isTrue);

    // A tap beside it, or a drag of the page, closes it.
    await tester.tapAt(tester.getBottomLeft(search) + const Offset(4, 8));
    await tester.pump();
    expect(tester.testTextInput.isVisible, isFalse);
    tester.view.physicalSize = const Size(390, 400);
    await tester.pumpAndSettle();
    await tester.tap(search);
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.dragFrom(
      tester.getBottomLeft(search) + const Offset(4, 8),
      const Offset(0, -60),
    );
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isFalse);
    await gateway.dispose();
  });

  testWidgets('nothing closes a sheet while its save runs', (tester) async {
    final gateway = _HeldGateway();
    await _open(tester, _gateway(groups: [_group()], gateway: gateway));
    await _tap(tester, _key('group-p1'));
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
    expect(gateway.groups.single.hosts, [_genie, _truck]);

    hold.complete();
    await tester.pumpAndSettle();
    expect(find.text('Hosts in truck-genie'), findsNothing);
    expect(gateway.groups.single.hosts, [_genie]);
    expect(_key('group-host-$_truck'), findsNothing);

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

  testWidgets('unticking a host names the group’s credentials it could read', (
    tester,
  ) async {
    const key = ConnectionItem(
      id: 'k1',
      name: 'Demo',
      ref: 'Agora:Demo',
      places: [ConnectionPlace.group('p1')],
    );
    final gateway = _gateway(groups: [_group()])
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
          scope: ConnectionPlace.group('p1'),
        ),
        ScopedItem(
          id: 's2',
          kind: ScopedKind.credential,
          name: 'NOTARY_KEY',
          scope: ConnectionPlace.repo(_astation),
        ),
        // Not the group's: the host keeps these.
        ScopedItem(
          id: 's3',
          kind: ScopedKind.credential,
          name: 'OTHER_GROUP',
          scope: ConnectionPlace.group('p2'),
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
          scope: ConnectionPlace.group('p1'),
        ),
      ];
    await _open(tester, gateway);
    await _tap(tester, _key('group-p1'));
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
  });

  testWidgets('the Hosts sheet opens without what didn’t load', (tester) async {
    final gateway = _gateway(groups: [_group()])
      ..scoped = const [
        ScopedItem(
          id: 's1',
          kind: ScopedKind.credential,
          name: 'NOTARY_KEY',
          scope: ConnectionPlace.group('p1'),
        ),
      ]
      ..connectionReadFailure = 'Station didn’t answer.';
    await _open(tester, gateway);
    await _tap(tester, _key('group-p1'));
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
      'Truck leaves the group. It stays paired.',
    );
    await _tap(tester, _saveButton);
    expect(gateway.groups.single.hosts, [_genie]);
    await gateway.dispose();
  });
}
