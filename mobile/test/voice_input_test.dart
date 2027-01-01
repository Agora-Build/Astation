import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

class _Station extends PreviewGateway {
  _Station() : super(signedIn: true);
}

void main() {
  final composer = find.byKey(const ValueKey('message-composer'));
  final send = find.byKey(const ValueKey('send-message'));
  final microphone = find.byTooltip('Voice input');
  final done = find.byTooltip('Done'), cancel = find.byTooltip('Cancel');

  String written(WidgetTester tester) =>
      tester.widget<TextField>(composer).controller!.text;

  TextEditingValue box(WidgetTester tester) =>
      tester.widget<TextField>(composer).controller!.value;

  /// Puts the cursor before [after], or selects [selected].
  void point(WidgetTester tester, {String? before, String? selected}) {
    final controller = tester.widget<TextField>(composer).controller!;
    final at = controller.text.indexOf(before ?? selected!);
    controller.selection = TextSelection(
      baseOffset: at,
      extentOffset: at + (selected?.length ?? 0),
    );
  }

  // While it listens a clock ticks, so nothing settles.
  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<_Station> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1600);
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

  Future<PreviewRecording> listen(WidgetTester tester, _Station gateway) async {
    await tester.tap(microphone);
    await pump(tester);
    return gateway.speech.recording!;
  }

  testWidgets('the words land in the box after what was in it, unsent', (
    tester,
  ) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'First:');
    final recording = await listen(tester, gateway);
    expect(find.textContaining('Listening'), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);
    expect(send, findsNothing);
    expect(microphone, findsNothing);
    expect(tester.widget<TextField>(composer).readOnly, isTrue);

    recording.say('登录页有一条红线。');
    await pump(tester);
    expect(written(tester), 'First: 登录页有一条红线。');
    recording
      ..say('Check the log.')
      // What it hears in silence.
      ..say('。')
      ..say(' Then tell me.');
    await pump(tester);
    expect(written(tester), 'First: 登录页有一条红线。Check the log. Then tell me.');

    await tester.tap(done);
    await pump(tester);
    expect(recording.stopped, isTrue);
    expect(find.textContaining('Writing…'), findsOneWidget);
    recording
      ..say('Thanks.')
      ..end();
    await tester.pumpAndSettle();
    expect(
      written(tester),
      'First: 登录页有一条红线。Check the log. Then tell me. Thanks.',
    );
    expect(done, findsNothing);
    expect(tester.widget<TextField>(composer).readOnly, isFalse);
    expect(gateway.commandCount, 0);
    await close(tester, gateway);
  });

  testWidgets('held down, the microphone listens until it is let go', (
    tester,
  ) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'First:');
    final at = tester.getCenter(microphone);
    Future<TestGesture> hold() async {
      final finger = await tester.startGesture(at);
      await pump(tester);
      await pump(tester);
      return finger;
    }

    var finger = await hold();
    var recording = gateway.speech.recording!;
    expect(find.textContaining('Release to stop'), findsOneWidget);
    expect(done, findsNothing);
    expect(cancel, findsNothing);
    recording.say('Check the log.');
    await finger.moveBy(const Offset(-120, -80));
    await pump(tester);
    expect(recording.stopped, isFalse);
    expect(written(tester), 'First: Check the log.');
    await finger.up();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('Writing…'), findsOneWidget);
    expect(recording.stopped, isFalse, reason: 'the last word still sounds');
    await tester.pump(const Duration(milliseconds: 200));
    expect(recording.stopped, isTrue);
    recording
      ..say('Then tell me.')
      ..end();
    await tester.pumpAndSettle();
    expect(written(tester), 'First: Check the log. Then tell me.');
    expect(microphone, findsOneWidget);
    expect(gateway.commandCount, 0);

    // The system takes the finger, as for a call.
    finger = await hold();
    recording = gateway.speech.recording!;
    expect(recording.stopped, isFalse);
    await finger.cancel();
    await pump(tester);
    expect(recording.stopped, isTrue);
    recording.end();
    await tester.pumpAndSettle();

    // A tap works as before, and letting go ends nothing.
    await listen(tester, gateway);
    expect(gateway.speech.recording!.stopped, isFalse);
    expect(find.textContaining('Release to stop'), findsNothing);
    await tester.tap(done);
    gateway.speech.recording!.end();
    await tester.pumpAndSettle();

    // The first time the speech model comes, and nobody holds it that long.
    gateway.speech.model = false;
    finger = await hold();
    await finger.up();
    await tester.pumpAndSettle();
    expect(find.text('Download'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester, gateway);
  });

  testWidgets('the box listens while it is held and the keyboard is closed', (
    tester,
  ) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'Please check  on Wraith.');
    point(tester, before: ' on Wraith');
    Future<TestGesture> hold([Offset from = Offset.zero]) async {
      final finger = await tester.startGesture(
        tester.getCenter(composer) + from,
      );
      for (var i = 0; i < 7; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      return finger;
    }

    // At the edge of the box, where no letter stands.
    var finger = await hold(const Offset(0, 20));
    final recording = gateway.speech.recording!;
    expect(find.textContaining('Release to stop'), findsOneWidget);
    recording.say('the sign-up screen.');
    await finger.up();
    await pump(tester);
    expect(recording.stopped, isTrue);
    recording.end();
    await tester.pumpAndSettle();
    expect(written(tester), 'Please check the sign-up screen on Wraith.');
    expect(tester.testTextInput.isVisible, isFalse, reason: 'for the next one');

    // A tap is for typing. Then a hold is for the words, as in any app.
    await tester.tap(composer);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    finger = await hold();
    await finger.up();
    await tester.pumpAndSettle();
    expect(gateway.speech.recording, same(recording));
    expect(box(tester).selection.isCollapsed, isFalse);
    await close(tester, gateway);
  });

  testWidgets('a host that drops ends the listening and keeps the words', (
    tester,
  ) async {
    final gateway = await open(tester);
    final recording = await listen(tester, gateway);
    recording.say('Check the log.');
    await pump(tester);
    recording.say('Then tell me.');
    gateway.drop();
    await pump(tester);
    expect(composer, findsNothing);
    expect(recording.stopped, isTrue);
    recording.end();
    await tester.pumpAndSettle();
    gateway.back();
    await tester.pumpAndSettle();
    expect(written(tester), 'Check the log. Then tell me.');
    await close(tester, gateway);
  });

  testWidgets('the words go where the cursor is, and it stays after them', (
    tester,
  ) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'Please check  on Wraith.');
    point(tester, before: ' on Wraith');
    expect(tester.testTextInput.isVisible, isTrue);
    var recording = await listen(tester, gateway);
    expect(tester.testTextInput.isVisible, isFalse);
    recording.say('the sign-up screen.');
    await pump(tester);
    // Inside a sentence the words end none.
    expect(written(tester), 'Please check the sign-up screen on Wraith.');
    expect(
      box(tester).selection.baseOffset,
      'Please check the sign-up screen'.length,
    );
    await tester.tap(done);
    recording.end();
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    expect(
      box(tester).selection.baseOffset,
      'Please check the sign-up screen'.length,
    );

    // Speaking on goes on there.
    recording = await listen(tester, gateway);
    recording
      ..say('and the menu.')
      ..end();
    await tester.pumpAndSettle();
    expect(
      written(tester),
      'Please check the sign-up screen and the menu on Wraith.',
    );
    await close(tester, gateway);
  });

  testWidgets('the words take the place of what is selected', (tester) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'Run it on Truck, then tell me.');
    point(tester, selected: 'Truck');
    var recording = await listen(tester, gateway);
    recording.say('Genie.');
    await pump(tester);
    expect(written(tester), 'Run it on Genie, then tell me.');
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(written(tester), 'Run it on Truck, then tell me.');
    expect(box(tester).selection.baseOffset, 'Run it on Truck'.length);

    // A sentence of its own keeps its full stop, and Chinese has no spaces.
    for (final (text, before, said, result) in [
      ('One.\nThree.', '\n', 'Two.', 'One. Two.\nThree.'),
      ('One. Three.', 'Three', 'Two.', 'One. Two. Three.'),
      ('把放在右边。', '放在', '这个按钮。', '把这个按钮放在右边。'),
      ('see (here)', 'here', 'the log', 'see (the log here)'),
      ('', '', 'Only this.', 'Only this.'),
    ]) {
      await tester.enterText(composer, text);
      point(tester, before: before);
      recording = await listen(tester, gateway);
      recording
        ..say(said)
        ..end();
      await tester.pumpAndSettle();
      expect(written(tester), result);
    }
    await close(tester, gateway);
  });

  testWidgets('new words in a long text stay in sight', (tester) async {
    final gateway = await open(tester);
    await tester.enterText(
      composer,
      [for (var i = 0; i < 40; i++) 'Line $i.'].join('\n'),
    );
    await tester.pumpAndSettle();
    final scroll = tester
        .state<ScrollableState>(
          find.descendant(of: composer, matching: find.byType(Scrollable)),
        )
        .position;
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 1));
    FocusManager.instance.primaryFocus!.unfocus();
    await tester.pump();
    point(tester, before: '\nLine 5.');
    final recording = await listen(tester, gateway);
    recording.say('Here.');
    await pump(tester);
    expect(written(tester), contains('Line 4. Here.\nLine 5.'));
    expect(scroll.pixels, lessThan(scroll.maxScrollExtent / 4));
    recording.end();
    await tester.pumpAndSettle();
    await close(tester, gateway);
  });

  testWidgets('cancelling drops only what was spoken', (tester) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'First.');
    final recording = await listen(tester, gateway);
    recording.say('Second.');
    await pump(tester);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(recording.cancelled, isTrue);
    expect(written(tester), 'First.');
    recording.say('Late.');
    await tester.pumpAndSettle();
    expect(written(tester), 'First.');
    expect(microphone, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('the first time it offers the speech model', (tester) async {
    final gateway = await open(tester);
    final speech = gateway.speech..model = false;
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('about 241 MB, downloaded once'),
      findsOneWidget,
    );
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(speech.download, isNull);
    expect(speech.recording, isNull);

    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    speech.download!.add(48000000);
    await pump(tester);
    expect(find.text('Downloading · 48 of 241 MB'), findsOneWidget);
    speech.download!.addError(Exception());
    await tester.pumpAndSettle();
    expect(
      find.text('The download stopped. Try again to go on from there.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Try Again'));
    await pump(tester);
    expect(speech.recording, isNull);
    unawaited(speech.download!.close());
    await pump(tester);
    await pump(tester);
    expect(find.text('Try Again'), findsNothing);
    expect(find.textContaining('Listening'), findsOneWidget);
    await tester.tap(cancel);
    await tester.pumpAndSettle();

    // Closing the sheet ends the download.
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await pump(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(speech.download!.hasListener, isFalse);
    await close(tester, gateway);
  });

  testWidgets('a download that ends as the sheet closes changes nothing', (
    tester,
  ) async {
    final gateway = await open(tester);
    final speech = gateway.speech..model = false;
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await pump(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds: 20));
    unawaited(speech.download!.close());
    await tester.pumpAndSettle();
    expect(composer, findsOneWidget);
    expect(speech.recording, isNull);
    await close(tester, gateway);
  });

  testWidgets('it doesn\'t listen once the app was left', (tester) async {
    final gateway = await open(tester);
    final speech = gateway.speech..model = false;
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await pump(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    unawaited(speech.download!.close());
    await tester.idle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Downloading · 0 of 241 MB'), findsNothing);
    expect(speech.recording, isNull);
    expect(microphone, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('it says why it can\'t listen', (tester) async {
    final gateway = await open(tester);
    gateway.speech.allowed = false;
    await tester.tap(microphone);
    await pump(tester);
    expect(
      find.text('Allow microphone access in Settings to use voice input.'),
      findsOneWidget,
    );
    expect(microphone, findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await close(tester, gateway);
  });

  testWidgets('a microphone left on goes off after a quiet minute', (
    tester,
  ) async {
    final gateway = await open(tester);
    final recording = await listen(tester, gateway);
    await tester.pump(const Duration(seconds: 50));
    recording.say('Still here.');
    await pump(tester);
    await tester.pump(const Duration(seconds: 50));
    expect(recording.stopped, isFalse);
    await tester.pump(const Duration(seconds: 11));
    expect(recording.stopped, isTrue);
    recording.end();
    await tester.pumpAndSettle();
    expect(written(tester), 'Still here.');
    await close(tester, gateway);
  });

  testWidgets('leaving the chat or the app keeps the words', (tester) async {
    final gateway = await open(tester);
    final recording = await listen(tester, gateway);
    recording.say('One.');
    await pump(tester);
    await tester.tap(find.byTooltip('Back to chats'));
    await tester.pumpAndSettle();
    expect(recording.stopped, isTrue);
    recording
      ..say('Two.')
      ..end();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    expect(written(tester), 'One. Two.');

    final again = await listen(tester, gateway);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(again.stopped, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    expect(again.stopped, isTrue);
    again.end();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await close(tester, gateway);
  });
}
