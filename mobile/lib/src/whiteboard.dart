import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'controller.dart';
import 'drawing.dart';
import 'models.dart';
import 'note.dart';
import 'theme.dart';

/// The whiteboard of [target]'s chat, over the whole screen, until it is closed
/// or its picture is on the way to the [agent]. The line under the paper is the
/// chat's message box in one line, so its words are never in two places.
Future<void> showWhiteboard(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target, {
  required String agent,
}) async {
  await Navigator.push(
    context,
    MaterialPageRoute<void>(
      // An iPhone closes no such page with a swipe from the edge.
      fullscreenDialog: true,
      builder: (_) => _Whiteboard(controller, target, agent),
    ),
  );
  if (controller.selected == target) {
    controller.fillBox(target, controller.draft(target));
  }
}

class _Whiteboard extends StatefulWidget {
  const _Whiteboard(this.controller, this.target, this.agent);
  final WorkspaceController controller;
  final AgentTarget target;
  final String agent;

  @override
  State<_Whiteboard> createState() => _WhiteboardState();
}

class _WhiteboardState extends State<_Whiteboard> {
  // Notes drop in under this row.
  final _title = GlobalKey();
  final _words = TextEditingController();
  late final Drawing _drawing;
  late final _FinishedLines _finished;
  late final AppLifecycleListener _app;
  Pen _held = Pen.black;
  Size _paper = Size.zero;

  /// The line being drawn, the finger that draws it, and its newest points.
  Line? _line;
  int? _finger;
  final _drawn = ValueNotifier(0);

  /// Android took the last line's finger, which it does for its back swipe.
  bool _taken = false;
  bool _sending = false;

