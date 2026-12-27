import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'account_connection.dart';
import 'account_project.dart';
import 'account_widgets.dart';
import 'controller.dart';
import 'gateway.dart';
import 'integrations.dart' show continueToPortal, portalConsent;
import 'models.dart';
import 'note.dart';
import 'reveal.dart';
import 'start_over.dart';
import 'theme.dart';

typedef _Loaded = ({
  List<AccountConnection> connections,
  List<AccountProject> projects,
  String revision,
});

/// Account › Connections: each connection with what Atem sees of it, and one
/// item's description, default and access. Every save is one write of the
/// whole list.
class ConnectionsPage extends StatefulWidget {
  const ConnectionsPage({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.onBack,
    this.open,
  });
  final WorkspaceController controller;

  /// The manager's state the page opened on.
  final WorkspaceSnapshot reviewed;

  /// The item whose page shows first; null for the list.
  final ({String connection, String item})? open;

  /// Back to Account.
  final VoidCallback onBack;

  @override
  State<ConnectionsPage> createState() => _ConnectionsPageState();
}

class _ConnectionsPageState extends State<ConnectionsPage> {
  final _title = GlobalKey();
  _Loaded? _loaded;

  /// The item whose page shows; null for the list.
  late var _open = widget.open;

  /// Why the newest read failed. It shows over the rows of the read before,
  /// and nothing is changed until a read succeeds.
  String? _problem;

  /// The newest read failed because this phone hasn't been allowed to use
  /// Agora.Build's Portal: the page offers to continue there.
  bool _needsConsent = false;

  /// It failed because no device can open the credentials any more.
  bool _lost = false;
  bool _busy = false;

  /// The reads begun, so an older one's answer never replaces a newer one's.
  int _reads = 0;

  /// A save went through since the last sheet opened.
  bool _saved = false;

  /// The app has been away since the page last read.
  bool _left = false;

  WorkspaceController get controller => widget.controller;

  /// Still the manager and account the page opened on.
  bool get _current => mounted && managesAccount(controller, widget.reviewed);

  bool get _idle =>
      _current &&
      !_busy &&
      _problem == null &&
      _loaded?.connections.any((row) => row.needsSignIn) != true;

  /// Every paired host's name by its ID.
  Map<String, String> get _hosts {
    final paired = controller.snapshot?.hosts ?? const <HostSummary>[];
    return {for (final host in paired) host.id: hostTitle(host, paired)};
  }

  @override
  void initState() {
    super.initState();
    controller.addListener(_follow);
    unawaited(_load());
  }

  @override
  void dispose() {
    controller.removeListener(_follow);
    super.dispose();
  }

  /// You sign in to a service in the browser, so the page reads again when
  /// the app is back.
  void _follow() {
    if (!controller.foreground) {
      _left = true;
    } else if (_left && _current) {
      _left = false;
      unawaited(_load());
    }
  }

  /// Reads the list. [authorize] first asks the owner on Agora.Build to let
  /// this phone use the Portal.
  Future<void> _load({bool authorize = false}) async {
    if (!_current) return;
    final reviewed = widget.reviewed, account = reviewed.account!.id;
    final read = ++_reads;
    if (authorize) setState(() => _busy = true);
    try {
      if (authorize) {
        await controller.gateway.authorizeIntegrations(
          reviewed.context,
          account,
          reviewed.deviceListGenesis!,
        );
      }
      final answer = await controller.gateway.accountConnections(
        reviewed.context,
        account,
      );
      final projects = await controller.gateway.accountProjects(
        reviewed.context,
        account,
      );
      if (!_current || read != _reads) return;
      setState(() {
        _loaded = (
          connections: answer.connections,
          projects: projects.projects,
          revision: answer.revision,
        );
        _problem = null;
        _needsConsent = false;
      });
    } catch (error) {
      if (!_current || read != _reads) return;
      final failure = error is GatewayFailure ? error : null;
      setState(() {
        _needsConsent = failure?.code == GatewayFailure.needsConsent;
        _lost = failure?.code == GatewayFailure.credentialsLost;
        _problem = _needsConsent
            ? portalConsent
            : failure?.message ?? 'Connections didn’t load.';
      });
    } finally {
      if (authorize && mounted) setState(() => _busy = false);
    }
  }

