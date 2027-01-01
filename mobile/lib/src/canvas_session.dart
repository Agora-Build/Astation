import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas.dart';
import 'models.dart';

/// What carries the messages of a session's canvas to everybody in it. One may
/// come late, twice or not at all.
abstract class CanvasWire {
  /// A message, and whose uid sent it.
  void Function(int uid, Uint8List message) heard = (_, _) {};

  /// It is in, or in again. What was sent meanwhile is missing.
  void Function() isIn = () {};

  /// A message didn't go out.
  void Function() failed = () {};

  /// Agora doesn't let it in, which isn't the network's fault. It tries again
  /// by itself, and says so when it is in.
  void Function(bool refused) refused = (_) {};

  void join(CanvasPlace place);
  void renew(String token);
  void send(Uint8List message);

  /// What was sent before still goes out.
  void leave();
}

typedef CanvasChange = Map<String, Object?>;

/// One message about a session's canvas.
sealed class CanvasMessage {
  const CanvasMessage();

  /// Agora takes 32 KB, encrypted.
  static const most = 20000;

  Uint8List get data => utf8.encode(jsonEncode(this));
  Map<String, Object?> toJson();

  /// Null for what isn't one.
  static CanvasMessage? read(Uint8List data) {
    try {
      final json = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
      int number(String name) => _whole(json[name])!;
      final changes = json['changes'];
      switch (json['op']) {
        case 'sync':
          return const SyncMessage();
        case 'canvas' when json.containsKey('canvas'):
          final part = number('part'), of = number('of');
          if (part < 1 || part > of) return null;
          final canvas = json['canvas'] as Map<String, Object?>?;
          final paper = canvas == null
              ? null
              : (
                  height: (canvas['height']! as num).toDouble(),
                  text: (canvas['text']! as num).toDouble(),
                  things: canvas['things']! as List<Object?>,
                );
          if (paper != null &&
              !(paper.height >= 100 &&
                  paper.height <= 20000 &&
                  paper.text >= 8 &&
                  paper.text <= 100)) {
            return null;
          }
          return SheetMessage(number('v'), part, of, paper);
        case 'draw':
          return DrawMessage(number('n'), changes! as List<Object?>);
        case 'drawn':
          return DrawnMessage(
            number('v'),
            Author(json['by']! as String),
            changes! as List<Object?>,
            n: _whole(json['n']),
          );
      }
      // What isn't as the contract has it counts as nothing.
      // ignore: avoid_catches_without_on_clauses
    } catch (_) {}
    return null;
  }

  static int? _whole(Object? value) =>
      value is num && value.isFinite && value == value.truncate()
      ? value.toInt()
      : null;
}

/// The keeper shall send all of it.
class SyncMessage extends CanvasMessage {
  const SyncMessage();

  @override
  Map<String, Object?> toJson() => const {'op': 'sync'};
}

/// All of it as of change [v], or a part of its things. Without a [paper] the
/// session has none.
class SheetMessage extends CanvasMessage {
  const SheetMessage(this.v, this.part, this.of, this.paper);
  final int v, part, of;
  final CanvasPaper? paper;

  @override
  Map<String, Object?> toJson() => {
    'op': 'canvas',
    'v': v,
    'part': part,
    'of': of,
    'canvas': switch (paper) {
      (:final height, :final text, :final things) => {
        'height': height,
        'text': text,
        'things': things,
      },
      null => null,
    },
  };
}

/// What somebody drew.
class DrawMessage extends CanvasMessage {
  const DrawMessage(this.n, this.changes);
  final int n;
  final List<Object?> changes;

  @override
  Map<String, Object?> toJson() => {'op': 'draw', 'n': n, 'changes': changes};
}

/// Change [v], from the keeper: what was taken of the [DrawMessage] with this
/// [n], or what was done on the keeper's device.
class DrawnMessage extends CanvasMessage {
  const DrawnMessage(this.v, this.by, this.changes, {this.n});
  final int v;
  final int? n;
  final Author by;
  final List<Object?> changes;

  @override
  Map<String, Object?> toJson() => {
    'op': 'drawn',
    'v': v,
    'by': by.name,
    'n': ?n,
    'changes': changes,
  };
}

