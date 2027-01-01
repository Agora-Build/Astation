import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'activity.dart';
import 'canvas.dart' show Author, ChatCanvas;
import 'canvas_card.dart';
import 'canvas_page.dart';
import 'controller.dart';
import 'discussion.dart';
import 'earlier_talks.dart';
import 'line_icon.dart';
import 'models.dart';
import 'reveal.dart';
import 'session_page.dart';
import 'shared_canvas.dart';
import 'theme.dart';
import 'voice_box.dart';

/// Starts a discussion about [target]'s chat. The one that runs comes back at
/// its own chat instead.
Future<void> showTalk(
  BuildContext context,
  WorkspaceController controller, [
  AgentTarget? target,
]) async {
  // The voice AI may draw before the owner opens the canvas.
  final talk = controller.talk..paper = paperHeight(context);
  // [context] may go with its page.
  final navigator = Navigator.of(context);
  if (target == null || talk.running.value) {
    navigator.popUntil((page) => page.isFirst);
  } else {
    unawaited(talk.open(target));
  }
  if (talk.page == null || talk.shown) return;
  talk.show();
  await _showSheet(navigator.context, _TalkPanel(controller));
  // The owner closed it: pulled down, or tapped beside it.
  if (talk.shown) talk.hide();
}

/// The earlier discussions about [target]'s chat. Nothing starts.
Future<void> showEarlierTalks(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target,
) async {
  await controller.earlier.read(target);
  if (!context.mounted) return;
  await _showSheet(context, _EarlierTalks(controller, target));
}

Future<void> _showSheet(BuildContext context, Widget panel) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: false,
      builder: (_) => panel,
    );

/// What it does now.
String _doing(Discussion talk) =>
    switch (talk.state?.activity ?? TalkActivity.starting) {
      TalkActivity.starting => 'Starting…',
      TalkActivity.muted => 'Muted',
      TalkActivity.ending => 'Ending…',
      _ when _waits(talk.state) => 'Waiting for you',
      TalkActivity.listening => 'Listening',
      TalkActivity.speaking => 'Speaking',
      TalkActivity.drawing => 'Drawing',
      TalkActivity.asking => 'Asking ${talk.agent}',
      TalkActivity.confirming => 'Say “send it”',
      TalkActivity.talking => 'Talking',
    };

/// The owner is asked whether the voice AI may read a chat.
bool _waits(TalkState? state) =>
    state?.entries.any((entry) => entry.kind == TalkEntryKind.allow) == true;

/// The sound wave in the message box. It has the accent colour while a
/// discussion is [running], and brings that one back.
class TalkButton extends StatelessWidget {
  const TalkButton({
    super.key,
    required this.running,
    this.onPressed,
    this.onEarlier,
  });
  final bool running;
  final VoidCallback? onPressed;

  /// Held, it shows the earlier discussions. While one runs that is a tap.
  final VoidCallback? onEarlier;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: Semantics(
      customSemanticsActions: {
        if (!running && onEarlier != null)
          const CustomSemanticsAction(label: 'Earlier discussions'): onEarlier!,
      },
      child: RawGestureDetector(
        excludeFromSemantics: true,
        gestures: {
          LongPressGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(
                  duration: const Duration(milliseconds: 450),
                ),
                (hold) => hold.onLongPress = running ? onPressed : onEarlier,
              ),
        },
        child: TooltipTheme(
          // Its name doesn't come instead.
          data: const TooltipThemeData(triggerMode: TooltipTriggerMode.manual),
          child: IconButton.filled(
            key: const ValueKey('discussion'),
            tooltip: 'Real-time discussion',
            onPressed: onPressed,
            style: IconButton.styleFrom(
              backgroundColor: running ? AppColors.deep : AppColors.sage,
              foregroundColor: running ? Colors.white : AppColors.ink,
              disabledBackgroundColor: AppColors.sage,
              disabledForegroundColor: AppColors.muted,
              minimumSize: const Size(40, 40),
              fixedSize: const Size(40, 40),
            ),
            icon: const Icon(Icons.graphic_eq_rounded, size: 20),
          ),
        ),
      ),
    ),
  );
}

class _TalkPanel extends StatefulWidget {
  const _TalkPanel(this.controller);
  final WorkspaceController controller;
  @override
  State<_TalkPanel> createState() => _TalkPanelState();
}

class _TalkPanelState extends State<_TalkPanel> {
  Discussion get _talk => widget.controller.talk;
  // Also what stands there while the panel slides away.
  late Widget _page = _content();

  @override
  void initState() {
    super.initState();
    _talk.addListener(_changed);
  }

  @override
  void dispose() {
    _talk.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (_talk.shown) return setState(() => _page = _content());
    // The menu of the chats goes with it, and the question for the screen.
    final panel = ModalRoute.of(context);
    Navigator.popUntil(
      context,
      (route) => route is! PopupRoute || route == panel,
    );
    // Not when it is on its way down: that would close the chat.
    if (ModalRoute.isCurrentOf(context) == true) Navigator.pop(context);
  }

  Widget _content() => switch (_talk.page) {
    TalkPage.checking || null => const Center(
      child: SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
    ),
    TalkPage.ask => _Ask(_talk),
    TalkPage.refused => _Reason(_talk.refusal),
    TalkPage.talk => _Live(
      widget.controller,
      _talk.state,
      _talk.loaded?.rounds ?? const [],
    ),
  };

  @override
  Widget build(BuildContext context) => _Panel(
    title: 'Real-time discussion',
    hint: 'In any language. The agents don’t hear it.',
    shrinks: _talk.running.value,
    onClose: _talk.running.value ? _talk.shrink : _talk.close,
    row: _page is _Live ? _ChatRow(_talk) : null,
    child: _page,
  );
}

/// The earlier discussions about a chat, word for word.
class _EarlierTalks extends StatefulWidget {
  const _EarlierTalks(this.controller, this.target);
  final WorkspaceController controller;
  final AgentTarget target;
  @override
  State<_EarlierTalks> createState() => _EarlierTalksState();
}

class _EarlierTalksState extends State<_EarlierTalks> {
  late final _loaded = LoadedRounds(
    widget.controller.earlier.talks(widget.target),
  );
  late final _chat = widget.controller.agent(widget.target)?.name;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _Panel(
    title: 'Earlier discussions',
    hint: 'What you and the voice AI said about ${_chat ?? 'this chat'}.',
    onClose: () => Navigator.pop(context),
    child: _loaded.rounds.isEmpty
        ? const Center(
            child: Text(
              'No discussions yet.',
              style: TextStyle(color: AppColors.muted),
            ),
          )
        : _Lines(
            widget.controller,
            _scroll,
            _loaded.rounds,
            onTop: _loaded.isAll ? null : () => setState(_loaded.more),
          ),
  );
}

/// The sheet of a discussion.
class _Panel extends StatelessWidget {
  const _Panel({
    required this.title,
    required this.hint,
    this.shrinks = false,
    required this.onClose,
    this.row,
    required this.child,
  });
  final String title, hint;
  final bool shrinks;
  final VoidCallback onClose;

