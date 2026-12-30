import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'access_sheet.dart';
import 'account_connection.dart';
import 'account_group.dart';
import 'account_widgets.dart';
import 'agent_tool.dart' show ToolRules;
import 'controller.dart';
import 'gateway.dart';
import 'mcp_server.dart';
import 'models.dart';
import 'note.dart';
import 'scoped_item.dart';
import 'secret_field.dart';
import 'theme.dart';

/// Reads the MCP servers for a page and saves its changes to them.
mixin _Servers<T extends StatefulWidget> on State<T> {
  WorkspaceController get controller;

  /// The manager's state the page opened on.
  WorkspaceSnapshot get reviewed;

  /// The page's title, which notes show under.
  GlobalKey get title;

  McpServers? loaded;

  /// Why the newest read failed. Nothing is changed until one succeeds.
  GatewayFailure? problem;
  int _reads = 0;

  bool get current => mounted && managesAccount(controller, reviewed);

  Future<void> load() async {
    if (!current) return;
    final read = ++_reads;
    McpServers? answer;
    GatewayFailure? failure;
    try {
      answer = await controller.gateway.mcpServers(
        reviewed.context,
        reviewed.account!.id,
      );
    } catch (error) {
      failure = error is GatewayFailure
          ? error
          : const GatewayFailure('', 'The MCP servers didn’t load.');
    }
    if (!current || read != _reads) return;
    setState(() {
      loaded = answer ?? loaded;
      problem = failure;
    });
  }

  /// One change over the servers as last read, then the list read again. Null
  /// once saved, else why not.
  Future<String?> save(
    Future<void> Function(AstationGateway gateway, String account, String at)
    change,
  ) async {
    final servers = loaded;
    if (!current || problem != null || servers == null) return McpRules.reopen;
    try {
      await change(controller.gateway, reviewed.account!.id, servers.revision);
      await load();
      return null;
    } catch (error) {
      if (error is! GatewayFailure) return McpRules.unsaved;
      if (error.code != GatewayFailure.stale) return error.message;
      await load();
      if (mounted) note(changedElsewhere, problem: true);
      return changedElsewhere;
    }
  }

  /// Whether [sheet] saved a change.
  Future<bool> sheet(Widget sheet) async =>
      await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => sheet,
      ) ==
      true;

  void note(String text, {bool problem = false}) =>
      showNote(context, text, problem: problem, below: title);
}

