import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;

import 'account_group.dart';
import 'canvas_blocks.dart';
import 'canvas_painting.dart';
import 'commands.dart';
import 'discussion.dart';
import 'earlier.dart';
import 'gateway.dart';
import 'host_lock.dart';
import 'message_status.dart';
import 'models.dart';
import 'questions.dart';
import 'read_aloud.dart';
import 'rewrite.dart';
import 'session.dart';
import 'task_check.dart';
import 'voice_input.dart';

enum WorkspaceTab { chats, agents, account }

/// The tabs of Devices and Security, the page inside Account.
enum SecurityTab {
  devices('Devices'),
  encryption('Encryption'),
  recovery('Recovery'),
  thisPhone('This Phone');

  const SecurityTab(this.label);
  final String label;
}

/// A screen a development build opens at launch, named by `--astation-open`
/// on iOS or the `astation_open` extra on Android. Opening one only
/// navigates, to where the same taps would go.
enum OpenTarget {
  chats('chats', WorkspaceTab.chats),
  agents('agents', WorkspaceTab.agents),
  account('account', WorkspaceTab.account),
  trustedDevices('trusted-devices', WorkspaceTab.account, SecurityTab.devices),
  pairedHosts('paired-hosts', WorkspaceTab.account),
  managerSetup('manager-setup', WorkspaceTab.account, SecurityTab.devices),
  custody('custody', WorkspaceTab.chats);

  const OpenTarget(this.argument, this.tab, [this.security]);
  final String argument;
  final WorkspaceTab tab;

  /// The Devices and Security tab holding the target's section.
  final SecurityTab? security;

  /// Something inside [tab] opens too, once the workspace shows it.
  bool get inTab => argument != tab.name;

  static OpenTarget? parse(String? argument) {
    for (final target in values) {
      if (target.argument == argument) return target;
    }
    return null;
  }
}

/// A page over the Agents tab's list: a host's, or a group's.
typedef AgentsPage = ({String? host, String? group});

/// How many hosts the phone's bridge keeps connected at once.
const openHosts = 5;

/// The tabs of an agent's chat, from left to right.
enum ChatTab { chat, tasks, commands }

/// Why a request about a schedule failed, null once it is through, and the
/// schedule as it was read again after that.
typedef ScheduleAnswer = ({String? problem, ScheduleDetail? now});

class WorkspaceController extends ChangeNotifier {
  WorkspaceController(this.gateway, {DateTime Function()? now})
    : now = now ?? DateTime.now;
  final AstationGateway gateway;
  final DateTime Function() now;
  WorkspaceSnapshot? snapshot;
  (String, String, DateTime)? _settledOffer;
  Timer? _settleRetry;
  int _offerPages = 0;
  WorkspaceCatalog? _catalog;
  int _catalogGeneration = 0;
  WorkspaceTab tab = WorkspaceTab.chats;

  /// The development launch's screen, held until it opens or the user picks
  /// a tab, signs out or switches account.
  OpenTarget? openTarget;
  Timer? _openTargetExpiry;
  bool _openTargetChecked = false;

  /// The open chat. Leaving it ends the reading aloud and the listening, and
  /// makes the discussion small.
  AgentTarget? get selected => _selected;
  AgentTarget? _selected;
  set selected(AgentTarget? target) {
    if (target != _selected) {
      readAloud.stop();
      voice.done();
      stopFile();
      talk.shrink();
    }
    _selected = target;
  }

  late final readAloud = ReadAloud(gateway);
  late final voice = VoiceInput(this);
  late final rewriter = Rewriter(this);
  late final taskChecker = TaskChecker(this);
  late final talk = Discussion(this);
  late final session = OpenSession(this);
  late final commands = Commands(this);
  late final earlier = Earlier(gateway.earlierFolder, now: now);

  /// The microphone and the speaker are in use.
  bool get isTalking => talk.running.value || session.running.value;

  /// The small bar of either one shows.
  bool get hasSmallBar => talk.small.value || session.small.value;

  String? selectedHost;

  /// The pages open in Agents, the one that shows last. They are kept here
  /// because an open chat can take the tab's place on the screen.
  final agentsPages = <AgentsPage>[];

  /// The account's groups as last read. Null until a read succeeds.
  AccountGroups? accountGroups;

  /// Why the newest read of them failed.
  String? groupsProblem;

  /// The reads begun, and the newest one answered: an older one's answer
  /// never replaces a newer one's.
  int _groupReads = 0, _groupsRead = 0;

  /// Devices and Security is open inside Account, on this tab.
  SecurityTab? securityTab;
  String? error;
  bool loading = true;
  bool busy = false;
  bool foreground = true;

  /// A discussion goes on when Astation is left, and needs its hosts.
  bool get _inUse => foreground || talk.running.value;
  int _keysWait = 0;
  bool _takingKeys = false;
  // The context and account whose certificates were last updated, and when.
  (String, String, DateTime)? _certificates;
  bool _disposed = false;
  int _generation = 0;
  int _revision = -1;
  int _operation = 0;
  int _watchGeneration = 0;
  bool _reopenChat = false;
  final Set<String> _retiredContexts = {};
  final Map<AgentTarget, List<ChatFile>> _files = {};
  final Map<AgentTarget, List<String>> _fileNotes = {};
  final Map<String, ValueNotifier<double>> _sendingParts = {};
  final comingFile = ValueNotifier<ComingFile?>(null);
  // The file [getFile] waits for, and how often it was called.
  String? _fileAsked;
  int _fileAsks = 0;
  final Map<String, DateTime> _arrived = {};
  final Map<AgentTarget, ChatTab> _chatTabs = {};
  final Map<AgentTarget, Duration> _taskDeadline = {};
  // The phone follows one chat at a time, so a card shows the last line seen.
  final Map<AgentTarget, String> _previews = {};

  /// Each host's lock as it last reported it in this run. Only for its
  /// sheet's line: nothing says what an offline host's lock is now.
  final Map<String, HostLock> reportedLocks = {};
  // The hosts connected last.
  List<String> _lastOnline = const [];
  // A launch or return owes one reconnect, retried as state arrives until
  // the sign-in and the hosts are there.
  bool _owesReconnect = true;
  // The reconnect waits for Station to say which hosts it reaches.
  bool _reconnectWaits = false;
  // Hosts whose connection dropped while the app was in front, each with the
  // tries left to bring it back, and when one was last tried by itself.
  final Map<String, int> _dropped = {};
  final Map<String, DateTime> _triedAt = {};
  StreamSubscription<WorkspaceSnapshot>? _subscription;
  StreamSubscription<FileProgress>? _fileProgress;
  StreamSubscription<({String id, int percent})>? _comingFile;
  Timer? _expiry;
  int _hostLists = 0;
  (String, bool)? _presenceWatch;
  // The context and account whose device checks are answered now, and the
  // native run answering them once it opens.
  (String, String)? _deviceChecks;
  String? _deviceCheckRun;
  Timer? _deviceCheckTimer;
  // Bumped whenever the answering stops, so its late replies are dropped.
  int _deviceCheckAttempt = 0;

  List<AgentSummary> get recentAgents => [...?snapshot?.agents]
    ..sort((a, b) {
      final date = b.updatedAt.compareTo(a.updatedAt);
      return date == 0 ? a.target.key.compareTo(b.target.key) : date;
    });

  /// "2 agents", as a connected host reports them.
  String agentCount(String host) => AccountGroup.counted(
    recentAgents.where((agent) => agent.target.host == host).length,
    'agent',
  );

  List<ApprovalRequest> get pendingApprovals =>
      snapshot?.approvals
          .where((request) => request.isPending(now()))
          .toList() ??
      [];
  AgentSummary? agent(AgentTarget? target) {
    for (final item in snapshot?.agents ?? <AgentSummary>[]) {
      if (item.target == target) return item;
    }
    return null;
  }

  HostSummary? host(String? id) {
    for (final item in snapshot?.hosts ?? <HostSummary>[]) {
      if (item.id == id) return item;
    }
    return null;
  }

  /// What the pages call a host, or its ID when this phone doesn't know it.
  String hostName(String id) => switch (host(id)) {
    final HostSummary known => hostTitle(known, snapshot!.hosts),
    null => id,
  };

  /// How busy the host of [target] is, null while nobody says.
  List<HostLoadPart>? load(AgentTarget target) =>
      host(target.host)?.load?.parts(target.session);

  List<RecentChat> get recentChats {
    final state = snapshot;
    if (state == null) return [];
    final attached = {
      for (final host in state.hosts)
        if (host.status == HostStatus.connected) host.id,
    };
    final listed = {for (final agent in state.agents) agent.target};
    return [
      for (final chat in state.savedChats)
        if (!attached.contains(chat.target.host) &&
            !listed.contains(chat.target))
          chat,
      for (final agent in state.agents)
        if (agent.canOpenChat) RecentChat.fromAgent(agent),
    ]..sort((a, b) {
      final byActivity = b.activitySince.compareTo(a.activitySince);
      return byActivity == 0
          ? a.target.key.compareTo(b.target.key)
          : byActivity;
    });
  }

  // What is chosen and typed on each open question or plan.
  final Map<String, AskDraft> _askDrafts = {};
  AskDraft askDraft(ApprovalRequest request) {
    final kept = _askDrafts[request.key];
    return kept != null && kept.ask == request.ask
        ? kept
        : _askDrafts[request.key] = AskDraft(request.target, request.ask!);
  }

  String? _askToShow;

  /// Opens the chat at the card of [request].
  Future<void> openAsk(ApprovalRequest request) {
    _askToShow = request.key;
    _chatTabs.remove(request.target);
    return selectConversation(request.target);
  }

  /// Whether [request]'s card is the one to show, once.
  bool takeAskToShow(ApprovalRequest request) {
    if (_askToShow != request.key) return false;
    _askToShow = null;
    return true;
  }

  Conversation? conversation(AgentTarget target) {
    for (final item in snapshot?.conversations ?? <Conversation>[]) {
      if (item.target == target) return item;
    }
    return null;
  }

  /// The open chat's newest line, else the host's preview, else the last
  /// line this phone saw before the chat was closed.
  String chatPreview(AgentTarget target) {
    final seen = _previews[target] ?? '';
    if (seen.isNotEmpty && conversation(target)?.messages.isNotEmpty == true) {
      return seen;
    }
    final hosted = agent(target)?.preview ?? '';
    return hosted.isNotEmpty ? hosted : seen;
  }

  /// What stands in [target]'s box.
  String draft(AgentTarget target) => snapshot?.account?.id == target.account
      ? _walks[target]?.text ?? earlier.typed(target)
      : '';
  void saveDraft(AgentTarget target, String text) {
    if (_walks[target]?.text == text) return;
    _walks.remove(target);
    earlier.type(target, text);
    if (text.trim().isEmpty) rewriter.forget(target);
    taskChecker.follow();
    if (_commandNotes.remove(target) != null) notifyListeners();
  }

  /// What was in it is on its way.
  void _emptyBox(AgentTarget target) {
    _walks.remove(target);
    rewriter.forget(target);
    earlier
      ..type(target, '')
      ..saveTyped();
  }

  /// Puts [text] in the box in place of what is there.
  void fillBox(AgentTarget target, String text) {
    saveDraft(target, text);
    notifyListeners();
  }

  final _walks = <AgentTarget, EarlierWalk>{};

  /// Set while the box holds one of the chat's last messages, unchanged. What
  /// the owner was writing is kept meanwhile.
  EarlierWalk? walk(AgentTarget target) => _walks[target];

  /// Puts the owner's next [older] or newer message of this chat in the box,
  /// and after the newest what they were writing.
  void walkBy(AgentTarget target, {required bool older}) {
    var walk = this.walk(target);
    if (walk == null) {
      if (!older) return;
      walk = EarlierWalk(earlier.messages(target).take(10).toList());
    }
    if (older && walk.isAtEnd) return;
    walk.at += older ? 1 : -1;
    if (walk.at < 0) return endWalk(target);
    _walks[target] = walk;
    notifyListeners();
  }

  void endWalk(AgentTarget target) {
    _walks.remove(target);
    notifyListeners();
  }

  static const maximumFiles = 10;
  static const _tooManyFiles = 'A message can have up to 10 files.';