  /// Between two lines under the title.
  final Widget? row;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return LayoutBuilder(
      builder: (context, space) {
        final height = math.min(
          space.maxHeight,
          space.maxHeight * .86 + keyboard,
        );
        // On its side, or with large text.
        final small =
            height - keyboard <
            150 + MediaQuery.textScalerOf(context).scale(150);
        return Container(
          height: height,
          padding: EdgeInsets.only(
            bottom: keyboard + MediaQuery.paddingOf(context).bottom,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // The keyboard then leaves room only for the card.
              if (!small || keyboard == 0) ...[
                const _Handle(),
                SheetHeader(
                  title: title,
                  hint: small ? null : hint,
                  shrinks: shrinks,
                  onClose: onClose,
                ),
                const Divider(height: 1),
                if (row case final row?) ...[row, const Divider(height: 1)],
              ],
              Expanded(child: child),
            ],
          ),
        );
      },
    );
  }
}

/// The chat it is about, and the way to another one.
class _ChatRow extends StatelessWidget {
  const _ChatRow(this.talk);
  final Discussion talk;

  static const _name = TextStyle(fontSize: 13, fontWeight: FontWeight.w600);
  static const _small = TextStyle(
    fontSize: 12,
    fontWeight: FontWeight.w400,
    color: AppColors.muted,
  );
  static String _who(TalkAbout about) => '${about.agent} on ${about.host}';

  @override
  Widget build(BuildContext context) {
    final about = talk.about!, others = talk.others;
    final row = MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.5,
      child: LayoutBuilder(
        builder: (context, space) => Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  about.chat,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _name,
                ),
              ),
              const SizedBox(width: 7),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: space.maxWidth * .6),
                child: Text(
                  _who(about),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _small,
                ),
              ),
              if (others.isNotEmpty) ...[
                const SizedBox(width: 4),
                const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
              ],
            ],
          ),
        ),
      ),
    );
    if (others.isEmpty) return _placed(row);
    return _placed(
      PopupMenuButton<AgentTarget>(
        key: const ValueKey('discussion-chats'),
        tooltip: 'Talk about another agent',
        position: PopupMenuPosition.under,
        borderRadius: BorderRadius.circular(8),
        constraints: const BoxConstraints(minWidth: 252, maxWidth: 296),
        color: AppColors.paper,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        onSelected: talk.switchTo,
        itemBuilder: (_) => [
          for (final agent in talk.others)
            PopupMenuItem(
              value: agent.target,
              padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    agent.name,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w400,
                      color: AppColors.ink,
                    ),
                  ),
                  Text(
                    '${agent.activity.label} · ${talk.aboutOf(agent)}',
                    style: _small,
                  ),
                ],
              ),
            ),
        ],
        child: row,
      ),
    );
  }

  static Widget _placed(Widget row) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12),
    child: Align(alignment: Alignment.centerLeft, heightFactor: 1, child: row),
  );
}

/// As the other sheets have it.
class _Handle extends StatelessWidget {
  const _Handle();

  @override
  Widget build(BuildContext context) => Semantics(
    label: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    container: true,
    onTap: () => Navigator.pop(context),
    child: SizedBox(
      height: 48,
      child: Center(
        child: Container(
          width: 32,
          height: 4,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      ),
    ),
  );
}

const _body = TextStyle(fontSize: 15, height: 1.45);
const _small = TextStyle(fontSize: 12.5, height: 1.4, color: AppColors.muted);
final _box = BoxDecoration(
  color: AppColors.paper,
  borderRadius: BorderRadius.circular(14),
  border: Border.all(color: AppColors.line),
);
const _padding = EdgeInsets.fromLTRB(20, 14, 20, 14);

class _Ask extends StatelessWidget {
  const _Ask(this.talk);
  final Discussion talk;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: _padding,
    child: DefaultTextStyle.merge(
      style: _body,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          Text(
            'Talk about the work in any language. When you decide something, '
            'the voice AI gives it to ${talk.agent}. It goes on when you leave '
            'Astation, until you end it.',
          ),
          const Text(
            'From this repo, Atem will share:',
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
          const Text('•  This chat'),
          const Text(
            'Credentials, vaults and memory are never shared. The voice AI '
            'runs in the cloud. You are asked once per repo.',
            style: TextStyle(color: AppColors.muted),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: FilledButton(
              onPressed: talk.allow,
              child: const Text('Allow and start'),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Why it can't start, or why it is over.
class _Reason extends StatelessWidget {
  const _Reason(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: _padding,
    child: Text(text, style: _body.copyWith(color: AppColors.muted)),
  );
}

/// The words, then what the voice AI does now with Mute and End.
class _Live extends StatefulWidget {
  const _Live(this.controller, this.state, this.rounds);
  final WorkspaceController controller;

  /// Null until the phone's native side has begun it.
  final TalkState? state;

  /// Those of earlier discussions that were loaded.
  final List<KeptRound> rounds;
  @override
  State<_Live> createState() => _LiveState();
}

class _LiveState extends State<_Live> {
  final _scroll = ScrollController();
  final _now = GlobalKey();

  /// The card the owner writes in.
  int? _edited;

  Discussion get _talk => widget.controller.talk;

  /// The card that waits for the owner.
  static TalkEntry? _open(TalkState? state) => state?.entries
      .where(
        (entry) =>
            entry.card == TalkCardState.open ||
            entry.kind == TalkEntryKind.allow,
      )
      .lastOrNull;

  /// The newest card or link, for the owner, who may be reading further up. A
  /// guest's wish doesn't move the card that they write in.
  int _newest(TalkState? state) => math.max(
    _open(state)?.id ?? -1,
    state?.entries
            .where(
              (entry) =>
                  entry.kind == TalkEntryKind.invite ||
                  entry.kind == TalkEntryKind.wish && _edited == null,
            )
            .lastOrNull
            ?.id ??
        -1,
  );

  @override
  void didUpdateWidget(_Live old) {
    super.didUpdateWidget(old);
    final card = _open(widget.state)?.id;
    final written = _edited != null && _edited != card;
    if (written) _edited = null;
    final trouble = widget.state?.screenTrouble;
    if (!written &&
        _newest(widget.state) <= _newest(old.state) &&
        (trouble == null || trouble == old.state?.screenTrouble) &&
        (widget.state?.sharesScreen != true ||
            old.state?.sharesScreen == true)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      unawaited(glide(_scroll.position, _scroll.position.maxScrollExtent));
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _openCanvas() async {
    await showCanvas(
      context,
      widget.controller,
      _talk.target!,
      agent: _talk.agent,
    );
    // It was ended on the canvas's page.
    if (mounted && !_talk.shown) Navigator.pop(context);
  }

  /// Some of the loaded rounds come into sight above "Now".
  void _load() {
    _talk.load();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final now = _now.currentContext?.findRenderObject();
      if (now == null || !_scroll.hasClients) return;
      final seen = RenderAbstractViewport.of(now).getOffsetToReveal(now, .6);
      unawaited(glide(_scroll.position, math.min(_scroll.offset, seen.offset)));
    });
  }

  void _edit(TalkEntry card) {
    _talk.editCard();
    setState(() => _edited = card.id);
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final known = state?.knownUpTo, remembers = state?.remembers ?? 0;
    final upTo = known == null
        ? ''
        : ' up to ${_time(context, widget.controller, known)}';
    final words = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 11,
      children: [
        if (_talk.canLoad)
          Center(
            child: OutlinedButton(
              onPressed: state?.phase == TalkPhase.on ? _load : null,
              child: const Text(
                'Load earlier discussion',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        _Day('Now', key: _now),
        _Line(
          Icons.check_rounded,
          'Knows ${state?.firstAgent ?? _talk.agent}’s latest: this chat$upTo',
        ),
        if (remembers > 0)
          _Line(
            Icons.check_rounded,
            remembers == 1
                ? 'Also knows our last round'
                : 'Also knows our last $remembers rounds',
          ),
        for (final entry in state?.entries ?? const <TalkEntry>[])
          KeyedSubtree(key: ValueKey(entry.id), child: _entry(entry)),
        if (state?.screenTrouble case final trouble?)
          _Line(Icons.error_outline_rounded, trouble),
      ],
    );
    final isOver = state?.phase == TalkPhase.over;
    // The keyboard is for the card, which needs the room.
    final hasKeyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final showsPeople = state?.inRoom == true && !isOver && !hasKeyboard;
    final people = showsPeople ? _People(_talk, state!) : null;
    final hears =
        showsPeople &&
            state!.people.isNotEmpty &&
            state.voiceAI == TalkVoiceAI.here
        ? _hears(state)
        : null;
    final screen = state?.sharesScreen == true && !isOver
        ? TalkStrip(
            'The others see your screen',
            action: 'Stop',
            onPressed: _talk.stopScreen,
            isLive: true,
          )
        : null;
    final voiceAI = switch (state) {
      TalkState(phase: TalkPhase.over) ||
      TalkState(voiceAI: TalkVoiceAI.here) ||
      null => null,
      TalkState(voiceAI: TalkVoiceAI.coming) => const TalkStrip(
        'The voice AI is coming back…',
      ),
      TalkState(voiceAI: TalkVoiceAI.gone, :final voiceAIWhy) => TalkStrip(
        voiceAIWhy,
        action: 'Bring it back',
        onPressed: _talk.bringVoiceAIBack,
      ),
    };
    return LayoutBuilder(
      builder: (context, space) {
        // Then all but the last row goes along with the words.
        final rows = [hears, voiceAI, screen].nonNulls.length;
        final scaler = MediaQuery.textScalerOf(context);
        final isTight = space.maxHeight < scaler.scale(220 + 40.0 * rows);
        // The words need the room more than the buttons' names do.
        final isLow =
            isTight ||
            hasKeyboard ||
            space.maxHeight - NamedButtons.height(context) <
                scaler.scale(180 + 40.0 * rows);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (people != null && !isTight) ...[
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: space.maxHeight * .35),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: people,
                ),
              ),
              const Divider(height: 1),
              if (hears != null) ...[hears, const Divider(height: 1)],
            ],
            Expanded(
              child: _Lines(
                widget.controller,
                _scroll,
                widget.rounds,
                onTop: widget.rounds.isEmpty ? null : _talk.load,
                // What comes under a card must not move it while the owner
                // writes.
                follows: _edited == null,
                now: isTight
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 11,
                        children: [?people, ?hears, words, ?voiceAI, ?screen],
                      )
                    : words,
              ),
            ),
            const Divider(height: 1),
            if (isOver)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: space.maxHeight * .7),
                child: _Reason(state!.why),
              )
            else ...[
              if (!isTight) ...[?voiceAI, ?screen],
              _Bottom(_talk, state, isLow: isLow, onCanvas: _openCanvas),
            ],
          ],
        );
      },
    );
  }

