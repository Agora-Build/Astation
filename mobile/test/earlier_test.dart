import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/earlier.dart';
import 'package:astation_mobile/src/earlier_box.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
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

  test('a link is described by the words around it, as on the Mac', () {
    const table = {
      'The run: https://a.com/1': 'The run',
      '[Whiteboard design](https://a.com/1)': 'Whiteboard design',
      'See [PR 457](https://a.com/1), [PR 458](https://a.com/2).':
          'PR 457 | PR 458',
      '[`#457`](https://a.com/1)': '#457',
      '- **Whiteboard design** – https://a.com/1': 'Whiteboard design',
      '1. Restore test: <https://a.com/1>': 'Restore test',
      'Everything passed. The design page is at https://a.com/1.':
          'The design page',
      'The page is ready. https://a.com/1': 'The page is ready',
      'https://a.com/1 – the design page. It is new.': 'the design page',
      'https://a.com/1 (the design page)': 'the design page',
      'https://a.com/1 please': '-',
      '| Whiteboard | https://a.com/1 |': 'Whiteboard',
      '| https://a.com/1 | Whiteboard | new |': 'Whiteboard',
      'Design page:\n\nhttps://a.com/1': 'Design page',
      '## Design page\nhttps://a.com/1': 'Design page',
      'All tests pass.\nhttps://a.com/1': '-',
      'VPN: https://a.com/1, LAN: https://b.com/2': 'VPN | LAN',
      'https://a.com/1 https://b.com/2': '- | -',
      'Pages:\n- https://a.com/1\n- https://b.com/2': 'Pages | -',
      'see https://a.com/1': '-',
      'Look at this: https://a.com/1': '-',
      'https://a.com/1': '-',
      '\n \nhttps://a.com/1': '-',
      '```\nhttps://a.com/1\n```': '-',
      '設計頁面在這裡。白板設計：https://a.com/1': '白板設計',
      '[https://a.com/1](https://a.com/1)': '-',
      'https://a.com/1\nThe new page: https://a.com/1': 'The new page',
      'The page (new): https://a.com/1': 'The page (new)',
      'v0.20.0 notes: https://a.com/1': 'v0.20.0 notes',
    };
    for (final MapEntry(key: text, value: about) in table.entries) {
      expect(
        describedLinksIn(text).values.map((about) => about ?? '-').join(' | '),
        about,
        reason: text,
      );
    }
    expect(
      describedLinksIn('${'long ' * 100}https://a.com/1').values.single,
      hasLength(200),
    );
  });

  test('only a whole /history or /links is Astation’s own', () {
    expect(ChatCommand.of('/links '), ChatCommand.links);
    for (final text in ['//links', '/link', '/links x', 'my.cc/history/wii']) {
      expect(ChatCommand.of(text), null, reason: text);
      expect(
        ChatCommand.forAgent(text),
        text == '//links' ? '/links' : text,
        reason: text,
      );
    }
    expect(ChatCommand.of('/links\n'), ChatCommand.links);
    expect(ChatCommand.of(' /links'), isNull);
    expect(ChatCommand.of('\n/history'), isNull);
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
        ChatMessage(
          id: '9',
          role: MessageRole.user,
          markdown: '!ls',
          createdAt: _at(9),
          command: true,
          output: const ShellOutput('https://example.org'),
        ),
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

    test('a link keeps its description', () async {
      final earlier = store();
      String? about(Earlier earlier) => earlier.links(_chat).first.about;
      void send(int at, String text) =>
          earlier.sent(_chat, 'Portal', text, _at(at));
      send(2, 'https://a.com/1');
      expect(about(earlier), isNull);
      // An earlier message can say it too.
      send(1, 'The design page: https://a.com/1');
      expect(about(earlier), 'The design page');
      send(3, 'see https://a.com/1');
      expect(about(earlier), 'The design page');
      send(4, 'New design: https://a.com/1');
      expect(about(earlier), 'New design');
      send(5, 'https://a.com/2');
      await earlier.read();
      final again = store();
      await again.read(_chat);
      expect(again.links(_chat).map((link) => link.about), [
        null,
        'New design',
      ]);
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

  group('what is typed', () {
    late Directory folder;
    setUp(
      () async => folder = await Directory.systemTemp.createTemp('earlier'),
    );
    tearDown(() => folder.delete(recursive: true));

    Earlier store() => Earlier(() async => folder.path)..open('account');

    const codex = PreviewGateway.codex, claude = PreviewGateway.claude;

    /// The app as it starts on this folder; [before] sets what it starts with.
    Future<(_Station, WorkspaceController)> launch([
      void Function(_Station)? before,
    ]) async {
      final gateway = _Station()..folder = Future.value(folder.path);
      before?.call(gateway);
      final controller = WorkspaceController(gateway);
      addTearDown(() async {
        controller.dispose();
        await gateway.dispose();
        await controller.earlier.read();
      });
      await controller.start();
      await controller.earlier.read();
      return (gateway, controller);
    }

    /// What another launch would find.
    Future<String> kept(WorkspaceController controller) async {
      controller.earlier.saveTyped();
      await controller.earlier.read();
      final (_, again) = await launch();
      return again.draft(codex);
    }

    test('is back after a restart, what was typed since wins', () async {
      final earlier = store()
        ..type(_chat, 'half a thou')
        ..type(_target('two'), 'more')
        ..type(_target('three'), 'less')
        ..saveTyped();
      await earlier.read();

      final again = store()
        ..type(_target('two'), 'newer')
        ..type(_target('three'), '');
      expect(again.typed(_chat), '');
      await again.read();
      expect(again.typed(_chat), 'half a thou');
      expect(again.typed(_target('two')), 'newer');
      expect(again.typed(_target('three')), '');
      again.dispose();
      await again.read();

      final last = store();
      await last.read();
      expect(last.typed(_chat), 'half a thou');
      expect(last.typed(_target('two')), 'newer');
      expect(last.typed(_target('three')), '');
      final file = await folder
          .list(recursive: true)
          .where((entry) => entry is File)
          .single;
      final rows = jsonDecode(await (file as File).readAsString()) as Map;
      expect(rows.values, unorderedEquals(['half a thou', 'newer']));
    });

    test('a file that can’t be read counts as empty', () async {
      final earlier = store()
        ..type(_chat, 'one')
        ..saveTyped();
      await earlier.read();
      final file = await folder
          .list(recursive: true)
          .where((entry) => entry is File)
          .single;
      await (file as File).writeAsString('{"');
      final again = store();
      await again.read();
      expect(again.typed(_chat), '');
      again
        ..type(_chat, 'two')
        ..saveTyped();
      await again.read();
      final last = store();
      await last.read();
      expect(last.typed(_chat), 'two');
    });

    testWidgets('is written half a second after the last change', (
      tester,
    ) async {
      final earlier = store();
      await _io(tester);
      bool written() =>
          folder.listSync(recursive: true).any((entry) => entry is File);
      earlier.type(_chat, 'a');
      await tester.pump(const Duration(milliseconds: 400));
      earlier.type(_chat, 'ab');
      await tester.pump(const Duration(milliseconds: 499));
      await _io(tester);
      expect(written(), isFalse);
      await tester.pump(const Duration(milliseconds: 1));
      await _io(tester, written);
      expect(written(), isTrue);
      await _io(tester);
    });

    test('goes with the account', () async {
      final earlier = store()
        ..type(_chat, 'mine')
        ..saveTyped();
      await earlier.read();
      earlier
        ..type(_chat, 'mine too')
        ..open('somebody else')
        ..saveTyped();
      expect(earlier.typed(_chat), '');
      await earlier.read();
      expect(await folder.list(recursive: true).length, 1);
      earlier.open('account');
      await earlier.read();
      expect(earlier.typed(_chat), '');

      earlier
        ..type(_chat, 'mine')
        ..saveTyped();
      await earlier.read();
      earlier.type(_chat, 'mine too');
      final cleared = earlier.clear();
      earlier.saveTyped();
      expect(earlier.typed(_chat), '');
      await cleared;
      await earlier.read();
      expect(await folder.list().isEmpty, isTrue);
    });

    test('another account while the file is read sees none of it', () async {
      for (var turns = 0; turns < 40; turns++) {
        final earlier = store()
          ..type(_chat, 'mine')
          ..saveTyped();
        await earlier.read();
        final other = store();
        for (var i = 0; i < turns; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        other.open('somebody else');
        await other.read();
        expect(other.typed(_chat), '', reason: '$turns');
      }
    });

    test('is written at once when the app leaves the front', () async {
      final (_, controller) = await launch();
      controller.saveDraft(codex, 'half a thou');
      await controller.setForeground(false);
      await controller.earlier.read();
      final (_, again) = await launch();
      expect(again.draft(codex), 'half a thou');
      expect(again.draft(claude), '');
    });

    test('goes once it is sent, or emptied', () async {
      final (gateway, controller) = await launch();
      await controller.selectConversation(codex);
      final sends = <Future<void> Function()>[
        () => controller.send(codex),
        () => controller.sendTask(codex),
        () async {
          gateway.picks = [
            (
              file: const ChatFile(
                id: 'a',
                name: 'a.txt',
                size: 1,
                mediaType: 'text/plain',
              ),
              refusal: null,
            ),
          ];
          await controller.addFiles(codex, FileSource.files);
          await controller.send(codex);
        },
      ];
      gateway
        ..canSendTask = true
        ..emit();
      await Future<void>.delayed(Duration.zero);
      for (final (index, send) in sends.indexed) {
        controller.saveDraft(codex, 'message $index');
        expect(await kept(controller), 'message $index');
        await send();
        expect(controller.draft(codex), '', reason: '$index');
        // At once: closed now, it must not come back as unsent. The last one's
        // file is still on its way.
        await controller.earlier.read();
        final (_, again) = await launch();
        final unsent = index == 2 ? 'message 2' : '';
        expect(again.draft(codex), unsent, reason: '$index');
      }
      gateway
        ..sending = const []
        ..emit();
      await Future<void>.delayed(Duration.zero);
      controller.saveDraft(codex, 'half a thou');
      expect(await kept(controller), 'half a thou');
      controller.saveDraft(codex, '');
      expect(await kept(controller), '');
    });

    test('comes back with the messages no host has yet', () async {
      final (gateway, controller) = await launch();
      await controller.selectConversation(codex);
      Future<void> show(Map<String, SendingState> messages) async {
        gateway
          ..sending = [
            for (final MapEntry(:key, :value) in messages.entries)
              SendingMessage(
                requestId: key,
                text: key,
                files: const [],
                state: value,
              ),
          ]
          ..emit();
        await Future<void>.delayed(Duration.zero);
      }

      controller.saveDraft(codex, 'typed since');
      await show({
        'refused': SendingState.failed,
        'there': SendingState.sent,
        'read next': SendingState.queued,
        'on the host': SendingState.kept,
        '/links': SendingState.waiting,
      });
      expect(controller.draft(codex), 'typed since');
      expect(await kept(controller), 'refused\n//links\ntyped since');
      await show(const {});
      expect(await kept(controller), 'typed since');
    });

    test('stays until a connected host no longer lists the session', () async {
      final (_, first) = await launch();
      first.saveDraft(codex, 'half a thou');
      expect(await kept(first), 'half a thou');

      const saved = [RecentChat(codex, 'Astation mobile', 'Codex', 0)];
      // The chat was in the list of agents, among the opened, or on screen.
      for (final known in ['listed', 'opened', 'on screen']) {
        first.saveDraft(codex, '');
        first.saveDraft(codex, known);
        expect(await kept(first), known);
        final (gateway, controller) = await launch((gateway) {
          gateway
            ..signedIn = false
            ..savedChats = known == 'opened' ? saved : const [];
        });
        Future<void> show(void Function() change) async {
          change();
          gateway.emit();
          await Future<void>.delayed(Duration.zero);
          controller.earlier.saveTyped();
          await controller.earlier.read();
        }

        // As it starts: not signed in, not enrolled, no host connected.
        await show(() {});
        await show(() {
          gateway
            ..signedIn = true
            ..access = DeviceAccess.notEnrolled
            ..drop();
        });
        await show(() => gateway.access = DeviceAccess.control);
        expect(controller.draft(codex), known);
        if (known != 'opened') {
          await show(gateway.back);
          if (known == 'on screen') {
            await controller.selectConversation(codex);
            await show(gateway.drop);
            expect(controller.selected, codex);
          }
          expect(controller.draft(codex), known);
        }
        if (known == 'listed') {
          // A list that can’t be opened tells nothing.
          await show(() {
            gateway
              ..access = DeviceAccess.unavailable
              ..codexEnded = true;
          });
          expect(controller.draft(codex), known);
          await show(() {
            gateway
              ..access = DeviceAccess.control
              ..codexEnded = false;
          });
        }
        await show(() {
          gateway
            ..codexEnded = true
            ..back();
        });
        expect(controller.draft(codex), '', reason: known);
        final (_, again) = await launch();
        expect(again.draft(codex), '', reason: known);
      }
    });

    test('stays when the session’s agent was started again', () async {
      final (gateway, controller) = await launch();
      controller.saveDraft(codex, 'half a thou');
      final before = AgentTarget(
        account: codex.account,
        host: codex.host,
        trustGeneration: codex.trustGeneration,
        session: codex.session,
        processGeneration: 'before',
      );
      gateway
        ..savedChats = [RecentChat(before, 'Astation mobile', 'Codex', 0)]
        ..emit()
        ..savedChats = const []
        ..emit();
      await Future<void>.delayed(Duration.zero);
      expect(controller.snapshot!.savedChats, isEmpty);
      expect(controller.draft(codex), 'half a thou');
    });

    test('of a walk the owner’s own text is kept', () async {
      final (_, controller) = await launch();
      controller.saveDraft(codex, 'message');
      await controller.send(codex);
      controller
        ..saveDraft(codex, 'half a thou')
        ..walkBy(codex, older: true);
      expect(controller.draft(codex), 'message');
      expect(await kept(controller), 'half a thou');
      // As the box tells it.
      controller.saveDraft(codex, 'message');
      expect(await kept(controller), 'half a thou');
      controller.saveDraft(codex, 'message, again');
      expect(await kept(controller), 'message, again');
    });

    testWidgets('stands in the box again, the cursor at its end', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final composer = find.byKey(const ValueKey('message-composer'));
      TextEditingValue box() =>
          tester.widget<TextField>(composer).controller!.value;
      // Read before the chat opens, after it, and after something was typed.
      for (final (index, typed) in [null, null, 'newer'].indexed) {
        final gateway = _Station();
        await tester.runAsync(() async {
          final earlier = Earlier(() async => folder.path)
            ..open(codex.account)
            ..type(codex, 'half a thou')
            ..saveTyped();
          await earlier.read();
        });
        final read = Completer<String>();
        gateway.folder = read.future;
        await tester.pumpWidget(
          AstationApp(key: ValueKey(index), gateway: gateway),
        );
        if (index == 0) read.complete(folder.path);
        await _io(tester);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Astation mobile').last);
        await tester.tap(find.text('Astation mobile').last);
        await tester.pumpAndSettle();
        if (index > 0) {
          expect(box().text, '');
          if (typed != null) await tester.enterText(composer, typed);
          read.complete(folder.path);
        }
        final text = typed ?? 'half a thou';
        await _io(tester, typed == null ? () => box().text == text : null);
        expect(box().text, text);
        expect(box().selection, TextSelection.collapsed(offset: text.length));
        await tester.pumpWidget(const SizedBox.shrink());
        await gateway.dispose();
        await _io(tester);
      }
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

      for (var i = 0; i < 10; i++) {
        await swipe(tester, -60);
      }
      expect(written(tester), 'message 3');
      expect(find.text('Your messages'), findsNothing);
      final zone = DateTime.now().timeZoneName;
      expect(
        find.textContaining(RegExp('Your message 10 of 10 · .* $zone\$')),
        findsOneWidget,
      );

      // Past the last one the list has the others.
      await swipe(tester, -60);
      expect(find.text('Your messages'), findsOneWidget);
      expect(written(tester), 'message 3');
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(written(tester), 'message 3');
      await swipe(tester, -60);
      final search = find.byKey(const ValueKey('search-messages'));
      await tester.enterText(search, 'MESSAGE 1');
      await tester.pumpAndSettle();
      final sheet = find.byType(BottomSheet);
      Finder listed(String text) =>
          find.descendant(of: sheet, matching: find.text(text));
      expect(listed('message 12'), findsOneWidget);
      expect(listed('message 1'), findsOneWidget);
      expect(listed('message 2'), findsNothing);
      await tester.enterText(search, 'nowhere');
      await tester.pumpAndSettle();
      expect(find.text('No messages found.'), findsOneWidget);
      await tester.tap(find.byTooltip('Clear'));
      await tester.pumpAndSettle();
      expect(listed('message 12'), findsOneWidget);
      await tester.enterText(search, 'message 2');
      await tester.pumpAndSettle();
      await tester.tap(listed('message 2').last);
      await tester.pumpAndSettle();
      expect(written(tester), 'message 2');
      expect(find.textContaining('Your message'), findsNothing);

      await tester.enterText(composer, 'half a thou');
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        await swipe(tester, -60);
      }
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

    testWidgets('the search fits above the keyboard, also turned', (
      tester,
    ) async {
      final gateway = await open(tester);
      await sendText(tester, '//links');
      await tester.enterText(composer, '/history');
      await tester.pump();
      await tester.tap(send);
      await tester.pumpAndSettle();
      for (final (size, keyboard) in const [
        (Size(390, 844), 336.0),
        (Size(844, 390), 220.0),
      ]) {
        tester.view.physicalSize = size;
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await tester.pumpAndSettle();
        final search = find.byKey(const ValueKey('search-messages'));
        await tester.enterText(search, 'links ${size.width}');
        await tester.pumpAndSettle();
        expect(
          tester.getRect(search).bottom,
          lessThanOrEqualTo(size.height - keyboard),
        );
      }
      await close(tester, gateway);
    });

    test('a message found far down starts near the words', () {
      expect(foundIn('Merge it', ' '), 'Merge it');
      expect(foundIn('Then merge it', 'MERGE '), 'Then merge it');
      expect(foundIn('Install it', 'merge'), isNull);
      expect(foundIn('打开画布', '画布'), '打开画布');
      expect(foundIn('What (now)?', '(now)?'), 'What (now)?');
      final long = '${'a' * 200}👩‍👩‍👧${'b' * 39}Canvas, please';
      expect(foundIn(long, 'canvas'), '…👩‍👩‍👧${'b' * 39}Canvas, please');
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
      await sendText(tester, 'The design page: https://a.com/y');
      await tester.enterText(composer, '/links');
      await tester.pump();
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(find.text('a.com/y'), findsOneWidget);
      await tester.tap(find.text('The design page'));
      await tester.pumpAndSettle();
      expect(gateway.opened, [
        for (final page in ['x', 'y']) Uri.parse('https://a.com/$page'),
      ]);
      expect(gateway.prompts, hasLength(2));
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

/// Lets the files be read and written, [until] it shows.
Future<void> _io(WidgetTester tester, [bool Function()? until]) async {
  for (var i = 0; i < 400; i++) {
    if (until?.call() ?? i == 60) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
}

class _Station extends PreviewGateway {
  _Station() : super(signedIn: true);
  Future<String?> folder = Future.value();
  final prompts = <String>[];
  final opened = <Uri>[];

  @override
  Future<void> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    List<String> files = const [],
  }) async {
    prompts.add(text);
    return super.sendPrompt(context, target, text, files: files);
  }

  @override
  Future<void> openExternal(Uri uri) async => opened.add(uri);

  @override
  Future<String?> earlierFolder() => folder;
}