  /// The files picked for [target]'s next message.
  List<ChatFile> files(AgentTarget target) => _files[target] ?? const [];

  /// Why other files weren't added to it.
  List<String> fileNotes(AgentTarget target) => [
    ...?_fileNotes[target],
    ?commandNote(target),
  ];

  /// Why the last `!` command didn't go, until the box says something else.
  String? commandNote(AgentTarget target) => _commandNotes[target];
  final _commandNotes = <AgentTarget, String>{};

  /// The chat files are being picked for, until the phone has read them.
  AgentTarget? pickingFiles;

  Future<void> addFiles(AgentTarget target, FileSource source) async {
    final state = snapshot;
    if (state == null || pickingFiles != null) return;
    pickingFiles = target;
    _fileNotes.remove(target);
    notifyListeners();
    var picked = const <PickedFile>[];
    try {
      picked = await gateway.pickFiles(state.context, source);
    } catch (failure) {
      error = _message(failure);
    }
    pickingFiles = null;
    if (_disposed) return;
    final added = [for (final (:file, refusal: _) in picked) ?file];
    // Not the generation: picking may put the app in the background.
    if (snapshot?.context != state.context ||
        snapshot?.account?.id != target.account) {
      _dropFiles(added);
    } else {
      _putFiles(
        target,
        [...files(target), ...added],
        [for (final (file: _, :refusal) in picked) ?refusal],
      );
    }
    notifyListeners();
  }

  /// Adds a file the app made to the message being written. Null when that
  /// can't be, with [error] or [fileNotes] saying why.
  Future<ChatFile?> addMadeFile(
    AgentTarget target,
    String name,
    FutureOr<Uint8List> Function() bytes,
  ) async {
    final state = snapshot;
    if (state == null || pickingFiles != null) return null;
    error = null;
    _fileNotes.remove(target);
    if (files(target).length == maximumFiles) {
      _fileNotes[target] = const [_tooManyFiles];
      notifyListeners();
      return null;
    }
    pickingFiles = target;
    notifyListeners();
    PickedFile? made;
    try {
      made = await gateway.addFile(state.context, name, await bytes());
    } catch (failure) {
      error = _message(failure);
    }
    pickingFiles = null;
    if (_disposed) return null;
    final file = made?.file;
    if (snapshot?.context != state.context ||
        snapshot?.account?.id != target.account) {
      _dropFiles([?file]);
      return null;
    }
    if (file == null) {
      _fileNotes[target] = [?made?.refusal];
    } else {
      _putFiles(target, [...files(target), file]);
    }
    notifyListeners();
    return file;
  }

  /// Sends what is in the box with the canvas after its files, as a picture and
  /// as a list for the agent. False when the words stay, with [error] or
  /// [fileNotes] saying why.
  Future<bool> sendCanvas(AgentTarget target) async {
    if (!canOperate(target)) return false;
    final canvas = earlier.canvas(target);
    final picture = await addMadeFile(target, canvasPicture, canvas.picture);
    if (picture == null) return false;
    final list = await addMadeFile(target, canvasList, () => canvas.file);
    if (list != null) {
      // Before the agent can answer. Files that don't go change nothing.
      canvas.sentAs([picture, list]);
      if (await send(target)) {
        canvas.went();
        earlier.saveTyped();
        return true;
      }
    }
    // It is still on the paper, so not in the box too.
    final why = _fileNotes[target];
    removeFile(target, picture);
    if (why != null) {
      _fileNotes[target] = why;
      notifyListeners();
    }
    return false;
  }

  /// Files of a message that isn't written in the box. All of them, or a failure
  /// that says why one can't go.
  Future<List<ChatFile>> makeFiles(Map<String, Uint8List> files) async {
    final context = snapshot!.context, made = <ChatFile>[];
    try {
      for (final MapEntry(key: name, value: bytes) in files.entries) {
        final (:file, :refusal) = await gateway.addFile(context, name, bytes);
        if (file == null) throw GatewayFailure('refused', refusal ?? '');
        made.add(file);
      }
    } on GatewayFailure {
      _dropFiles(made);
      rethrow;
    }
    return made;
  }

  /// A canvas's picture goes with its list, which the owner doesn't see.
  void removeFile(AgentTarget target, ChatFile file) {
    final files = [...this.files(target)];
    final at = files.indexWhere((other) => other.id == file.id);
    if (at < 0) return;
    final list = files.elementAtOrNull(at + 1);
    final both = file.name == canvasPicture && list?.name == canvasList;
    final gone = files.sublist(at, at + (both ? 2 : 1));
    _putFiles(target, files..removeRange(at, at + gone.length));
    _dropFiles(gone);
    notifyListeners();
  }

  void _putFiles(
    AgentTarget target,
    List<ChatFile> files, [
    List<String> notes = const [],
  ]) {
    _files[target] = files.take(maximumFiles).toList();
    _fileNotes[target] = {
      ...notes,
      if (files.length > maximumFiles) _tooManyFiles,
    }.toList();
    _dropFiles(files.skip(maximumFiles));
  }

  void _dropFiles(Iterable<ChatFile> files) {
    if (files.isEmpty) return;
    // What stays goes when the app starts again.
    gateway.dropFiles([for (final file in files) file.id]).ignore();
  }

  void _clearFiles() {
    _files.values.forEach(_dropFiles);
    _files.clear();
    _fileNotes.clear();
    _commandNotes.clear();
  }

  /// How much of a message's files the host has, from 0 to 1.
  ValueListenable<double> sendingPart(SendingMessage message) =>
      _sendingParts.putIfAbsent(
        message.requestId,
        () => ValueNotifier(_part(message.sent, message.total)),
      );

  static double _part(int sent, int total) =>
      total <= 0 ? 0 : (sent / total).clamp(0, 1).toDouble();

  /// When the host had a message.
  DateTime arrivedAt(SendingMessage message) =>
      _arrived[message.requestId] ?? now();

  void _followSending(WorkspaceSnapshot next) {
    final sending = {
      for (final chat in next.conversations)
        for (final message in chat.sending) message.requestId: message,
    };
    for (final MapEntry(key: id, value: message) in sending.entries) {
      _sendingParts[id]?.value = _part(message.sent, message.total);
      if (message.state == SendingState.sent) _arrived.putIfAbsent(id, now);
    }
    _sendingParts.removeWhere((id, _) => !sending.containsKey(id));
    _arrived.removeWhere((id, _) => !sending.containsKey(id));
    earlier.underway = {
      for (final chat in next.conversations)
        if ([
              for (final message in chat.sending)
                if (message.text.isNotEmpty &&
                    message.state != SendingState.sent &&
                    message.state != SendingState.kept &&
                    message.state != SendingState.queued)
                  ChatCommand.asTyped(message.text),
            ]
            case final waiting when waiting.isNotEmpty)
          chat.target: waiting.join('\n'),
    };
    for (final chat in next.conversations) {
      for (final message in chat.sending) {
        if (message.state == SendingState.back &&
            _comingBack.add(message.requestId)) {
          cancelFiles(
            chat.target,
            message,
          ).whenComplete(() => _comingBack.remove(message.requestId)).ignore();
        }
      }
    }
  }

  /// The messages on their way back into their box.
  final _comingBack = <String>{};

  /// Puts a message back into the box, before what is there by now. One that
  /// the host keeps comes once the host has let it go.
  Future<void> cancelFiles(AgentTarget target, SendingMessage message) async {
    try {
      final back = await gateway.cancelFiles(message.requestId);
      if (_disposed || back == null) return;
      if (snapshot?.account?.id != target.account) {
        return _dropFiles(back.files);
      }
      saveDraft(
        target,
        [
          ChatCommand.asTyped(back.text),
          draft(target),
        ].where((text) => text.isNotEmpty).join('\n'),
      );
      _putFiles(
        target,
        [...back.files, ...files(target)],
        [if (message.state == SendingState.back) ?message.detail],
      );
    } catch (failure) {
      if (_disposed) return;
      error = _message(failure);
    }
    notifyListeners();
  }

  Future<void> retryFiles(
    SendingMessage message, {
    bool takeover = false,
  }) async {
    try {
      await gateway.retryFiles(message.requestId, takeover: takeover);
    } catch (failure) {
      if (_disposed) return;
      error = _message(failure);
      notifyListeners();
    }
  }

  /// Whether a sent file is on this phone now: if it isn't, it comes from its
  /// host. [comingFile] has how far it is, and then why it can't come.
  Future<bool> getFile(AgentTarget target, ChatFile file) async {
    final ask = ++_fileAsks;
    _fileAsked = file.id;
    if (comingFile.value?.id != file.id) comingFile.value = null;
    FileOutcome outcome;
    try {
      outcome = await gateway.getFile(target, file);
    } catch (_) {
      outcome = FileOutcome.notFound;
    }
    if (_disposed || ask != _fileAsks) return false;
    _fileAsked = null;
    comingFile.value = switch (outcome) {
      FileOutcome.here || FileOutcome.stopped => null,
      _ => (id: file.id, percent: null, failure: outcome),
    };
    return outcome == FileOutcome.here;
  }

  /// Also takes back what its card says.
  void stopFile() {
    _fileAsks++;
    comingFile.value = null;
    if (_fileAsked == null) return;
    _fileAsked = null;
    unawaited(gateway.stopFile().catchError((_) {}));
  }

