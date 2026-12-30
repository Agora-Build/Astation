import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'access_sheet.dart';
import 'account_connection.dart';
import 'account_group.dart';
import 'account_widgets.dart';
import 'agent_tool.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'note.dart';
import 'start_over.dart';
import 'theme.dart';

/// Account › Agent Tools: what agents are told at their start. Every save is
/// one write of the whole list.
class AgentToolsPage extends StatefulWidget {
  const AgentToolsPage({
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
  State<AgentToolsPage> createState() => _AgentToolsPageState();
}

class _AgentToolsPageState extends State<AgentToolsPage>
    with SwitchSaving<AgentToolsPage> {
  final _title = GlobalKey();
  ({AgentTools tools, List<AccountGroup> groups})? _loaded;

  /// Why the newest read failed. It shows over the rows of the read before,
  /// and nothing is changed until a read succeeds.
  String? _problem;

  /// It failed because no device can open the credentials any more.
  bool _lost = false;

  /// The reads begun, so an older one's answer never replaces a newer one's.
  int _reads = 0;

  /// What the hosts' part was last read on. Null once the app has been away.
  (int, String)? _heard;

  WorkspaceController get controller => widget.controller;

  /// Still the manager and account the page opened on.
  bool get _current => mounted && managesAccount(controller, widget.reviewed);

  bool get _ready =>
      _current && _problem == null && _loaded?.tools.needsUpdate == false;

  /// Every paired host's name by its ID.
  Map<String, String> get _hosts {
    final paired = controller.snapshot?.hosts ?? const <HostSummary>[];
    return {for (final host in paired) host.id: hostTitle(host, paired)};
  }

  @override
  void initState() {
    super.initState();
    controller.addListener(_follow);
    _follow();
  }

  @override
  void dispose() {
    controller.removeListener(_follow);
    super.dispose();
  }

  /// Reads again when a host comes, goes or says something new, and when the
  /// app is back.
  void _follow() {
    if (!controller.foreground) _heard = null;
    if (!_current) return;
    final state = controller.snapshot!;
    final now = (
      state.lockRevision,
      [for (final host in state.hosts) '${host.id} ${host.status?.name}']
          .join('\n'),
    );
    if (now == _heard) return;
    _heard = now;
    unawaited(_load());
  }

  Future<void> _load() async {
    if (!_current) return;
    final reviewed = widget.reviewed, account = reviewed.account!.id;
    final read = ++_reads;
    try {
      final (tools, own) = await (
        controller.gateway.agentTools(reviewed.context, account),
        controller.gateway.accountGroups(reviewed.context, account),
      ).wait;
      if (!_current || read != _reads) return;
      setState(() {
        _loaded = (tools: tools, groups: own.groups);
        _problem = null;
      });
    } on ParallelWaitError<Object?, (AsyncError?, AsyncError?)> catch (error) {
      if (!_current || read != _reads) return;
      final cause = (error.errors.$1 ?? error.errors.$2)?.error;
      final failure = cause is GatewayFailure ? cause : null;
      setState(() {
        _lost = failure?.code == GatewayFailure.credentialsLost;
        _problem = failure?.message ?? 'The list didn’t load.';
      });
    }
  }

  /// One save of the whole list as last read, with [change] made to it, then
  /// the list read again. Null once saved, else why not.
  Future<String?> _save(
    List<AgentTool> Function(List<AgentTool>) change,
  ) async {
    if (!_ready) return ToolRules.reopen;
    final reviewed = widget.reviewed, tools = _loaded!.tools;
    final next = change(tools.entries);
    if (listEquals(next, tools.entries)) return null;
    try {
      await controller.gateway.saveAgentTools(
        reviewed.context,
        reviewed.account!.id,
        next,
        tools.revision,
      );
      await _load();
      return null;
    } catch (error) {
      if (error is! GatewayFailure) return ToolRules.unsaved;
      if (error.code != GatewayFailure.stale) return error.message;
      await _load();
      if (mounted) _note(changedElsewhere, problem: true);
      return changedElsewhere;
    }
  }

  /// [_save] with [change] made to the entry with [id].
  Future<String?> _update(String id, AgentTool Function(AgentTool) change) =>
      inTurn(
        () => _save(
          (all) => [for (final row in all) row.id == id ? change(row) : row],
        ),
      );

  void _note(String text, {bool problem = false}) =>
      showNote(context, text, problem: problem, below: _title);

  Future<void> _switch(AgentTool tool, bool on) async {
    final failure = await turn(
      tool.id,
      on,
      () => _save(
        (all) => [
          for (final row in all) row.id == tool.id ? row.copyWith(on: on) : row,
        ],
      ),
    );
    if (!mounted || failure == changedElsewhere) return;
    _note(failure ?? ToolRules.switched(tool, on), problem: failure != null);
  }

  /// Whether [sheet] saved a change.
  Future<bool> _sheet(Widget sheet) async =>
      await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => sheet,
      ) ==
      true;

  Future<void> _add(ToolKind kind) async {
    final saved = await _sheet(
      _AddSheet(
        kind: kind,
        onSave: (tool) => inTurn(() => _save((all) => [...all, tool])),
      ),
    );
    if (saved && mounted) _note(ToolRules.saved);
  }

  /// An entry's own sheet: its text and its places, and for the owner's own
  /// its removal.
  Future<void> _open(AgentTool tool) async {
    var remove = false;
    final saved = await _sheet(
      _ToldSheet(
        read: () => (
          tool:
              _loaded!.tools.entries
                  .where((row) => row.id == tool.id)
                  .firstOrNull ??
              tool,
          tools: _loaded!.tools,
          groups: _loaded!.groups,
          hosts: _hosts,
        ),
        onSave: (text) => _update(tool.id, (row) => row.told(text)),
        onAccess: (access) => _sheet(
          AccessSheet(
            access: access,
            checked: false,
            onSave: (places) =>
                _update(tool.id, (row) => row.copyWith(places: places)),
          ),
        ),
        onRemove: () => remove = true,
      ),
    );
    if (!mounted) return;
    if (saved) return _note(ToolRules.saved);
    if (!remove) return;
    final removed = await _sheet(
      ConfirmSheet(
        title: ToolRules.removeTitle(tool),
        text: ToolRules.removeText,
        button: 'Remove',
        destructive: true,
        onSave: () => inTurn(
          () => _save(
            (all) => [
              for (final row in all)
                if (row.id != tool.id) row,
            ],
          ),
        ),
      ),
    );
    if (removed && mounted) _note(ToolRules.removed(tool));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final loaded = _loaded, hosts = _hosts;
      return AccountPage(
        controller: controller,
        backKey: const ValueKey('agent-tools-back'),
        back: 'Account',
        onBack: widget.onBack,
        children: [
          Text(
            ToolRules.title,
            key: _title,
            style: const TextStyle(fontFamily: 'PlexSerif', fontSize: 30),
          ),
          const SizedBox(height: 8),
          if (!_current)
            const Text(ToolRules.reopen, style: mutedText)
          else ...[
            const Text(ToolRules.lead, style: mutedText),
            if (_problem != null && _lost)
              StartOver(
                controller: controller,
                reviewed: widget.reviewed,
                title: _title,
                onDone: _load,
              )
            else if (_problem case final problem?) ...[
              const SizedBox(height: 14),
              Text(problem, style: mutedText),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton(
                  onPressed: _load,
                  child: const Text('Try again'),
                ),
              ),
            ],
            if (loaded == null) ...[
              const SizedBox(height: 14),
              if (_problem == null) const LinearProgressIndicator(),
            ] else if (loaded.tools.needsUpdate) ...[
              const SizedBox(height: 14),
              const Text(ToolRules.needsUpdate, style: mutedText),
            ] else
              for (final kind in ToolKind.values) ...[
                SectionLabel(
                  ToolRules.part(kind),
                  trailing: AddButton(
                    key: ValueKey('add-${kind.name}'),
                    tooltip: ToolRules.add(kind),
                    onPressed: _ready ? () => _add(kind) : null,
                  ),
                ),
                AccountCard(
                  empty: ToolRules.none(kind),
                  rows: [
                    for (final tool in loaded.tools.of(kind))
                      AccountRow(
                        key: ValueKey('tool-${tool.id}'),
                        title: tool.name,
                        sub: ToolRules.what(tool),
                        wrap: true,
                        lines: tool.builtIn ? null : 2,
                        note: ToolRules.line(
                          tool,
                          loaded.tools,
                          loaded.groups,
                          hosts,
                        ),
                        trailing: RowSwitch(
                          key: ValueKey('switch-${tool.id}'),
                          label: tool.name,
                          value: switched(tool.id, tool.on),
                          onChanged: _ready ? (on) => _switch(tool, on) : null,
                        ),
                        onTap: _ready ? () => _open(tool) : null,
                      ),
                  ],
                ),
              ],
          ],
        ],
      );
    },
  );
}