  static TalkGuest? _heard(TalkState state) =>
      state.people.where((person) => person.id == state.hears).firstOrNull;

  /// Whom the voice AI hears, for a discussion with others.
  Widget _hears(TalkState state) {
    final guest = _heard(state);
    final name = guest?.name ?? 'you';
    return HearsLine(
      state.isChanging
          ? 'The voice AI is changing to $name…'
          : 'The voice AI hears $name.',
      action: guest == null ? null : 'Talk to It Myself',
      onPressed: () => _talk.letHear(null),
    );
  }

  Widget _entry(TalkEntry entry) => switch (entry.kind) {
    TalkEntryKind.card => _Card(
      widget.controller,
      entry,
      onEdit: _edited == entry.id ? null : () => _edit(entry),
      onCanvas: _openCanvas,
    ),
    TalkEntryKind.drawing => _drawing(entry),
    TalkEntryKind.allow => _Allow(_talk, entry.chat),
    TalkEntryKind.wish => _Wish(
      _talk,
      entry,
      heard: _heard(widget.state!)?.name ?? 'you',
    ),
    TalkEntryKind.invite => InviteCard(
      entry.link,
      about:
          'Anyone with the link can join until this discussion ends. They '
          'hear you and the voice AI, which answers from what it knows of this '
          'chat. It hears one person at a time, and you choose whom. They can’t '
          'send anything to ${_talk.agent}.',
      onShare: _talk.shareLink,
      onTurnOff: _talk.turnLinkOff,
    ),
    _ => _Said(
      widget.controller,
      entry,
      isInRoom: widget.state?.inRoom == true,
    ),
  };

  /// The newest one has the card, on the canvas of the chat it is about now.
  Widget _drawing(TalkEntry entry) {
    final (:isDone, :drawn, :leftOut) = entry.drawing!;
    final after = widget.state!.entries.skipWhile(
      (other) => other.id != entry.id,
    );
    if (after.any((other) => other.kind == TalkEntryKind.switched)) {
      return _Said(widget.controller, entry);
    }
    final newest = after.lastWhere(
      (other) => other.kind == TalkEntryKind.drawing,
    );
    final canvas = widget.controller.earlier.canvas(_talk.target!);
    return ListenableBuilder(
      listenable: canvas,
      builder: (context, _) => entry.id != newest.id || isDone && canvas.isEmpty
          ? CanvasLine('Drew on the canvas', _openCanvas)
          : CanvasCard(
              canvas,
              isDone
                  ? drew(voiceAI, (things: drawn, out: leftOut))
                  : '$voiceAI is drawing',
              drawing: !isDone,
              onPressed: _openCanvas,
            ),
    );
  }
}

String _time(
  BuildContext context,
  WorkspaceController controller,
  DateTime time,
) => activityTime(
  time,
  controller.now(),
  MaterialLocalizations.of(context),
  use24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
);

/// The lines of a discussion, with the [rounds] of earlier ones above.
class _Lines extends StatefulWidget {
  const _Lines(
    this.controller,
    this.scroll,
    this.rounds, {
    this.onTop,
    this.follows = true,
    this.now,
  });
  final WorkspaceController controller;
  final ScrollController scroll;
  final List<KeptRound> rounds;

  /// The owner reads near the top, where older ones can come.
  final VoidCallback? onTop;

  /// Whoever is at the end sees what comes there.
  final bool follows;
  final Widget? now;
  @override
  State<_Lines> createState() => _LinesState();
}

