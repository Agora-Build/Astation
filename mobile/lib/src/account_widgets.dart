import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'controller.dart';
import 'keyboard.dart';
import 'models.dart';
import 'reveal.dart';
import 'theme.dart';

const mutedText = TextStyle(color: AppColors.muted, fontSize: 13, height: 1.5);
const smallText = TextStyle(color: AppColors.muted, fontSize: 12);
const sheetTitleText = TextStyle(fontSize: 22, fontWeight: FontWeight.w500);

/// What a save says when what it was based on changed meanwhile. The page
/// has read it again; a sheet closes, as its fields are of the old state.
const changedElsewhere =
    'This changed on another device. Check it and try again.';

/// What a save button calls the device's check.
String get deviceCheck =>
    defaultTargetPlatform == TargetPlatform.iOS ? 'Face ID' : 'fingerprint';

/// Where a button or a line is only that.
String get deviceCheckTitle =>
    '${deviceCheck[0].toUpperCase()}${deviceCheck.substring(1)}';

/// A page under Account, below its back link. Android's Back does the same as
/// the link, once a chat open beside the page is closed. Each [page] of it
/// opens at its top.
class AccountPage extends StatelessWidget {
  const AccountPage({
    super.key,
    required this.controller,
    required this.backKey,
    required this.back,
    required this.onBack,
    this.page,
    required this.children,
  });
  final WorkspaceController controller;
  final Key backKey;

  /// The page [onBack] opens.
  final String back;
  final VoidCallback onBack;
  final String? page;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final chat = controller.selected != null;
    return PopScope(
      canPop: chat,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !chat) onBack();
      },
      child: RevealNewContent(
        key: ValueKey(page),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  key: backKey,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsetsDirectional.only(end: 12),
                  ),
                  onPressed: onBack,
                  icon: const Icon(Icons.chevron_left),
                  label: Text(back),
                ),
              ),
              ...children,
            ],
          ),
        ),
      ),
    );
  }
}

/// Still the manager and account [reviewed] was read on.
bool managesAccount(
  WorkspaceController controller,
  WorkspaceSnapshot reviewed,
) =>
    controller.snapshot?.managesDeviceList == true &&
    onAccount(controller, reviewed);

/// Still the phone and account [reviewed] was read on, a manager or not.
bool onAccount(WorkspaceController controller, WorkspaceSnapshot reviewed) {
  final state = controller.snapshot;
  return controller.foreground &&
      state != null &&
      state.enrolled &&
      state.context == reviewed.context &&
      state.deviceId == reviewed.deviceId &&
      state.account?.id == reviewed.account?.id &&
      state.deviceListGenesis == reviewed.deviceListGenesis;
}

/// What a manager reads of the account while a page shows it, such as the
/// hosts' locks.
class ManagerScope<T extends ChangeNotifier> extends StatefulWidget {
  const ManagerScope({
    super.key,
    required this.controller,
    required this.open,
    required this.read,
    required this.builder,
  });
  final WorkspaceController controller;

  /// Makes it for the manager's state it is read on.
  final T Function(WorkspaceSnapshot reviewed) open;
  final Future<void> Function(T value) read;

  /// Null on a device that doesn't manage the account.
  final Widget Function(BuildContext context, T? value) builder;

  @override
  State<ManagerScope<T>> createState() => _ManagerScopeState<T>();
}

class _ManagerScopeState<T extends ChangeNotifier>
    extends State<ManagerScope<T>> {
  ({T value, WorkspaceSnapshot reviewed})? _open;

  /// What it was last read on.
  (int, String)? _read;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_left);
    _follow();
  }

  /// No frame is built while the app is away, so the controller says it left.
  void _left() {
    if (!widget.controller.foreground) _read = null;
  }

  @override
  void didUpdateWidget(ManagerScope<T> old) {
    super.didUpdateWidget(old);
    _follow();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_left);
    _open?.value.dispose();
    super.dispose();
  }

  /// Reads it when it first shows, when the phone says it may have changed,
  /// and when the app is back. While the app is away it stays, for the sheets
  /// that use it.
  void _follow() {
    final controller = widget.controller, state = controller.snapshot;
    if (!controller.foreground) return;
    if (_open case final open?
        when !managesAccount(controller, open.reviewed)) {
      open.value.dispose();
      _open = _read = null;
    }
    if (state?.account == null || !managesAccount(controller, state!)) return;
    final open = _open ??= (
      value: widget.open(state)..addListener(_show),
      reviewed: state,
    );
    final now = (
      state.lockRevision,
      [for (final host in state.hosts) host.id].join(' '),
    );
    if (now == _read) return;
    _read = now;
    unawaited(widget.read(open.value));
  }

  void _show() => setState(() {});

  @override
  Widget build(BuildContext context) => widget.builder(context, _open?.value);
}

