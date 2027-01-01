import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';
import 'voice_input.dart';

/// While a finger holds [child] down, the phone listens.
class HoldToSpeak extends StatelessWidget {
  const HoldToSpeak(
    this.voice, {
    super.key,
    required this.start,
    this.selectsText = false,
    required this.child,
  });
  final VoiceInput voice;
  final VoidCallback? start;

  /// With the keyboard open, a hold selects words or pastes, as in any app.
  final bool selectsText;
  final Widget child;

  void _hold(int pointer) {
    voice.held = true;
    HapticFeedback.mediumImpact();
    // What is held goes or changes as soon as it listens, so it can't tell.
    final fingers = GestureBinding.instance.pointerRouter;
    late final PointerRoute follow;
    follow = (event) {
      if (event is! PointerUpEvent && event is! PointerCancelEvent) return;
      fingers.removeRoute(pointer, follow);
      voice.letGo();
    };
    fingers.addRoute(pointer, follow);
    start!();
  }

  @override
  Widget build(BuildContext context) => RawGestureDetector(
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    gestures: {
      if (start != null)
        _Hold: GestureRecognizerFactoryWithHandlers<_Hold>(
          _Hold.new,
          (hold) => hold
            ..isOffered = (() =>
                !selectsText || View.of(context).viewInsets.bottom == 0)
            ..onLongPress = () => _hold(hold.primaryPointer!),
        ),
    },
    child: child,
  );
}

/// Shorter than the text box's own.
class _Hold extends LongPressGestureRecognizer {
  _Hold() : super(duration: const Duration(milliseconds: 400));
  late bool Function() isOffered;

  @override
  bool isPointerAllowed(PointerDownEvent event) =>
      isOffered() && super.isPointerAllowed(event);
}

/// The microphone in the message box. After a tap it listens until ✓ or ×, and
/// held down until it is let go.
class VoiceButton extends StatelessWidget {
  const VoiceButton(this.voice, {super.key, required this.onPressed});
  final VoiceInput voice;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => HoldToSpeak(
    voice,
    start: onPressed,
    child: TooltipTheme(
      // Its name doesn't come instead.
      data: const TooltipThemeData(triggerMode: TooltipTriggerMode.manual),
      child: IconButton(
        tooltip: 'Voice input',
        icon: const Icon(Icons.mic_none_rounded, size: 20),
        visualDensity: VisualDensity.compact,
        style: IconButton.styleFrom(
          backgroundColor: AppColors.sage,
          foregroundColor: AppColors.ink,
        ),
        onPressed: onPressed,
      ),
    ),
  );
}

/// Under the words while the owner speaks: × drops them, ✓ keeps them. Neither
/// is there while a finger holds.
class ListeningRow extends StatelessWidget {
  const ListeningRow(this.voice, {super.key});
  final VoiceInput voice;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      if (!voice.held)
        _button(
          label: 'Cancel',
          icon: Icons.close_rounded,
          color: AppColors.sage,
          onPressed: voice.cancel,
        ),
      const SizedBox(width: 10),
      ExcludeSemantics(child: _Loudness(voice.finishing ? null : voice.level)),
      const SizedBox(width: 10),
      Expanded(
        child: Text.rich(
          TextSpan(
            text: voice.finishing
                ? 'Writing…'
                : voice.level == null
                ? 'Starting…'
                : 'Listening ',
            style: const TextStyle(fontWeight: FontWeight.w600),
            children: [
              if (!voice.finishing && voice.level != null)
                WidgetSpan(
                  alignment: PlaceholderAlignment.baseline,
                  baseline: TextBaseline.alphabetic,
                  child: RunningClock(voice.since),
                ),
              if (!voice.finishing && voice.held)
                const TextSpan(
                  text: '  Release to stop',
                  style: TextStyle(
                    fontWeight: FontWeight.w400,
                    fontSize: 13,
                    color: AppColors.muted,
                  ),
                ),
            ],
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      if (voice.held)
        const SizedBox.square(
          dimension: 48,
          child: Center(
            child: CircleAvatar(
              radius: 20,
              backgroundColor: AppColors.deep,
              child: Icon(Icons.mic_rounded, size: 20, color: Colors.white),
            ),
          ),
        )
      else
        _button(
          label: 'Done',
          icon: Icons.check_rounded,
          color: AppColors.deep,
          ink: Colors.white,
          onPressed: voice.finishing ? null : voice.done,
        ),
    ],
  );

  Widget _button({
    required String label,
    required IconData icon,
    required Color color,
    Color ink = AppColors.ink,
    required VoidCallback? onPressed,
  }) => IconButton.filled(
    tooltip: label,
    onPressed: onPressed,
    style: IconButton.styleFrom(
      backgroundColor: color,
      foregroundColor: ink,
      disabledBackgroundColor: AppColors.sage,
      disabledForegroundColor: AppColors.muted,
      minimumSize: const Size(40, 40),
      fixedSize: const Size(40, 40),
    ),
    icon: Icon(icon, size: 20),
  );
}

/// Minutes and seconds since then.
class RunningClock extends StatefulWidget {
  const RunningClock(this.since, {super.key, this.before = ''});
  final DateTime since;
  final String before;
  @override
  State<RunningClock> createState() => _ClockState();
}

class _ClockState extends State<RunningClock> {
  late final _tick = Timer.periodic(
    const Duration(milliseconds: 500),
    (_) => setState(() {}),
  );

