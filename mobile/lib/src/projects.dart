import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'account_project.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'note.dart';
import 'reveal.dart';
import 'theme.dart';
import 'workspace.dart' show HostListWatch, HostStatusDot;

const _muted = TextStyle(color: AppColors.muted, fontSize: 13, height: 1.5);
const _small = TextStyle(color: AppColors.muted, fontSize: 12);

/// What a save button calls the device's check.
String get _check =>
    defaultTargetPlatform == TargetPlatform.iOS ? 'Face ID' : 'fingerprint';

/// A host's row title: its short name, with its ID when another host has the
/// same one.
String _hostTitle(HostSummary host, List<HostSummary> all) =>
    all.where((other) => other.shortName == host.shortName).length > 1
    ? host.displayName
    : host.shortName;

/// Account › Projects: the project list, and one project's messaging, hosts
/// and repos. Every save is one signed device-list change.
class ProjectsPage extends StatefulWidget {
  const ProjectsPage({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.onBack,
  });
  final WorkspaceController controller;

  /// The manager's state the page opened on.
  final WorkspaceSnapshot reviewed;

  /// Back to Account.
  final VoidCallback onBack;

  @override
  State<ProjectsPage> createState() => _ProjectsPageState();
}

class _ProjectsPageState extends State<ProjectsPage> {
  final _title = GlobalKey();
  AccountProjects? _loaded;

  /// The project whose page shows; null for the list.
  String? _open;
  String? _problem;
  bool _busy = false;

  WorkspaceController get controller => widget.controller;

  /// Still the manager and account the page opened on.
  bool get _current {
    final state = controller.snapshot, reviewed = widget.reviewed;
    return mounted &&
        controller.foreground &&
        state != null &&
        state.enrolled &&
        state.managesDeviceList &&
        state.context == reviewed.context &&
        state.deviceId == reviewed.deviceId &&
        state.account?.id == reviewed.account?.id &&
        state.deviceListGenesis == reviewed.deviceListGenesis;
  }

