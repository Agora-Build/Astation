import 'dart:math';
import 'dart:typed_data';

import 'package:astation_mobile/src/canvas_session.dart';
import 'package:astation_mobile/src/models.dart';

/// Agora's Signaling, made up. It can lose what is sent, bring it late, in
/// another order and twice.
class MadeUpSignaling {
  MadeUpSignaling([int seed = 1]) : random = Random(seed);
  final Random random;

  DateTime now = DateTime(2027);
  late DateTime _nextTick = now.add(const Duration(seconds: 1));
  final ticks = <void Function()>[];
  final wires = <MadeUpWire>[];
  final sent = <CanvasMessage>[];
  int largest = 0;

  /// What part is lost, and what part comes twice.
  double lost = 0, twice = 0;

  /// In seconds, from and to.
  (double, double) delay = (.01, .03);

  /// The next messages that nobody hears.
  int drops = 0;
  final _queue = <({DateTime at, int order, void Function() run})>[];
  int _order = 0;

  MadeUpWire wire() {
    wires.add(MadeUpWire(this));
    return wires.last;
  }

  static Duration _time(double seconds) =>
      Duration(microseconds: (seconds * 1000000).round());

  void later(double seconds, void Function() run) =>
      _queue.add((at: now.add(_time(seconds)), order: _order++, run: run));

  void send(Uint8List message, CanvasPlace from) {
    sent.add(CanvasMessage.read(message)!);
    largest = max(largest, message.length);
    if (drops > 0) {
      drops--;
      return;
    }
    for (final wire in wires) {
      final place = wire.place;
      if (place == null ||
          (place.channel, place.key) != (from.channel, from.key) ||
          place.uid == from.uid) {
        continue;
      }
      for (var i = random.nextDouble() < twice ? 2 : 1; i > 0; i--) {
        if (random.nextDouble() < lost) continue;
        final (least, most) = delay;
        later(least + random.nextDouble() * (most - least), () {
          if (wire.isUp && wire.place?.channel == from.channel) {
            wire.heard(from.uid, message);
          }
        });
      }
    }
  }

  void run(double seconds) {
    final end = now.add(_time(seconds));
    while (true) {
      _queue.sort(
        (a, b) => a.at == b.at
            ? a.order.compareTo(b.order)
            : a.at.isBefore(b.at)
            ? -1
            : 1,
      );
      final next = _queue.firstOrNull;
      final isTick = next == null || next.at.isAfter(_nextTick);
      final at = isTick ? _nextTick : next.at;
      if (at.isAfter(end)) break;
      if (at.isAfter(now)) now = at;
      if (isTick) {
        _nextTick = _nextTick.add(const Duration(seconds: 1));
        for (final tick in [...ticks]) {
          tick();
        }
      } else {
        _queue.removeAt(0).run();
      }
    }
    now = end;
  }
}

class MadeUpWire extends CanvasWire {
  MadeUpWire(this._net);
  final MadeUpSignaling _net;
  CanvasPlace? place;

  bool get isUp => _isUp;
  bool _isUp = true;
  set isUp(bool up) {
    _isUp = up;
    if (up && place != null) isIn();
  }

  @override
  void join(CanvasPlace place) {
    this.place = place;
    _net.later(.1, () {
      if (isUp && this.place == place) isIn();
    });
  }

  @override
  void renew(String token) => place = _with(place!, token);

  static CanvasPlace _with(CanvasPlace place, String token) => CanvasPlace(
    appId: place.appId,
    uid: place.uid,
    channel: place.channel,
    key: place.key,
    token: token,
    keeper: place.keeper,
    owners: place.owners,
  );

  @override
  void send(Uint8List message) {
    if (!isUp) return _net.later(.1, () => failed());
    if (place case final place?) _net.send(message, place);
  }

  @override
  void leave() => place = null;
}