  /// One save of the whole list as last read, with [change] made to it, then
  /// the list read again. Null once saved, else why not.
  Future<String?> _saveAll(
    String reason,
    List<AccountConnection> Function(List<AccountConnection>) change,
  ) async {
    if (!_idle) return 'Go back and open Connections again.';
    final reviewed = widget.reviewed, loaded = _loaded!;
    final next = change(loaded.connections);
    // Nothing changed, so there is nothing to confirm.
    if (listEquals(next, loaded.connections)) return null;
    setState(() => _busy = true);
    try {
      await controller.gateway.saveAccountConnections(
        reviewed.context,
        reviewed.account!.id,
        next,
        ConnectionNames(next),
        reason,
        loaded.revision,
      );
      _saved = true;
      await _load();
      return null;
    } catch (error) {
      if (error is GatewayFailure && error.code == GatewayFailure.stale) {
        await _load();
        if (mounted) {
          showNote(context, changedElsewhere, problem: true, below: _title);
        }
        return changedElsewhere;
      }
      return error is GatewayFailure
          ? error.message
          : 'The change wasn’t saved. Try again.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// [_saveAll] with [change] made to [connection], or to each one.
  Future<String?> _save(
    String reason,
    AccountConnection Function(AccountConnection) change, {
    AccountConnection? connection,
  }) => _saveAll(
    reason,
    (all) => [
      for (final row in all)
        connection == null || row.id == connection.id ? change(row) : row,
    ],
  );

  /// Shows [sheet], and then [saved] under the title when it saved a change.
  Future<void> _sheet(Widget sheet, String saved) async {
    _saved = false;
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => sheet,
    );
    if (_saved && mounted) showNote(context, saved, below: _title);
  }

  /// Agora.Build, where you sign in to a service and out of it.
  void _openPortal() => unawaited(
    controller.openExternal(
      Uri.parse('${widget.reviewed.environment.portal}/account/'),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final loaded = _loaded, hosts = _hosts;
      final connection = loaded?.connections
          .where((row) => row.id == _open?.connection)
          .firstOrNull;
      final item = connection?.shown
          .where((row) => row.id == _open?.item)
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
                  key: const ValueKey('connections-back'),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsetsDirectional.only(end: 12),
                  ),
                  onPressed: item == null
                      ? widget.onBack
                      : () => setState(() => _open = null),
                  icon: const Icon(Icons.chevron_left),
                  label: Text(item == null ? 'Account' : 'Connections'),
                ),
              ),
              Text(
                item == null ? 'Connections' : connection!.fullName(item),
                key: _title,
                style: const TextStyle(fontFamily: 'PlexSerif', fontSize: 30),
              ),
              const SizedBox(height: 8),
              if (!_current)
                const Text(
                  'Go back and open Connections again.',
                  style: mutedText,
                )
              else ...[
                if (_problem != null && _lost)
                  StartOver(
                    controller: controller,
                    reviewed: widget.reviewed,
                    title: _title,
                    onDone: _load,
                  )
                else if (_problem case final problem?) ...[
                  Text(problem, style: mutedText),
                  if (_needsConsent) ...[
                    const SizedBox(height: 16),
                    FilledButton(
                      key: const ValueKey('continue-to-portal'),
                      onPressed: _busy ? null : () => _load(authorize: true),
                      child: const Text(continueToPortal),
                    ),
                  ] else
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton(
                        onPressed: _load,
                        child: const Text('Try again'),
                      ),
                    ),
                ],
                if (loaded == null) ...[
                  if (_problem == null) const LinearProgressIndicator(),
                ] else if (item == null)
                  ..._list(loaded, hosts)
                else
                  ..._item(connection!, item, loaded, hosts),
              ],
            ],
          ),
        ),
      );
    },
  );

  List<Widget> _list(_Loaded loaded, Map<String, String> hosts) => [
    const Text(ConnectionRules.lead, style: mutedText),
    if (loaded.connections.isEmpty) ...[
      const SizedBox(height: 14),
      const Text(ConnectionRules.empty, style: mutedText),
    ],
    for (final connection in loaded.connections) ...[
      SectionLabel(
        connection.service,
        trailing: connection.needsSignIn
            ? const Text(
                ConnectionRules.needsSignIn,
                style: TextStyle(color: AppColors.amber, fontSize: 12),
              )
            : null,
      ),
      if (connection.needsSignIn) ...[
        Text(ConnectionRules.signedOut(connection.source), style: mutedText),
        const SizedBox(height: 10),
        FilledButton(
          key: ValueKey('sign-in-${connection.id}'),
          onPressed: _openPortal,
          child: Text('Sign in to ${connection.source}'),
        ),
        const SizedBox(height: 14),
      ],
      if (connection.shown.isNotEmpty)
        AccountCard(
          rows: [
            for (final item in connection.shown)
              AccountRow(
                key: ValueKey('connection-${connection.id}-${item.id}'),
                title: item.name,
                pills: [
                  for (final pill in ConnectionRules.pills(
                    item,
                    loaded.projects,
                    hosts,
                  ))
                    AccountPill(pill, plain: pill != 'Default'),
                ],
                sub: ConnectionRules.summary(item, loaded.projects, hosts),
                wrap: true,
                trailing: const Icon(Icons.chevron_right, size: 17),
                onTap: () => setState(
                  () => _open = (connection: connection.id, item: item.id),
                ),
              ),
          ],
        ),
      if (connection.hiddenLine case final hidden?)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            hidden,
            key: ValueKey('hidden-${connection.id}'),
            style: mutedText,
          ),
        ),
    ],
    const SizedBox(height: 14),
    FilledButton(
      key: const ValueKey('choose-seen'),
      onPressed: !_idle || loaded.connections.isEmpty
          ? null
          : () => _sheet(
              _PickSheet(
                loaded: loaded,
                hosts: hosts,
                onSave: (pick) => _save(ConnectionPick.reason, pick.apply),
              ),
              ConnectionPick.saved,
            ),
      child: const Text('Choose what Atem sees'),
    ),
    const SizedBox(height: 14),
    OutlinedButton(
      key: const ValueKey('add-connection'),
      onPressed: _openPortal,
      child: const Text('Add a connection'),
    ),
    const SizedBox(height: 12),
    const Text(ConnectionRules.footer, style: mutedText),
  ];

  List<Widget> _item(
    AccountConnection connection,
    ConnectionItem item,
    _Loaded loaded,
    Map<String, String> hosts,
  ) {
    final projects = loaded.projects;
    Future<String?> save(
      String reason,
      ConnectionItem Function(ConnectionItem) change,
    ) => _save(
      reason,
      (row) => row.update(item.id, change),
      connection: connection,
    );
    return [
      if (connection.does.isNotEmpty)
        Text('${connection.does}.', style: mutedText),
      if (connection.needsSignIn)
        Text(ConnectionRules.signedOut(connection.source), style: mutedText),
      const SizedBox(height: 14),
      AccountCard(
        rows: [
          AccountRow(
            key: const ValueKey('connection-description'),
            title: 'Description',
            sub: item.description.isEmpty
                ? ConnectionRules.noDescription
                : item.description,
            wrap: true,
            trailing: TextButton(
              key: const ValueKey('change-description'),
              onPressed: !_idle
                  ? null
                  : () => _sheet(
                      _DescriptionSheet(
                        description: item.description,
                        onSave: (text) => save(
                          ConnectionDescription.reason(item, connection),
                          (row) => row.copyWith(description: text),
                        ),
                      ),
                      ConnectionDescription.saved,
                    ),
              child: const Text('Change'),
            ),
          ),
          AccountRow(
            key: const ValueKey('connection-default'),
            title: 'Default ${connection.service}',
            sub: ConnectionRules.defaultLine(item, projects),
            wrap: true,
            trailing: item.isDefault
                ? const _Yes()
                : TextButton(
                    key: const ValueKey('make-default'),
                    onPressed: !_idle
                        ? null
                        : () => _sheet(
                            _DefaultSheet(
                              choice: ConnectionDefault(
                                item,
                                connection,
                                projects,
                                hosts,
                              ),
                              onSave: (row) => _saveAll(
                                row.reason,
                                (all) => AccountConnection.withDefault(
                                  all,
                                  connection,
                                  item.id,
                                  project: row.project,
                                ),
                              ),
                            ),
                            ConnectionDefault.saved,
                          ),
                    child: const Text('Make default'),
                  ),
          ),
          AccountRow(
            key: const ValueKey('connection-key'),
            title: 'Key',
            sub: ConnectionRules.keyLine(connection),
            wrap: true,
          ),
        ],
      ),
      AccountSection(
        'Access',
        button: const ValueKey('change-access'),
        onChange: !_idle
            ? null
            : () {
                final access = ConnectionAccess(
                  item,
                  connection,
                  projects,
                  hosts,
                );
                _sheet(
                  _AccessSheet(
                    access: access,
                    item: item,
                    onSave: (places) => save(
                      access.reason,
                      (row) => row.copyWith(places: places),
                    ),
                  ),
                  ConnectionAccess.saved,
                );
              },
      ),
      AccountCard(
        empty: ConnectionRules.noAccess,
        rows: [
          for (final place in ConnectionRules.places(item, projects, hosts))
            AccountRow(
              key: ValueKey('place-${place.scope}-${place.id ?? ''}'),
              title: ConnectionRules.placeTitle(place, projects, hosts),
              sub: ConnectionRules.who(place, projects, hosts),
              wrap: true,
            ),
        ],
      ),
      const SizedBox(height: 14),
      OutlinedButton(
        key: const ValueKey('manage-connection'),
        onPressed: _openPortal,
        child: const Text('Manage on Agora.Build'),
      ),
    ];
  }
}

