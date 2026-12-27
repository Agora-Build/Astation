import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'account_connection.dart';
import 'account_project.dart';
import 'account_widgets.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'note.dart';
import 'reveal.dart';
import 'scoped_item.dart';
import 'session_access.dart';
import 'session_accesses.dart';
import 'start_over.dart';
import 'theme.dart';

/// Opens a connection's item, from its row in Credentials.
typedef OpenConnection = void Function(String connection, String item);

/// Account › Credentials: every credential on the account, by scope.
class CredentialsPage extends StatefulWidget {
  const CredentialsPage({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.onBack,
    this.onConnection,
    this.sessions,
  });
  final WorkspaceController controller;

  /// The manager's state the page opened on.
  final WorkspaceSnapshot reviewed;

  /// Back to Account.
  final VoidCallback onBack;
  final OpenConnection? onConnection;

  /// What agents have for one session. Only this page shows it.
  final SessionAccesses? sessions;

  @override
  State<CredentialsPage> createState() => _CredentialsPageState();
}

class _CredentialsPageState extends State<CredentialsPage> {
  final _title = GlobalKey();
  AccountProjects? _loaded;
  String? _problem;

  WorkspaceController get controller => widget.controller;

  bool get _current => mounted && managesAccount(controller, widget.reviewed);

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
            : 'Credentials didn’t load.',
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final loaded = _loaded;
      final paired = controller.snapshot?.hosts ?? const <HostSummary>[];
      final hosts = {
        for (final host in paired) host.id: hostTitle(host, paired),
      };
      return RevealNewContent(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  key: const ValueKey('credentials-back'),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsetsDirectional.only(end: 12),
                  ),
                  onPressed: widget.onBack,
                  icon: const Icon(Icons.chevron_left),
                  label: const Text('Account'),
                ),
              ),
              Text(
                'Credentials',
                key: _title,
                style: const TextStyle(fontFamily: 'PlexSerif', fontSize: 30),
              ),
              const SizedBox(height: 8),
              if (!_current)
                const Text(
                  'Go back and open Credentials again.',
                  style: mutedText,
                )
              else if (loaded == null) ...[
                if (_problem case final problem?) ...[
                  Text(problem, style: mutedText),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton(
                      onPressed: _load,
                      child: const Text('Try again'),
                    ),
                  ),
                ] else
                  const LinearProgressIndicator(),
              ] else ...[
                const Text(ScopedList.allCredentials, style: mutedText),
                if (widget.sessions case final sessions?)
                  _SessionRows(sessions: sessions, hosts: hosts, title: _title),
                ScopedItems(
                  controller: controller,
                  reviewed: widget.reviewed,
                  kind: ScopedKind.credential,
                  loaded: loaded,
                  hosts: hosts,
                  title: _title,
                  onConnection: widget.onConnection,
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}

/// "For one session": what each running agent has until it stops, with
/// Remove. Nothing while no agent has anything for its session.
class _SessionRows extends StatefulWidget {
  const _SessionRows({
    required this.sessions,
    required this.hosts,
    required this.title,
  });
  final SessionAccesses sessions;

  /// Every paired host's name by its ID.
  final Map<String, String> hosts;

  /// The page's title, which notes show under.
  final GlobalKey title;

  @override
  State<_SessionRows> createState() => _SessionRowsState();
}

class _SessionRowsState extends State<_SessionRows> {
  bool _busy = false;

  /// Nothing to confirm, and no check on the device.
  Future<void> _remove(SessionAccess access) async {
    setState(() => _busy = true);
    String? failure;
    try {
      await widget.sessions.remove(access);
    } catch (error) {
      failure = error is GatewayFailure ? error.message : SessionAccess.unsaved;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    showNote(
      context,
      failure ?? access.removed(widget.hosts),
      problem: failure != null,
      below: widget.title,
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.sessions,
    builder: (context, _) {
      final list = widget.sessions.list;
      if (list.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Heading(title: SessionAccess.title, sub: SessionAccess.note),
          AccountCard(
            rows: [
              for (final access in list)
                AccountRow(
                  key: ValueKey('session-${access.id}'),
                  title: access.name,
                  sub: access.who(widget.hosts),
                  wrap: true,
                  trailing: TextButton(
                    key: ValueKey('remove-session-${access.id}'),
                    onPressed: _busy ? null : () => _remove(access),
                    child: const Text('Remove'),
                  ),
                ),
            ],
          ),
        ],
      );
    },
  );
}

/// The one list of credentials, facts or vaults by scope: what a project's
/// agents can use, or with no project everything on the account. A
/// credential's change is one checked save; a fact's or a vault's is saved at
/// once.
class ScopedItems extends StatefulWidget {
  const ScopedItems({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.kind,
    this.project,
    required this.loaded,
    required this.hosts,
    required this.title,
    this.onConnection,
  });
  final WorkspaceController controller;

  /// The manager's state the page opened on.
  final WorkspaceSnapshot reviewed;
  final ScopedKind kind;
  final AccountProject? project;

  /// The account's projects, and the repos the hosts report.
  final AccountProjects loaded;

  /// Every paired host's name by its ID.
  final Map<String, String> hosts;

  /// The page's title, which notes show under.
  final GlobalKey title;
  final OpenConnection? onConnection;

  @override
  State<ScopedItems> createState() => _ScopedItemsState();
}

class _ScopedItemsState extends State<ScopedItems> {
  /// Every item of the kind on the account. Null until read.
  List<ScopedItem>? _items;
  List<AccountConnection> _connections = const [];

  /// A change to the hosts or projects hasn't fully reached the credentials.
  /// Only the account's own list says so.
  bool _unfinished = false;

  /// Why the newest read failed. It shows over the rows of the read before,
  /// and nothing is changed until a read succeeds.
  String? _problem;

  /// It failed because no device can open the credentials any more.
  bool _lost = false;
  bool _busy = false;

  /// The reads begun, so an older one's answer never replaces a newer one's.
  int _reads = 0;

  ScopedKind get kind => widget.kind;
  List<AccountProject> get projects => widget.loaded.projects;

  bool get _current =>
      mounted && managesAccount(widget.controller, widget.reviewed);

  bool get _idle => _current && !_busy && _problem == null;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (!_current) return;
    final gateway = widget.controller.gateway;
    final context = widget.reviewed.context;
    final account = widget.reviewed.account!.id;
    final read = ++_reads;
    try {
      final answer = await gateway.scopedItems(context, account, kind);
      var connections = const <AccountConnection>[];
      if (kind == ScopedKind.credential) {
        try {
          connections = (await gateway.accountConnections(
            context,
            account,
          )).connections;
        } on GatewayFailure {
          // The named values show without what the connections bring.
        }
      }
      if (!_current || read != _reads) return;
      setState(() {
        _items = answer.items;
        _unfinished = answer.unfinished && widget.project == null;
        _connections = connections;
        _problem = null;
      });
      if (kind == ScopedKind.credential && widget.controller.addingCredential) {
        widget.controller.addingCredential = false;
        unawaited(_add());
      }
    } catch (error) {
      if (!_current || read != _reads) return;
      final failure = error is GatewayFailure ? error : null;
      setState(() {
        _lost = failure?.code == GatewayFailure.credentialsLost;
        _problem = failure?.message ?? 'The list didn’t load.';
      });
    }
  }

  /// One change, then the list read again. Null once saved, else why not.
  Future<String?> _save(ScopedChange change, String? reason) async {
    if (!_idle) return 'Go back and open this page again.';
    setState(() => _busy = true);
    try {
      await widget.controller.gateway.saveScopedItem(
        widget.reviewed.context,
        widget.reviewed.account!.id,
        change,
        reason,
      );
      await _load();
      return null;
    } catch (error) {
      return error is GatewayFailure
          ? error.message
          : 'The change wasn’t saved. Try again.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// A change with no sheet of its own: [saved], or why it wasn't, shows
  /// under the title.
  Future<void> _change(
    ScopedChange change,
    String? reason,
    String saved,
  ) async {
    final failure = await _save(change, reason);
    if (!mounted) return;
    showNote(
      context,
      failure ?? saved,
      problem: failure != null,
      below: widget.title,
    );
  }

  /// Update: the line goes with the read that follows.
  Future<void> _finish() async {
    setState(() => _busy = true);
    String? failure;
    try {
      await widget.controller.gateway.finishCredentials(
        widget.reviewed.context,
        widget.reviewed.account!.id,
      );
      await _load();
    } catch (error) {
      failure = error is GatewayFailure
          ? error.message
          : 'The change wasn’t saved. Try again.';
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (failure != null) {
      showNote(context, failure, problem: true, below: widget.title);
    }
  }

  Future<void> _add() => _pick(
    ScopePick.add(
      kind,
      project: widget.project,
      projects: projects,
      hosts: widget.hosts,
      repos: widget.loaded.repos,
    ),
  );

  /// Add, Change scope or Copy to.
  Future<void> _pick(ScopePick pick) async {
    String? saved;
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ScopeSheet(
        pick: pick,
        items: _items!,
        connections: _connections,
        onSave: (change, reason) async {
          final failure = await _save(change, reason);
          if (failure == null) {
            saved = pick.saved(change.to ?? change.item.scope);
          }
          return failure;
        },
      ),
    );
    if (saved != null && mounted) {
      showNote(context, saved!, below: widget.title);
    }
  }

  Future<void> _changeValue(ScopedItem item) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ValueSheet(item: item, onSave: _save),
    );
    if (saved == true && mounted) {
      showNote(context, ValueChange.saved, below: widget.title);
    }
  }

  /// An item's own sheet: where it is, and what can be done with it.
  Future<void> _open(ScopedItem item) async {
    final service = item.service;
    final picked = await showModalBottomSheet<ScopedOp>(
      context: context,
      useSafeArea: true,
      builder: (sheet) {
        Widget button(ScopedOp op, String text, {bool destructive = false}) =>
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: OutlinedButton(
                key: ValueKey('item-${op.name}'),
                style: destructive
                    ? OutlinedButton.styleFrom(
                        foregroundColor: Theme.of(sheet).colorScheme.error,
                      )
                    : null,
                onPressed: () => Navigator.pop(sheet, op),
                child: Text(text),
              ),
            );
        return Padding(
          padding: const EdgeInsets.fromLTRB(22, 6, 22, 26),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(item.name, style: sheetTitleText),
              const SizedBox(height: 8),
              Text(
                ScopedList.about(item, projects, widget.hosts),
                key: const ValueKey('item-about'),
                style: mutedText,
              ),
              const SizedBox(height: 6),
              if (service != null && !item.isDefault)
                button(ScopedOp.makeDefault, 'Make default for $service'),
              if (item.kind == ScopedKind.credential)
                button(ScopedOp.changeValue, ValueChange.title),
              button(ScopedOp.move, 'Change scope'),
              button(ScopedOp.copy, 'Copy to'),
              button(ScopedOp.delete, 'Delete', destructive: true),
            ],
          ),
        );
      },
    );
    if (!mounted || !_idle) return;
    final repos = widget.loaded.repos;
    switch (picked) {
      case ScopedOp.makeDefault:
        await _change(
          ScopedChange.makeDefault(item),
          ScopedList.defaultReason(item),
          ScopedList.defaultSaved(item),
        );
      case ScopedOp.changeValue:
        await _changeValue(item);
      case ScopedOp.move:
        await _pick(
          ScopePick.move(
            item,
            projects: projects,
            hosts: widget.hosts,
            repos: repos,
          ),
        );
      case ScopedOp.copy:
        await _pick(
          ScopePick.copy(
            item,
            projects: projects,
            hosts: widget.hosts,
            repos: repos,
          ),
        );
      case ScopedOp.delete:
        await _change(
          ScopedChange.delete(item),
          ScopedList.deleteReason(item),
          ScopedList.deleted,
        );
      case ScopedOp.add || null:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final problem = [
      if (_problem != null && _lost)
        // It deletes the credentials of every scope, so a project's tab only
        // says why there are none.
        widget.project == null
            ? StartOver(
                controller: widget.controller,
                reviewed: widget.reviewed,
                title: widget.title,
                onDone: _load,
              )
            : const Text(StartOver.inProject, style: mutedText)
      else if (_problem case final problem?) ...[
        Text(problem, style: mutedText),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton(onPressed: _load, child: const Text('Try again')),
        ),
      ],
    ];
    if (items == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ...problem,
          if (_problem == null) const LinearProgressIndicator(),
        ],
      );
    }
    final hosts = widget.hosts, project = widget.project;
    final connected = ScopedList.connected(
      _connections,
      project: project,
      projects: projects,
      hosts: hosts,
    );
    final groups = ScopedList.groups(
      kind,
      items,
      project: project,
      projects: projects,
      hosts: hosts,
    );
    final open = widget.onConnection;
    const chevron = Icon(Icons.chevron_right, size: 17);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ...problem,
        if (_unfinished) ...[
          const SizedBox(height: 14),
          const Text(ScopedList.unfinished, style: mutedText),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('finish-credentials'),
              onPressed: _idle ? _finish : null,
              child: const Text('Update'),
            ),
          ),
        ],
        if (connected.isNotEmpty) ...[
          const _Heading(
            title: ScopedList.fromConnections,
            sub: ScopedList.connectionsNote,
          ),
          AccountCard(
            rows: [
              for (final row in connected)
                AccountRow(
                  key: ValueKey('connected-${row.connection}-${row.item}'),
                  title: row.title,
                  pills: [
                    for (final pill in row.pills)
                      AccountPill(pill, plain: pill != 'Default'),
                  ],
                  sub: row.detail,
                  wrap: true,
                  trailing: open == null ? null : chevron,
                  onTap: open == null
                      ? null
                      : () => open(row.connection, row.item),
                ),
            ],
          ),
          const _Heading(title: ScopedList.named),
        ] else
          const SizedBox(height: 14),
        OutlinedButton(
          key: const ValueKey('add-scoped'),
          onPressed: !_idle ? null : _add,
          child: Text(kind.addButton),
        ),
        if (groups.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 14),
            child: Text(ScopedList.nothing, style: mutedText),
          ),
        for (final group in groups) ...[
          _Heading(
            key: ValueKey('scope-${group.place.scope}-${group.place.id ?? ''}'),
            pill: ScopedList.label(group.place),
            title: group.title,
            sub: group.who,
          ),
          AccountCard(
            rows: [
              for (final row in group.rows)
                Opacity(
                  opacity: row.unused ? .55 : 1,
                  child: AccountRow(
                    key: ValueKey('scoped-${row.item.id}'),
                    title: row.item.name,
                    // A fact's sentence wraps. A credential's name is one word.
                    wrapTitle: kind != ScopedKind.credential,
                    pills: [
                      if (row.item.service case final service?)
                        AccountPill(
                          row.item.isDefault ? 'Default $service' : service,
                          plain: !row.item.isDefault,
                        ),
                    ],
                    sub: row.detail,
                    wrap: true,
                    trailing: chevron,
                    onTap: _idle ? () => _open(row.item) : null,
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

/// A group's heading: its scope, its name, and who gets what it holds.
class _Heading extends StatelessWidget {
  const _Heading({super.key, this.pill, required this.title, this.sub});
  final String? pill, sub;
  final String title;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(2, 18, 2, 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (pill != null) ...[AccountPill(pill!), const SizedBox(width: 6)],
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        if (sub != null) ...[
          const SizedBox(height: 2),
          Text(sub!, style: smallText),
        ],
      ],
    ),
  );
}

/// Add, Change scope and Copy to: a new item's fields, and one scope to pick.
class _ScopeSheet extends StatefulWidget {
  const _ScopeSheet({
    required this.pick,
    required this.items,
    required this.connections,
    required this.onSave,
  });
  final ScopePick pick;

  /// The account's items of the same kind.
  final List<ScopedItem> items;
  final List<AccountConnection> connections;
  final Future<String?> Function(ScopedChange change, String? reason) onSave;

  @override
  State<_ScopeSheet> createState() => _ScopeSheetState();
}

class _ScopeSheetState extends State<_ScopeSheet> with SheetSaving {
  String name = '', value = '', description = '', service = '';

  /// The row picked.
  late String? scope = widget.pick.initial;

  /// Each row's choice.
  late final chosen = {
    for (final row in widget.pick.rows) row.scope: ?row.initial,
  };

  void _save() {
    final edit = widget.pick.edit(
      name: name,
      value: value,
      description: description,
      service: service,
      to: chosen[scope],
      among: widget.items,
      connections: widget.connections,
    );
    final change = edit.change;
    if (change == null && edit.refusal == null) {
      // Its own scope again, so there is nothing to confirm.
      Navigator.pop(context, false);
      return;
    }
    run(
      () async => change == null
          ? edit.refusal
          : await widget.onSave(change, edit.reason),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pick = widget.pick;
    return AccountSheet(
      title: pick.title,
      text: pick.text,
      problem: problem,
      button: pick.checked ? '${pick.button} with $deviceCheck' : pick.button,
      onSave: saving ? null : _save,
      children: [
        if (pick.mode == ScopeMode.add) ..._fields(pick.kind),
        const SizedBox(height: 6),
        RadioGroup<String>(
          groupValue: scope,
          onChanged: (picked) => setState(() => scope = picked),
          child: Column(children: [for (final row in pick.rows) _row(row)]),
        ),
      ],
    );
  }

  List<Widget> _fields(ScopedKind kind) {
    Widget field(
      String key,
      String hint,
      ValueChanged<String> onChanged, {
      bool sentence = false,
      int? limit,
    }) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: TextField(
        key: ValueKey(key),
        autofocus: key == 'scoped-name',
        autocorrect: sentence,
        enableSuggestions: sentence,
        inputFormatters: [
          if (limit != null) LengthLimitingTextInputFormatter(limit),
        ],
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(hintText: hint),
        onChanged: onChanged,
      ),
    );
    final credential = kind == ScopedKind.credential;
    return [
      const SizedBox(height: 4),
      field(
        'scoped-name',
        kind.hint,
        (text) => name = text,
        sentence: !credential,
      ),
      if (credential) ...[
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: _ValueField(onChanged: (text) => value = text),
        ),
        field(
          'scoped-description',
          'Description, for agents',
          (text) => description = text,
          sentence: true,
          limit: ConnectionDescription.limit,
        ),
        field(
          'scoped-service',
          'Service, e.g. Fish Audio (optional)',
          (text) => service = text,
        ),
      ],
    ];
  }

  Widget _row(ScopeRow row) {
    final place = chosen[row.scope];
    final who = [
      for (final choice in row.choices)
        if (choice.place == place) choice.who,
    ].firstOrNull;
    return RadioListTile<String>(
      key: ValueKey('scope-${row.scope}'),
      contentPadding: EdgeInsets.zero,
      dense: true,
      controlAffinity: ListTileControlAffinity.leading,
      value: row.scope,
      enabled: row.choices.isNotEmpty,
      title: Text(row.title, style: const TextStyle(fontSize: 14)),
      subtitle: Text(who ?? row.empty, style: smallText),
      // Global has nothing to choose.
      secondary: place == null || place == ConnectionPlace.global
          ? null
          : Container(
              width: 150,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                border: Border.all(color: AppColors.line),
                borderRadius: BorderRadius.circular(12),
              ),
              child: DropdownButton<ConnectionPlace>(
                key: ValueKey('scope-menu-${row.scope}'),
                value: place,
                isDense: true,
                isExpanded: true,
                underline: const SizedBox.shrink(),
                style: const TextStyle(
                  fontFamily: 'PlexSans',
                  fontSize: 14,
                  color: AppColors.ink,
                ),
                items: [
                  for (final choice in row.choices)
                    DropdownMenuItem(
                      value: choice.place,
                      child: Text(
                        choice.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                // Choosing from a row's menu picks the row.
                onChanged: (picked) => setState(() {
                  chosen[row.scope] = picked!;
                  scope = row.scope;
                }),
              ),
            ),
    );
  }
}

/// Change value: the credential's name, and its new value.
class _ValueSheet extends StatefulWidget {
  const _ValueSheet({required this.item, required this.onSave});
  final ScopedItem item;
  final Future<String?> Function(ScopedChange change, String? reason) onSave;

  @override
  State<_ValueSheet> createState() => _ValueSheetState();
}

class _ValueSheetState extends State<_ValueSheet> with SheetSaving {
  String value = '';

  void _save() {
    final edit = ValueChange.edit(widget.item, value);
    final change = edit.change;
    run(
      () async => change == null
          ? edit.refusal
          : await widget.onSave(change, edit.reason),
    );
  }

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: ValueChange.title,
    text: ValueChange.text(widget.item),
    problem: problem,
    button: 'Save with $deviceCheck',
    onSave: saving ? null : _save,
    children: [
      const SizedBox(height: 14),
      _ValueField(
        hint: ValueChange.hint,
        autofocus: true,
        onChanged: (text) => value = text,
      ),
    ],
  );
}

/// A credential's value. It is drawn as dots until it has a line break, and
/// in full from then on, with a sentence that says so. An obscured field
/// takes one line and drops the line breaks of what is pasted into it, so
/// this one draws the dots itself.
class _ValueField extends StatefulWidget {
  const _ValueField({
    this.hint = 'Value',
    this.autofocus = false,
    required this.onChanged,
  });
  final String hint;
  final bool autofocus;
  final ValueChanged<String> onChanged;

  @override
  State<_ValueField> createState() => _ValueFieldState();
}

class _ValueFieldState extends State<_ValueField> {
  final _value = _SecretController();

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lines = _value.hasLines;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('scoped-value'),
          controller: _value,
          autofocus: widget.autofocus,
          minLines: 1,
          maxLines: 6,
          keyboardType: lines
              ? TextInputType.multiline
              : TextInputType.visiblePassword,
          textInputAction: lines
              ? TextInputAction.newline
              : TextInputAction.done,
          // As an obscured field has them: a secret is never completed,
          // corrected or learnt.
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          decoration: InputDecoration(hintText: widget.hint),
          onChanged: (text) {
            widget.onChanged(text);
            if (_value.hasLines != lines) setState(() {});
          },
        ),
        if (lines)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              ScopePick.valueShown,
              key: ValueKey('scoped-value-shown'),
              style: smallText,
            ),
          ),
      ],
    );
  }
}

class _SecretController extends TextEditingController {
  bool get hasLines => text.contains(RegExp('[\n\r]'));

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) => hasLines
      ? super.buildTextSpan(
          context: context,
          style: style,
          withComposing: withComposing,
        )
      : TextSpan(style: style, text: '•' * text.length);
}