/// What somebody has to do to get from [old] to [now], and whether that is all.
({List<CanvasChange> changes, bool isAll}) changesBetween(
  ChatCanvas old,
  ChatCanvas now,
  Author by,
) {
  final sheet = old.copy(), changes = <CanvasChange>[];
  void take(CanvasChange change) {
    if (sheet.draw([change], by).isNotEmpty) changes.add(change);
  }

  final kept = {for (final thing in now.things) thing.id};
  for (final Thing(:id) in old.things) {
    if (!kept.contains(id)) take({'do': 'remove', 'id': id});
  }
  final there = {for (final thing in sheet.things) thing.id: thing.given};
  for (final thing in now.things) {
    final is_ = thing.given, was = there[thing.id];
    if (was == null) {
      take({'do': 'add', ...is_}..remove('by'));
    } else if (!_same(was, is_)) {
      take({
        'do': 'change',
        'id': thing.id,
        for (final MapEntry(:key, :value) in is_.entries)
          if (key != 'by' && !_same(was[key], value)) key: value,
        for (final key in was.keys)
          if (!is_.containsKey(key)) key: null,
      });
    }
  }
  return (changes: changes, isAll: _sameSheet(sheet, now));
}

bool _same(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);
bool _sameSheet(ChatCanvas a, ChatCanvas b) =>
    a.height == b.height &&
    a.text == b.text &&
    _same(a.paper.things, b.paper.things);

/// [canvas] in parts that fit in a message. At least one.
List<CanvasPaper> _parts(ChatCanvas canvas) {
  final (:height, :text, :things) = canvas.paper;
  final parts = [<Object?>[]];
  var size = 0;
  for (final thing in things) {
    final more = utf8.encode(jsonEncode(thing)).length + 1;
    if (size > 0 && size + more > CanvasMessage.most - 200) {
      parts.add([]);
      size = 0;
    }
    parts.last.add(thing);
    size += more;
  }
  return [for (final part in parts) (height: height, text: text, things: part)];
}

void _giveAll(CanvasWire line, ChatCanvas canvas, int v) {
  final parts = _parts(canvas);
  for (final (i, part) in parts.indexed) {
    line.send(SheetMessage(v, i + 1, parts.length, part).data);
  }
}

/// The thing that was added or changed last.
String? _newest(List<Object?> changes) {
  for (final change in changes.reversed) {
    if (change case {'do': != 'remove', 'id': final String id}) return id;
  }
  return null;
}

/// Somebody else, or an AI, drew this thing.
typedef CanvasDrew = void Function(Author by, String id);

/// A session's canvas on the device that keeps it. It checks what the others
/// draw, numbers every change and gives it to all. The Mac has the same.
class CanvasKeeper {
  /// [after] is the newest number of the device that kept it before.
  CanvasKeeper(
    this._place,
    this._canvas, {
    required this._line,
    int? after,
    CanvasDrew? drew,
    this._now = DateTime.now,
  }) : _drew = drew ?? ((_, _) {}),
       _given = ChatCanvas.of(_canvas.paper, measure: _canvas.measure),
       _v = math.max(_now().millisecondsSinceEpoch, (after ?? 0) + 1) {
    _line
      ..isIn = () {
        _isIn = true;
        _give();
      }
      ..failed = () {
        _isOwed = true;
        _next = _now().add(again);
      }
      ..heard = (uid, data) {
        if (uid != _place.uid) _hear(CanvasMessage.read(data), uid);
      }
      ..join(_place);
  }

  /// So long between two answers with all of it.
  static const pause = Duration(seconds: 1);

  /// So long until it tries again.
  static const again = Duration(seconds: 5);

  CanvasPlace _place;

  /// This device's own.
  final ChatCanvas _canvas;
  final CanvasWire _line;
  final CanvasDrew _drew;
  final DateTime Function() _now;

  /// What the others have.
  ChatCanvas _given;

  /// Always higher than one from before a restart.
  int _v;
  bool _isIn = false;

  /// All of it has to go out.
  bool _isOwed = false;
  DateTime _next = DateTime(0);

  /// With a new token or another device of the owner's, or in another channel
  /// once somebody was taken out.
  void go(CanvasPlace place) {
    final old = _place;
    _place = place;
    if (place.channel != old.channel) {
      _isIn = false;
      _line.join(place);
    } else if (place.token != old.token) {
      _line.renew(place.token);
    }
  }

