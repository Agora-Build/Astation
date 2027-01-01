import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'account_connection.dart';
import 'account_group.dart';
import 'account_widgets.dart';
import 'activity.dart';
import 'connections.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'note.dart';
import 'scoped_item.dart';
import 'scoped_items.dart';
import 'theme.dart';
import 'workspace.dart' show HostListWatch, HostStatusDot;

const _goBack = 'Go back and open this group again.';

enum _Tab {
  overview('Overview'),
  credentials('Credentials', ScopedKind.credential),
  memory('Memory', ScopedKind.fact),
  vault('Vault', ScopedKind.vault),
  activity('Activity');

  const _Tab(this.label, [this.kind]);
  final String label;

  /// What the tab lists. Null for Overview and Activity.
  final ScopedKind? kind;
}

/// One group's page in Agents: its messaging, hosts and repos, with what its
/// agents can use and what its hosts sent each other. Every save in Overview
/// is one signed device-list change.
class GroupsPage extends StatefulWidget {
  const GroupsPage({
    super.key,
    required this.controller,
    required this.group,
    required this.back,
  });
  final WorkspaceController controller;

  /// The group's ID.
  final String group;

  /// The page it was opened from.
  final String back;

  @override
  State<GroupsPage> createState() => _GroupsPageState();
}

class _GroupsPageState extends State<GroupsPage> {
  final _title = GlobalKey();

  /// The state the page opened on.
  late final WorkspaceSnapshot _reviewed;
  _Tab _tab = _Tab.overview;

  /// The connection opened from Credentials, whose page shows over the group.
  ({String connection, String item})? _connection;
  bool _busy = false;

  WorkspaceController get controller => widget.controller;

  /// Any phone on the account reads the groups; a manager changes them too,
  /// and sees what their agents use and send.
  bool get _manages => _reviewed.managesDeviceList;

  /// Still the phone, role and account the page opened on.
  bool get _current =>
      mounted &&
      onAccount(controller, _reviewed) &&
      controller.snapshot?.managesDeviceList == _manages;

  /// Nothing is changed after a failed read until one succeeds.
  bool get _idle => _current && !_busy && controller.groupsProblem == null;

  @override
  void initState() {
    super.initState();
    _reviewed = controller.snapshot!;
    unawaited(controller.readGroups());
    unawaited(controller.readRepos());
  }