class _LinesState extends State<_Lines> {
  /// In this frame older rounds come on top.
  bool _grows = false;
  // Kept, so that new words don't build the old ones again.
  late Widget _rounds = _Rounds(widget.controller, widget.rounds);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.scroll.jumpTo(widget.scroll.position.maxScrollExtent);
      _fill();
    });
  }

  @override
  void didUpdateWidget(_Lines old) {
    super.didUpdateWidget(old);
    if (old.rounds.length == widget.rounds.length) return;
    _grows = true;
    _rounds = _Rounds(widget.controller, widget.rounds);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _grows = false;
      if (mounted) _fill();
    });
  }

  /// Rounds that can't be scrolled leave no way to the older ones.
  void _fill() {
    if (widget.scroll.position.maxScrollExtent <= _near) widget.onTop?.call();
  }

  static const _near = 30.0;

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollUpdateNotification>(
        onNotification: (moved) {
          if (moved.depth == 0 && moved.metrics.pixels <= _near && !_grows) {
            widget.onTop?.call();
          }
          return false;
        },
        child: CustomScrollView(
          controller: widget.scroll,
          physics: widget.follows ? _KeepPlacePhysics(() => _grows) : null,
          slivers: [
            if (widget.rounds.isNotEmpty)
              SliverPadding(
                padding: _padding,
                sliver: SliverToBoxAdapter(child: _rounds),
              ),
            if (widget.now case final now?)
              SliverPadding(
                padding: _padding,
                sliver: SliverToBoxAdapter(child: now),
              ),
          ],
        ),
      );
}

/// What the owner reads stays where it is when lines come above it.
class _KeepPlacePhysics extends StayAtEndPhysics {
  const _KeepPlacePhysics(this.growsAbove, {super.parent});
  final ValueGetter<bool> growsAbove;

  @override
  _KeepPlacePhysics applyTo(ScrollPhysics? ancestor) =>
      _KeepPlacePhysics(growsAbove, parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) => growsAbove()
      ? newPosition.pixels +
            newPosition.maxScrollExtent -
            oldPosition.maxScrollExtent
      : super.adjustPositionForNewDimensions(
          oldPosition: oldPosition,
          newPosition: newPosition,
          isScrolling: isScrolling,
          velocity: velocity,
        );
}

/// Rounds of earlier discussions, each discussion under its day.
class _Rounds extends StatelessWidget {
  const _Rounds(this.controller, this.rounds);
  final WorkspaceController controller;
  final List<KeptRound> rounds;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 11,
    children: [
      for (final (i, round) in rounds.indexed) ...[
        if (i == 0 || rounds[i - 1].startedAt != round.startedAt)
          Padding(
            key: ValueKey(round.startedAt),
            padding: EdgeInsets.only(top: i == 0 ? 0 : 9),
            child: _Day(_day(context, round)),
          ),
        for (final entry in round.lines)
          _Said(controller, entry, key: ValueKey((round.startedAt, entry.id))),
      ],
    ],
  );

  /// "Today, 8:52 AM · 4 min"
  String _day(BuildContext context, KeptRound round) {
    final at = round.startedAt.toLocal(), now = controller.now();
    final day = DateUtils.isSameDay(at, now)
        ? 'Today'
        : DateUtils.isSameDay(at, DateUtils.addDaysToDate(now, -1))
        ? 'Yesterday'
        : MaterialLocalizations.of(context).formatShortMonthDay(at);
    final minutes = math.max(1, (round.length.inSeconds / 60).round());
    return '$day, ${clockTime(context, at)} · $minutes min';
  }
}

class _Day extends StatelessWidget {
  const _Day(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Text(
      text,
      style: const TextStyle(fontSize: 12, color: AppColors.muted),
    ),
  );
}

/// A line that nothing can be done with any more.
class _Said extends StatelessWidget {
  const _Said(this.controller, this.entry, {super.key, this.isInRoom = false});
  final WorkspaceController controller;
  final TalkEntry entry;

  /// Among other people the voice AI has its name too.
  final bool isInRoom;

  @override
  Widget build(BuildContext context) => switch (entry.kind) {
    TalkEntryKind.user => Align(
      alignment: Alignment.centerRight,
      child: Container(
        margin: const EdgeInsets.only(left: 40),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: AppColors.sage,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Text(entry.text, style: _body),
      ),
    ),
    TalkEntryKind.voice when isInRoom => NamedWords('Voice AI', entry.text),
    TalkEntryKind.voice => Text(entry.text, style: _body),
    TalkEntryKind.guest => Container(
      margin: const EdgeInsets.only(right: 40),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: _box,
      child: NamedWords(entry.name, entry.text),
    ),
    TalkEntryKind.asked => _Line(Icons.send_outlined, entry.text),
    TalkEntryKind.news => _Line(Icons.check_rounded, entry.text),
    TalkEntryKind.trouble => _Line(Icons.error_outline_rounded, entry.text),
    TalkEntryKind.switched => _Line(
      Icons.check_rounded,
      switch (entry.knownUpTo) {
        final time? =>
          'Switched to ${entry.chat}. Knows ${entry.agent}’s latest: its chat '
              'up to ${_time(context, controller, time)}',
        null => 'Switched to ${entry.chat}.',
      },
    ),
    TalkEntryKind.drawing => const CanvasLine('Drew on the canvas'),
    TalkEntryKind.card => _Card(controller, entry),
    TalkEntryKind.allow ||
    TalkEntryKind.wish ||
    TalkEntryKind.invite => const SizedBox.shrink(),
  };
}

class _Line extends StatelessWidget {
  const _Line(this.icon, this.text);
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(top: 2, right: 7),
        child: Icon(
          icon,
          size: 14,
          applyTextScaling: true,
          color: AppColors.muted,
        ),
      ),
      Expanded(child: Text(text, style: _small)),
    ],
  );
}

/// Words with their speaker's name.
class NamedWords extends StatelessWidget {
  const NamedWords(this.name, this.words, {super.key});
  final String name, words;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: _small.copyWith(fontWeight: FontWeight.w600),
      ),
      Text(words, style: _body),
    ],
  );
}

/// Who is there.
class _People extends StatelessWidget {
  const _People(this.talk, this.state);
  final Discussion talk;
  final TalkState state;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      const PersonName('You', isMe: true),
      for (final guest in state.people) _guest(guest),
    ],
  );

  /// What the owner can do with a guest is behind their name.
  Widget _guest(TalkGuest guest) {
    final isHeard =
        state.voiceAI == TalkVoiceAI.here && state.hears == guest.id;
    return PopupMenuButton<VoidCallback>(
      tooltip: '${guest.name}: more',
      position: PopupMenuPosition.under,
      borderRadius: BorderRadius.circular(17),
      color: AppColors.paper,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      onSelected: (act) => act(),
      itemBuilder: (_) => [
        if (state.voiceAI == TalkVoiceAI.here)
          _item(
            Icons.graphic_eq_rounded,
            isHeard
                ? 'Talk to It Myself'
                : 'Let the Voice AI Hear ${guest.name}',
            () => talk.letHear(isHeard ? null : guest.id),
          ),
        _item(
          Icons.close_rounded,
          'Take ${guest.name} Out',
          () => talk.takeOut(guest),
        ),
      ],
      child: PersonName(guest.name, isHeard: isHeard),
    );
  }

  static PopupMenuItem<VoidCallback> _item(
    IconData icon,
    String label,
    VoidCallback act,
  ) => PopupMenuItem(
    value: act,
    padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
    child: Row(
      spacing: 10,
      children: [
        Icon(icon, size: 17, applyTextScaling: true, color: AppColors.muted),
        Expanded(
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w400,
              color: AppColors.ink,
            ),
          ),
        ),
      ],
    ),
  );
}

