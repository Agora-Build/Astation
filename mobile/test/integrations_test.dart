import 'package:astation_mobile/src/integrations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('commands are named only with all five permissions', () {
    const line = '\nCan also send / commands';
    const operations = ['approval', 'interrupt', 'launch', 'prompt', 'stop'];
    const scopes = [
      'agent.prompt',
      'agent.approve',
      'agent.interrupt',
      'agent.launch',
    ];
    for (final all in [operations, scopes]) {
      expect(accessText([...all, 'view']), '${all.join(', ')}, view$line');
      for (final missing in all) {
        final rest = all.where((one) => one != missing).toList();
        expect(accessText(rest), rest.join(', '), reason: missing);
      }
    }
  });
}
