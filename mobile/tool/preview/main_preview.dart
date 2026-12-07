import 'package:flutter/material.dart';

import 'preview_gateway.dart';
import 'package:astation_mobile/src/app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(AstationApp(gateway: PreviewGateway()));
}