/// "MCP servers" in Connections. It reads for itself, so it is there while the
/// services above it can't be read.
class McpServersPart extends StatefulWidget {
  const McpServersPart({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.title,
    required this.onSaved,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;
  final GlobalKey title;

  /// A change was saved, so what the page read before is old.
  final VoidCallback onSaved;

  @override
  State<McpServersPart> createState() => McpServersPartState();
}

class McpServersPartState extends State<McpServersPart>
    with SwitchSaving<McpServersPart>, _Servers<McpServersPart> {
  List<AccountGroup> _groups = const [];

  @override
  WorkspaceController get controller => widget.controller;
  @override
  WorkspaceSnapshot get reviewed => widget.reviewed;
  @override
  GlobalKey get title => widget.title;

  bool get _ready => current && problem == null && loaded != null;

  Map<String, String> get _hosts {
    final paired = controller.snapshot?.hosts ?? const <HostSummary>[];
    return {for (final host in paired) host.id: hostTitle(host, paired)};
  }

  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  /// The services have one revision with the servers. When theirs moved on, or
  /// this part couldn't be read before, it is read again.
  void follow(String revision) {
    if (problem != null || loaded?.revision != revision) unawaited(load());
  }

  @override
  Future<void> load() async {
    try {
      final own = await controller.gateway.accountGroups(
        reviewed.context,
        reviewed.account!.id,
      );
      if (mounted) _groups = own.groups;
    } on GatewayFailure {
      // The servers show with the groups that are known.
    }
    await super.load();
  }

  /// [change] made to the server as it is once the saves before are done.
  Future<String?> _change(
    McpServer server,
    Future<void> Function(
      AstationGateway gateway,
      String account,
      McpServer now,
      String at,
    )
    change,
  ) async {
    final failure = await save((gateway, account, at) {
      final now = loaded!.servers.where((row) => row.ref == server.ref);
      return change(gateway, account, now.firstOrNull ?? server, at);
    });
    if (failure == null) widget.onSaved();
    return failure;
  }

  Future<void> _switch(McpServer server, bool on) async {
    final failure = await turn(
      server.ref!,
      on,
      () => _change(
        server,
        (gateway, account, now, at) => gateway.saveMcpServer(
          reviewed.context,
          account,
          now.copyWith(on: on),
          at,
        ),
      ),
    );
    if (!mounted || failure == changedElsewhere) return;
    note(failure ?? McpRules.switched(server, on), problem: failure != null);
  }

  /// Add with no [server], else Edit.
  Future<void> _open([McpServer? server]) async {
    var remove = false;
    final saved = await sheet(
      _ServerSheet(
        read: () => (
          server: loaded!.servers
              .where((row) => row.ref == server?.ref)
              .firstOrNull,
          groups: _groups,
          hosts: _hosts,
        ),
        onSave: (next, keys) => inTurn(
          () => _change(
            next,
            (gateway, account, now, at) => gateway.saveMcpServer(
              reviewed.context,
              account,
              next.copyWith(on: now.on),
              at,
              keys: keys,
            ),
          ),
        ),
        onAccess: (access, server) => sheet(
          AccessSheet(
            access: access,
            onSave: (places) => inTurn(
              () => _change(
                server,
                (gateway, account, now, at) => gateway.saveMcpServer(
                  reviewed.context,
                  account,
                  now.copyWith(places: places),
                  at,
                ),
              ),
            ),
          ),
        ),
        onPaste: controller.gateway.readMcpSettings,
        onRemove: () => remove = true,
      ),
    );
    if (!mounted) return;
    if (saved) return note(ToolRules.saved);
    if (server == null || !remove) return;
    final removed = await sheet(
      ConfirmSheet(
        title: McpRules.removeTitle(server),
        text: McpRules.removeText,
        button: 'Remove',
        destructive: true,
        onSave: () => inTurn(
          () => _change(
            server,
            (gateway, account, now, at) =>
                gateway.deleteMcpServer(reviewed.context, account, now, at),
          ),
        ),
      ),
    );
    if (removed && mounted) note(McpRules.removed(server));
  }

  @override
  Widget build(BuildContext context) {
    // The page above says it, and starts over.
    if (problem?.code == GatewayFailure.credentialsLost) {
      return const SizedBox.shrink();
    }
    final servers = loaded?.servers, hosts = _hosts;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionLabel(
          McpRules.title,
          trailing: AddButton(
            key: const ValueKey('add-server'),
            tooltip: McpRules.add,
            onPressed: _ready ? _open : null,
          ),
        ),
        if (problem case final problem?) ...[
          Text(problem.message, style: mutedText),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('reload-servers'),
              onPressed: load,
              child: const Text('Try again'),
            ),
          ),
        ],
        if (servers == null) ...[
          if (problem == null) const LinearProgressIndicator(),
        ] else ...[
          AccountCard(
            empty: McpRules.none,
            rows: [
              for (final server in servers)
                AccountRow(
                  key: ValueKey('server-${server.ref}'),
                  title: server.name,
                  sub: McpRules.about(server),
                  note: McpRules.places(server, _groups, hosts),
                  trailing: RowSwitch(
                    key: ValueKey('switch-${server.ref}'),
                    label: server.name,
                    value: switched(server.ref!, server.on),
                    onChanged: _ready ? (on) => _switch(server, on) : null,
                  ),
                  onTap: _ready ? () => _open(server) : null,
                ),
            ],
          ),
          const SizedBox(height: 8),
          const Text(McpRules.hint, style: mutedText),
        ],
      ],
    );
  }
}

typedef _Now = ({
  McpServer? server,
  List<AccountGroup> groups,
  Map<String, String> hosts,
});

/// The form's tabs. A server's own instructions give one of the three.
enum _Tab {
  web('Web address'),
  command('Command'),
  json('Paste JSON');

  const _Tab(this.label);
  final String label;
}

/// A key's fields in the form. The value is in memory only, while the form is
/// open.
class _KeyRow {
  _KeyRow(this.kind, {String name = '', this.value, this.saved = false})
    : name = TextEditingController(text: name);
  final McpKeyKind kind;
  final TextEditingController name;

  /// Null until something is typed: a stored value stays, and a new row with
  /// none is left out.
  String? value;
  final bool saved;

  McpKey get key => McpKey(kind, name.text.trim());
}

/// Add an MCP server, or edit one.
class _ServerSheet extends StatefulWidget {
  const _ServerSheet({
    required this.read,
    required this.onSave,
    required this.onAccess,
    required this.onPaste,
    required this.onRemove,
  });

