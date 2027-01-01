import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

void main() {
  testWidgets('rich replies render without loading tracking images or HTML', (
    tester,
  ) async {
    final gateway = PreviewGateway(signedIn: true);
    final controller = WorkspaceController(gateway);
    await controller.start();
    final message = ChatMessage(
      id: 'rich',
      role: MessageRole.assistant,
      createdAt: DateTime.utc(2026),
      markdown:
          '# Result\n\nA **formatted** reply.\n\n'
          '| Check | Result |\n| --- | --- |\n| SDK | Ready |\n\n'
          '```dart\nawait refresh();\n```\n\n'
          '![tracking](https://example.org/tracker.png)\n\n'
          '<script>alert("never execute")</script>',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: astationTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: MessageView(
              message: message,
              provider: 'Codex',
              controller: controller,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('[Image: tracking]'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    expect(find.byTooltip('Copy'), findsOneWidget);
    expect(gateway.lastExternal, isNull);
    expect(gateway.commandCount, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.dispose();
  });

  testWidgets('a button beside code copies only that code', (tester) async {
    final copied = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final gateway = PreviewGateway(signedIn: true);
    final controller = WorkspaceController(gateway);
    final long = 'gh run download 1 --repo ${'x' * 80}';
    await tester.pumpWidget(
      MaterialApp(
        theme: astationTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Builder(
              builder: (context) => chatMarkdown(
                context,
                controller,
                'Run `this` first:\n\n```bash\n$long\n```\n\n'
                '1. Then:\n\n   ```\n   one\n     two\n\n   three\n   ```\n',
              ),
            ),
          ),
        ),
      ),
    );
    final buttons = find.byTooltip('Copy this code');
    expect(buttons, findsNWidgets(2));
    // The long line goes under nothing and out of nothing.
    expect(
      tester.getTopRight(buttons.first).dx,
      lessThanOrEqualTo(tester.view.physicalSize.width),
    );
    await tester.tap(buttons.first);
    await tester.pump();
    expect(find.byTooltip('Copied'), findsOneWidget);
    await tester.tap(buttons.last);
    expect(copied, [long, 'one\n  two\n\nthree']);
    await tester.pump(const Duration(seconds: 2));
    expect(buttons, findsNWidgets(2));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.dispose();
  });
}
