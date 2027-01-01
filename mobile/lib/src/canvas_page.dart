import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart' hide Ink;
import 'package:flutter/services.dart';

import 'canvas.dart';
import 'canvas_card.dart';
import 'canvas_painting.dart';
import 'controller.dart';
import 'line_icon.dart';
import 'models.dart';
import 'note.dart';
import 'session.dart';
import 'shared_canvas.dart';
import 'talk.dart';
import 'theme.dart';

/// The canvas of [target]'s chat, over the whole screen, until it is closed or
/// on its way to the [agent]. The line under the paper is the chat's message
/// box in one line, so its words are never in two places.
Future<void> showCanvas(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target, {
  required String agent,
}) async {
  // What was kept is there before anything is drawn.
  await controller.earlier.read(target);
  if (!context.mounted || controller.selected != target) return;
  await Navigator.push(
    context,
    MaterialPageRoute<void>(
      // An iPhone closes no such page with a swipe from the edge.
      fullscreenDialog: true,
      builder: (_) => _CanvasPage(controller, target, agent),
    ),
  );
  if (controller.selected == target) {
    controller.fillBox(target, controller.draft(target));
  }
}

/// Without what the phone covers, also where that is kept clear of already.
Size roomOnScreen(BuildContext context) =>
    MediaQueryData.fromView(View.of(context)).viewPadding
        .deflateSize(MediaQuery.sizeOf(context));

/// The paper's height when a canvas is opened in a discussion, in its units.
double paperHeight(BuildContext context) {
  final screen = MediaQuery.sizeOf(context);
  final room = roomOnScreen(context);
  final words = MediaQuery.textScalerOf(context).scale(15) * _wordsLine + 20;
  final bottom = 17 + math.max(40, words), bar = TalkBar.height(context) + 1;
  return 1000 *
      (screen.width > screen.height
          ? (room.height - bar - bottom) / (room.width - 52 - _turnedTools - 2)
          : (room.height - 49 - bar - 90 - bottom) / room.width);
}

/// Of the app's font.
const _wordsLine = 1.3;
const _turnedTools = 92.0;

enum _Tool { select, pen, eraser, text }

/// What the finger does that is down.
enum _Doing { drawing, erasing, moving, placing, writing }

/// What stands over the paper for a moment.
enum _Popup { line, emoji }

/// A corner of a thing or an end of an arrow, and where its handle is: beside
/// the thing, so that it hides nothing.
typedef _Grip = ({Offset end, Offset at, bool right, bool low});

final _emojis =
    ('👍 👎 👏 🙏 💪 👀 🤔 😀 😂 😍 😎 😢 😡 🎉 ❤️ ⭐ 🔥 ✅ ❌ ❓ ❗ ⚠️ 💡 🐛 🚀 🔒 🔑 📌 📎 🔍 📱 💻 🌐 ☁️ '
            '📦 📁 ⚙️ 🔧 🔔 ✉️ 💬 👤 👥 🤖 ⏰ 📅 💰 🎯')
        .split(' ');

const _pens = [Ink.black, Ink.red, Ink.blue, Ink.green];
const _widths = [
  (LineWidth.thin, 'Thin', 1.2),
  (LineWidth.medium, 'Medium', 2.6),
  (LineWidth.thick, 'Thick', 5.0),
];
const _styles = [
  (LineStyle.solid, 'Solid Line', CanvasIcons.solid),
  (LineStyle.dashed, 'Dashed Line', CanvasIcons.dashed),
  (LineStyle.dotted, 'Dotted Line', CanvasIcons.dotted),
];
const _forms = [
  (ArrowForm.straight, 'Arrow', CanvasIcons.arrow),
  (ArrowForm.elbow, 'Elbow Arrow', CanvasIcons.elbow),
  (ArrowForm.doubleHeaded, 'Double-headed Arrow', CanvasIcons.doubleHeaded),
  (ArrowForm.twoWay, 'Two-way Arrows', CanvasIcons.twoWay),
  (ArrowForm.circular, 'Circular Arrow', CanvasIcons.circular),
];

/// A canvas with its tools: a chat's page, or a part of a session's.
abstract class _CanvasState<W extends StatefulWidget> extends State<W> {
  ChatCanvas get _canvas;

  /// What everybody draws with, and the others who do.
  SharedCanvas get _shared;
  List<CanvasPerson> get _people;

  /// Nothing can be drawn now.
  bool get _rests => _canvas.isWaiting;

  /// What comes first is drawn in it.
  Ink get _own => Ink.black;

  final _sheet = GlobalKey();
  final _text = TextEditingController();
  final _typingFocus = FocusNode();
  late final _finished = FinishedThings(_canvas);
  late final AppLifecycleListener _app;
  Size _paper = Size.zero, _room = Size.zero;

  // What the next thing gets.
  var _tool = _Tool.pen;
  late var _ink = _own;
  var _wide = LineWidth.medium, _dash = LineStyle.solid;

  String? _selectedId;
  _Popup? _popup;

  /// The thing the owner types into, as it was before.
  Thing? _typing;

  /// The one finger that does something, and what.
  int? _finger;
  var _doing = _Doing.drawing;

  /// Where it went down on the paper, and how large the paper was then.
  var _from = Offset.zero, _began = Size.zero;

  /// How near the edge of the paper it draws: a thick line is all in sight.
  static const _edge = 9.0;

  /// The thing under it before it moved, and the handle it holds.
  Thing? _was;
  _Grip? _grip;
  bool _moved = false, _twice = false;
  ({String id, int at})? _tapped;

  /// Where a finger is down on a tool that can be dragged onto the paper.
  ({int finger, Offset at})? _lift;

  /// Android took the last finger, which it does for its back swipe.
  bool _taken = false;

  /// How the phone was held before the button turned the canvas.
  Orientation? _turnedFrom;

  /// A point of the screen in the paper's units.
  double get _unit => 1000 / _paper.width;

  Thing? get _selected =>
      _tool == _Tool.select ? _canvas.get(_selectedId) : null;

  @override
  void initState() {
    super.initState();
    _canvas.watchers.add(_watches);
    // The system may have thrown the picture away meanwhile.
    _app = AppLifecycleListener(
      onResume: () => setState(() => _finished.drop()),
    );
  }