  /// The server as it is now, null for a new one: a change of its access is
  /// saved over the sheet.
  final _Now Function() read;
  final Future<String?> Function(McpServer server, List<McpKeyEdit> keys)
  onSave;
  final Future<bool> Function(ConnectionAccess access, McpServer server)
  onAccess;
  final Future<PastedServers> Function(String text) onPaste;
  final VoidCallback onRemove;

  @override
  State<_ServerSheet> createState() => _ServerSheetState();
}

class _ServerSheetState extends State<_ServerSheet> with SheetSaving {
  late final McpServer? _stored = widget.read().server;
  late _Tab _tab = _stored?.command == null ? _Tab.web : _Tab.command;
  late final _name = TextEditingController(text: _stored?.name);
  late final _address = TextEditingController(text: _stored?.url);
  late final _command = TextEditingController(text: _stored?.line);
  final _json = TextEditingController();
  late List<ConnectionPlace> _places =
      _stored?.places ?? const [ConnectionPlace.global];

  late final _keys = {
    for (final kind in McpKeyKind.values)
      kind: [
        for (final key in _stored?.keys ?? const <McpKey>[])
          if (key.kind == kind) _KeyRow(kind, name: key.name, saved: true),
      ],
  };

  /// The keys came with pasted JSON.
  bool _pasted = false;

  /// The servers in the pasted JSON, when there are several to choose from.
  List<PastedServer>? _found;

  @override
  void initState() {
    super.initState();
    _addMissing();
  }

  @override
  void dispose() {
    for (final field in [_name, _address, _command, _json]) {
      field.dispose();
    }
    for (final row in _keys.values.expand((rows) => rows)) {
      row.name.dispose();
    }
    super.dispose();
  }

  /// A kind with no key yet has one row to fill in.
  void _addMissing() {
    if (_rows(McpKeyKind.header).isEmpty) _add(McpKeyKind.header);
    if (_rows(McpKeyKind.variable).isEmpty) _add(McpKeyKind.variable);
  }

  List<_KeyRow> _rows(McpKeyKind kind) => _keys[kind]!;

  void _add(McpKeyKind kind) => _rows(kind).add(
    _KeyRow(
      kind,
      name: kind == McpKeyKind.header && _rows(kind).isEmpty
          ? McpRules.authorization
          : '',
    ),
  );

  void _remove(_KeyRow row) => setState(() {
    _rows(row.kind).remove(row);
    _addMissing();
  });

  bool get _web => _tab == _Tab.web;

  /// The address's stored key goes when a new address brings its own.
  bool get _keepsQuery => !_address.text.contains('?');

  /// What the save sends, or null while the command's quotes don't close.
  ({McpServer server, List<McpKeyEdit> keys})? get _edit {
    final words = _web ? const <String>[] : CommandLine.split(_command.text);
    if (words == null) return null;
    var address = _address.text.trim();
    final keys = <McpKeyEdit>[];
    if (_web && _keepsQuery) {
      for (final row in _rows(McpKeyKind.query)) {
        // A pasted one goes back to where it came from.
        row.saved ? keys.add(McpKeyEdit(row.key)) : address += '?${row.value}';
      }
    }
    for (final row in _rows(_web ? McpKeyKind.header : McpKeyKind.variable)) {
      if (row.saved || row.value != null) {
        keys.add(McpKeyEdit(row.key, row.value));
      }
    }
    return (
      server: McpServer(
        ref: _stored?.ref,
        name: _name.text.trim(),
        on: _stored?.on ?? true,
        places: _places,
        url: _web ? address : null,
        command: words.firstOrNull,
        args: [...words.skip(1)],
        keys: [for (final edit in keys) edit.key],
      ),
      keys: keys,
    );
  }

  /// The fields have what a save needs, and something changed.
  bool get _filled {
    if ((_web ? _address : _command).text.trim().isEmpty ||
        _name.text.trim().isEmpty) {
      return false;
    }
    final edit = _edit, stored = widget.read().server;
    return edit == null ||
        edit.keys.any((key) => key.value != null) ||
        stored == null ||
        !setEquals(edit.server.keys.toSet(), stored.keys.toSet()) ||
        edit.server.name != stored.name ||
        edit.server.url != stored.url ||
        edit.server.line != stored.line ||
        !listEquals(_places, stored.places);
  }

  void _save() => run(() async {
    final edit = _edit;
    return edit == null
        ? McpRules.openQuote
        : await widget.onSave(edit.server, edit.keys);
  });

