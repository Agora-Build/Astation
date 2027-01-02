import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_group.dart';
import 'package:astation_mobile/src/agent_request.dart';
import 'package:astation_mobile/src/agent_tool.dart';
import 'package:astation_mobile/src/canvas_session.dart';
import 'package:astation_mobile/src/commands.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/host_lock.dart';
import 'package:astation_mobile/src/mcp_server.dart';
import 'package:astation_mobile/src/message_status.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/scoped_item.dart';
import 'package:astation_mobile/src/session_access.dart';
import 'package:astation_mobile/src/voice_input.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'signaling.dart';

/// A phone that hears what the test says.
class PreviewSpeech implements Speech {
  bool model = true, allowed = true;
  StreamController<int>? download;
  PreviewRecording? recording;

  @override
  int get modelBytes => 241357257;
  @override
  Future<bool> hasModel() async => model;
  @override
  Stream<int> getModel() => (download = StreamController()).stream;
  @override
  Future<bool> mayListen() async => allowed;
  @override
  Future<Recording?> listen() async =>
      allowed ? recording = PreviewRecording() : null;
}

class PreviewRecording implements Recording {
  final _sentences = StreamController<String>();
  bool stopped = false, cancelled = false;

  void say(String sentence) => _sentences.add(sentence);
  void end() => _sentences.close();

  @override
  Stream<String> get sentences => _sentences.stream;
  @override
  final level = ValueNotifier(0.0);
  @override
  Future<void> stop() async => stopped = true;
  @override
  Future<void> cancel() async => cancelled = true;
}

/// What the pages ask of the phone's native side for the CMD tab, and what a
/// test has it say.
class PreviewCommands implements CommandLink {
  final states = StreamController<CommandsState>.broadcast();
  final calls = <String>[];

  /// The question that comes when one is asked for, and what a message gets.
  CommandsState? asked;
  ({String text, String? file, String name})? sent;
  String? copied;

  @override
  Stream<CommandsState> get changes => states.stream;
  @override
  Future<void> show(AgentTarget target, String host) async =>
      calls.add('show ${target.session} on $host');
  @override
  Future<void> hide(AgentTarget target) async =>
      calls.add('hide ${target.session}');
  @override
  Future<void> type(AgentTarget target, String text, int number) async =>
      calls.add('type $number $text');
  @override
  Future<void> ask(String host, [String? session]) async {
    calls.add('ask ${session ?? host}');
    if (asked case final state?) states.add(state);
    await Future<void>.delayed(Duration.zero);
  }

  /// Why a chat's `!` command can't go, and with [confirm] what comes of it.
  String? refused;
  CommandsState? answered;
  @override
  Future<String?> askInChat(
    AgentTarget target,
    String text, {
    required String host,
    required String agent,
    required bool files,
    String? again,
  }) async {
    calls.add(
      'ask $agent on $host: $text${files ? ' with files' : ''}'
      '${again == null ? '' : ' again $again'}',
    );
    if (refused != null) return refused;
    if (asked case final state?) states.add(state);
    await Future<void>.delayed(Duration.zero);
    return null;
  }

  @override
  Future<void> confirm(
    CommandQuestion question, {
    required String host,
    required String chat,
  }) async {
    calls.add('confirm ${question.id} on $host in $chat');
    if (answered case final state?) states.add(state);
  }

  @override
  Future<void> cancel(String host) async => calls.add('cancel $host');
  @override
  Future<void> turnOff(String host) async => calls.add('off $host');
  @override
  Future<void> stop(AgentTarget target, String run) async =>
      calls.add('stop $run');
  @override
  Future<void> appeared(AgentTarget target, String run) async =>
      calls.add('appeared $run');
  @override
  Future<({String text, String? file, String name})?> message(
    AgentTarget target,
    String run,
    String before,
  ) async {
    calls.add('message $run before $before');
    return sent;
  }

  @override
  Future<String?> text(AgentTarget target, String run) async => copied;
}

/// In-memory hosts and agents for the interactive design preview and Flutter tests.
class PreviewGateway implements AstationGateway {
  @override
  Future<String> askAi(String context, AiAsk ask) async =>
      throw const GatewayFailure('ai_not_set_up', '');

  @override
  Future<TaskCheck> checkTask(
    String context,
    String task, {
    required String language,
    int? everyHours,
  }) async => throw const GatewayFailure('ai_not_set_up', '');

  @override
  Future<void> share(String text) async => shared.add(text);

  @override
  Future<bool> speak(
    String text, {
    required String language,
    required double speed,
  }) async => throw const GatewayFailure('no_voice', '');

  @override
  Future<void> stopSpeaking() async {}

  @override
  final PreviewSpeech speech = PreviewSpeech();
  @override
  final PreviewCommands commands = PreviewCommands();

  @override
  Future<String?> earlierFolder() async => null;

  /// Whether the Station has a voice, the discussions begun, what the owner
  /// did in them, and what the phone's native side says of them.
  bool voice = true;
  String? repo = 'Astation';
  Completer<void>? repoBarrier;
  final talks = <({int id, AgentTarget target, TalkAbout about})>[];
  final talkCalls = <String>[];
  final shared = <String>[];
  final talkStates = StreamController<TalkState>.broadcast();
  final awakeFor = <Object>{};

  @override
  Future<String?> talkRepo(String host, String folder) async {
    await repoBarrier?.future;
    return repo;
  }

  @override
  Future<bool> offersTalk(String context) async => voice;
  @override
  Future<void> startTalk(
    String context,
    int id,
    AgentTarget target,
    TalkAbout about, {
    required List<TalkAgent> agents,
    required TalkAsks asks,
    required String language,
  }) async {
    talkAsks = asks;
    talkAgents = agents;
    talks.add((id: id, target: target, about: about));
  }

  /// The newest discussion's, with the agents it knows.
  TalkAsks? talkAsks;
  List<TalkAgent> talkAgents = const [];
  TalkCanvas? get talkCanvas => talkAsks?.canvas(talks.last.target);
  @override
  Stream<TalkState> get talk => talkStates.stream;
  @override
  Future<void> tellTalkAgents(List<TalkAgent> agents) async =>
      talkAgents = agents;
  @override
  Future<void> switchTalk(AgentTarget target) async =>
      talkCalls.add('switch ${target.session}');
  @override
  Future<void> allowTalkChat(bool allowed) async =>
      talkCalls.add('allow $allowed');

  /// The earlier rounds the newest discussion was given, each time.
  final remembered = <List<TalkRound>>[];
  @override
  Future<void> rememberTalk(List<TalkRound> rounds) async =>
      remembered.add(rounds);
  @override
  Future<void> muteTalk(bool muted) async => talkCalls.add('mute $muted');
  @override
  Future<void> endTalk() async => talkCalls.add('end');
  @override
  Future<void> sendTalkCard() async => talkCalls.add('send');
  @override
  Future<void> editTalkCard([String? text]) async =>
      talkCalls.add(text == null ? 'edit' : 'edit $text');
  @override
  Future<void> dropTalkCard() async => talkCalls.add('drop');
  @override
  Future<void> useTalkCanvas() async => talkCalls.add('use canvas');
  @override
  Future<void> leaveOutTalkCanvas() async => talkCalls.add('leave out');
  @override
  Future<void> addTalkPeople() async => talkCalls.add('add people');
  @override
  Future<void> turnTalkLinkOff() async => talkCalls.add('link off');
  @override
  Future<void> takeOutOfTalk(int person) async =>
      talkCalls.add('take out $person');
  @override
  Future<void> hearInTalk(int? person) async =>
      talkCalls.add('hear ${person ?? 'me'}');
  @override
  Future<void> refuseTalkWish(int person) async =>
      talkCalls.add('not now $person');
  @override
  Future<void> shareTalkScreen() async => talkCalls.add('share screen');
  @override
  Future<void> stopTalkScreen() async => talkCalls.add('stop screen');
  @override
  Future<void> drawTogether() async => talkCalls.add('draw together');
  @override
  Future<void> drawAlone() async => talkCalls.add('draw alone');
  final signaling = MadeUpSignaling();
  @override
  CanvasWire canvasWire() => signaling.wire();
  @override
  Future<void> bringVoiceAIBack() async => talkCalls.add('bring back');

  /// The account's open session, why the Portal refuses, the sessions this
  /// phone began, what was asked of them, and the pictures saved.
  FoundSession? openSession;
  GatewayFailure? sessionRefusal;
  Completer<void>? sessionBarrier;
  String? lastSessionName;
  final sessions = <({int id, SessionDoor door, bool muted})>[];
  final sessionCalls = <String>[];
  final sessionStates = StreamController<SessionState>.broadcast();
  final savedPictures = <(String, Uint8List)>[];

  Future<void> _portal(String call) async {
    sessionCalls.add(call);
    await sessionBarrier?.future;
    if (sessionRefusal case final refusal?) throw refusal;
  }

