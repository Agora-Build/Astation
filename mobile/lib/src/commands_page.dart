import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'account_widgets.dart';
import 'agent_auth.dart';
import 'chat.dart';
import 'commands.dart';
import 'controller.dart';
import 'line_icon.dart';
import 'models.dart';
import 'talk.dart';
import 'theme.dart';

const _mono = TextStyle(fontFamily: 'PlexMono', fontSize: 12, height: 1.5);
const _line = BorderSide(color: AppColors.line);
const _corner = Radius.circular(11);

/// An agent's CMD tab: the last commands that ran in its folder, with their
/// output.
class CommandThread extends StatefulWidget {
  const CommandThread({
    super.key,
    required this.controller,
    required this.target,
  });
  final WorkspaceController controller;
  final AgentTarget target;

  @override
  State<CommandThread> createState() => _CommandThreadState();
}

class _CommandThreadState extends State<CommandThread> {
  late final commands = widget.controller.commands;

  @override
  void initState() {
    super.initState();
    commands.show(widget.target, by: this);
  }

  @override
  void dispose() {
    commands.hide(by: this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: commands,
    builder: (context, _) => ChatTimeline(
      above: TalkPill.room(context, widget.controller),
      children: [
        for (final run in commands.page?.runs ?? const <CommandRun>[]) ...[
          CommandTitle(
            key: ValueKey(('command', run.id)),
            run: run,
            device: commands.deviceName(run.device),
            onAppear: () => commands.appeared(run.id),
          ),
          if (commands.output(run.id) case final output?)
            for (final (index, piece) in output.pieces.indexed)
              _Output(
                piece.text,
                key: ValueKey(('output', run.id, index)),
                isGap: piece.isGap,
                first: index == 0,
                last: index + 1 == output.pieces.length,
              ),
          _CommandEnd(
            key: ValueKey(('command-end', run.id)),
            run: run,
            ready: commands.of(widget.target.host).ready,
            onStop: () => commands.stop(run.id),
            onSend: () => commands.sendToAgent(widget.target, run.id),
            text: () => commands.text(widget.target, run.id),
          ),
        ],
      ],
    ),
  );
}

/// The top of a run's card. The card is several rows of the list, as its output
/// can be long.
class CommandTitle extends StatefulWidget {
  const CommandTitle({
    super.key,
    required this.run,
    required this.device,
    required this.onAppear,
  });
  final CommandRun run;

  /// Another device that ran it.
  final String? device;
  final VoidCallback onAppear;