  Future<String?> _save(AccountGroups loaded, _Change change) async {
    if (!_idle) return _goBack;
    setState(() => _busy = true);
    try {
      return await _saveGroups(context, controller, _title, loaded, change);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _set(AccountGroups loaded, GroupEdit edit) =>
      _save(loaded, _setting(controller, edit));

  /// Shows [sheet] and then [saved] under the title when it saved.
  Future<void> _sheet(Widget sheet, [String? saved]) async {
    final done = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => sheet,
    );
    if (done == true && saved != null && mounted) {
      showNote(context, saved, below: _title);
    }
  }

  /// Your devices while a change is saved: an offline one gets it later.
  List<Widget> _devices() {
    final state = controller.snapshot;
    final others = state?.trustedDevices ?? const <TrustedDevice>[];
    if (state == null || others.isEmpty) return const [];
    return [
      const SizedBox(height: 14),
      AccountCard(
        rows: [
          for (final (id, name, online) in [
            (state.deviceId, state.deviceName, true),
            for (final row in others)
              (
                row.device,
                row.name.isEmpty ? row.device : row.name,
                row.online,
              ),
          ])
            AccountRow(
              key: ValueKey('change-device-$id'),
              title: name,
              sub: online ? 'Ready' : 'Offline · catches up later',
              trailing: online
                  ? const Icon(Icons.check, size: 17, color: AppColors.live)
                  : null,
            ),
        ],
      ),
    ];
  }

  Future<void> _turnOff(AccountGroup group, AccountGroups loaded) async {
    final failure = await _set(loaded, GroupRules.turnOff(group));
    if (!mounted || failure == changedElsewhere) return;
    showNote(
      context,
      failure ?? 'Messaging is off.',
      problem: failure != null,
      below: _title,
    );
  }

  Future<void> _more(AccountGroup group, AccountGroups loaded) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (sheet) => Padding(
        padding: const EdgeInsets.fromLTRB(22, 6, 22, 26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(group.name, style: sheetTitleText),
            const SizedBox(height: 14),
            OutlinedButton(
              key: const ValueKey('group-rename'),
              onPressed: () => Navigator.pop(sheet, 'rename'),
              child: const Text('Rename group'),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const ValueKey('group-delete'),
              style: OutlinedButton.styleFrom(
                foregroundColor: Theme.of(sheet).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(sheet, 'delete'),
              child: const Text('Delete group'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || !_idle) return;
    if (picked == 'rename') {
      await _sheet(
        _RenameSheet(
          group: group,
          existing: loaded.groups,
          onSave: (edit) => _set(loaded, edit),
        ),
        'Group renamed.',
      );
    } else if (picked == 'delete') {
      var deleted = false;
      await _sheet(
        _DeleteSheet(
          group: group,
          onSave: (moveToGlobal) async {
            final failure = await _save(
              loaded,
              (context, account, revision) =>
                  controller.gateway.removeAccountGroup(
                    context,
                    account,
                    group.id,
                    GroupRules.deleteReason(group),
                    revision,
                    moveToGlobal: moveToGlobal,
                  ),
            );
            deleted = failure == null;
            return failure;
          },
        ),
        'Group deleted.',
      );
      if (deleted && mounted) controller.selectTab(WorkspaceTab.agents);
    }
  }

  /// The Hosts sheet names what a host that leaves could read, so the
  /// group's credentials are read first. It opens without them too.
  Future<void> _changeHosts(
    AccountGroup group,
    AccountGroups loaded,
    List<HostSummary> hosts,
  ) async {
    final reviewed = _reviewed, account = reviewed.account!.id;
    List<String>? credentials;
    setState(() => _busy = true);
    try {
      final items = (await controller.gateway.scopedItems(
        reviewed.context,
        account,
        ScopedKind.credential,
      )).items;
      var connections = const <AccountConnection>[];
      try {
        connections = (await controller.gateway.accountConnections(
          reviewed.context,
          account,
        )).connections;
      } catch (_) {
        // The named values are listed without what the connections bring.
      }
      credentials = ScopedList.ofGroup(group, items, connections);
    } catch (_) {
      // The sheet says which hosts leave, and not what they could read.
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!_idle) return;
    await _sheet(
      _HostsSheet(
        group: group,
        hosts: hosts,
        keys: loaded.keys,
        credentials: credentials,
        onSave: (edit) => _set(loaded, edit),
      ),
      'Hosts saved.',
    );
  }

  @override
  Widget build(BuildContext context) => HostListWatch(
    controller: controller,
    child: ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final loaded = controller.accountGroups;
        final hosts = controller.snapshot?.hosts ?? const <HostSummary>[];
        final group = controller.group(widget.group);
        if (_connection case final open?) {
          return ConnectionsPage(
            controller: controller,
            reviewed: _reviewed,
            open: open,
            back: group?.name ?? widget.back,
            onBack: () => setState(() => _connection = null),
          );
        }
        return AccountPage(
          controller: controller,
          backKey: const ValueKey('groups-back'),
          back: widget.back,
          onBack: controller.closeAgentsPage,
          children: [
            Row(
              key: _title,
              children: [
                Expanded(
                  child: Text(
                    group?.name ?? '',
                    style: const TextStyle(
                      fontFamily: 'PlexSerif',
                      fontSize: 30,
                    ),
                  ),
                ),
                if (group != null && _manages)
                  IconButton(
                    key: const ValueKey('group-more'),
                    tooltip: 'More for ${group.name}',
                    icon: const Icon(Icons.more_horiz),
                    onPressed: _idle ? () => _more(group, loaded!) : null,
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (!_current)
              const Text(_goBack, style: mutedText)
            else ...[
              if (controller.groupsProblem case final problem?) ...[
                Text(problem, style: mutedText),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    onPressed: controller.readGroups,
                    child: const Text('Try again'),
                  ),
                ),
              ] else if (group == null)
                const Text('This group was deleted.', style: mutedText),
              if (group != null) ..._group(group, loaded!, hosts),
            ],
          ],
        );
      },
    ),
  );

  List<Widget> _group(
    AccountGroup group,
    AccountGroups loaded,
    List<HostSummary> hosts,
  ) {
    HostSummary? host(String id) =>
        hosts.where((row) => row.id == id).firstOrNull;
    final names = [
      for (final id in group.hosts) widget.controller.hostName(id),
    ];
    final tabs = [
      const SizedBox(height: 8),
      SegmentedButton<_Tab>(
        showSelectedIcon: false,
        style: const ButtonStyle(
          padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 6)),
        ),
        segments: [
          for (final tab in _Tab.values)
            ButtonSegment(
              value: tab,
              // The names fit one row at any text size.
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(tab.label, maxLines: 1),
              ),
            ),
        ],
        selected: {_tab},
        onSelectionChanged: (picked) => setState(() => _tab = picked.first),
      ),
    ];
    if (_tab.kind case final kind?) {
      return [
        ...tabs,
        ScopedItems(
          key: ValueKey('${kind.name}-${group.id}'),
          controller: controller,
          reviewed: _reviewed,
          kind: kind,
          group: group,
          loaded: loaded,
          hosts: {for (final row in hosts) row.id: hostTitle(row, hosts)},
          title: _title,
          onConnection: (connection, item) => setState(
            () => _connection = (connection: connection, item: item),
          ),
        ),
      ];
    }
    if (_tab == _Tab.activity) {
      return [
        ...tabs,
        const SizedBox(height: 16),
        GroupActivity(
          key: ValueKey('activity-${group.id}'),
          controller: controller,
          reviewed: _reviewed,
          group: group,
          hosts: {for (final row in hosts) row.id: hostTitle(row, hosts)},
          title: _title,
        ),
      ];
    }
    return [
      if (_manages)
        ...tabs
      else
        const Text('Only a manager can change this group.', style: mutedText),
      const SizedBox(height: 16),
      AccountCard(
        rows: [
          AccountRow(
            key: const ValueKey('group-messaging'),
            title: 'Messaging',
            sub: GroupRules.messaging(group, names),
            wrap: true,
            trailing: !_manages
                ? null
                : group.messaging
                ? TextButton(
                    key: const ValueKey('messaging-off'),
                    onPressed: _idle ? () => _turnOff(group, loaded) : null,
                    child: const Text('Turn off'),
                  )
                : group.hosts.length < 2
                ? null
                : TextButton(
                    key: const ValueKey('messaging-on'),
                    onPressed: !_idle
                        ? null
                        : () => _sheet(
                            ConfirmSheet(
                              title: 'Enable messaging?',
                              text: GroupRules.enableText(names),
                              button: 'Enable with $deviceCheck',
                              children: _devices(),
                              onSave: () =>
                                  _set(loaded, GroupRules.enable(group, names)),
                            ),
                            'Messaging is on.',
                          ),
                    child: const Text('Enable'),
                  ),
          ),
        ],
      ),
      AccountSection(
        'Atem hosts',
        button: const ValueKey('change-hosts'),
        changeable: _manages,
        onChange: _idle ? () => _changeHosts(group, loaded, hosts) : null,
      ),
      AccountCard(
        empty: 'No hosts yet.',
        rows: [
          for (final id in group.hosts)
            switch (host(id)) {
              final row? => AccountRow(
                key: ValueKey('group-host-$id'),
                title: hostTitle(row, hosts),
                sub: switch (row) {
                  HostSummary(status: HostStatus.connected) =>
                    controller.agentCount(id),
                  HostSummary(:final pairedOn?) => 'Paired on $pairedOn',
                  _ => '',
                },
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _Status(row.status),
                    const Icon(Icons.chevron_right, size: 17),
                  ],
                ),
                onTap: () => controller.selectHost(row),
              ),
              null => AccountRow(
                key: ValueKey('group-host-$id'),
                title: id,
                sub: '',
              ),
            },
        ],
      ),
      AccountSection(
        'Git repos',
        button: const ValueKey('change-repos'),
        changeable: _manages,
        onChange: !_idle
            ? null
            : () => _sheet(
                _withRepos(
                  controller,
                  loaded,
                  (seen) => _ReposSheet(
                    group: group,
                    seen: seen,
                    repoKey: controller.gateway.repoKey,
                    onSave: (edit) => _set(loaded, edit),
                  ),
                ),
                'Repos saved.',
              ),
      ),
      AccountCard(
        empty: group.reposHidden ? GroupRules.reposHidden : 'No repos yet.',
        rows: [
          for (final repo in group.repos)
            AccountRow(
              key: ValueKey('group-repo-$repo'),
              title: AccountGroup.shortName(repo),
              sub: 'Hosts use their own checkout',
            ),
        ],
      ),
    ];
  }
}