  @override
  Future<FoundSession?> findSession() async {
    await _portal('find');
    return openSession;
  }

  @override
  Future<void> endFoundSession(String session) => _portal('end $session');

  @override
  Future<String?> sessionName() async => lastSessionName;
  @override
  Future<void> startSession(
    int id,
    SessionDoor door, {
    required bool muted,
  }) async => sessions.add((id: id, door: door, muted: muted));
  @override
  Stream<SessionState> get session => sessionStates.stream;
  @override
  Future<void> inSession(int id, SessionAct act) async {
    if (id != sessions.last.id) return;
    sessionCalls.add([act.method, ...act.fields.values].join(' '));
  }

  @override
  Widget sessionScreen(int person) => const ColoredBox(
    key: ValueKey('screen'),
    color: Color(0xFFFFFFFF),
    child: SizedBox.expand(),
  );
  @override
  Future<void> savePicture(String name, Uint8List picture) async =>
      savedPictures.add((name, picture));

  @override
  Future<void> keepAwake(Object use, bool on) async =>
      on ? awakeFor.add(use) : awakeFor.remove(use);

  /// What the phone's windows and the clipboard give next.
  List<PickedFile> picks = [];
  final pickedFrom = <FileSource>[];
  bool filesCopied = false;
  final droppedFiles = <String>[];

  /// The messages with files on their way in the Codex chat, and how the chat
  /// is listed when it isn't open.
  List<SendingMessage> sending = [];
  final progress = StreamController<FileProgress>.broadcast();
  final retried = <(String, bool)>[];

  @override
  Future<List<PickedFile>> pickFiles(String context, FileSource source) async {
    pickedFrom.add(source);
    return picks;
  }

  /// What the app made files of, and why it can't make another one.
  final made = <ChatFile, Uint8List>{};
  String? addRefusal;

  @override
  Future<PickedFile> addFile(
    String context,
    String name,
    Uint8List bytes,
  ) async {
    if (addRefusal case final refusal?) return (file: null, refusal: refusal);
    final file = ChatFile(
      id: 'made-${made.length + 1}',
      name: name,
      size: bytes.length,
      mediaType: name.endsWith('.png') ? 'image/png' : 'text/plain',
    );
    made[file] = bytes;
    return (file: file, refusal: null);
  }

  @override
  Future<bool> canPasteFiles() async => filesCopied;

  @override
  Future<void> dropFiles(List<String> ids) async => droppedFiles.addAll(ids);

  /// What was opened, the picture Astation shows itself, and why a file can't be.
  final openedFiles = <String>[];
  String? openedPicture;
  String? openRefusal;

  /// The phone answers once it completes.
  Completer<void>? openAnswer;

  @override
  Future<String?> openFile(String id) async {
    openedFiles.add(id);
    await openAnswer?.future;
    if (openRefusal case final why?) {
      throw GatewayFailure('file_unavailable', why);
    }
    return openedPicture;
  }

  /// The sent files that were asked for, and what becomes of each: null while
  /// its host has more of it to send.
  final askedFiles = <ChatFile>[];
  FileOutcome? fileOutcome = FileOutcome.here;
  Completer<FileOutcome>? _arrival;
  int fileStops = 0;
  final coming = StreamController<({String id, int percent})>.broadcast();

  void fileComes(int percent) =>
      coming.add((id: askedFiles.last.id, percent: percent));

  void fileEnds(FileOutcome outcome) {
    _arrival?.complete(outcome);
    _arrival = null;
  }

  @override
  Stream<({String id, int percent})> get comingFile => coming.stream;

  @override
  Future<FileOutcome> getFile(AgentTarget target, ChatFile file) async {
    fileEnds(FileOutcome.stopped);
    askedFiles.add(file);
    if (fileOutcome case final outcome?) return outcome;
    fileComes(0);
    return (_arrival = Completer()).future;
  }

  @override
  Future<void> stopFile() async {
    fileStops++;
    fileEnds(FileOutcome.stopped);
  }

  /// The kept messages the host was asked for, and the chats that sent anyway.
  final askedBack = <String>[];
  final sentAnyway = <AgentTarget>[];
  AnywayResult? anyway;

  @override
  Future<({String text, List<ChatFile> files})?> cancelFiles(
    String requestId,
  ) async {
    final message = sending.singleWhere((row) => row.requestId == requestId);
    if (message.state == SendingState.kept) {
      askedBack.add(requestId);
      return null;
    }
    if (!message.canCancel) return null;
    sending = [...sending]..remove(message);
    emit();
    return (text: message.text, files: message.files);
  }

  @override
  Future<void> retryFiles(String requestId, {bool takeover = false}) async =>
      retried.add((requestId, takeover));

  @override
  Stream<FileProgress> get fileProgress => progress.stream;

  @override
  Future<void> removeRevokedIntegration(
    WorkspaceSnapshot state,
    String integration,
    IntegrationRemoval removal,
    int id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );

  @override
  Future<void> approveIntegrationAccess(
    WorkspaceSnapshot state,
    String integration,
    String approval,
    int id, {
    required bool resume,
  }) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );
  @override
  Future<IntegrationAccessReview> reviewIntegrationAccess(
    WorkspaceSnapshot state,
    String integration, {
    required IntegrationChange change,
    String? sdkPublicKey,
    required List<String> hosts,
    required List<String> sessions,
    required List<String> groups,
    required bool markTasks,
  }) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );

  @override
  Future<IntegrationCleanup> readIntegrationRevocation(
    WorkspaceSnapshot state,
    PhoneIntegration removed,
  ) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );

  @override
  Future<IntegrationOverview> reviewIntegrations(
    String context,
    String account,
    String genesis,
  ) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );

  /// The account's groups, the hosts with a messaging key on the list, and
  /// the repos the hosts report.
  List<AccountGroup> groups = [];
  Set<String> groupKeys = {};
  List<String> seenRepos = [];

  /// Those repos' names as Git spells them, by key.
  Map<String, String> repoLabels = {};

  /// Counts the changes to the groups. A read's `revision` is this number,
  /// and a change based on another is refused as stale; a test raises it to
  /// stand for another device's change.
  int groupRevision = 0;

  /// The device check's reason for each group change, in order.
  final groupReasons = <String>[];

  /// For each group removed, whether its memory and vaults moved to Global.
  final groupRemovals = <bool>[];

  /// What the next group change fails with, as a declined check does.
  String? groupFailure;

  /// The next groups are saved while their credentials aren't changed.
  bool groupCredentialsUnchanged = false;

  /// What a read of the groups fails with.
  String? groupReadFailure;

  void _groupChange(String reason, String revision) {
    final failure = groupFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    if (revision != '$groupRevision') {
      throw const GatewayFailure(GatewayFailure.stale, 'The groups changed.');
    }
    groupReasons.add(reason);
    groupRevision++;
  }

  @override
  Future<AccountGroups> accountGroups(String context, String account) async {
    final failure = groupReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    AccountGroup.repoLabels = {...repoLabels};
    return (
      groups: [...groups],
      keys: {...groupKeys},
      repos: [...seenRepos],
      revision: '$groupRevision',
    );
  }

  /// The repo key rule as the contract words it; the apps take it from the
  /// shared core.
  @override
  Future<String?> repoKey(String remote) async {
    if (remote.contains(RegExp(r'[\p{Cc}\p{Cf}\p{Z}]', unicode: true)) ||
        remote.toLowerCase().startsWith('local:')) {
      return null;
    }
    var text = remote.replaceAllMapped(
      RegExp('[A-Z]'),
      (match) => match[0]!.toLowerCase(),
    );
    final scheme = RegExp(r'^[a-z][a-z0-9+.-]*://').firstMatch(text);
    if (scheme != null) text = text.substring(scheme.end);
    final slash = text.indexOf('/');
    var host = slash < 0 ? text : text.substring(0, slash);
    var path = slash < 0 ? '' : text.substring(slash + 1);
    // Credentials end at the last `@` before the path.
    host = host.substring(host.lastIndexOf('@') + 1);
    final colon = host.indexOf(':');
    if (colon >= 0) {
      final after = host.substring(colon + 1);
      // With no scheme `host:path` is the scp form; anything else is a port.
      if (!RegExp(r'^[0-9]*$').hasMatch(after)) {
        if (scheme != null) return null;
        path = slash < 0 ? after : '$after/$path';
      }
      host = host.substring(0, colon);
    }
    for (var before = ''; before != path;) {
      before = path;
      path = path.replaceAll(RegExp(r'^/+|/+$'), '');
      if (path.endsWith('.git')) path = path.substring(0, path.length - 4);
    }
    final key = '$host/$path';
    // A key never holds `@`, `:`, `?` or `#`.
    final held = key.contains(RegExp('[@:?#]'));
    return host.isEmpty || path.isEmpty || held ? null : key;
  }

  @override
  Future<void> setAccountGroup(
    String context,
    String account,
    AccountGroup group,
    String reason,
    String revision,
  ) async {
    _groupChange(reason, revision);
    final index = groups.indexWhere((row) => row.id == group.id);
    groups = [
      for (final (at, row) in groups.indexed) at == index ? group : row,
      if (index < 0) group,
    ];
    // The group keeps its repos as they were sent.
    repoLabels = {
      ...repoLabels,
      for (final repo in group.repos) repo: AccountGroup.label(repo),
    };
    if (groupCredentialsUnchanged) {
      throw const GatewayFailure(
        GatewayFailure.credentialsUnchanged,
        'The group was saved. The credentials weren’t changed.',
      );
    }
  }

  @override
  Future<void> removeAccountGroup(
    String context,
    String account,
    String group,
    String reason,
    String revision, {
    required bool moveToGlobal,
  }) async {
    _groupChange(reason, revision);
    groupRemovals.add(moveToGlobal);
    groups = [
      for (final row in groups)
        if (row.id != group) row,
    ];
  }

  /// The account's connections, as last saved.
  List<AccountConnection> connections = [];

  /// The list of names handed over with the last save.
  Map<String, Object?>? connectionNames;

  /// Counts the saves of the connections, as [groupRevision] does the
  /// group changes.
  int connectionRevision = 0;

  /// The device check's reason for each connection save, in order.
  final connectionReasons = <String>[];

  /// What the next connection save fails with, as a declined check does.
  String? connectionFailure;

  /// What a read of the connections fails with.
  String? connectionReadFailure;

  @override
  Future<AccountConnections> accountConnections(
    String context,
    String account,
  ) async {
    final failure = connectionReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    _readable();
    return (connections: [...connections], revision: '$connectionRevision');
  }

  @override
  Future<void> saveAccountConnections(
    String context,
    String account,
    List<AccountConnection> connections,
    ConnectionNames names,
    String reason,
    String revision,
  ) async {
    final failure = connectionFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    if (revision != '$connectionRevision') {
      throw const GatewayFailure(
        GatewayFailure.stale,
        'The connections changed.',
      );
    }
    connectionReasons.add(reason);
    connectionRevision++;
    // A service has one default, so a named value's gives way.
    final services = [
      for (final row in names.defaults)
        if (row['group_id'] == null) row['service'] as String,
    ];
    scoped = [
      for (final row in scoped)
        row.isDefault &&
                services.any((service) => sameService(service, row.service!))
            ? row.copyWith(isDefault: false)
            : row,
    ];
    this.connections = [...connections];
    connectionNames = names.toJson();
  }

  /// What agents are told, as last saved, and each save's list.
  AgentTools tools = const AgentTools(revision: '0');
  final toolSaves = <List<AgentTool>>[];

  /// What the next save of the tools or of a server fails with.
  GatewayFailure? toolFailure, serverFailure;

  @override
  Future<AgentTools> agentTools(String context, String account) async {
    _readable();
    return tools;
  }

  @override
  Future<void> saveAgentTools(
    String context,
    String account,
    List<AgentTool> entries,
    String revision,
  ) async {
    toolSaves.add(entries);
    if (toolFailure case final failure?) throw failure;
    _newest(revision, tools.revision);
    tools = AgentTools(
      revision: '${toolSaves.length}',
      version: tools.version + 1,
      entries: entries,
      hosts: tools.hosts,
    );
  }

  /// The MCP servers, as last saved, and each change as it is sent. They have
  /// one revision with the connections.
  List<McpServer> servers = [];
  final serverChanges = <(String, Map<String, Object?>)>[];

  /// What a read of the servers fails with, and what pasted JSON holds.
  String? serverReadFailure;
  PastedServers pasted = (servers: const [], refusal: null);
  final pastedTexts = <String>[];

  static void _newest(String revision, String newest) {
    if (revision == newest) return;
    throw const GatewayFailure(GatewayFailure.stale, 'It changed.');
  }

  void _changeServers(
    String change,
    Map<String, Object?> sent,
    String revision,
    List<McpServer> Function() next,
  ) {
    serverChanges.add((change, sent));
    if (serverFailure case final failure?) throw failure;
    _newest(revision, '$connectionRevision');
    connectionRevision++;
    servers = next();
  }

  @override
  Future<McpServers> mcpServers(String context, String account) async {
    if (serverReadFailure case final failure?) {
      throw GatewayFailure('preview', failure);
    }
    _readable();
    return (servers: [...servers], revision: '$connectionRevision');
  }

  @override
  Future<void> saveMcpServer(
    String context,
    String account,
    McpServer server,
    String revision, {
    List<McpKeyEdit>? keys,
  }) async => _changeServers('save', server.toJson(keys), revision, () {
    final saved = McpServer(
      ref: 'MCP:${server.name}',
      name: server.name,
      on: server.on,
      places: server.places,
      url: server.url,
      command: server.command,
      args: server.args,
      keys: [
        ...?keys?.map((edit) => edit.key),
        if (keys == null) ...server.keys,
      ],
    );
    return [
      for (final row in servers) row.ref == server.ref ? saved : row,
      if (server.ref == null) saved,
    ];
  });

  @override
  Future<void> changeMcpKey(
    String context,
    String account,
    McpServer server,
    McpKeyEdit key,
    String revision,
  ) async => _changeServers(
    'key',
    {'ref': server.ref, ...key.toJson()},
    revision,
    () => servers,
  );

  @override
  Future<void> deleteMcpServer(
    String context,
    String account,
    McpServer server,
    String revision,
  ) async => _changeServers(
    'delete',
    {'ref': server.ref},
    revision,
    () => [
      for (final row in servers)
        if (row.ref != server.ref) row,
    ],
  );

  @override
  Future<PastedServers> readMcpSettings(String text) async {
    pastedTexts.add(text);
    return pasted;
  }

  /// The account's credentials, facts and vaults, as last saved.
  List<ScopedItem> scoped = [];

  /// Each change to them, in order, and the device check's reason for it:
  /// null for a fact or a vault.
  final scopedChanges = <ScopedChange>[];
  final scopedReasons = <String?>[];

  /// What the next change to them fails with, as a declined check does.
  String? scopedFailure;

  /// What a read of them fails with.
  String? scopedReadFailure;

  @override
  Future<ScopedItemsAnswer> scopedItems(
    String context,
    String account,
    ScopedKind kind,
  ) async {
    final failure = scopedReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    if (kind == ScopedKind.credential) _readable();
    return (
      items: [
        for (final item in scoped)
          if (item.kind == kind) item,
      ],
      unfinished: unfinished && kind == ScopedKind.credential,
    );
  }

  /// No device can open the saved credentials any more.
  bool credentialsLost = false;

  /// What starting over fails with, as a declined check does.
  String? startOverFailure;

  void _readable() {
    if (credentialsLost) {
      throw const GatewayFailure(GatewayFailure.credentialsLost, 'Lost.');
    }
  }

  @override
  Future<void> startCredentialsOver(String context, String account) async {
    final failure = startOverFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    credentialsLost = false;
    scoped = [
      for (final item in scoped)
        if (item.kind != ScopedKind.credential) item,
    ];
    connections = [
      for (final connection in connections) connection.see(const {}),
    ];
    connectionRevision++;
  }

  /// A change to the hosts or groups hasn't fully reached the credentials.
  bool unfinished = false;

  /// What finishing it fails with, as a declined check does.
  String? finishFailure;

  @override
  Future<void> finishCredentials(String context, String account) async {
    final failure = finishFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    unfinished = false;
  }

  @override
  Future<void> saveScopedItem(
    String context,
    String account,
    ScopedChange change,
    String? reason,
  ) async {
    final failure = scopedFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    scopedChanges.add(change);
    scopedReasons.add(reason);
    final item = change.item, added = 'new-${scopedChanges.length}';
    scoped = switch (change.op) {
      ScopedOp.add => [...scoped, item.copyWith(id: added)],
      // Only its value changes, which the list doesn't hold.
      ScopedOp.changeValue => scoped,
      ScopedOp.move => [
        for (final row in scoped)
          row.id == item.id ? row.copyWith(scope: change.to) : row,
      ],
      ScopedOp.copy => [
        ...scoped,
        item.copyWith(id: added, scope: change.to, isDefault: false),
      ],
      ScopedOp.makeDefault => [
        for (final row in scoped)
          row.service != null && sameService(row.service!, item.service!)
              ? row.copyWith(isDefault: row.id == item.id)
              : row,
      ],
      ScopedOp.delete => [
        for (final row in scoped)
          if (row.id != item.id) row,
      ],
    };
    // A service has one default, so a connection's gives way.
    if (change.op == ScopedOp.makeDefault) {
      connections = [
        for (final connection in connections)
          sameService(connection.service, item.service!)
              ? connection.makeDefault(null)
              : connection,
      ];
      connectionRevision++;
    }
  }

  /// What a host answers to a read of a group's activity, by
  /// "host after". Any other read answers an empty last page.
  final activityPages = <String, ActivityAnswer>{};

  /// What a read fails with, by "host after" too.
  final activityFailures = <String, GatewayFailure>{};

  /// Each read, in order, as "host group after".
  final activityReads = <String>[];

  /// Each decision sent, in order.
  final workRequests = <(String host, String id, WorkRequest request)>[];

  /// What the next decision fails with.
  String? workFailure;

  @override
  Future<ActivityAnswer> groupActivity(
    String context,
    String account,
    String host,
    String group,
    int after,
  ) async {
    activityReads.add('$host $group $after');
    final failure = activityFailures['$host $after'];
    if (failure != null) throw failure;
    return activityPages['$host $after'] ??
        (entries: const <ActivityEntry>[], next: after, more: false);
  }

  @override
  Future<void> sendWorkRequest(
    String context,
    String account,
    String host,
    String id,
    WorkRequest request,
  ) async {
    final failure = workFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    workRequests.add((host, id, request));
  }

  /// What agents wait for, oldest first.
  List<AgentRequest> openRequests = [];

  /// Each answer, in order, with the device check's reason: null for a
  /// denial.
  final requestAnswers = <({String id, AgentAnswer answer, String? reason})>[];

  /// Each reply, in order.
  final requestReplies = <({String id, String text})>[];

  /// What the host says of the next answer.
  AgentAnswerOutcome requestOutcome = AgentAnswerOutcome.recorded;

  /// What the next read, answer or reply fails with, as a declined check
  /// does.
  String? requestFailure;

  void _requestCall() {
    final failure = requestFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
  }

  void _requestClosed(AgentRequest request) => openRequests = [
    for (final row in openRequests)
      if (row.id != request.id) row,
  ];

  @override
  Future<List<AgentRequest>> agentRequests(
    String context,
    String account,
  ) async {
    _requestCall();
    return [...openRequests];
  }

  @override
  Future<AgentAnswerOutcome> answerAgentRequest(
    String context,
    String account,
    AgentRequest request,
    AgentAnswer answer,
    String? reason,
  ) async {
    _requestCall();
    requestAnswers.add((id: request.id, answer: answer, reason: reason));
    _requestClosed(request);
    // An approval for this session gives the asking agent its row.
    if (answer == AgentAnswer.session &&
        requestOutcome == AgentAnswerOutcome.recorded) {
      forOneSession = [
        ...forOneSession,
        SessionAccess(
          id: request.id,
          name: request.ref,
          host: request.host,
          agent: request.agent,
        ),
      ];
    }
    return requestOutcome;
  }

  @override
  Future<void> replyToAgentRequest(
    String context,
    String account,
    AgentRequest request,
    String text,
  ) async {
    _requestCall();
    requestReplies.add((id: request.id, text: text));
    _requestClosed(request);
  }

  /// What agents have for one session, oldest first.
  List<SessionAccess> forOneSession = [];

  /// Each one removed, in order.
  final sessionRemovals = <String>[];

  /// What the next removal fails with.
  String? sessionFailure;

  /// What a read of them fails with.
  String? sessionReadFailure;

  @override
  Future<List<SessionAccess>> sessionAccesses(
    String context,
    String account,
  ) async {
    final failure = sessionReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    return [...forOneSession];
  }

  @override
  Future<void> removeSessionAccess(
    String context,
    String account,
    SessionAccess access,
  ) async {
    final failure = sessionFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    sessionRemovals.add(access.id);
    forOneSession = [
      for (final row in forOneSession)
        if (row.id != access.id) row,
    ];
  }

  /// Each host's lock, by its ID. A host with none has reported nothing.
  Map<String, HostLock> hostLocks = {};

  /// Each change to a lock, in order, with the device check's reason: null
  /// where there is no check.
  final lockChanges = <({String host, String change, String? reason})>[];

  /// What the next change to a lock fails with, as a declined check does.
  String? lockFailure;

  /// What a read of a lock fails with.
  String? lockReadFailure;

  void _lockChange(
    String host,
    String change,
    String? reason,
    HostLock Function(HostLock lock) next,
  ) {
    final failure = lockFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    lockChanges.add((host: host, change: change, reason: reason));
    hostLocks[host] = next(hostLocks[host] ?? const HostLock());
  }

  /// The host's next report, with no request left open. A host that has
  /// reported nothing isn't there to change.
  HostLock _reports(
    HostLock lock,
    HostLockMode state,
    HostLockCause cause, [
    List<HostLockSession> sessions = const [],
  ]) => lock.state == null
      ? lock
      : HostLock(
          state: HostLockState(
            state: state,
            since: clock,
            cause: cause,
            sessions: sessions,
          ),
          automatic: lock.automatic,
        );

  @override
  Future<HostLock> hostLock(String context, String account, String host) async {
    final failure = lockReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    return hostLocks[host] ?? const HostLock();
  }

  @override
  Future<void> lockHost(String context, String account, String host) async =>
      _lockChange(
        host,
        'lock',
        null,
        (lock) => _reports(lock, HostLockMode.locked, HostLockCause.manager),
      );

  @override
  Future<void> unlockHost(
    String context,
    String account,
    String host,
    String? session,
    String reason,
  ) async => _lockChange(
    host,
    session == null ? 'unlock' : 'unlock $session',
    reason,
    (lock) {
      if (session == null) {
        return _reports(lock, HostLockMode.unlocked, HostLockCause.grant);
      }
      final asking = lock.request?.session;
      return _reports(lock, HostLockMode.session, HostLockCause.grant, [
        asking?.id == session
            ? asking!
            : HostLockSession(id: session, name: session),
      ]);
    },
  );

  @override
  Future<void> denyHostUnlock(
    String context,
    String account,
    String host,
    String request,
  ) async => _lockChange(host, 'deny $request', null, (lock) => lock.answered);

  @override
  Future<void> endHostSessions(
    String context,
    String account,
    String host,
  ) async => _lockChange(
    host,
    'end',
    null,
    (lock) => _reports(lock, HostLockMode.locked, HostLockCause.sessionEnd),
  );

  @override
  Future<void> setAutomaticUnlock(
    String context,
    String account,
    String host,
    bool on,
    String reason,
  ) async => _lockChange(
    host,
    'automatic ${on ? 'on' : 'off'}',
    reason,
    (lock) => HostLock(state: lock.state, automatic: on, request: lock.request),
  );

  @override
  Future<void> cancelIntegrationChange(String context, int id) async {}
  PreviewGateway({this.signedIn = false, DateTime? clock})
    : clock = clock ?? DateTime.now();

  final DateTime clock;
  final _changes = StreamController<WorkspaceSnapshot>.broadcast();
  bool signedIn;
  bool foreground = true;

  /// The newest entry of the device list.
  String listHead = '2' * 64;
  bool genieOnline = true;
  DeviceAccess access = DeviceAccess.control;
  int revision = 0;
  int generation = 0;
  int commandCount = 0;
  ServerEnvironment environment = ServerEnvironment.development;
  final _stations = <ServerEnvironment, String>{};
  final Set<String> answered = {};
  final List<SessionRule> rules = [];
  final Map<AgentTarget, List<ChatMessage>> sent = {};
  final Map<String, AgentSummary> _launches = {};
  final Map<String, LaunchReceipt> _receipts = {};
  final Map<String, _SignInLaunch> _signIns = {};
  String? lastDecision;
  String? lastRule;
  String? lastMessage;
  List<AskAnswer>? lastAnswers;

  /// Claude's question or plan, the only card then.
  ApprovalRequest? askCard;

  /// What the host makes of an answer to it.
  Future<CommandResult> Function()? onAnswer;

  /// This phone may write to Claude.
  bool writes = true, codexControl = true;
  Uri? lastExternal;

  /// What stands above Codex's messages, and the older ones already loaded.
  EarlierMessages earlier = EarlierMessages.none;
  List<ChatMessage> older = [];

  /// Codex's chat has only the messages of [sent].
  bool onlySent = false;

  /// The chat with Codex has only a part of its messages yet.
  bool codexLoading = false;
  int earlierAsks = 0;
  Uri? lastSignIn;
  Completer<CommandResult>? commandBarrier;
  Completer<void>? sendBarrier;

  List<LaunchProfile> profiles = const [
    LaunchProfile(
      host: 'genie-preview',
      id: 'codex',
      name: 'Codex',
      provider: 'Codex',
      revision: 1,
    ),
    LaunchProfile(
      host: 'genie-preview',
      id: 'claude',
      name: 'Claude',
      provider: 'Claude',
      revision: 1,
      auth: ['oauth', 'env'],
      model: 'sonnet',
      models: ['sonnet', 'opus'],
    ),
  ];
  String claudeModel = 'sonnet';

  /// Further running agents, each with an empty chat.
  List<AgentSummary> moreAgents = const [];
  AgentActivity claudeActivity = AgentActivity.waiting;
  AgentActivity codexActivity = AgentActivity.ready;

  /// What the Codex chat offers for tasks, and the tasks it lists.
  bool canSendTask = false;
  String? taskNotice;
  List<AgentTask> tasks = [];
  final sentTasks = <(String, Duration)>[];
  final removedTasks = <String>[];

  /// What the next task fails with.
  String? taskFailure;

  /// The tasks Genie repeats, their whole texts and last runs by ID, and what
  /// was asked about them.
  List<Schedule> schedules = [];
  bool schedulesRead = true, canSchedule = false;
  final scheduleDetails = <String, ScheduleDetail>{};
  final readSchedules = <String>[];
  final startedSchedules =
      <({String text, Duration run, ScheduleTiming timing})>[];
  final changedSchedules =
      <
        ({
          String id,
          int rev,
          String text,
          Duration run,
          ScheduleTiming? timing,
        })
      >[];
  final scheduleActs = <(String, int, ScheduleAct)>[];

  /// What the next request about a schedule fails with, and what happens on
  /// the host meanwhile.
  GatewayFailure? scheduleFailure;
  VoidCallback? onScheduleRequest;

  /// A task for the Codex chat that runs every 4 hours from January 1 to 31,
  /// 2027, as it stands on the 7th at 9:41 AM.
  static Schedule repeated(
    String id, {
    String text =
        'Check that last night’s tests passed. If one failed, find out why '
        'and write me a short report. Change nothing.',
    int rev = 3,
    String? session = 'codex-preview',
    Duration every = const Duration(hours: 4),
    Duration length = const Duration(days: 30),
    DateTime? startsAt,
    DateTime? endsAt,
    ScheduleState state = ScheduleState.active,
    bool senderRemoved = false,
    bool asksRenewal = false,
    bool mayRenew = false,
    DateTime? nextAt,
    ScheduleDue? waits,
    (int done, int failed, int missed) runs = (34, 1, 2),
    ScheduleRun? last,
    ScheduleDue? lastMissed,
    DateTime? endedAt,
    String? endedBy,
  }) => Schedule(
    id: id,
    rev: rev,
    provider: 'claude',
    folder: 'Vox',
    session: session,
    text: text,
    every: every,
    length: length,
    run: const Duration(hours: 1),
    startsAt: startsAt ?? DateTime(2027, 1, 1, 9),
    endsAt: endsAt ?? DateTime(2027, 1, 31, 9),
    state: state,
    senderRemoved: senderRemoved,
    asksRenewal: asksRenewal,
    mayRenew: mayRenew,
    nextAt: state == ScheduleState.active && waits == null
        ? nextAt ?? DateTime(2027, 1, 7, 13)
        : null,
    waits: waits,
    done: runs.$1,
    failed: runs.$2,
    missed: runs.$3,
    last: last,
    lastMissed: lastMissed,
    endedAt: state == ScheduleState.ended
        ? endedAt ?? endsAt ?? DateTime(2027, 1, 31, 9)
        : null,
    endedBy: endedBy,
  );

  /// A run that was due at [dueAt] and last changed at [at].
  static ScheduleRun run(
    String id,
    MessageStatus status, {
    required DateTime dueAt,
    DateTime? at,
    String? reason,
    String? answer,
  }) => ScheduleRun(
    task(id, status, reason: reason, createdAt: dueAt).entry,
    at: at ?? dueAt,
    answer: answer,
  );

  void _scheduleAsked() {
    onScheduleRequest?.call();
    final failure = scheduleFailure;
    scheduleFailure = null;
    if (failure != null) throw failure;
  }

  @override
  Future<ScheduleDetail> schedule(
    String context,
    String account,
    String host,
    String id,
  ) async {
    readSchedules.add(id);
    return scheduleDetails[id] ??
        (throw const GatewayFailure('host_offline', 'Not connected.'));
  }

  @override
  Future<void> startSchedule(
    String context,
    AgentTarget target,
    String text, {
    required Duration run,
    required ScheduleTiming timing,
  }) async {
    _scheduleAsked();
    startedSchedules.add((text: text, run: run, timing: timing));
  }

  @override
  Future<void> changeSchedule(
    String context,
    String account,
    String host,
    Schedule schedule,
    String text, {
    required Duration run,
    ScheduleTiming? timing,
  }) async {
    _scheduleAsked();
    changedSchedules.add((
      id: schedule.id,
      rev: schedule.rev,
      text: text,
      run: run,
      timing: timing,
    ));
  }

  @override
  Future<void> actOnSchedule(
    String context,
    String account,
    String host,
    Schedule schedule,
    ScheduleAct act,
  ) async {
    _scheduleAsked();
    scheduleActs.add((schedule.id, schedule.rev, act));
  }

  /// A task for the Codex chat as Genie lists it, from the Mac unless told
  /// otherwise.
  static AgentTask task(
    String id,
    MessageStatus status, {
    String? reason,
    int n = 1,
    String from = 'member:mac',
    String? prompt,
    bool mine = false,
    DateTime? createdAt,
  }) => AgentTask(
    ActivityEntry(
      id: id,
      kind: MessageKind.task,
      from: from,
      host: codex.host,
      status: status,
      reason: reason,
      n: n,
      createdAt: createdAt ?? DateTime.now(),
    ),
    prompt: prompt,
    mine: mine,
  );
  bool claudeSignInNeeded = false;

  /// Start goes through `opening` until the next query.
  bool openingStep = false;

  /// A Codex device sign-in completes on the next query.
  bool deviceConfirmed = false;

  /// Every launch fails its sign-in check with this refusal.
  String? launchRefusal;

  /// A failed launch's host detail (workspaces Stage 2), for the next launch.
  String? launchFailureDetail;
  String? lastAuth;
  String? lastModel;
  String? lastGroup;
  String? lastSignInKind;
  String? lastSignInCode;
  String? lastSetModel;
  int signInCancels = 0;

  /// Holds each launch check until completed, then answers with the launch
  /// as it was when asked: an old reply arriving late.
  Completer<void>? queryGate;

  /// Whether the host summary carries the latest launch, as the native
  /// journal does once it has caught up.
  bool journalLaunch = true;

  /// Like the native apps, carry only these chats' messages (null: all).
  Set<AgentTarget>? openChats;

  /// Whether agent rows carry the host's own preview line.
  bool hostPreviews = true;

  /// The Codex session has ended and left the host's list.
  bool codexEnded = false;

  /// More paired hosts, after Genie and Studio.
  List<HostSummary> extraHosts = const [];
  HostLoad? load;

  /// Moves when the phone says a host's lock may have changed.
  int lockRevision = 0;
  List<HostRemovalOffer> hostRemovals = const [];
  List<CustodyNotice> custodyNotices = const [];

  /// Chats this phone saved, as the native store lists them.
  List<RecentChat> savedChats = const [];
  bool genieConnecting = false;

  /// Genie's status while neither connected nor connecting; null while
  /// Station hasn't said whether it reaches Genie.
  HostStatus? genieAway = HostStatus.available;

  /// Like the native apps, list nothing of Genie but messages on their way.
  bool away = false;
  bool get _listed => signedIn && !away;

  /// The connection to Genie ends.
  void drop([HostStatus? status = HostStatus.offline]) {
    away = true;
    genieOnline = false;
    genieAway = status;
    emit();
  }

  /// Genie is connected again.
  void back() {
    away = genieConnecting = false;
    genieOnline = true;
    emit();
  }

  /// Offers Pair host, and counts the requests.
  bool hostPairing = false;

  /// Pair host is open over the app.
  bool nativeScreen = false;
  int pairRequests = 0;

  /// connectHost records the host, then throws this.
  Object? connectFailure;

  static const codex = AgentTarget(
    account: 'preview-account',
    host: 'genie-preview',
    trustGeneration: 1,
    session: 'codex-preview',
    processGeneration: 'process-codex-1',
  );
  static const claude = AgentTarget(
    account: 'preview-account',
    host: 'genie-preview',
    trustGeneration: 1,
    session: 'claude-preview',
    processGeneration: 'process-claude-1',
  );

  WorkspaceSnapshot state() => WorkspaceSnapshot(
    groupsFolded: groupsFolded,
    context: 'preview-$generation',
    revision: revision,
    environment: environment,
    station: _stations[environment] ?? environment.station,
    canChangeEnvironment: true,
    account: signedIn
        ? const AccountSummary(id: 'preview-account', name: 'Brent Guo')
        : null,
    access: signedIn ? access : DeviceAccess.notEnrolled,
    deviceName: deviceName ?? 'Preview phone',
    hostPairingAvailable: signedIn && hostPairing,
    nativeScreen: nativeScreen,
    deviceId: 'preview-device',
    savedChats: signedIn ? savedChats : const [],
    deviceListGenesis: signedIn ? '1' * 64 : null,
    deviceListHead: signedIn ? listHead : null,
    loginAvailable: true,
    preview: true,
    hosts: !signedIn
        ? const []
        : [
            HostSummary(
              id: 'genie-preview',
              name: 'Genie',
              platform: 'Linux',
              status: genieConnecting
                  ? HostStatus.connecting
                  : genieOnline
                  ? HostStatus.connected
                  : genieAway,
              trustGeneration: 1,
              workspaceLaunchAvailable: true,
              load: genieOnline ? load : null,
              schedules: schedules,
              schedulesRead: schedulesRead,
              canSchedule: canSchedule && genieOnline && !genieConnecting,
              attachment: 'preview-attachment',
              lastLaunch: access == DeviceAccess.control && journalLaunch
                  ? _receipts.values.lastOrNull
                  : null,
            ),
            const HostSummary(
              id: 'studio-preview',
              name: 'Studio',
              platform: 'macOS',
              status: HostStatus.offline,
              trustGeneration: 1,
            ),
            ...extraHosts,
          ],
    agents: !_listed
        ? const []
        : [
            if (!codexEnded)
              AgentSummary(
                target: codex,
                name: 'Astation mobile',
                provider: 'Codex',
                activity: codexActivity,
                lifecycle: AgentLifecycle.running,
                updatedAt: clock.subtract(const Duration(minutes: 2)),
                preview: hostPreviews
                    ? 'The layout is in place. Ready to run the mobile tests.'
                    : '',
                connected: true,
                canControl: codexControl,
              ),
            AgentSummary(
              target: claude,
              name: 'Relay reliability',
              provider: 'Claude',
              activity: claudeActivity,
              lifecycle: AgentLifecycle.running,
              updatedAt: clock.subtract(const Duration(minutes: 9)),
              preview: hostPreviews
                  ? 'I need your approval to run the test suite.'
                  : '',
              connected: true,
              canControl: writes,
              model: claudeModel,
              models: const ['sonnet', 'opus'],
              signInNeeded: claudeSignInNeeded,
            ),
            ..._launches.values,
            ...moreAgents,
          ],
    profiles: !_listed ? const [] : profiles,
    approvals: !_listed
        ? const []
        : askCard != null
        ? [askCard!]
        : [
            ApprovalRequest(
              id: 'approval-test',
              reviewId: 'preview-test',
              canAnswer: true,
              target: claude,
              summary: 'Run the relay test suite',
              command: 'cargo test --bin station-relay-server',
              expiresAt: clock.add(const Duration(hours: 2)),
              state: answered.contains('approval-test')
                  ? ApprovalState.answered
                  : ApprovalState.pending,
              closeReason: answered.contains('approval-test')
                  ? 'Answered on this preview device'
                  : null,
              rules: const [
                ApprovalRule(
                  id: 'rule-test',
                  label: 'cargo test --bin station-relay-server',
                  scope: 'session',
                ),
              ],
            ),
            ApprovalRequest(
              id: 'approval-docs',
              reviewId: 'preview-docs',
              canAnswer: true,
              target: codex,
              summary: 'Read the project documentation',
              command: 'cat README.md',
              expiresAt: clock.add(const Duration(hours: 2)),
              state: answered.contains('approval-docs')
                  ? ApprovalState.answered
                  : ApprovalState.pending,
            ),
          ],
    conversations: !_listed
        ? [
            if (signedIn && sending.isNotEmpty)
              Conversation(target: codex, loading: true, sending: sending),
          ]
        : [
            if (!codexEnded && (openChats?.contains(codex) ?? true))
              Conversation(
                target: codex,
                loading: codexLoading,
                canSendTask: canSendTask,
                taskNotice: taskNotice,
                tasks: tasks,
                earlier: earlier,
                sending: sending,
                messages: [
                  ...older,
                  if (!onlySent)
                    ChatMessage(
                      id: 'codex-1',
                      role: MessageRole.user,
                      markdown: 'How does the mobile foundation look?',
                      createdAt: clock.subtract(const Duration(minutes: 3)),
                    ),
                  if (!onlySent)
                    ChatMessage(
                      id: 'codex-2',
                      role: MessageRole.assistant,
                      markdown:
                          'The layout is in place. **Here is what I would build next.**\n\n'
                          '1. Keep the phone composer within reach.\n2. Put approvals beside their exact conversation.\n'
                          '3. Preserve drafts when you switch agents.\n\n'
                          '```dart\nawait client.refresh();\n```\n\n'
                          'See the [Astation project](https://github.com/Agora-Build/Astation).',
                      createdAt: clock.subtract(const Duration(minutes: 2)),
                      tools: const [
                        ToolActivity(
                          title: 'Reviewed the mobile layout',
                          detail: 'Phone, tablet and separating hinges.',
                        ),
                      ],
                    ),
                  ...?sent[codex],
                ],
              ),
            if (openChats?.contains(claude) ?? true)
              Conversation(
                target: claude,
                messages: [
                  ChatMessage(
                    id: 'claude-1',
                    role: MessageRole.assistant,
                    markdown: 'The relay changes are ready. I need your approval to run the test suite.',
                    createdAt: clock.subtract(const Duration(minutes: 9)),
                  ),
                  ...?sent[claude],
                ],
              ),
            for (final agent in [..._launches.values, ...moreAgents])
              if (openChats?.contains(agent.target) ?? true)
                Conversation(
                  target: agent.target,
                  messages: sent[agent.target] ?? const [],
                ),
          ],
    rules: _listed ? List.unmodifiable(rules) : const [],
    lockRevision: lockRevision,
    hostRemovals: signedIn ? hostRemovals : const [],
    custodyNotices: signedIn ? custodyNotices : const [],
  );

  void emit() {
    revision++;
    _changes.add(state());
  }

  Future<void> dispose() async {
    await progress.close();
    await coming.close();
    await _changes.close();
  }

  @override
  Stream<WorkspaceSnapshot> get changes => _changes.stream;
  @override
  Future<WorkspaceSnapshot> readState() async => state();

  /// The development launch's `--astation-open` target, taken once.
  String? openTarget;
  @override
  Future<String?> takeOpenTarget() async {
    final target = openTarget;
    openTarget = null;
    return target;
  }

  @override
  Future<void> signIn({bool chooseAccount = false}) async {
    signedIn = true;
    generation++;
    emit();
  }

  @override
  Future<void> signOut() async {
    signedIn = false;
    sent.clear();
    _launches.clear();
    _receipts.clear();
    _signIns.clear();
    generation++;
    emit();
  }

  @override
  Future<void> selectEnvironment(ServerEnvironment value) async {
    environment = value;
    await signOut();
  }

  @override
  Future<void> selectStation(String context, String station) async {
    if (context != state().context || station == state().station) return;
    _stations[environment] = station;
    await signOut();
  }

  @override
  Future<void> refresh() async => emit();
  @override
  Future<void> finishSetup(String context, String account) async =>
      setupsFinished++;
  int setupsFinished = 0;
  @override
  Future<void> setForeground(bool value) async {
    foreground = value;
  }

  @override
  Future<String?> pairHost(String context) async {
    pairRequests++;
    throw const GatewayFailure('preview', 'Pairing requires the native app.');
  }

  @override
  Future<DeviceVerifierCheck> beginVerifierCheck(
    String context,
    String account,
  ) async => const DeviceVerifierCheck(
    'preview-check',
    'preview-device',
    'app',
    'preview-process',
    1,
  );
  @override
  Future<int> pollVerifierCheck(
    String context,
    String account,
    String id,
  ) async => 0;
  @override
  Future<void> endVerifierCheck(String id) async {}
  @override
  Future<void> showRecoveryKit(
    String context,
    String account,
    String genesis,
  ) async => throw const GatewayFailure(
    'preview',
    'Open the Recovery Kit on its trusted manager.',
  );
  @override
  Future<void> showEncryptionRecoveryKey(
    String context,
    String account,
    String genesis,
    String kid,
  ) async => throw const GatewayFailure(
    'preview',
    'Open the encryption recovery key on its trusted manager.',
  );
  @override
  Future<void> requestManagerAccess(String context, String account) async =>
      throw const GatewayFailure(
        'preview',
        'Manager requests need an enrolled device.',
      );
  @override
  Future<void> takeManagerKeys(String context, String account) async {}

  @override
  Future<void> reviewManagerRequests(
    String context,
    String account, {
    required String request,
  }) async => throw const GatewayFailure(
    'preview',
    'Manager requests need an enrolled manager.',
  );

  @override
  Future<void> inviteDevice(String context, String account) async =>
      throw const GatewayFailure(
        'preview',
        'Open Devices and Security on a manager.',
      );
  @override
  Future<void> changeDeviceRole(
    String context,
    String account,
    TrustedDevice device, {
    required bool control,
  }) async => throw const GatewayFailure(
    'preview',
    'Changing device access requires a trusted manager.',
  );
  @override
  Future<ManagerOfferProgress> offerManagerAccess(
    String context,
    String account,
    TrustedDevice device,
  ) async => throw const GatewayFailure(
    'preview',
    'Offering manager access requires a trusted manager.',
  );
  @override
  Future<ManagerOfferProgress> checkManagerOffer(
    String context,
    String account,
  ) async => const ManagerOfferProgress(ManagerOfferState.none);
  @override
  Future<ManagerOfferProgress> withdrawManagerOffer(
    String context,
    String account,
  ) async => const ManagerOfferProgress(ManagerOfferState.none);
  @override
  Future<void> removeTrustedDevice(
    String context,
    String account,
    TrustedDevice device,
  ) async => throw const GatewayFailure(
    'preview',
    'Removing a device requires a trusted manager.',
  );
  @override
  Future<void> removeHost(
    String context,
    String account,
    String genesis,
    String head,
    String host,
    int trust,
  ) async => throw const GatewayFailure(
    'preview',
    'Removing a host requires a trusted manager.',
  );
  @override
  Future<void> decideRecovery(
    String context,
    String account,
    DeviceRecoveryRequest request,
    bool allow,
  ) async => throw const GatewayFailure(
    'preview',
    'Recovery decisions require the enrolled manager.',
  );
  final custodyCalls = <String>[];
  @override
  Future<void> retryHostRemoval(String context, String host) async =>
      custodyCalls.add('retry $host');
  @override
  Future<void> cancelHostRemoval(String context, String host) async =>
      custodyCalls.add('cancel $host');
  @override
  Future<void> dismissHostRemoval(String context, String host) async =>
      custodyCalls.add('later $host');
  @override
  Future<void> dismissCustodyNotice(String context, String id) async =>
      custodyCalls.add('dismiss $id');
  @override
  Future<void> changeAccountKey(String context, String account) async =>
      custodyCalls.add('changeKey');
  @override
  Future<void> deleteUnreadableRows(
    String context,
    String kid,
    int count,
  ) async => custodyCalls.add('deleteRows $kid $count');

  @override
  Future<String> sendTask(
    String context,
    AgentTarget target,
    String text, {
    required Duration deadline,
  }) async {
    final failure = taskFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    sentTasks.add((text, deadline));
    final id = 'task-${sentTasks.length}';
    tasks = [
      task(id, MessageStatus.sent, n: 0, prompt: text, mine: true),
      ...tasks,
    ];
    emit();
    return id;
  }

  @override
  Future<void> removeTask(
    String context,
    AgentTarget target,
    String taskId,
  ) async {
    removedTasks.add(taskId);
    tasks = [...tasks.where((task) => task.id != taskId)];
    emit();
  }

  int forgetCalls = 0;
  String? deviceName;

  bool groupsFolded = false;

  @override
  Future<void> foldGroups(bool folded) async {
    groupsFolded = folded;
    emit();
  }

  @override
  Future<void> renameDevice(String context, String name) async {
    if (name.contains('\t')) {
      throw const GatewayFailure('invalid_name', 'Use up to 64 characters.');
    }
    deviceName = name.trim().isEmpty ? null : name.trim();
    emit();
  }

  @override
  Future<void> forgetRemovedDevice(String context, String account) async {
    forgetCalls++;
    access = DeviceAccess.notEnrolled;
    emit();
  }

  @override
  Future<void> enrollDevice() async => throw const GatewayFailure(
    'preview',
    'Enrollment is unavailable in a design preview.',
  );
  @override
  Future<void> openExternal(Uri uri) async {
    lastExternal = uri;
  }

  @override
  Future<void> openSignIn(Uri uri) async {
    lastSignIn = uri;
  }

  @override
  Future<void> connectHost(
    String context,
    String host,
    int trustGeneration,
  ) async {
    connects.add(host);
    if (connectFailure case final failure?) throw failure;
  }

  final connects = <String>[];

  /// Each watchHostPresence call, as (context, visible).
  final presenceWatches = <(String, bool)>[];
  @override
  Future<void> watchHostPresence(String context, bool visible) async =>
      presenceWatches.add((context, visible));
  Object? watchFailure;

  /// The chats opened, in turn.
  final watched = <AgentTarget>[];
  @override
  Future<void> watchConversation(String context, AgentTarget target) async {
    if (watchFailure case final failure?) throw failure;
    watched.add(target);
  }

  @override
  Future<void> leaveConversation(String context, AgentTarget target) async {}
  @override
  Future<bool> requestControl(
    String context,
    AgentTarget target,
    String attachment,
  ) async => false;
  @override
  Future<AnywayResult?> sendAnyway(String context, AgentTarget target) async {
    sentAnyway.add(target);
    return anyway;
  }

  @override
  Future<void> releaseControl(
    String context,
    AgentTarget target,
    String lease,
  ) async {}
  @override
  Future<CommandResult> stopAgent(
    String context,
    AgentTarget target,
    String lease,
  ) async {
    commandCount++;
    return CommandResult(
      requestId: 'preview-stop-$commandCount',
      status: 'completed',
    );
  }

  @override
  Future<void> loadEarlier(String context, AgentTarget target) async {
    earlierAsks++;
    earlier = EarlierMessages.loading;
    emit();
  }

  /// Holds every message where the chat doesn't show it yet.
  SendingState? holds;

  @override
  Future<void> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    List<String> files = const [],
  }) async {
    commandCount++;
    if (sendBarrier != null) return sendBarrier!.future;
    if (files.isNotEmpty || holds != null) {
      final known = {
        for (final (:file, refusal: _) in picks) ?file?.id: ?file,
        for (final file in made.keys) file.id: file,
      };
      sending = [
        ...sending,
        SendingMessage(
          requestId: 'request-$commandCount',
          text: text,
          files: [for (final id in files) known[id]!],
          total: files.fold(0, (sum, id) => sum + known[id]!.size),
          state: holds ?? SendingState.sending,
          canCancel: true,
        ),
      ];
      return emit();
    }
    sent
        .putIfAbsent(target, () => [])
        .add(
          ChatMessage(
            id: 'sent-$commandCount',
            role: MessageRole.user,
            markdown: text,
            createdAt: clock,
          ),
        );
    emit();
  }

  @override
  Future<CommandResult> interruptTurn(
    String context,
    AgentTarget target,
    String review,
  ) async {
    commandCount++;
    return CommandResult(
      requestId: 'preview-interrupt-$commandCount',
      status: 'completed',
    );
  }

  @override
  Future<void> markApprovalSeen(
    String context,
    ApprovalRequest request,
  ) async {}

  @override
  Future<CommandResult> answerApproval(
    String context,
    ApprovalRequest request,
    String decision, {
    String? ruleId,
    String? message,
    List<AskAnswer>? answers,
  }) async {
    commandCount++;
    lastDecision = decision;
    lastRule = ruleId;
    lastMessage = message;
    lastAnswers = answers;
    if (onAnswer case final onAnswer?) return onAnswer();
    answered.add(request.id);
    if (decision == 'allowAlways') {
      rules.add(
        SessionRule(
          target: request.target,
          reviewId: 'preview-rule-$commandCount',
          canRevoke: true,
          rule: request.rules.firstWhere((rule) => rule.id == ruleId),
        ),
      );
    }
    emit();
    return const CommandResult(
      requestId: 'preview-approval',
      status: 'completed',
    );
  }

  @override
  Future<CommandResult> revokeRule(String context, SessionRule rule) async {
    commandCount++;
    rules.removeWhere(
      (item) => item.target == rule.target && item.reviewId == rule.reviewId,
    );
    emit();
    return const CommandResult(
      requestId: 'preview-revoke',
      status: 'completed',
    );
  }

  @override
  Future<WorkspaceCatalog> listWorkspaces(WorkspaceBrowseScope scope) async {
    if (!signedIn ||
        scope.context != state().context ||
        scope.host != codex.host ||
        access != DeviceAccess.control) {
      throw const GatewayFailure('workspace_changed', 'Reconnect to the host.');
    }
    return WorkspaceCatalog(
      scope,
      const ['Dev', 'Projects'],
      [
        LaunchWorkspace(
          host: scope.host,
          id: 'ws-aaaaaaaaaaaa',
          root: 'Dev',
          path: 'Agora.Build/Astation',
          repo: 'github.com/Agora-Build/Astation',
        ),
        LaunchWorkspace(
          host: scope.host,
          id: 'ws-bbbbbbbbbbbb',
          root: 'Dev',
          path: 'Agora.Build/Atem',
          repo: 'github.com/Agora-Build/Atem',
        ),
      ],
    );
  }

  @override
  Future<WorkspaceDirectory> browseWorkspace(
    WorkspaceBrowseScope scope,
    String root,
    String path,
  ) async {
    const directories = {
      ('Dev', ''): [WorkspaceFolder('Agora.Build'), WorkspaceFolder('Notes')],
      ('Dev', 'Agora.Build'): [
        WorkspaceFolder(
          'Astation',
          workspaceId: 'ws-aaaaaaaaaaaa',
          repo: 'github.com/Agora-Build/Astation',
          inUse: true,
        ),
        WorkspaceFolder(
          'Atem',
          workspaceId: 'ws-bbbbbbbbbbbb',
          repo: 'github.com/Agora-Build/Atem',
        ),
      ],
      ('Dev', 'Agora.Build/Astation'): <WorkspaceFolder>[],
      ('Dev', 'Agora.Build/Atem'): <WorkspaceFolder>[],
      ('Dev', 'Notes'): <WorkspaceFolder>[],
      ('Projects', ''): [WorkspaceFolder('Mobile prototype')],
      ('Projects', 'Mobile prototype'): <WorkspaceFolder>[],
    };
    final folders = directories[(root, path)];
    if (!signedIn ||
        access != DeviceAccess.control ||
        scope.context != state().context ||
        scope.host != codex.host ||
        scope.trust != codex.trustGeneration ||
        scope.attachment != 'preview-attachment' ||
        folders == null) {
      throw const GatewayFailure(
        'folder_unavailable',
        'This folder is unavailable.',
      );
    }
    return WorkspaceDirectory(scope, root, path, folders);
  }

  @override
  Future<LaunchReceipt> launchAgent(
    WorkspaceBrowseScope scope,
    LaunchProfile profile,
    LaunchWorkspace workspace, {
    String? auth,
    String? model,
    String? group,
  }) async {
    final id = 'preview-launch-${++commandCount}';
    lastAuth = auth;
    lastModel = model;
    lastGroup = group;
    final launch = (scope: scope, profile: profile, workspace: workspace);
    final mode = auth ?? profile.auth.firstOrNull;
    final used = model ?? profile.model;
    final claude = profile.provider.toLowerCase().contains('claude');
    if (launchFailureDetail case final detail?) {
      return _record(
        id,
        LaunchReceipt(requestId: id, status: 'failed', detail: detail),
      );
    }
    if (mode == null && used == null) {
      return _record(id, _start(id, launch, null));
    }
    LaunchReport report(
      String check, {
      String? refusal,
      LaunchSignIn? signIn,
    }) => LaunchReport(
      mode: mode ?? 'none',
      check: check,
      model: used,
      refusal: refusal,
      signIn: signIn,
    );
    if (launchRefusal case final refusal?) {
      return _record(
        id,
        LaunchReceipt(
          requestId: id,
          status: 'failed',
          report: report('refused', refusal: refusal),
        ),
      );
    }
    if (mode == 'oauth') {
      _signIns[id] = launch;
      return _record(
        id,
        LaunchReceipt(
          requestId: id,
          status: 'starting',
          report: report(
            'signing_in',
            signIn: claude
                ? const LaunchSignIn(
                    provider: 'claude',
                    state: 'choose',
                    kinds: ['claudeai', 'console', 'sso'],
                  )
                : LaunchSignIn(
                    provider: 'codex',
                    state: 'open',
                    url: Uri.parse('https://auth.openai.com/codex/device'),
                    domain: 'auth.openai.com',
                    code: 'none',
                    userCode: 'WXYZ-1234',
                  ),
          ),
        ),
      );
    }
    return _record(
      id,
      _start(
        id,
        launch,
        report(mode == 'env' && claude ? 'key' : 'not_checked'),
      ),
    );
  }

  LaunchReceipt _record(String id, LaunchReceipt receipt) {
    _receipts[id] = receipt;
    emit();
    return receipt;
  }

  LaunchReceipt _start(String id, _SignInLaunch launch, LaunchReport? report) {
    final profile = launch.profile;
    final target = AgentTarget(
      account: codex.account,
      host: profile.host,
      trustGeneration: launch.scope.trust,
      session: 'preview-session-$commandCount',
      processGeneration: 'preview-process-$commandCount',
    );
    final offered =
        profile.provider.toLowerCase().contains('claude') &&
        profile.modelChoices.length > 1;
    _launches[id] = AgentSummary(
      target: target,
      name: launch.workspace.path.isEmpty
          ? launch.workspace.root
          : launch.workspace.path,
      provider: profile.provider,
      activity: AgentActivity.ready,
      lifecycle: AgentLifecycle.running,
      updatedAt: clock,
      connected: true,
      canControl: true,
      model: report?.model,
      models: offered ? profile.modelChoices : const [],
    );
    return LaunchReceipt(
      requestId: id,
      status: 'started',
      target: target,
      report: report,
    );
  }

  LaunchReceipt _signingIn(String id, LaunchSignIn signIn) {
    final report = _receipts[id]!.report!;
    return _record(
      id,
      LaunchReceipt(
        requestId: id,
        status: 'starting',
        report: LaunchReport(
          mode: report.mode,
          check: 'signing_in',
          model: report.model,
          signIn: signIn,
        ),
      ),
    );
  }

  LaunchSignIn _signIn(String id, String host, int trust, String state) {
    final launch = _signIns[id];
    final signIn = _receipts[id]?.report?.signIn;
    if (launch == null ||
        launch.scope.host != host ||
        launch.scope.trust != trust ||
        signIn == null ||
        (state != '*' && signIn.state != state)) {
      throw const GatewayFailure(
        'invalid_request',
        'The sign-in is not waiting for this.',
      );
    }
    return signIn;
  }

  static final _claudeOpen = LaunchSignIn(
    provider: 'claude',
    state: 'open',
    url: Uri.parse('https://claude.ai/oauth/authorize?code=true'),
    domain: 'claude.ai',
    code: 'required',
  );

  @override
  Future<LaunchReceipt> signInStart(
    String context,
    String host,
    int trust,
    String requestId,
    String kind,
  ) async {
    _signIn(requestId, host, trust, 'choose');
    lastSignInKind = kind;
    return _signingIn(
      requestId,
      openingStep
          ? const LaunchSignIn(provider: 'claude', state: 'opening')
          : _claudeOpen,
    );
  }

  @override
  Future<LaunchReceipt> signInCode(
    String context,
    String host,
    int trust,
    String requestId,
    String code,
  ) async {
    _signIn(requestId, host, trust, 'open');
    lastSignInCode = code;
    return _signingIn(
      requestId,
      const LaunchSignIn(provider: 'claude', state: 'verifying'),
    );
  }

  @override
  Future<LaunchReceipt> signInCancel(
    String context,
    String host,
    int trust,
    String requestId,
  ) async {
    _signIn(requestId, host, trust, '*');
    signInCancels++;
    _signIns.remove(requestId);
    final report = _receipts[requestId]!.report!;
    return _record(
      requestId,
      LaunchReceipt(
        requestId: requestId,
        status: 'failed',
        report: LaunchReport(
          mode: report.mode,
          check: 'refused',
          model: report.model,
          refusal: 'sign_in_canceled',
        ),
      ),
    );
  }

  @override
  Future<LaunchReceipt> queryLaunch(
    String context,
    String host,
    int trust,
    String requestId,
  ) async {
    if (queryGate case final gate?) {
      final asked = _receipts[requestId]!;
      await gate.future;
      return asked;
    }
    final receipt = _receipts[requestId];
    final launch = _signIns[requestId];
    final signIn = receipt?.report?.signIn;
    if (launch != null && signIn != null) {
      _signIn(requestId, host, trust, '*');
      if (signIn.state == 'opening') return _signingIn(requestId, _claudeOpen);
      if (signIn.state == 'verifying' ||
          (signIn.code == 'none' && deviceConfirmed)) {
        _signIns.remove(requestId);
        return _record(
          requestId,
          _start(
            requestId,
            launch,
            LaunchReport(
              mode: 'oauth',
              check: 'signed_in',
              model: receipt!.report!.model,
            ),
          ),
        );
      }
      return receipt!;
    }
    final target = receipt?.target;
    if (receipt == null ||
        (target != null &&
            (target.host != host || target.trustGeneration != trust))) {
      throw const GatewayFailure(
        'unknown_launch',
        'The launch is unavailable.',
      );
    }
    return receipt;
  }

  @override
  Future<CommandResult> setModel(
    String context,
    AgentTarget target,
    String model,
  ) async {
    commandCount++;
    lastSetModel = model;
    if (target == claude) {
      claudeModel = model;
    } else {
      for (final entry in _launches.entries.toList()) {
        final agent = entry.value;
        if (agent.target != target) continue;
        _launches[entry.key] = AgentSummary(
          target: agent.target,
          name: agent.name,
          provider: agent.provider,
          activity: agent.activity,
          lifecycle: agent.lifecycle,
          updatedAt: agent.updatedAt,
          connected: agent.connected,
          canControl: agent.canControl,
          model: model,
          models: agent.models,
        );
      }
    }
    emit();
    return CommandResult(
      requestId: 'preview-model-$commandCount',
      status: 'completed',
    );
  }
}

typedef _SignInLaunch = ({
  WorkspaceBrowseScope scope,
  LaunchProfile profile,
  LaunchWorkspace workspace,
});