class _Yes extends StatelessWidget {
  const _Yes();

  @override
  Widget build(BuildContext context) => const Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(Icons.check, size: 15, color: AppColors.live),
      SizedBox(width: 4),
      Text('Yes', style: TextStyle(color: AppColors.live, fontSize: 13)),
    ],
  );
}

class _PickSheet extends StatefulWidget {
  const _PickSheet({
    required this.loaded,
    required this.hosts,
    required this.onSave,
  });
  final _Loaded loaded;
  final Map<String, String> hosts;
  final Future<String?> Function(ConnectionPick) onSave;

  @override
  State<_PickSheet> createState() => _PickSheetState();
}

class _PickSheetState extends State<_PickSheet> with SheetSaving {
  late final pick = ConnectionPick(widget.loaded.connections);

  @override
  Widget build(BuildContext context) {
    final connections = widget.loaded.connections;
    final projects = widget.loaded.projects;
    final note = pick.note(connections, projects, widget.hosts);
    return AccountSheet(
      title: ConnectionPick.title,
      text: ConnectionPick.text,
      problem: problem,
      button: 'Save with $deviceCheck',
      onSave: saving ? null : () => run(() => widget.onSave(pick)),
      children: [
        const SizedBox(height: 6),
        for (final connection in connections) ...[
          SheetTick(
            key: ValueKey('see-${connection.id}'),
            title: connection.source,
            sub: pick.say(connection),
            value: pick.all(connection),
            onChanged: connection.nameable.isEmpty
                ? null
                : (_) => setState(
                    () =>
                        pick.tickAll(connection, pick.all(connection) != true),
                  ),
          ),
          for (final item in connection.items)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 28),
              child: SheetTick(
                key: ValueKey('see-${connection.id}-${item.id}'),
                title: item.name,
                sub: ConnectionPick.detail(item, projects, widget.hosts),
                value: pick.ticked(connection, item),
                // One Atem can't refer to can't be ticked.
                onChanged: connection.nameable.contains(item.id)
                    ? (on) => setState(() => pick.tick(connection, item, on))
                    : null,
              ),
            ),
        ],
        if (note.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(
            note,
            key: const ValueKey('pick-note'),
            style: const TextStyle(color: AppColors.amber, fontSize: 13),
          ),
        ],
      ],
    );
  }
}