  Future<void> _access(_Now now) async {
    final server = now.server!;
    final saved = await widget.onAccess(
      ConnectionAccess.of(
        server.name,
        server.places,
        now.groups,
        now.hosts,
        needsOne: true,
      ),
      server,
    );
    if (!mounted || !saved) return;
    setState(() => _places = widget.read().server?.places ?? _places);
  }

  /// Reads the pasted JSON: one server fills the form in, and of several one
  /// is picked first.
  Future<void> _fillIn() async {
    PastedServers? read;
    try {
      read = await widget.onPaste(_json.text);
    } on GatewayFailure {
      // The words below say it.
    }
    if (!mounted) return;
    _found = null;
    final servers = read?.servers ?? const <PastedServer>[];
    if (read?.refusal case final refusal?) {
      setState(() => problem = McpRules.refusal(refusal));
    } else if (servers.isEmpty) {
      setState(() => problem = McpRules.notJson);
    } else if (servers.length == 1) {
      _use(servers.single);
    } else {
      setState(() => _found = servers);
    }
  }

  void _use(PastedServer server) => setState(() {
    if (server.refusal case final refusal?) {
      problem = McpRules.refusal(refusal);
      return;
    }
    for (final MapEntry(key: kind, value: rows) in _keys.entries) {
      for (final row in rows) {
        row.name.dispose();
      }
      rows
        ..clear()
        ..addAll([
          for (final edit in server.keys)
            if (edit.key.kind == kind)
              _KeyRow(kind, name: edit.key.name, value: edit.value ?? ''),
        ]);
    }
    _addMissing();
    // A server that is saved keeps its name.
    if (_stored == null) _name.text = McpRules.formName(server.name);
    _address.text = server.url ?? '';
    _command.text = CommandLine.join([?server.command, ...server.args]);
    _tab = server.command == null ? _Tab.web : _Tab.command;
    _pasted = server.keys.isNotEmpty;
    _found = null;
    _json.clear();
    if (server.nameRefusal case final code? when _stored == null) {
      problem = McpRules.refusal((code: code, member: null, name: null));
    }
  });