/// Several lines for what agents are told.
class _TextField extends StatelessWidget {
  const _TextField({
    required this.controller,
    this.hint,
    required this.problem,
    required this.onChanged,
  });
  final TextEditingController controller;
  final String? hint, problem;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) => TextField(
    key: const ValueKey('tool-text'),
    controller: controller,
    minLines: 4,
    maxLines: 8,
    textCapitalization: TextCapitalization.sentences,
    decoration: InputDecoration(
      hintText: hint,
      errorText: problem,
      errorMaxLines: 3,
    ),
    onChanged: (_) => onChanged(),
  );
}

/// The refusals of a text show under it, not over the button.
String? _aboutText(String? problem) =>
    const {ToolRules.longTool, ToolRules.longRule}.contains(problem)
    ? problem
    : null;

typedef _Told = ({
  AgentTool tool,
  AgentTools tools,
  List<AccountGroup> groups,
  Map<String, String> hosts,
});

class _ToldSheet extends StatefulWidget {
  const _ToldSheet({
    required this.read,
    required this.onSave,
    required this.onAccess,
    required this.onRemove,
  });

  /// The entry as it is now: a change of its places is saved over the sheet.
  final _Told Function() read;

  /// Null puts a built-in one's own words back.
  final Future<String?> Function(String? text) onSave;
  final Future<bool> Function(ConnectionAccess access) onAccess;
  final VoidCallback onRemove;

