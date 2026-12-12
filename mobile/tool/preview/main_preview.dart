import 'package:astation_mobile/src/app.dart';
import 'package:flutter/material.dart';

import '../../test/support/preview_gateway.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(AstationApp(gateway: PreviewGateway()));
}