typedef _Change = Future<void> Function(
  String context,
  String account,
  String revision,
);

_Change _setting(WorkspaceController controller, GroupEdit edit) =>
    (context, account, revision) => controller.gateway.setAccountGroup(
      context,
      account,
      edit.group!,
      edit.text,
      revision,
    );

/// One signed change based on [loaded], then the groups read again. Null once
/// saved, else why not. [changedElsewhere] closes a sheet: the groups were
/// read again, and a note under [title] says why.
Future<String?> _saveGroups(
  BuildContext context,
  WorkspaceController controller,
  GlobalKey title,
  AccountGroups loaded,
  _Change change,
) async {
  final state = controller.snapshot!;
  try {
    await change(state.context, state.account!.id, loaded.revision);
    await controller.readGroups();
    return null;
  } catch (error) {
    final note = switch (error) {
      GatewayFailure(code: GatewayFailure.stale) => changedElsewhere,
      GatewayFailure(
        code: GatewayFailure.credentialsUnchanged,
        :final message,
      ) =>
        message,
      _ => null,
    };
    if (note != null) {
      await controller.readGroups();
      if (context.mounted) {
        showNote(context, note, problem: true, below: title);
      }
      return changedElsewhere;
    }
    return error is GatewayFailure
        ? error.message
        : 'The change wasn’t saved. Try again.';
  }
}