  bool get _idle => _current && !_busy;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (!_current) return;
    final reviewed = widget.reviewed;
    try {
      final loaded = await controller.gateway.accountProjects(
        reviewed.context,
        reviewed.account!.id,
      );
      if (!_current) return;
      setState(() {
        _loaded = loaded;
        _problem = null;
      });
    } catch (error) {
      if (!_current) return;
      setState(
        () => _problem = error is GatewayFailure
            ? error.message
            : 'Projects didn’t load.',
      );
    }
  }

  /// One signed change, then the projects read again. Null once saved, else
  /// why not.
  Future<String?> _save(
    Future<void> Function(String context, String account) change,
  ) async {
    if (!_idle) return 'Go back and open Projects again.';
    final reviewed = widget.reviewed;
    setState(() => _busy = true);
    try {
      await change(reviewed.context, reviewed.account!.id);
    } catch (error) {
      return error is GatewayFailure
          ? error.message
          : 'The change wasn’t saved. Try again.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    await _load();
    return null;
  }

  Future<String?> _set(ProjectEdit edit) => _save(
    (context, account) => controller.gateway.setAccountProject(
      context,
      account,
      edit.project!,
      edit.text,
    ),
  );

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

  Future<void> _add(AccountProjects loaded, List<HostSummary> hosts) async {
    String? created;
    await _sheet(
      _AddProjectSheet(
        hosts: hosts,
        loaded: loaded,
        onSave: (edit) async {
          final failure = await _set(edit);
          if (failure == null) created = edit.project!.id;
          return failure;
        },
      ),
    );
    if (created != null && mounted) setState(() => _open = created);
  }

  Future<void> _turnOff(AccountProject project) async {
    final failure = await _set(ProjectRules.turnOff(project));
    if (!mounted) return;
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
            Text(project.name, style: _sheetTitle),
            const SizedBox(height: 14),
            OutlinedButton(
              key: const ValueKey('project-rename'),
              onPressed: () => Navigator.pop(sheet, 'rename'),
              child: const Text('Rename project'),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const ValueKey('project-delete'),
              style: OutlinedButton.styleFrom(
                foregroundColor: Theme.of(sheet).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(sheet, 'delete'),
              child: const Text('Delete project'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || !_idle) return;
    if (picked == 'rename') {
      await _sheet(
        _RenameSheet(project: project, existing: loaded.projects, onSave: _set),
        'Project renamed.',
      );
    } else if (picked == 'delete') {
      var deleted = false;
      await _sheet(
        _ConfirmSheet(
          title: 'Delete ${project.name}?',
          text: ProjectRules.deleteText,
          button: 'Delete with $_check',
          destructive: true,
          onSave: () async {
            final failure = await _save(
              (context, account) => controller.gateway.removeAccountProject(
                context,
                account,
                project.id,
                ProjectRules.deleteReason(project),
              ),
            );
            deleted = failure == null;
            return failure;
          },
        ),
        'Project deleted.',
      );
      if (deleted && mounted) setState(() => _open = null);
    }
  }

  @override
  Widget build(BuildContext context) => HostListWatch(
    controller: controller,
    child: ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final loaded = _loaded;
        final hosts = controller.snapshot?.hosts ?? const <HostSummary>[];
        final project = loaded?.projects
            .where((row) => row.id == _open)
            .firstOrNull;
        return RevealNewContent(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    key: const ValueKey('projects-back'),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsetsDirectional.only(end: 12),
                    ),
                    onPressed: project == null
                        ? widget.onBack
                        : () => setState(() => _open = null),
                    icon: const Icon(Icons.chevron_left),
                    label: Text(project == null ? 'Account' : 'Projects'),
                  ),
                ),
                Row(
                  key: _title,
                  children: [
                    Expanded(
                      child: Text(
                        project?.name ?? 'Projects',
                        style: const TextStyle(
                          fontFamily: 'PlexSerif',
                          fontSize: 30,
                        ),
                      ),
                    ),
                    if (project != null)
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
                  const Text('Go back and open Projects again.', style: _muted)
                else if (loaded == null) ...[
                  if (_problem case final problem?) ...[
                    Text(problem, style: _muted),
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton(
                        onPressed: _load,
                        child: const Text('Try again'),
                      ),
                    ),
                  ] else
                    const LinearProgressIndicator(),
                ] else if (project == null)
                  ..._list(loaded, hosts)
                else
                  ..._project(project, loaded, hosts),
              ],
            ),
          ),
        );
      },
    ),
  );

  List<Widget> _list(AccountProjects loaded, List<HostSummary> hosts) => [
    const Text(ProjectRules.lead, style: _muted),
    const SizedBox(height: 14),
    _Card(
      empty: ProjectRules.noProjects,
      rows: [
        for (final project in loaded.projects)
          _Row(
            key: ValueKey('project-${project.id}'),
            title: project.name,
            sub: project.summary,
            trailing: const Icon(Icons.chevron_right, size: 17),
            onTap: () => setState(() => _open = project.id),
          ),
      ],
    ),
    const SizedBox(height: 14),
    OutlinedButton(
      key: const ValueKey('add-project'),
      onPressed: _idle ? () => _add(loaded, hosts) : null,
      child: const Text('Add project'),
    ),
  ];

  List<Widget> _project(
    AccountProject project,
    AccountProjects loaded,
    List<HostSummary> hosts,
  ) {
    HostSummary? host(String id) =>
        hosts.where((row) => row.id == id).firstOrNull;
    final names = [for (final id in project.hosts) host(id)?.shortName ?? id];
    return [
      _Card(
        rows: [
          _Row(
            key: const ValueKey('project-messaging'),
            title: 'Messaging',
            sub: ProjectRules.messaging(project, names),
            wrap: true,
            trailing: project.messaging
                ? TextButton(
                    key: const ValueKey('messaging-off'),
                    onPressed: _idle ? () => _turnOff(project) : null,
                    child: const Text('Turn off'),
                  )
                : project.hosts.length < 2
                ? null
                : TextButton(
                    key: const ValueKey('messaging-on'),
                    onPressed: !_idle
                        ? null
                        : () => _sheet(
                            _ConfirmSheet(
                              title: 'Enable messaging?',
                              text: ProjectRules.enableText(names),
                              button: 'Enable with $_check',
                              onSave: () =>
                                  _set(ProjectRules.enable(project, names)),
                            ),
                            'Messaging is on.',
                          ),
                    child: const Text('Enable'),
                  ),
          ),
        ],
      ),
      _Section(
        'Atem hosts',
        button: const ValueKey('change-hosts'),
        onChange: !_idle
            ? null
            : () => _sheet(
                _HostsSheet(
                  project: project,
                  hosts: hosts,
                  keys: loaded.keys,
                  onSave: _set,
                ),
                'Hosts saved.',
              ),
      ),
      _Card(
        empty: 'No hosts yet.',
        rows: [
          for (final id in project.hosts)
            _Row(
              key: ValueKey('project-host-$id'),
              title: switch (host(id)) {
                final row? => _hostTitle(row, hosts),
                null => id,
              },
              sub: switch (host(id)?.pairedOn) {
                final device? => 'Paired on $device',
                null => '',
              },
              trailing: _Status(host(id)?.status),
            ),
        ],
      ),
      _Section(
        'Git repos',
        button: const ValueKey('change-repos'),
        onChange: !_idle
            ? null
            : () => _sheet(
                _ReposSheet(project: project, seen: loaded.repos, onSave: _set),
                'Repos saved.',
              ),
      ),
      _Card(
        empty: 'No repos yet.',
        rows: [
          for (final repo in project.repos)
            _Row(
              key: ValueKey('project-repo-$repo'),
              title: AccountProject.shortName(repo),
              sub: 'Hosts use their own checkout',
            ),
        ],
      ),
    ];
  }
}