  @override
  Widget build(BuildContext context) {
    final now = widget.read(), json = _tab == _Tab.json;
    final onName =
        const {McpRules.badName, McpRules.nameTaken}.contains(problem)
        ? problem
        : null;
    final onAddress =
        _web && const {McpRules.badAddress, McpRules.badQuery}.contains(problem)
        ? problem
        : null;
    final onCommand =
        !_web &&
            const {McpRules.badCommand, McpRules.openQuote}.contains(problem)
        ? problem
        : null;
    final beside = json ? null : onName ?? onAddress ?? onCommand;
    return AccountSheet(
      title: _stored == null ? McpRules.add : McpRules.editTitle(_stored),
      text: McpRules.text,
      problem: beside == null ? problem : null,
      button: json ? 'Fill in' : 'Save with $deviceCheck',
      ready: json ? _json.text.trim().isNotEmpty : _filled,
      onSave: saving
          ? null
          : json
          ? _fillIn
          : _save,
      second: _stored == null || json
          ? null
          : OutlinedButton(
              key: const ValueKey('server-remove'),
              style: OutlinedButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: saving
                  ? null
                  : () {
                      widget.onRemove();
                      Navigator.pop(context, false);
                    },
              child: const Text('Remove'),
            ),
      children: [
        const SizedBox(height: 14),
        SegmentedButton<_Tab>(
          showSelectedIcon: false,
          style: const ButtonStyle(
            padding: WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 6),
            ),
          ),
          segments: [
            for (final tab in _Tab.values)
              ButtonSegment(
                value: tab,
                label: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(tab.label, maxLines: 1),
                ),
              ),
          ],
          selected: {_tab},
          onSelectionChanged: (picked) => setState(() => _tab = picked.first),
        ),
        if (json)
          ..._paste()
        else ...[
          sheetLabel('Name'),
          _field('server-name', _name, McpRules.nameHint, onName),
          if (_web) ...[
            sheetLabel('Address'),
            _field(
              'server-address',
              _address,
              McpRules.addressHint,
              onAddress,
              keyboard: TextInputType.url,
            ),
          ] else ...[
            sheetLabel('Command'),
            _field(
              'server-command',
              _command,
              McpRules.commandHint,
              onCommand,
              mono: true,
            ),
            const _Hint(McpRules.commandNote),
          ],
          ..._keyRows(),
          ..._accessRow(now),
        ],
      ],
    );
  }

  Widget _field(
    String key,
    TextEditingController controller,
    String hint,
    String? problem, {
    TextInputType? keyboard,
    bool mono = false,
  }) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: TextField(
      key: ValueKey(key),
      controller: controller,
      keyboardType: keyboard,
      autocorrect: false,
      enableSuggestions: false,
      smartDashesType: SmartDashesType.disabled,
      smartQuotesType: SmartQuotesType.disabled,
      style: mono
          ? const TextStyle(fontFamily: 'PlexMono', fontSize: 14)
          : null,
      decoration: InputDecoration(
        hintText: hint,
        errorText: problem,
        errorMaxLines: 3,
      ),
      onChanged: (_) => setState(() {}),
    ),
  );

  List<Widget> _keyRows() {
    final kind = _web ? McpKeyKind.header : McpKeyKind.variable;
    final rows = _rows(kind);
    return [
      sheetLabel('Key'),
      if (_web && _keepsQuery)
        for (final row in _rows(McpKeyKind.query))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: _StoredName(
              key: const ValueKey('server-query'),
              name: McpRules.inAddress,
              sub: row.saved ? '•••••••••• Saved' : '••••••••••',
              onRemove: () => _remove(row),
            ),
          ),
      for (final (index, row) in rows.indexed)
        Column(
          key: ObjectKey(row),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: index == 0 ? 6 : 14),
            if (row.saved)
              _StoredName(name: row.key.name, onRemove: () => _remove(row))
            else
              TextField(
                key: ValueKey('key-name-$index'),
                controller: row.name,
                autocorrect: false,
                enableSuggestions: false,
                style: const TextStyle(fontSize: 14),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: _web ? 'Header' : 'Variable',
                  suffixIcon: rows.length == 1
                      ? null
                      : _RemoveKey(onPressed: () => _remove(row)),
                ),
                onChanged: (_) => setState(() {}),
              ),
            const SizedBox(height: 6),
            SecretField(
              field: ValueKey('key-value-$index'),
              initial: row.value ?? '',
              saved: row.saved,
              hint: McpRules.valueHint(kind, row.key.name),
              onChanged: (text) =>
                  setState(() => row.value = text.isEmpty ? null : text),
            ),
          ],
        ),
      _Hint(
        !_web
            ? McpRules.variableHint
            : _pasted
            ? McpRules.pastedKeyHint
            : McpRules.keyHint,
      ),
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: TextButton(
          key: const ValueKey('add-key'),
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 2),
          ),
          onPressed: () => setState(() => _add(kind)),
          child: Text(_web ? 'Add header' : 'Add variable'),
        ),
      ),
    ];
  }

  /// One place from the menu. More of them are ticked on their own sheet, once
  /// the server is saved.
  List<Widget> _accessRow(_Now now) {
    final offered = [
      for (final part in ConnectionAccess.of(
        '',
        _places,
        now.groups,
        now.hosts,
      ).parts)
        for (final row in part.rows) row.place,
    ];
    final listed = ConnectionRules.listed(_places, now.groups, now.hosts);
    return [
      sheetLabel('Access'),
      const SizedBox(height: 6),
      Row(
        children: [
          Expanded(
            child: InputDecorator(
              decoration: const InputDecoration(
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
              ),
              child: DropdownButton<ConnectionPlace>(
                key: const ValueKey('server-place'),
                value: listed.firstOrNull,
                isDense: true,
                isExpanded: true,
                underline: const SizedBox.shrink(),
                style: const TextStyle(
                  fontFamily: 'PlexSans',
                  fontSize: 16,
                  color: AppColors.ink,
                ),
                items: [
                  for (final place in offered)
                    DropdownMenuItem(
                      value: place,
                      child: Text(
                        ConnectionRules.placeTitle(
                          place,
                          now.groups,
                          now.hosts,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (picked) => setState(() => _places = [picked!]),
              ),
            ),
          ),
          if (now.server != null) ...[
            const SizedBox(width: 10),
            OutlinedButton(
              key: const ValueKey('server-access'),
              onPressed: saving ? null : () => _access(now),
              child: const Text('Access…'),
            ),
          ],
        ],
      ),
      if (listed.length > 1) _Hint(McpRules.morePlaces(listed.length)),
    ];
  }

  List<Widget> _paste() => [
    sheetLabel(McpRules.jsonLabel),
    const SizedBox(height: 6),
    TextField(
      key: const ValueKey('server-json'),
      controller: _json,
      minLines: 6,
      maxLines: 10,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      smartDashesType: SmartDashesType.disabled,
      smartQuotesType: SmartQuotesType.disabled,
      style: const TextStyle(fontFamily: 'PlexMono', fontSize: 13),
      onChanged: (_) => setState(() => _found = null),
    ),
    if (_found case final servers?) ...[
      const _Hint(McpRules.pick),
      const SizedBox(height: 6),
      AccountCard(
        rows: [
          for (final server in servers)
            AccountRow(
              key: ValueKey('found-${server.name}'),
              title: server.name,
              sub: switch (server.refusal) {
                final refusal? => McpRules.refusal(refusal),
                _ =>
                  server.url ??
                      CommandLine.join([?server.command, ...server.args]),
              },
              wrap: server.refusal != null,
              onTap: server.refusal == null ? () => _use(server) : null,
            ),
        ],
      ),
    ],
  ];
}

class _Hint extends StatelessWidget {
  const _Hint(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(2, 6, 2, 0),
    child: Text(text, style: smallText),
  );
}

/// A stored key's name, which stays as it is until the key is removed.
class _StoredName extends StatelessWidget {
  const _StoredName({
    super.key,
    required this.name,
    this.sub,
    required this.onRemove,
  });
  final String name;
  final String? sub;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(name, style: const TextStyle(fontSize: 14)),
            if (sub case final sub?) Text(sub, style: smallText),
          ],
        ),
      ),
      _RemoveKey(onPressed: onRemove),
    ],
  );
}

