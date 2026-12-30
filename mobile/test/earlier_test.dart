import 'dart:io';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/earlier.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

AgentTarget _target(String session) => AgentTarget(
  account: 'account',
  host: 'genie',
  trustGeneration: 1,
  session: session,
  processGeneration: 'p',
);

final _chat = _target('one');

DateTime _at(int minute) => DateTime.utc(2026, 12, 29, 8, minute);

ChatMessage _message(
  int minute,
  String text, {
  MessageRole role = MessageRole.user,
  String? id,
}) => ChatMessage(
  id: id ?? 'm$minute',
  role: role,
  markdown: text,
  createdAt: _at(minute),
);

String _framed(String kind, String sender, String words) =>
    '[atem 7QK2-M9XD-4TPA] Atem $kind 3f2a6c1e-8b7d-4c2a-9e1f-0a1b2c3d4e5f '
    '/ workflow w from $sender\n'
    '[atem 7QK2-M9XD-4TPA] begin prompt (9 bytes)\n$words\n'
    '[atem 7QK2-M9XD-4TPA] end prompt';

AgentSummary _agent({bool working = false}) => AgentSummary(
  target: _chat,
  name: 'Portal',
  provider: 'claude',
  activity: working ? AgentActivity.working : AgentActivity.ready,
  lifecycle: AgentLifecycle.running,
  updatedAt: _at(0),
);