/// A section's label and line, as [SectionLabel] draws them, with Change at
/// the end of the line.
class _Section extends StatelessWidget {
  const _Section(this.text, {required this.button, required this.onChange});
  final String text;
  final Key button;
  final VoidCallback? onChange;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 18, bottom: 6),
    child: Row(
      children: [
        Text(
          text.toUpperCase(),
          style: const TextStyle(
            fontFamily: 'PlexMono',
            fontSize: 10,
            letterSpacing: 1,
            color: AppColors.muted,
          ),
        ),
        const SizedBox(width: 12),
        const Expanded(child: Divider()),
        TextButton(
          key: button,
          style: TextButton.styleFrom(
            padding: const EdgeInsetsDirectional.only(start: 12),
            minimumSize: const Size(44, 44),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            alignment: AlignmentDirectional.centerEnd,
          ),
          onPressed: onChange,
          child: const Text('Change'),
        ),
      ],
    ),
  );
}

/// Rows in one card with a line between them, or [empty] when there are none.
class _Card extends StatelessWidget {
  const _Card({required this.rows, this.empty});
  final List<Widget> rows;
  final String? empty;

  @override
  Widget build(BuildContext context) => QuietCard(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(empty ?? '', style: _muted),
          ),
        for (final (index, row) in rows.indexed) ...[
          if (index > 0) const Divider(height: 1),
          row,
        ],
      ],
    ),
  );
}

class _Row extends StatelessWidget {
  const _Row({
    super.key,
    required this.title,
    required this.sub,
    this.trailing,
    this.onTap,
    this.wrap = false,
  });
  final String title, sub;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// [sub] is a sentence, which may take more than one line.
  final bool wrap;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 60),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  if (sub.isNotEmpty)
                    Text(
                      sub,
                      maxLines: wrap ? null : 1,
                      overflow: wrap ? null : TextOverflow.ellipsis,
                      style: _small,
                    ),
                ],
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 12), trailing!],
          ],
        ),
      ),
    ),
  );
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
      Text(status?.label ?? '', maxLines: 1, style: _small),
    ],
  );
}

const _sheetTitle = TextStyle(fontSize: 22, fontWeight: FontWeight.w500);