/// Whom the voice AI hears, and what can be done about it.
class HearsLine extends StatelessWidget {
  const HearsLine(this.text, {super.key, this.action, this.onPressed});
  final String text;
  final String? action;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 2, 8, 2),
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              const CircleAvatar(radius: 4, backgroundColor: AppColors.deep),
              Flexible(
                child: Semantics(
                  liveRegion: true,
                  child: Text(text, style: const TextStyle(fontSize: 13)),
                ),
              ),
            ],
          ),
        ),
        if (action case final action?)
          TextButton(
            onPressed: onPressed,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              minimumSize: const Size(0, 40),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(action, style: const TextStyle(fontSize: 13)),
          ),
      ],
    ),
  );
}

/// Somebody who is there.
class PersonName extends StatelessWidget {
  const PersonName(
    this.name, {
    super.key,
    this.dot,
    this.isMe = false,
    this.isHeard = false,
    this.onTakenOut,
  });
  final String name;
  final Widget? dot;

  /// By the voice AI.
  final bool isHeard;

  /// The one who looks at it.
  final bool isMe;
  final VoidCallback? onTakenOut;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      // The button's touch size is higher than the name's shape.
      Positioned.fill(
        top: 6,
        bottom: 6,
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: isMe
                ? AppColors.deep
                : isHeard
                ? Color.alphaBlend(
                    AppColors.deep.withValues(alpha: .17),
                    AppColors.surface,
                  )
                : AppColors.sage,
            shape: const StadiumBorder(),
          ),
        ),
      ),
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isHeard)
              const Padding(
                padding: EdgeInsets.only(left: 11),
                child: Icon(
                  Icons.graphic_eq_rounded,
                  size: 14,
                  applyTextScaling: true,
                  color: AppColors.deep,
                ),
              )
            else if (dot case final dot?)
              Padding(padding: const EdgeInsets.only(left: 11), child: dot),
            Flexible(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  dot == null && !isHeard ? 12 : 6,
                  9,
                  onTakenOut == null ? 12 : 0,
                  9,
                ),
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: isMe ? Colors.white : AppColors.ink,
                  ),
                ),
              ),
            ),
            if (onTakenOut != null)
              IconButton(
                tooltip: 'Take $name out',
                onPressed: onTakenOut,
                iconSize: 14,
                color: AppColors.muted,
                style: IconButton.styleFrom(
                  minimumSize: const Size(36, 40),
                  fixedSize: const Size(36, 40),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.close_rounded),
              ),
          ],
        ),
      ),
    ],
  );
}

/// A card of the discussion's.
class _Box extends StatelessWidget {
  const _Box({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
    decoration: _box,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 7,
      children: children,
    ),
  );
}

/// The voice AI reads no chat of a repo before the owner's yes.
class _Allow extends StatelessWidget {
  const _Allow(this.talk, this.chat);
  final Discussion talk;
  final String chat;

  @override
  Widget build(BuildContext context) => _Box(
    children: [
      Text(
        'Let the voice AI read $chat’s chat?',
        style: _body.copyWith(fontWeight: FontWeight.w600),
      ),
      const Text(
        'You are asked once per repo. Credentials, vaults and memory are never '
        'shared.',
        style: _body,
      ),
      Wrap(
        spacing: 8,
        children: [
          FilledButton(
            onPressed: () => talk.allowChat(true),
            child: const Text('Allow'),
          ),
          OutlinedButton(
            onPressed: () => talk.allowChat(false),
            child: const Text('Not now'),
          ),
        ],
      ),
    ],
  );
}

/// A guest wants the voice AI to hear them.
class _Wish extends StatelessWidget {
  const _Wish(this.talk, this.wish, {required this.heard});
  final Discussion talk;
  final TalkEntry wish;

  /// Whom the voice AI hears until then.
  final String heard;

  @override
  Widget build(BuildContext context) => _Box(
    children: [
      Row(
        spacing: 7,
        children: [
          const Icon(
            Icons.graphic_eq_rounded,
            size: 16,
            applyTextScaling: true,
          ),
          Expanded(
            child: Text(
              '${wish.name} wants to talk to the voice AI',
              style: _body.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
      Text(
        'It then hears ${wish.name} and not $heard, until ${wish.name} is '
        'done or you talk to it yourself. Only you can send something to '
        '${talk.agent}.',
        style: _body,
      ),
      Wrap(
        spacing: 8,
        children: [
          FilledButton(
            onPressed: () => talk.letHear(wish.person),
            child: const Text('Allow'),
          ),
          OutlinedButton(
            onPressed: () => talk.notNow(wish.person!),
            child: const Text('Not Now'),
          ),
        ],
      ),
    ],
  );
}

/// "Add people", with the [link] that lets them in.
class InviteCard extends StatefulWidget {
  const InviteCard(
    this.link, {
    super.key,
    required this.about,
    required this.onShare,
    required this.onTurnOff,
  });
  final String? link;

  /// Who can join, and what they can do.
  final String about;
  final ValueChanged<String> onShare;
  final VoidCallback onTurnOff;
  @override
  State<InviteCard> createState() => _InviteCardState();
}

class _InviteCardState extends State<InviteCard> {
  String? _copied;

  @override
  Widget build(BuildContext context) {
    final link = widget.link;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
      decoration: _box,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Add people',
            style: _body.copyWith(fontWeight: FontWeight.w600),
          ),
          Container(
            width: double.infinity,
            margin: const EdgeInsets.symmetric(vertical: 8),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: AppColors.sage,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              link ?? 'Making a link…',
              style: const TextStyle(fontFamily: 'PlexMono', fontSize: 13),
            ),
          ),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton(
                      onPressed: link == null
                          ? null
                          : () {
                              Clipboard.setData(ClipboardData(text: link));
                              setState(() => _copied = link);
                            },
                      child: Text(
                        link != null && _copied == link
                            ? 'Copied'
                            : 'Copy Link',
                      ),
                    ),
                    OutlinedButton(
                      onPressed: link == null
                          ? null
                          : () => widget.onShare(link),
                      child: const Text('Share…'),
                    ),
                  ],
                ),
                TextButton(
                  onPressed: link == null ? null : widget.onTurnOff,
                  style: TextButton.styleFrom(foregroundColor: RoundButton.red),
                  child: const Text('Turn link off'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Text(widget.about, style: _small),
        ],
      ),
    );
  }
}

/// Above the row with End.
class TalkStrip extends StatelessWidget {
  const TalkStrip(
    this.text, {
    super.key,
    this.action,
    this.onPressed,
    this.isLive = false,
  });
  final String text;
  final String? action;
  final VoidCallback? onPressed;

