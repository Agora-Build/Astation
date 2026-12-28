import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

void main() {
  testWidgets('Android\'s system bars have the app\'s colours', (tester) async {
    await tester.pumpWidget(
      AstationApp(gateway: PreviewGateway(signedIn: true)),
    );
    await tester.pumpAndSettle();
    final style = SystemChrome.latestStyle!;
    expect(style.statusBarColor, const Color(0x00000000));
    expect(style.statusBarIconBrightness, Brightness.dark);
    expect(style.systemNavigationBarColor, AppColors.surface);
    expect(style.systemNavigationBarIconBrightness, Brightness.dark);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