/// A sheet's layout: its title, what it says, its fields, why it didn't save,
/// then the saving button and Cancel.
class _SheetBody extends StatelessWidget {
  const _SheetBody({
    required this.title,
    this.text,
    this.children = const [],
    required this.problem,
    required this.button,
    required this.onSave,
    this.destructive = false,
  });
  final String title, button;
  final String? text, problem;
  final List<Widget> children;
  final bool destructive;

  /// Null while a save runs.
  final VoidCallback? onSave;

  @override
  Widget build(BuildContext context) => RevealNewContent(
    child: SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        22,
        6,
        22,
        26 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: _sheetTitle),
          if (text != null) ...[
            const SizedBox(height: 8),
            Text(text!, style: _muted),
          ],
          ...children,
          if (problem != null) ...[
            const SizedBox(height: 10),
            Text(
              problem!,
              key: const ValueKey('project-sheet-problem'),
              style: const TextStyle(color: AppColors.amber, fontSize: 13),
            ),
          ],
          const SizedBox(height: 14),
          FilledButton(
            key: const ValueKey('project-sheet-save'),
            style: destructive
                ? FilledButton.styleFrom(
                    backgroundColor: Theme.of(context).colorScheme.error,
                  )
                : null,
            onPressed: onSave,
            child: Text(button),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
        ],
      ),
    ),
  );
}

/// A sheet that saves: a refusal or a failure stays on it, and a save closes
/// it.
mixin _Saving<T extends StatefulWidget> on State<T> {
  String? problem;
  bool saving = false;

  Future<void> save(
    ProjectEdit edit,
    Future<String?> Function(ProjectEdit) onSave,
  ) => _run(() async => edit.project == null ? edit.text : await onSave(edit));

  Future<void> _run(Future<String?> Function() change) async {
    setState(() {
      saving = true;
      problem = null;
    });
    final failure = await change();
    if (!mounted) return;
    if (failure == null) {
      Navigator.pop(context, true);
    } else {
      setState(() {
        saving = false;
        problem = failure;
      });
    }
  }
}

Widget _label(String text) => Padding(
  padding: const EdgeInsets.only(top: 16),
  child: Text(text, style: const TextStyle(fontWeight: FontWeight.w600)),
);

class _Tick extends StatelessWidget {
  const _Tick({
    super.key,
    required this.title,
    required this.sub,
    required this.value,
    required this.onChanged,
  });
  final String title, sub;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => CheckboxListTile(
    contentPadding: EdgeInsets.zero,
    controlAffinity: ListTileControlAffinity.leading,
    dense: true,
    title: Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 14),
    ),
    subtitle: sub.isEmpty ? null : Text(sub, style: _small),
    value: value,
    onChanged: onChanged == null ? null : (on) => onChanged!(on == true),
  );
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
    _Tick(
      key: ValueKey('tick-host-${host.id}'),
      title: _hostTitle(host, hosts),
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

class _AddProjectSheet extends StatefulWidget {
  const _AddProjectSheet({
    required this.hosts,
    required this.loaded,
    required this.onSave,
  });
  final List<HostSummary> hosts;
  final AccountProjects loaded;
  final Future<String?> Function(ProjectEdit) onSave;

  @override
  State<_AddProjectSheet> createState() => _AddProjectSheetState();
}

class _AddProjectSheetState extends State<_AddProjectSheet> with _Saving {
  String name = '';
  final hosts = <String>[];
  final repos = <String>[];
  bool messaging = true;

  @override
  Widget build(BuildContext context) => _SheetBody(
    title: 'Add project',
    problem: problem,
    button: 'Create with $_check',
    onSave: saving
        ? null
        : () => save(
            ProjectRules.create(
              name: name,
              // Saved in the order the hosts are listed.
              hosts: [
                for (final host in widget.hosts)
                  if (hosts.contains(host.id)) host.id,
              ],
              repos: repos,
              messaging: messaging,
              existing: widget.loaded.projects,
            ),
            widget.onSave,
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
        _label('Hosts'),
        ..._hostTicks(
          widget.hosts,
          widget.loaded.keys,
          hosts,
          (host, on) =>
              setState(() => on ? hosts.add(host) : hosts.remove(host)),
        ),
      ],
      if (widget.loaded.repos.isNotEmpty) ...[
        _label('Git repos'),
        for (final repo in widget.loaded.repos)
          _Tick(
            key: ValueKey('tick-repo-$repo'),
            title: AccountProject.shortName(repo),
            sub: 'Seen on your hosts',
            value: repos.contains(repo),
            onChanged: (on) =>
                setState(() => on ? repos.add(repo) : repos.remove(repo)),
          ),
      ],
      const SizedBox(height: 8),
      _Tick(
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
    required this.onSave,
  });
  final AccountProject project;
  final List<HostSummary> hosts;
  final Set<String> keys;
  final Future<String?> Function(ProjectEdit) onSave;

  @override
  State<_HostsSheet> createState() => _HostsSheetState();
}

class _HostsSheetState extends State<_HostsSheet> with _Saving {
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
    return _SheetBody(
      title: 'Hosts in ${widget.project.name}',
      text: ProjectRules.hostsText,
      problem: problem,
      button: 'Save with $_check',
      onSave: saving
          ? null
          : () =>
                save(ProjectRules.hosts(widget.project, ticked), widget.onSave),
      children: [
        const SizedBox(height: 6),
        ..._hostTicks(widget.hosts, widget.keys, ticked, tick),
        for (final id in unlisted)
          _Tick(
            key: ValueKey('tick-host-$id'),
            title: id,
            sub: '',
            value: ticked.contains(id),
            onChanged: (on) => tick(id, on),
          ),
      ],
    );
  }
}