  WorkspaceController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _drawing = _controller.earlier.drawing(widget.target);
    _finished = _FinishedLines(_drawing);
    _controller.addListener(_closeWithChat);
    // The system may have thrown the picture away meanwhile.
    _app = AppLifecycleListener(
      onResume: () => setState(() => _finished.drop()),
    );
  }

  @override
  void dispose() {
    _controller.removeListener(_closeWithChat);
    _app.dispose();
    _words.dispose();
    _drawn.dispose();
    _finished.drop();
    super.dispose();
  }

  void _closeWithChat() {
    if (_controller.selected != widget.target) _close();
  }

  void _close() {
    _finish();
    if (ModalRoute.isCurrentOf(context) == true) Navigator.pop(context);
  }

  void _start(PointerDownEvent event) {
    if (_finger != null || _sending) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _taken = false;
      _finger = event.pointer;
      _line = Line(_held, [_on(event.localPosition)]);
    });
  }

  void _go(PointerMoveEvent event) {
    if (event.pointer != _finger) return;
    if (_line!.goTo(_on(event.localPosition))) _drawn.value++;
  }

  /// Where the finger is on the paper, or on its edge when beside it.
  Offset _on(Offset finger) {
    double within(double at, double end) =>
        math.max(Drawing.edge, math.min(at, end - Drawing.edge));
    final width = _paper.width;
    return Offset(
      within(finger.dx / width, 1),
      within(finger.dy / width, _paper.height / width),
    );
  }

  void _end(PointerEvent event) {
    if (event.pointer != _finger) return;
    _taken = event is PointerCancelEvent;
    _finish();
  }

  void _finish() {
    final line = _line;
    if (line == null) return;
    _finger = null;
    _line = null;
    _drawing.add(line);
  }

  Future<void> _send() async {
    setState(() => _sending = true);
    final sent = await _controller.sendDrawing(widget.target, _paper);
    if (!mounted) return;
    setState(() => _sending = false);
    if (sent) return _close();
    final why =
        _controller.error ?? _controller.fileNotes(widget.target).firstOrNull;
    if (why == null) return;
    showNote(context, why, problem: true, below: _title);
    _controller.clearError();
  }

  @override
  Widget build(BuildContext context) {
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (closed, _) {
        if (closed || _finger != null) return;
        if (!_taken) return _close();
        _taken = false;
      },
      child: Scaffold(
        backgroundColor: AppColors.surface,
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, space) {
              // On its side, or with large text.
              final small =
                  space.maxHeight <
                  140 + MediaQuery.textScalerOf(context).scale(100);
              return ListenableBuilder(
                listenable: Listenable.merge([_controller, _drawing]),
                builder: (context, _) => Column(
                  children: [
                    // The keyboard then leaves room only for the words.
                    if (!small || !keyboard) ...[
                      _bar(),
                      const Divider(height: 1),
                    ],
                    Expanded(child: _board(keyboard)),
                    if (!small || !keyboard) ...[
                      const Divider(height: 1),
                      _pens(),
                    ],
                    _wordsAndSend(space.maxWidth / 2),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _bar() => Padding(
    key: _title,
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: Row(
      children: [
        _button('Close', Icons.close_rounded, _close),
        const Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              'Whiteboard',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ),
        ),
        _button(
          'One step back',
          Icons.undo_rounded,
          _drawing.canGoBack && !_sending ? _drawing.goBack : null,
        ),
        _button(
          'One step forward',
          Icons.redo_rounded,
          _drawing.canGoForward && !_sending ? _drawing.goForward : null,
        ),
      ],
    ),
  );

  Widget _button(String label, IconData icon, VoidCallback? onPressed) =>
      IconButton(
        tooltip: label,
        onPressed: onPressed,
        color: AppColors.ink,
        disabledColor: AppColors.ink.withValues(alpha: .3),
        icon: Icon(icon, size: 20),
      );

  Widget _board(bool keyboard) => LayoutBuilder(
    builder: (context, space) {
      // It has the room's width, and less only when a line made in another size
      // would be out of sight. The keyboard covers it only for a while.
      final fits = keyboard && !_paper.isEmpty
          ? _paper.width
          : space.maxHeight / _drawing.height;
      _paper = Size(math.min(space.maxWidth, fits), space.maxHeight);
      return ColoredBox(
        color: AppColors.line,
        child: Center(
          child: SizedBox.fromSize(
            key: const ValueKey('paper'),
            size: _paper,
            child: _sheet(),
          ),
        ),
      );
    },
  );

  Widget _sheet() => Semantics(
    label: 'Drawing',
    image: true,
    child: Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _start,
      onPointerMove: _go,
      onPointerUp: _end,
      onPointerCancel: _end,
      child: ColoredBox(
        color: Colors.white,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_drawing.isEmpty && _line == null)
              const Center(
                child: Text(
                  'Draw here',
                  style: TextStyle(fontSize: 14.5, color: Color(0xFF9A9AA2)),
                ),
              ),
            RepaintBoundary(
              child: CustomPaint(
                painter: _Lines(
                  _finished,
                  () => _line,
                  Listenable.merge([_drawing, _drawn]),
                  height: MediaQuery.sizeOf(context).height,
                  pixels: MediaQuery.devicePixelRatioOf(context),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _pens() => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (final (pen, label) in const [
          (Pen.black, 'Black pen'),
          (Pen.red, 'Red pen'),
          (Pen.blue, 'Blue pen'),
          (Pen.green, 'Green pen'),
        ])
          _pen(
            pen,
            label,
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                color: pen.color,
                shape: BoxShape.circle,
              ),
            ),
          ),
        Container(
          width: 1,
          height: 18,
          margin: const EdgeInsets.symmetric(horizontal: 6),
          color: AppColors.line,
        ),
        _pen(
          Pen.eraser,
          'Eraser',
          const CustomPaint(
            size: Size.square(20),
            painter: LineIcon(LineIcon.eraser),
          ),
        ),
        _tool(
          'Clear',
          const Icon(Icons.delete_outline_rounded, size: 20),
          _drawing.isEmpty || _sending ? null : _drawing.clear,
        ),
      ],
    ),
  );

  Widget _pen(Pen pen, String label, Widget icon) => _tool(
    label,
    Container(
      width: 32,
      height: 32,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: _held == pen
            ? Border.all(color: AppColors.deep, width: 2)
            : null,
      ),
      child: icon,
    ),
    () => setState(() => _held = pen),
    selected: _held == pen,
  );

  Widget _tool(
    String label,
    Widget icon,
    VoidCallback? onPressed, {
    bool? selected,
  }) => IconButton(
    tooltip: label,
    isSelected: selected,
    onPressed: onPressed,
    style: IconButton.styleFrom(
      foregroundColor: AppColors.ink,
      disabledForegroundColor: AppColors.ink.withValues(alpha: .3),
      fixedSize: const Size(42, 44),
      minimumSize: Size.zero,
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    icon: icon,
  );

  Widget _wordsAndSend(double half) {
    final words = _controller.draft(widget.target);
    if (_words.text != words) {
      _words.value = TextEditingValue(
        text: words,
        selection: TextSelection.collapsed(offset: words.length),
      );
    }
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(20),
      borderSide: BorderSide(color: color),
    );
    return Padding(
      key: const ValueKey('words'),
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _words,
              onChanged: (words) => _controller.saveDraft(widget.target, words),
              textCapitalization: TextCapitalization.sentences,
              textInputAction: TextInputAction.done,
              // The box's own line breaks stay.
              minLines: 1,
              maxLines: 3,
              style: const TextStyle(fontSize: 15),
              decoration: InputDecoration(
                hintText: 'What should ${widget.agent} do?',
                hintMaxLines: 1,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                enabledBorder: border(AppColors.line),
                focusedBorder: border(AppColors.deep),
              ),
            ),
          ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: half),
            child: FilledButton(
              onPressed:
                  !_drawing.isEmpty &&
                      _finger == null &&
                      !_sending &&
                      _controller.pickingFiles == null &&
                      _controller.canOperate(widget.target)
                  ? _send
                  : null,
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 40),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: const StadiumBorder(),
                textStyle: const TextStyle(
                  fontFamily: 'PlexSans',
                  fontSize: 15,
                ),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('Send to ${widget.agent}'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The finished lines as one picture, so that with hundreds of them only the
/// line being drawn is drawn anew.
class _FinishedLines {
  _FinishedLines(this._drawing);
  final Drawing _drawing;
  ui.Image? _picture;
  (int, double, double, double)? _of;

  /// Null of an empty drawing. [height] is that of the screen: the paper has
  /// room for less, and less still over the keyboard.
  ui.Image? picture(double width, double height, double pixels) {
    final of = (_drawing.version, width, height, pixels);
    if (of == _of) return _picture;
    drop();
    _of = of;
    if (_drawing.isEmpty) return null;
    final recorder = ui.PictureRecorder();
    _drawing.paint(Canvas(recorder), width * pixels);
    final lines = recorder.endRecording();
    _picture = lines.toImageSync(
      (width * pixels).ceil(),
      (height * pixels).ceil(),
    );
    lines.dispose();
    return _picture;
  }

  void drop() {
    _picture?.dispose();
    _picture = null;
    _of = null;
  }
}

class _Lines extends CustomPainter {
  _Lines(
    this.finished,
    this.line,
    Listenable changes, {
    required this.height,
    required this.pixels,
  }) : super(repaint: changes);
  final _FinishedLines finished;
  final Line? Function() line;
  final double height, pixels;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.clipRect(Offset.zero & size);
    if (finished.picture(size.width, height, pixels) case final picture?) {
      canvas
        ..save()
        ..scale(1 / pixels)
        ..drawImage(picture, Offset.zero, Paint())
        ..restore();
    }
    line()?.paint(canvas, size.width);
  }

  // A new one comes with each build of the page, as after [_FinishedLines.drop].
  @override
  bool shouldRepaint(_Lines old) => true;
}

/// The design's own icons, which Flutter doesn't have.
class LineIcon extends CustomPainter {
  const LineIcon(this.path, {this.color = AppColors.ink, this.width = 2});

  /// On a square of 24.
  final Path Function() path;
  final Color color;
  final double width;

  static Path face() {
    const round = Radius.circular(2);
    return Path()
      ..moveTo(4, 8)
      ..lineTo(4, 6)
      ..relativeArcToPoint(const Offset(2, -2), radius: round)
      ..relativeLineTo(2, 0)
      ..moveTo(16, 4)
      ..relativeLineTo(2, 0)
      ..relativeArcToPoint(const Offset(2, 2), radius: round)
      ..relativeLineTo(0, 2)
      ..moveTo(20, 16)
      ..relativeLineTo(0, 2)
      ..relativeArcToPoint(const Offset(-2, 2), radius: round)
      ..relativeLineTo(-2, 0)
      ..moveTo(8, 20)
      ..lineTo(6, 20)
      ..relativeArcToPoint(const Offset(-2, -2), radius: round)
      ..relativeLineTo(0, -2)
      ..moveTo(9, 9.5)
      ..relativeLineTo(0, 1.5)
      ..moveTo(15, 9.5)
      ..relativeLineTo(0, 1.5)
      ..moveTo(12, 9.5)
      ..relativeLineTo(0, 3.5)
      ..relativeLineTo(-1, 0)
      ..moveTo(9.3, 15.5)
      ..relativeCubicTo(1.6, 1.3, 3.8, 1.3, 5.4, 0);
  }

  static Path whiteboard() => Path()
    ..addRRect(
      RRect.fromLTRBR(3.5, 4.5, 20.5, 16.5, const Radius.circular(1.5)),
    )
    ..moveTo(7, 13)
    ..relativeCubicTo(1.5, -4, 3, -4, 4, -1.5)
    ..relativeCubicTo(1, 2.5, 2.5, 2, 5.5, -2.5)
    ..moveTo(9, 20)
    ..relativeLineTo(1.5, -3.5)
    ..moveTo(15, 20)
    ..relativeLineTo(-1.5, -3.5);

  static Path eraser() {
    const round = Radius.circular(1.5);
    return Path()
      ..moveTo(8.5, 19.5)
      ..relativeLineTo(-4.3, -4.3)
      ..relativeArcToPoint(const Offset(0, -2.1), radius: round)
      ..relativeLineTo(8.3, -8.3)
      ..relativeArcToPoint(const Offset(2.1, 0), radius: round)
      ..relativeLineTo(4.6, 4.6)
      ..relativeArcToPoint(const Offset(0, 2.1), radius: round)
      ..relativeLineTo(-8, 8)
      ..close()
      ..moveTo(8.5, 9)
      ..relativeLineTo(6.5, 6.5)
      ..moveTo(8.5, 19.5)
      ..lineTo(19, 19.5);
  }

  @override
  void paint(Canvas canvas, Size size) => canvas
    ..scale(size.width / 24)
    ..drawPath(
      path(),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );

  @override
  bool shouldRepaint(LineIcon old) => false;
}