class _AccessSheet extends StatefulWidget {
  const _AccessSheet({
    required this.access,
    required this.item,
    required this.onSave,
  });
  final ConnectionAccess access;
  final ConnectionItem item;
  final Future<String?> Function(List<ConnectionPlace>) onSave;

  @override
  State<_AccessSheet> createState() => _AccessSheetState();
}

class _AccessSheetState extends State<_AccessSheet> with SheetSaving {
  late final ticked = widget.access.ticked(widget.item);

  @override
  Widget build(BuildContext context) {
    final access = widget.access;
    final everywhere = ticked.contains(ConnectionPlace.global);
    return AccountSheet(
      title: access.title,
      text: ConnectionAccess.text,
      problem: problem,
      button: 'Save with $deviceCheck',
      onSave: saving
          ? null
          : () => run(
              () async =>
                  access.refusal(ticked) ??
                  await widget.onSave(access.places(ticked)),
            ),
      children: [
        const SizedBox(height: 6),
        for (final group in access.groups) ...[
          if (group.title.isNotEmpty) SectionLabel(group.title),
          for (final row in group.rows)
            SheetTick(
              key: ValueKey('access-${row.place.scope}-${row.place.id ?? ''}'),
              title: row.title,
              sub: row.detail,
              value: ticked.contains(row.place),
              // Every host covers the rest.
              onChanged: everywhere && row.place != ConnectionPlace.global
                  ? null
                  : (on) => setState(
                      () =>
                          on ? ticked.add(row.place) : ticked.remove(row.place),
                    ),
            ),
        ],
      ],
    );
  }
}

