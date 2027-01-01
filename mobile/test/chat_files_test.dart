import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/chat_files.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/picture_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

ChatFile _file(
  String id, {
  String? name,
  int size = 84000,
  String type = 'text/plain',
  String? digest,
  String? picture,
  bool removed = false,
}) => ChatFile(
  id: id,
  name: name ?? '$id.log',
  size: size,
  mediaType: type,
  digest: digest,
  picture: picture,
  removed: removed,
);

PickedFile _picked(ChatFile file) => (file: file, refusal: null);

SendingMessage _message(
  SendingState state, {
  int sent = 0,
  String? detail,
  bool canCancel = true,
  List<ChatFile>? files,
}) => SendingMessage(
  requestId: 'request',
  text: 'See the log.',
  files: files ?? [_file('a'), _file('b')],
  state: state,
  sent: sent,
  total: 168000,
  detail: detail,
  canCancel: canCancel,
);

void main() {
  const codex = PreviewGateway.codex;
  final composer = find.byKey(const ValueKey('message-composer'));
  final send = find.byKey(const ValueKey('send-message'));
  final clip = find.byTooltip('Add photos or files');
  const tooMany = 'A message can have up to 10 files.';

  String written(WidgetTester tester) =>
      tester.widget<TextField>(composer).controller!.text;
  bool canSend(WidgetTester tester) =>
      send.evaluate().isNotEmpty &&
      tester.widget<IconButton>(send).onPressed != null;

  Future<PreviewGateway> open(
    WidgetTester tester, {
    PreviewGateway? preview,
  }) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = preview ?? PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> close(WidgetTester tester, PreviewGateway gateway) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  Future<void> add(
    WidgetTester tester,
    PreviewGateway gateway,
    List<PickedFile> picks, {
    String from = 'Files',
  }) async {
    gateway.picks = picks;
    await tester.tap(clip);
    await tester.pumpAndSettle();
    await tester.tap(find.text(from));
    await tester.pumpAndSettle();
  }

  Future<void> show(
    WidgetTester tester,
    PreviewGateway gateway,
    List<SendingMessage> sending,
  ) async {
    gateway.sending = sending;
    gateway.emit();
    await tester.pumpAndSettle();
  }

  testWidgets('the paperclip offers photos, the camera and files', (
    tester,
  ) async {
    final gateway = await open(tester);
    for (final from in ['Photos', 'Camera', 'Files']) {
      await add(tester, gateway, const [], from: from);
    }
    expect(gateway.pickedFrom, [
      FileSource.photos,
      FileSource.camera,
      FileSource.files,
    ]);
    // Nothing was picked, so nothing changes.
    expect(canSend(tester), isFalse);
    expect(tester.getSize(find.byType(FilesToSend)).height, 0);

    await tester.tap(clip);
    await tester.pumpAndSettle();
    expect(
      tester.getBottomLeft(find.text('Files')).dy,
      lessThan(tester.getTopLeft(composer).dy),
    );
    await tester.tapAt(const Offset(380, 100));
    await tester.pumpAndSettle();
    expect(find.text('Photos'), findsNothing);
    expect(gateway.pickedFrom, hasLength(3));
    await close(tester, gateway);
  });

  testWidgets('files stand above the box and go alone', (tester) async {
    final gateway = await open(tester);
    await add(tester, gateway, [
      _picked(
        _file('a', name: 'sign-in.png', type: 'image/png', size: 1200000),
      ),
      _picked(_file('b')),
    ]);
    expect(find.text('sign-in.png'), findsOneWidget);
    expect(find.text('1.2 MB'), findsOneWidget);
    expect(find.text('84 KB'), findsOneWidget);
    expect(canSend(tester), isTrue);

    await tester.tap(find.bySemanticsLabel('Remove sign-in.png'));
    await tester.pumpAndSettle();
    expect(find.text('sign-in.png'), findsNothing);
    expect(gateway.droppedFiles, ['a']);

    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(FilesToSend)).height, 0);
    expect(canSend(tester), isFalse);
    expect(find.text('Sending to Genie · 0%'), findsOneWidget);
    expect(gateway.sending.single.text, '');
    expect(gateway.droppedFiles, ['a']);
    await close(tester, gateway);
  });

  testWidgets('files and words stay with their chat', (tester) async {
    final gateway = await open(tester);
    await add(tester, gateway, [_picked(_file('a'))]);
    await tester.enterText(composer, 'See the log.');
    await tester.tap(find.byTooltip('Back to chats'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Relay reliability').last);
    await tester.pumpAndSettle();
    expect(find.text('a.log'), findsNothing);
    await tester.tap(find.byTooltip('Back to chats'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    expect(find.text('a.log'), findsOneWidget);
    expect(written(tester), 'See the log.');

    // Another account's chats have none of it.
    await gateway.signOut();
    await tester.pumpAndSettle();
    expect(gateway.droppedFiles, ['a']);
    await close(tester, gateway);
  });

  testWidgets('what can’t be sent says why', (tester) async {
    final gateway = await open(tester);
    const tooBig = 'talk.mov is too big. A file can have up to 50 MB.';
    await add(tester, gateway, [
      _picked(_file('a')),
      (file: null, refusal: tooBig),
    ]);
    expect(find.text('a.log'), findsOneWidget);
    expect(find.text(tooBig), findsOneWidget);

    await add(tester, gateway, [
      for (var i = 1; i <= 11; i++) _picked(_file('n$i')),
    ]);
    expect(find.text(tooBig), findsNothing);
    expect(find.text(tooMany), findsOneWidget);
    expect(find.text('n9.log'), findsOneWidget);
    expect(find.text('n10.log'), findsNothing);
    expect(gateway.droppedFiles, ['n10', 'n11']);

    await tester.tap(find.bySemanticsLabel('Remove a.log'));
    await tester.pumpAndSettle();
    expect(find.text(tooMany), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('words that are too long stay in the box with their files', (
    tester,
  ) async {
    final gateway = await open(tester);
    await add(tester, gateway, [_picked(_file('a'))]);
    // Fits the box, but takes two bytes for each letter.
    final long = 'é' * 16385;
    await tester.enterText(composer, long);
    await tester.pumpAndSettle();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(find.text('This message is too long.'), findsOneWidget);
    expect(written(tester), long);
    expect(find.text('a.log'), findsOneWidget);
    expect(gateway.sending, isEmpty);

    await tester.enterText(composer, long.substring(1));
    await tester.pumpAndSettle();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(find.text('This message is too long.'), findsNothing);
    expect(gateway.sending.single.files.single.id, 'a');
    await close(tester, gateway);
  });

  testWidgets('a message with files waits, arrives and never shows twice', (
    tester,
  ) async {
    final gateway = await open(
      tester,
      // Without an open card, whose time is counted each second.
      preview: PreviewGateway(signedIn: true)
        ..answered.addAll(['approval-test', 'approval-docs']),
    );
    await show(tester, gateway, [_message(SendingState.waiting)]);
    expect(find.text('See the log.'), findsOneWidget);
    expect(find.text('Waiting for Genie'), findsOneWidget);
    expect(find.text(' · Cancel'), findsOneWidget);

    await show(tester, gateway, [_message(SendingState.sending, sent: 100800)]);
    expect(find.text('Sending to Genie · 60%'), findsOneWidget);

    // On its way there is no new snapshot for each part.
    final before = tester.widget(find.byType(MessageView).first);
    gateway.progress.add((requestId: 'request', sent: 126000, total: 168000));
    await tester.pumpAndSettle();
    expect(find.text('Sending to Genie · 75%'), findsOneWidget);
    expect(tester.widget(find.byType(MessageView).first), same(before));

    await show(tester, gateway, [
      _message(SendingState.sent, sent: 168000, canCancel: false),
    ]);
    expect(find.textContaining('Files on Genie · '), findsOneWidget);
    expect(find.text(' · Cancel'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);

    gateway.sent[codex] = [
      ChatMessage(
        id: 'message',
        role: MessageRole.user,
        markdown: 'See the log.',
        createdAt: gateway.clock,
        files: [_file('a'), _file('b')],
      ),
    ];
    await show(tester, gateway, const []);
    expect(find.text('See the log.'), findsOneWidget);
    expect(find.textContaining('Files on Genie · '), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a message without files says how far it is', (tester) async {
    final gateway = await open(tester);
    Future<void> at(SendingState state, {String? detail}) => show(
      tester,
      gateway,
      [_message(state, files: const [], detail: detail, canCancel: false)],
    );
    await at(SendingState.sending);
    expect(find.text('See the log.'), findsOneWidget);
    expect(find.text('Sending to Genie'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await at(SendingState.sent);
    expect(find.textContaining(RegExp(r'^Sent · .+')), findsOneWidget);
    await at(SendingState.queued);
    expect(
      find.text('Sent. The agent reads it at its next step.'),
      findsOneWidget,
    );
    const reason = 'An approval is waiting; answer it, then send.';
    await at(SendingState.failed, detail: reason);
    expect(find.text(reason), findsOneWidget);
    expect(find.text('Try Again'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('Cancel puts the message back, before what is in the box', (
    tester,
  ) async {
    final gateway = await open(tester);
    await add(tester, gateway, [_picked(_file('new'))]);
    await tester.enterText(composer, 'Another thing');
    await show(tester, gateway, [_message(SendingState.sending)]);
    await tester.tap(find.text(' · Cancel'));
    await tester.pumpAndSettle();
    expect(written(tester), 'See the log.\nAnother thing');
    expect(
      tester
          .widget<FilesToSend>(find.byType(FilesToSend))
          .files
          .map((file) => file.id),
      ['a', 'b', 'new'],
    );
    expect(find.textContaining('Sending to Genie'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('a message that stopped says why and goes on when asked', (
    tester,
  ) async {
    final gateway = await open(tester);
    const noRoom = 'The host has no room for these files.';
    await show(tester, gateway, [
      _message(SendingState.failed, detail: noRoom),
    ]);
    expect(find.text(noRoom), findsOneWidget);
    expect(find.text(' · Cancel'), findsOneWidget);
    await tester.tap(find.text('Try Again'));

    await show(tester, gateway, [_message(SendingState.held)]);
    expect(find.text('Another device controls this agent.'), findsOneWidget);
    await tester.tap(find.text('Take Over and Send'));
    expect(gateway.retried, [('request', false), ('request', true)]);

    await show(tester, gateway, [_message(SendingState.menu)]);
    expect(
      find.text('Codex has a menu open, so this wasn’t sent.'),
      findsOneWidget,
    );
    expect(find.text(' · Cancel'), findsOneWidget);
    await tester.tap(find.text('Close Menu and Send'));
    expect(gateway.retried.last, ('request', false));
    expect(gateway.retried.length, 3);
    await close(tester, gateway);
  });

  testWidgets('a message that waits on the host says why', (tester) async {
    final gateway = await open(tester);
    Future<void> kept(
      String? reason, {
      bool anyway = false,
      bool canCancel = true,
    }) => show(tester, gateway, [
      SendingMessage(
        requestId: 'request',
        text: 'See the log.',
        files: [_file('a')],
        state: SendingState.kept,
        reason: reason,
        anyway: anyway,
        canCancel: canCancel,
      ),
    ]);
    for (final (reason, why) in [
      ('task', ': an Atem task is running'),
      ('typing', ': text is typed in the terminal'),
      ('approval', ': an approval comes first'),
      ('question', ': a question in the terminal comes first'),
      ('menu', ': Codex has a menu open'),
      ('agent', ': Codex isn’t ready yet'),
      ('something new', ': Codex isn’t ready yet'),
      (null, ''),
    ]) {
      await kept(reason);
      expect(find.text('Waits on Genie$why'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('Send Anyway'), findsNothing);
    }
    expect(find.text('a.log'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(gateway.askedBack, ['request']);
    expect(written(tester), '', reason: 'the host may have given it');
    await kept('typing', canCancel: false);
    expect(find.text('Cancel'), findsNothing);

    const where = 'The text typed in the terminal is set aside.';
    for (final (result, note) in [
      (AnywayResult.done, null),
      (null, null),
      (AnywayResult.setAside, '$where Press ↑ there to bring it back.'),
      (
        AnywayResult.notPossible,
        'The text in the terminal couldn’t be set aside, so your message still waits.',
      ),
    ]) {
      gateway.anyway = result;
      await kept('typing', anyway: true);
      await tester.tap(find.text('Send Anyway'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('in the terminal '),
        findsNWidgets(note == null ? 0 : 1),
      );
      if (note != null) expect(find.text(note), findsOneWidget);
    }
    expect(gateway.sentAnyway, List.filled(4, codex));
    await close(tester, gateway);
  });

  testWidgets('what the host gives back is in the box again', (tester) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'Another thing');
    await show(tester, gateway, [
      _message(SendingState.back, detail: 'The session ended; not sent.'),
    ]);
    expect(written(tester), 'See the log.\nAnother thing');
    expect(find.text('a.log'), findsOneWidget);
    expect(find.text('The session ended; not sent.'), findsOneWidget);
    expect(gateway.sending, isEmpty);

    await show(tester, gateway, [_message(SendingState.back, files: const [])]);
    expect(written(tester), 'See the log.\nSee the log.\nAnother thing');
    expect(find.text('The session ended; not sent.'), findsNothing);
    await close(tester, gateway);
  });

  testWidgets('files of another device show their names', (tester) async {
    final gateway = await open(tester);
    ChatMessage message(String id, List<ChatFile> files) => ChatMessage(
      id: id,
      role: MessageRole.user,
      markdown: '',
      createdAt: gateway.clock,
      files: files,
    );
    gateway.sent[codex] = [
      message('one', [
        _file('p', name: 'IMG_1.jpg', type: 'image/jpeg', size: 2400000),
        _file('q', name: 'old.log', removed: true),
      ]),
      message('gone', [_file('r', name: 'gone.log', removed: true)]),
    ];
    gateway.emit();
    await tester.pumpAndSettle();
    expect(find.text('IMG_1.jpg'), findsOneWidget);
    expect(find.text('2.4 MB'), findsOneWidget);
    expect(find.text('Original file not found'), findsNWidgets(2));
    // The second message has nothing left on the host.
    expect(find.textContaining('File on Genie · '), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a tap on a card above the box opens its file', (tester) async {
    final semantics = tester.ensureSemantics();
    final gateway = await open(tester);
    await add(tester, gateway, [
      _picked(_file('a', name: 'sign-in.png', type: 'image/png')),
      _picked(_file('b')),
    ]);
    final card = find.byKey(const ValueKey(('file', 'b')));
    expect(
      tester.getSemantics(find.bySemanticsLabel('Open b.log')),
      isSemantics(
        label: 'Open b.log',
        value: '84 KB',
        isButton: true,
        hasTapAction: true,
      ),
    );
    // On its words, its edges and its icon.
    await tester.tap(find.text('sign-in.png'));
    await tester.tapAt(tester.getTopLeft(card) + const Offset(3, 3));
    await tester.tapAt(tester.getBottomLeft(card) + const Offset(20, -3));
    await tester.pumpAndSettle();
    expect(gateway.openedFiles, ['a', 'b', 'b']);
    expect(gateway.droppedFiles, isEmpty);

    await tester.tapAt(tester.getRect(card).centerRight - const Offset(18, 0));
    await tester.pumpAndSettle();
    expect(gateway.droppedFiles, ['b'], reason: 'the ✕ only removes');
    expect(gateway.openedFiles, hasLength(3));
    await close(tester, gateway);
    semantics.dispose();
  });

  testWidgets('a tap opens a sent file, or says why it can’t', (tester) async {
    final gateway = await open(tester);
    await show(tester, gateway, [
      _message(
        SendingState.sending,
        files: [
          const ChatFile(
            id: 'p',
            name: 'shot.png',
            size: 9,
            mediaType: 'image/png',
            picture: '/no/such/file',
          ),
          _file('b'),
        ],
      ),
    ]);
    await tester.tap(find.bySemanticsLabel('Open shot.png'));
    await tester.tap(find.text('b.log'));
    await tester.pumpAndSettle();
    expect(gateway.openedFiles, ['p', 'b']);
    expect(find.byType(PicturePage), findsNothing);

    gateway.openRefusal = 'No app on this phone can open this file.';
    await tester.tap(find.text('b.log'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(gateway.openRefusal!), findsOneWidget);
    await tester.pumpAndSettle();
    await close(tester, gateway);
  });

  group('a file that isn’t on this phone', () {
    const log = 'build.log', whole = '84 KB';
    final digest = '0' * 64;

    /// The Codex chat with [files] that another device sent.
    Future<PreviewGateway> chat(
      WidgetTester tester, [
      List<ChatFile>? files,
    ]) async {
      final preview = PreviewGateway(signedIn: true)..canSendTask = true;
      final gateway = await open(tester, preview: preview);
      gateway.sent[codex] = [
        ChatMessage(
          id: 'one',
          role: MessageRole.user,
          markdown: 'See the log.',
          createdAt: gateway.clock,
          files:
              files ??
              [
                _file('a', name: log, digest: digest),
                _file('b', digest: digest),
              ],
        ),
      ];
      gateway.emit();
      await tester.pumpAndSettle();
      gateway.fileOutcome = null;
      return gateway;
    }

    Future<void> comes(
      WidgetTester tester,
      PreviewGateway gateway,
      int percent,
    ) async {
      gateway.fileComes(percent);
      await tester.pumpAndSettle();
    }

    Future<void> ends(
      WidgetTester tester,
      PreviewGateway gateway,
      FileOutcome outcome,
    ) async {
      gateway.fileEnds(outcome);
      await tester.pumpAndSettle();
    }

    testWidgets('comes from its host and opens', (tester) async {
      final semantics = tester.ensureSemantics();
      final gateway = await chat(tester);
      await tester.tap(find.text(log));
      await tester.pumpAndSettle();
      expect(gateway.askedFiles.single.toJson(), {
        'id': 'a',
        'name': log,
        'size': 84000,
        'mediaType': 'text/plain',
        'digest': digest,
      });
      expect(find.text('0% · Stop'), findsOneWidget);
      expect(find.text(whole), findsOneWidget, reason: 'the other file');
      await comes(tester, gateway, 40);
      expect(find.text('40% · Stop'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        .4,
      );
      expect(
        tester.getSemantics(find.bySemanticsLabel('$log, 40 %, Stop')),
        isSemantics(
          label: '$log, 40 %, Stop',
          value: '',
          isButton: true,
          hasTapAction: true,
        ),
      );
      expect(gateway.openedFiles, isEmpty);

      await ends(tester, gateway, FileOutcome.here);
      expect(gateway.openedFiles, ['a']);
      expect(find.text(whole), findsNWidgets(2));
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await close(tester, gateway);
      semantics.dispose();
    });

    testWidgets('stops when tapped, and for another one', (tester) async {
      final gateway = await chat(tester);
      await tester.tap(find.text(log));
      await tester.pumpAndSettle();
      await comes(tester, gateway, 40);
      await tester.tap(find.text(log));
      await tester.pumpAndSettle();
      expect(gateway.fileStops, 1);
      expect(find.text(whole), findsNWidgets(2));
      await comes(tester, gateway, 50);
      expect(find.textContaining('Stop'), findsNothing);

      await tester.tap(find.text(log));
      await tester.pumpAndSettle();
      await tester.tap(find.text('b.log'));
      await tester.pumpAndSettle();
      expect(gateway.askedFiles.map((file) => file.id), ['a', 'a', 'b']);
      await comes(tester, gateway, 30);
      expect(find.textContaining('Stop'), findsOneWidget);
      await ends(tester, gateway, FileOutcome.here);
      expect(gateway.openedFiles, ['b']);

      await add(tester, gateway, [_picked(_file('c'))]);
      await tester.tap(find.text(log));
      await tester.pumpAndSettle();
      await tester.tap(find.text('c.log'));
      await tester.pumpAndSettle();
      expect(gateway.fileStops, 2, reason: 'one above the box too');
      expect(gateway.openedFiles, ['b', 'c']);
      await close(tester, gateway);
    });

    testWidgets('says on its card why it can’t come', (tester) async {
      final semantics = tester.ensureSemantics();
      final gateway = await chat(tester);
      for (final (outcome, words) in [
        (
          FileOutcome.away,
          'Original file not found and Genie isn’t connected.',
        ),
        (FileOutcome.notFound, 'Original file not found'),
        (FileOutcome.damaged, 'This file didn’t arrive whole. Try again.'),
      ]) {
        await tester.tap(find.text(log));
        await tester.pumpAndSettle();
        await ends(tester, gateway, outcome);
        expect(find.text(words), findsOneWidget);
        expect(
          tester.getSemantics(find.bySemanticsLabel('Open $log')),
          isSemantics(
            label: 'Open $log',
            value: words,
            isLiveRegion: true,
            isButton: true,
          ),
        );
      }
      expect(gateway.openedFiles, isEmpty);
      await tester.tap(find.text('b.log'));
      await tester.pumpAndSettle();
      expect(find.text(whole), findsOneWidget, reason: 'of the first');
      await close(tester, gateway);
      semantics.dispose();
    });

    testWidgets('doesn’t open once the chat was left', (tester) async {
      final gateway = await chat(tester);
      Future<void> tap() async {
        await tester.tap(find.text(log));
        await tester.pumpAndSettle();
      }

      await tap();
      await tester.tap(find.text('Tasks'));
      await tester.pumpAndSettle();
      expect(gateway.fileStops, 1);
      await tester.tap(find.text('Chat'));
      await tester.pumpAndSettle();
      expect(find.text(whole), findsNWidgets(2));

      await tap();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text(log), findsNothing);
      expect(gateway.fileStops, 2);
      await tester.tap(find.text('Astation mobile').last);
      await tester.pumpAndSettle();

      // Another page stands over the chat.
      await tap();
      unawaited(
        Navigator.push(
          tester.element(find.text(log)),
          MaterialPageRoute<void>(builder: (_) => const SizedBox()),
        ),
      );
      await tester.pumpAndSettle();
      await ends(tester, gateway, FileOutcome.here);
      expect(gateway.openedFiles, isEmpty);
      await close(tester, gateway);
    });

    testWidgets('goes on while its host or its card is away', (tester) async {
      final gateway = await chat(tester);
      await tester.tap(find.text(log));
      await tester.pumpAndSettle();
      await comes(tester, gateway, 40);
      gateway.drop();
      await tester.pumpAndSettle();
      expect(find.text('40% · Stop'), findsOneWidget);
      gateway.back();
      await tester.pumpAndSettle();
      expect(gateway.fileStops, 0);
      await comes(tester, gateway, 60);
      expect(find.text('60% · Stop'), findsOneWidget);

      gateway.sent[codex] = const [];
      gateway.emit();
      await tester.pumpAndSettle();
      expect(find.text(log), findsNothing);
      await ends(tester, gateway, FileOutcome.here);
      expect(gateway.openedFiles, ['a']);
      await close(tester, gateway);
    });

    testWidgets('has its words on its picture', (tester) async {
      final semantics = tester.ensureSemantics();
      final gateway = await chat(tester, [
        _file(
          'p',
          name: 'shot.png',
          type: 'image/png',
          digest: digest,
          picture: '/no/such/file',
        ),
      ]);
      final picture = find.bySemanticsLabel('Open shot.png');
      final size = tester.getSize(picture);
      await tester.tap(picture);
      await tester.pumpAndSettle();
      await comes(tester, gateway, 40);
      expect(find.text('40% · Stop'), findsOneWidget);
      expect(
        tester.getSize(find.bySemanticsLabel('shot.png, 40 %, Stop')),
        size,
      );
      await ends(tester, gateway, FileOutcome.notFound);
      expect(find.text('Original file not found'), findsOneWidget);
      expect(tester.getSize(picture), size);
      await close(tester, gateway);
      semantics.dispose();
    });
  });

  testWidgets('a picture that Astation shows has the whole screen', (
    tester,
  ) async {
    final gateway = await open(tester);
    await add(tester, gateway, [
      _picked(_file('a', name: 'sign-in.png', type: 'image/png')),
    ]);
    gateway.openedPicture = '/no/such/sign-in.png';
    // Two taps, and both answers come before the first page opens.
    final answer = gateway.openAnswer = Completer();
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.bySemanticsLabel('Open sign-in.png'));
      await tester.pump();
    }
    expect(gateway.openedFiles, ['a', 'a']);
    answer.complete();
    await tester.pumpAndSettle();
    expect(find.byType(PicturePage), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(PicturePage),
        matching: find.text('sign-in.png'),
      ),
      findsOneWidget,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(PicturePage), findsNothing, reason: 'it opened once');
    expect(find.text('sign-in.png'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a picture gets larger under two fingers', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: PicturePage(name: 'gone.png', path: '/no/such/file'),
      ),
    );
    final viewer = find.byType(InteractiveViewer);
    final middle = tester.getCenter(viewer);
    final one = await tester.startGesture(middle - const Offset(20, 0));
    final two = await tester.startGesture(middle + const Offset(20, 0));
    for (var i = 0; i < 4; i++) {
      await one.moveBy(const Offset(-20, 0));
      await two.moveBy(const Offset(20, 0));
    }
    await tester.pump();
    final paper = find.descendant(of: viewer, matching: find.byType(SizedBox));
    expect(
      tester.getRect(paper.first).width,
      greaterThan(tester.getSize(viewer).width * 2),
    );
    await one.up();
    await two.up();
    await tester.pumpAndSettle();
  });

  test('a big picture is read as large as the phone takes', () {
    (int, int) size(int width, int height) {
      final size = shownSize(width, height);
      return (size.width!, size.height!);
    }

    expect(size(4000, 3000), (4000, 3000));
    expect(size(8160, 6120), (5656, 4242));
    expect(size(1080, 20000), (442, 8192), reason: 'a long screenshot');
    expect(size(1, 1), (1, 1));
  });

  testWidgets('a message still waits while its host is away', (tester) async {
    final gateway = await open(tester);
    gateway.drop();
    await show(tester, gateway, [_message(SendingState.waiting)]);
    expect(find.text('Offline'), findsOneWidget);
    expect(find.text('Waiting for Genie'), findsOneWidget);
    await tester.tap(find.text(' · Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Waiting for Genie'), findsNothing);

    gateway.back();
    await tester.pumpAndSettle();
    expect(written(tester), 'See the log.');
    expect(find.text('a.log'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets(
    'Paste takes a copied picture, and copied words as words',
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
    (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => switch (call.method) {
          'Clipboard.hasStrings' => {'value': true},
          'Clipboard.getData' => {'text': 'copied words'},
          _ => null,
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final gateway = await open(tester);
      Future<void> paste() async {
        await tester.longPress(composer);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Paste'));
        await tester.pumpAndSettle();
      }

      await tester.tap(composer);
      // Without the keyboard the box would listen.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      await paste();
      expect(written(tester), 'copied words');
      expect(gateway.pickedFrom, isEmpty);

      gateway
        ..filesCopied = true
        ..picks = [_picked(_file('a', name: 'Pasted.png', type: 'image/png'))];
      await paste();
      expect(gateway.pickedFrom, [FileSource.paste]);
      expect(written(tester), 'copied words');
      expect(find.text('Pasted.png'), findsOneWidget);
      await close(tester, gateway);
    },
  );

  testWidgets(
    'the iPhone’s own menu has Paste for a copied picture',
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    (tester) async {
      final gateway = PreviewGateway(signedIn: true)
        ..filesCopied = true
        ..picks = [_picked(_file('a'))];
      tester.platformDispatcher.supportsShowingSystemContextMenu = true;
      addTearDown(
        tester.platformDispatcher.resetSupportsShowingSystemContextMenu,
      );
      await open(tester, preview: gateway);
      await tester.tap(composer);
      await tester.pumpAndSettle();
      tester
          .state<EditableTextState>(
            find.descendant(of: composer, matching: find.byType(EditableText)),
          )
          .showToolbar();
      await tester.pumpAndSettle();
      final paste = tester
          .widget<SystemContextMenu>(find.byType(SystemContextMenu))
          .items
          .whereType<IOSSystemContextMenuItemCustom>()
          .single;
      expect(paste.title, 'Paste');
      paste.onPressed();
      await tester.pumpAndSettle();
      expect(gateway.pickedFrom, [FileSource.paste]);
      expect(find.text('a.log'), findsOneWidget);
      await close(tester, gateway);
    },
  );

  testWidgets('a task takes no files', (tester) async {
    final gateway = PreviewGateway(signedIn: true)..canSendTask = true;
    await open(tester, preview: gateway);
    await add(tester, gateway, [_picked(_file('a'))]);
    await tester.tap(find.text('Tasks'));
    await tester.pumpAndSettle();
    expect(clip, findsNothing);
    expect(find.text('a.log'), findsNothing);
    expect(canSend(tester), isFalse);
    await tester.tap(find.text('Chat'));
    await tester.pumpAndSettle();
    expect(find.text('a.log'), findsOneWidget);
    await close(tester, gateway);
  });

  test('sizes read like the phone’s own', () {
    String size(int bytes) => _file('a', size: bytes).sizeLabel;
    expect([0, 12, 84000, 999400].map(size), [
      '0 KB',
      '1 KB',
      '84 KB',
      '999 KB',
    ]);
    expect([999600, 1240000, 50000000].map(size), ['1 MB', '1.2 MB', '50 MB']);
  });

  test('a message of files alone is a message', () {
    final message = ChatMessage.fromJson({
      'id': 'm',
      'role': 'user',
      'markdown': '[Image: source: /tmp/a.png]',
      'createdAt': '2026-12-29T10:00:00Z',
      'tools': <Object?>[],
      'discussed': true,
      'files': [
        {
          'id': 'a',
          'name': 'a.png',
          'size': 84000,
          'mediaType': 'image/png',
          'picture': '/caches/a',
          'removed': true,
        },
      ],
    }).withoutNotes!;
    expect(message.markdown, '');
    expect(message.discussed, isTrue);
    expect(message.files.single.picture, '/caches/a');
    expect(message.files.single.removed, isTrue);
  });

  testWidgets('a canvas counts as its picture', (tester) async {
    final picture = _file('p', name: 'Canvas.png'), log = _file('l');
    final list = _file('j', name: 'Canvas.json');
    expect(shownFiles([log, picture, list]), [log, picture]);
    expect(filesPlace([picture, list], 'Genie'), 'File on Genie');
    // Alone it is a file like any other.
    expect(shownFiles([log, list]), [log, list]);

    final gateway = await open(tester);
    await show(tester, gateway, [
      _message(SendingState.sending, files: [picture, list]),
    ]);
    expect(find.text('Canvas.png'), findsOneWidget);
    expect(find.text('Canvas.json'), findsNothing);
    await close(tester, gateway);
  });

  test('the phone’s answers are read as agreed', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('build.agora.astation/mobile.v1');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final calls = <List<Object?>>[];
    Object? answer;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add([call.method, call.arguments]);
      return answer;
    });
    const gateway = NativeGateway();
    const row = {
      'id': 'a',
      'name': 'a.log',
      'size': 84000,
      'mediaType': 'text/plain',
    };
    answer = [
      row,
      {'name': 'b.mov', 'refusal': 'b.mov is too big.'},
    ];
    final picked = await gateway.pickFiles('c', FileSource.camera);
    expect(picked.first.file!.name, 'a.log');
    expect(picked.last, (file: null, refusal: 'b.mov is too big.'));

    answer = [row];
    final bytes = Uint8List.fromList([1, 2]);
    final made = await gateway.addFile('c', 'a.log', bytes);
    expect(made.file!.id, 'a');
    expect(calls.removeLast(), [
      'addFile',
      {'context': 'c', 'name': 'a.log', 'bytes': bytes},
    ]);
    answer = [
      {'name': '', 'refusal': 'a.log can’t be read.'},
    ];
    final refused = await gateway.addFile('c', 'a.log', bytes);
    expect(refused, (file: null, refusal: 'a.log can’t be read.'));
    // The account changed meanwhile.
    answer = const <Object?>[];
    await expectLater(
      gateway.addFile('c', 'a.log', bytes),
      throwsA(isA<GatewayFailure>()),
    );
    calls.removeRange(1, 3);

    answer = null;
    await gateway.sendPrompt('c', codex, '', files: ['a']);

    answer = {
      'text': 'See the log.',
      'files': [row],
    };
    final back = (await gateway.cancelFiles('r'))!;
    expect((back.text, back.files.single.id), ('See the log.', 'a'));
    answer = null;
    expect(await gateway.cancelFiles('r'), isNull);
    await gateway.retryFiles('r', takeover: true);
    await gateway.dropFiles(['a']);
    answer = '/caches/a.png';
    expect(await gateway.openFile('a'), '/caches/a.png');
    expect(calls.removeLast(), [
      'openFile',
      {'id': 'a'},
    ]);
    final sent = ChatFile.fromJson({...row, 'digest': 'd', 'removed': true});
    expect((sent.digest, sent.removed), ('d', true));
    for (final outcome in FileOutcome.values) {
      answer = outcome.name;
      expect(await gateway.getFile(codex, sent), outcome);
      expect(calls.removeLast(), [
        'getFile',
        {
          'target': codex.toJson(),
          'file': {...row, 'digest': 'd'},
        },
      ]);
    }
    await gateway.stopFile();
    expect(calls.removeLast(), ['stopFile', null]);
    for (final result in AnywayResult.values) {
      answer = result.name;
      expect(await gateway.sendAnyway('c', codex), result);
    }
    answer = null;
    expect(await gateway.sendAnyway('c', codex), isNull);
    final anyway = [
      'sendAnyway',
      {'context': 'c', 'target': codex.toJson()},
    ];
    expect(calls, [
      [
        'pickFiles',
        {'context': 'c', 'source': 'camera'},
      ],
      [
        'sendPrompt',
        {
          'context': 'c',
          'target': codex.toJson(),
          'text': '',
          'files': ['a'],
        },
      ],
      [
        'cancelFiles',
        {'requestId': 'r'},
      ],
      [
        'cancelFiles',
        {'requestId': 'r'},
      ],
      [
        'retryFiles',
        {'requestId': 'r', 'takeover': true},
      ],
      [
        'dropFiles',
        {
          'ids': ['a'],
        },
      ],
      for (final _ in [...AnywayResult.values, null]) anyway,
    ]);
  });

  test('files that go and files that come are told apart', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = EventChannel('build.agora.astation/files.v1');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockStreamHandler(channel, null));
    messenger.setMockStreamHandler(
      channel,
      MockStreamHandler.inline(
        onListen: (_, events) => events
          ..success({'requestId': 'r', 'sent': 1, 'total': 2})
          ..success({'fileId': 'a', 'percent': 40})
          ..endOfStream(),
      ),
    );
    const gateway = NativeGateway();
    final (going, coming) = await (
      gateway.fileProgress.toList(),
      gateway.comingFile.toList(),
    ).wait;
    expect(going, [(requestId: 'r', sent: 1, total: 2)]);
    expect(coming, [(id: 'a', percent: 40)]);
  });
}