  /// What waits for [target] goes in spite of the text typed in its terminal.
  Future<void> sendAnyway(AgentTarget target) async {
    AnywayResult? result;
    try {
      result = await gateway.sendAnyway(snapshot!.context, target);
    } catch (failure) {
      if (!_disposed) error = _message(failure);
    }
    final note = switch (result) {
      AnywayResult.setAside =>
        'The text typed in the terminal is set aside.${switch (agent(target)?.provider.toLowerCase()) {
          'claude' => ' Press Ctrl+S there to bring it back.',
          'codex' => ' Press ↑ there to bring it back.',
          _ => '',
        }}',
      AnywayResult.notPossible => 'The text in the terminal couldn’t be set aside, so your message still waits.',
      AnywayResult.done || null => null,
    };
    if (_disposed) return;
    if (note != null) _fileNotes[target] = [note];
    notifyListeners();
  }

  /// The message the Station's AI is drafting an answer to.
  ({AgentTarget target, String message})? draftingReply;

  /// "Reply with AI": puts a draft answer to [message] in [target]'s empty
  /// message box. Answers why it didn't, null once done.
  ///
  /// [asked]: what the owner asked about the message before.
  Future<String?> draftReply(
    AgentTarget target,
    ChatMessage message, {
    List<AiAsked> asked = const [],
  }) async {
    if (draftingReply != null) return null;
    if (draft(target).trim().isNotEmpty) {
      return 'Empty the message box to use Reply with AI.';
    }
    final generation = _generation;
    draftingReply = (target: target, message: message.id);
    notifyListeners();
    final (:text, :problem) = await _askAi(
      AiAction.reply,
      target,
      message,
      asked: asked,
    );
    draftingReply = null;
    if (_disposed || generation != _generation) return null;
    final written = draft(target).trim().isNotEmpty;
    if (text != null && !written) saveDraft(target, text);
    notifyListeners();
    return text != null && written
        ? 'You started writing, so the AI’s reply wasn’t used.'
        : problem;
  }

  /// "Explain with AI": what [message] says, in the phone's language, or the
  /// answer to a further [question] about it.
  Future<({String? text, String? problem})> explain(
    AgentTarget target,
    ChatMessage message, {
    List<AiAsked> asked = const [],
    String? question,
  }) => _askAi(
    AiAction.explain,
    target,
    message,
    asked: asked,
    question: question,
  );

  /// "Polish" and "Translate": the owner's own [words] as the message they
  /// were meant to be, or in another [language].
  Future<({String? text, String? problem})> rewrite(
    AiAction action,
    String words,
    String language,
  ) => _askStation(AiAsk(action, words, language: language));

  /// What the Station's AI says about [task], which may repeat [every] so
  /// long. Without an answer, [note] says why it goes unchecked, unless this
  /// Station has no AI.
  Future<({TaskCheck? check, String? note})> checkTask(
    String task, {
    Duration? every,
  }) async {
    try {
      final check = await gateway
          .checkTask(
            snapshot?.context ?? '',
            task,
            language: language,
            everyHours: every == null ? null : (every.inMinutes / 60).ceil(),
          )
          .timeout(const Duration(seconds: 10));
      return (check: check, note: null);
    } catch (failure) {
      return (
        check: null,
        note: switch (failure) {
          GatewayFailure(code: 'ai_not_set_up') => null,
          GatewayFailure(code: 'ai_daily_limit') =>
            'Sent without the check. Today’s checks are used up.',
          _ => 'Sent without the check. The AI didn’t answer.',
        },
      );
    }
  }

  static String get language =>
      WidgetsBinding.instance.platformDispatcher.locale.toLanguageTag();

  Future<({String? text, String? problem})> _askAi(
    AiAction action,
    AgentTarget target,
    ChatMessage message, {
    List<AiAsked> asked = const [],
    String? question,
  }) => _askStation(
    AiAsk(
      action,
      message.words,
      language: language,
      before: _saidBefore(target, message, [
        question ?? '',
        for (final (:question, :answer) in asked) ...[question, answer],
      ]),
      asked: asked,
      question: question,
    ),
  );

  Future<({String? text, String? problem})> _askStation(AiAsk ask) async {
    try {
      final text = await gateway.askAi(snapshot?.context ?? '', ask);
      return (text: text, problem: null);
    } on GatewayFailure catch (failure) {
      return (
        text: null,
        problem: switch (failure.code) {
          'ai_not_set_up' => 'AI isn’t set up on your Station yet.',
          'ai_daily_limit' =>
            'You’ve used today’s AI answers. Try again tomorrow.',
          'message_too_long' => 'This message is too long for the AI.',
          'ai_no_answer' => 'The AI had no answer for this message.',
          'sign_in_required' => 'Sign in to Agora.Build again.',
          _ => 'The AI didn’t answer. Try again.',
        },
      );
    }
  }

  /// Up to 5 messages with words just before [message], oldest first, as far
  /// as they fit: the Station takes 100,000 bytes in all, [others] included.
  List<({bool agent, String text})> _saidBefore(
    AgentTarget target,
    ChatMessage message,
    List<String> others,
  ) {
    int size(String text) => utf8.encode(text).length;
    var room =
        90000 - size(message.words) - others.map(size).fold(0, (a, b) => a + b);
    final messages = conversation(target)?.messages ?? const <ChatMessage>[];
    final before = <({bool agent, String text})>[];
    for (final earlier
        in messages.reversed
            .skipWhile((earlier) => earlier.id != message.id)
            .skip(1)) {
      final agent = earlier.role == MessageRole.assistant;
      if (!agent && earlier.role != MessageRole.user) continue;
      if (earlier.isShell) continue;
      final text = FramedPrompt.parse(earlier.markdown)?.text ?? earlier.words;
      if (text.trim().isEmpty) continue;
      room -= size(text);
      if (before.length == 5 || room < 0) break;
      before.insert(0, (agent: agent, text: text));
    }
    return before;
  }

  bool canOperate(AgentTarget target) =>
      foreground &&
      !busy &&
      snapshot?.access == DeviceAccess.control &&
      agent(target)?.connected == true &&
      agent(target)?.lifecycle == AgentLifecycle.running &&
      agent(target)?.canControl == true;

  Future<void> start() async {
    _subscription = gateway.changes.listen(
      _accept,
      onError: (Object failure) {
        if (!_disposed) {
          error = _message(failure);
          notifyListeners();
        }
      },
    );
    _fileProgress = gateway.fileProgress.listen((progress) {
      _sendingParts[progress.requestId]?.value = _part(
        progress.sent,
        progress.total,
      );
    }, onError: (_) {});
    _comingFile = gateway.comingFile.listen((file) {
      if (file.id != _fileAsked) return;
      comingFile.value = (id: file.id, percent: file.percent, failure: null);
    }, onError: (_) {});
    try {
      openTarget = OpenTarget.parse(await gateway.takeOpenTarget());
    } catch (_) {}
    try {
      _accept(await gateway.readState());
    } catch (failure) {
      error = _message(failure);
    }
    if (_disposed) return;
    loading = false;
    // A snapshot that arrived first leaves readState's copy unaccepted.
    _showOpenTarget();
    unawaited(_reconnect());
    _expiry = Timer.periodic(const Duration(seconds: 1), (_) {
      _takeManagerKeys();
      _updateCertificates();
      if (_dropped.isNotEmpty) unawaited(_reconnect());
      if (snapshot case final state?) _settleEndedOffer(state);
      if (snapshot?.approvals.any(
            (request) =>
                request.state == ApprovalState.pending &&
                request.expiresAt != null,
          ) ??
          false) {
        notifyListeners();
      }
    });
    notifyListeners();
  }

  void _accept(WorkspaceSnapshot next) {
    if (_disposed ||
        next.revision <= _revision ||
        _retiredContexts.contains(next.context)) {
      return;
    }
    final previous = snapshot;
    final changedContext = previous?.context != next.context;
    final changedAccount =
        changedContext || previous?.account?.id != next.account?.id;
    if (changedAccount ||
        previous?.deviceId != next.deviceId ||
        previous?.deviceListGenesis != next.deviceListGenesis) {
      if (changedContext && previous != null) {
        _retiredContexts.add(previous.context);
      }
      _generation++;
      voice.cancel();
      talk.close();
      session.accountLeaves();
      rewriter.clear();
      taskChecker.clear();
      _walks.clear();
      _askDrafts.clear();
      _clearFiles();
      _clearTaskChoices();
      _previews.clear();
      _lastOnline = const [];
      _dropped.clear();
      _reopenChat = false;
      _watchGeneration++;
      selected = null;
      _clearAgents();
      if (changedAccount) {
        reportedLocks.clear();
        tab = WorkspaceTab.chats;
        securityTab = null;
      }
    }
    _revision = next.revision;
    snapshot = next;
    if (next.account?.id case final account?) earlier.open(account);
    _settleEndedOffer(next);
    if (previous?.account != null &&
        previous?.account?.id != next.account?.id) {
      _dropOpenTarget();
    }
    _showOpenTarget();
    if (host(selectedHost) == null) selectedHost = null;
    agentsPages.removeWhere(
      (page) => page.host != null && host(page.host) == null,
    );
    final online = [
      for (final machine in next.hosts)
        if (machine.status == HostStatus.connected) machine.id,
    ];
    if (online.isNotEmpty) _lastOnline = online;
    if (_inUse && !changedAccount) {
      for (final old in previous?.hosts ?? const <HostSummary>[]) {
        final machine = host(old.id);
        if (old.status == HostStatus.connected &&
            machine != null &&
            machine.trustGeneration == old.trustGeneration &&
            !_up(machine)) {
          _dropped[old.id] = 2;
        }
      }
    }
    final targets = next.agents.map((item) => item.target).toSet();
    // Only a connected host supplies an authoritative session list.
    final offlineHosts = {
      for (final machine in next.hosts)
        if (machine.status != HostStatus.connected)
          (machine.id, machine.trustGeneration),
    };
    bool awaitingRegistry(AgentTarget target) =>
        next.enrolled &&
        next.account?.id == target.account &&
        next.deviceListGenesis != null &&
        offlineHosts.contains((target.host, target.trustGeneration));

    final target = selected;
    // Without the chat it opens, the discussion goes back to its own.
    if (target != null && !(next.enrolled && talk.isOpening(target))) {
      final machine = host(target.host);
      final row = agent(target);
      if (awaitingRegistry(target)) {
        if (!_reopenChat) _watchGeneration++;
        _reopenChat = true;
      } else if (!next.enrolled ||
          row?.canOpenChat != true ||
          machine?.trustGeneration != target.trustGeneration) {
        if (_reopenChat && machine?.status == HostStatus.connected) {
          error = 'The original agent session is no longer available.';
        }
        _reopenChat = false;
        selected = null;
        _watchGeneration++;
      } else if (_reopenChat && _inUse) {
        _reopenChat = false;
        unawaited(_watchSelected(target));
      }
    }
    bool ended(AgentTarget target) =>
        !next.enrolled ||
        (!targets.contains(target) && !awaitingRegistry(target));
    // The sessions a host no longer lists. Others may only be away.
    for (final old in {
      ?target,
      for (final chat in previous?.savedChats ?? const <RecentChat>[])
        chat.target,
      for (final agent in previous?.agents ?? const <AgentSummary>[])
        agent.target,
    }) {
      if (next.enrolled &&
          online.contains(old.host) &&
          !targets.any(
            (now) => now.host == old.host && now.session == old.session,
          )) {
        earlier.ended(old);
      }
    }
    for (final machine in next.hosts) {
      if (!machine.schedulesRead) continue;
      final listed = {for (final schedule in machine.schedules) schedule.id};
      earlier.listedSchedules(machine.id, listed);
      final before = previous?.hosts.where((host) => host.id == machine.id);
      for (final old in before?.firstOrNull?.schedules ?? const <Schedule>[]) {
        if (!listed.contains(old.id)) {
          earlier.typeSchedule(machine.id, old.id, '');
        }
      }
    }
    if (!next.enrolled) talk.close();
    _walks.removeWhere((target, _) => ended(target));
    _askDrafts.removeWhere((_, draft) => ended(draft.target));
    _files.removeWhere((target, files) {
      if (!ended(target)) return false;
      _dropFiles(files);
      return true;
    });
    _followSending(next);
    // The host comes back once the native screen that closed it goes.
    if (next.nativeScreen) _owesReconnect = true;
    if (!loading) unawaited(_reconnect());
    _watchHostPresence();
    for (final chat in next.conversations) {
      final line = latestLine(chat.messages);
      if (line.isNotEmpty) _previews[chat.target] = line;
      earlier.see(chat, agent(chat.target));
    }
    final saved = next.savedChats.map((chat) => chat.target).toSet();
    _previews.removeWhere(
      (target, _) =>
          !next.enrolled ||
          (!targets.contains(target) && !saved.contains(target)),
    );
    _answerDeviceChecks();
    notifyListeners();
  }

  /// An open offer page checks the offer itself, so it alone sees how it
  /// ended; the settle below waits until the page closes.
  void offerPageOpened() => _offerPages++;
  void offerPageClosed() {
    if (_offerPages > 0) _offerPages--;
    if (snapshot case final state? when _offerPages == 0) {
      _settleEndedOffer(state);
    }
  }

  /// An unanswered offer past its expiry still holds Devices until
  /// Station's answer is read, so read it once, as opening the offer would.
  void _settleEndedOffer(WorkspaceSnapshot next) {
    final offer = next.managerOffer;
    final account = next.account?.id;
    if (_offerPages > 0 ||
        offer == null ||
        offer.accepted ||
        account == null ||
        !foreground ||
        offer.expires.isAfter(now())) {
      return;
    }
    final key = (next.context, offer.device, offer.expires);
    if (_settledOffer == key) return;
    _settledOffer = key;
    unawaited(() async {
      try {
        final result = await gateway.checkManagerOffer(next.context, account);
        if (_disposed || snapshot?.context != next.context) return;
        // A finished promotion can owe the user a step, such as sending keys.
        if (result.notice case final notice?) {
          error = notice;
          notifyListeners();
        }
        _accept(await gateway.readState());
      } on Object {
        // Asked again below.
      } finally {
        // Still shown 30 seconds on, it is asked again: Station's clock may be
        // behind the phone's, or the check or the state read failed.
        if (!_disposed) {
          _settleRetry?.cancel();
          _settleRetry = Timer(const Duration(seconds: 30), () {
            if (_settledOffer == key) _settledOffer = null;
          });
        }
      }
    }());
  }

  Future<void> refresh() => _perform(() async {
    await gateway.refresh();
    _accept(await gateway.readState());
  });
  Future<void> signIn({bool chooseAccount = false}) => _perform(() async {
    await gateway.signIn(chooseAccount: chooseAccount);
    _accept(await gateway.readState());
  });
  Future<void> signOut() => _reset(() async {
    await gateway.signOut();
    await earlier.clear();
  });
  Future<void> selectEnvironment(ServerEnvironment environment) =>
      _perform(() async {
        if (snapshot?.environment == environment) return;
        await gateway.selectEnvironment(environment);
        _accept(await gateway.readState());
      }, supersede: true);
  Future<void> selectStation(WorkspaceSnapshot reviewed, String station) =>
      _perform(() async {
        if (snapshot?.context != reviewed.context ||
            station == reviewed.station) {
          return;
        }
        await gateway.selectStation(reviewed.context, station);
        _accept(await gateway.readState());
      });
  Future<void> _reset(Future<void> Function() operation) => _perform(() async {
    _dropOpenTarget();
    _generation++;
    if (snapshot != null) _retiredContexts.add(snapshot!.context);
    voice.cancel();
    talk.close();
    session.accountLeaves();
    rewriter.clear();
    taskChecker.clear();
    _walks.clear();
    _clearFiles();
    _clearTaskChoices();
    _previews.clear();
    reportedLocks.clear();
    _lastOnline = const [];
    _reopenChat = false;
    _watchGeneration++;
    selected = null;
    _clearAgents();
    securityTab = null;
    snapshot = null;
    _answerDeviceChecks();
    notifyListeners();
    await operation();
    _accept(await gateway.readState());
  }, supersede: true);

  void _clearAgents() {
    selectedHost = null;
    agentsPages.clear();
    accountGroups = null;
    groupsProblem = null;
    _groupsRead = ++_groupReads;
  }

  bool get canEnroll =>
      foreground &&
      !busy &&
      snapshot?.account != null &&
      (snapshot?.access == DeviceAccess.notEnrolled ||
          snapshot?.access == DeviceAccess.pending) &&
      snapshot?.enrollmentAvailable == true;

  /// Opens the phone's own setup. Answers why it stopped, for the button that opened it.
  Future<String?> enrollDevice() async {
    if (!canEnroll) return null;
    String? problem;
    await _perform(
      gateway.enrollDevice,
      onFailure: (message) => problem = message,
    );
    return problem;
  }

  bool get canForgetRemovedDevice =>
      foreground &&
      !busy &&
      snapshot?.account != null &&
      snapshot?.access == DeviceAccess.revoked;

  Future<void> forgetRemovedDevice() async {
    final state = snapshot;
    if (!canForgetRemovedDevice || state == null) return;
    await _perform(
      () => gateway.forgetRemovedDevice(state.context, state.account!.id),
    );
  }

  static const notNow = 'Try again in a moment.';

  /// Names this phone; an empty [name] restores the phone's own. Answers
  /// the reason when the name was refused, for the rename dialog alone.
  Future<String?> renameDevice(String name) async {
    final state = snapshot;
    if (!foreground || busy || state == null) return notNow;
    try {
      await gateway.renameDevice(state.context, name);
      _accept(await gateway.readState());
      return null;
    } catch (failure) {
      return _message(failure);
    }
  }

  /// The paired host's ID, or null when none was paired.
  Future<String?> pairHost() async {
    final state = snapshot;
    if (!foreground ||
        busy ||
        state == null ||
        state.account == null ||
        !state.enrolled ||
        !state.hostPairingAvailable) {
      return null;
    }
    String? host;
    await _perform(() async => host = await gateway.pairHost(state.context));
    return host;
  }

  Future<void> showRecoveryKit(WorkspaceSnapshot reviewed) async {
    final state = snapshot;
    final owner = reviewed.account?.id;
    final genesis = reviewed.deviceListGenesis;
    if (!foreground ||
        busy ||
        owner == null ||
        genesis == null ||
        state == null ||
        !state.enrolled ||
        !state.managesDeviceList ||
        !state.recoveryKitAvailable ||
        state.context != reviewed.context ||
        state.account?.id != owner ||
        state.deviceListGenesis != genesis) {
      return;
    }
    await _perform(
      () => gateway.showRecoveryKit(state.context, owner, genesis),
    );
  }

  Future<void> requestManagerAccess(WorkspaceSnapshot reviewed) async {
    final state = snapshot;
    final owner = reviewed.account?.id;
    if (!foreground ||
        busy ||
        state == null ||
        owner == null ||
        state.context != reviewed.context ||
        state.account?.id != owner ||
        state.deviceId != reviewed.deviceId ||
        state.deviceListGenesis != reviewed.deviceListGenesis ||
        !state.enrolled ||
        !state.managerRequestAvailable) {
      return;
    }
    await _perform(() => gateway.requestManagerAccess(state.context, owner));
  }

  /// A manager phone without the account keys takes them by itself: when it
  /// is opened, and every ten seconds while it still waits in front.
  void _takeManagerKeys() {
    final state = snapshot;
    if (state == null || !state.managerSetupPending) {
      _keysWait = 0;
      return;
    }
    if (_keysWait > 0) {
      _keysWait--;
      return;
    }
    final owner = state.account?.id;
    if (_takingKeys ||
        owner == null ||
        !foreground ||
        busy ||
        state.nativeScreen) {
      return;
    }
    _keysWait = 10;
    _takingKeys = true;
    unawaited(() async {
      try {
        await gateway.takeManagerKeys(state.context, owner);
      } catch (_) {
        // The next try is its own.
      } finally {
        _takingKeys = false;
      }
    }());
  }

  /// The certificates that connections brought are updated when the app opens
  /// and every hour while it is in front, by the read the Connections page
  /// makes. It shows nothing, and one that fails waits for the next hour.
  void _updateCertificates() {
    final state = snapshot, account = state?.account?.id, at = now();
    if (state == null ||
        account == null ||
        !foreground ||
        busy ||
        !state.enrolled ||
        !state.managesDeviceList ||
        state.managerSetupPending ||
        state.nativeScreen) {
      return;
    }
    if (_certificates case (final context, final owner, final last)?
        when context == state.context &&
            owner == account &&
            at.difference(last) < const Duration(hours: 1)) {
      return;
    }
    _certificates = (state.context, account, at);
    unawaited(() async {
      try {
        await gateway.accountConnections(state.context, account);
      } catch (_) {}
    }());
  }

  Future<void> reviewManagerRequests(
    WorkspaceSnapshot reviewed, {
    required String request,
  }) async {
    final state = snapshot;
    final owner = reviewed.account?.id;
    if (!foreground ||
        busy ||
        state == null ||
        owner == null ||
        state.context != reviewed.context ||
        state.account?.id != owner ||
        state.deviceId != reviewed.deviceId ||
        !state.enrolled ||
        !state.managesDeviceList ||
        !state.managerRequests.any((row) => row.id == request)) {
      return;
    }
    await _perform(
      () =>
          gateway.reviewManagerRequests(state.context, owner, request: request),
    );
  }

  Future<void> inviteDevice(WorkspaceSnapshot reviewed) async {
    final state = snapshot;
    final owner = reviewed.account?.id;
    if (!foreground ||
        busy ||
        owner == null ||
        state == null ||
        !state.enrolled ||
        state.context != reviewed.context ||
        state.account?.id != owner ||
        !state.deviceInvitationAvailable) {
      return;
    }
    await _perform(() => gateway.inviteDevice(state.context, owner));
  }

  /// Null once changed, else why not. Manager access is offered instead
  /// (ManagerOfferScreen); the device accepts.
  Future<String?> changeDeviceRole(
    WorkspaceSnapshot reviewed,
    TrustedDevice device, {
    required bool control,
  }) => _changeTrustedDevice(
    reviewed,
    device,
    (context, account) =>
        gateway.changeDeviceRole(context, account, device, control: control),
  );

  /// Null once removed, else why not.
  Future<String?> removeTrustedDevice(
    WorkspaceSnapshot reviewed,
    TrustedDevice device,
  ) => _changeTrustedDevice(
    reviewed,
    device,
    (context, account) => gateway.removeTrustedDevice(context, account, device),
  );

  bool canReviewPairedHost(WorkspaceSnapshot reviewed, HostSummary machine) {
    final state = snapshot;
    return foreground &&
        state != null &&
        state.enrolled &&
        state.managesDeviceList &&
        reviewed.account != null &&
        state.account?.id == reviewed.account!.id &&
        state.context == reviewed.context &&
        state.station == reviewed.station &&
        state.deviceId == reviewed.deviceId &&
        reviewed.deviceListGenesis != null &&
        state.deviceListGenesis == reviewed.deviceListGenesis &&
        reviewed.deviceListHead != null &&
        state.deviceListHead == reviewed.deviceListHead &&
        machine.trustGeneration != null &&
        host(machine.id)?.trustGeneration == machine.trustGeneration;
  }

  /// Null once removed, else why not. The host can be gone from the list all
  /// the same, when the change its removal calls for didn't finish.
  Future<String?> removeHost(
    WorkspaceSnapshot reviewed,
    HostSummary machine,
  ) async {
    if (busy || !canReviewPairedHost(reviewed, machine)) return notNow;
    String? problem;
    await _perform(() async {
      try {
        await gateway.removeHost(
          reviewed.context,
          reviewed.account!.id,
          reviewed.deviceListGenesis!,
          reviewed.deviceListHead!,
          machine.id,
          machine.trustGeneration!,
        );
      } finally {
        _accept(await gateway.readState());
      }
    }, onFailure: (message) => problem = message);
    return problem;
  }

  /// Whether [device] can be offered manager access from [reviewed] now: the
  /// row is current, the device doesn't manage, and no offer is open.
  bool canOfferManagerAccess(
    WorkspaceSnapshot reviewed,
    TrustedDevice device,
  ) =>
      !busy &&
      !device.roles.contains('manage') &&
      trustedDeviceCurrent(reviewed, device);

  /// Whether [device] is still what [reviewed] showed, and no offer is open.
  bool trustedDeviceCurrent(WorkspaceSnapshot reviewed, TrustedDevice device) {
    final state = snapshot;
    final account = reviewed.account?.id;
    return foreground &&
        account != null &&
        state != null &&
        state.enrolled &&
        state.managesDeviceList &&
        // An open offer's role entry waits for that device's answer.
        state.managerOffer == null &&
        state.context == reviewed.context &&
        state.account?.id == account &&
        device.device != state.deviceId &&
        state.deviceId == reviewed.deviceId &&
        state.station == reviewed.station &&
        state.deviceListGenesis == device.genesis &&
        state.deviceListHead == device.head &&
        state.trustedDevices.any(
          (row) =>
              row.device == device.device &&
              row.genesis == device.genesis &&
              row.head == device.head &&
              listEquals(row.roles, device.roles),
        );
  }

  Future<String?> _changeTrustedDevice(
    WorkspaceSnapshot reviewed,
    TrustedDevice device,
    Future<void> Function(String, String) change,
  ) async {
    if (busy || !trustedDeviceCurrent(reviewed, device)) return notNow;
    String? problem;
    await _perform(() async {
      await change(reviewed.context, reviewed.account!.id);
      _accept(await gateway.readState());
    }, onFailure: (message) => problem = message);
    return problem;
  }

  /// Switches to the open target's tab once signed in; a new context resets
  /// the tab, so this repeats until the target has opened.
  void _showOpenTarget() {
    final target = openTarget;
    if (target == null || snapshot?.account == null) return;
    tab = target.tab;
    securityTab = target.security;
    if (!target.inTab) {
      _dropOpenTarget();
    } else {
      // A device list that never loads mustn't keep the target forever.
      _openTargetExpiry ??= Timer(const Duration(seconds: 20), () {
        _dropOpenTarget();
        if (!_disposed) notifyListeners();
      });
    }
  }

  void _dropOpenTarget() {
    openTarget = null;
    _openTargetExpiry?.cancel();
    _openTargetExpiry = null;
  }

  /// The screen inside the tab that [target] asked for has opened.
  void openTargetShown(OpenTarget target) {
    if (openTarget == target) _dropOpenTarget();
  }

  /// Whether [tab], built from [state], should check once after the frame
  /// that the open target's section took it. The section is known once the
  /// device list holding it has loaded, or the phone has none.
  bool claimOpenTargetCheck(WorkspaceTab tab, WorkspaceSnapshot state) {
    if (openTarget?.tab != tab ||
        _openTargetChecked ||
        (state.enrolled && state.deviceListHead == null)) {
      return false;
    }
    _openTargetChecked = true;
    return true;
  }

  /// The tab was built without [target]'s section.
  void openTargetMissed(OpenTarget target) {
    if (openTarget == target) _dropOpenTarget();
  }

  /// Shows Devices and Security inside Account on [value]; null goes back.
  void showSecurity(SecurityTab? value) {
    _dropOpenTarget();
    securityTab = value;
    notifyListeners();
  }

  /// Account opens Credentials with Add open, for an agent that needs one.
  bool addingCredential = false;

  void addCredential() {
    selectTab(WorkspaceTab.account);
    addingCredential = true;
  }

  void selectTab(WorkspaceTab value) {
    _dropOpenTarget();
    addingCredential = false;
    tab = value;
    securityTab = null;
    if (value == WorkspaceTab.agents) {
      selectedHost = null;
      agentsPages.clear();
    }
    _leaveSelected();
    notifyListeners();
  }

  Future<void> showEncryptionRecoveryKey(WorkspaceSnapshot reviewed) async {
    final state = snapshot;
    final owner = reviewed.account?.id;
    final genesis = reviewed.deviceListGenesis;
    final kid = reviewed.keyStatus?.kid;
    if (!foreground ||
        busy ||
        state == null ||
        !state.enrolled ||
        !state.managesDeviceList ||
        owner == null ||
        genesis == null ||
        kid == null ||
        state.context != reviewed.context ||
        state.account?.id != owner ||
        state.deviceListGenesis != genesis ||
        state.keyStatus?.kid != kid) {
      return;
    }
    await _perform(
      () =>
          gateway.showEncryptionRecoveryKey(state.context, owner, genesis, kid),
    );
  }

  /// Changes the account key the owner reviewed, while it is the settled one;
  /// native asks for the device's check.
  Future<void> changeAccountKey(WorkspaceSnapshot reviewed) async {
    final state = snapshot;
    final owner = reviewed.account?.id;
    final kid = reviewed.keyStatus?.kid;
    if (!foreground ||
        busy ||
        state == null ||
        owner == null ||
        kid == null ||
        !state.enrolled ||
        !state.managesDeviceList ||
        state.context != reviewed.context ||
        state.account?.id != owner ||
        state.keyStatus?.state != KeyStatusState.on ||
        state.keyStatus?.kid != kid) {
      return;
    }
    await _perform(() async {
      await gateway.changeAccountKey(state.context, owner);
      _accept(await gateway.readState());
    });
  }

  /// Deletes the rows nobody can seal under the key the owner reviewed, once
  /// they confirmed that many; the status then reads again.
  Future<void> deleteUnreadableRows(WorkspaceSnapshot reviewed) async {
    final key = reviewed.keyStatus;
    final kid = key?.kid;
    if (key == null || kid == null || key.rowsLeft == 0) return;
    await _custody(
      reviewed,
      (state) =>
          state.managesDeviceList &&
          state.keyStatus?.kid == kid &&
          state.keyStatus?.rowsLeft == key.rowsLeft,
      (context) => gateway.deleteUnreadableRows(context, kid, key.rowsLeft),
    );
  }

  Future<void> finishSetup(WorkspaceSnapshot reviewed) async {
    final account = reviewed.account?.id;
    if (account == null ||
        busy ||
        !foreground ||
        snapshot?.context != reviewed.context ||
        snapshot?.setupUnfinished != true) {
      return;
    }
    await _perform(() => gateway.finishSetup(reviewed.context, account));
  }

  /// A custody answer for what [reviewed] showed, while it is still shown.
  Future<void> _custody(
    WorkspaceSnapshot reviewed,
    bool Function(WorkspaceSnapshot) shown,
    Future<void> Function(String context) answer,
  ) async {
    final current = snapshot;
    if (!foreground ||
        busy ||
        current == null ||
        current.context != reviewed.context ||
        !shown(current)) {
      return;
    }
    await _perform(() async {
      await answer(current.context);
      _accept(await gateway.readState());
    });
  }

  bool _removalShown(WorkspaceSnapshot state, HostRemovalOffer removal) =>
      state.hostRemovals.any(
        (row) =>
            row.host == removal.host && row.generation == removal.generation,
      );

  Future<void> retryHostRemoval(
    WorkspaceSnapshot reviewed,
    HostRemovalOffer removal,
  ) => _custody(
    reviewed,
    (state) => _removalShown(state, removal),
    (context) => gateway.retryHostRemoval(context, removal.host),
  );

  Future<void> cancelHostRemoval(
    WorkspaceSnapshot reviewed,
    HostRemovalOffer removal,
  ) => _custody(
    reviewed,
    (state) =>
        _removalShown(state, removal) &&
        state.hostRemovals.any(
          (row) => row.host == removal.host && row.canCancel,
        ),
    (context) => gateway.cancelHostRemoval(context, removal.host),
  );

  Future<void> dismissHostRemoval(
    WorkspaceSnapshot reviewed,
    HostRemovalOffer removal,
  ) => _custody(
    reviewed,
    (state) => _removalShown(state, removal),
    (context) => gateway.dismissHostRemoval(context, removal.host),
  );

  Future<void> dismissCustodyNotice(
    WorkspaceSnapshot reviewed,
    CustodyNotice notice,
  ) => _custody(
    reviewed,
    (state) => state.custodyNotices.any((row) => row.id == notice.id),
    (context) => gateway.dismissCustodyNotice(context, notice.id),
  );

  Future<void> decideRecovery(
    WorkspaceSnapshot reviewed,
    DeviceRecoveryRequest request,
    bool allow,
  ) async {
    final current = snapshot;
    final account = reviewed.account?.id;
    if (!foreground ||
        busy ||
        account == null ||
        current == null ||
        !current.enrolled ||
        current.context != reviewed.context ||
        current.account?.id != account ||
        !current.recoveryRequests.any(
          (row) =>
              row.genesis == request.genesis &&
              row.head == request.head &&
              row.target == request.target &&
              row.device == request.device &&
              listEquals(row.roles, request.roles),
        )) {
      return;
    }
    await _perform(() async {
      await gateway.decideRecovery(current.context, account, request, allow);
      _accept(await gateway.readState());
    });
  }

  Future<void> selectHost(
    HostSummary machine, {
    String? reviewedContext,
  }) async {
    final id = machine.id;
    final state = snapshot;
    final current = host(id);
    if (!foreground ||
        current == null ||
        state == null ||
        (reviewedContext != null && reviewedContext != state.context) ||
        state.account == null ||
        current.trustGeneration != machine.trustGeneration) {
      return;
    }
    selectedHost = id;
    if (agentsPages.lastOrNull?.host != id) {
      agentsPages.add((host: id, group: null));
    }
    _leaveSelected();
    notifyListeners();
    final trust = machine.trustGeneration;
    if (trust == null || !state.enrolled || !current.status.reachable) {
      return;
    }
    try {
      await gateway.connectHost(state.context, id, trust);
    } catch (failure) {
      if (!_disposed &&
          snapshot?.context == state.context &&
          selectedHost == id) {
        error = _message(failure);
        notifyListeners();
      }
    }
  }

  void openGroup(String id) {
    agentsPages.add((host: null, group: id));
    notifyListeners();
  }

  /// Back to the page under the one that shows in Agents, or to the list.
  void closeAgentsPage() {
    if (agentsPages.isNotEmpty) agentsPages.removeLast();
    selectedHost = agentsPages.lastOrNull?.host;
    notifyListeners();
  }

  /// Reads the groups again. A failed read keeps the ones read before.
  Future<void> readGroups() async {
    final state = snapshot, account = state?.account?.id;
    if (state == null || account == null || !state.enrolled) return;
    final read = ++_groupReads;
    try {
      final loaded = await gateway.accountGroups(state.context, account);
      if (_disposed || read < _groupsRead) return;
      accountGroups = loaded;
      groupsProblem = null;
    } catch (failure) {
      if (_disposed || read < _groupsRead) return;
      groupsProblem = failure is GatewayFailure
          ? failure.message
          : 'Groups didn’t load.';
    }
    _groupsRead = read;
    notifyListeners();
  }

  /// Has each connected host say which repos it has by now, and reads the
  /// groups again with them. A host that doesn't say keeps those it named.
  Future<void> readRepos() async {
    final state = snapshot;
    if (state?.managesDeviceList != true) return;
    await Future.wait([
      for (final host in state!.hosts)
        if (workspaceBrowseScope(host.id) case final scope?)
          () async {
            try {
              await _readWorkspace(
                () => workspaceBrowseScope(host.id) == scope,
                () => gateway.listWorkspaces(scope),
              );
            } catch (_) {
              return;
            }
            await readGroups();
          }(),
    ]);
  }

  AccountGroup? group(String? id) =>
      accountGroups?.groups.where((group) => group.id == id).firstOrNull;

  /// The groups [host] is in.
  List<AccountGroup> groupsOf(String host) => [
    for (final group in accountGroups?.groups ?? const <AccountGroup>[])
      if (group.hosts.contains(host)) group,
  ];

  Future<void> selectConversation(AgentTarget target) async {
    if (!foreground || agent(target)?.canOpenChat != true) return;
    _reopenChat = false;
    selected = target;
    error = null;
    notifyListeners();
    await _watchSelected(target);
  }

  /// The page of [target]'s chat can show: its agent runs, or its host is away.
  bool hasChat(AgentTarget target) {
    final machine = host(target.host);
    return machine?.trustGeneration == target.trustGeneration &&
        (machine!.status != HostStatus.connected ||
            agent(target)?.canOpenChat == true);
  }

  /// Shows the chat that the discussion goes to, or went back to. It runs on,
  /// also behind another app.
  Future<void> showTalked(AgentTarget target) async {
    readAloud.stop();
    voice.done();
    if (target != _selected) stopFile();
    _selected = target;
    error = null;
    // Else it opens with its host.
    _reopenChat = agent(target)?.canOpenChat != true;
    _watchGeneration++;
    notifyListeners();
    if (_reopenChat) return;
    await gateway.watchConversation(snapshot!.context, target);
  }

  Future<void> _watchSelected(AgentTarget target) async {
    final watch = ++_watchGeneration;
    final context = snapshot!.context;
    try {
      await gateway.watchConversation(context, target);
    } catch (failure) {
      if (!_disposed &&
          watch == _watchGeneration &&
          snapshot?.context == context &&
          selected == target) {
        selected = null;
        error = _message(failure);
        notifyListeners();
      }
    }
  }

  Future<void> reconnectConversation(AgentTarget target) async {
    final machine = host(target.host);
    final state = snapshot;
    if (state == null ||
        !state.enrolled ||
        !foreground ||
        busy ||
        selected != target ||
        !_reopenChat ||
        machine == null ||
        machine.status == HostStatus.connecting ||
        // Confirming a host Station doesn't reach would be in vain.
        machine.status == HostStatus.offline ||
        machine.trustGeneration != target.trustGeneration ||
        machine.status == HostStatus.connected) {
      return;
    }
    await _perform(
      () => gateway.connectHost(
        state.context,
        target.host,
        target.trustGeneration,
      ),
    );
  }

  Future<void> reopenChat(AgentTarget target) async {
    final state = snapshot;
    final machine = host(target.host);
    if (!foreground ||
        busy ||
        state == null ||
        !state.enrolled ||
        !state.savedChats.any((chat) => chat.target == target) ||
        state.account?.id != target.account ||
        state.deviceListGenesis == null ||
        machine?.trustGeneration != target.trustGeneration) {
      return;
    }
    if (machine!.status == HostStatus.connected) {
      await selectConversation(target);
      return;
    }
    _leaveSelected();
    selected = target;
    selectedHost = target.host;
    _reopenChat = true;
    notifyListeners();
    await reconnectConversation(target);
  }

  void closeConversation() {
    _leaveSelected();
    notifyListeners();
  }

  void _leaveSelected() {
    final target = selected;
    final state = snapshot;
    _watchGeneration++;
    _reopenChat = false;
    selected = null;
    if (target != null && state != null) {
      unawaited(
        gateway.leaveConversation(state.context, target).catchError((
          Object failure,
        ) {
          if (!_disposed &&
              snapshot?.context == state.context &&
              selected == null) {
            error = _message(failure);
            notifyListeners();
          }
        }),
      );
    }
  }

  /// The chat asks by itself as the reader nears its top, so nothing else waits
  /// for it. False when the host couldn't be asked.
  Future<bool> loadEarlier(AgentTarget target) async {
    try {
      await gateway.loadEarlier(snapshot!.context, target);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> retryChat(AgentTarget target) async {
    if (!foreground ||
        selected != target ||
        agent(target)?.connected != true ||
        conversation(target)?.canRetryChat != true) {
      return;
    }
    await _perform(() => gateway.watchConversation(snapshot!.context, target));
  }

  /// Runs a `!` command in the agent, once the owner says yes in [confirm].
  /// [again]: the message that is tried once more. False when it didn't go:
  /// then [commandNote] or that message says why, unless the owner said no.
  Future<bool> runCommand(
    AgentTarget target,
    String text, {
    required Future<void> Function(CommandQuestion asked) confirm,
    SendingMessage? again,
  }) async {
    final (:sent, :why) = await commands.runInChat(
      target,
      text,
      confirm: confirm,
      files: (again?.files ?? files(target)).isNotEmpty,
      again: again?.requestId,
    );
    if (_disposed) return false;
    if (again == null) {
      why == null ? _commandNotes.remove(target) : _commandNotes[target] = why;
      notifyListeners();
    }
    return sent;
  }

  /// Sends what is in the box. The message shows in the chat's `sending` until
  /// the agent has it. False when it stays in the box. [confirm] is for a `!`
  /// command, and only the box has it.
  Future<bool> send(
    AgentTarget target, {
    Future<void> Function(CommandQuestion asked)? confirm,
  }) async {
    if (!canOperate(target)) return false;
    final typed = draft(target).trim();
    final text = ChatCommand.forAgent(typed);
    final files = this.files(target);
    if (isShellCommand(text)) {
      final sent = await runCommand(
        target,
        text,
        confirm: confirm ?? (asked) async => commands.cancel(asked),
      );
      if (sent) _boxSent(target, typed, text);
      return sent;
    }
    final long = utf8.encode(text).length > 32768;
    if (long && files.isNotEmpty) {
      _fileNotes[target] = const ['This message is too long.'];
      notifyListeners();
      return false;
    }
    if (long || (text.isEmpty && files.isEmpty)) {
      error = text.isEmpty
          ? 'Write a message first.'
          : 'This message is too large. Shorten it and try again.';
      notifyListeners();
      return false;
    }
    final sent = await _result(() async {
      await gateway.sendPrompt(
        snapshot!.context,
        target,
        text,
        files: [for (final file in files) file.id],
      );
      return true;
    });
    if (sent != true) return false;
    _files.remove(target);
    _boxSent(target, typed, text);
    return true;
  }

  void _boxSent(AgentTarget target, String typed, String text) {
    _fileNotes.remove(target);
    earlier.sent(target, agent(target)?.name, text, now());
    if (draft(target).trim() == typed) _emptyBox(target);
    notifyListeners();
  }

  static const taskDeadlines = [
    Duration(hours: 1),
    Duration(hours: 4),
    Duration(hours: 24),
  ];

  /// The open tab of [target]'s page. On Tasks the composer sends a task.
  ChatTab chatTab(AgentTarget target) => _chatTabs[target] ?? ChatTab.chat;
  void openChatTab(AgentTarget target, ChatTab tab) {
    if (chatTab(target) == tab) return;
    _chatTabs[target] = tab;
    voice.done();
    stopFile();
    notifyListeners();
  }

  Duration taskDeadline(AgentTarget target) =>
      _taskDeadline[target] ?? taskDeadlines.first;
  void setTaskDeadline(AgentTarget target, Duration deadline) {
    if (!taskDeadlines.contains(deadline)) return;
    _taskDeadline[target] = deadline;
    notifyListeners();
  }

  /// [host] runs no commands any more, so its CMD tabs are gone.
  void leaveCommands(String host) {
    _chatTabs.removeWhere(
      (target, tab) => target.host == host && tab == ChatTab.commands,
    );
    notifyListeners();
  }

  void _clearTaskChoices() {
    _chatTabs.clear();
    _taskDeadline.clear();
  }

  // A task needs no control lease, unlike the chat.
  bool canSendTask(AgentTarget target) =>
      selected == target &&
      canReview(target) &&
      (conversation(target)?.canSendTask ?? false);

  /// The draft, if it can go as a task now. [error] says why it can't.
  String? taskText(AgentTarget target) {
    if (!canSendTask(target)) return null;
    final text = draft(target).trim();
    // Atem's limit on a task's text, about half a prompt's.
    if (text.isEmpty || utf8.encode(text).length > 17 * 1024) {
      error = text.isEmpty
          ? 'Describe the task first.'
          : 'This task is too large. Shorten it and try again.';
      notifyListeners();
      return null;
    }
    return text;
  }

  /// Sends the draft as a task; answers its ID once the host has it.
  Future<String?> sendTask(AgentTarget target) async {
    final text = taskText(target);
    if (text == null) return null;
    final id = await _sendTask(target, text, taskDeadline(target));
    if (id != null && draft(target).trim() == text) {
      _emptyBox(target);
      notifyListeners();
    }
    return id;
  }

  /// Sends a finished task's [words] as a new task, with the deadline chosen
  /// now.
  Future<String?> sendTaskAgain(AgentTarget target, String words) async {
    if (!canSendTask(target)) return null;
    taskChecker.hideNote();
    return _sendTask(target, words, taskDeadline(target));
  }

  Future<String?> _sendTask(
    AgentTarget target,
    String text,
    Duration deadline,
  ) async {
    final generation = _generation;
    final id = await _result(
      () =>
          gateway.sendTask(snapshot!.context, target, text, deadline: deadline),
    );
    return _generation == generation ? id : null;
  }

  /// What was in the box of [target]'s Tasks tab is a schedule's text now.
  void taskSent(AgentTarget target) {
    _emptyBox(target);
    notifyListeners();
  }

  /// Sends [words] as one task in place of a schedule.
  Future<String?> sendTaskOnce(
    AgentTarget target,
    String words,
    Duration deadline,
  ) async => canSendTask(target) ? _sendTask(target, words, deadline) : null;

  /// [host]'s schedules, without the ended ones deleted on this phone.
  List<Schedule> _schedules(String host) => [
    for (final schedule in this.host(host)?.schedules ?? const <Schedule>[])
      if (!earlier.deletedSchedule(host, schedule.id)) schedule,
  ];
  Schedule? schedule(String host, String id) =>
      _schedules(host).where((schedule) => schedule.id == id).firstOrNull;

  /// Those whose runs go to [target], first the ones that ask something.
  List<Schedule> schedulesOf(AgentTarget target) {
    final own = [
      for (final schedule in _schedules(target.host))
        if (schedule.session == target.session) schedule,
    ];
    return [
      for (final asks in const [true, false])
        for (final schedule in own)
          if (schedule.asks == asks) schedule,
    ];
  }

  /// Those of [host] that no open agent has.
  List<Schedule> waitingSchedules(String host) => [
    for (final schedule in _schedules(host))
      if (schedule.session == null && schedule.state != ScheduleState.ended)
        schedule,
  ];

  /// The running agent that [schedule]'s runs go to.
  AgentTarget? scheduledAgent(String host, Schedule schedule) => snapshot
      ?.agents
      .where(
        (agent) =>
            agent.target.host == host &&
            agent.target.session == schedule.session,
      )
      .firstOrNull
      ?.target;

  /// [target]'s host repeats tasks, and can take one now.
  bool canRepeat(AgentTarget target) =>
      (conversation(target)?.canSendTask ?? false) &&
      host(target.host)?.canSchedule == true;
  bool canSchedule(String host) =>
      foreground && !busy && this.host(host)?.canSchedule == true;

  /// The whole text and the last runs. Null without an answer.
  Future<ScheduleDetail?> readSchedule(String host, String id) async {
    final state = snapshot, account = state?.account?.id;
    if (state == null || account == null) return null;
    try {
      return await gateway.schedule(state.context, account, host, id);
    } on Exception catch (_) {
      return null;
    }
  }

  Future<ScheduleAnswer> startSchedule(
    AgentTarget target,
    String text, {
    required Duration run,
    required ScheduleTiming timing,
  }) => _askSchedule(
    target.host,
    (context, _) =>
        gateway.startSchedule(context, target, text, run: run, timing: timing),
  );

  Future<ScheduleAnswer> changeSchedule(
    String host,
    Schedule schedule,
    String text, {
    required Duration run,
    ScheduleTiming? timing,
  }) => _askSchedule(
    host,
    id: schedule.id,
    (context, account) => gateway.changeSchedule(
      context,
      account,
      host,
      schedule,
      text,
      run: run,
      timing: timing,
    ),
  );

  Future<ScheduleAnswer> actOnSchedule(
    String host,
    Schedule schedule,
    ScheduleAct act,
  ) => _askSchedule(
    host,
    id: schedule.id,
    (context, account) =>
        gateway.actOnSchedule(context, account, host, schedule, act),
  );

  /// One decision on a run that is Paused with its turn over.
  Future<ScheduleAnswer> decideRun(
    String host,
    ScheduleRun run,
    MessageAction action,
  ) => _askSchedule(
    host,
    (context, account) => gateway.sendWorkRequest(
      context,
      account,
      host,
      run.task.id,
      action.request,
    ),
  );

  /// This phone stops showing an ended schedule.
  void deleteSchedule(String host, Schedule schedule) {
    earlier
      ..deleteSchedule(host, schedule.id)
      ..typeSchedule(host, schedule.id, '');
    notifyListeners();
  }

  /// One request about a schedule of [host], the one with [id] if there is one
  /// already.
  Future<ScheduleAnswer> _askSchedule(
    String host,
    Future<void> Function(String context, String account) request, {
    String? id,
  }) async {
    final state = snapshot, account = state?.account?.id;
    if (state == null || account == null || !canSchedule(host)) {
      return (problem: 'The request wasn’t sent. Try again.', now: null);
    }
    String? problem;
    ScheduleDetail? now;
    await _perform(() async {
      try {
        await request(state.context, account);
      } catch (failure) {
        problem = _message(failure);
        if (id != null &&
            failure is GatewayFailure &&
            const {'stale_target', 'invalid_request'}.contains(failure.code)) {
          now = await readSchedule(host, id);
        }
      }
      try {
        // The buttons are for what the host has now.
        _accept(await gateway.readState());
      } on Exception catch (_) {}
    });
    return (problem: problem, now: now);
  }

  ActivityEntry? _task(AgentTarget target, String id) =>
      conversation(target)?.tasks
          .where((task) => task.id == id)
          .firstOrNull
          ?.entry;

  /// One decision on an agent's task, or its Stop, which is a cancel. Its
  /// host answers with the task's status.
  Future<void> decideTask(
    AgentTarget target,
    String id,
    MessageAction action,
  ) async {
    if (selected != target ||
        !canReview(target) ||
        _task(target, id)?.actions.contains(action) != true) {
      return;
    }
    await _perform(
      () => gateway.sendWorkRequest(
        snapshot!.context,
        target.account,
        target.host,
        id,
        action.request,
      ),
    );
  }

  /// This phone stops showing a finished task.
  Future<void> removeTask(AgentTarget target, String id) async {
    if (selected != target ||
        !foreground ||
        busy ||
        _task(target, id)?.isFinal != true) {
      return;
    }
    await _perform(() => gateway.removeTask(snapshot!.context, target, id));
  }

  Future<bool?> requestControl(AgentTarget target, String attachment) async {
    if (selected != target ||
        !canReview(target) ||
        host(target.host)?.attachment != attachment ||
        conversation(target)?.requestControlAttachment != attachment) {
      return null;
    }
    return _result(
      () => gateway.requestControl(snapshot!.context, target, attachment),
    );
  }

  Future<void> releaseControl(AgentTarget target, String lease) async {
    if (selected != target ||
        !canOperate(target) ||
        conversation(target)?.controlLease != lease) {
      return;
    }
    await _perform(
      () => gateway.releaseControl(snapshot!.context, target, lease),
    );
  }

  Future<CommandResult?> interruptTurn(
    AgentTarget target,
    String review,
  ) async {
    if (selected != target ||
        !canOperate(target) ||
        conversation(target)?.interruptReview != review) {
      return null;
    }
    return _result(
      () => gateway.interruptTurn(snapshot!.context, target, review),
    );
  }

  Future<CommandResult?> stopAgent(
    String context,
    AgentTarget target,
    String lease,
  ) async {
    if (snapshot?.context != context ||
        selected != target ||
        !canOperate(target) ||
        conversation(target)?.controlLease != lease) {
      return null;
    }
    return _result(() => gateway.stopAgent(context, target, lease));
  }

  bool canSetModel(AgentTarget target) {
    final row = agent(target);
    return row != null &&
        row.models.length > 1 &&
        row.activity != AgentActivity.working &&
        canOperate(target);
  }

  Future<CommandResult?> setModel(AgentTarget target, String model) async {
    if (selected != target ||
        !canSetModel(target) ||
        !agent(target)!.models.contains(model)) {
      return null;
    }
    return _result(() => gateway.setModel(snapshot!.context, target, model));
  }

  ApprovalRequest? _pendingReview(ApprovalRequest request) {
    final state = snapshot;
    if (_disposed || state == null || !canReview(request.target)) return null;
    final time = now();
    if (!request.isPending(time)) return null;
    for (final item in state.approvals) {
      if (item.target == request.target &&
          item.id == request.id &&
          item.reviewId == request.reviewId &&
          item.summary == request.summary &&
          item.command == request.command &&
          item.isPending(time)) {
        return item;
      }
    }
    return null;
  }

  Future<void> markApprovalSeen(ApprovalRequest request) async {
    final current = _pendingReview(request);
    if (current == null) return;
    try {
      await gateway.markApprovalSeen(snapshot!.context, current);
    } on GatewayFailure {
      // A lost attendance report must leave the review and its actions usable.
    }
  }

  Future<CommandResult?> answer(
    ApprovalRequest request,
    String decision, {
    ApprovalRule? rule,
    String? message,
    List<AskAnswer>? answers,
  }) async {
    final current = _pendingReview(request);
    if (current == null || !current.canAnswer || !request.canAnswer) {
      return null;
    }
    if (message != null && (decision != 'deny' || !Ask.fits(message))) {
      error =
          'Use a denial message of up to ${Ask.maximumWords} UTF-8 bytes with no control characters except line breaks and tabs.';
      notifyListeners();
      return null;
    }
    // A question is answered, or not. Everything else is allowed or denied.
    final asked = current.ask?.questions.isNotEmpty == true;
    if (!(asked
                ? const ['answer', 'deny']
                : const ['allowOnce', 'allowAlways', 'deny'])
            .contains(decision) ||
        (decision == 'answer') != (answers != null) ||
        (answers != null && !current.ask!.takes(answers)) ||
        (decision != 'allowAlways' && rule != null) ||
        (decision == 'allowAlways' &&
            (rule == null ||
                !current.rules.any(
                  (item) =>
                      item.id == rule.id &&
                      item.label == rule.label &&
                      item.scope == rule.scope,
                )))) {
      return null;
    }
    return _result(
      () => gateway.answerApproval(
        snapshot!.context,
        current,
        decision,
        ruleId: rule?.id,
        message: message,
        answers: answers,
      ),
    );
  }

  bool canReview(AgentTarget target) =>
      foreground &&
      !busy &&
      snapshot?.access == DeviceAccess.control &&
      agent(target)?.connected == true &&
      agent(target)?.lifecycle == AgentLifecycle.running;

  Future<CommandResult?> revokeRule(SessionRule rule) async {
    if (!rule.canRevoke ||
        !canReview(rule.target) ||
        !(snapshot?.rules.any(
              (item) =>
                  item.target == rule.target &&
                  item.rule.id == rule.rule.id &&
                  item.reviewId == rule.reviewId &&
                  item.canRevoke,
            ) ??
            false)) {
      return null;
    }
    return _result(() => gateway.revokeRule(snapshot!.context, rule));
  }

  WorkspaceBrowseScope? workspaceBrowseScope(String hostId) {
    final state = snapshot;
    final machine = host(hostId);
    final attachment = machine?.attachment;
    final trust = machine?.trustGeneration;
    final head = state?.deviceListHead;
    if (_disposed ||
        !foreground ||
        state == null ||
        state.account == null ||
        state.access != DeviceAccess.control ||
        machine?.status != HostStatus.connected ||
        machine?.workspaceLaunchAvailable != true ||
        attachment == null ||
        trust == null ||
        head == null ||
        !state.profiles.any((p) => p.host == hostId)) {
      return null;
    }
    return (
      context: state.context,
      generation: _generation,
      host: hostId,
      trust: trust,
      attachment: attachment,
      head: head,
    );
  }

  WorkspaceCatalog? catalogFor(WorkspaceBrowseScope? scope) =>
      scope != null &&
          _catalog?.scope == scope &&
          workspaceBrowseScope(scope.host) == scope
      ? _catalog
      : null;

  Future<T> _readWorkspace<T>(
    bool Function() current,
    Future<T> Function() read,
  ) async {
    final elapsed = Stopwatch()..start();
    var delay = const Duration(milliseconds: 300);
    while (current()) {
      try {
        final value = await read();
        if (current()) return value;
        break;
      } on GatewayFailure catch (failure) {
        if (failure.code != 'workspace_busy' ||
            elapsed.elapsed >= const Duration(seconds: 45)) {
          rethrow;
        }
        await Future<void>.delayed(delay);
        delay = const Duration(seconds: 1);
      }
    }
    throw const GatewayFailure(
      'workspace_changed',
      'Reconnect to the host and choose a workspace again.',
    );
  }

  void closeWorkspaceList() {
    _catalog = null;
    _catalogGeneration++;
  }

  Future<WorkspaceCatalog> listWorkspaces(WorkspaceBrowseScope scope) async {
    closeWorkspaceList();
    final generation = _catalogGeneration;
    final page = await _readWorkspace(
      () =>
          generation == _catalogGeneration &&
          workspaceBrowseScope(scope.host) == scope,
      () => gateway.listWorkspaces(scope),
    );
    if (generation != _catalogGeneration ||
        workspaceBrowseScope(scope.host) != scope ||
        page.scope != scope) {
      throw const GatewayFailure(
        'workspace_changed',
        'Refresh the workspace list.',
      );
    }
    _catalog = page;
    return page;
  }

  Future<WorkspaceDirectory> browseWorkspace(
    WorkspaceBrowseScope scope,
    String root,
    String path, {
    bool Function()? active,
  }) async {
    final generation = _catalogGeneration;
    bool current() =>
        generation == _catalogGeneration &&
        (active?.call() ?? true) &&
        catalogFor(scope)?.roots.contains(root) == true;
    if (!current() || !_folderPath(path)) {
      throw const GatewayFailure(
        'workspace_changed',
        'Reconnect to the host and choose a folder again.',
      );
    }
    final page = await _readWorkspace(
      current,
      () => gateway.browseWorkspace(scope, root, path),
    );
    if (!current() ||
        page.workspace.browseScope != scope ||
        page.workspace.root != root ||
        page.workspace.path != path) {
      throw const GatewayFailure(
        'workspace_changed',
        'The host or folder changed. Open the folder picker again.',
      );
    }
    return page;
  }

  bool _folderPath(String path) =>
      path.isEmpty ||
      path
          .split('/')
          .every(
            (name) =>
                name.isNotEmpty &&
                !name.startsWith('.') &&
                !name.contains('\u0000'),
          );

  LaunchWorkspace? currentWorkspace(LaunchWorkspace? choice) {
    if (choice == null || choice.path.isEmpty) return null;
    final catalog = catalogFor(workspaceBrowseScope(choice.host));
    if (catalog == null) return null;
    final atPath = catalog.workspaces.where(
      (item) => item.root == choice.root && item.path == choice.path,
    );
    final scope = choice.browseScope;
    if (scope == null) {
      return atPath.where((item) => item.id == choice.id).firstOrNull;
    }
    if (workspaceBrowseScope(choice.host) != scope ||
        !catalog.roots.contains(choice.root) ||
        !_folderPath(choice.path)) {
      return null;
    }
    final id = choice.id;
    if (id != null) {
      if (catalog.unavailableIds.contains(id) ||
          atPath.any((item) => item.id != id) ||
          catalog.workspaces.any(
            (item) =>
                item.id == id &&
                (item.root != choice.root || item.path != choice.path),
          )) {
        return null;
      }
      // A directory can identify a saved workspace outside the recent list.
      return choice;
    }
    return atPath.isEmpty &&
            !catalog.unavailablePaths.contains((choice.root, choice.path))
        ? choice
        : null;
  }

  /// [auth] and [model] must be among the current profile's offered choices.
  /// [group] is a group's ID: with none, the host takes the one that holds
  /// the workspace's repo.
  Future<LaunchReceipt?> launch(
    LaunchProfile profile,
    LaunchWorkspace workspace,
    WorkspaceBrowseScope scope, {
    String? auth,
    String? model,
    String? group,
  }) async {
    final machine = host(profile.host);
    final choice = currentWorkspace(workspace);
    final current = snapshot?.profiles
        .where(
          (item) =>
              item.host == profile.host &&
              item.id == profile.id &&
              item.revision == profile.revision,
        )
        .firstOrNull;
    if (busy ||
        workspaceBrowseScope(profile.host) != scope ||
        machine?.lastLaunch?.pending == true ||
        workspace.host != profile.host ||
        choice == null ||
        current == null ||
        (auth != null && !current.auth.contains(auth)) ||
        (model != null && !current.modelChoices.contains(model))) {
      return null;
    }
    return _result(() async {
      final receipt = await gateway.launchAgent(
        scope,
        current,
        choice,
        auth: auth,
        model: model,
        group: group,
      );
      _checkLaunchTarget(receipt, profile.host, scope.trust);
      return receipt;
    });
  }

  Future<LaunchReceipt?> queryLaunch(
    String context,
    String hostId,
    int trust,
    LaunchReceipt original, {
    bool quiet = false,
  }) => _launchStep(
    context,
    hostId,
    trust,
    original,
    () => gateway.queryLaunch(context, hostId, trust, original.requestId),
    quiet: quiet,
  );

  Future<LaunchReceipt?> signInStart(
    String context,
    String hostId,
    int trust,
    LaunchReceipt original,
    String kind,
  ) async {
    final signIn = original.report?.signIn;
    if (signIn?.state != 'choose' || !signIn!.kinds.contains(kind)) {
      return null;
    }
    return _launchStep(
      context,
      hostId,
      trust,
      original,
      () =>
          gateway.signInStart(context, hostId, trust, original.requestId, kind),
      control: true,
    );
  }

  Future<LaunchReceipt?> signInCode(
    String context,
    String hostId,
    int trust,
    LaunchReceipt original,
    String code,
  ) async {
    final signIn = original.report?.signIn;
    if (signIn?.state != 'open' || signIn?.code != 'required') return null;
    final text = code.trim();
    if (text.isEmpty ||
        utf8.encode(text).length > 4096 ||
        text.contains(RegExp(r'[\s\x00-\x1f\x7f-\x9f]'))) {
      error = 'Paste the code exactly as the sign-in page shows it.';
      notifyListeners();
      return null;
    }
    return _launchStep(
      context,
      hostId,
      trust,
      original,
      () =>
          gateway.signInCode(context, hostId, trust, original.requestId, text),
      control: true,
    );
  }

  Future<LaunchReceipt?> signInCancel(
    String context,
    String hostId,
    int trust,
    LaunchReceipt original,
  ) async {
    if (original.report?.signIn == null) return null;
    return _launchStep(
      context,
      hostId,
      trust,
      original,
      () => gateway.signInCancel(context, hostId, trust, original.requestId),
      control: true,
    );
  }

  Future<LaunchReceipt?> _launchStep(
    String context,
    String hostId,
    int trust,
    LaunchReceipt original,
    Future<LaunchReceipt> Function() call, {
    bool control = false,
    bool quiet = false,
  }) async {
    if (!foreground ||
        busy ||
        snapshot?.context != context ||
        snapshot?.enrolled != true ||
        (control && snapshot?.access != DeviceAccess.control) ||
        host(hostId)?.trustGeneration != trust ||
        host(hostId)?.status != HostStatus.connected ||
        !original.pending) {
      return null;
    }
    Future<LaunchReceipt> checked() async {
      final receipt = await call();
      if (receipt.requestId != original.requestId ||
          (original.target != null && original.target != receipt.target)) {
        throw const GatewayFailure(
          'launch_changed',
          'The host answered for a different launch.',
        );
      }
      _checkLaunchTarget(receipt, hostId, trust);
      return receipt;
    }

    if (!quiet) return _result(checked);
    // An automatic check isn't busy: the page would flash disabled, and
    // drop a tap, at every poll.
    final generation = _generation;
    try {
      final receipt = await checked();
      return generation == _generation && !_disposed ? receipt : null;
    } catch (failure) {
      if (generation == _generation && !_disposed) {
        error = _message(failure);
        notifyListeners();
      }
      return null;
    }
  }

  void _checkLaunchTarget(LaunchReceipt receipt, String hostId, int trust) {
    final target = receipt.target;
    if (target != null &&
        (target.account != snapshot?.account?.id ||
            target.host != hostId ||
            target.trustGeneration != trust)) {
      throw const GatewayFailure(
        'launch_changed',
        'The launch belongs to a different host or account.',
      );
    }
  }

  Future<void> openExternal(Uri uri) =>
      _open(uri, gateway.openExternal, schemes: const ['https', 'http']);

  /// Opens over the app where the platform allows: a phone that leaves the
  /// app closes the connection the host's sign-in waits on.
  Future<void> openSignIn(Uri uri) => _open(uri, gateway.openSignIn);

  Future<void> _open(
    Uri uri,
    Future<void> Function(Uri) open, {
    List<String> schemes = const ['https'],
  }) async {
    if (!schemes.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      error = 'This link cannot be opened safely.';
      notifyListeners();
      return;
    }
    await _perform(() => open(uri));
  }

  Future<void> setForeground(bool value) async {
    foreground = value;
    if (!value) {
      readAloud.stop();
      voice.done();
      earlier.saveTyped();
    }
    if (value) _keysWait = 0;
    _owesReconnect = value;
    _reconnectWaits = false;
    if (!value) _generation++;
    _watchHostPresence();
    _answerDeviceChecks();
    notifyListeners();
    unawaited(_reconnect());
    try {
      await gateway.setForeground(value);
    } catch (_) {
      /* Resume refresh exposes connection state without a background alert. */
    }
    if (value && !_disposed) await refresh();
  }

  static bool _up(HostSummary host) =>
      host.status == HostStatus.connected ||
      host.status == HostStatus.connecting;

  /// A while after leaving the app the host connections close, and a launch
  /// starts without any. Bring back up to [openHosts], so nothing needs
  /// Reconnect: the host chosen in Agents, the last ones connected, the newest
  /// chats', then the rest. It doesn't wait for Station to say which it
  /// reaches: that would hold up the owner's Face ID. A host that Station has
  /// said it doesn't reach is passed over. If it was connected last, it is
  /// waited for, as one that [_dropped] is.
  Future<void> _reconnect() async {
    final chosen = selectedHost;
    final state = snapshot;
    if (_disposed ||
        !_owesReconnect && _dropped.isEmpty ||
        !_inUse ||
        state == null ||
        state.nativeScreen ||
        !state.enrolled ||
        state.account == null) {
      return;
    }
    final room = openHosts - state.hosts.where(_up).length;
    final wanted = <HostSummary>[];
    final opening = _owesReconnect;
    if (opening) {
      var listed = false;
      for (final id in {
        ?chosen,
        ..._lastOnline,
        for (final chat in recentChats) chat.target.host,
        for (final item in state.hosts) item.id,
      }) {
        final candidate = host(id);
        if (candidate == null || candidate.trustGeneration == null) continue;
        listed = true;
        if (_up(candidate) || wanted.length >= room) continue;
        if (_lastOnline.contains(candidate.id)) _dropped[candidate.id] = 2;
        if (candidate.status != HostStatus.offline) wanted.add(candidate);
      }
      if (!listed) return;
      _owesReconnect = false;
    } else {
      _bringBack(wanted, room);
    }
    for (final machine in wanted) {
      _triedAt[machine.id] = now();
      if (_dropped.remove(machine.id) == 2) {
        _dropped[machine.id] = 1;
      } else if (opening && machine.status == null) {
        _dropped[machine.id] = 0;
      }
    }
    _waitForPresence(_dropped.isNotEmpty);
    // The first choice last: a sixth host closes the one used longest ago.
    for (final machine in wanted.reversed) {
      if (_disposed || !_inUse || snapshot?.context != state.context) {
        return;
      }
      try {
        await gateway.connectHost(
          state.context,
          machine.id,
          machine.trustGeneration!,
        );
      } catch (failure) {
        // Only a host the user chose reports here; a chat card shows the rest.
        if (!_disposed &&
            snapshot?.context == state.context &&
            selectedHost == machine.id) {
          error = _message(failure);
          notifyListeners();
        }
      }
    }
  }

  /// The dropped hosts to try now. Station's answer can be older than the
  /// drop, so a failed try is made once more after the next one, and a host
  /// that was away starts over, unless it was only tried because the app
  /// opened. No host is tried twice within 15 seconds.
  void _bringBack(List<HostSummary> wanted, int room) {
    for (final id in _dropped.keys.toList()) {
      final machine = host(id);
      final status = machine?.status;
      final tried = _triedAt[id];
      if (status == HostStatus.connecting) continue;
      if (machine?.trustGeneration == null ||
          status == HostStatus.connected ||
          // Another host took its place, or the owner declined.
          wanted.length >= room ||
          status == HostStatus.available && _dropped[id] != 2 ||
          status == HostStatus.offline && _dropped[id] == 0) {
        _dropped.remove(id);
      } else if (status == HostStatus.offline) {
        _dropped[id] = 2;
      } else if (status != null &&
          (tried == null || now().difference(tried).inSeconds >= 15)) {
        wanted.add(machine!);
      }
    }
  }

  void _waitForPresence(bool value) {
    if (_reconnectWaits == value) return;
    _reconnectWaits = value;
    _watchHostPresence();
  }

  void clearError() {
    error = null;
    notifyListeners();
  }

  /// A host list came on screen or left it. Station is asked which hosts it
  /// reaches only while one shows in front, or a reconnect waits for the
  /// answer.
  void showHostList(bool shown) {
    _hostLists += shown ? 1 : -1;
    _watchHostPresence();
  }

  void _watchHostPresence() {
    final state = snapshot;
    if (_disposed || state == null) return;
    final watch = (
      state.context,
      (_hostLists > 0 && foreground || _reconnectWaits && _inUse) &&
          state.enrolled &&
          !state.nativeScreen,
    );
    final previous = _presenceWatch;
    _presenceWatch = watch;
    // A new native context starts unwatched.
    if (watch == previous || (!watch.$2 && previous?.$1 != watch.$1)) return;
    unawaited(
      gateway.watchHostPresence(watch.$1, watch.$2).catchError((Object _) {}),
    );
  }

  /// Other devices ask whether this phone can read a change. It answers
  /// from anywhere in the app while it is in front and enrolled, and shows
  /// nothing: a failed call is tried again at the next tick.
  void _answerDeviceChecks() {
    final state = snapshot;
    final account = state?.account?.id;
    final checks =
        !_disposed &&
            foreground &&
            state != null &&
            account != null &&
            state.enrolled
        ? (state.context, account)
        : null;
    if (checks == _deviceChecks) return;
    _deviceChecks = checks;
    _deviceCheckAttempt++;
    _deviceCheckTimer?.cancel();
    if (_deviceCheckRun case final id?) {
      _deviceCheckRun = null;
      unawaited(gateway.endVerifierCheck(id).catchError((Object _) {}));
    }
    if (checks != null) {
      unawaited(_deviceCheckTick(checks, _deviceCheckAttempt));
    }
  }

  Future<void> _deviceCheckTick((String, String) checks, int mine) async {
    final (context, account) = checks;
    try {
      var id = _deviceCheckRun;
      if (id == null) {
        id = (await gateway.beginVerifierCheck(context, account)).id;
        if (mine != _deviceCheckAttempt) {
          unawaited(gateway.endVerifierCheck(id).catchError((Object _) {}));
          return;
        }
        _deviceCheckRun = id;
      }
      await gateway.pollVerifierCheck(context, account, id);
    } catch (failure) {
      // The native run ended with its device list; the next tick opens one.
      if (mine == _deviceCheckAttempt &&
          failure is GatewayFailure &&
          failure.code == 'context_changed') {
        _deviceCheckRun = null;
      }
    }
    if (mine != _deviceCheckAttempt) return;
    _deviceCheckTimer = Timer(
      const Duration(seconds: 4),
      () => unawaited(_deviceCheckTick(checks, mine)),
    );
  }

  Future<T?> _result<T>(Future<T> Function() operation) async {
    final generation = _generation;
    T? result;
    await _perform(() async {
      result = await operation();
    });
    return generation == _generation ? result : null;
  }

  /// A failure shows on the page as [error], unless [onFailure] takes it.
  Future<void> _perform(
    Future<void> Function() operation, {
    bool supersede = false,
    void Function(String message)? onFailure,
  }) async {
    if ((busy && !supersede) || _disposed) return;
    final ticket = ++_operation;
    busy = true;
    error = null;
    notifyListeners();
    try {
      await operation();
    } catch (failure) {
      if (onFailure != null) {
        onFailure(_message(failure));
      } else if (!_disposed && ticket == _operation) {
        error = _message(failure);
      }
    } finally {
      if (!_disposed && ticket == _operation) {
        busy = false;
        notifyListeners();
      }
    }
  }

  String _message(Object failure) => failure is GatewayFailure
      ? failure.message
      : 'The connection changed. Reconnect and try again.';
  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _answerDeviceChecks();
    _expiry?.cancel();
    _settleRetry?.cancel();
    _openTargetExpiry?.cancel();
    unawaited(_subscription?.cancel());
    unawaited(_fileProgress?.cancel());
    unawaited(_comingFile?.cancel());
    comingFile.dispose();
    readAloud
      ..stop()
      ..dispose();
    voice.dispose();
    rewriter.dispose();
    taskChecker.dispose();
    talk.dispose();
    session.dispose();
    commands.dispose();
    earlier.dispose();
    super.dispose();
  }
}