  /// Nobody else has it any more.
  void end() {
    _v++;
    if (_isIn) _line.send(SheetMessage(_v, 1, 1, null).data);
    _line.leave();
  }

  /// Something was done on this device's canvas.
  void changed(Author by) {
    final now = ChatCanvas.of(_canvas.paper, measure: _canvas.measure);
    if (_sameSheet(now, _given)) return;
    final (:changes, :isAll) = changesBetween(_given, now, by);
    _given = now;
    _v++;
    if (by != Author.owner) _tell(by, changes);
    if (!_isIn) return;
    final message = DrawnMessage(_v, by, changes).data;
    isAll && changes.length <= 50 && message.length <= CanvasMessage.most
        ? _line.send(message)
        : _give();
  }

  /// Once a second.
  void tick() {
    if (_isIn && _isOwed && !_now().isBefore(_next)) _give();
  }

  void _hear(CanvasMessage? message, int uid) {
    switch (message) {
      case SyncMessage():
        _isOwed = true;
        tick();
      case DrawMessage(:final n, :final changes):
        final by = _place.owners.contains(uid)
            ? Author.owner
            : Author.guest(uid);
        final taken = _canvas.draw(changes, by);
        _given.draw(taken, by);
        _v++;
        _line.send(DrawnMessage(_v, by, taken, n: n).data);
        _tell(by, taken);
      // Only this device gives these.
      case SheetMessage() || DrawnMessage() || null:
    }
  }

  void _tell(Author by, List<Object?> changes) {
    if (_newest(changes) case final id?) _drew(by, id);
  }

  void _give() {
    _isOwed = false;
    _next = _now().add(pause);
    _giveAll(_line, _given, _v);
  }
}

typedef _Open = ({int n, List<CanvasChange> changes, DateTime since});

/// A session's canvas on any other device: the last one the keeper gave, with
/// this device's open changes on top. The Mac has the same.
class CanvasFollower {
  CanvasFollower(
    this._place, {
    required this._line,
    required this.changed,
    CanvasDrew? drew,
    this.measure,
    this._now = DateTime.now,
  }) : _drew = drew ?? ((_, _) {}),
       _me = _place.owners.contains(_place.uid)
           ? Author.owner
           : Author.guest(_place.uid) {
    _line
      ..isIn = () {
        _isIn = true;
        _ask();
      }
      ..heard = (uid, data) {
        if (uid == _place.keeper) _hear(CanvasMessage.read(data));
      }
      ..join(_place);
  }

  /// So long without what it waits for, and it asks for all of it.
  static const patience = Duration(seconds: 5);
  static const _mostParts = 200;

  /// Null while there is none, or while it isn't here yet.
  ChatCanvas? get sheet => _sheet;
  ChatCanvas? _sheet;

  /// [sheet] is another one.
  final void Function() changed;
  final CanvasDrew _drew;
  final double Function(String line, double size)? measure;

  CanvasPlace _place;
  final Author _me;
  final CanvasWire _line;
  final DateTime Function() _now;

  /// The keeper's canvas as of change [_v].
  ChatCanvas? _base;
  int? _v;

  /// The highest number so far, of whatever keeper.
  int? get last => _last;
  int? _last;

  /// No device of the owner's is in, so nobody takes what is drawn.
  bool get isAlone => _place.keeper == null;
  ({int v, int of, Map<int, CanvasPaper> there})? _parts;

  /// Changes that came before the one that is next.
  final _later = <int, DrawnMessage>{};
  var _open = <_Open>[];

  /// No two devices of the owner's use the same ones.
  int _n = 1 + math.Random().nextInt(1000000000);
  bool _isIn = false;
  DateTime _asked = DateTime(0);

  /// With a new token, in another channel, or another device keeps it. Its
  /// numbers begin anew.
  void go(CanvasPlace place) {
    final old = _place;
    _place = place;
    if (place.channel != old.channel || place.keeper != old.keeper) {
      _v = null;
      _parts = null;
      _later.clear();
    }
    if (place.channel != old.channel) {
      _isIn = false;
      return _line.join(place);
    }
    if (place.token != old.token) _line.renew(place.token);
    if (place.keeper != old.keeper) _ask();
  }