/// Shows New group, then opens the group it made.
Future<void> newGroup(
  BuildContext context,
  WorkspaceController controller,
  GlobalKey title,
) async {
  final reviewed = controller.snapshot!, loaded = controller.accountGroups!;
  String? created;
  unawaited(controller.readRepos());
  await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _withRepos(
      controller,
      loaded,
      (seen) => _AddGroupSheet(
        hosts: reviewed.hosts,
        loaded: loaded,
        seen: seen,
        repoKey: controller.gateway.repoKey,
        onSave: (edit) async {
          if (!managesAccount(controller, reviewed)) {
            return 'Go back and open New group again.';
          }
          final failure = await _saveGroups(
            context,
            controller,
            title,
            loaded,
            _setting(controller, edit),
          );
          if (failure == null) created = edit.group!.id;
          return failure;
        },
      ),
    ),
  );
  if (created case final id?) controller.openGroup(id);
}

/// A sheet with the repos seen on the hosts, also those a host names while it
/// is open.
Widget _withRepos(
  WorkspaceController controller,
  AccountGroups loaded,
  Widget Function(List<String> seen) sheet,
) => ListenableBuilder(
  listenable: controller,
  builder: (_, _) => sheet((controller.accountGroups ?? loaded).repos),
);

class _Status extends StatelessWidget {
  const _Status(this.status);
  final HostStatus? status;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      HostStatusDot(status: status),
      const SizedBox(width: 6),
      Text(status?.label ?? '', maxLines: 1, style: smallText),
    ],
  );
}