/// A section's label and line, as [SectionLabel] draws them, with Change at
/// the end of the line.
class AccountSection extends StatelessWidget {
  const AccountSection(
    this.text, {
    super.key,
    required this.button,
    required this.onChange,
    this.changeable = true,
  });
  final String text;
  final Key button;

  /// Whether this phone may change it at all; the button is gone if not.
  final bool changeable;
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
        if (changeable)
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
          )
        else
          const SizedBox(height: 44),
      ],
    ),
  );
}

/// Rows in one card with a line between them, or [empty] when there are none.
class AccountCard extends StatelessWidget {
  const AccountCard({super.key, required this.rows, this.empty});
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
            child: Text(empty ?? '', style: mutedText),
          ),
        for (final (index, row) in rows.indexed) ...[
          if (index > 0) const Divider(height: 1),
          row,
        ],
      ],
    ),
  );
}

class AccountRow extends StatelessWidget {
  const AccountRow({
    super.key,
    required this.title,
    required this.sub,
    this.lines,
    this.note,
    this.leading,
    this.dot,
    this.pills = const [],
    this.trailing,
    this.onTap,
    this.wrap = false,
    this.wrapTitle = false,
  });
  final String title, sub;

  /// The most lines [sub] takes when it wraps.
  final int? lines;

  /// A line of its own under [sub].
  final String? note;
  final Widget? leading;

  /// Shown before [sub], on its line.
  final Widget? dot;

  /// Shown after the title.
  final List<Widget> pills;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// [sub] is a sentence, which may take more than one line.
  final bool wrap;

  /// So is [title].
  final bool wrapTitle;

  @override
  Widget build(BuildContext context) {
    final name = Text(
      title,
      maxLines: wrapTitle ? null : 1,
      overflow: wrapTitle ? null : TextOverflow.ellipsis,
      style: const TextStyle(fontWeight: FontWeight.w600),
    );
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 60),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            children: [
              if (leading != null) ...[leading!, const SizedBox(width: 12)],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (pills.isEmpty)
                      name
                    else
                      Wrap(
                        spacing: 6,
                        runSpacing: 2,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [name, ...pills],
                      ),
                    if (sub.isNotEmpty)
                      Text.rich(
                        TextSpan(
                          children: [
                            if (dot != null)
                              WidgetSpan(
                                alignment: PlaceholderAlignment.middle,
                                child: Padding(
                                  padding: const EdgeInsetsDirectional.only(
                                    end: 6,
                                  ),
                                  child: dot,
                                ),
                              ),
                            TextSpan(text: sub),
                          ],
                        ),
                        maxLines: wrap ? lines : 1,
                        overflow: wrap && lines == null
                            ? null
                            : TextOverflow.ellipsis,
                        style: smallText,
                      ),
                    if (note case final note?) Text(note, style: smallText),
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
}

/// A row's switch, which says what it is for with [label].
class RowSwitch extends StatelessWidget {
  const RowSwitch({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
  });
  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => Semantics(
    label: label,
    child: CupertinoSwitch(
      value: value,
      activeTrackColor: AppColors.deep,
      onChanged: onChanged,
    ),
  );
}

/// A section's round "+", at the end of its [SectionLabel].
class AddButton extends StatelessWidget {
  const AddButton({super.key, required this.tooltip, required this.onPressed});
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Transform.translate(
    // Its edge, not that of the larger area that takes the tap, ends the line.
    offset: const Offset(4, 0),
    child: IconButton(
      tooltip: tooltip,
      style: IconButton.styleFrom(
        backgroundColor: AppColors.surface,
        foregroundColor: AppColors.ink,
        side: const BorderSide(color: AppColors.line),
      ),
      onPressed: onPressed,
      icon: const Icon(Icons.add, size: 18),
    ),
  );
}

/// A page whose switches save at once. One shows its new state right away,
/// and goes back when the save fails.
mixin SwitchSaving<T extends StatefulWidget> on State<T> {
  final _turned = <String, bool>{};
  Future<void> _saves = Future.value();

  bool switched(String id, bool saved) => _turned[id] ?? saved;

  /// The page's saves run one after another, each over what the one before it
  /// left. [save] gives null once saved, else why not, and never throws.
  Future<String?> inTurn(Future<String?> Function() save) {
    final turn = _saves.then((_) => save());
    _saves = turn;
    return turn;
  }

  Future<String?> turn(
    String id,
    bool on,
    Future<String?> Function() save,
  ) async {
    setState(() => _turned[id] = on);
    final failure = await inTurn(save);
    if (mounted) {
      setState(() {
        if (_turned[id] == on) _turned.remove(id);
      });
    }
    return failure;
  }
}

/// "Default" on a row, or a quieter one when [plain].
class AccountPill extends StatelessWidget {
  const AccountPill(this.text, {super.key, this.plain = false});
  final String text;
  final bool plain;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
    decoration: BoxDecoration(
      color: plain ? const Color(0xFFEFEEE8) : AppColors.sage,
      borderRadius: BorderRadius.circular(9),
    ),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: plain ? AppColors.muted : AppColors.deep,
      ),
    ),
  );
}

