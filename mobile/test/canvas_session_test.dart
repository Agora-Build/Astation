import 'dart:convert';
import 'dart:math';

import 'package:astation_mobile/src/canvas.dart';
import 'package:astation_mobile/src/canvas_session.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/signaling.dart';

double _measure(String line, double size) => line.length * size / 2;

/// The keeper's device.
class _Owner {
  _Owner(
    CanvasPlace place,
    MadeUpSignaling net,
    CanvasWire wire, {
    this.saved,
  }) {
    keeper = CanvasKeeper(
      place,
      canvas,
      line: wire,
      drew: (by, id) => drew.add('${by.name} $id'),
      now: () => net.now,
    );
    canvas.onChange = keeper.changed;
    net.ticks.add(keeper.tick);
  }

  final ChatCanvas? saved;
  late final canvas = saved ?? ChatCanvas(text: 22, measure: _measure)
    ..height = 650;
  late final CanvasKeeper keeper;
  final drew = <String>[];

  /// Something is done on this device.
  void does(List<CanvasChange> changes, [Author by = Author.owner]) {
    canvas.draw(changes, by);
    keeper.changed(by);
  }
}

/// The canvas of a session on several devices, without Agora. The Mac has the
/// same tests.
void main() {
  late MadeUpSignaling net;
  setUp(() => net = MadeUpSignaling());

  CanvasPlace place(
    int uid, {
    int epoch = 1,
    int? keeper = 1201,
    String token = 't',
  }) => CanvasPlace(
    appId: 'app',
    uid: uid,
    channel: 'c$epoch',
    key: 'k$epoch',
    token: token,
    keeper: keeper,
    owners: const {1201, 1202},
  );
  CanvasFollower guest(int uid, {MadeUpWire? wire, CanvasDrew? drew}) {
    final guest = CanvasFollower(
      place(uid),
      line: wire ?? net.wire(),
      changed: () {},
      drew: drew,
      measure: _measure,
      now: () => net.now,
    );
    net.ticks.add(guest.tick);
    return guest;
  }

  CanvasChange box(String id, [num x = 100]) => {
    'do': 'add',
    'id': id,
    'kind': 'box',
    'x': x,
    'y': 100,
    'w': 100,
    'h': 80,
  };
  // What a person does on their device.
  void does(CanvasFollower guest, Author by, List<CanvasChange> changes) =>
      guest.change(guest.sheet!.copy()..draw(changes, by));
  List<String>? ids(ChatCanvas? sheet) =>
      sheet?.things.map((thing) => thing.id).toList();
  String written(ChatCanvas canvas) {
    final (:height, :text, :things) = ChatCanvas.of(
      canvas.paper,
      measure: _measure,
    ).paper;
    return jsonEncode([height, text, things]);
  }

  void expectSame(_Owner owner, List<CanvasFollower> guests, [String? why]) {
    for (final guest in guests) {
      expect(ids(guest.sheet), ids(owner.canvas), reason: why);
      expect(written(guest.sheet!), written(owner.canvas), reason: why);
    }
  }

  Iterable<Type> sent() => net.sent.map((message) => message.runtimeType);
  int syncs() => net.sent.whereType<SyncMessage>().length;
  final tomsName = Author.guest(1301), minasName = Author.guest(1302);

  test('the line of the phone’s native side', () async {
    final messenger =
        TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    const channel = MethodChannel('build.agora.astation/canvas.v1');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Map<Object?, Object?> args(int call) => calls[call].arguments as Map;

    final old = const NativeGateway().canvasWire();
    final line = const NativeGateway().canvasWire();
    final heard = <String>[];
    void listen(String name, CanvasWire line) => line
      ..heard = ((uid, message) => heard.add('$name $uid $message'))
      ..isIn = (() => heard.add('$name is in'))
      ..failed = (() => heard.add('$name failed'))
      ..refused = ((refused) => heard.add('$name refused $refused'));
    listen('old', old);
    listen('new', line);
    line
      ..join(place(1301))
      ..renew('t2')
      ..send(Uint8List.fromList([1, 2]))
      ..leave();
    await pumpEventQueue();
    expect(
      [for (final call in calls) call.method],
      ['join', 'renew', 'send', 'leave'],
    );
    final id = args(0)['id'];
    expect(args(0), {
      'id': id,
      'appId': 'app',
      'uid': 1301,
      'channel': 'c1',
      'key': 'k1',
      'token': 't',
    });
    expect(args(1), {'id': id, 'token': 't2'});
    expect(args(2), {
      'id': id,
      'message': [1, 2],
    });

    Future<void> tell(String what, Map<String, Object?> more) =>
        messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(what, more)),
          (_) {},
        );
    await tell('isIn', {'id': id});
    await tell('isIn', {'id': (id! as int) - 1});
    await tell('heard', {
      'id': id,
      'uid': 1201,
      'message': Uint8List.fromList([3]),
    });
    await tell('failed', {'id': id});
    await tell('refused', {'id': id, 'refused': true});
    expect(heard, [
      'new is in',
      'new 1201 [3]',
      'new failed',
      'new refused true',
    ]);
  });

  test('messages as the contract has them', () {
    const box = {'id': '1301-1', 'x': 12.3};
    final messages = <CanvasMessage, String>{
      const SyncMessage(): '{"op":"sync"}',
      const SheetMessage(41, 1, 3, (height: 690.5, text: 22, things: [box])):
          '{"op":"canvas","v":41,"part":1,"of":3,"canvas":'
          '{"height":690.5,"text":22.0,"things":[{"id":"1301-1","x":12.3}]}}',
      const SheetMessage(42, 1, 1, null):
          '{"op":"canvas","v":42,"part":1,"of":1,"canvas":null}',
      const DrawMessage(7, [box]):
          '{"op":"draw","n":7,"changes":[{"id":"1301-1","x":12.3}]}',
      DrawnMessage(1800000000042, Author.guest(1301), const [], n: 7):
          '{"op":"drawn","v":1800000000042,"by":"1301","n":7,"changes":[]}',
      const DrawnMessage(43, Author.voice, [box]):
          '{"op":"drawn","v":43,"by":"voice",'
          '"changes":[{"id":"1301-1","x":12.3}]}',
    };
    messages.forEach((message, json) {
      expect(utf8.decode(message.data), json);
      final read = CanvasMessage.read(utf8.encode(json));
      expect(read.runtimeType, message.runtimeType);
      expect(jsonEncode(read), json);
    });
    for (final json in [
      '',
      '[]',
      '{"op":"canvas","v":1,"part":2,"of":1,"canvas":null}',
      '{"op":"canvas","v":1,"part":1,"of":1}',
      '{"op":"canvas","v":1,"part":1,"of":0,"canvas":null}',
      '{"op":"canvas","v":1,"part":1,"of":1,'
          '"canvas":{"height":1e9,"text":22,"things":[]}}',
      '{"op":"drawn","v":1.5,"by":"1301","changes":[]}',
      '{"op":"drawn","v":1,"by":1301,"changes":[]}',
      '{"op":"draw","n":1}',
    ]) {
      expect(CanvasMessage.read(utf8.encode(json)), isNull, reason: json);
    }
  });

  test('everybody draws on one canvas', () {
    final owner = _Owner(place(1201), net, net.wire())..does([box('1')]);
    final seen = <String>[];
    final tom = guest(1301);
    final mina = guest(1302, drew: (by, id) => seen.add('${by.name} $id'));
    expect(tom.sheet, isNull);
    net.run(3);
    expectSame(owner, [tom, mina], 'as it was');
    net.sent.clear();

    does(tom, tomsName, [
      box('1301-a', 300),
      {
        'do': 'add',
        'id': '1301-b',
        'kind': 'arrow',
        'from': '1301-a',
        'to': '1',
        'words': 'Bigger?',
      },
    ]);
    expect(ids(tom.sheet), ['1', '1301-a', '1301-b'], reason: 'at once');
    owner.does([box('2', 500)]);
    expect(ids(mina.sheet), ['1']);
    net.run(1);
    expect(ids(owner.canvas), [
      '1',
      '2',
      '1301-a',
      '1301-b',
    ], reason: 'in the keeper’s order');
    expectSame(owner, [tom, mina]);

    owner
      ..does([box('w1', 700)], Author.voice)
      ..does([
        {'do': 'change', 'id': '1301-a', 'ink': 'red'},
        {'do': 'remove', 'id': '1'},
      ]);
    does(mina, minasName, [
      {
        'do': 'add',
        'id': '1302-a',
        'kind': 'line',
        'points': [
          [1, 1],
          [40, 60.04],
        ],
      },
    ]);
    net.run(1);
    expectSame(owner, [tom, mina]);
    final changed = tom.sheet!.get('1301-a')!;
    expect(
      (changed.ink, changed.by),
      (Ink.red, tomsName),
      reason: 'whoever changed it',
    );
    expect(tom.sheet!.get('w1')!.color, Ink.purple);
    expect(owner.drew, ['1301 1301-b', 'voice w1', '1302 1302-a']);
    expect(seen, ['owner 2', '1301 1301-b', 'voice w1', 'owner 1301-a']);
    expect(sent(), isNot(contains(SheetMessage)), reason: 'only the changes');

    owner.keeper.end();
    net.run(1);
    expect(tom.sheet, isNull, reason: 'Draw Alone takes it back');
  });

  test('a change against the rules', () {
    final owner = _Owner(place(1201), net, net.wire())..does([box('1')]);
    final wire = net.wire();
    final tom = guest(1301, wire: wire), mina = guest(1302);
    net.run(3);
    // An app without the rules.
    wire.send(
      const DrawMessage(7, [
        {'do': 'remove', 'id': '1'},
        {'do': 'add', 'id': '1302-9', 'kind': 'line'},
      ]).data,
    );
    net.run(1);
    expect(ids(owner.canvas), ['1']);
    final answer = net.sent.last as DrawnMessage;
    expect((answer.by, answer.n), (tomsName, 7));
    expect(answer.changes, isEmpty);
    // Only the keeper says what there is.
    wire
      ..send(
        const DrawnMessage(9000000000000, Author.owner, [
          {'do': 'remove', 'id': '1'},
        ]).data,
      )
      ..send(const SheetMessage(9000000000000, 1, 1, null).data);
    net.run(1);
    expectSame(owner, [tom, mina]);
    // The owner took the thing away before Tom's change arrived.
    does(tom, tomsName, [box('1301-a')]);
    net.run(1);
    owner.does([
      {'do': 'remove', 'id': '1301-a'},
    ]);
    does(tom, tomsName, [
      {'do': 'change', 'id': '1301-a', 'x': 200},
    ]);
    expect(ids(tom.sheet), ['1', '1301-a']);
    net.run(1);
    expect(ids(tom.sheet), ['1']);
    expectSame(owner, [tom, mina]);
  });

  test('a gap in the numbers', () {
    final owner = _Owner(place(1201), net, net.wire()), tom = guest(1301);
    net
      ..run(1)
      ..drops = 1;
    owner
      ..does([box('1')])
      ..does([box('2', 300)]);
    net
      ..sent.clear()
      ..run(.05);
    expect(ids(tom.sheet), isEmpty, reason: 'the second waits for the first');
    net.run(2);
    expectSame(owner, [tom]);
    expect(syncs(), 1);
    // Late, but not lost: nobody asks.
    net
      ..sent.clear()
      ..delay = (.01, .3);
    for (var i = 3; i < 12; i++) {
      owner.does([box('$i', 300 + i)]);
    }
    net.run(3);
    expectSame(owner, [tom]);
    expect(syncs(), lessThanOrEqualTo(1));
    // Its own change is lost on the way, then the answer.
    net.delay = (.01, .03);
    for (final lost in ['change', 'answer']) {
      net.drops = lost == 'change' ? 1 : 0;
      does(tom, tomsName, [box('1301-$lost')]);
      if (lost == 'answer') {
        net
          ..run(.005)
          ..drops = 1;
      }
      net.run(20);
      expectSame(owner, [tom], lost);
      expect(owner.canvas.get('1301-$lost'), isNotNull);
    }
    net
      ..sent.clear()
      ..run(60);
    expect(net.sent, isEmpty, reason: 'quiet when nothing is missing');
  });

  test('the keeper is away', () {
    final wire = net.wire(), owner = _Owner(place(1201), net, wire);
    final tom = guest(1301), mina = guest(1302);
    owner.does([box('1')]);
    net.run(1);
    wire.isUp = false;
    does(tom, tomsName, [box('1301-a', 300)]);
    does(tom, tomsName, [
      {'do': 'change', 'id': '1301-a', 'ink': 'green'},
    ]);
    owner.does([box('2', 500)]);
    net.run(30);
    expect(tom.sheet!.get('1301-a')!.ink, Ink.green);
    expect(ids(mina.sheet), ['1']);
    expect(syncs(), lessThan(12));
    wire.isUp = true;
    net.run(8);
    expectSame(owner, [tom, mina]);
    expect(ids(owner.canvas), unorderedEquals(['1', '2', '1301-a']));
    expect(owner.canvas.get('1301-a')!.ink, Ink.green);

    // The app starts again: with the canvas it saved, and numbers that go on.
    wire.leave();
    does(mina, minasName, [box('1302-a', 700)]);
    net.run(10);
    final again = _Owner(
      place(1201),
      net,
      net.wire(),
      saved: owner.canvas.copy(),
    );
    net.run(10);
    expectSame(again, [tom, mina]);
    expect(again.canvas.get('1302-a'), isNotNull);
  });

  test('an epoch later', () {
    final owner = _Owner(place(1201), net, net.wire()), tom = guest(1301);
    final minas = net.wire(), mina = guest(1302, wire: minas);
    net.run(1);
    does(tom, tomsName, [box('1301-a')]);
    net.run(1);
    // Tom was taken out. Everybody else goes to another channel, not at the
    // same moment.
    mina.go(place(1302, epoch: 2));
    does(mina, minasName, [box('1302-a', 300)]);
    expect(ids(mina.sheet), [
      '1301-a',
      '1302-a',
    ], reason: 'nothing goes from her sight');
    net.run(7);
    owner
      ..keeper.go(place(1201, epoch: 2))
      ..does([box('1', 500)]);
    net.run(10);
    expectSame(owner, [mina]);
    expect(owner.canvas.get('1302-a'), isNotNull);
    expect(tom.sheet!.get('1302-a'), isNull);
    // The owner's other device keeps it from now on, with its own numbers.
    final other = _Owner(
      place(1202, epoch: 2, keeper: 1202),
      net,
      net.wire(),
      saved: owner.canvas.copy(),
    );
    mina.go(place(1302, epoch: 2, keeper: 1202));
    other.does([box('9', 700)]);
    net.run(2);
    expectSame(other, [mina]);
    // No device of the owner's is in. Nobody asks for what nobody can answer.
    net
      ..sent.clear()
      ..drops = 1;
    mina.go(place(1302, epoch: 2, keeper: null));
    does(mina, minasName, [box('1302-b', 500)]);
    net.run(30);
    expect(net.sent, hasLength(1));
    expect(mina.sheet!.get('1302-b'), isNotNull, reason: 'it stays in sight');
    mina.go(place(1302, epoch: 2, keeper: 1202));
    net.run(2);
    expectSame(other, [mina]);
    // Only a new token.
    net.sent.clear();
    mina.go(place(1302, epoch: 2, keeper: 1202, token: 't2'));
    expect(minas.place?.token, 't2');
    net.run(10);
    expect(net.sent, isEmpty);
  });

  test('the owner’s other device', () {
    final owner = _Owner(place(1201), net, net.wire())..does([box('1')]);
    final phone = guest(1202), tom = guest(1301);
    net.run(1);
    does(tom, tomsName, [box('1301-a', 300)]);
    net.run(1);
    does(phone, Author.owner, [
      {'do': 'remove', 'id': '1301-a'},
      box('o1202-a', 500),
    ]);
    net.run(1);
    expect(ids(owner.canvas), ['1', 'o1202-a']);
    expectSame(owner, [phone, tom]);
    expect(owner.canvas.get('o1202-a')!.by, Author.owner);
  });

  test('a big canvas in parts', () {
    // More than 200 of one person's: the limit is for what the others send.
    final lines = ChatCanvas.of((
      height: 650,
      text: 22,
      things: [
        for (var i = 0; i < 400; i++)
          Thing(
            'l$i',
            ThingKind.line,
            points: [for (var at = 0; at < 60; at++) Offset(i + .3, at * 9.7)],
          ).given,
      ],
    ), measure: _measure);
    expect(lines.things, hasLength(400));
    final owner = _Owner(place(1201), net, net.wire(), saved: lines);
    net.delay = (.01, .5);
    final tom = guest(1301), mina = guest(1302);
    net.run(3);
    expectSame(owner, [tom, mina]);
    expect(
      net.sent
          .whereType<SheetMessage>()
          .map((message) => message.of)
          .reduce(max),
      greaterThan(5),
    );
    expect(net.largest, lessThanOrEqualTo(CanvasMessage.most));
    // One more, which no guest could add.
    owner.canvas.put(
      Thing(
        'x',
        ThingKind.words,
        place: Rect.fromLTWH(1, 1, 0, 0),
        words: 'One more',
      ),
    );
    net.run(3);
    expectSame(owner, [tom, mina]);
    // A line with more points than others take.
    owner.canvas
      ..clear()
      ..put(
        Thing(
          'pen',
          ThingKind.line,
          points: [
            for (var i = 0; i < 1500; i++)
              Offset(i / 2, 300 + 200 * sin(i / 9)),
          ],
        ),
      );
    net.run(3);
    expect(tom.sheet!.get('pen')!.points.length, inInclusiveRange(100, 500));
    expectSame(owner, [tom, mina]);
  });

  test('steps back and Clear', () {
    final owner = _Owner(place(1201), net, net.wire()), tom = guest(1301);
    final canvas = owner.canvas;
    Thing at(String id, double x) => Thing(
      id,
      ThingKind.box,
      place: Rect.fromLTWH(x, 100, 100, 80),
      words: 'calls',
      ink: Ink.red,
      wide: LineWidth.thick,
      dash: LineStyle.dotted,
    );
    canvas
      ..put(at('1', 100))
      ..put(at('2', 300));
    net.run(1);
    net.sent.clear();
    // Back to what is normal.
    canvas.put(Thing('1', ThingKind.box, place: at('1', 100).place));
    net.run(1);
    expectSame(owner, [tom]);
    expect((net.sent.first as DrawnMessage).changes.single, {
      'do': 'change',
      'id': '1',
      'words': null,
      'ink': null,
      'wide': null,
      'dash': null,
    });
    // The lowest one goes and comes back under the others.
    canvas.erase('1');
    net.run(1);
    expectSame(owner, [tom]);
    canvas.goBack();
    net.run(1);
    expectSame(owner, [tom]);
    expect(ids(tom.sheet), ['1', '2']);
    // An arrow that lies under the thing it points to.
    canvas
      ..put(Thing('3', ThingKind.arrow, from: '1', to: '2'))
      ..things.insert(0, canvas.things.removeLast());
    owner.keeper.changed(Author.owner);
    net.run(1);
    expect(ids(tom.sheet), ['3', '1', '2']);
    expectSame(owner, [tom]);
    canvas.clear();
    net.run(1);
    expect(ids(tom.sheet), isEmpty);
    canvas.goBack();
    net.run(1);
    expectSame(owner, [tom]);
    // The paper gets higher.
    canvas.height = 900;
    owner.keeper.changed(Author.owner);
    net.run(1);
    expect(tom.sheet!.height, 900);
  });

  test('more than 50 changes at once', () {
    final owner = _Owner(place(1201), net, net.wire()), tom = guest(1301);
    net.run(1);
    final sheet = tom.sheet!.copy();
    for (var i = 0; i < 120; i += 40) {
      sheet.draw([
        for (var j = i; j < i + 40; j++) box('1301-$j', j),
      ], tomsName);
    }
    net.sent.clear();
    tom.change(sheet);
    expect(
      net.sent.cast<DrawMessage>().map((message) => message.changes.length),
      [50, 50, 20],
    );
    net.run(1);
    expectSame(owner, [tom]);
    expect(owner.canvas.things, hasLength(120));
  });

  // Everybody draws at once on a bad line. Once it is good again, all have the
  // same.
  test('everything goes wrong', () {
    for (var seed = 1; seed <= 40; seed++) {
      net = MadeUpSignaling(seed)
        ..lost = .15
        ..twice = .1
        ..delay = (.01, 1.5);
      final wires = [for (var i = 0; i < 4; i++) net.wire()];
      final owner = _Owner(place(1201), net, wires.first);
      final guests = [
        for (var i = 1; i < 4; i++) guest(1300 + i, wire: wires[i]),
      ];
      final random = Random(seed + 1000);
      T? any<T>(List<T> all) =>
          all.isEmpty ? null : all[random.nextInt(all.length)];
      var number = 0;
      CanvasChange change(ChatCanvas sheet, Author me, String name) {
        number++;
        final some = any(ids(sheet)!);
        final mine = any([
          for (final thing in sheet.things)
            if (thing.by == me || me == Author.owner) thing.id,
        ]);
        return switch (random.nextInt(9)) {
          0 || 1 when some != null => {
            'do': 'add',
            'id': '$name$number',
            'kind': 'arrow',
            'from': some,
            'to': [500, 300],
            'words': 'a$number',
          },
          2 || 3 || 4 when mine != null => {
            'do': 'change',
            'id': mine,
            'x': number % 800,
            'ink': any(['red', 'blue', 'green']),
          },
          5 when mine != null => {'do': 'remove', 'id': mine},
          _ => box('$name$number', number % 800),
        };
      }

      for (var i = 0; i < 60; i++) {
        net.run(random.nextDouble() * .6);
        if (random.nextInt(25) == 0) {
          final wire = any(wires)!;
          wire.isUp = !wire.isUp;
        }
        switch (random.nextInt(6)) {
          case 0:
            owner.does([change(owner.canvas, Author.owner, 'n')]);
          case 1:
            owner.does([change(owner.canvas, Author.voice, 'w')], Author.voice);
          default:
            final uid = 1301 + random.nextInt(3), me = Author.guest(uid);
            final guest = guests[uid - 1301];
            if (guest.sheet case final sheet?) {
              does(guest, me, [change(sheet, me, '$uid-')]);
            }
        }
      }
      for (final wire in wires) {
        if (!wire.isUp) wire.isUp = true;
      }
      net
        ..lost = 0
        ..twice = 0
        ..delay = (.01, .05);
      // A change that everybody hears shows who has missed something.
      owner.does([box('last')]);
      net.run(30);
      expectSame(owner, guests, 'seed $seed');
      net
        ..sent.clear()
        ..run(30);
      expect(net.sent, isEmpty, reason: 'seed $seed: quiet');
    }
  });
}