/// One plain line for a chat card: the newest message with words, or the
/// tool it used, with "You: " before the user's own messages and "Task: " or
/// "Message: " before what another agent sent.
String latestLine(List<ChatMessage> messages) {
  for (final message in messages.reversed) {
    final user = message.role == MessageRole.user;
    final framed = user ? FramedPrompt.parse(message.markdown) : null;
    final output = plainLine(message.output?.text ?? '');
    var text = output.isNotEmpty
        ? 'Output: $output'
        : message.isShell
        ? 'Command: ${plainLine(message.markdown.substring(1))}'
        : plainLine(framed?.text ?? message.words);
    final written = text.isNotEmpty && !message.isShell;
    if (!written && message.tools.isNotEmpty) {
      final tool = message.tools.last;
      text = plainLine(
        tool.detail.isEmpty ? tool.title : '${tool.title}: ${tool.detail}',
      );
    }
    if (!written && message.asks.isNotEmpty) {
      text = plainLine(askTitle(message.asks.last.ask));
    }
    if (text.isEmpty) continue;
    if (user && written) {
      final from = switch (framed?.isTask) {
        true => 'Task',
        false => 'Message',
        null => 'You',
      };
      text = '$from: $text';
    }
    return text.length > 240 ? text.substring(0, 240) : text;
  }
  return '';
}

/// [markdown] as one line of plain text.
String plainLine(String markdown) => markdown
    .split('\n')
    .where((line) => !line.trimLeft().startsWith('```'))
    .map(
      (line) => line.replaceFirst(
        RegExp(r'^\s*(#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)'),
        '',
      ),
    )
    .join(' ')
    .replaceAllMapped(RegExp(r'!?\[([^\]]*)\]\([^)]*\)'), (match) => match[1]!)
    .replaceAll(RegExp(r'\*\*|__|~~|`'), '')
    .replaceAllMapped(
      RegExp(r'(^|[\s(])\*(\S[^*]*?)\*(?=$|[\s).,!?:;])'),
      (match) => '${match[1]}${match[2]}',
    )
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();