class _RemoveKey extends StatelessWidget {
  const _RemoveKey({required this.onPressed});
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Remove key',
    onPressed: onPressed,
    icon: const Icon(Icons.close, size: 17, color: AppColors.muted),
  );
}

/// "MCP servers" in Credentials: each of their keys, whose value alone can be
/// changed here. Nothing while there are none.
class McpKeys extends StatefulWidget {
  const McpKeys({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.title,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;
  final GlobalKey title;

  @override
  State<McpKeys> createState() => _McpKeysState();
}

class _McpKeysState extends State<McpKeys> with _Servers<McpKeys> {
  @override
  WorkspaceController get controller => widget.controller;
  @override
  WorkspaceSnapshot get reviewed => widget.reviewed;
  @override
  GlobalKey get title => widget.title;

  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  Future<void> _change(McpServer server, McpKey key) async {
    // The rest of the page saves too, so what this part read may be old.
    await load();
    if (!mounted) return;
    if (problem case final problem?) {
      return note(problem.message, problem: true);
    }
    final saved = await sheet(
      _KeySheet(
        server: server,
        name: key,
        onSave: (value) => save(
          (gateway, account, at) => gateway.changeMcpKey(
            reviewed.context,
            account,
            server,
            McpKeyEdit(key, value),
            at,
          ),
        ),
      ),
    );
    if (saved && mounted) note(ValueChange.saved);
  }

  @override
  Widget build(BuildContext context) {
    final rows = [
      for (final server in loaded?.servers ?? const <McpServer>[])
        for (final key in server.keys)
          AccountRow(
            key: ValueKey('mcp-${server.ref}-${key.kind.name}-${key.name}'),
            title: key.title,
            wrapTitle: true,
            sub: McpRules.keyLine(server, key),
            trailing: TextButton(
              onPressed: problem == null ? () => _change(server, key) : null,
              child: const Text(ValueChange.title),
            ),
          ),
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(2, 18, 2, 8),
          child: Text(
            McpRules.title,
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
        AccountCard(rows: rows),
      ],
    );
  }
}

class _KeySheet extends StatefulWidget {
  const _KeySheet({
    required this.server,
    required this.name,
    required this.onSave,
  });
  final McpServer server;
  final McpKey name;
  final Future<String?> Function(String value) onSave;

  @override
  State<_KeySheet> createState() => _KeySheetState();
}

class _KeySheetState extends State<_KeySheet> with SheetSaving {
  String value = '';

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: ValueChange.title,
    text: McpRules.changeText(widget.server, widget.name),
    problem: problem,
    button: 'Save with $deviceCheck',
    ready: value.isNotEmpty,
    onSave: saving ? null : () => run(() => widget.onSave(value)),
    children: [
      const SizedBox(height: 14),
      SecretField(
        hint: ValueChange.hint,
        autofocus: true,
        onChanged: (text) => setState(() => value = text),
      ),
    ],
  );
}