  void end() => _line.leave();

  /// What was done here. It shows at once, and what breaks a rule doesn't.
  void change(ChatCanvas now) {
    final sheet = _sheet;
    if (sheet == null) return;
    var (:changes, isAll: _) = changesBetween(sheet, now, _me);
    while (changes.isNotEmpty) {
      var some = changes.take(50).toList();
      _n++;
      while (some.length > 1 &&
          DrawMessage(_n, some).data.length > CanvasMessage.most) {
        some = some.sublist(0, some.length - some.length ~/ 2);
      }
      changes = changes.sublist(some.length);
      _open.add((n: _n, changes: some, since: _now()));
      _line.send(DrawMessage(_n, some).data);
    }
    _show();
  }

  /// Once a second.
  void tick() {
    final now = _now(), waited = now.difference(_asked);
    bool isLate(DateTime since) => now.difference(since) >= patience;
    if (waited >= patience &&
            (_v == null ||
                _parts != null ||
                _open.any((one) => isLate(one.since))) ||
        _later.isNotEmpty && waited >= const Duration(seconds: 1)) {
      _ask();
    }
  }

  /// Nobody answers while no device of the owner's is in.
  void _ask() {
    if (!_isIn || _place.keeper == null) return;
    _asked = _now();
    _line.send(const SyncMessage().data);
  }

  void _hear(CanvasMessage? message) {
    switch (message) {
      case SheetMessage(:final v, :final part, :final of, :final paper):
        if (v < (_v ?? v) || v < (_parts?.v ?? v) || of > _mostParts) return;
        if (paper == null) return _take(null, v);
        if (_parts?.v != v || _parts?.of != of) {
          _parts = (v: v, of: of, there: {});
        }
        final there = _parts!.there..[part] = paper;
        if (there.length < of) return;
        final all = (
          height: paper.height,
          text: paper.text,
          things: [for (var i = 1; i <= of; i++) ...there[i]!.things],
        );
        _take(ChatCanvas.of(all, measure: measure), v);
      case DrawnMessage(:final v):
        if (v <= (_v ?? 0)) {
          _close(message);
        } else {
          _later[v] = message;
          _catchUp();
        }
        _show();
      // A new keeper without a canvas asks the owner's other device.
      case SyncMessage() when _me == Author.owner:
        if (_base case final base?) _giveAll(_line, base, _last!);
      case SyncMessage() || DrawMessage() || null:
    }
  }

  void _take(ChatCanvas? sheet, int v) {
    _base = sheet;
    _count(v);
    _parts = null;
    _later.removeWhere((number, _) => number <= v);
    _catchUp();
    if (_base == null) _open = [];
    _open = [
      for (final one in _open)
        if (!_isThere(one.changes))
          (n: one.n, changes: one.changes, since: _now()),
    ];
    for (final (:n, :changes, since: _) in _open) {
      _line.send(DrawMessage(n, changes).data);
    }
    _show();
  }

  void _count(int v) {
    _v = v;
    _last = math.max(_last ?? 0, v);
  }

  /// Takes every change whose turn it is.
  void _catchUp() {
    while (_v != null) {
      final drawn = _later.remove(_v! + 1);
      if (drawn == null) return;
      _count(drawn.v);
      _close(drawn);
      _base?.draw(drawn.changes, drawn.by);
      if (drawn.by == _me) continue;
      if (_newest(drawn.changes) case final id?) _drew(drawn.by, id);
    }
  }

  /// The keeper has seen this one of this device's.
  void _close(DrawnMessage drawn) {
    if (drawn.by == _me) _open.removeWhere((one) => one.n == drawn.n);
  }

  /// The keeper's canvas has them already.
  bool _isThere(List<CanvasChange> changes) {
    final base = _base;
    if (base == null) return false;
    return changes.every((change) {
      final id = change['id'], there = base.get(id);
      switch (change['do']) {
        case 'add':
          return there != null;
        case 'remove':
          return there == null;
      }
      final changed = (base.copy()..draw([change], _me)).get(id);
      return there != null && _same(changed?.given, there.given);
    });
  }

  void _show() {
    final sheet = _base?.copy();
    for (final one in _open) {
      sheet?.draw(one.changes, _me);
    }
    _sheet = sheet;
    changed();
  }
}