  @override
  void dispose() {
    _canvas.watchers.remove(_watches);
    _app.dispose();
    if (_turnedFrom != null) unawaited(_turnBack());
    _text.dispose();
    _typingFocus.dispose();
    _finished.drop();
    super.dispose();
  }

  bool _watches() => !MediaQuery.disableAnimationsOf(context);

  /// Turns only the canvas, also when the phone keeps its rotation.
  void _turn() {
    final now = MediaQuery.orientationOf(context);
    _turnedFrom ??= now;
    unawaited(_hold(now == Orientation.landscape));
  }

  static Future<void> _hold(bool upright) =>
      SystemChrome.setPreferredOrientations(
        upright
            ? const [DeviceOrientation.portraitUp]
            : const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ],
      );

  /// First back to how it was: a phone that keeps its rotation would stay so.
  Future<void> _turnBack() async {
    await _hold(_turnedFrom == Orientation.portrait);
    await SystemChrome.setPreferredOrientations(const []);
  }

  /// The phone's way back: what stands over the paper goes first.
  void _back(VoidCallback leave) {
    if (_finger != null) return;
    if (_typing != null) return _typed();
    if (_popup != null) return setState(() => _popup = null);
    if (!_taken) return leave();
    _taken = false;
  }

  // A finger on the paper.

  void _start(PointerDownEvent event) {
    if (_finger != null || _rests) return;
    _canvas.showAll();
    FocusManager.instance.primaryFocus?.unfocus();
    // The paper moves when the keyboard goes.
    if (_typing != null) return _typed();
    final at = _on(event.localPosition);
    _taken = false;
    _finger = event.pointer;
    _from = at;
    _began = _paper;
    _moved = false;
    setState(() => _popup = null);
    switch (_tool) {
      case _Tool.pen:
        _doing = _Doing.drawing;
        _canvas.hold(
          Thing(
            _canvas.newId(),
            ThingKind.line,
            at: _canvas.time,
            points: [at],
            ink: _ink,
            wide: _wide,
            dash: _dash,
          ),
        );
      case _Tool.eraser:
        _doing = _Doing.erasing;
        _rub(at);
      case _Tool.text:
        _doing = _Doing.writing;
      case _Tool.select:
        _doing = _Doing.moving;
        _pick(at);
    }
  }

  void _go(PointerMoveEvent event) {
    if (event.pointer != _finger) return;
    // The phone was turned: the finger is somewhere else on the paper now.
    if (_paper != _began) return _finish();
    final at = _on(event.localPosition);
    switch (_doing) {
      case _Doing.drawing:
        final line = _canvas.held;
        if (line == null || (at - line.points.last).distance < 1) return;
        line.points.add(at);
        _canvas.hold(line);
      case _Doing.erasing:
        _rub(at);
      case _Doing.moving:
        _pull(at);
      case _Doing.placing || _Doing.writing:
        break;
    }
  }

  /// Where the finger is on the paper, or on its edge when beside it.
  Offset _on(Offset finger) => _within(finger * _unit);

  Offset _within(Offset at, [double edge = _edge]) => Offset(
    at.dx.clamp(edge, 1000 - edge),
    at.dy.clamp(edge, math.max(edge, _canvas.height - edge)),
  );

  void _end(PointerEvent event) {
    if (event.pointer != _finger) return;
    _taken = event is PointerCancelEvent;
    final twice = _twice && !_moved, was = _was;
    _finish();
    if (_taken) return;
    if (_doing == _Doing.writing) _writeAt(_from);
    if (_doing == _Doing.moving && twice && was != null) _type(was);
  }

  /// What is drawn and typed so far is on the canvas.
  void _putDown() {
    _finish();
    _typed();
  }

  /// What the finger did so far stays.
  void _finish({bool keep = true}) {
    if (_finger == null) return;
    setState(() => _finger = null);
    switch (_doing) {
      case _Doing.drawing:
        final line = _canvas.held;
        // The chat is gone, and what was drawn for it.
        if (line == null) return;
        _canvas
          ..hold(null)
          ..put(
            line.copyWith(
              points: thin(line.points, .5),
              took: _canvas.time - line.at,
            ),
          );
      case _Doing.erasing:
        _canvas.erase();
      case _Doing.moving || _Doing.placing:
        _canvas.letGo(keep: keep);
      case _Doing.writing:
        break;
    }
  }

  /// Everything between here and where the finger was last.
  void _rub(Offset at) {
    final far = math.max(16.0, 10 * _unit), way = at - _from;
    final steps = math.max(1, (way.distance / far).ceil());
    for (var i = 1; i <= steps; i++) {
      if (_canvas.rubbed(_from + way * (i / steps), far) case final thing?) {
        _canvas.touch(thing);
      }
    }
    _from = at;
  }

  void _pick(Offset at) {
    final selected = _selected, now = _canvas.time;
    _grip = selected == null ? null : _gripAt(selected, at);
    final hit = _grip != null
        ? selected
        : _canvas.at(at, math.max(16, 14 * _unit), among: _canvas.mayChange);
    _was = hit;
    _twice =
        hit != null &&
        hit.kind != ThingKind.line &&
        hit.id == _tapped?.id &&
        now - _tapped!.at < 420;
    _tapped = hit == null || _twice ? null : (id: hit.id, at: now);
    setState(() => _selectedId = hit?.id);
  }

  void _pull(Offset at) {
    final was = _was, by = at - _from;
    if (was == null || !_moved && by.distance < 4 * _unit) return;
    _moved = true;
    final grip = _grip;
    if (grip == null) {
      return _canvas.hold(_canvas.onPaper(_canvas.moved(was, by)));
    }
    final to = _within(grip.end + by);
    _canvas.hold(
      was.kind == ThingKind.arrow
          ? _canvas.pulled(was, to, end: grip.right)
          : _canvas.sized(was, to, right: grip.right, low: grip.low),
    );
  }

  List<_Grip> _grips(Thing thing) {
    // All of a handle stays on the paper.
    Offset beside(Offset end, Offset way) => _within(
      end + (way == Offset.zero ? way : way / way.distance * 9 * _unit),
      7 * _unit,
    );
    if (thing.kind == ThingKind.arrow) {
      final (from, to) = _canvas.ends(thing);
      final line = thing.form == ArrowForm.elbow
          ? _canvas.route(thing).lines.first
          : [from, to];
      final Offset start = line.first, end = line.last;
      return [
        (
          end: start,
          at: beside(start, start - line[1]),
          right: false,
          low: false,
        ),
        (
          end: end,
          at: beside(end, end - line[line.length - 2]),
          right: true,
          low: false,
        ),
      ];
    }
    final rect = _canvas.rect(thing);
    return [
      for (final low in const [false, true])
        for (final right in const [false, true])
          (
            end: Offset(
              right ? rect.right : rect.left,
              low ? rect.bottom : rect.top,
            ),
            at: beside(
              Offset(
                right ? rect.right : rect.left,
                low ? rect.bottom : rect.top,
              ),
              Offset(right ? 1 : -1, low ? 1 : -1),
            ),
            right: right,
            low: low,
          ),
    ];
  }

  /// The handle within reach of a finger, unless it is on the thing itself: a
  /// small one can still be moved.
  _Grip? _gripAt(Thing thing, Offset at) {
    final middle = thing.kind == ThingKind.arrow
        ? _canvas.route(thing).middle
        : _canvas.rect(thing).center;
    _Grip? best;
    var least = math.min(20 * _unit, (at - middle).distance);
    for (final grip in _grips(thing)) {
      final far = (at - grip.at).distance;
      if (far < least) (best, least) = (grip, far);
    }
    return best;
  }

  // Shapes and emoji.

  /// A new one in the pen's colour. [what] is an emoji, or a kind.
  Thing _fresh(Object what, Offset middle) {
    final k = _canvas.k;
    Rect around(double width, double height) => Rect.fromCenter(
      center: middle,
      width: (width * k).roundToDouble(),
      height: (height * k).roundToDouble(),
    );
    final side = Offset(90 * k, 0);
    final thing = Thing(
      _canvas.newId(),
      what is ThingKind ? what : ThingKind.words,
      at: _canvas.time,
      place: switch (what) {
        ThingKind.box => around(180, 100),
        ThingKind.circle => around(160, 110),
        _ => middle & Size.zero,
      },
      from: middle - side,
      to: middle + side,
      words: switch (what) {
        final String emoji => emoji,
        ThingKind.words => 'Text',
        _ => '',
      },
      size: what is String ? (72 * k).roundToDouble() : null,
      ink: _ink,
      wide: what is ThingKind && what != ThingKind.words
          ? _wide
          : LineWidth.medium,
      dash: what is ThingKind && what != ThingKind.words
          ? _dash
          : LineStyle.solid,
    );
    final by = thing.kind == ThingKind.words
        ? -_canvas.wordsSize(thing).center(Offset.zero)
        : Offset.zero;
    return _canvas.onPaper(_canvas.moved(thing, by));
  }

  void _select(Thing thing) => setState(() {
    _tool = _Tool.select;
    _selectedId = thing.id;
    _popup = null;
  });

  /// In the middle, each next one a little lower and to the right.
  void _place(Object what) {
    if (_finger != null) return;
    final k = _canvas.k, by = _canvas.things.length % 6 * 22 * k;
    final thing = _fresh(
      what,
      Offset(500 - 30 * k + by, _canvas.height / 2 - 35 * k + by),
    );
    _canvas.put(thing);
    _select(thing);
  }

  /// A tool that can be dragged onto the paper.
  Widget _source(Object what, Widget button) => Listener(
    onPointerDown: (event) {
      if (_finger == null && !_rests) {
        _lift = (finger: event.pointer, at: event.position);
      }
    },
    onPointerMove: (event) => _carry(event, what),
    onPointerUp: _drop,
    onPointerCancel: _drop,
    child: button,
  );

  void _carry(PointerMoveEvent event, Object what) {
    final lift = _lift;
    if (lift == null || event.pointer != lift.finger) return;
    final sheet = _sheet.currentContext?.findRenderObject() as RenderBox?;
    if (sheet == null) return;
    final here = sheet.globalToLocal(event.position);
    if (_finger == null) {
      // Before that it may be a tap.
      if (!sheet.size.contains(here) ||
          (event.position - lift.at).distance <= kTouchSlop) {
        return;
      }
      final at = _on(here), thing = _fresh(what, at);
      _finger = event.pointer;
      _doing = _Doing.placing;
      _from = at;
      _began = _paper;
      _was = thing;
      _canvas.hold(thing);
      setState(() {
        _tool = _Tool.select;
        _selectedId = thing.id;
      });
    } else if (_finger == event.pointer) {
      if (_paper != _began) return _finish();
      _canvas.hold(_canvas.onPaper(_canvas.moved(_was!, _on(here) - _from)));
    }
  }

  void _drop(PointerEvent event) {
    if (_lift?.finger == event.pointer) _lift = null;
    if (_finger != event.pointer) return;
    final sheet = _sheet.currentContext?.findRenderObject() as RenderBox?;
    final there =
        sheet?.size.contains(sheet.globalToLocal(event.position)) ?? false;
    final held = _canvas.held;
    // Text is typed where it was dropped.
    final text = held?.words == 'Text' && held?.size == null;
    _finish(keep: there && !text);
    setState(() => _popup = null);
    if (there && text) _type(held!.copyWith(words: ''));
  }

  // Words.

  void _writeAt(Offset at) => _type(
    _canvas.moved(
      Thing(_canvas.newId(), ThingKind.words, at: _canvas.time, ink: _ink),
      // The finger is on the middle of the line.
      at - Offset(0, 14 * _canvas.k),
    ),
  );

  void _type(Thing thing) {
    _text.value = TextEditingValue(
      text: thing.words,
      selection: TextSelection.collapsed(offset: thing.words.length),
    );
    _canvas.hold(thing);
    setState(() {
      _typing = thing;
      _popup = null;
    });
    _typingFocus.requestFocus();
  }

  Thing _with(Thing thing, String words) => thing.kind == ThingKind.words
      ? _canvas.onPaper(
          thing.copyWith(
            words: _canvas.wrapped(words, thing.size ?? _canvas.text),
          ),
        )
      : thing.copyWith(words: words);

  /// The words typed so far are the thing's.
  void _typed() {
    final typing = _typing;
    if (typing == null) return;
    setState(() => _typing = null);
    _typingFocus.unfocus();
    if (_canvas.held == null) return;
    _canvas.hold(null);
    final words = _text.text.trim();
    if (words.isEmpty && typing.kind == ThingKind.words) {
      if (typing.words.isNotEmpty) _canvas.erase(typing.id);
    } else if (words != typing.words) {
      final thing = _with(typing, words);
      _canvas.put(thing);
      _select(thing);
    }
  }

  // The look.

  /// The selected thing gets it, and what comes next.
  void _look({Ink? ink, LineWidth? wide, LineStyle? dash, ArrowForm? form}) {
    if (_finger != null) return;
    final selected = _selected;
    setState(() {
      _ink = ink ?? _ink;
      _wide = wide ?? _wide;
      _dash = dash ?? _dash;
      if (selected == null && ink != null) _tool = _Tool.pen;
    });
    if (selected == null) return;
    final lined = selected.kind != ThingKind.words;
    if (selected.color == (ink ?? selected.color) &&
        (!lined ||
            selected.wide == (wide ?? selected.wide) &&
                selected.dash == (dash ?? selected.dash) &&
                selected.form == (form ?? selected.form))) {
      return;
    }
    _canvas.put(
      lined
          ? selected.copyWith(ink: ink, wide: wide, dash: dash, form: form)
          : selected.copyWith(ink: ink),
    );
  }

  // Its parts.

  /// The [page] with what stands over it. Its tools are [right] of it, or under
  /// it.
  Widget _withPopup(Widget page, {double right = 0}) => Stack(
    children: [
      page,
      if (_popup case final popup?)
        Positioned(
          left: 8,
          right: 8 + right,
          bottom: 6,
          child: Opacity(
            // A finger still drags something out of it.
            opacity: _finger == null ? 1 : 0,
            child: Align(
              alignment: right == 0
                  ? Alignment.bottomCenter
                  : Alignment.bottomRight,
              heightFactor: 1,
              child: Material(
                color: AppColors.surface,
                elevation: 8,
                shadowColor: const Color(0x66000000),
                shape: RoundedRectangleBorder(
                  side: const BorderSide(color: AppColors.line),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: popup == _Popup.line ? _linePanel() : _emojiPanel(),
                ),
              ),
            ),
          ),
        ),
    ],
  );

  /// Not under a finger that does something. A button looks the same meanwhile.
  VoidCallback _alone(VoidCallback act) => () {
    if (_finger == null) act();
  };

  List<Widget> _steps() {
    final free = !_rests && _typing == null;
    return [
      _button('Turn the canvas', _icon(LineIcon.turn), _alone(_turn)),
      _button(
        'One step back',
        const Icon(Icons.undo_rounded, size: 20),
        free && _canvas.canGoBack ? _alone(_canvas.goBack) : null,
      ),
      _button(
        'One step forward',
        const Icon(Icons.redo_rounded, size: 20),
        free && _canvas.canGoForward ? _alone(_canvas.goForward) : null,
      ),
    ];
  }

  static Widget _icon(Path Function() path) =>
      CustomPaint(size: const Size.square(20), painter: LineIcon(path));

  Widget _button(String label, Widget icon, VoidCallback? onPressed) =>
      IconButton(
        tooltip: label,
        onPressed: onPressed,
        color: AppColors.ink,
        disabledColor: AppColors.ink.withValues(alpha: .3),
        icon: icon,
      );

  Widget _board(bool keyboard) => LayoutBuilder(
    builder: (context, space) {
      final room = space.biggest;
      _fit(room, keyboard);
      return ColoredBox(
        color: AppColors.line,
        child: ClipRect(
          child: OverflowBox(
            alignment: Alignment.topCenter,
            minHeight: _paper.height,
            maxHeight: _paper.height,
            child: Transform.translate(
              offset: Offset(0, -_hidden(room.height)),
              child: Center(
                child: SizedBox.fromSize(
                  key: const ValueKey('paper'),
                  size: _paper,
                  child: _paperSheet(),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );

  /// It has the room's width, and less only when something would be out of
  /// sight.
  void _fit(Size room, bool keyboard) {
    if (_finger != null && room == _room) return;
    _room = room;
    if (_canvas.isShared) {
      // For all others it has the same height, whatever room there is here.
      final height = _canvas.height / 1000;
      final wide = math.min(room.width, room.height / height);
      // The keyboard covers it only for a while.
      if (!keyboard || _paper.width > room.width) {
        _paper = Size(wide, wide * height);
      }
      return;
    }
    // The keyboard covers it only for a while.
    if (keyboard && !_paper.isEmpty) {
      if (_paper.width > room.width) _paper *= room.width / _paper.width;
      return;
    }
    final fits = room.height * 1000 / math.max(1, _canvas.lowest);
    _paper = Size(math.min(room.width, fits), room.height);
    _canvas.height = _paper.height * _unit;
  }

  /// How much of the paper is out of sight above, so that what is typed shows.
  double _hidden(double room) {
    final typing = _typing == null ? null : _canvas.held;
    if (typing == null) return 0;
    final words = (_canvas.placedWords(typing)?.place ?? _canvas.rect(typing));
    final low = words.bottom / _unit + 12, high = words.top / _unit - 12;
    // Of many lines the last one shows.
    final up = low - high > room ? low - room : math.min(high, low - room);
    return up.clamp(0.0, math.max(0.0, _paper.height - room));
  }

  Widget _paperSheet() => Semantics(
    label: 'Drawing',
    image: true,
    child: Listener(
      key: _sheet,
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
            if (_canvas.isEmpty && _canvas.held == null && !_canvas.isWaiting)
              const Center(
                child: Text(
                  'Draw here',
                  style: TextStyle(fontSize: 14.5, color: Color(0xFF9A9AA2)),
                ),
              ),
            RepaintBoundary(
              child: CustomPaint(
                painter: _Painter(
                  _canvas,
                  _finished,
                  marked: () => _typing == null ? _selected : _canvas.held,
                  grips: (thing) => _typing == null ? _grips(thing) : const [],
                  height: MediaQuery.sizeOf(context).longestSide,
                  pixels: MediaQuery.devicePixelRatioOf(context),
                ),
              ),
            ),
            if (_shared.canvas == _canvas)
              CanvasNames(_people, _shared, _canvas),
          ],
        ),
      ),
    ),
  );

  // The tools.

  /// How many there are in the first row, and rows of two beside the paper.
  int get _across => 8;
  int get _down => 7;

  /// Under the paper, which is [wide].
  Widget _toolRows(double wide) {
    final tool = Size(((wide - 8) / 8).clamp(30, 44), 44);
    // An arrow has 13 tools. Where they don't fit they are to be scrolled.
    final narrow = wide / 13;
    final second = _selected?.kind == ThingKind.arrow && narrow >= 30
        ? Size(math.min(44, narrow), 44)
        : tool;
    return Column(
      children: [
        const SizedBox(height: 2),
        _row(_firstTools(Size(((wide - 8) / _across).clamp(30, 44), 44))),
        Row(
          children: [
            Expanded(child: _row(_secondTools(second))),
            ?_delete(second),
          ],
        ),
      ],
    );
  }

  /// In the middle, or to be scrolled when there are too many.
  Widget _row(List<Widget> tools) => Center(
    heightFactor: 1,
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(children: tools),
    ),
  );

  /// Beside the paper, [_turnedTools] wide.
  Widget _toolColumn() => LayoutBuilder(
    builder: (context, space) {
      // All rows show where there is room. Of more a part shows, so that one
      // scrolls.
      final rows = _choosing ? _down + .6 : _down;
      final tool = Size(
        _turnedTools / 2 - 2,
        (space.maxHeight / rows).clamp(33, 44),
      );
      return Column(
        children: [
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                child: Wrap(
                  alignment: WrapAlignment.center,
                  children: [..._firstTools(tool), ..._secondTools(tool)],
                ),
              ),
            ),
          ),
          ?_delete(tool),
        ],
      );
    },
  );

  List<Widget> _firstTools(Size size) {
    final selected = _selected;
    final ink = selected?.color ?? (_tool == _Tool.pen ? _ink : null);
    void choose(_Tool tool) => setState(() {
      _tool = tool;
      _popup = null;
    });
    return [
      _toolButton(
        size,
        'Select',
        const _Icon(CanvasIcons.select),
        () => choose(_Tool.select),
        selected: _tool == _Tool.select,
      ),
      for (final pen in [if (!_pens.contains(_own)) _own, ..._pens])
        _toolButton(
          size,
          '${pen.name[0].toUpperCase()}${pen.name.substring(1)} pen',
          Container(
            width: 20,
            height: 20,
            decoration: BoxDecoration(color: pen.color, shape: BoxShape.circle),
          ),
          () => _look(ink: pen),
          selected: ink == pen,
        ),
      _toolButton(
        size,
        'Line',
        _line(
          selected == null || selected.kind == ThingKind.words
              ? (_wide, _dash)
              : (selected.wide, selected.dash),
        ),
        () =>
            setState(() => _popup = _popup == _Popup.line ? null : _Popup.line),
        selected: _popup == _Popup.line,
      ),
      _toolButton(
        size,
        'Eraser',
        const CustomPaint(
          size: Size.square(20),
          painter: LineIcon(LineIcon.eraser),
        ),
        () => choose(_Tool.eraser),
        selected: _tool == _Tool.eraser,
      ),
      if (_canvas.me == Author.owner)
        _toolButton(
          size,
          'Clear',
          const Icon(Icons.delete_outline_rounded, size: 20),
          _canvas.isEmpty ? null : _alone(_canvas.clear),
        ),
    ];
  }

  /// A line as [LineWidth] and [LineStyle] make it.
  static Widget _line((LineWidth, LineStyle) look) {
    final (wide, dash) = look;
    final (_, _, width) = _widths[wide.index];
    return _Icon(
      _styles[dash.index].$3,
      width: switch (dash) {
        LineStyle.solid => width,
        LineStyle.dashed => math.min(3.6, width),
        LineStyle.dotted => math.max(2.2, width),
      },
    );
  }

  /// Whether the tools are those of the selected thing. The shapes stay while
  /// one of them is dragged out.
  bool get _choosing =>
      _selected != null && (_finger == null || _doing != _Doing.placing);

  Widget? _delete(Size size) => _choosing
      ? _toolButton(
          size,
          'Delete',
          const Icon(Icons.delete_outline_rounded, size: 20),
          _alone(() => _canvas.erase(_selected?.id)),
        )
      : null;

  /// The shapes, or what can be done with the selected thing.
  List<Widget> _secondTools(Size size) {
    final selected = _selected;
    if (selected == null || !_choosing) {
      return [
        for (final (what, label, icon) in const [
          (ThingKind.box, 'Rectangle', CanvasIcons.box),
          (ThingKind.circle, 'Circle', CanvasIcons.circle),
          (ThingKind.arrow, 'Arrow', CanvasIcons.arrow),
        ])
          _source(
            what,
            _toolButton(size, label, _Icon(icon), () => _place(what)),
          ),
        _source(
          ThingKind.words,
          _toolButton(
            size,
            'Text',
            const _Icon(CanvasIcons.text),
            () => setState(() {
              _tool = _Tool.text;
              _popup = null;
            }),
            selected: _tool == _Tool.text,
          ),
        ),
        _toolButton(
          size,
          'Emoji',
          const _Icon(CanvasIcons.emoji),
          () => setState(
            () => _popup = _popup == _Popup.emoji ? null : _Popup.emoji,
          ),
          selected: _popup == _Popup.emoji,
        ),
      ];
    }
    return [
      if (selected.kind != ThingKind.line)
        _toolButton(
          size,
          selected.words.isEmpty ? 'Words' : 'Change Words',
          const _Icon(CanvasIcons.text),
          _alone(() => _type(selected)),
        ),
      if (selected.kind == ThingKind.arrow)
        for (final (form, label, icon) in _forms)
          _toolButton(
            size,
            label,
            _Icon(icon),
            () => _look(form: form),
            selected: selected.form == form,
          ),
      if (selected.kind != ThingKind.words) ...[
        for (final (wide, label, _) in _widths)
          _toolButton(
            size,
            label,
            _line((wide, LineStyle.solid)),
            () => _look(wide: wide),
            selected: selected.wide == wide,
          ),
        for (final (dash, label, _) in _styles)
          _toolButton(
            size,
            label,
            _line((LineWidth.medium, dash)),
            () => _look(dash: dash),
            selected: selected.dash == dash,
          ),
      ],
    ];
  }

  Widget _toolButton(
    Size size,
    String label,
    Widget icon,
    VoidCallback? onPressed, {
    bool? selected,
  }) => IconButton(
    tooltip: label,
    isSelected: selected,
    onPressed: _rests ? null : onPressed,
    style: IconButton.styleFrom(
      foregroundColor: AppColors.ink,
      disabledForegroundColor: AppColors.ink.withValues(alpha: .3),
      fixedSize: size,
      minimumSize: Size.zero,
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    icon: Container(
      width: 32,
      height: 32,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: selected == true
            ? Border.all(color: AppColors.deep, width: 2)
            : null,
      ),
      child: icon,
    ),
  );

  Widget _linePanel() {
    final selected = _selected;
    final now = selected == null || selected.kind == ThingKind.words
        ? (_wide, _dash)
        : (selected.wide, selected.dash);
    Widget choice(
      String label,
      (LineWidth, LineStyle) look,
      VoidCallback onPressed, {
      required bool on,
    }) => Semantics(
      selected: on,
      child: TextButton.icon(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          foregroundColor: AppColors.ink,
          backgroundColor: on ? AppColors.sage : null,
          fixedSize: const Size(94, 40),
          padding: EdgeInsets.zero,
          textStyle: const TextStyle(fontFamily: 'PlexSans', fontSize: 13),
        ),
        icon: _line(look),
        label: Text(label.replaceFirst(' Line', '')),
      ),
    );
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                for (final (wide, label, _) in _widths)
                  choice(
                    label,
                    (wide, LineStyle.solid),
                    () => _look(wide: wide),
                    on: now.$1 == wide,
                  ),
              ],
            ),
            Row(
              children: [
                for (final (dash, label, _) in _styles)
                  choice(
                    label,
                    (LineWidth.medium, dash),
                    () => _look(dash: dash),
                    on: now.$2 == dash,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _emojiPanel() => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 440),
    child: Wrap(
      alignment: WrapAlignment.center,
      children: [
        for (final emoji in _emojis)
          _source(
            emoji,
            Semantics(
              button: true,
              child: InkResponse(
                onTap: () => _place(emoji),
                radius: 18,
                child: SizedBox.square(
                  dimension: 36,
                  child: Center(
                    child: Text(
                      emoji,
                      textScaler: TextScaler.noScaling,
                      // Not in the app's font, which has some of its own.
                      style: const TextStyle(
                        inherit: false,
                        fontSize: 22,
                        height: 1.2,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );

  Widget _typingLine(double half) => _field(
    key: const ValueKey('typing'),
    field: TextField(
      controller: _text,
      focusNode: _typingFocus,
      onChanged: (words) =>
          setState(() => _canvas.holdWords(_with(_typing!, words))),
      maxLength: 400,
      minLines: 1,
      maxLines: 3,
      keyboardType: TextInputType.multiline,
      textCapitalization: TextCapitalization.sentences,
      style: const TextStyle(fontSize: 15),
      decoration: _decoration('Words on the canvas'),
    ),
    button: 'Done',
    half: half,
    onPressed: _typed,
  );

  InputDecoration _decoration(String hint) {
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(20),
      borderSide: BorderSide(color: color),
    );
    return InputDecoration(
      hintText: hint,
      hintMaxLines: 1,
      counterText: '',
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      enabledBorder: border(AppColors.line),
      focusedBorder: border(AppColors.deep),
    );
  }

  Widget _field({
    required Key key,
    required Widget field,
    required String button,
    required double half,
    required VoidCallback? onPressed,
  }) => Padding(
    key: key,
    padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
    child: Row(
      children: [
        Expanded(child: field),
        const SizedBox(width: 8),
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: half),
          child: FilledButton(
            onPressed: onPressed,
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 40),
              padding: const EdgeInsets.symmetric(horizontal: 14),
              shape: const StadiumBorder(),
              textStyle: const TextStyle(fontFamily: 'PlexSans', fontSize: 15),
            ),
            child: FittedBox(fit: BoxFit.scaleDown, child: Text(button)),
          ),
        ),
      ],
    ),
  );
}

class _CanvasPage extends StatefulWidget {
  const _CanvasPage(this.controller, this.target, this.agent);
  final WorkspaceController controller;
  final AgentTarget target;
  final String agent;

  @override
  State<_CanvasPage> createState() => _CanvasPageState();
}

class _CanvasPageState extends _CanvasState<_CanvasPage> {
  // Notes drop in under this row.
  final _title = GlobalKey(), _bottom = GlobalKey();
  final _words = TextEditingController();

  /// Whether the discussion, its small bar when it isn't about this chat, its
  /// people, and the line about an AI's things show. They don't come or go under
  /// a finger: the paper would move.
  bool _talkLine = false, _talkPill = false, _peopleLine = false;
  bool _artistLine = false;
  bool _sending = false;

  WorkspaceController get _controller => widget.controller;
  @override
  late final _canvas = _controller.earlier.canvas(widget.target);
  @override
  SharedCanvas get _shared => _controller.talk.shared;
  @override
  bool get _rests => _sending || super._rests;
  @override
  List<CanvasPerson> get _people => [
    for (final (:id, :name)
        in _controller.talk.state?.people ?? const <TalkGuest>[])
      (name: name, by: Author.guest(id)),
    (name: 'Voice AI', by: Author.voice),
    (name: widget.agent, by: Author.agent),
  ];

  @override
  void initState() {
    super.initState();
    _controller.addListener(_closeWithChat);
    _controller.talk.usesCanvas(widget.target);
  }

  @override
  void dispose() {
    _controller.removeListener(_closeWithChat);
    _words.dispose();
    super.dispose();
  }

  void _closeWithChat() {
    if (_controller.selected != widget.target) _close();
  }

  void _close() {
    _putDown();
    if (ModalRoute.isCurrentOf(context) == true) Navigator.pop(context);
  }

  Future<void> _send() async {
    setState(() {
      _sending = true;
      _popup = null;
    });
    final sent = await _controller.sendCanvas(widget.target);
    if (!mounted) return;
    setState(() => _sending = false);
    if (sent) return _close();
    final why =
        _controller.error ?? _controller.fileNotes(widget.target).firstOrNull;
    if (why == null) return;
    showNote(context, why, problem: true, below: _title);
    _controller.clearError();
  }

  // The page.

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final turned = screen.width > screen.height;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (closed, _) => closed ? null : _back(_close),
      child: Scaffold(
        backgroundColor: AppColors.surface,
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, space) => ListenableBuilder(
              listenable: Listenable.merge([
                _controller,
                _controller.talk.running,
                _controller.talk.small,
                _controller.session.small,
                _controller.talk.shared,
                _canvas,
              ]),
              builder: (context, _) {
                if (_finger == null) {
                  _talkLine =
                      _controller.talk.isAbout(widget.target) &&
                      !_controller.talk.hidden;
                  _talkPill = !_talkLine && _controller.hasSmallBar;
                  _peopleLine =
                      _controller.talk.isAbout(widget.target) &&
                      _controller.talk.state?.inRoom == true;
                  _artistLine =
                      _canvas.isAgentDrawing ||
                      _canvas.isVoiceDrawing ||
                      _canvas.artist != null;
                }
                return Listener(
                  // The owner is there, also when it is quiet.
                  onPointerDown: (_) =>
                      _controller.talk.usesCanvas(widget.target),
                  child: turned
                      ? _turned(space, keyboard)
                      : _upright(space, keyboard),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _upright(BoxConstraints space, bool keyboard) {
    // The keyboard then leaves room only for the words.
    final small =
        keyboard &&
        space.maxHeight < 200 + MediaQuery.textScalerOf(context).scale(100);
    return Column(
      children: [
        Expanded(
          child: _withPopup(
            Column(
              children: [
                if (!small) ...[_bar(), const Divider(height: 1), ..._lines()],
                Expanded(child: _board(keyboard)),
              ],
            ),
          ),
        ),
        if (!small && _typing == null) ...[
          const Divider(height: 1),
          _toolRows(space.maxWidth),
        ],
        _bottomLine(space.maxWidth / 2),
      ],
    );
  }

  /// On its side the phone is wide and low: the tools stand beside the paper.
  Widget _turned(BoxConstraints space, bool keyboard) {
    // Over the keyboard there may be room only for the words.
    final small =
        keyboard &&
        space.maxHeight < 100 + MediaQuery.textScalerOf(context).scale(60);
    return Column(
      children: [
        Expanded(
          child: _withPopup(
            right: _turnedTools,
            Row(
              children: [
                SizedBox(
                  width: 52,
                  child: Column(
                    key: _title,
                    children: [
                      if (!small) _closeButton(),
                      const Spacer(),
                      if (!keyboard) ..._steps(),
                    ],
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  child: Column(
                    children: [
                      if (!keyboard) ..._lines(wide: space.maxWidth >= 700),
                      Expanded(child: _board(keyboard)),
                    ],
                  ),
                ),
                const VerticalDivider(width: 1),
                SizedBox(
                  width: _turnedTools,
                  child: _typing != null || small ? null : _toolColumn(),
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),
        _bottomLine(space.maxWidth / 2),
      ],
    );
  }

  Widget _closeButton() =>
      _button('Close', const Icon(Icons.close_rounded, size: 20), _close);

  Widget _bar() => Padding(
    key: _title,
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: Row(
      children: [
        _closeButton(),
        const Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              'Canvas',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ),
        ),
        ..._steps(),
      ],
    ),
  );

  /// Over the paper.
  List<Widget> _lines({bool wide = false}) => [
    // A turned phone is low.
    if (wide && _talkLine && _peopleLine) ...[
      Row(
        children: [
          Expanded(child: TalkBar(_controller.talk)),
          Expanded(child: TalkDrawers(_controller.talk, _canvas)),
        ],
      ),
      const Divider(height: 1),
    ] else ...[
      if (_talkLine) ...[TalkBar(_controller.talk), const Divider(height: 1)],
      if (_talkPill)
        SizedBox(
          height: TalkPill.height(context),
          child: TalkPill(_controller),
        ),
      if (_peopleLine) ...[
        TalkDrawers(_controller.talk, _canvas),
        const Divider(height: 1),
      ],
    ],
    if (_artistLine) ...[_artistsLine(), const Divider(height: 1)],
  ];

  /// What the AI drew that drew last, and that it can be taken back.
  Widget _artistsLine() {
    final drawing = _canvas.isVoiceDrawing || _canvas.isAgentDrawing;
    final artist = _canvas.isVoiceDrawing
        ? Author.voice
        : _canvas.isAgentDrawing
        ? Author.agent
        : _canvas.artist;
    final who = artist == Author.voice ? voiceAI : widget.agent;
    return SizedBox(
      height: 40,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 3),
              decoration: BoxDecoration(
                color: AppColors.sage,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  BeatingDot(beating: drawing),
                  const SizedBox(width: 6),
                  Text(
                    drawing
                        ? '$who is drawing'
                        : drew(who, (
                            things: artist == null
                                ? 0
                                : _canvas.drawnBy(artist),
                            out: 0,
                          )),
                    style: const TextStyle(fontSize: 13),
                  ),
                ],
              ),
            ),
            if (!drawing)
              TextButton(
                onPressed: _sending || artist == null
                    ? null
                    : _alone(() => _canvas.takeBack(artist)),
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: const TextStyle(
                    fontFamily: 'PlexSans',
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                child: const Text('Take Back'),
              ),
          ],
        ),
      ),
    );
  }

  // The line at the bottom.

  /// The words for the agent, or those of the thing that is typed into. It stays
  /// the same when the phone is turned.
  Widget _bottomLine(double half) => KeyedSubtree(
    key: _bottom,
    child: _typing == null ? _wordsAndSend(half) : _typingLine(half),
  );

  Widget _wordsAndSend(double half) {
    final words = _controller.draft(widget.target);
    if (_words.text != words) {
      _words.value = TextEditingValue(
        text: words,
        selection: TextSelection.collapsed(offset: words.length),
      );
    }
    return _field(
      key: const ValueKey('words'),
      field: TextField(
        controller: _words,
        onChanged: (words) =>
            setState(() => _controller.saveDraft(widget.target, words)),
        textCapitalization: TextCapitalization.sentences,
        textInputAction: TextInputAction.done,
        // The box's own line breaks stay.
        minLines: 1,
        maxLines: 3,
        style: const TextStyle(fontSize: 15),
        decoration: _decoration('What should ${widget.agent} do?'),
      ),
      button: 'Send to ${widget.agent}',
      half: half,
      onPressed:
          (!_canvas.isEmpty || words.trim().isNotEmpty) &&
              !_sending &&
              _controller.pickingFiles == null &&
              _controller.canOperate(widget.target)
          ? _alone(_send)
          : null,
    );
  }
}

/// A session's canvas as its page needs it.
typedef CanvasParts = ({
  Widget paper,

  /// Under the paper, or beside it when the phone is turned. Null while words
  /// are typed, which have a [line] at the bottom then.
  Widget? tools,
  Widget? line,

  /// Puts what stands over the paper for a moment over the page, whose tools are
  /// [right] of it, or under it.
  Widget Function(Widget page, {double right}) covered,
  VoidCallback onTurn,

  /// A finger draws: nothing may come or go that moves the paper.
  bool isDrawing,
});

/// The [canvas] everybody in a session draws on. [page] puts it into the
/// session's.
class SessionCanvas extends StatefulWidget {
  const SessionCanvas(
    this.session,
    this.canvas, {
    super.key,
    required this.onSave,
    required this.onBack,
    required this.page,
  });
  final OpenSession session;
  final ChatCanvas canvas;
  final VoidCallback onSave, onBack;
  final Widget Function(BuildContext context, CanvasParts parts) page;

  /// How wide the tools are when the phone is turned.
  static const toolsWidth = _turnedTools;

  @override
  State<SessionCanvas> createState() => _SessionCanvasState();
}

class _SessionCanvasState extends _CanvasState<SessionCanvas> {
  final _line = GlobalKey();

  OpenSession get _session => widget.session;
  @override
  ChatCanvas get _canvas => widget.canvas;
  @override
  SharedCanvas get _shared => _session.shared;

  /// The owner's devices draw under one name.
  @override
  List<CanvasPerson> get _people {
    final state = _session.state;
    final people = state?.people ?? const <SessionPerson>[];
    final owner = people.where((person) => person.isOwner).firstOrNull;
    return [
      if (owner != null) (name: owner.name, by: Author.owner),
      for (final person in people)
        if (!person.isOwner) (name: person.name, by: Author.guest(person.id)),
      if (state?.hasVoiceAI == true) ...const [
        (name: 'Voice AI', by: Author.voice),
        (name: 'Agent', by: Author.agent),
      ],
    ];
  }

  @override
  Ink get _own => switch (_session.state?.place) {
    final place? => Ink.own(place),
    null => Ink.black,
  };

  @override
  void initState() {
    super.initState();
    _session.finishDrawing = _putDown;
  }

  @override
  void dispose() {
    if (_session.finishDrawing == _putDown) _session.finishDrawing = null;
    super.dispose();
  }

  @override
  int get _across => 10;
  @override
  int get _down => 8;

  @override
  List<Widget> _firstTools(Size size) => [
    _toolButton(
      size,
      'One step back',
      const Icon(Icons.undo_rounded, size: 20),
      _canvas.canGoBack ? _alone(_canvas.goBack) : null,
    ),
    _toolButton(
      size,
      'One step forward',
      const Icon(Icons.redo_rounded, size: 20),
      _canvas.canGoForward ? _alone(_canvas.goForward) : null,
    ),
    ...super._firstTools(size),
  ];

  @override
  List<Widget> _secondTools(Size size) => [
    ...super._secondTools(size),
    if (!_choosing)
      _toolButton(
        size,
        'Save as a picture',
        const Icon(Icons.save_alt_rounded, size: 20),
        _canvas.isEmpty ? null : _alone(widget.onSave),
      ),
  ];

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (closed, _) => closed ? null : _back(widget.onBack),
    child: LayoutBuilder(
      builder: (context, space) => ListenableBuilder(
        listenable: Listenable.merge([_canvas, _shared]),
        builder: (context, _) {
          final screen = MediaQuery.sizeOf(context);
          final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
          return widget.page(context, (
            paper: _board(keyboard),
            tools: _typing != null
                ? null
                : screen.width > screen.height
                ? _toolColumn()
                : _toolRows(space.maxWidth),
            line: _typing == null
                ? null
                : KeyedSubtree(
                    key: _line,
                    child: _typingLine(space.maxWidth / 2),
                  ),
            covered: _withPopup,
            onTurn: _alone(_turn),
            isDrawing: _finger != null,
          ));
        },
      ),
    ),
  );
}

class _Icon extends StatelessWidget {
  const _Icon(this.path, {this.width = 1.7});
  final Path Function() path;
  final double width;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: const Size.square(20),
    painter: LineIcon(path, width: width, square: 20),
  );
}

class _Painter extends CustomPainter {
  _Painter(
    this.canvas,
    this.finished, {
    required this.marked,
    required this.grips,
    required this.height,
    required this.pixels,
  }) : super(repaint: Listenable.merge([canvas, canvas.live]));
  final ChatCanvas canvas;
  final FinishedThings finished;

  /// The selected thing, or the one being typed.
  final Thing? Function() marked;
  final List<_Grip> Function(Thing) grips;

  /// That of the screen.
  final double height;
  final double pixels;

  static const _blue = Color(0xFF0A63E0);

  @override
  void paint(Canvas on, Size size) {
    if (size.isEmpty) return;
    on.clipRect(Offset.zero & size);
    // The paper has room for less, and less still over the keyboard.
    finished.paint(on, Size(size.width, height), pixels);
    if (canvas.held != null) {
      canvas.paint(
        on,
        size.width,
        canvas.shown.where((thing) => !canvas.isDone(thing)),
      );
    }
    if (marked() case final thing?) _mark(on, thing, size.width / 1000);
  }

  void _mark(Canvas on, Thing thing, double scale) {
    final line = Paint()
      ..color = _blue
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final grips = [for (final grip in this.grips(thing)) grip.at * scale];
    if (thing.kind != ThingKind.arrow) {
      final rect = canvas.rect(thing);
      final frame = grips.length == 4
          ? Rect.fromPoints(grips.first, grips.last)
          : Rect.fromPoints(
              rect.topLeft * scale,
              rect.bottomRight * scale,
            ).inflate(4);
      final border = Path()..addRect(frame);
      for (final part in border.computeMetrics()) {
        for (var at = 0.0; at < part.length; at += 8) {
          on.drawPath(part.extractPath(at, at + 4), line);
        }
      }
    }
    for (final at in grips) {
      on
        ..drawCircle(at, 6, Paint()..color = const Color(0xFFFFFFFF))
        ..drawCircle(at, 6, line);
    }
  }

  // A new one comes with each build of the page, as after [FinishedThings.drop].
  @override
  bool shouldRepaint(_Painter old) => true;
}
