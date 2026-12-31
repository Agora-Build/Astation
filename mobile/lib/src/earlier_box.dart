import 'package:flutter/material.dart';

import 'activity.dart';
import 'controller.dart';
import 'earlier.dart';
import 'models.dart';
import 'theme.dart';

String _time(BuildContext context, DateTime time) => activityTime(
  time,
  DateTime.now(),
  MaterialLocalizations.of(context),
  use24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
);

/// A quick swipe up or down in the box. A text that scrolls does that first,
/// so there a swipe only counts when it starts at that end of the text.
class BoxSwipe extends StatefulWidget {
  const BoxSwipe({
    super.key,
    required this.scroll,
    required this.onSwipe,
    required this.child,
  });
  final ScrollController scroll;
  final ValueChanged<bool>? onSwipe;
  final Widget child;

  @override
  State<BoxSwipe> createState() => _BoxSwipeState();
}

class _BoxSwipeState extends State<BoxSwipe> {
  PointerDownEvent? _from;
  bool _atStart = false, _atEnd = false;

  void _down(PointerDownEvent event) {
    _from = _from == null ? event : null;
    final text = widget.scroll.hasClients ? widget.scroll.position : null;
    _atStart = (text?.extentBefore ?? 0) < 1;
    _atEnd = (text?.extentAfter ?? 0) < 1;
  }

  void _up(PointerUpEvent event) {
    final from = _from;
    _from = null;
    if (from == null || from.pointer != event.pointer) return;
    final way = event.position - from.position;
    // A longer hold moves the cursor.
    final quick = event.timeStamp - from.timeStamp < kLongPress;
    if (!quick || way.dy.abs() < 24 || way.dy.abs() < way.dx.abs() * 2) return;
    final older = way.dy < 0;
    if (older ? _atEnd : _atStart) widget.onSwipe?.call(older);
  }

  static const kLongPress = Duration(milliseconds: 500);

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: _down,
    onPointerUp: _up,
    onPointerCancel: (_) => _from = null,
    child: widget.child,
  );
}

/// Which of the owner's last messages stands in the box.
class WalkLine extends StatelessWidget {
  const WalkLine(this.walk, {super.key, required this.onBack});
  final EarlierWalk walk;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 16, bottom: 2),
    child: Row(
      children: [
        Expanded(
          child: Text(
            'Your message ${walk.at + 1} of ${walk.messages.length} · '
            '${_time(context, walk.messages[walk.at].at)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12.5, color: AppColors.muted),
          ),
        ),
        IconButton(
          tooltip: 'Back to what you were writing',
          visualDensity: VisualDensity.compact,
          onPressed: onBack,
          icon: const Icon(
            Icons.close_rounded,
            size: 16,
            color: AppColors.muted,
          ),
        ),
      ],
    ),
  );
}

/// Astation's own commands that fit what is typed.
class CommandMenu extends StatelessWidget {
  const CommandMenu(this.commands, {super.key, required this.onPick});
  final List<ChatCommand> commands;
  final ValueChanged<ChatCommand> onPick;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Material(
      color: AppColors.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: AppColors.line),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final command in commands)
            InkWell(
              onTap: () => onPick(command),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    Text(
                      command.name,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        command.about,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: AppColors.muted),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

/// Shows the owner's messages or the chat's links. Answers with what goes in
/// the box, if anything.
Future<String?> showEarlier(
  BuildContext context, {
  required WorkspaceController controller,
  required AgentTarget target,
  required ChatCommand command,
}) => showModalBottomSheet<String>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: FractionallySizedBox(
      heightFactor: MediaQuery.viewInsetsOf(context).bottom > 0 ? 1 : .8,
      child: _EarlierSheet(controller, target, command),
    ),
  ),
);

/// The text to show for a message that has [wanted]: from a little before it,
/// where it stands far down.
String? foundIn(String text, String wanted) {
  wanted = wanted.trim();
  if (wanted.isEmpty) return text;
  final place = RegExp(
    RegExp.escape(wanted),
    caseSensitive: false,
    unicode: true,
  ).firstMatch(text)?.start;
  if (place == null) return null;
  if (place < 120) return text;
  final before = text.substring(0, place).characters;
  return '…${before.takeLast(40)}${text.substring(place)}';
}

class _EarlierSheet extends StatefulWidget {
  const _EarlierSheet(this.controller, this.target, this.command);
  final WorkspaceController controller;
  final AgentTarget target;
  final ChatCommand command;

  @override
  State<_EarlierSheet> createState() => _EarlierSheetState();
}

class _EarlierSheetState extends State<_EarlierSheet> {
  bool _all = false;
  final _wanted = TextEditingController();
  final _scroll = ScrollController();
  bool get _links => widget.command == ChatCommand.links;