/// A sheet's layout: its title, what it says, its fields, why it didn't save,
/// then the saving button and Cancel.
class AccountSheet extends StatelessWidget {
  const AccountSheet({
    super.key,
    required this.title,
    this.text,
    this.children = const [],
    required this.problem,
    required this.button,
    required this.onSave,
    this.ready = true,
    this.destructive = false,
    this.outlined = false,
    this.second,
  });
  final String title, button;
  final String? text, problem;
  final List<Widget> children;
  final bool destructive;

  /// The saving button is outlined: the sheet's first step is among
  /// [children].
  final bool outlined;

  /// A second button, between the saving one and Cancel.
  final Widget? second;

  /// Null while a save runs. The sheet stays open until it ends.
  final VoidCallback? onSave;

  /// The fields have what a save needs.
  final bool ready;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: onSave != null,
    child: RevealNewContent(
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
            Text(title, style: sheetTitleText),
            if (text != null) ...[
              const SizedBox(height: 8),
              Text(text!, style: mutedText),
            ],
            ...children,
            if (problem != null) ...[
              const SizedBox(height: 10),
              Text(
                problem!,
                key: const ValueKey('sheet-problem'),
                style: const TextStyle(color: AppColors.amber, fontSize: 13),
              ),
            ],
            const SizedBox(height: 14),
            if (outlined)
              OutlinedButton(
                key: const ValueKey('sheet-save'),
                onPressed: ready ? onSave : null,
                child: Text(button),
              )
            else
              FilledButton(
                key: const ValueKey('sheet-save'),
                style: destructive
                    ? FilledButton.styleFrom(
                        backgroundColor: Theme.of(context).colorScheme.error,
                      )
                    : null,
                onPressed: ready ? onSave : null,
                child: Text(button),
              ),
            if (second != null) ...[const SizedBox(height: 10), second!],
            TextButton(
              key: const ValueKey('sheet-cancel'),
              onPressed: onSave == null
                  ? null
                  : () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    ),
  );
}

/// A sheet that saves: a refusal or a failure stays on it, and a save closes
/// it. Nothing else closes it while the save runs.
mixin SheetSaving<T extends StatefulWidget> on State<T> {
  String? problem;
  bool saving = false;

  /// An edit may put right what the last save was refused for.
  @override
  void setState(VoidCallback fn) => super.setState(() {
    problem = null;
    fn();
  });

  /// [change] gives null once saved, else why not.
  Future<void> run(Future<String?> Function() change) async {
    // Before Face ID comes over it.
    closeKeyboard();
    setState(() => saving = true);
    // A drag closes a sheet past its PopScope, so no touch gets through
    // until the save ends.
    final shield = OverlayEntry(
      builder: (_) => const AbsorbPointer(child: SizedBox.expand()),
    );
    Overlay.of(context, rootOverlay: true).insert(shield);
    final String? failure;
    try {
      failure = await change();
    } finally {
      shield
        ..remove()
        ..dispose();
    }
    if (!mounted) return;
    if (failure == null || failure == changedElsewhere) {
      Navigator.pop(context, failure == null);
    } else {
      setState(() {
        saving = false;
        problem = failure;
      });
    }
  }
}

/// A sheet with nothing to fill in: what the change does, and its button.
class ConfirmSheet extends StatefulWidget {
  const ConfirmSheet({
    super.key,
    required this.title,
    required this.text,
    required this.button,
    required this.onSave,
    this.destructive = false,
    this.children = const [],
  });
  final String title, text, button;
  final bool destructive;

  /// Shown under [text].
  final List<Widget> children;
  final Future<String?> Function() onSave;

  @override
  State<ConfirmSheet> createState() => _ConfirmSheetState();
}

class _ConfirmSheetState extends State<ConfirmSheet> with SheetSaving {
  @override
  Widget build(BuildContext context) => AccountSheet(
    title: widget.title,
    text: widget.text,
    problem: problem,
    button: widget.button,
    destructive: widget.destructive,
    onSave: saving ? null : () => run(widget.onSave),
    children: widget.children,
  );
}

Widget sheetLabel(String text) => Padding(
  padding: const EdgeInsets.only(top: 16),
  child: Text(text, style: const TextStyle(fontWeight: FontWeight.w600)),
);

class SheetTick extends StatelessWidget {
  const SheetTick({
    super.key,
    required this.title,
    required this.sub,
    required this.value,
    required this.onChanged,
  });
  final String title, sub;

  /// Null draws a dash: only some of what it stands for is ticked.
  final bool? value;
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
    subtitle: sub.isEmpty ? null : Text(sub, style: smallText),
    tristate: value == null,
    value: value,
    onChanged: onChanged == null ? null : (on) => onChanged!(on == true),
  );
}
