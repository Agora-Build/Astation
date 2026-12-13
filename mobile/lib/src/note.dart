import 'package:flutter/material.dart';

import 'theme.dart';

OverlayEntry? _shown;

/// One short line that drops in under the page title, then fades away. A
/// step that went through is brief, as the page already shows it; one that
/// didn't stays long enough to read. A new note replaces the one showing,
/// and a tap dismisses it.
///
/// [below] is the page's title row; without it the note sits under the
/// status bar, clear of the camera.
void showNote(
  BuildContext context,
  String text, {
  bool problem = false,
  GlobalKey? below,
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  // A page's own MediaQuery has the safe area taken out; the view's has not.
  var top = MediaQueryData.fromView(View.of(context)).padding.top + 8;
  final title = below?.currentContext?.findRenderObject();
  if (title is RenderBox && title.attached) {
    top = title.localToGlobal(Offset(0, title.size.height)).dy + 8;
  }
  _dismiss();
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => Positioned(
      top: top,
      left: 16,
      right: 16,
      child: _Note(
        text: text,
        problem: problem,
        hold: problem
            ? const Duration(seconds: 4)
            : const Duration(milliseconds: 1600),
        onDone: () {
          if (identical(_shown, entry)) _dismiss();
        },
      ),
    ),
  );
  _shown = entry;
  overlay.insert(entry);
}

void _dismiss() {
  final entry = _shown;
  _shown = null;
  if (entry != null && entry.mounted) entry.remove();
}

class _Note extends StatefulWidget {
  const _Note({
    required this.text,
    required this.problem,
    required this.hold,
    required this.onDone,
  });

  final String text;
  final bool problem;
  final Duration hold;
  final VoidCallback onDone;

  @override
  State<_Note> createState() => _NoteState();
}

class _NoteState extends State<_Note> with SingleTickerProviderStateMixin {
  static const _in = Duration(milliseconds: 200);
  static const _out = Duration(milliseconds: 220);

  late final AnimationController _life = AnimationController(
    vsync: this,
    duration: _in + widget.hold + _out,
  )..forward().whenComplete(widget.onDone);

  // How shown the note is over its life: in, held, out.
  late final Animation<double> _shown = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(
        begin: 0.0,
        end: 1.0,
      ).chain(CurveTween(curve: Curves.easeOutCubic)),
      weight: _in.inMilliseconds.toDouble(),
    ),
    TweenSequenceItem(
      tween: ConstantTween(1.0),
      weight: widget.hold.inMilliseconds.toDouble(),
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 1.0,
        end: 0.0,
      ).chain(CurveTween(curve: Curves.easeIn)),
      weight: _out.inMilliseconds.toDouble(),
    ),
  ]).animate(_life);

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Center(
    child: AnimatedBuilder(
      animation: _shown,
      builder: (context, child) => Opacity(
        opacity: _shown.value,
        child: Transform.translate(
          offset: Offset(0, -8 * (1 - _shown.value)),
          child: child,
        ),
      ),
      child: GestureDetector(
        onTap: widget.onDone,
        child: Semantics(
          liveRegion: true,
          child: Material(
            key: const ValueKey('note'),
            color: widget.problem ? AppColors.amber : AppColors.deep,
            elevation: 3,
            shadowColor: AppColors.ink.withValues(alpha: .25),
            borderRadius: BorderRadius.circular(14),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                child: Text(
                  widget.text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: AppColors.surface,
                    fontSize: 14,
                    height: 1.4,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