void main() {
  test('links are found in every kind of text', () {
    const table = {
      'see https://a.com/b.': 'https://a.com/b',
      '[docs](https://a.com/b) and more': 'https://a.com/b',
      '[https://a.com](https://a.com)': 'https://a.com',
      'https://en.wikipedia.org/wiki/Foo_(bar)':
          'https://en.wikipedia.org/wiki/Foo_(bar)',
      '(https://a.com/x).': 'https://a.com/x',
      '**https://a.com/x**': 'https://a.com/x',
      '打开https://a.com/x，然后': 'https://a.com/x',
      '<https://a.com/x?y=1&z=2#t>': 'https://a.com/x?y=1&z=2#t',
      'http://localhost:57397/sign-in.html':
          'http://localhost:57397/sign-in.html',
      'https://user:pass@a.com/x': '',
      'https://': '',
      'https://...': '',
      'https://<host>/x': '',
    };
    for (final MapEntry(key: text, value: link) in table.entries) {
      expect(linksIn(text).join(' '), link, reason: text);
    }
  });

  test('only a whole /history or /links is Astation’s own', () {
    expect(ChatCommand.of(' /links '), ChatCommand.links);
    for (final text in ['//links', '/link', '/links x', 'my.cc/history/wii']) {
      expect(ChatCommand.of(text), null, reason: text);
      expect(
        ChatCommand.forAgent(text),
        text == '//links' ? '/links' : text,
        reason: text,
      );
    }
    expect(ChatCommand.forAgent('//model opus'), '/model opus');
    expect(ChatCommand.forAgent('/model opus'), '/model opus');
    expect(ChatCommand.forAgent('//cdn.a.com/x.js'), '//cdn.a.com/x.js');
    expect(ChatCommand.forAgent('// a note'), '// a note');
    expect(ChatCommand.asTyped('/links'), '//links');
    expect(ChatCommand.starting('/'), ChatCommand.values);
    expect(ChatCommand.starting('/hi'), [ChatCommand.history]);
    expect(ChatCommand.starting('/model'), isEmpty);
    expect(ChatCommand.starting('//'), isEmpty);
    expect(ChatCommand.starting(''), isEmpty);
  });

  group('the store', () {
    late Directory folder;
    setUp(
      () async => folder = await Directory.systemTemp.createTemp('earlier'),
    );
    tearDown(() => folder.delete(recursive: true));

    Earlier store([String owner = 'account']) =>
        Earlier(() async => folder.path)..open(owner);

    List<String> texts(Earlier earlier, [AgentTarget? chat]) => [
      for (final message in earlier.messages(chat)) message.text,
    ];

    void see(Earlier earlier, List<ChatMessage> messages, {bool? working}) =>
        earlier.see(
          Conversation(target: _chat, messages: messages),
          _agent(working: working ?? false),
        );

    test('keeps the owner’s words once each, newest first', () {
      final earlier = store();
      see(earlier, [
        _message(1, 'continue'),
        _message(2, 'fix it'),
        _message(3, 'Done.', role: MessageRole.assistant),
        _message(4, _framed('task', 'member:phone', 'check the build')),
        _message(5, _framed('task', 'host:truck', 'theirs')),
        _message(6, _framed('task', 'service:chisel', 'a mark')),
        _message(7, _framed('message', 'member:phone', 'a note')),
        _message(8, 'continue'),
      ]);
      expect(texts(earlier, _chat), ['continue', 'check the build', 'fix it']);
      expect(texts(earlier, _target('two')), isEmpty);

      earlier.sent(_target('two'), 'Atem', '/model opus', _at(9));
      expect(earlier.messages().map((row) => (row.text, row.chat)).first, (
        '/model opus',
        'Atem',
      ));
      expect(texts(earlier, _chat), hasLength(3));
    });

    test('a task’s result from Atem isn’t the owner’s message', () {
      final earlier = store();
      see(earlier, [
        _message(
          1,
          '[atem 7QK2-M9XD-4TPA] Result of task 3f2a6c1e: completed\n'
          'See https://a.com/log',
        ),
        _message(2, '[atem] is a command, isn’t it?'),
      ]);
      expect(texts(earlier, _chat), ['[atem] is a command, isn’t it?']);
      expect(earlier.links(_chat).single.by, WrittenBy.other);
    });

    test('keeps links with who gave them, and none half written', () {
      final earlier = store();
      ChatMessage answer(String text) =>
          _message(3, text, role: MessageRole.assistant);
      final before = [
        _message(1, 'look at https://a.com/1'),
        _message(2, _framed('message', 'host:truck', 'https://a.com/2')),
      ];
      see(earlier, [...before, answer('See https://a.com/ab')], working: true);
      expect(earlier.links(_chat).map((link) => (link.text, link.by)), [
        ('https://a.com/2', WrittenBy.other),
        ('https://a.com/1', WrittenBy.you),
      ]);
      // The turn ends with the same words.
      see(earlier, [...before, answer('See https://a.com/ab')]);
      expect(earlier.links(_chat).first.text, 'https://a.com/ab');
      expect(earlier.links(_chat).first.by, WrittenBy.agent);
    });

    test('is still there after a restart, up to 500 a chat', () async {
      final earlier = store();
      see(earlier, [
        for (var i = 0; i < 505; i++)
          _message(i, 'message $i https://a.com/$i'),
      ]);
      await earlier.read();
      final again = store();
      expect(texts(again, _chat), isEmpty);
      // What came in meanwhile isn't lost.
      see(again, [_message(600, 'new')]);
      await again.read(_chat);
      expect(texts(again, _chat), hasLength(501));
      expect(texts(again, _chat).take(2), [
        'new',
        'message 504 https://a.com/504',
      ]);
      expect(again.links(_chat), hasLength(500));
      expect(again.links(_chat).last.text, 'https://a.com/5');

      final all = store();
      await all.read();
      expect(all.messages().first.chat, 'Portal');
      expect(all.messages(), hasLength(500));
    });

    test('of too many the least recently used goes', () async {
      final earlier = store();
      see(earlier, [
        for (var i = 0; i < 500; i++)
          _message(i, 'message $i https://a.com/$i'),
      ]);
      earlier
        ..use(earlier.links(_chat).last, _at(2000))
        ..use(earlier.messages(_chat).last, _at(2000));
      see(earlier, [_message(1000, 'new https://a.com/new')]);
      await earlier.read();
      final again = store();
      await again.read(_chat);
      for (final kept in [again.links(_chat), again.messages(_chat)]) {
        expect(kept, hasLength(500));
        // Used, but still in its place.
        expect(kept.last.text, endsWith('https://a.com/0'));
        expect(kept.last.at.isAtSameMomentAs(_at(0)), isTrue);
        expect(kept[498].text, endsWith('https://a.com/2'));
        expect(kept.first.text, endsWith('https://a.com/new'));
      }
    });

    test('a file that can’t be read counts as empty', () async {
      final earlier = store();
      see(earlier, [_message(1, 'one')]);
      await earlier.read();
      final file = await folder
          .list(recursive: true)
          .where((entry) => entry is File)
          .single;
      await (file as File).writeAsString('{"messages":');
      final again = store();
      see(again, [_message(2, 'two')]);
      await again.read(_chat);
      expect(texts(again, _chat), ['two']);
    });

    test('goes with the account', () async {
      final earlier = store();
      see(earlier, [_message(1, 'mine')]);
      await earlier.read();
      earlier.open('somebody else');
      expect(texts(earlier), isEmpty);
      await earlier.read();
      earlier.open('account');
      await earlier.read(_chat);
      expect(texts(earlier), isEmpty);

      see(earlier, [_message(1, 'mine')]);
      await earlier.read();
      expect(await folder.list(recursive: true).length, 2);
      await earlier.clear();
      expect(texts(earlier), isEmpty);
      expect(await folder.list().isEmpty, isTrue);
    });
  });

  group('the box', () {
    final composer = find.byKey(const ValueKey('message-composer'));
    final send = find.byKey(const ValueKey('send-message'));
    String written(WidgetTester tester) =>
        tester.widget<TextField>(composer).controller!.text;

    Future<_Station> open(WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final gateway = _Station();
      await tester.pumpWidget(AstationApp(gateway: gateway));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Astation mobile').last);
      await tester.tap(find.text('Astation mobile').last);
      await tester.pumpAndSettle();
      return gateway;
    }

    Future<void> close(WidgetTester tester, _Station gateway) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await gateway.dispose();
    }

    Future<void> sendText(WidgetTester tester, String text) async {
      await tester.enterText(composer, text);
      await tester.pump();
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(written(tester), '', reason: text);
    }

    Future<void> swipe(WidgetTester tester, double by) async {
      await tester.timedDrag(
        composer,
        Offset(0, by),
        const Duration(milliseconds: 120),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('a swipe goes through the last messages and back', (
      tester,
    ) async {
      final gateway = await open(tester);
      for (var i = 1; i <= 12; i++) {
        await sendText(tester, 'message $i');
      }
      await tester.enterText(composer, 'half a thou');
      await tester.pump();
      await swipe(tester, -60);
      expect(written(tester), 'message 12');
      expect(find.textContaining('Your message 1 of 10 · '), findsOneWidget);
      await swipe(tester, -60);
      expect(written(tester), 'message 11');
      await swipe(tester, 60);
      await swipe(tester, 60);
      expect(written(tester), 'half a thou');
      expect(find.textContaining('Your message'), findsNothing);
      await swipe(tester, 60);
      expect(written(tester), 'half a thou');

      for (var i = 0; i < 12; i++) {
        await swipe(tester, -60);
      }
      expect(written(tester), 'message 3');
      await tester.tap(find.byTooltip('Back to what you were writing'));
      await tester.pumpAndSettle();
      expect(written(tester), 'half a thou');

      // Changed, it is the owner's text like any other.
      await swipe(tester, -60);
      await tester.enterText(composer, 'message 12, again');
      await tester.pumpAndSettle();
      expect(find.textContaining('Your message'), findsNothing);
      await swipe(tester, -60);
      expect(written(tester), 'message 12');
      await swipe(tester, 60);
      expect(written(tester), 'message 12, again');
      expect(gateway.prompts, hasLength(12));
      await close(tester, gateway);
    });

    testWidgets('a long text scrolls first', (tester) async {
      final gateway = await open(tester);
      final long = [for (var i = 0; i < 20; i++) 'line $i'].join('\n');
      await sendText(tester, 'short');
      await sendText(tester, long);
      await swipe(tester, -60);
      expect(written(tester), long);
      final text = tester.widget<TextField>(composer).scrollController!;
      expect(text.offset, 0);
      await swipe(tester, -60);
      expect(written(tester), long);
      expect(text.offset, greaterThan(0));
      text.jumpTo(text.position.maxScrollExtent);
      await tester.pump();
      await swipe(tester, -60);
      expect(written(tester), 'short');
      await close(tester, gateway);
    });

    testWidgets('a hold or a sideways move is no swipe', (tester) async {
      final gateway = await open(tester);
      await sendText(tester, 'message');
      await tester.timedDrag(
        composer,
        const Offset(0, -60),
        const Duration(milliseconds: 900),
      );
      await tester.timedDrag(
        composer,
        const Offset(-60, -40),
        const Duration(milliseconds: 120),
      );
      await tester.pumpAndSettle();
      expect(written(tester), '');
      await close(tester, gateway);
    });

    testWidgets('/history puts a message in the box', (tester) async {
      final gateway = await open(tester);
      await sendText(tester, '//links');
      await swipe(tester, -60);
      expect(written(tester), '//links');
      await sendText(tester, 'look at https://a.com/x');
      expect(gateway.prompts, ['/links', 'look at https://a.com/x']);

      await tester.enterText(composer, '/');
      await tester.pumpAndSettle();
      expect(find.text('Links in this chat'), findsOneWidget);
      await tester.tap(find.text('/history'));
      await tester.pumpAndSettle();
      expect(find.text('Your messages'), findsOneWidget);
      await tester.tap(find.text('All chats'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Astation mobile · '), findsWidgets);
      // The chat behind shows it too.
      await tester.tap(find.text('/links').last);
      await tester.pumpAndSettle();
      // As it was typed, so that Send doesn't open the links.
      expect(written(tester), '//links');
      expect(gateway.prompts, hasLength(2));
      await close(tester, gateway);
    });

    testWidgets('/links opens a link or puts it in the box', (tester) async {
      final gateway = await open(tester);
      await sendText(tester, 'look at https://a.com/x');
      for (final open in [true, false]) {
        await tester.enterText(composer, '/links');
        await tester.pump();
        await tester.tap(send);
        await tester.pumpAndSettle();
        expect(find.text('Links in this chat'), findsOneWidget);
        await tester.tap(
          open ? find.text('a.com/x') : find.byTooltip('Put in Message').first,
        );
        await tester.pumpAndSettle();
        expect(written(tester), open ? '' : 'https://a.com/x');
      }
      expect(gateway.opened, [Uri.parse('https://a.com/x')]);
      expect(gateway.prompts, hasLength(1));
      await close(tester, gateway);
    });

    testWidgets('signing out empties it', (tester) async {
      final gateway = await open(tester);
      await sendText(tester, 'message');
      final controller = tester
          .widget<ConversationPane>(find.byType(ConversationPane))
          .controller;
      expect(controller.earlier.messages(), isNotEmpty);
      await controller.signOut();
      await tester.pumpAndSettle();
      expect(controller.earlier.messages(), isEmpty);
      await close(tester, gateway);
    });
  });
}

class _Station extends PreviewGateway {
  _Station() : super(signedIn: true);
  final prompts = <String>[];
  final opened = <Uri>[];

  @override
  Future<CommandResult> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    ControllerReference? takeover,
    List<String> files = const [],
  }) async {
    prompts.add(text);
    return super.sendPrompt(
      context,
      target,
      text,
      takeover: takeover,
      files: files,
    );
  }

  @override
  Future<void> openExternal(Uri uri) async => opened.add(uri);
}
