import 'dart:convert';
import 'dart:io';

import 'package:astation_mobile/src/canvas.dart';
import 'package:astation_mobile/src/canvas_blocks.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart' hide Ink;
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

/// Equal in meaning: numbers may differ by [off], and order counts only in
/// lists.
Matcher sameAs(Object? expected, [double off = .15]) => predicate((Object? it) {
  bool same(Object? a, Object? b) => switch ((a, b)) {
    (final num a, final num b) => (a - b).abs() <= off,
    (final List a, final List b) =>
      a.length == b.length && a.indexed.every((row) => same(row.$2, b[row.$1])),
    (final Map a, final Map b) =>
      a.length == b.length &&
          a.entries.every(
            (row) => b.containsKey(row.key) && same(row.value, b[row.key]),
          ),
    _ => a == b,
  };
  return same(it, expected);
}, 'is ${jsonEncode(expected)}');

void main() {
  // The Mac's test reads the same file.
  final cases = jsonDecode(
    File('test/canvas_cases.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  List<Map<String, dynamic>> rows(String name) =>
      (cases[name] as List).cast<Map<String, dynamic>>();

  Offset point(Object? at) =>
      Offset(((at as List)[0] as num).toDouble(), (at[1] as num).toDouble());
  List<num> pair(Offset at) => [at.dx, at.dy];
  // The reference doesn't know when a thing was drawn.
  Object json(Thing thing) => thing.toJson()
    ..remove('at')
    ..remove('took');

  ChatCanvas canvas(List<Object?> things, [num text = 22, num height = 650]) =>
      ChatCanvas(
          text: text.toDouble(),
          // As the reference measures.
          measure: (line, size) => line.length * size / 2,
        )
        ..load({
          'things': things,
          'count': 0,
          'sent': <String>[],
          'taken': <String, int>{},
        })
        ..height = height.toDouble();
  ChatCanvas mine() => canvas(cases['things'] as List);

  group('the shared case', () {
    for (final row in rows('routes')) {
      test('${row['name']} at ${row['text']}', () {
        final it = canvas(row['things'], row['text'], row['height']);
        final arrow = it.get('3')!, route = it.route(arrow);
        expect([
          for (final line in route.lines) line.map(pair).toList(),
        ], sameAs(row['lines']));
        expect([
          for (final head in route.heads)
            it.head(head, arrow.wide).map(pair).toList(),
        ], sameAs(row['heads']));
        expect(pair(route.middle), sameAs(row['mid']));
        final Rect(:left, :top, :width, :height) = it.rect(arrow);
        expect([left, top, width, height], sameAs(row['rect']));
      });
    }

    for (final row in rows('blocks')) {
      test('block: ${row['name']}', () {
        final it = mine(), result = it.take(row['block'] as String);
        expect(
          result == null ? null : {'drawn': result.drawn, 'out': result.out},
          row['result'],
        );
        expect(it.things.map(json).toList(), sameAs(row['things']));
      });
    }

    test('moves', () {
      for (final row in rows('moves')) {
        final it = mine();
        expect(
          json(it.moved(it.get(row['id'])!, point(row['by']))),
          sameAs(row['thing']),
        );
      }
    });

    test('sizes', () {
      for (final row in rows('sizes')) {
        final it = mine();
        final [right, low] = row['corner'] as List;
        expect(
          json(
            it.sized(
              it.get(row['id'])!,
              point(row['to']),
              right: right == 1,
              low: low == 1,
            ),
          ),
          sameAs(row['thing']),
        );
      }
    });

    test('places', () {
      for (final row in rows('places')) {
        expect(
          mine().at(point(row['at']), (row['far'] as num).toDouble())?.id,
          row['thing'],
          reason: '${row['at']}',
        );
      }
    });

    test('removed', () {
      final row = cases['removed'] as Map, it = mine();
      it.remove((row['ids'] as List).cast<String>().toSet());
      expect(it.things.map(json).toList(), sameAs(row['things']));
    });

    test('lines', () {
      final row = cases['lines'] as Map;
      List<Offset> line(String name) => (row[name] as List).map(point).toList();
      List<Object> smoothed(List<Offset> line) => [
        ['M', ...pair(line.first)],
        for (final (:bend, :to) in smooth(line))
          bend == null ? ['L', ...pair(to)] : ['Q', ...pair(bend), ...pair(to)],
      ];
      final pen = line('pen');
      expect(thin(pen, .5).map(pair).toList(), sameAs(row['thin']));
      expect(few(pen).map(pair).toList(), sameAs(row['few']));
      expect(smoothed(line('zig')), sameAs(row['smooth']));
      expect(smoothed(const [Offset(5, 5)]), sameAs(row['dot']));
    });

    test('strokes', () {
      for (final row in rows('strokes')) {
        expect(
          canvas([], row['text']).stroke(
            Thing(
              '1',
              ThingKind.line,
              wide: LineWidth.values.byName(row['wide'] as String),
            ),
          ),
          sameAs(row['stroke']),
        );
      }
    });

    test('the file for the agent', () {
      expect(mine().list(), sameAs(cases['list'], 0));
      expect(
        canvas(
          [
            {
              'id': '1',
              'kind': 'box',
              'by': 'owner',
              'x': 100.4,
              'y': 100.6,
              'w': 180,
              'h': 100,
              'ink': 'red',
              'wide': 'thin',
              'dash': 'dashed',
            },
          ],
          40,
          1712.4,
        ).list(),
        sameAs(cases['listOnAPhone'], 0),
      );
    });

    test('the voice AI', () {
      final row = cases['voice'] as Map;
      final it = canvas(row['before'] as List),
          changes = row['changes'] as List;
      String said(bool? done, String wait) => switch (done) {
        true => 'drawn',
        false => 'out',
        null => wait,
      };
      final done = changes.map(it.fromVoice).toList();
      expect([for (final one in done) said(one, 'wait')], row['live']);
      expect([
        for (final (i, change) in changes.indexed)
          if (done[i] == null) said(it.fromVoice(change), 'out'),
      ], row['end']);

      final {'block': String block, 'result': Map result} =
          row['agentTakes'] as Map;
      expect(it.take(block), (drawn: result['drawn'], out: result['out']));
      expect(it.things.map(json).toList(), sameAs(row['things']));
      expect(it.list(), sameAs(row['list'], 0));
      expect(it.list(Author.voice), sameAs(row['listForTheVoice'], 0));
    });

    for (final row in rows('people')) {
      test('everybody in a session: ${row['about']}', () {
        final it = canvas(row['start'] as List);
        final taken = it.draw(
          row['changes'] as List,
          Author(row['by'] as String),
        );
        expect([for (final change in taken) change['id']], row['taken']);
        expect(it.things.map(json).toList(), sameAs(row['after']));
      });
    }

    test('a guest’s things', () {
      final it = canvas([]), guest = Author.guest(1301);
      Map<String, Object?> hi(String id) => {
        'do': 'add',
        'id': id,
        'kind': 'words',
        'x': 1,
        'y': 1,
        'words': 'Hi',
      };
      expect(it.draw([hi('1301-a'), 'no change'], guest), hasLength(1));
      expect(it.get('1301-a')?.color, Ink.black);
      expect(
        (it.list()['things'] as List).single,
        containsPair('by', 'a guest'),
      );
      expect(it.draw([hi('1301-b')], Author.voice), isEmpty);
    });

    test('the file with many lines', () {
      final row = cases['manyLines'] as Map;
      final pen = ((cases['lines'] as Map)['pen'] as List).map(point);
      final it = canvas(
        [
          for (var i = 0; i < (row['count'] as int); i++)
            Thing(
              '${i + 1}',
              ThingKind.line,
              points: [
                for (final at in pen) at + Offset(i.toDouble(), i.toDouble()),
              ],
            ).toJson(),
        ],
        40,
        1700,
      );
      final things = it.list()['things'] as List;
      expect(things, hasLength(row['count'] as int));
      expect(things.first, sameAs(row['first'], 0));
      expect(jsonEncode(things).length, lessThan(row['bytesUnder'] as int));
    });
  });

  group('the agent draws', () {
    const target = PreviewGateway.codex;
    final began = DateTime(2026, 12, 31, 9);
    var minute = 0;
    ChatMessage message(
      String id,
      String markdown, {
      MessageRole role = MessageRole.assistant,
      List<String> files = const [],
      int? at,
    }) => ChatMessage(
      id: id,
      role: role,
      markdown: markdown,
      createdAt: began.add(Duration(minutes: at ?? minute++)),
      files: [
        for (final file in files)
          ChatFile(
            id: file,
            name: file.endsWith('json') ? canvasList : canvasPicture,
            size: 1,
            mediaType: '',
          ),
      ],
    );
    ChatMessage asked(String id, {int? at}) => message(
      id,
      'Draw it',
      role: MessageRole.user,
      files: ['$id-png', '$id-json'],
      at: at,
    );
    String box(String id, [int x = 100]) => jsonEncode({
      'do': 'add',
      'kind': 'box',
      'id': id,
      'x': x,
      'y': 100,
      'w': 100,
      'h': 60,
    });
    String block(List<String> lines) =>
        'Here it is.\n```canvas\n${lines.join('\n')}\n```\nBetter?';

    late ChatCanvas it;
    var kept = 0;
    ChatCanvas fresh([Object? saved]) => ChatCanvas(changed: () => kept++)
      ..load(saved)
      ..height = 1500;
    void show(List<ChatMessage> messages, {bool working = false}) => it.follow(
      Conversation(target: target, messages: messages),
      working: working,
    );
    List<String> ids() => [for (final thing in it.things) thing.id];
    void send(String id) => it.sentAs(asked(id).files);
    ChatCanvas again() => fresh(jsonDecode(jsonEncode(it.toSave())));

    setUp(() {
      minute = kept = 0;
      it = fresh();
    });

    test('once, also in pieces, twice and after a restart', () {
      final sent = asked('one');
      send('one');
      show([sent]);
      expect(it.isAgentDrawing, isFalse);
      final whole = block([box('c1'), box('c2', 300)]);
      for (final part in [60, 100, whole.length - 14]) {
        show([sent, message('a', whole.substring(0, part))], working: true);
        expect(it.isAgentDrawing, isTrue, reason: '$part');
        expect(it.isEmpty, isTrue);
      }
      final answer = message('a', whole);
      show([sent, answer], working: true);
      expect(ids(), ['c1', 'c2']);
      expect(it.isAgentDrawing, isFalse);
      expect(it.drawn('a', 0), (things: 2, out: 0));

      // The owner takes one away. It doesn't come back.
      it.erase('c1');
      show([sent, answer, message('b', 'Done.')]);
      expect(ids(), ['c2']);
      it = again();
      show([sent, answer]);
      expect(ids(), ['c2']);
      // A later answer goes on, also without the canvas being sent again.
      show([
        sent,
        answer,
        message('c', block([box('c3')])),
      ]);
      expect(ids(), ['c2', 'c3']);
    });

    test('only after the message with the canvas', () {
      final early = message('a', block([box('c1')]));
      show([early]);
      send('one');
      show([early]);
      expect(ids(), isEmpty);
      // The message may reach the chat under other file IDs.
      it.follow(
        Conversation(
          target: target,
          messages: [early],
          sending: [
            SendingMessage(
              requestId: 'r',
              text: '',
              files: [asked('one').files.first, asked('two').files.last],
              total: 2,
              state: SendingState.sending,
            ),
          ],
        ),
        working: false,
      );
      show([
        early,
        asked('two'),
        message('b', block([box('c2')])),
      ]);
      expect(ids(), ['c2']);
    });

    test('also when the message is in the part that isn’t loaded', () {
      send('one');
      final sent = asked('one', at: 10);
      show([sent]);
      it = again();
      final old = message('old', block([box('c1')]), at: 5);
      final late = message('late', block([box('c2')]), at: 20);
      // The chat opens with its end, or with old rows while it loads.
      show([old]);
      expect(ids(), isEmpty);
      show([late]);
      expect(ids(), ['c2']);
      show([old, sent, late]);
      expect(ids(), ['c2']);
    });

    test('not on another device, nor on a canvas made since', () {
      show([
        asked('one'),
        message('a', block([box('c1')])),
      ]);
      expect(ids(), isEmpty);
      expect(it.drawn('a', 0), isNull);

      final sent = asked('two');
      send('two');
      show([sent]);
      it.clear();
      show([
        sent,
        message('b', block([box('c1')])),
      ]);
      expect(ids(), isEmpty);
      // One step back to that canvas, and it is drawn after all.
      it.goBack();
      expect(ids(), ['c1']);
      expect(it.drawn('b', 0), (things: 1, out: 0));
    });

    test('never for words of a person', () {
      final sent = asked('one');
      send('one');
      show([
        sent,
        message('p', block([box('c1')]), role: MessageRole.user),
      ]);
      expect(ids(), isEmpty);
      show([sent, message('a', '```json\n${box('c1')}\n```')]);
      expect(ids(), isEmpty);
    });

    test('and what can’t be read or doesn’t fit is left out', () {
      final sent = asked('one');
      send('one');
      show([
        sent,
        message('a', block(['{"do":"add"', box('c1')])),
        message('b', block([box('c2'), box('c3', 990), box('c4', 2000)])),
      ]);
      expect(ids(), ['c2']);
      expect(it.drawn('a', 0), isNull);
      expect(it.drawn('b', 0), (things: 1, out: 2));
    });

    test('and the owner’s steps are only the owner’s', () {
      final sent = asked('one');
      const mine = Thing('1', ThingKind.box, place: Rect.fromLTWH(9, 9, 90, 9));
      it.put(mine);
      send('one');
      show([sent]);
      it.put(it.moved(mine, const Offset(50, 0)));
      final first = message('a', block([box('c1')]));
      show([sent, first]);
      it.put(it.moved(it.get('c1')!, const Offset(0, 500)));
      show([
        sent,
        first,
        message(
          'b',
          block([
            '{"do":"change","id":"c1","ink":"red"}',
            '{"do":"add","kind":"arrow","id":"c2","from":"1","to":"c1"}',
          ]),
        ),
      ]);

      it.goBack();
      // Where the agent put it, in the colour it has since.
      expect(it.get('c1')!.place.top, 100);
      expect(it.get('c1')!.color, Ink.red);
      it.goBack();
      expect(it.get('1')!.place.left, 9);
      it.goBack();
      expect(ids(), ['c1', 'c2']);
      expect(it.get('c2')!.from, isA<Offset>());
      it
        ..goForward()
        ..goForward()
        ..goForward();
      expect(ids(), ['1', 'c1', 'c2']);
      expect(it.get('1')!.place.left, 59);
      expect(it.get('c1')!.place.top, 600);

      it.takeBack(Author.agent);
      expect(ids(), ['1']);
      it.goBack();
      expect(ids(), ['1', 'c1', 'c2']);
      expect(it.get('c2')!.to, 'c1');
    });

    test('and never a thing that it made anew', () async {
      final sent = asked('one');
      it.put(const Thing('1', ThingKind.box));
      send('one');
      final first = message('a', block([box('c1')]));
      show([sent, first]);
      it.put(it.moved(it.get('c1')!, const Offset(0, 200)));
      // Its time is another one.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      show([
        sent,
        first,
        message(
          'b',
          block([
            '{"do":"remove","id":"c1"}',
            '{"do":"add","kind":"circle","id":"c1","x":100,"y":400,"w":90,"h":90}',
          ]),
        ),
      ]);
      final anew = it.get('c1')!.toJson();
      it.goBack();
      expect(it.get('c1')!.toJson(), anew);
      expect(ids(), ['1', 'c1']);
    });

    test('and Clear can’t be taken back over what it drew since', () {
      it
        ..put(const Thing('1', ThingKind.box))
        ..clear();
      final sent = asked('one');
      send('one');
      show([
        sent,
        message('a', block([box('c1')])),
      ]);
      expect(it.canGoBack, isFalse);
      it
        ..takeBack(Author.agent)
        ..goBack();
      expect(ids(), ['c1']);
      expect(it.canGoBack, isFalse);
    });
  });

  test('the eraser touches the edge of a box or circle, or its words', () {
    const place = Rect.fromLTWH(100, 100, 400, 300);
    for (final kind in [ThingKind.box, ThingKind.circle]) {
      final it = ChatCanvas()..put(Thing('1', kind, place: place));
      String? at(double x, double y) => it.rubbed(Offset(x, y), 16)?.id;
      expect(at(300, 250), isNull);
      expect(at(130, 250), isNull);
      for (final x in [90.0, 100.0, 110.0]) {
        expect(at(x, 250), '1');
      }
      expect(at(80, 250), isNull);
      // Outside of the circle, but at the edge of the box.
      expect(at(100, 100), kind == ThingKind.box ? '1' : null);

      it.put(it.get('1')!.copyWith(words: 'Phone'));
      expect(at(300, 250), '1');
      expect(at(300, 340), isNull);
      // Selecting takes it anywhere.
      expect(it.at(const Offset(300, 340), 16)?.id, '1');
    }
    // What is in it goes alone.
    final it = ChatCanvas()
      ..put(const Thing('1', ThingKind.box, place: place))
      ..put(
        const Thing(
          '2',
          ThingKind.line,
          points: [Offset(200, 200), Offset(300, 200)],
        ),
      );
    expect(it.rubbed(const Offset(250, 200), 16)?.id, '2');
  });

  group('when a thing was drawn', () {
    var clock = DateTime.fromMillisecondsSinceEpoch(5000);
    ChatCanvas fresh([Object? saved]) => ChatCanvas(now: () => clock)
      ..load(saved)
      ..height = 1500;

    test('stays, whatever happens to it', () {
      final it = fresh()
        ..put(
          const Thing(
            '1',
            ThingKind.line,
            at: 1000,
            took: 700,
            points: [Offset(10, 10), Offset(90, 90)],
          ),
        );
      void same() => expect((it.get('1')!.at, it.get('1')!.took), (1000, 700));
      clock = clock.add(const Duration(minutes: 1));
      it.put(it.moved(it.get('1')!, const Offset(5, 5)));
      same();
      it.put(
        it.sized(it.get('1')!, const Offset(300, 300), right: true, low: true),
      );
      same();
      it.put(it.get('1')!.copyWith(ink: Ink.red, wide: LineWidth.thick));
      same();
      it.goBack();
      same();
      it
        ..goBack()
        ..goBack()
        ..goBack();
      expect(it.isEmpty, isTrue);
      it.goForward();
      same();
      final again = fresh(jsonDecode(jsonEncode(it.toSave())));
      expect((again.get('1')!.at, again.get('1')!.took), (1000, 700));
      expect(jsonEncode(it.list()), isNot(contains('"at"')));
      expect(jsonEncode(it.list()), isNot(contains('"took"')));
    });

    test('is this device’s time for the agent’s things', () {
      clock = DateTime.fromMillisecondsSinceEpoch(9000);
      final it = fresh()
        ..take(
          '{"do":"add","kind":"box","id":"c1","x":1,"y":1,"w":50,"h":50,'
          '"at":7,"took":8}',
        );
      expect((it.get('c1')!.at, it.get('c1')!.took), (9000, 0));
      clock = DateTime.fromMillisecondsSinceEpoch(12000);
      it.take('{"do":"change","id":"c1","ink":"red","at":7}');
      expect(it.get('c1')!.color, Ink.red);
      expect(it.get('c1')!.at, 9000);
    });
  });

  group('the voice AI', () {
    ChatCanvas fresh([Object? saved]) => ChatCanvas()..load(saved);
    Map<String, Object> box(String id, {double y = 100}) => {
      'do': 'add',
      'kind': 'box',
      'id': id,
      'x': 100,
      'y': y,
      'w': 100,
      'h': 60,
    };
    const arrow = {
      'do': 'add',
      'kind': 'arrow',
      'id': 'v9',
      'from': 'v1',
      'to': 'v2',
    };
    List<String> ids(ChatCanvas it) => [for (final one in it.things) one.id];

    test('draws in pieces, an arrow before its box', () {
      final it = fresh();
      expect(it.isVoiceDrawing, isFalse);
      it.drawForVoice([box('v1'), arrow]);
      expect(ids(it), ['v1']);
      expect(it.isVoiceDrawing, isTrue);
      it.drawForVoice([box('v2'), null, box('v1')]);
      expect(ids(it), ['v1', 'v2']);
      expect(it.endForVoice(), (drawn: 3, out: 2));
      expect(ids(it), ['v1', 'v2', 'v9']);
      expect(it.isVoiceDrawing, isFalse);
      // Only what is new since then.
      expect(it.endForVoice(), (drawn: 0, out: 0));
      it.drawForVoice([
        {...arrow, 'id': 'v10', 'to': 'nobody'},
      ]);
      expect(it.endForVoice(), (drawn: 0, out: 1));
    });

    test('keeps its things when the owner steps back', () {
      final it = fresh()
        ..put(
          const Thing('1', ThingKind.box, place: Rect.fromLTWH(9, 9, 90, 90)),
        );
      it
        ..drawForVoice([box('v1')])
        ..goBack();
      expect(ids(it), ['v1']);
      expect(it.canGoBack, isFalse);
      it.goForward();
      // Its things go together, and that is a step.
      it
        ..drawForVoice([box('v2')])
        ..takeBack(Author.voice);
      expect(ids(it), ['1']);
      it.goBack();
      expect(ids(it), containsAll(['1', 'v1', 'v2']));
    });

    test('and the agent: who drew last', () {
      final it = fresh();
      expect(it.artist, isNull);
      it.drawForVoice([box('v1')]);
      expect(it.artist, Author.voice);
      it.take(jsonEncode(box('c1')));
      final again = fresh(jsonDecode(jsonEncode(it.toSave())));
      expect(again.artist, Author.voice);
      it.takeBack(Author.voice);
      expect(it.artist, Author.agent);
    });

    test('may draw as far down as the paper it saw', () {
      final it = fresh()..height = 1800;
      it.seenByVoice();
      // The phone is on its side now.
      it
        ..height = 500
        ..drawForVoice([box('v1', y: 1700), box('v2', y: 1900)]);
      expect(ids(it), ['v1']);
    });
  });

  group('without its blocks', () {
    for (final (name, markdown, words) in const [
      ('an ordinary message', 'Look:\n```dart\nmain();\n```', null),
      ('the word itself', 'The canvas is ready.', null),
      ('other code with the word', '```json\n{"canvas": 1}\n```\n', null),
      ('a fence inside another one', '````md\n```canvas\n{}\n```\n````', null),
      (
        'text around it',
        'Here:\n\n```canvas\n{"do":"add"}\n```\n\nBetter?',
        'Here:\n\nBetter?',
      ),
      (
        'text and other code',
        'Here:\n```canvas\n{}\n```\nand\n```dart\na;\n```',
        'Here:\n\nand\n```dart\na;\n```',
      ),
      ('nothing else', '```canvas\n{"do":"add"}\n```', 'Drew on the canvas'),
      ('one that isn’t finished', 'Here:\n```canvas\n{"do":', 'Here:'),
      ('Windows’ lines', 'Here:\r\n```canvas\r\n{}\r\n```\r\n', 'Here:'),
    ]) {
      test(name, () => expect(withoutCanvas(markdown), words ?? markdown));
    }

    test('what a person typed stays', () {
      const typed = '```canvas\n{}\n```';
      ChatMessage by(MessageRole role) => ChatMessage(
        id: '1',
        role: role,
        markdown: typed,
        createdAt: DateTime(2026),
      );
      expect(by(MessageRole.user).words, typed);
      expect(by(MessageRole.assistant).words, 'Drew on the canvas');
    });
  });
}
