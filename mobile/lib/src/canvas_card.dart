import 'package:flutter/material.dart' hide Ink;

import 'canvas.dart';
import 'canvas_blocks.dart';
import 'canvas_painting.dart';
import 'line_icon.dart';
import 'theme.dart';

/// What stands in the chat for a block of the agent's that draws: the newest one
/// is the canvas as it is now, any other one a line.
class CanvasAnswer extends StatelessWidget {
  const CanvasAnswer({
    super.key,
    required this.canvas,
    required this.agent,
    required this.message,
    required this.block,
    required this.part,
    required this.writing,
    required this.onOpen,
  });
  final ChatCanvas canvas;
  final String agent, message;

  /// Which one of the message's.
  final int block;
  final MessagePart part;
  final bool writing;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: canvas,
    builder: (context, _) {
      if (!canvas.isReady) return const SizedBox.shrink();
      final drawn = canvas.drawn(message, block);
      if (canvas.hasCard(message, block)) {
        final drawing = canvas.isAgentDrawing;
        return CanvasCard(
          canvas,
          drawing
              ? '$agent is drawing'
              : canvas.isUnseen
              ? '$agent hasn’t seen your changes'
              : drew(agent, drawn!),
          drawing: drawing,
          onPressed: onOpen,
        );
      }
      if (drawn != null) return CanvasLine('Drew on the canvas', onOpen);
      return CanvasLine(
        part.closed && ChatCanvas.changesIn(part.text) != null
            ? '$agent drew on a canvas.'
            : !part.closed && writing
            ? '$agent is drawing'
            : '$agent’s drawing couldn’t be read.',
      );
    },
  );
}

const voiceAI = 'The voice AI';

/// "Claude drew 5 things. 1 change didn't fit."
String drew(String who, DrawnBlock block) {
  final (:things, :out) = block;
  final what = switch (things) {
    // It only took things away, or nothing fitted.
    0 => '$who drew on the canvas',
    1 => '$who drew 1 thing',
    _ => '$who drew $things things',
  };
  return out == 0
      ? what
      : '$what. ${out == 1 ? '1 change' : '$out changes'} didn’t fit.';
}

/// The part of a canvas that has something on it, always of the same shape, and
/// a line of words. All of it is one button, but for "Leave It Out".
class CanvasCard extends StatefulWidget {
  const CanvasCard(
    this.canvas,
    this.words, {
    super.key,
    this.drawing = false,
    this.onLeaveOut,
    required this.onPressed,
  });
  final ChatCanvas canvas;
  final String words;
  final bool drawing;
  final VoidCallback? onLeaveOut;
  final VoidCallback onPressed;

  @override
  State<CanvasCard> createState() => _CanvasCardState();
}

class _CanvasCardState extends State<CanvasCard> {
  late var _things = FinishedThings(widget.canvas);

  @override
  void didUpdateWidget(CanvasCard old) {
    super.didUpdateWidget(old);
    if (old.canvas == widget.canvas) return;
    _things.drop();
    _things = FinishedThings(widget.canvas);
  }

  @override
  void dispose() {
    _things.drop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final border = BorderRadius.circular(11);
    final leaveOut = widget.onLeaveOut;
    return Semantics(
      container: true,
      child: Material(
        color: AppColors.surface,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          side: const BorderSide(color: AppColors.line),
          borderRadius: border,
        ),
        child: InkWell(
          onTap: widget.onPressed,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AspectRatio(
                aspectRatio: 5 / 3,
                child: ColoredBox(
                  color: Colors.white,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: _Painter(
                        widget.canvas,
                        _things,
                        MediaQuery.devicePixelRatioOf(context),
                      ),
                    ),
                  ),
                ),
              ),
              const Divider(height: 1),
              if (leaveOut == null)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 7,
                  ),
                  child: _Words(
                    widget.words,
                    drawing: widget.drawing,
                    color: AppColors.ink,
                    action: const _Action('Open'),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(left: 11, right: 3),
                  // Larger words stand under each other.
                  child: OverflowBar(
                    alignment: MainAxisAlignment.spaceBetween,
                    overflowAlignment: OverflowBarAlignment.end,
                    children: [
                      _Words(widget.words),
                      TextButton(
                        onPressed: leaveOut,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 40),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: const _Action('Leave It Out'),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Painter extends CustomPainter {
  _Painter(this.canvas, this.things, this.pixels) : super(repaint: canvas);
  final ChatCanvas canvas;
  final FinishedThings things;
  final double pixels;

  @override
  void paint(Canvas on, Size size) =>
      things.paint(on, size, pixels, part: canvas.used);

  @override
  bool shouldRepaint(_Painter old) => true;
}

/// One line about a drawing, which opens the canvas when there is one here.
class CanvasLine extends StatelessWidget {
  const CanvasLine(this.words, [this.onPressed]) : super(key: null);
  final String words;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: _Words(
          words,
          action: onPressed == null ? null : const _Action('Open'),
        ),
      ),
    ),
  );
}

class _Words extends StatelessWidget {
  const _Words(
    this.words, {
    this.drawing = false,
    this.color = AppColors.muted,
    this.action,
  });
  final String words;
  final bool drawing;
  final Color color;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox.square(
        dimension: 16,
        child: drawing
            ? const Center(child: BeatingDot())
            : const CustomPaint(
                painter: LineIcon(LineIcon.canvas, color: AppColors.muted),
              ),
      ),
      const SizedBox(width: 7),
      Flexible(
        fit: action == null ? FlexFit.loose : FlexFit.tight,
        child: Text(words, style: TextStyle(fontSize: 13, color: color)),
      ),
      ?action,
    ],
  );
}

class _Action extends StatelessWidget {
  const _Action(this.words);
  final String words;

  @override
  Widget build(BuildContext context) => Text(
    words,
    style: const TextStyle(
      fontFamily: 'PlexSans',
      fontSize: 13,
      fontWeight: FontWeight.w600,
      color: AppColors.deep,
    ),
  );
}

/// Purple, as what an AI draws. It beats while the AI does.
class BeatingDot extends StatefulWidget {
  const BeatingDot({super.key, this.beating = true});
  final bool beating;

  @override
  State<BeatingDot> createState() => _BeatingDotState();
}

class _BeatingDotState extends State<BeatingDot>
    with SingleTickerProviderStateMixin {
  late final _beat = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
  );

  void _move() {
    if (widget.beating && !MediaQuery.disableAnimationsOf(context)) {
      _beat.repeat(reverse: true);
    } else {
      _beat.value = 0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _move();
  }

  @override
  void didUpdateWidget(BeatingDot old) {
    super.didUpdateWidget(old);
    if (old.beating != widget.beating) _move();
  }

  @override
  void dispose() {
    _beat.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _beat.drive(Tween(begin: 1, end: .25)),
    child: Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        color: Ink.purple.color,
        shape: BoxShape.circle,
      ),
    ),
  );
}