  @override
  State<CommandTitle> createState() => _CommandTitleState();
}

class _CommandTitleState extends State<CommandTitle> {
  @override
  void initState() {
    super.initState();
    widget.onAppear();
  }

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: const BoxDecoration(
      color: AppColors.paper,
      border: Border(top: _line, left: _line, right: _line),
      borderRadius: BorderRadius.vertical(top: _corner),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Expanded(
          child: Text(
            '\$ ${widget.run.text}',
            style: _mono.copyWith(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
        ),
        const SizedBox(width: 10),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 170),
          child: Text(
            [
              if (widget.device case final device?) 'from $device',
              widget.run.state,
            ].join(' · '),
            textAlign: TextAlign.end,
            style: smallText.copyWith(
              color: widget.run.failed
                  ? Theme.of(context).colorScheme.error
                  : null,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    ),
  );
}

class _Output extends StatelessWidget {
  const _Output(
    this.text, {
    super.key,
    required this.isGap,
    required this.first,
    required this.last,
  });
  final String text;
  final bool isGap, first, last;

  @override
  Widget build(BuildContext context) => Container(
    padding: EdgeInsets.fromLTRB(12, first ? 9 : 0, 12, last ? 9 : 0),
    decoration: BoxDecoration(
      border: Border(
        top: first ? _line : BorderSide.none,
        left: _line,
        right: _line,
      ),
    ),
    child: SelectionArea(
      child: Text(
        text,
        style: isGap ? _mono.copyWith(color: AppColors.muted) : _mono,
      ),
    ),
  );
}

/// The end of a run's card: what one can do with it.
class _CommandEnd extends StatefulWidget {
  const _CommandEnd({
    super.key,
    required this.run,
    required this.ready,
    required this.onStop,
    required this.onSend,
    required this.text,
  });
  final CommandRun run;

  /// The host is connected.
  final bool ready;
  final VoidCallback onStop, onSend;
  final Future<String?> Function() text;

  @override
  State<_CommandEnd> createState() => _CommandEndState();
}

class _CommandEndState extends State<_CommandEnd> {
  Timer? _copied;

  @override
  void dispose() {
    _copied?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    final text = await widget.text();
    if (text == null) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _copied?.cancel();
    setState(() {
      _copied = Timer(
        const Duration(seconds: 2),
        () => setState(() => _copied = null),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final run = widget.run;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: const BoxDecoration(
        border: Border.fromBorderSide(_line),
        borderRadius: BorderRadius.vertical(bottom: _corner),
      ),
      child: Row(
        children: [
          if (run.running)
            _button(
              'Stop',
              widget.ready && !run.stopping ? widget.onStop : null,
            )
          else ...[
            _button('Send to Agent', run.read ? widget.onSend : null),
            _button(
              _copied == null ? 'Copy' : 'Copied',
              run.read ? _copy : null,
            ),
          ],
        ],
      ),
    );
  }

  Widget _button(String label, VoidCallback? onPressed) => TextButton(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: AppColors.muted,
      disabledForegroundColor: AppColors.muted.withValues(alpha: .5),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      minimumSize: const Size(0, 36),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: const TextStyle(
        fontFamily: 'PlexSans',
        fontSize: 12.5,
        fontWeight: FontWeight.w400,
      ),
    ),
    child: Text(label),
  );
}

/// Where the owner types the next command.
class CommandBox extends StatefulWidget {
  const CommandBox({
    super.key,
    required this.controller,
    required this.target,
    this.talk,
  });
  final WorkspaceController controller;
  final AgentTarget target;

  /// Opens the discussion that is on.
  final Widget? talk;

  @override
  State<CommandBox> createState() => _CommandBoxState();
}

class _CommandBoxState extends State<CommandBox> {
  late final commands = widget.controller.commands;
  final _text = TextEditingController();
  final _typing = FocusNode();

  @override
  void initState() {
    super.initState();
    commands.addListener(_follow);
    _follow();
  }

  @override
  void dispose() {
    commands.removeListener(_follow);
    _text.dispose();
    _typing.dispose();
    super.dispose();
  }

  void _follow() {
    final draft = commands.draft;
    if (draft == null || draft == _text.text) return;
    _text.value = TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
  }

  Future<void> _run() async {
    _typing.unfocus();
    final asked = await commands.ask(widget.target.host, widget.target);
    if (asked == null || !mounted) return;
    await showCommandQuestion(
      context,
      widget.controller,
      asked,
      target: widget.target,
    );
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(
      12,
      6,
      12,
      10 + MediaQuery.viewInsetsOf(context).bottom,
    ),
    child: ListenableBuilder(
      listenable: commands,
      builder: (context, _) {
        final page = commands.page;
        final host = widget.controller.hostName(widget.target.host);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            MessageBox(
              fieldKey: const ValueKey('command-composer'),
              controller: _text,
              focusNode: _typing,
              hint: 'Command on $host',
              isCommand: true,
              enabled: page?.sending != true,
              onChanged: commands.type,
              leading: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12.8, 8, 12.8),
                child: ExcludeSemantics(
                  child: Text(
                    '\$',
                    style: MessageBox.command.copyWith(color: AppColors.muted),
                  ),
                ),
              ),
              buttons: (_) => [
                ?widget.talk,
                sendButton(
                  key: const ValueKey('run-command'),
                  tooltip: 'Run',
                  icon: Icons.play_arrow_outlined,
                  onPressed: page?.canRun == true ? _run : null,
                ),
              ],
            ),
            if (page?.hint case final hint?)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
                child: Text(
                  hint,
                  key: const ValueKey('command-hint'),
                  style: smallText,
                ),
              ),
          ],
        );
      },
    ),
  );
}

const integrationsRunToo =
    'Integrations with all five permissions can then also run commands with ! '
    'in a chat, without asking you each time.';

/// The host's switch. Only a manager has it, and only while the host says
/// whether commands are on.
class RunCommandsRow extends StatelessWidget {
  const RunCommandsRow({
    super.key,
    required this.controller,
    required this.host,
  });
  final WorkspaceController controller;
  final String host;

  Future<void> _turn(BuildContext context, bool on) async {
    final commands = controller.commands;
    if (!on) return commands.turnOff(host);
    final asked = await commands.ask(host);
    if (asked == null || !context.mounted) return;
    await showCommandQuestion(context, controller, asked);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller.commands.switches,
    builder: (context, _, _) {
      final state = controller.commands.of(host);
      if (!state.ready || !state.manages) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AccountRow(
            title: 'Run Commands',
            sub:
                'Adds a CMD tab to this host’s agents. Each command you run asks for '
                '${Theme.of(context).platform == TargetPlatform.iOS ? '' : 'your '}'
                '$deviceCheck. $integrationsRunToo',
            wrap: true,
            trailing: RowSwitch(
              key: const ValueKey('run-commands'),
              label: 'Run Commands',
              value: state.on == true,
              onChanged: state.changing ? null : (on) => _turn(context, on),
            ),
          ),
          if (state.note case final note?)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                note,
                key: const ValueKey('run-commands-note'),
                style: smallText.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
        ],
      );
    },
  );
}

/// The owner reads here what is signed: a command as a whole, or that commands
/// are turned on. It goes when the question is answered, or no longer there.
/// [inChat]: the agent runs it, not the host.
Future<void> showCommandQuestion(
  BuildContext context,
  WorkspaceController controller,
  CommandQuestion asked, {
  AgentTarget? target,
  bool inChat = false,
}) async {
  await showDialog<void>(
    context: context,
    builder: (_) => _CommandQuestion(
      controller: controller,
      asked: asked,
      target: target,
      inChat: inChat,
    ),
  );
  controller.commands.cancel(asked);
}