  /// In red: something of the owner's is seen right now.
  final bool isLive;

  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(minHeight: 40),
    color: isLive ? RoundButton.red.withValues(alpha: .12) : AppColors.sage,
    padding: const EdgeInsets.fromLTRB(20, 0, 8, 0),
    child: Row(
      children: [
        if (isLive)
          const Padding(
            padding: EdgeInsets.only(right: 8),
            child: CircleAvatar(radius: 4, backgroundColor: RoundButton.red),
          ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Text(text, style: const TextStyle(fontSize: 13)),
          ),
        ),
        if (action case final action?)
          TextButton(
            onPressed: onPressed,
            style: TextButton.styleFrom(
              foregroundColor: isLive ? RoundButton.red : AppColors.deep,
            ),
            child: Text(action),
          ),
      ],
    ),
  );
}

/// What the voice AI wants to send. Nothing goes without the owner's yes.
class _Card extends StatefulWidget {
  const _Card(this.controller, this.entry, {this.onEdit, this.onCanvas});
  final WorkspaceController controller;
  Discussion get talk => controller.talk;
  final TalkEntry entry;
  final VoidCallback? onCanvas;

  /// Null while the owner writes in it, and once it was answered.
  final VoidCallback? onEdit;
  @override
  State<_Card> createState() => _CardState();
}

class _CardState extends State<_Card> {
  late final _words = TextEditingController(text: widget.entry.text);

  @override
  void didUpdateWidget(_Card old) {
    super.didUpdateWidget(old);
    if (widget.onEdit != null) _words.text = widget.entry.text;
  }

  @override
  void dispose() {
    _words.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final TalkEntry(:text, :card, :note, :problem) = widget.entry;
    final agent = widget.entry.agent ?? widget.talk.agent;
    final (icon, title) = switch (card!) {
      TalkCardState.open => (Icons.send_outlined, 'Send this to $agent?'),
      TalkCardState.sending => (Icons.send_outlined, 'Sending to $agent'),
      TalkCardState.sent => (Icons.check_rounded, 'Sent to $agent'),
      TalkCardState.failed => (
        Icons.error_outline_rounded,
        'Not sent to $agent',
      ),
    };
    final open = card == TalkCardState.open;
    return Opacity(
      opacity: card == TalkCardState.sent ? .75 : 1,
      child: _Box(
        children: [
          Row(
            spacing: 7,
            children: [
              Icon(icon, size: 16, applyTextScaling: true),
              Expanded(
                child: Text(
                  title,
                  style: _body.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          if (open && widget.onEdit == null)
            TextField(
              key: const ValueKey('discussion-card'),
              controller: _words,
              autofocus: true,
              minLines: 1,
              maxLines: 6,
              textCapitalization: TextCapitalization.sentences,
              // The buttons under it stay above the keyboard too.
              scrollPadding: const EdgeInsets.only(bottom: 90),
              decoration: const InputDecoration(
                hintText: 'Message',
                isDense: true,
              ),
              style: _body,
              onChanged: widget.talk.editCard,
            )
          else
            Text(text, style: _body),
          if (widget.entry.hasCanvas)
            // The keyboard leaves no room for the picture.
            if (open && widget.onEdit != null)
              CanvasCard(
                widget.controller.earlier.canvas(widget.talk.target!),
                'With the canvas',
                onLeaveOut: widget.talk.leaveOutCanvas,
                onPressed: widget.onCanvas!,
              )
            else
              const CanvasLine('With the canvas'),
          if (open && note != null) Text(note, style: _small),
          if (problem != null)
            Text(
              open ? problem : '$problem It waits in the chat.',
              style: _small,
            ),
          if (open)
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: problem == null ? widget.talk.sendCard : null,
                  child: const Text('Send'),
                ),
                OutlinedButton(
                  onPressed: widget.onEdit,
                  child: const Text('Edit'),
                ),
                OutlinedButton(
                  onPressed: widget.talk.dropCard,
                  child: const Text('Not now'),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _Bottom extends StatelessWidget {
  const _Bottom(
    this.talk,
    this.state, {
    required this.isLow,
    required this.onCanvas,
  });
  final Discussion talk;
  final TalkState? state;

  /// Then it is one row, without the buttons' names.
  final bool isLow;
  final VoidCallback onCanvas;

  @override
  Widget build(BuildContext context) => isLow
      ? Padding(
          padding: const EdgeInsets.fromLTRB(18, 4, 12, 4),
          child: LayoutBuilder(
            builder: (context, space) => Row(
              children: [
                // On an upright phone the words need the bars' room.
                ..._doingNow(hasBars: space.maxWidth >= 366),
                ..._buttons(context),
              ],
            ),
          ),
        )
      : Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 10, 18, 2),
              child: Row(children: _doingNow()),
            ),
            NamedButtons(_buttons(context, named: true)),
          ],
        );

  List<Widget> _doingNow({bool hasBars = true}) => [
    if (hasBars) ...[
      ExcludeSemantics(child: _Bars(moving: talk.isLive, count: 5)),
      const SizedBox(width: 12),
    ],
    Expanded(
      // The buttons leave little room for larger words.
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.5,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                _doing(talk),
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            _Time(state),
          ],
        ),
      ),
    ),
  ];

  List<Widget> _buttons(BuildContext context, {bool named = false}) {
    final isOn = state?.phase == TalkPhase.on;
    return [
      RoundButton(
        'Add People',
        isOn ? talk.addPeople : null,
        icon: Icons.person_add_alt_1_outlined,
        named: named,
      ),
      RoundButton(
        'Share Screen',
        isOn && !state!.sharesScreen ? () => _share(context) : null,
        icon: Icons.present_to_all_rounded,
        named: named,
      ),
      RoundButton.canvas(onCanvas, named: named),
      _mute(talk, named: named),
      _end(talk, named: named),
    ];
  }

  void _share(BuildContext context) => unawaited(
    state!.inRoom
        ? askForScreen(context, talk.shareScreen)
        : _askAboutScreen(
            context,
            title: 'Nobody else is here yet',
            text: 'Add people first. Then they can see your screen.',
            yes: 'Add People',
            act: talk.addPeople,
          ),
  );
}

/// Round buttons with their names under them, evenly over the width.
class NamedButtons extends StatelessWidget {
  const NamedButtons(this.buttons, {super.key});
  final List<Widget> buttons;

  static double height(BuildContext context) =>
      62 +
      MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.5).scale(12) *
          1.5;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: height(context),
    child: MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.5,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Center(
          child: Row(
            // A name that has to shrink leaves its circle in line.
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [for (final button in buttons) Expanded(child: button)],
          ),
        ),
      ),
    ),
  );
}

/// Before [share], what everybody would see.
Future<void> askForScreen(BuildContext context, VoidCallback share) =>
    _askAboutScreen(
      context,
      title: 'Share your whole screen?',
      text:
          'The others see everything on it, also notifications, until you '
          'stop.',
      yes: 'Share Screen',
      act: share,
    );