  @override
  void initState() {
    super.initState();
    _tick;
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final seconds = DateTime.now().difference(widget.since).inSeconds;
    return Text(
      '${widget.before}${seconds ~/ 60}:${'${seconds % 60}'.padLeft(2, '0')}',
      style: const TextStyle(
        fontSize: 12.5,
        color: AppColors.muted,
        fontFeatures: [FontFeature.tabularFigures()],
      ),
    );
  }
}

/// The last moments, the newest at the right: it moves when the phone hears
/// something.
class _Loudness extends StatefulWidget {
  const _Loudness(this.level);
  final ValueListenable<double>? level;
  @override
  State<_Loudness> createState() => _LoudnessState();
}

class _LoudnessState extends State<_Loudness> {
  final _bars = List.filled(7, 0.0, growable: true);

  @override
  void initState() {
    super.initState();
    widget.level?.addListener(_heard);
  }

  @override
  void didUpdateWidget(_Loudness old) {
    super.didUpdateWidget(old);
    if (old.level == widget.level) return;
    old.level?.removeListener(_heard);
    widget.level?.addListener(_heard);
    if (widget.level == null) _bars.fillRange(0, _bars.length, 0);
  }

  @override
  void dispose() {
    widget.level?.removeListener(_heard);
    super.dispose();
  }

  void _heard() => setState(
    () => _bars
      ..removeAt(0)
      ..add(widget.level!.value),
  );

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 20,
    child: Row(
      spacing: 3,
      children: [
        for (final bar in _bars)
          Container(
            width: 3,
            height: 4 + 16 * bar,
            decoration: BoxDecoration(
              color: AppColors.deep,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
      ],
    ),
  );
}

/// Offers the speech model. True once it is on the phone.
Future<bool?> showSpeechModelSheet(BuildContext context, VoiceInput voice) =>
    showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _SpeechModel(voice),
    );

class _SpeechModel extends StatefulWidget {
  const _SpeechModel(this.voice);
  final VoiceInput voice;
  @override
  State<_SpeechModel> createState() => _SpeechModelState();
}

class _SpeechModelState extends State<_SpeechModel> {
  StreamSubscription<int>? _download;
  // In MB, so it moves a few hundred times at most.
  int _done = 0;
  String? _problem;

  int get _all => _mb(widget.voice.modelBytes);
  static int _mb(int bytes) => bytes ~/ 1000000;

  @override
  void dispose() {
    unawaited(_download?.cancel());
    super.dispose();
  }

  void _start() => setState(() {
    _problem = null;
    _download = widget.voice.getModel().listen(
      (bytes) {
        if (_mb(bytes) != _done) setState(() => _done = _mb(bytes));
      },
      onError: (_) => setState(() {
        _download = null;
        _problem = 'The download stopped. Try again to go on from there.';
      }),
      onDone: () {
        // Not when the owner just closed the sheet: that would close the chat.
        if (mounted && ModalRoute.isCurrentOf(context) == true) {
          Navigator.pop(context, true);
        }
      },
      cancelOnError: true,
    );
  });

  @override
  Widget build(BuildContext context) {
    final loading = _download != null;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        20,
        0,
        20,
        20 + MediaQuery.paddingOf(context).bottom,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Voice input',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Your words, written down on this phone.',
                      style: TextStyle(fontSize: 12.5, color: AppColors.muted),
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
          const Divider(height: 24),
          Text(
            'This needs a speech model, about $_all MB, downloaded once. It '
            'takes Chinese and English, also mixed in one sentence.',
          ),
          const SizedBox(height: 10),
          const Text('Your voice stays on this phone.'),
          const SizedBox(height: 16),
          if (loading) ...[
            LinearProgressIndicator(
              value: _done / _all,
              color: AppColors.deep,
              backgroundColor: AppColors.sage,
              borderRadius: BorderRadius.circular(2),
            ),
            const SizedBox(height: 6),
            Text(
              'Downloading · $_done of $_all MB',
              style: const TextStyle(fontSize: 12.5, color: AppColors.muted),
            ),
            const SizedBox(height: 12),
          ] else if (_problem case final problem?) ...[
            Text(
              problem,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            const SizedBox(height: 12),
          ],
          Wrap(
            spacing: 8,
            children: [
              if (!loading)
                FilledButton(
                  onPressed: _start,
                  child: Text(_problem == null ? 'Download' : 'Try Again'),
                ),
              OutlinedButton(
                onPressed: () => Navigator.pop(context),
                child: Text(loading ? 'Cancel' : 'Not now'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