class _DefaultSheet extends StatefulWidget {
  const _DefaultSheet({required this.choice, required this.onSave});
  final ConnectionDefault choice;
  final Future<String?> Function(DefaultRow) onSave;

  @override
  State<_DefaultSheet> createState() => _DefaultSheetState();
}

class _DefaultSheetState extends State<_DefaultSheet> with SheetSaving {
  /// Everywhere, until a project is picked.
  String? project;

  @override
  Widget build(BuildContext context) {
    final choice = widget.choice;
    return AccountSheet(
      title: choice.title,
      text: choice.text,
      problem: problem,
      button: 'Make default',
      onSave: saving
          ? null
          : () => run(
              () => widget.onSave(
                choice.rows.firstWhere((row) => row.project == project),
              ),
            ),
      children: [
        const SizedBox(height: 6),
        RadioGroup<String>(
          groupValue: project ?? '',
          onChanged: (picked) =>
              setState(() => project = picked == '' ? null : picked),
          child: Column(
            children: [
              for (final row in choice.rows)
                RadioListTile<String>(
                  key: ValueKey('default-in-${row.project ?? ''}'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: row.project ?? '',
                  title: Text(
                    row.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14),
                  ),
                  subtitle: Text(row.detail, style: smallText),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DescriptionSheet extends StatefulWidget {
  const _DescriptionSheet({required this.description, required this.onSave});
  final String description;
  final Future<String?> Function(String) onSave;

  @override
  State<_DescriptionSheet> createState() => _DescriptionSheetState();
}

class _DescriptionSheetState extends State<_DescriptionSheet> with SheetSaving {
  late String description = widget.description;

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: ConnectionDescription.title,
    text: ConnectionDescription.text,
    problem: problem,
    button: 'Save',
    onSave: saving
        ? null
        : () => run(
            () => widget.onSave(ConnectionDescription.clean(description)),
          ),
    children: [
      const SizedBox(height: 14),
      TextFormField(
        key: const ValueKey('connection-description-field'),
        initialValue: description,
        autofocus: true,
        inputFormatters: [
          LengthLimitingTextInputFormatter(ConnectionDescription.limit),
        ],
        textInputAction: TextInputAction.done,
        decoration: const InputDecoration(
          hintText: ConnectionDescription.placeholder,
        ),
        onChanged: (value) => description = value,
      ),
    ],
  );
}