  @override
  State<_ToldSheet> createState() => _ToldSheetState();
}

class _ToldSheetState extends State<_ToldSheet> with SheetSaving {
  late final _text = TextEditingController(text: widget.read().tool.text);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _access(_Told now) async {
    await widget.onAccess(
      ConnectionAccess.of(
        now.tool.name,
        now.tool.places,
        now.groups,
        now.hosts,
        needsOne: true,
      ),
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final now = widget.read(), tool = now.tool;
    final about = ToolRules.told(tool, now.tools, now.hosts);
    final access = [
      sheetLabel('Access'),
      Row(
        children: [
          Expanded(
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final place in ConnectionRules.listed(
                  tool.places,
                  now.groups,
                  now.hosts,
                ))
                  AccountPill(
                    ConnectionRules.placeTitle(place, now.groups, now.hosts),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          OutlinedButton(
            key: const ValueKey('tool-access'),
            onPressed: saving ? null : () => _access(now),
            child: const Text('Change…'),
          ),
        ],
      ),
    ];
    if (tool.builtIn && tool.text == null) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 6, 22, 26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(tool.name, style: sheetTitleText),
            const SizedBox(height: 8),
            Text(about, style: mutedText),
            sheetLabel('What agents are told'),
            const SizedBox(height: 6),
            const Text(ToolRules.written, style: TextStyle(height: 1.5)),
            ...access,
          ],
        ),
      );
    }
    final text = _text.text.trim();
    final onText = _aboutText(problem);
    return AccountSheet(
      title: tool.name,
      text: about,
      problem: onText == null ? problem : null,
      button: 'Save with $deviceCheck',
      ready: text.isNotEmpty && text != tool.text,
      onSave: saving ? null : () => run(() => widget.onSave(text)),
      second: !tool.builtIn
          ? OutlinedButton(
              key: const ValueKey('tool-remove'),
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
            )
          : tool.textChanged
          ? OutlinedButton(
              key: const ValueKey('tool-original'),
              onPressed: saving ? null : () => run(() => widget.onSave(null)),
              child: const Text('Use original words'),
            )
          : null,
      children: [
        sheetLabel('What agents are told'),
        const SizedBox(height: 6),
        _TextField(
          controller: _text,
          problem: onText,
          onChanged: () => setState(() {}),
        ),
        ...access,
      ],
    );
  }
}

class _AddSheet extends StatefulWidget {
  const _AddSheet({required this.kind, required this.onSave});
  final ToolKind kind;
  final Future<String?> Function(AgentTool tool) onSave;

  @override
  State<_AddSheet> createState() => _AddSheetState();
}

class _AddSheetState extends State<_AddSheet> with SheetSaving {
  final _name = TextEditingController(), _command = TextEditingController();
  final _text = TextEditingController();

  @override
  void dispose() {
    for (final field in [_name, _command, _text]) {
      field.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final kind = widget.kind, tool = kind == ToolKind.tool;
    final onName =
        const {GroupRules.nameTooLong, GroupRules.badName}.contains(problem)
        ? problem
        : null;
    final onCommand = problem == ToolRules.badCommand ? problem : null;
    final onText = _aboutText(problem);
    return AccountSheet(
      title: ToolRules.add(kind),
      text: ToolRules.addText(kind),
      problem: (onName ?? onCommand ?? onText) == null ? problem : null,
      button: 'Save with $deviceCheck',
      ready: [
        _name,
        if (tool) _command,
        _text,
      ].every((field) => field.text.trim().isNotEmpty),
      onSave: saving
          ? null
          : () => run(
              () => widget.onSave(
                AgentTool.own(
                  kind: kind,
                  name: _name.text,
                  command: tool ? _command.text : null,
                  text: _text.text,
                ),
              ),
            ),
      children: [
        sheetLabel('Name'),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey('tool-name'),
          controller: _name,
          autofocus: true,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            hintText: ToolRules.nameHint(kind),
            errorText: onName,
            errorMaxLines: 3,
          ),
          onChanged: (_) => setState(() {}),
        ),
        if (tool) ...[
          sheetLabel('Command'),
          const SizedBox(height: 6),
          TextField(
            key: const ValueKey('tool-command'),
            controller: _command,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              hintText: ToolRules.commandHint,
              errorText: onCommand,
              errorMaxLines: 3,
            ),
            onChanged: (_) => setState(() {}),
          ),
        ],
        sheetLabel('What agents are told'),
        const SizedBox(height: 6),
        _TextField(
          controller: _text,
          hint: ToolRules.textHint(kind),
          problem: onText,
          onChanged: () => setState(() {}),
        ),
      ],
    );
  }
}