Future<void> _askAboutScreen(
  BuildContext context, {
  required String title,
  required String text,
  required String yes,
  required VoidCallback act,
}) async {
  final answer = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      backgroundColor: AppColors.surface,
      scrollable: true,
      icon: const Icon(
        Icons.present_to_all_rounded,
        size: 32,
        color: AppColors.deep,
      ),
      title: Text(
        title,
        textAlign: TextAlign.center,
        style: _body.copyWith(fontWeight: FontWeight.w600),
      ),
      content: Text(
        text,
        textAlign: TextAlign.center,
        style: _body.copyWith(color: AppColors.muted),
      ),
      actionsOverflowButtonSpacing: 4,
      actions: [
        for (final (button, label, answer) in [
          (FilledButton.new, yes, true),
          (OutlinedButton.new, 'Cancel', false),
        ])
          SizedBox(
            width: double.infinity,
            child: button(
              onPressed: () => Navigator.pop(context, answer),
              child: Text(label),
            ),
          ),
      ],
    ),
  );
  if (answer == true) act();
}

/// How long it has been going on.
class _Time extends StatelessWidget {
  const _Time(this.state, {this.before = ''});
  final TalkState? state;
  final String before;

  @override
  Widget build(BuildContext context) => switch (state?.startedAt) {
    final since? => RunningClock(since, before: before),
    null => const Text(
      '0:00',
      style: TextStyle(fontSize: 12.5, color: AppColors.muted),
    ),
  };
}

/// A round button of a discussion or a session. A [small] one is in a bar, and
/// a [named] one has its name under it.
class RoundButton extends StatelessWidget {
  const RoundButton(
    this.label,
    this.onPressed, {
    super.key,
    this.icon,
    this.line,
    this.isOn = false,
    this.isRed = false,
    this.small = false,
    this.named = false,
  });
  const RoundButton.canvas(
    VoidCallback? onPressed, {
    Key? key,
    bool isOn = false,
    bool named = false,
  }) : this(
         'Canvas',
         onPressed,
         key: key,
         line: LineIcon.canvas,
         isOn: isOn,
         named: named,
       );
  const RoundButton.large(VoidCallback? onPressed, {Key? key})
    : this(
        'Make it large',
        onPressed,
        key: key,
        line: LineIcon.large,
        small: true,
      );
  const RoundButton.mute(
    VoidCallback? onPressed, {
    Key? key,
    required bool muted,
    bool small = false,
    bool named = false,
  }) : this(
         muted ? 'Unmute' : 'Mute',
         onPressed,
         key: key,
         icon: muted ? Icons.mic_off_rounded : Icons.mic_none_rounded,
         small: small,
         named: named,
       );
  final String label;
  final VoidCallback? onPressed;

  /// The design's own [line] when null.
  final IconData? icon;
  final Path Function()? line;

  /// What it stands for shows now.
  final bool isOn;
  final bool isRed, small, named;

  static const red = Color(0xFFD0302A);

  @override
  Widget build(BuildContext context) {
    final ink = isRed || isOn
        ? Colors.white
        : named
        ? AppColors.muted
        : AppColors.ink;
    final circle = Opacity(
      opacity: onPressed == null ? .45 : 1,
      child: Container(
        width: small ? 31 : 40,
        height: small ? 31 : 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: isRed
              ? red
              : isOn
              ? AppColors.deep
              : AppColors.sage,
          shape: BoxShape.circle,
        ),
        child: switch (line) {
          final line? => CustomPaint(
            size: Size.square(small ? 17 : 20),
            painter: LineIcon(line, color: ink),
          ),
          null => Icon(icon, size: small ? 17 : 20, color: ink),
        },
      ),
    );
    if (!named) {
      return IconButton(
        tooltip: label,
        isSelected: isOn ? true : null,
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        style: IconButton.styleFrom(
          fixedSize: small ? const Size(40, 44) : const Size(46, 48),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        icon: circle,
      );
    }
    return Semantics(
      selected: isOn,
      child: TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          foregroundColor: AppColors.muted,
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          minimumSize: const Size(48, 48),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          textStyle: const TextStyle(fontFamily: 'PlexSans', fontSize: 12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 5,
          children: [
            circle,
            FittedBox(fit: BoxFit.scaleDown, child: Text(label)),
          ],
        ),
      ),
    );
  }
}

RoundButton _mute(Discussion talk, {bool small = false, bool named = false}) =>
    RoundButton.mute(
      talk.state?.phase == TalkPhase.on ? talk.mute : null,
      muted: talk.state?.muted == true,
      small: small,
      named: named,
    );

RoundButton _end(Discussion talk, {bool small = false, bool named = false}) =>
    RoundButton(
      talk.running.value ? 'End' : 'Close',
      talk.close,
      icon: Icons.close_rounded,
      isRed: talk.running.value,
      small: small,
      named: named,
    );

/// The discussion about a chat, over the chat's canvas.
class TalkBar extends StatelessWidget {
  const TalkBar(this.talk, {super.key});
  final Discussion talk;

  static const _size = 12.5, _line = 1.35;
  static const _style = TextStyle(fontSize: _size, height: _line);
  static double _words(TextScaler scaler) => scaler.scale(_size) * _line * 2;