  @override
  void dispose() {
    _wanted.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.command.about,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _links
                        ? 'Yours and the agent’s. Tap one to open it.'
                        : 'Tap one to put it in the message box.',
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: AppColors.muted,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Close',
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close_rounded, size: 20),
            ),
          ],
        ),
      ),
      const Divider(height: 1),
      Expanded(
        child: ListenableBuilder(
          listenable: Listenable.merge([
            widget.controller,
            widget.controller.earlier,
          ]),
          builder: (context, _) => _list(context),
        ),
      ),
    ],
  );

  /// Goes along with the list: with the keyboard open there is little room.
  Widget _choice() => Padding(
    padding: const EdgeInsets.fromLTRB(0, 12, 12, 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<bool>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: false, label: Text('This chat')),
            ButtonSegment(value: true, label: Text('All chats')),
          ],
          selected: {_all},
          onSelectionChanged: (picked) {
            setState(() => _all = picked.first);
            _scroll.jumpTo(0);
            if (_all) widget.controller.earlier.read();
          },
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('search-messages'),
          controller: _wanted,
          textInputAction: TextInputAction.search,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: 'Search your messages',
            prefixIcon: const Icon(Icons.search, size: 19),
            suffixIcon: _wanted.text.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Clear',
                    onPressed: () => setState(_wanted.clear),
                    icon: const Icon(Icons.cancel, size: 18),
                  ),
          ),
        ),
      ],
    ),
  );

  Widget _list(BuildContext context) {
    final earlier = widget.controller.earlier;
    final kept = [
      if (_links)
        for (final link in earlier.links(widget.target)) (link, link.text)
      else
        for (final message in earlier.messages(_all ? null : widget.target))
          if (foundIn(message.text, _wanted.text) case final text?)
            (message, text),
    ];
    final chat = widget.controller.conversation(widget.target);
    final more = !_all && chat != null && chat.earlier != EarlierMessages.none;
    final none = kept.isEmpty && !more;
    final rows = [
      if (!_links) _choice(),
      if (none)
        Padding(
          padding: const EdgeInsets.fromLTRB(0, 28, 12, 28),
          child: Text(
            _links
                ? 'No links yet.'
                : _wanted.text.trim().isEmpty
                ? 'No messages yet.'
                : 'No messages found.',
            textAlign: TextAlign.center,
            style: const TextStyle(color: AppColors.muted),
          ),
        ),
    ];
    return ListView.separated(
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(
        20,
        0,
        8,
        MediaQuery.paddingOf(context).bottom + 12,
      ),
      itemCount: rows.length + kept.length + (more ? 1 : 0),
      separatorBuilder: (_, index) => index < rows.length
          ? const SizedBox.shrink()
          : const Divider(height: 1),
      itemBuilder: (context, index) {
        if (index < rows.length) return rows[index];
        index -= rows.length;
        return index < kept.length
            ? _links
                  ? _link(context, kept[index].$1)
                  : _message(context, kept[index].$1, kept[index].$2)
            : OlderMessages(
                state: chat!.earlier,
                oldest: chat.messages.firstOrNull?.id,
                load: () => widget.controller.loadEarlier(widget.target),
              );
      },
    );
  }

  void _pick(Kept kept, [String? text]) {
    widget.controller.earlier.use(kept, widget.controller.now());
    Navigator.pop(context, text);
  }

  Widget _message(BuildContext context, Kept message, String text) => _row(
    context,
    text,
    lines: 3,
    below: [
      if (_all && message.chat.isNotEmpty) message.chat,
      _time(context, message.at),
    ].join(' · '),
    onTap: () => _pick(message, ChatCommand.asTyped(message.text)),
  );

  Widget _link(BuildContext context, Kept link) {
    final address = link.text.replaceFirst(RegExp('^https://'), '');
    return Row(
      children: [
        Expanded(
          child: _row(
            context,
            link.about ?? address,
            lines: 2,
            address: link.about == null ? null : address,
            below:
                '${switch (link.by) {
                  WrittenBy.you => 'You',
                  WrittenBy.agent => widget.controller.agent(widget.target)?.name ?? 'The agent',
                  WrittenBy.other => 'Another agent',
                }} · ${_time(context, link.at)}',
            onTap: () {
              _pick(link);
              widget.controller.openExternal(Uri.parse(link.text));
            },
          ),
        ),
        IconButton(
          tooltip: 'Put in Message',
          onPressed: () => _pick(link, link.text),
          icon: const Icon(
            Icons.keyboard_return_rounded,
            size: 20,
            color: AppColors.muted,
          ),
        ),
      ],
    );
  }

  Widget _row(
    BuildContext context,
    String text, {
    required int lines,
    String? address,
    required String below,
    required VoidCallback onTap,
  }) => InkWell(
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(0, 12, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            text,
            maxLines: lines,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 15,
              height: 1.4,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 3),
          for (final line in [?address, below])
            Text(
              line,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5, color: AppColors.muted),
            ),
        ],
      ),
    ),
  );
}

/// The chat's top row. The list builds it as the reader comes near, and it asks
/// for the page before [oldest] by itself; Retry shows only after a failure.
class OlderMessages extends StatefulWidget {
  const OlderMessages({
    super.key,
    required this.state,
    required this.oldest,
    required this.load,
  });
  final EarlierMessages state;
  final String? oldest;
  final Future<bool> Function() load;

  @override
  State<OlderMessages> createState() => _OlderMessagesState();
}

class _OlderMessagesState extends State<OlderMessages> {
  bool asked = false;
  bool refused = false;

  @override
  void initState() {
    super.initState();
    _next();
  }

  @override
  void didUpdateWidget(OlderMessages old) {
    super.didUpdateWidget(old);
    if (widget.state != EarlierMessages.available ||
        widget.oldest != old.oldest) {
      asked = refused = false;
    }
    _next();
  }

  void _next() {
    if (asked || widget.state != EarlierMessages.available) return;
    // A page that just came may have moved this row out of reach.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !asked) _load();
    });
  }

  Future<void> _load() async {
    asked = true;
    if (refused) setState(() => refused = false);
    final loaded = await widget.load();
    if (mounted && !loaded) setState(() => refused = true);
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Center(
      child: refused || widget.state == EarlierMessages.failed
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Flexible(
                  child: Text(
                    "Couldn't load older messages.",
                    style: TextStyle(fontSize: 13, color: AppColors.muted),
                  ),
                ),
                TextButton(onPressed: _load, child: const Text('Retry')),
              ],
            )
          : const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                semanticsLabel: 'Loading older messages',
              ),
            ),
    ),
  );
}