extension on SheetSaving {
  /// Saves [edit], or shows why it was refused.
  Future<void> save(
    GroupEdit edit,
    Future<String?> Function(GroupEdit) onSave,
  ) => run(() async => edit.group == null ? edit.text : await onSave(edit));
}

/// One tick for each paired host. A host Station doesn't reach, with no
/// messaging key on the list, can't be added; it can still be unticked.
List<Widget> _hostTicks(
  List<HostSummary> hosts,
  Set<String> keys,
  List<String> ticked,
  void Function(String host, bool on) tick,
) => [
  for (final host in hosts)
    SheetTick(
      key: ValueKey('tick-host-${host.id}'),
      title: hostTitle(host, hosts),
      sub: [
        ?host.status?.label,
        if (!_canJoin(host, keys)) GroupRules.cannotJoin,
      ].join(' · '),
      value: ticked.contains(host.id),
      onChanged: _canJoin(host, keys) || ticked.contains(host.id)
          ? (on) => tick(host.id, on)
          : null,
    ),
];

bool _canJoin(HostSummary host, Set<String> keys) =>
    keys.contains(host.id) || host.status.reachable;

/// The repo key the shared core makes of a remote, or null.
typedef _RepoKey = Future<String?> Function(String remote);

/// The field for a repo that isn't in the list.
Widget _repoField(ValueChanged<String> onChanged) => TextField(
  key: const ValueKey('group-repo'),
  autocorrect: false,
  keyboardType: TextInputType.url,
  textInputAction: TextInputAction.done,
  decoration: const InputDecoration(hintText: 'github.com/owner/repo'),
  onChanged: onChanged,
);

/// The change [edit] makes with the key of the repo in [_repoField], null
/// when it is empty. Null once [onSave] saved it, else why not.
Future<String?> _saveTyped(
  String typed,
  _RepoKey repoKey,
  GroupEdit Function(String? key) edit,
  Future<String?> Function(GroupEdit) onSave,
) async {
  String? key;
  if (typed.trim() case final remote when remote.isNotEmpty) {
    try {
      key = await repoKey(remote);
    } on GatewayFailure catch (error) {
      return error.message;
    }
    if (key == null) return GroupRules.noRepoKey;
    AccountGroup.learn(remote, key);
  }
  final change = edit(key);
  return change.group == null ? change.text : onSave(change);
}

class _AddGroupSheet extends StatefulWidget {
  const _AddGroupSheet({
    required this.hosts,
    required this.loaded,
    required this.seen,
    required this.repoKey,
    required this.onSave,
  });
  final List<HostSummary> hosts;
  final AccountGroups loaded;
  final List<String> seen;
  final _RepoKey repoKey;
  final Future<String?> Function(GroupEdit) onSave;

  @override
  State<_AddGroupSheet> createState() => _AddGroupSheetState();
}