  /// Always the same, so that no word moves the paper.
  static double height(BuildContext context) =>
      math.max(46, 14 + _words(_scaler(context)));
  static TextScaler _scaler(BuildContext context) =>
      MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.5);

  @override
  Widget build(BuildContext context) => SizedBox(
    height: height(context),
    child: ListenableBuilder(
      listenable: talk,
      builder: (context, _) {
        final TalkState? state = talk.state;
        final activity = state?.activity;
        final said = state?.entries
            .where(
              (entry) =>
                  entry.kind == TalkEntryKind.user ||
                  entry.kind == TalkEntryKind.voice,
            )
            .lastOrNull;
        final words = switch (activity) {
          TalkActivity.listening ||
          TalkActivity.speaking ||
          TalkActivity.drawing
              when said?.kind == TalkEntryKind.voice && !_waits(state) =>
            said!.text,
          _ => _doing(talk),
        };
        return Padding(
          padding: const EdgeInsets.only(left: 14, right: 6),
          child: Row(
            children: [
              ExcludeSemantics(
                child: _Bars(moving: talk.isLive, count: 4, height: 14),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // The people talk without it.
                    if (activity != TalkActivity.talking)
                      Text(
                        'Voice AI ',
                        textScaler: _scaler(context),
                        style: _style.copyWith(fontWeight: FontWeight.w600),
                      ),
                    Expanded(
                      // Of many words the last ones show.
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: _words(_scaler(context)),
                        ),
                        child: SingleChildScrollView(
                          reverse: true,
                          physics: const NeverScrollableScrollPhysics(),
                          child: Text(
                            words,
                            textScaler: _scaler(context),
                            style: _style,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              _mute(talk, small: true),
              _end(talk, small: true),
            ],
          ),
        );
      },
    ),
  );
}

/// Who draws on the canvas of a discussion's chat: only the owner, or everybody.
class TalkDrawers extends StatelessWidget {
  const TalkDrawers(this.talk, this.canvas, {super.key});
  final Discussion talk;
  final ChatCanvas canvas;

  @override
  Widget build(BuildContext context) {
    final scaler = TalkBar._scaler(context);
    Widget words(String words) => Flexible(
      child: Text(
        words,
        textScaler: scaler,
        style: TalkBar._style.copyWith(color: AppColors.muted),
      ),
    );
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: TalkBar.height(context)),
      child: ListenableBuilder(
        listenable: Listenable.merge([talk, talk.shared, canvas]),
        builder: (context, _) {
          final state = talk.state, shared = talk.shared;
          final together = state?.canvas != null;
          Widget name(String name, Author by) =>
              PersonName(name, dot: InkDot(by, shared, canvas));
          return Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const SizedBox(width: 12),
              if (together && shared.isRefused)
                words(SharedCanvas.refusal)
              else if (together)
                // The button stays in sight, however many there are.
                Flexible(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      spacing: 6,
                      children: [
                        const PersonName('You', isMe: true),
                        for (final (:id, name: who) in state!.people)
                          name(who, Author.guest(id)),
                        if (state.voiceAI == TalkVoiceAI.here)
                          name('Voice AI', Author.voice),
                      ],
                    ),
                  ),
                )
              else
                words(state?.canvasTrouble ?? 'Only you see this canvas'),
              TextButton(
                onPressed: together
                    ? talk.drawAlone
                    : state?.startsCanvas == true
                    ? null
                    : talk.drawTogether,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  minimumSize: const Size(0, 40),
                ),
                child: Text(
                  together ? 'Draw Alone' : 'Draw Together',
                  textScaler: scaler,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// The small bar of the discussion or session whose page is away: a tap makes it
/// large again. The dash hides a discussion, but not while the others see the
/// screen. It takes no room while there is none.
class TalkPill extends StatelessWidget {
  const TalkPill(this.controller, {super.key});
  final WorkspaceController controller;

  static const _gap = 12.0;
  static final _name = TalkBar._style.copyWith(fontWeight: FontWeight.w600);

  /// With the room around it.
  static double height(BuildContext context) =>
      _gap + TalkBar.height(context) + _gap;

  /// What the first row of a chat leaves free for it.
  static double room(BuildContext context, WorkspaceController controller) =>
      controller.hasSmallBar ? height(context) - _gap : 0;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([controller.talk, controller.session]),
    builder: (context, _) => controller.hasSmallBar
        ? Padding(
            padding: const EdgeInsets.all(_gap),
            child: controller.talk.small.value
                ? _discussion(context)
                : _session(context),
          )
        : const SizedBox.shrink(),
  );

  Widget _discussion(BuildContext context) {
    final talk = controller.talk, state = talk.state;
    final over = !talk.running.value;
    final shares = state?.sharesScreen == true;
    return _bar(
      context,
      isLive: talk.isLive,
      name: over
          ? 'The discussion ended'
          : state?.waiting.isNotEmpty == true
          ? 'Waiting for you'
          : _with(state?.people.length ?? 0) ?? 'Discussion',
      over: over,
      about: _Time(state, before: shares ? 'Sharing your screen · ' : ''),
      onLarge: () => unawaited(showTalk(context, controller)),
      buttons: [
        _mute(talk, small: true),
        if (!shares)
          RoundButton('Hide', talk.hide, line: LineIcon.hide, small: true),
      ],
      end: _end(talk, small: true),
    );
  }

  Widget _session(BuildContext context) {
    final session = controller.session, state = session.state;
    final over = !session.running.value;
    return _bar(
      context,
      isLive: session.isOn && state?.muted != true,
      name: over
          ? 'The session ended'
          : _with(state?.people.length ?? 0) ?? 'Session',
      over: over,
      about: state?.sharesScreen == true
          ? const Text('Sharing your screen', style: _small)
          : null,
      onLarge: () => unawaited(showSession(context, controller)),
      buttons: [
        RoundButton.mute(
          session.isOn ? session.mute : null,
          muted: state?.muted == true,
          small: true,
        ),
      ],
      end: endButton(context, session, small: true),
    );
  }

  static String? _with(int others) =>
      others == 0 ? null : 'With $others other${others == 1 ? '' : 's'}';

  /// One that is [over] has only its [name], and can be closed.
  Widget _bar(
    BuildContext context, {
    required bool isLive,
    required String name,
    required bool over,
    required Widget? about,
    required VoidCallback onLarge,
    required List<Widget> buttons,
    required Widget end,
  }) => Material(
    key: const ValueKey('talk-pill'),
    color: AppColors.surface,
    elevation: 6,
    shadowColor: AppColors.ink.withValues(alpha: .5),
    shape: const StadiumBorder(side: BorderSide(color: AppColors.line)),
    clipBehavior: Clip.antiAlias,
    child: MediaQuery.withClampedTextScaling(
      // As in the bar over the canvas.
      maxScaleFactor: 1.5,
      child: LayoutBuilder(
        builder: (context, space) => Row(
          children: [
            Expanded(
              child: InkWell(
                onTap: onLarge,
                child: Container(
                  constraints: BoxConstraints(
                    minHeight: TalkBar.height(context),
                  ),
                  padding: const EdgeInsets.only(left: 15),
                  child: Row(
                    children: [
                      ExcludeSemantics(
                        child: _Bars(moving: isLive, count: 5, height: 14),
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: over
                            ? Text(
                                name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: _name,
                              )
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  // At 320 px large words are a little smaller.
                                  for (final words in [
                                    Text(name, style: _name),
                                    ?about,
                                  ])
                                    FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: words,
                                    ),
                                ],
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (!over) ...buttons,
            // A tap on the bar does that too.
            if (over ||
                space.maxWidth >=
                    214 + MediaQuery.textScalerOf(context).scale(96))
              RoundButton.large(onLarge),
            end,
            const SizedBox(width: 3),
          ],
        ),
      ),
    ),
  );
}

/// They say that it is on, not how loud it is.
class _Bars extends StatefulWidget {
  const _Bars({required this.moving, this.count = 7, this.height = 18});
  final bool moving;
  final int count;
  final double height;
  @override
  State<_Bars> createState() => _BarsState();
}

class _BarsState extends State<_Bars> with SingleTickerProviderStateMixin {
  // Up and down in 1.8, 1.2 or 1.5 seconds: all of them are where they began
  // after 18.
  static const _round = Duration(seconds: 18);
  static const _beats = [10, 15, 12, 15, 10, 12, 10];
  late final _time = AnimationController(vsync: this, duration: _round);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _move();
  }

  @override
  void didUpdateWidget(_Bars old) {
    super.didUpdateWidget(old);
    if (old.moving != widget.moving) _move();
  }

  bool get _calm => MediaQuery.disableAnimationsOf(context);
  void _move() => widget.moving && !_calm ? _time.repeat() : _time.stop();

  @override
  void dispose() {
    _time.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _time,
    builder: (context, _) => SizedBox(
      height: widget.height,
      child: Row(
        spacing: 3,
        children: [
          for (final beats in _beats.take(widget.count))
            Container(
              width: 3,
              height: widget.height * _part(beats),
              decoration: BoxDecoration(
                color: AppColors.deep,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
        ],
      ),
    ),
  );

  double _part(int beats) => _calm
      ? .6
      : widget.moving
      ? .65 - .35 * math.cos(_time.value * beats * 2 * math.pi)
      : .3;
}
