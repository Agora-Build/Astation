import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'keyboard.dart';

/// Content that lands over a few frames is revealed in one glide, not a
/// glide restarted each frame.
const revealSettle = Duration(milliseconds: 50);

/// Glides [position] to [target] in one motion whose length follows the
/// distance: a short reveal is quick, a long one still easy to follow.
Future<void> glide(ScrollPosition position, double target) {
  final to = target.clamp(position.minScrollExtent, position.maxScrollExtent);
  final distance = (to - position.pixels).abs();
  if (distance < 1) return Future.value();
  final ms = (200 + distance * .4).clamp(240.0, 520.0).round();
  return position.animateTo(
    to,
    duration: Duration(milliseconds: ms),
    curve: Curves.easeOutCubic,
  );
}

/// Wraps one vertical scroll view. When a tap inside it makes the content
/// longer, it scrolls just far enough to show what was added at the bottom,
/// never moving the tapped spot off the top. A result that lands below the
/// fold is otherwise never seen. A tap that nothing in it takes closes the
/// keyboard.
class RevealNewContent extends StatefulWidget {
  const RevealNewContent({super.key, required this.child});

  final Widget child;

  /// What this tap adds shows where it was tapped, so nothing scrolls for it.
  static void skip(BuildContext context) =>
      context.findAncestorStateOfType<_RevealNewContentState>()?._tapInContent =
          null;

  @override
  State<RevealNewContent> createState() => _RevealNewContentState();
}

class _RevealNewContentState extends State<RevealNewContent> {
  /// Long enough for a host's reply to the tap; later growth isn't the tap's.
  static const window = Duration(seconds: 4);

  /// How close to the top the tapped spot may go.
  static const margin = 48.0;

  ScrollableState? _scrollable;
  double? _extent;
  double _inset = 0;
  double? _insetSeen;
  Offset? _down;
  var _touching = 0;
  double? _tapInContent;
  Timer? _armed;
  Timer? _settle;

  void _pointerUp(PointerUpEvent event) {
    final down = _down;
    _down = null;
    final scrollable = _scrollable;
    final box = scrollable?.context.findRenderObject();
    if (down == null ||
        (event.position - down).distance > kTouchSlop ||
        scrollable == null ||
        box is! RenderBox ||
        !box.attached ||
        !scrollable.position.hasPixels) {
      return;
    }
    final top = box.localToGlobal(Offset.zero).dy;
    _tapInContent = event.position.dy - top + scrollable.position.pixels;
    _armed?.cancel();
    _armed = Timer(window, () => _armed = null);
  }

  bool _metrics(ScrollMetricsNotification notification) {
    final metrics = notification.metrics;
    if (notification.depth != 0 ||
        metrics.axisDirection != AxisDirection.down) {
      return false;
    }
    final scrollable = Scrollable.maybeOf(notification.context);
    if (scrollable == null) return false;
    _scrollable = scrollable;
    final previous = _extent;
    final extent = metrics.maxScrollExtent;
    _extent = extent;
    // The keyboard changes the extent too; the field focused already
    // scrolls itself into view.
    final keyboard = _insetSeen != null && _insetSeen != _inset;
    _insetSeen = _inset;
    final tapInContent = _tapInContent;
    if (previous == null ||
        keyboard ||
        extent <= previous ||
        tapInContent == null ||
        _armed == null) {
      return false;
    }
    final position = scrollable.position;
    if (math.min(extent, tapInContent - margin) <= position.pixels + 1) {
      return false;
    }
    _settle?.cancel();
    _settle = Timer(revealSettle, () {
      // Never pull the page from under a finger or a fling.
      if (!mounted ||
          !position.hasPixels ||
          _touching > 0 ||
          position.userScrollDirection != ScrollDirection.idle) {
        return;
      }
      unawaited(
        glide(
          position,
          math.min(position.maxScrollExtent, tapInContent - margin),
        ),
      );
    });
    return false;
  }

  @override
  void dispose() {
    _armed?.cancel();
    _settle?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _inset = MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        _touching++;
        _down = event.position;
      },
      onPointerCancel: (_) {
        _touching--;
        _down = null;
      },
      onPointerUp: (event) {
        _touching--;
        _pointerUp(event);
      },
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: _metrics,
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          excludeFromSemantics: true,
          onTap: closeKeyboard,
          child: widget.child,
        ),
      ),
    );
  }
}

/// Whoever is at the end stays there when something is added or the keyboard
/// comes. Not for a [SingleChildScrollView]: it doesn't ask again once its
/// place was corrected, and then a finger can't move it.
class StayAtEndPhysics extends ScrollPhysics {
  const StayAtEndPhysics({super.parent});

  @override
  StayAtEndPhysics applyTo(ScrollPhysics? ancestor) =>
      StayAtEndPhysics(parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    // The old position doesn't know a jump since the last layout.
    if (!isScrolling && newPosition.pixels >= oldPosition.maxScrollExtent) {
      return newPosition.maxScrollExtent;
    }
    return super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
  }
}

/// A scroll view with an [anchor] that can bring one of its children to a
/// place in it. Flutter's own leaves the anchor out, so a text box that is
/// typed in, or a row a screen reader goes to, ends up off the screen.
class AnchoredScrollView extends CustomScrollView {
  const AnchoredScrollView({
    super.key,
    super.controller,
    super.primary,
    super.physics,
    super.center,
    super.anchor,
    super.slivers,
    super.semanticChildCount,
    super.keyboardDismissBehavior,
  });

  @override
  Widget buildViewport(
    BuildContext context,
    ViewportOffset offset,
    AxisDirection axisDirection,
    List<Widget> slivers,
  ) => _AnchoredViewport(
    axisDirection: axisDirection,
    offset: offset,
    center: center,
    anchor: anchor,
    slivers: slivers,
  );
}

class _AnchoredViewport extends Viewport {
  _AnchoredViewport({
    super.axisDirection,
    required super.offset,
    super.center,
    super.anchor,
    super.slivers,
  });

  @override
  RenderViewport createRenderObject(BuildContext context) =>
      _RenderAnchoredViewport(
        axisDirection: axisDirection,
        crossAxisDirection: Viewport.getDefaultCrossAxisDirection(
          context,
          axisDirection,
        ),
        anchor: anchor,
        offset: offset,
      );
}

class _RenderAnchoredViewport extends RenderViewport {
  _RenderAnchoredViewport({
    super.axisDirection,
    required super.crossAxisDirection,
    required super.offset,
    super.anchor,
  });

  @override
  RevealedOffset getOffsetToReveal(
    RenderObject target,
    double alignment, {
    Rect? rect,
    Axis? axis,
  }) {
    final revealed = super.getOffsetToReveal(
      target,
      alignment,
      rect: rect,
      axis: axis,
    );
    final shift = size.height * anchor;
    return RevealedOffset(
      offset: revealed.offset + shift,
      rect: revealed.rect.translate(0, -shift),
    );
  }
}