class _AddGroupSheetState extends State<_AddGroupSheet> with SheetSaving {
  /// One group however often it is sent: a save that failed may have landed.
  final id = AccountGroup.newId();
  String name = '';
  final hosts = <String>[];
  final repos = <String>[];
  String added = '';
  bool messaging = true;

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: 'New group',
    problem: problem,
    button: 'Create with $deviceCheck',
    onSave: saving
        ? null
        : () => run(
            () => _saveTyped(
              added,
              widget.repoKey,
              (key) => GroupRules.create(
                id: id,
                name: name,
                // Saved in the order the hosts are listed.
                hosts: [
                  for (final host in widget.hosts)
                    if (hosts.contains(host.id)) host.id,
                ],
                repos: {...repos, ?key}.toList(),
                messaging: messaging,
                existing: widget.loaded.groups,
              ),
              widget.onSave,
            ),
          ),
    children: [
      const SizedBox(height: 14),
      TextField(
        key: const ValueKey('group-name'),
        autofocus: true,
        inputFormatters: [LengthLimitingTextInputFormatter(64)],
        textInputAction: TextInputAction.done,
        decoration: const InputDecoration(hintText: 'Name'),
        onChanged: (value) => setState(() => name = value),
      ),
      if (widget.hosts.isNotEmpty) ...[
        sheetLabel('Hosts'),
        ..._hostTicks(
          widget.hosts,
          widget.loaded.keys,
          hosts,
          (host, on) =>
              setState(() => on ? hosts.add(host) : hosts.remove(host)),
        ),
      ],
      sheetLabel('Git repos'),
      for (final repo in widget.seen)
        SheetTick(
          key: ValueKey('tick-repo-$repo'),
          title: AccountGroup.shortName(repo),
          sub: 'Seen on your hosts',
          value: repos.contains(repo),
          onChanged: (on) =>
              setState(() => on ? repos.add(repo) : repos.remove(repo)),
        ),
      const SizedBox(height: 8),
      _repoField((value) => setState(() => added = value)),
      const SizedBox(height: 8),
      SheetTick(
        key: const ValueKey('group-messaging-tick'),
        title: 'Enable messaging between these hosts',
        sub: '',
        value: messaging,
        onChanged: (on) => setState(() => messaging = on),
      ),
    ],
  );
}

class _HostsSheet extends StatefulWidget {
  const _HostsSheet({
    required this.group,
    required this.hosts,
    required this.keys,
    required this.credentials,
    required this.onSave,
  });
  final AccountGroup group;
  final List<HostSummary> hosts;
  final Set<String> keys;

  /// The group's credentials, which its hosts can read. Null when they
  /// didn't load.
  final List<String>? credentials;
  final Future<String?> Function(GroupEdit) onSave;

  @override
  State<_HostsSheet> createState() => _HostsSheetState();
}

class _HostsSheetState extends State<_HostsSheet> with SheetSaving {
  late final ticked = [...widget.group.hosts];

  @override
  Widget build(BuildContext context) {
    void tick(String host, bool on) =>
        setState(() => on ? ticked.add(host) : ticked.remove(host));
    // A host in the group that this phone doesn't list can still leave it.
    final unlisted = [
      for (final id in widget.group.hosts)
        if (!widget.hosts.any((host) => host.id == id)) id,
    ];
    final leaving = [
      for (final id in widget.group.hosts)
        if (!ticked.contains(id))
          switch (widget.hosts.where((host) => host.id == id).firstOrNull) {
            final host? => hostTitle(host, widget.hosts),
            null => id,
          },
    ];
    return AccountSheet(
      title: 'Hosts in ${widget.group.name}',
      text: GroupRules.hostsText,
      problem: problem,
      button: 'Save with $deviceCheck',
      onSave: saving
          ? null
          : () => save(GroupRules.hosts(widget.group, ticked), widget.onSave),
      children: [
        const SizedBox(height: 6),
        ..._hostTicks(widget.hosts, widget.keys, ticked, tick),
        for (final id in unlisted)
          SheetTick(
            key: ValueKey('tick-host-$id'),
            title: id,
            sub: '',
            value: ticked.contains(id),
            onChanged: (on) => tick(id, on),
          ),
        if (leaving.isNotEmpty && widget.credentials?.isEmpty != true) ...[
          const SizedBox(height: 10),
          Text(
            GroupRules.leaving(leaving, widget.credentials),
            key: const ValueKey('hosts-leaving'),
            style: const TextStyle(color: AppColors.amber, fontSize: 13),
          ),
        ],
      ],
    );
  }
}

