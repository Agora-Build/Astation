import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'account_connection.dart';
import 'account_project.dart';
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
class ProjectsPage extends StatefulWidget {
  const ProjectsPage({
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
  State<ProjectsPage> createState() => _ProjectsPageState();
}

class _ProjectsPageState extends State<ProjectsPage> {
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
  }

  Future<String?> _save(AccountProjects loaded, _Change change) async {
    if (!_idle) return _goBack;
    setState(() => _busy = true);
    try {
      return await _saveGroups(context, controller, _title, loaded, change);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _set(AccountProjects loaded, ProjectEdit edit) =>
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

  Future<void> _turnOff(AccountProject project, AccountProjects loaded) async {
    final failure = await _set(loaded, ProjectRules.turnOff(project));
    if (!mounted || failure == changedElsewhere) return;
    showNote(
      context,
      failure ?? 'Messaging is off.',
      problem: failure != null,
      below: _title,
    );
  }

  Future<void> _more(AccountProject project, AccountProjects loaded) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (sheet) => Padding(
        padding: const EdgeInsets.fromLTRB(22, 6, 22, 26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(project.name, style: sheetTitleText),
            const SizedBox(height: 14),
            OutlinedButton(
              key: const ValueKey('project-rename'),
              onPressed: () => Navigator.pop(sheet, 'rename'),
              child: const Text('Rename group'),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const ValueKey('project-delete'),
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
          project: project,
          existing: loaded.projects,
          onSave: (edit) => _set(loaded, edit),
        ),
        'Group renamed.',
      );
    } else if (picked == 'delete') {
      var deleted = false;
      await _sheet(
        _DeleteSheet(
          project: project,
          onSave: (moveToGlobal) async {
            final failure = await _save(
              loaded,
              (context, account, revision) =>
                  controller.gateway.removeAccountProject(
                    context,
                    account,
                    project.id,
                    ProjectRules.deleteReason(project),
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
  /// project's credentials are read first. It opens without them too.
  Future<void> _changeHosts(
    AccountProject project,
    AccountProjects loaded,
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
      credentials = ScopedList.ofProject(project, items, connections);
    } catch (_) {
      // The sheet says which hosts leave, and not what they could read.
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!_idle) return;
    await _sheet(
      _HostsSheet(
        project: project,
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
        final loaded = controller.groups;
        final hosts = controller.snapshot?.hosts ?? const <HostSummary>[];
        final project = controller.group(widget.group);
        if (_connection case final open?) {
          return ConnectionsPage(
            controller: controller,
            reviewed: _reviewed,
            open: open,
            back: project?.name ?? widget.back,
            onBack: () => setState(() => _connection = null),
          );
        }
        return AccountPage(
          controller: controller,
          backKey: const ValueKey('projects-back'),
          back: widget.back,
          onBack: controller.closeAgentsPage,
          children: [
            Row(
              key: _title,
              children: [
                Expanded(
                  child: Text(
                    project?.name ?? '',
                    style: const TextStyle(
                      fontFamily: 'PlexSerif',
                      fontSize: 30,
                    ),
                  ),
                ),
                if (project != null && _manages)
                  IconButton(
                    key: const ValueKey('project-more'),
                    tooltip: 'More for ${project.name}',
                    icon: const Icon(Icons.more_horiz),
                    onPressed: _idle ? () => _more(project, loaded!) : null,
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
              ] else if (project == null)
                const Text('This group was deleted.', style: mutedText),
              if (project != null) ..._project(project, loaded!, hosts),
            ],
          ],
        );
      },
    ),
  );

  List<Widget> _project(
    AccountProject project,
    AccountProjects loaded,
    List<HostSummary> hosts,
  ) {
    HostSummary? host(String id) =>
        hosts.where((row) => row.id == id).firstOrNull;
    final names = [for (final id in project.hosts) host(id)?.shortName ?? id];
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
          key: ValueKey('${kind.name}-${project.id}'),
          controller: controller,
          reviewed: _reviewed,
          kind: kind,
          project: project,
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
        ProjectActivity(
          key: ValueKey('activity-${project.id}'),
          controller: controller,
          reviewed: _reviewed,
          project: project,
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
            key: const ValueKey('project-messaging'),
            title: 'Messaging',
            sub: ProjectRules.messaging(project, names),
            wrap: true,
            trailing: !_manages
                ? null
                : project.messaging
                ? TextButton(
                    key: const ValueKey('messaging-off'),
                    onPressed: _idle ? () => _turnOff(project, loaded) : null,
                    child: const Text('Turn off'),
                  )
                : project.hosts.length < 2
                ? null
                : TextButton(
                    key: const ValueKey('messaging-on'),
                    onPressed: !_idle
                        ? null
                        : () => _sheet(
                            ConfirmSheet(
                              title: 'Enable messaging?',
                              text: ProjectRules.enableText(names),
                              button: 'Enable with $deviceCheck',
                              children: _devices(),
                              onSave: () => _set(
                                loaded,
                                ProjectRules.enable(project, names),
                              ),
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
        onChange: _idle ? () => _changeHosts(project, loaded, hosts) : null,
      ),
      AccountCard(
        empty: 'No hosts yet.',
        rows: [
          for (final id in project.hosts)
            switch (host(id)) {
              final row? => AccountRow(
                key: ValueKey('project-host-$id'),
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
                key: ValueKey('project-host-$id'),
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
                _ReposSheet(
                  project: project,
                  seen: loaded.repos,
                  repoKey: controller.gateway.repoKey,
                  onSave: (edit) => _set(loaded, edit),
                ),
                'Repos saved.',
              ),
      ),
      AccountCard(
        empty: project.reposHidden ? ProjectRules.reposHidden : 'No repos yet.',
        rows: [
          for (final repo in project.repos)
            AccountRow(
              key: ValueKey('project-repo-$repo'),
              title: AccountProject.shortName(repo),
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

_Change _setting(WorkspaceController controller, ProjectEdit edit) =>
    (context, account, revision) => controller.gateway.setAccountProject(
      context,
      account,
      edit.project!,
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
  AccountProjects loaded,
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
  final reviewed = controller.snapshot!, loaded = controller.groups!;
  String? created;
  await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _AddProjectSheet(
      hosts: reviewed.hosts,
      loaded: loaded,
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
        if (failure == null) created = edit.project!.id;
        return failure;
      },
    ),
  );
  if (created case final id?) controller.openGroup(id);
}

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
    ProjectEdit edit,
    Future<String?> Function(ProjectEdit) onSave,
  ) => run(() async => edit.project == null ? edit.text : await onSave(edit));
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
        if (!_canJoin(host, keys)) ProjectRules.cannotJoin,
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
  key: const ValueKey('project-repo'),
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
  ProjectEdit Function(String? key) edit,
  Future<String?> Function(ProjectEdit) onSave,
) async {
  String? key;
  if (typed.trim() case final remote when remote.isNotEmpty) {
    try {
      key = await repoKey(remote);
    } on GatewayFailure catch (error) {
      return error.message;
    }
    if (key == null) return ProjectRules.noRepoKey;
  }
  final change = edit(key);
  return change.project == null ? change.text : onSave(change);
}

class _AddProjectSheet extends StatefulWidget {
  const _AddProjectSheet({
    required this.hosts,
    required this.loaded,
    required this.repoKey,
    required this.onSave,
  });
  final List<HostSummary> hosts;
  final AccountProjects loaded;
  final _RepoKey repoKey;
  final Future<String?> Function(ProjectEdit) onSave;

  @override
  State<_AddProjectSheet> createState() => _AddProjectSheetState();
}

class _AddProjectSheetState extends State<_AddProjectSheet> with SheetSaving {
  /// One project however often it is sent: a save that failed may have landed.
  final id = AccountProject.newId();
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
              (key) => ProjectRules.create(
                id: id,
                name: name,
                // Saved in the order the hosts are listed.
                hosts: [
                  for (final host in widget.hosts)
                    if (hosts.contains(host.id)) host.id,
                ],
                repos: {...repos, ?key}.toList(),
                messaging: messaging,
                existing: widget.loaded.projects,
              ),
              widget.onSave,
            ),
          ),
    children: [
      const SizedBox(height: 14),
      TextField(
        key: const ValueKey('project-name'),
        autofocus: true,
        inputFormatters: [LengthLimitingTextInputFormatter(64)],
        textInputAction: TextInputAction.done,
        decoration: const InputDecoration(hintText: 'Name'),
        onChanged: (value) => name = value,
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
      for (final repo in widget.loaded.repos)
        SheetTick(
          key: ValueKey('tick-repo-$repo'),
          title: AccountProject.shortName(repo),
          sub: 'Seen on your hosts',
          value: repos.contains(repo),
          onChanged: (on) =>
              setState(() => on ? repos.add(repo) : repos.remove(repo)),
        ),
      const SizedBox(height: 8),
      _repoField((value) => added = value),
      const SizedBox(height: 8),
      SheetTick(
        key: const ValueKey('project-messaging-tick'),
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
    required this.project,
    required this.hosts,
    required this.keys,
    required this.credentials,
    required this.onSave,
  });
  final AccountProject project;
  final List<HostSummary> hosts;
  final Set<String> keys;

  /// The project's credentials, which its hosts can read. Null when they
  /// didn't load.
  final List<String>? credentials;
  final Future<String?> Function(ProjectEdit) onSave;

  @override
  State<_HostsSheet> createState() => _HostsSheetState();
}

class _HostsSheetState extends State<_HostsSheet> with SheetSaving {
  late final ticked = [...widget.project.hosts];

  @override
  Widget build(BuildContext context) {
    void tick(String host, bool on) =>
        setState(() => on ? ticked.add(host) : ticked.remove(host));
    // A host in the project that this phone doesn't list can still leave it.
    final unlisted = [
      for (final id in widget.project.hosts)
        if (!widget.hosts.any((host) => host.id == id)) id,
    ];
    final leaving = [
      for (final id in widget.project.hosts)
        if (!ticked.contains(id))
          switch (widget.hosts.where((host) => host.id == id).firstOrNull) {
            final host? => hostTitle(host, widget.hosts),
            null => id,
          },
    ];
    return AccountSheet(
      title: 'Hosts in ${widget.project.name}',
      text: ProjectRules.hostsText,
      problem: problem,
      button: 'Save with $deviceCheck',
      onSave: saving
          ? null
          : () =>
                save(ProjectRules.hosts(widget.project, ticked), widget.onSave),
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
            ProjectRules.leaving(leaving, widget.credentials),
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
    required this.project,
    required this.seen,
    required this.repoKey,
    required this.onSave,
  });
  final AccountProject project;

  /// Repos the hosts report.
  final List<String> seen;

  final _RepoKey repoKey;
  final Future<String?> Function(ProjectEdit) onSave;

  @override
  State<_ReposSheet> createState() => _ReposSheetState();
}

class _ReposSheetState extends State<_ReposSheet> with SheetSaving {
  late final ticked = [...widget.project.repos];
  String added = '';

  @override
  Widget build(BuildContext context) {
    final repos = {...widget.seen, ...widget.project.repos}.toList()..sort();
    return AccountSheet(
      title: 'Repos in ${widget.project.name}',
      text: ProjectRules.reposText,
      problem: problem,
      button: 'Save with $deviceCheck',
      onSave: saving
          ? null
          : () => run(
              () => _saveTyped(
                added,
                widget.repoKey,
                (key) => ProjectRules.repos(widget.project, ticked, key),
                widget.onSave,
              ),
            ),
      children: [
        const SizedBox(height: 6),
        for (final repo in repos)
          SheetTick(
            key: ValueKey('tick-repo-$repo'),
            title: AccountProject.shortName(repo),
            sub: widget.seen.contains(repo) ? 'Seen on your hosts' : '',
            value: ticked.contains(repo),
            onChanged: (on) =>
                setState(() => on ? ticked.add(repo) : ticked.remove(repo)),
          ),
        const SizedBox(height: 8),
        _repoField((value) => added = value),
      ],
    );
  }
}

class _RenameSheet extends StatefulWidget {
  const _RenameSheet({
    required this.project,
    required this.existing,
    required this.onSave,
  });
  final AccountProject project;
  final List<AccountProject> existing;
  final Future<String?> Function(ProjectEdit) onSave;

  @override
  State<_RenameSheet> createState() => _RenameSheetState();
}

class _RenameSheetState extends State<_RenameSheet> with SheetSaving {
  late String name = widget.project.name;

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: 'Rename group',
    text: ProjectRules.renameText,
    problem: problem,
    button: 'Save with $deviceCheck',
    onSave: saving
        ? null
        : () => save(
            ProjectRules.rename(widget.project, name, widget.existing),
            widget.onSave,
          ),
    children: [
      const SizedBox(height: 14),
      TextFormField(
        key: const ValueKey('project-name'),
        initialValue: name,
        autofocus: true,
        inputFormatters: [LengthLimitingTextInputFormatter(64)],
        textInputAction: TextInputAction.done,
        onChanged: (value) => name = value,
      ),
    ],
  );
}

/// Delete group: where its memory and vaults go, then the device's check.
class _DeleteSheet extends StatefulWidget {
  const _DeleteSheet({required this.project, required this.onSave});
  final AccountProject project;
  final Future<String?> Function(bool moveToGlobal) onSave;

  @override
  State<_DeleteSheet> createState() => _DeleteSheetState();
}

class _DeleteSheetState extends State<_DeleteSheet> with SheetSaving {
  bool move = true;

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: 'Delete ${widget.project.name}?',
    text: ProjectRules.deleteText,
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
              (true, ProjectRules.moveToGlobal),
              (false, ProjectRules.deleteToo),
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
