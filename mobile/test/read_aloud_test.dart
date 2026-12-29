import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/read_aloud.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

/// A phone that says a sentence for as long as the test wants.
class _Phone extends PreviewGateway {
  _Phone() : super(signedIn: true);
  final said = <(String, double)>[];
  int silenced = 0;
  Completer<bool>? _sentence;

  @override
  Future<bool> speak(
    String text, {
    required String language,
    required double speed,
  }) {
    end(finished: false);
    said.add((text, speed));
    return (_sentence = Completer()).future;
  }

  @override
  Future<void> stopSpeaking() async {
    silenced++;
    end(finished: false);
  }

  void end({bool finished = true}) {
    _sentence?.complete(finished);
    _sentence = null;
  }

  void fail(String code) {
    _sentence?.completeError(GatewayFailure(code, ''));
    _sentence = null;
  }
}

void main() {
  test('reads words, lists and tables, and says where it skips code', () {
    expect(
      ReadAloud.spoken('''
# Done
The run **passed**, see https://github.com/Agora-Build/Portal/actions. The
`db-image` job took 4.5 minutes!

```sh
rm -rf build
```

```dart
void main() {}
```

1. Merge [the change](https://example.com/1)
2. Wait

   - for the *phones*

| Host | State |
|---|---|
| Truck | ready |

---

- [x] R&D
''').map((part) => part.text),
      [
        'Done',
        'The run passed, see link.',
        'The db-image job took 4.5 minutes!',
        'Code skipped.',
        '1: Merge the change',
        '2: Wait',
        'for the phones',
        'Host, State',
        'Truck, ready',
        'R&D',
      ],
    );
  });

  test('each paragraph has the voice of the language it is mostly in', () {
    expect(
      ReadAloud.spoken('''
检查都通过了。请 check 一下 relay-server/src/ai.rs，看看 https://example.com/x。

```
code
```

The button says 设置 on a Chinese phone.

👍
'''),
      [
        (text: '检查都通过了。', language: 'zh-CN'),
        (text: '请 check 一下 relay-server/src/ai.rs，看看 链接。', language: 'zh-CN'),
        (text: '跳过代码。', language: 'zh-CN'),
        (text: 'The button says 设置 on a Chinese phone.', language: 'en-US'),
        (text: '👍', language: 'en-US'),
      ],
    );
    // Android takes no more than 4,000 characters at once.
    final long = ReadAloud.spoken('${'word ' * 200}end');
    expect(long.every((part) => part.text.length <= 300), isTrue);
    expect(long.map((part) => part.text).join(' '), '${'word ' * 200}end');
  });

  Future<_Phone> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final phone = _Phone();
    await tester.pumpWidget(AstationApp(gateway: phone));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Listen').last);
    await tester.pumpAndSettle();
    return phone;
  }

  Future<void> close(WidgetTester tester, _Phone phone) async {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox.shrink());
    await phone.dispose();
  }

  final player = find.text('Reading aloud');

  testWidgets('the player pauses, goes on, changes speed and stops', (
    tester,
  ) async {
    final phone = await open(tester);
    expect(player, findsOneWidget);
    expect(find.text('Explain with AI'), findsNothing);
    final first = phone.said.single.$1;
    phone.end();
    await tester.pumpAndSettle();
    final (second, speed) = phone.said.last;
    expect((second != first, speed), (true, 1.0));

    await tester.tap(find.byTooltip('Pause'));
    await tester.pumpAndSettle();
    expect((player.evaluate().length, phone.silenced), (1, 1));
    // The speed can change meanwhile, without a word.
    await tester.tap(find.text('1×'));
    await tester.pumpAndSettle();
    expect(phone.said, hasLength(2));
    await tester.tap(find.byTooltip('Continue'));
    await tester.pumpAndSettle();
    expect(phone.said.last, (second, 1.25));
    await tester.tap(find.text('1.25×'));
    await tester.pumpAndSettle();
    expect(phone.said.last, (second, 1.5));
    expect(find.byTooltip('Pause'), findsOneWidget);

    // A call takes the sound.
    phone.end(finished: false);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Continue'), findsOneWidget);

    await tester.tap(find.byTooltip('Stop'));
    await tester.pumpAndSettle();
    expect(player, findsNothing);
    expect(find.text('Explain with AI'), findsOneWidget);
    expect(phone.said, hasLength(4));

    await tester.tap(find.byTooltip('Listen').last);
    await tester.pumpAndSettle();
    expect(phone.said.last, (first, 1.5));
    for (var left = 0; left < 20; left++) {
      phone.end();
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(player, findsNothing);
    await close(tester, phone);
  });

  testWidgets('it stops when the chat closes or the app is left', (
    tester,
  ) async {
    final phone = await open(tester);
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      expect(phone.silenced, state == AppLifecycleState.paused ? 1 : 0);
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect((player.evaluate().length, phone.silenced), (0, 1));

    await tester.tap(find.byTooltip('Listen').last);
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    await tester.tap(find.byTooltip('Back to conversations'));
    await tester.pumpAndSettle();
    expect(phone.silenced, 2);
    final said = phone.said.length;
    await tester.pump(const Duration(seconds: 1));
    expect(phone.said, hasLength(said));
    await close(tester, phone);
  });

  testWidgets('it says when the phone has no voice', (tester) async {
    final phone = await open(tester);
    phone.fail('no_voice');
    await tester.pump();
    await tester.pump();
    expect(player, findsNothing);
    expect(
      find.text('This phone has no English voice to read with.'),
      findsOneWidget,
    );
    await close(tester, phone);
  });
}