class _ReposSheet extends StatefulWidget {
  const _ReposSheet({
    required this.group,
    required this.seen,
    required this.repoKey,
    required this.onSave,
  });
  final AccountGroup group;

  /// Repos the hosts report.
  final List<String> seen;

  final _RepoKey repoKey;
  final Future<String?> Function(GroupEdit) onSave;

  @override
  State<_ReposSheet> createState() => _ReposSheetState();
}

class _ReposSheetState extends State<_ReposSheet> with SheetSaving {
  late final ticked = [...widget.group.repos];
  String added = '';

  @override
  Widget build(BuildContext context) {
    final repos = {...widget.seen, ...widget.group.repos}.toList()..sort();
    return AccountSheet(
      title: 'Repos in ${widget.group.name}',
      text: GroupRules.reposText,
      problem: problem,
      button: 'Save with $deviceCheck',
      onSave: saving
          ? null
          : () => run(
              () => _saveTyped(
                added,
                widget.repoKey,
                (key) => GroupRules.repos(widget.group, ticked, key),
                widget.onSave,
              ),
            ),
      children: [
        const SizedBox(height: 6),
        for (final repo in repos)
          SheetTick(
            key: ValueKey('tick-repo-$repo'),
            title: AccountGroup.shortName(repo),
            sub: widget.seen.contains(repo) ? 'Seen on your hosts' : '',
            value: ticked.contains(repo),
            onChanged: (on) =>
                setState(() => on ? ticked.add(repo) : ticked.remove(repo)),
          ),
        const SizedBox(height: 8),
        _repoField((value) => setState(() => added = value)),
      ],
    );
  }
}

class _RenameSheet extends StatefulWidget {
  const _RenameSheet({
    required this.group,
    required this.existing,
    required this.onSave,
  });
  final AccountGroup group;
  final List<AccountGroup> existing;
  final Future<String?> Function(GroupEdit) onSave;

  @override
  State<_RenameSheet> createState() => _RenameSheetState();
}

class _RenameSheetState extends State<_RenameSheet> with SheetSaving {
  late String name = widget.group.name;

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: 'Rename group',
    text: GroupRules.renameText,
    problem: problem,
    button: 'Save with $deviceCheck',
    onSave: saving
        ? null
        : () => save(
            GroupRules.rename(widget.group, name, widget.existing),
            widget.onSave,
          ),
    children: [
      const SizedBox(height: 14),
      TextFormField(
        key: const ValueKey('group-name'),
        initialValue: name,
        autofocus: true,
        inputFormatters: [LengthLimitingTextInputFormatter(64)],
        textInputAction: TextInputAction.done,
        onChanged: (value) => setState(() => name = value),
      ),
    ],
  );
}

/// Delete group: where its memory and vaults go, then the device's check.
class _DeleteSheet extends StatefulWidget {
  const _DeleteSheet({required this.group, required this.onSave});
  final AccountGroup group;
  final Future<String?> Function(bool moveToGlobal) onSave;

  @override
  State<_DeleteSheet> createState() => _DeleteSheetState();
}

class _DeleteSheetState extends State<_DeleteSheet> with SheetSaving {
  bool move = true;

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: 'Delete ${widget.group.name}?',
    text: GroupRules.deleteText,
    problem: problem,
    button: 'Delete with $deviceCheck',
    destructive: true,
    onSave: saving ? null : () => run(() => widget.onSave(move)),
    children: [
      const SizedBox(height: 6),
      RadioGroup<bool>(
        groupValue: move,
        onChanged: (picked) => setState(() => move = picked ?? move),
        child: Column(
          children: [
            for (final (value, title) in const [
              (true, GroupRules.moveToGlobal),
              (false, GroupRules.deleteToo),
            ])
              RadioListTile<bool>(
                key: ValueKey(value ? 'delete-move' : 'delete-all'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: value,
                title: Text(title, style: const TextStyle(fontSize: 14)),
              ),
          ],
        ),
      ),
    ],
  );
}