class _CommandQuestion extends StatefulWidget {
  const _CommandQuestion({
    required this.controller,
    required this.asked,
    required this.target,
    required this.inChat,
  });
  final WorkspaceController controller;
  final CommandQuestion asked;
  final AgentTarget? target;
  final bool inChat;

  @override
  State<_CommandQuestion> createState() => _CommandQuestionState();
}

class _CommandQuestionState extends State<_CommandQuestion> {
  late final commands = widget.controller.commands;
  final _scroll = ScrollController();
  bool _fits = true;

  @override
  void initState() {
    super.initState();
    commands.addListener(_look);
    WidgetsBinding.instance.addPostFrameCallback((_) => _look());
  }

  @override
  void dispose() {
    commands.removeListener(_look);
    _scroll.dispose();
    super.dispose();
  }

  void _look() {
    if (!mounted) return;
    if (commands.question?.id == widget.asked.id) return setState(() {});
    commands.removeListener(_look);
    final page = ModalRoute.of(context)!;
    if (page.isActive) Navigator.of(context).removeRoute(page);
  }

  bool _measured(ScrollMetricsNotification notification) {
    final fits = notification.metrics.maxScrollExtent == 0;
    if (fits != _fits) setState(() => _fits = fits);
    return false;
  }

  /// Several lines have a number each, so that a wrapped line can't pass for a
  /// new one, nor a new one for the end of a comment.
  Widget _line(List<String> lines, int index, bool long) {
    final line = Text(
      lines[index],
      // As a shell reads it, whatever is written.
      textDirection: TextDirection.ltr,
      textAlign: long ? TextAlign.left : TextAlign.center,
      style: _mono,
    );
    if (lines.length == 1) return line;
    final number = '${index + 1}'.padLeft('${lines.length}'.length);
    return Row(
      textDirection: TextDirection.ltr,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('$number  ', style: _mono.copyWith(color: AppColors.muted)),
        Expanded(child: line),
      ],
    );
  }

  /// What else the owner should know of it.
  String? get _note {
    if (widget.asked.text == null) return integrationsRunToo;
    if (!widget.inChat) return null;
    final agent = providerName(
      widget.controller.agent(widget.target)?.provider ?? '',
    );
    return agent == 'Codex'
        ? 'Codex runs it. It keeps the output for your next message.'
        : '$agent runs it and reads the output.';
  }

  @override
  Widget build(BuildContext context) {
    final asked = widget.asked, text = asked.text;
    final lines = text?.split('\n') ?? const <String>[];
    final host = widget.controller.hostName(asked.host);
    final confirming = commands.question?.confirming == true;
    final long = text != null && (text.length > 60 || text.contains('\n'));
    return PopScope(
      canPop: !confirming,
      child: Dialog(
        backgroundColor: AppColors.surface,
        insetPadding: const EdgeInsets.all(24),
        constraints: BoxConstraints.tightFor(width: long ? 480 : 270),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: SizedBox.square(
                  dimension: 40,
                  child: Theme.of(context).platform == TargetPlatform.iOS
                      ? CustomPaint(
                          painter: LineIcon(
                            LineIcon.face,
                            color: Theme.of(context).colorScheme.error,
                            width: 1.4,
                          ),
                        )
                      : Icon(
                          Icons.fingerprint,
                          size: 40,
                          color: Theme.of(context).colorScheme.error,
                        ),
                ),
              ),
              const SizedBox(height: 9),
              Text(
                text == null
                    ? 'Let Astation run commands on $host?'
                    : 'Run this on $host?',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (text != null) ...[
                const SizedBox(height: 9),
                Flexible(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: AppColors.sage,
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: NotificationListener<ScrollMetricsNotification>(
                      onNotification: _measured,
                      child: Scrollbar(
                        controller: _scroll,
                        thumbVisibility: true,
                        child: ListView.builder(
                          key: const ValueKey('command-asked'),
                          controller: _scroll,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 7,
                          ),
                          // More never fit, and measuring them all takes long.
                          shrinkWrap: lines.length <= 40,
                          itemCount: lines.length,
                          itemBuilder: (_, index) => _line(lines, index, long),
                        ),
                      ),
                    ),
                  ),
                ),
                if (!_fits)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      asked.length ?? '',
                      key: const ValueKey('command-length'),
                      textAlign: TextAlign.center,
                      style: smallText,
                    ),
                  ),
              ],
              if (_note case final note?)
                Padding(
                  padding: const EdgeInsets.only(top: 9),
                  child: Text(
                    note,
                    key: const ValueKey('command-note'),
                    textAlign: TextAlign.center,
                    style: smallText,
                  ),
                ),
              const SizedBox(height: 16),
              FilledButton(
                key: const ValueKey('confirm-command'),
                onPressed: confirming
                    ? null
                    : () => commands.confirm(asked, target: widget.target),
                child: Text(deviceCheckTitle),
              ),
              const SizedBox(height: 7),
              OutlinedButton(
                key: const ValueKey('cancel-command'),
                onPressed: confirming ? null : () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