class _ReposSheet extends StatefulWidget {
  const _ReposSheet({
    required this.project,
    required this.seen,
    required this.onSave,
  });
  final AccountProject project;

  /// Repos the hosts report.
  final List<String> seen;
  final Future<String?> Function(ProjectEdit) onSave;

  @override
  State<_ReposSheet> createState() => _ReposSheetState();
}

class _ReposSheetState extends State<_ReposSheet> with _Saving {
  late final ticked = [...widget.project.repos];
  String added = '';

  @override
  Widget build(BuildContext context) {
    final repos = {...widget.seen, ...widget.project.repos}.toList()..sort();
    return _SheetBody(
      title: 'Repos in ${widget.project.name}',
      text: ProjectRules.reposText,
      problem: problem,
      button: 'Save with $_check',
      onSave: saving
          ? null
          : () => save(
              ProjectRules.repos(widget.project, ticked, added),
              widget.onSave,
            ),
      children: [
        const SizedBox(height: 6),
        for (final repo in repos)
          _Tick(
            key: ValueKey('tick-repo-$repo'),
            title: AccountProject.shortName(repo),
            sub: widget.seen.contains(repo) ? 'Seen on your hosts' : '',
            value: ticked.contains(repo),
            onChanged: (on) =>
                setState(() => on ? ticked.add(repo) : ticked.remove(repo)),
          ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('project-repo'),
          autocorrect: false,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(hintText: 'github.com/owner/repo'),
          onChanged: (value) => added = value,
        ),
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

class _RenameSheetState extends State<_RenameSheet> with _Saving {
  late String name = widget.project.name;

  @override
  Widget build(BuildContext context) => _SheetBody(
    title: 'Rename project',
    text: ProjectRules.renameText,
    problem: problem,
    button: 'Save with $_check',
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

/// A sheet with nothing to fill in: what the change does, and its button.
class _ConfirmSheet extends StatefulWidget {
  const _ConfirmSheet({
    required this.title,
    required this.text,
    required this.button,
    required this.onSave,
    this.destructive = false,
  });
  final String title, text, button;
  final bool destructive;
  final Future<String?> Function() onSave;

  @override
  State<_ConfirmSheet> createState() => _ConfirmSheetState();
}

class _ConfirmSheetState extends State<_ConfirmSheet> with _Saving {
  @override
  Widget build(BuildContext context) => _SheetBody(
    title: widget.title,
    text: widget.text,
    problem: problem,
    button: widget.button,
    destructive: widget.destructive,
    onSave: saving ? null : () => _run(widget.onSave),
  );
}
