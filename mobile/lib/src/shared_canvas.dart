import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide Ink;

import 'canvas.dart';
import 'canvas_session.dart';
import 'models.dart';

/// A canvas while everybody in its discussion or session draws on it. This
/// phone keeps it for all, or shows the one that another device keeps. The Mac
/// has the same.
class SharedCanvas extends ChangeNotifier {
  SharedCanvas(this._makeLine, {this._now = DateTime.now});
  final CanvasWire Function() _makeLine;
  final DateTime Function() _now;

  static const refusal = 'The canvas can’t be shared right now.';

  /// What each of the others, and each AI, drew or changed last.
  final newest = <Author, String>{};

  /// Agora's project has no Signaling.
  bool get isRefused => _isRefused;
  bool _isRefused = false;

  ChatCanvas? get canvas => _canvas;
  ChatCanvas? _canvas;

  CanvasWire? _line;
  CanvasKeeper? _keeper;
  CanvasFollower? _follower;
  bool _canBeTaken = false;
  Timer? _clock;

  /// Everybody draws on [canvas] from now on, or [place] is a new one. The owner
  /// of a discussion takes theirs back: then it [canBeTaken]. Without an agent,
  /// it goes only with the session.
  void draw(CanvasPlace place, ChatCanvas canvas, {bool canBeTaken = false}) {
    _canBeTaken = canBeTaken;
    // The others don't get another chat's by themselves.
    if (_canvas != null && _canvas != canvas) return end();
    final line = _line ?? _begin(canvas);
    if (place.keeper != place.uid) {
      if (_follower case final follower?) {
        follower.go(place);
      } else {
        _keeper = null;
        _follower = CanvasFollower(
          place,
          line: line,
          changed: _show,
          drew: _drew,
          measure: canvas.measure,
          now: _now,
        );
      }
      canvas.isWaiting = place.keeper == null || _follower!.sheet == null;
      return;
    }
    if (_keeper case final keeper?) return keeper.go(place);
    // The device that kept it is gone.
    final last = _follower?.last;
    _follower = null;
    canvas
      ..drawTogether()
      ..isWaiting = false;
    _keeper = CanvasKeeper(
      place,
      canvas,
      line: line,
      after: last,
      drew: _drew,
      now: _now,
    );
  }

  CanvasWire _begin(ChatCanvas canvas) {
    final line = _makeLine()
      ..refused = (refused) {
        _isRefused = refused;
        notifyListeners();
      };
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      _keeper?.tick();
      _follower?.tick();
    });
    canvas.onChange = (by) {
      _keeper?.changed(by);
      _follower?.change(canvas);
    };
    _canvas = canvas;
    return _line = line;
  }

  void _drew(Author by, String id) {
    newest[by] = id;
    notifyListeners();
  }

  /// The one that another device keeps.
  void _show() {
    final canvas = _canvas!, sheet = _follower!.sheet;
    if (sheet != null) {
      canvas.show(sheet);
    } else if (_canBeTaken) {
      canvas.show(ChatCanvas(text: canvas.text)..height = canvas.height);
    }
    canvas.isWaiting = sheet == null || _follower!.isAlone;
  }

  void end() {
    final canvas = _canvas;
    if (canvas == null) return;
    _keeper?.end();
    _follower?.end();
    _clock?.cancel();
    _canvas = _line = _keeper = _follower = _clock = null;
    newest.clear();
    _isRefused = false;
    canvas
      ..onChange = null
      ..drawAlone();
    notifyListeners();
  }

  @override
  void dispose() {
    end();
    super.dispose();
  }
}

/// Somebody else who draws, and what they are called.
typedef CanvasPerson = ({String name, Author by});

/// The colour of what somebody drew last.
class InkDot extends StatelessWidget {
  const InkDot(this.by, this.shared, this.canvas, {super.key});
  final Author by;
  final SharedCanvas shared;
  final ChatCanvas canvas;

  @override
  Widget build(BuildContext context) {
    final things = canvas.things.where((thing) => thing.by == by);
    final thing =
        things.where((thing) => thing.id == shared.newest[by]).firstOrNull ??
        things.lastOrNull ??
        Thing('', ThingKind.words, by: by);
    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        color: thing.color.color,
        shape: BoxShape.circle,
      ),
    );
  }
}

/// The others' names on the paper, each at what they drew last.
class CanvasNames extends StatelessWidget {
  const CanvasNames(this.people, this.shared, this.canvas, {super.key});
  final List<CanvasPerson> people;
  final SharedCanvas shared;
  final ChatCanvas canvas;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: LayoutBuilder(
      builder: (context, paper) => ListenableBuilder(
        listenable: Listenable.merge([shared, canvas]),
        builder: (context, _) => Stack(
          fit: StackFit.expand,
          children: [
            for (final (:name, :by) in people)
              if (canvas.get(shared.newest[by]) case final thing?)
                TweenAnimationBuilder(
                  key: ValueKey(by),
                  tween: Tween(
                    end: canvas.spot(thing) * (paper.maxWidth / 1000),
                  ),
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 300),
                  curve: Curves.easeOut,
                  builder: (_, at, name) =>
                      CustomSingleChildLayout(delegate: _At(at), child: name),
                  child: _name(name, thing.color),
                ),
          ],
        ),
      ),
    ),
  );

  static Widget _name(String name, Ink ink) => Container(
    constraints: const BoxConstraints(maxWidth: 174),
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
    decoration: BoxDecoration(
      color: ink.color,
      borderRadius: const BorderRadius.all(Radius.circular(9))
          .copyWith(topLeft: const Radius.circular(2)),
    ),
    child: Text(
      name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textScaler: TextScaler.noScaling,
      style: const TextStyle(
        fontSize: 11,
        height: 1.3,
        fontWeight: FontWeight.w600,
        color: Colors.white,
      ),
    ),
  );
}

/// None goes over the paper's edge.
class _At extends SingleChildLayoutDelegate {
  const _At(this.spot);
  final Offset spot;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints paper) => paper.loosen();

  @override
  Offset getPositionForChild(Size paper, Size name) => Offset(
    spot.dx.clamp(0, math.max(0, paper.width - name.width)),
    spot.dy.clamp(0, math.max(0, paper.height - name.height)),
  );

  @override
  bool shouldRelayout(_At old) => old.spot != spot;
}
