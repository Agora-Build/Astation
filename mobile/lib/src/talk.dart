import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'activity.dart';
import 'controller.dart';
import 'discussion.dart';
import 'models.dart';
import 'reveal.dart';
import 'theme.dart';
import 'voice_box.dart';

/// Starts a discussion about [target]'s chat, or comes back to the one that
/// runs.
Future<void> showTalk(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target,
) async {
  final talk = controller.talk;
  unawaited(talk.open(target));
  if (talk.page == null) return;
  talk.shown = true;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: false,
    builder: (_) => _TalkPanel(controller),
  );
  talk.hide();
}

/// The sound wave in the message box. It keeps the accent colour while a
/// discussion [running] behind the chat waits for the owner.
class TalkButton extends StatelessWidget {
  const TalkButton({super.key, required this.running, this.onPressed});
  final bool running;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => IconButton.filled(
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
    if (_talk.page != null) return setState(() => _page = _content());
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
    TalkPage.talk => _Live(widget.controller, _talk.state),
  };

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
                  title: 'Real-time discussion',
                  hint: small
                      ? null
                      : 'In any language. The agents don’t hear it.',
                  onClose: _talk.close,
                ),
                const Divider(height: 1),
              ],
              Expanded(child: _page),
            ],
          ),
        );
      },
    );
  }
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
            'runs in the cloud and uses minutes of your Agora project. You are '
            'asked once per repo.',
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
  const _Live(this.controller, this.state);
  final WorkspaceController controller;

  /// Null until the phone's native side has begun it.
  final TalkState? state;
  @override
  State<_Live> createState() => _LiveState();
}

class _LiveState extends State<_Live> {
  final _scroll = ScrollController();

  /// The card the owner writes in.
  int? _edited;

  Discussion get _talk => widget.controller.talk;
  static TalkEntry? _open(TalkState? state) => state?.entries
      .where((entry) => entry.card == TalkCardState.open)
      .lastOrNull;

  @override
  void didUpdateWidget(_Live old) {
    super.didUpdateWidget(old);
    final card = _open(widget.state)?.id;
    final written = _edited != null && _edited != card;
    if (written) _edited = null;
    // A question for the owner, who may be reading further up.
    final asked = card != null && card != _open(old.state)?.id;
    if (!written && !asked) return;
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

  void _edit(TalkEntry card) {
    _talk.editCard();
    setState(() => _edited = card.id);
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final known = state?.knownUpTo;
    final upTo = known == null
        ? ''
        : ' up to ${activityTime(known, widget.controller.now(), MaterialLocalizations.of(context), use24Hour: MediaQuery.alwaysUse24HourFormatOf(context))}';
    final words = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 11,
      children: [
        const Center(
          child: Text(
            'Now',
            style: TextStyle(fontSize: 12, color: AppColors.muted),
          ),
        ),
        _Line(
          Icons.check_rounded,
          'Knows ${_talk.agent}’s latest: this chat$upTo',
        ),
        for (final entry in state?.entries ?? const <TalkEntry>[])
          KeyedSubtree(key: ValueKey(entry.id), child: _entry(entry)),
      ],
    );
    return LayoutBuilder(
      builder: (context, space) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: CustomScrollView(
              controller: _scroll,
              // What comes under a card must not move it while the owner
              // writes.
              physics: _edited == null ? const StayAtEndPhysics() : null,
              slivers: [
                SliverPadding(
                  padding: _padding,
                  sliver: SliverToBoxAdapter(child: words),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          if (state?.phase == TalkPhase.over)
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: space.maxHeight * .7),
              child: _Reason(state!.why),
            )
          else
            _Bottom(_talk, state),
        ],
      ),
    );
  }

  Widget _entry(TalkEntry entry) => switch (entry.kind) {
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
    TalkEntryKind.voice => Text(entry.text, style: _body),
    TalkEntryKind.asked => _Line(Icons.send_outlined, entry.text),
    TalkEntryKind.news => _Line(Icons.check_rounded, entry.text),
    TalkEntryKind.trouble => _Line(Icons.error_outline_rounded, entry.text),
    TalkEntryKind.card => _Card(
      _talk,
      entry,
      onEdit: _edited == entry.id ? null : () => _edit(entry),
    ),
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
      Expanded(
        child: Text(
          text,
          style: const TextStyle(
            fontSize: 12.5,
            height: 1.4,
            color: AppColors.muted,
          ),
        ),
      ),
    ],
  );
}

/// What the voice AI wants to send. Nothing goes without the owner's yes.
class _Card extends StatefulWidget {
  const _Card(this.talk, this.entry, {required this.onEdit});
  final Discussion talk;
  final TalkEntry entry;

  /// Null while the owner writes in it.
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
    final TalkEntry(:text, :card, :problem) = widget.entry;
    final agent = widget.talk.agent;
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
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
          color: AppColors.paper,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.line),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 7,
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
            if (problem != null)
              Text(
                open ? problem : '$problem It waits in the chat.',
                style: const TextStyle(fontSize: 12.5, color: AppColors.muted),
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
      ),
    );
  }
}

class _Bottom extends StatelessWidget {
  const _Bottom(this.talk, this.state);
  final Discussion talk;
  final TalkState? state;

  @override
  Widget build(BuildContext context) {
    final on = state?.phase == TalkPhase.on;
    final muted = state?.muted == true;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 4, 12, 4),
      child: Row(
        children: [
          ExcludeSemantics(child: _Bars(moving: on && !muted)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(switch (state?.activity ?? TalkActivity.starting) {
                  TalkActivity.starting => 'Starting…',
                  TalkActivity.listening => 'Listening',
                  TalkActivity.speaking => 'Speaking',
                  TalkActivity.asking => 'Asking ${talk.agent}',
                  TalkActivity.confirming => 'Say “send it”',
                  TalkActivity.muted => 'Muted',
                }, style: const TextStyle(fontWeight: FontWeight.w600)),
                switch (state?.startedAt) {
                  final since? => RunningClock(since),
                  null => const Text(
                    '0:00',
                    style: TextStyle(fontSize: 12.5, color: AppColors.muted),
                  ),
                },
              ],
            ),
          ),
          _round(
            label: muted ? 'Unmute' : 'Mute',
            icon: muted ? Icons.mic_off_rounded : Icons.mic_none_rounded,
            color: AppColors.sage,
            ink: AppColors.ink,
            onPressed: on ? talk.mute : null,
          ),
          _round(
            label: 'End',
            icon: Icons.close_rounded,
            color: const Color(0xFFD0302A),
            ink: Colors.white,
            onPressed: talk.close,
          ),
        ],
      ),
    );
  }

  Widget _round({
    required String label,
    required IconData icon,
    required Color color,
    required Color ink,
    required VoidCallback? onPressed,
  }) => IconButton.filled(
    tooltip: label,
    onPressed: onPressed,
    style: IconButton.styleFrom(
      backgroundColor: color,
      foregroundColor: ink,
      disabledBackgroundColor: color,
      minimumSize: const Size(40, 40),
      fixedSize: const Size(40, 40),
    ),
    icon: Icon(icon, size: 20),
  );
}

/// They say that it is on, not how loud it is.
class _Bars extends StatefulWidget {
  const _Bars({required this.moving});
  final bool moving;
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
      height: 18,
      child: Row(
        spacing: 3,
        children: [
          for (final beats in _beats)
            Container(
              width: 3,
              height: 18 * _part(beats),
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
