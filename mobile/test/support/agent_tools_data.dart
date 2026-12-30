import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_group.dart';
import 'package:astation_mobile/src/agent_tool.dart';
import 'package:astation_mobile/src/mcp_server.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../open_target_test.dart' show ManagerGateway, launch, tapTab;

const truck = 'Truck-1a2b3c4d', genie = 'genie-preview';

const files = AgentTool(
  id: 'files',
  kind: ToolKind.tool,
  builtIn: true,
  name: 'Show files',
  text: 'To show the user a file, page or picture, serve only the folder it needs with atem serv files, and give every address it prints.',
);
const memory = AgentTool(
  id: 'memory',
  kind: ToolKind.tool,
  builtIn: true,
  name: 'Memory and vaults',
);
const dialf = AgentTool(
  id: 'dialf',
  kind: ToolKind.tool,
  builtIn: true,
  on: false,
  name: 'Phone control',
  command: 'dialf',
  text: 'To see or control a connected phone, use dialf. Start with dialf --help. Ask the user before a call or a text.',
);
const audictl = AgentTool(
  id: 'audictl',
  kind: ToolKind.tool,
  builtIn: true,
  on: false,
  name: 'Audio devices',
  command: 'audictl',
  text: 'To list or change this host’s audio devices, volume or sample rate, use audictl. Start with audictl --help.',
);
const review = AgentTool(
  id: 'review',
  kind: ToolKind.rule,
  builtIn: true,
  name: 'Review on a web page',
  text: 'For work that needs a review, make an HTML page with its text in the page itself and show it with atem serv files. Send the agents the user names the command that atem serv files prints for agents, with atem message send. Put their comments on the page. When all of them agree, update the page and tell the user. Building it still needs the user’s yes.',
);
const gh = AgentTool(
  id: 'my-0123456789ab',
  kind: ToolKind.tool,
  places: [ConnectionPlace.group('p1')],
  name: 'GitHub command line',
  command: 'gh',
  text: 'For issues and pull requests on GitHub, use gh. Start with gh --help. Never merge a pull request with it: the user does that.',
);

/// Atem's own tools and rule, as every account starts with them.
const builtIn = [review, files, memory, dialf, audictl];

const github = McpServer(
  ref: 'MCP:GitHub',
  name: 'GitHub',
  places: [ConnectionPlace.group('p1')],
  url: 'https://api.example.com/mcp/',
  keys: [McpKey(McpKeyKind.header, 'Authorization')],
);
const playwright = McpServer(
  ref: 'MCP:Playwright',
  name: 'Playwright',
  on: false,
  places: [ConnectionPlace.host(genie)],
  command: 'npx',
  args: ['@playwright/mcp'],
);

const portal = AccountGroup(
  id: 'p1',
  name: 'Portal',
  address: 'Portal',
  hosts: [truck, genie],
  messaging: true,
  repos: ['github.com/agora-build/portal'],
);

/// A manager phone with Truck and Genie, and the group Portal.
ManagerGateway managerPhone() => ManagerGateway()
  ..extraHosts = const [
    HostSummary(
      id: truck,
      name: 'Truck',
      platform: 'macOS',
      status: HostStatus.connected,
    ),
  ]
  ..removed.add('studio-preview')
  ..groups = const [portal];

/// Opens Account › [title].
Future<void> openAccountPage(
  WidgetTester tester,
  ManagerGateway gateway,
  String title,
) async {
  await launch(tester, gateway, null);
  await tapTab(tester, 'Account');
  await tapOn(tester, find.text(title));
}

Future<void> tapOn(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Taps the top sheet's button and stops while the note a save leaves still
/// shows.
Future<void> tapSave(WidgetTester tester) async {
  final button = byKey('sheet-save').last;
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Finder byKey(String key) => find.byKey(ValueKey(key));

/// The text field [key] and what is typed in it.
Future<void> type(WidgetTester tester, String key, String text) async {
  await tester.ensureVisible(byKey(key));
  await tester.enterText(byKey(key), text);
  await tester.pumpAndSettle();
}
