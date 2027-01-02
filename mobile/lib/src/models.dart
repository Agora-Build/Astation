import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'canvas_blocks.dart';
import 'message_status.dart';

enum ServerEnvironment {
  development(
    'Development',
    'https://dev.agora.build',
    'https://station-dev.agora.build',
  ),
  production(
    'Production',
    'https://agora.build',
    'https://station.agora.build',
  );

  const ServerEnvironment(this.label, this.portal, this.station);
  final String label;
  final String portal;
  final String station;
}

enum DeviceAccess {
  notEnrolled,
  pending,
  enrolled,
  unavailable,
  view,
  control,
  revoked,
}

enum AgentActivity {
  ready('Ready'),
  working('Working'),
  waiting('Waiting'),
  unknown('Unknown');

  const AgentActivity(this.label);
  final String label;
}

/// A host row's status, the same five on every Astation app.
enum HostStatus {
  /// This phone has the host's session open.
  connected('Connected'),

  /// Opening it, including the owner's confirmation.
  connecting('Connecting…'),

  /// Station reaches the host, but the last attempt failed or its session
  /// ended with an error.
  disconnected('Disconnected'),

  /// Station reaches the host; not open here.
  available('Available'),

  /// Station doesn't reach the host.
  offline('Offline');

  const HostStatus(this.label);
  final String label;

  /// Connecting could work: Retry or tap to connect.
  bool get canConnect => this == disconnected || this == available;
}

extension HostReach on HostStatus? {
  /// Station or this phone reaches the host. Not while its status is unknown.
  bool get reachable => this != null && this != HostStatus.offline;
}

enum AgentLifecycle { running, stopped }

enum ApprovalState { pending, answered, expired, autoAllowed }

enum MessageRole { user, assistant, system }

@immutable
class AgentTarget {
  const AgentTarget({
    required this.account,
    required this.host,
    required this.trustGeneration,
    required this.session,
    required this.processGeneration,
  });

  final String account;
  final String host;
  final int trustGeneration;
  final String session;
  final String processGeneration;

  factory AgentTarget.fromJson(Map<String, Object?> json) => AgentTarget(
    account: _string(json, 'account'),
    host: _string(json, 'host'),
    trustGeneration: _integer(json, 'trustGeneration'),
    session: _string(json, 'session'),
    processGeneration: _string(json, 'processGeneration'),
  );

  Map<String, Object?> toJson() => {
    'account': account,
    'host': host,
    'trustGeneration': trustGeneration,
    'session': session,
    'processGeneration': processGeneration,
  };
  String get key => jsonEncode(toJson());
  @override
  bool operator ==(Object other) => other is AgentTarget && key == other.key;
  @override
  int get hashCode => key.hashCode;
}

@immutable
class AccountSummary {
  const AccountSummary({required this.id, this.name, this.picture});
  final String id;

  /// From the sign-in's ID token, when the account has them.
  final String? name;
  final Uri? picture;
  String get displayName => name ?? 'Agora.Build account';
  factory AccountSummary.fromJson(Map<String, Object?> json) => AccountSummary(
    id: _string(json, 'id'),
    name: switch (json['name']) {
      final String name when name.trim().isNotEmpty && name.length <= 200 =>
        name.trim(),
      _ => null,
    },
    picture: switch (json['picture']) {
      final String link when link.length <= 2048 => switch (Uri.tryParse(
        link,
      )) {
        final Uri uri when uri.isScheme('https') && uri.host.isNotEmpty => uri,
        _ => null,
      },
      _ => null,
    },
  );
}

/// What a host is called: its name, with the end of its ID when another host
/// has the same one.
String hostTitle(HostSummary host, List<HostSummary> all) =>
    all.where((other) => other.shortName == host.shortName).length > 1
    ? '${host.shortName} · ${host.id.split('-').last}'
    : host.shortName;

@immutable
class HostSummary {
  const HostSummary({
    required this.id,
    required this.name,
    required this.platform,
    required this.status,
    this.trustGeneration,
    this.connectionNotice,
    this.profileNotice,
    this.profileReconnectRequired = false,
    this.workspaceLaunchAvailable = false,
    this.lastLaunch,
    this.attachment,
    this.hostName,
    this.pairedOn,
    this.machineProof,
    this.activityChanges = 0,
    this.load,
    this.schedules = const [],
    this.schedulesRead = false,
    this.canSchedule = false,
  });
  final String id;
  final String name;
  final String platform;

  /// Null until Station first answers: the host shows no status rather than
  /// Offline.
  final HostStatus? status;
  final int? trustGeneration;
  final String? connectionNotice;
  final String? profileNotice;
  final bool profileReconnectRequired;
  final bool workspaceLaunchAvailable;
  final LaunchReceipt? lastLaunch;
  final String? attachment;

  /// What a person calls the host (checked by the SDK), never its identity.
  final String? hostName;

  /// The device that paired the host, as "Paired on …" names it: a device's
  /// name, or "this phone".
  final String? pairedOn;

  /// The kind of the machine proof it gave when it was paired, as the device
  /// list has it. Null without one.
  final String? machineProof;

  /// How many changed messages and tasks the host has told of on this
  /// connection, so an open Activity page knows when to read on.
  final int activityChanges;

  /// Null while the host isn't connected, or hasn't said yet.
  final HostLoad? load;

  /// The tasks it repeats, in the order they were made, as it last said.
  final List<Schedule> schedules;

  /// It listed them in this run of the app.
  final bool schedulesRead;

  /// It repeats tasks, and this phone may change that now.
  final bool canSchedule;

  /// The host as a sentence names it: its own name, else the one it paired
  /// under.
  String get shortName {
    final named = hostName;
    return named == null ? name : '\u2068$named\u2069';
  }

  /// The machine this Atem runs on, read from its ID. Atem names a host
  /// `<host part>-<8 hex>`; a hostname under 12 characters is padded with a
  /// dash and hex filler to exactly 13, and only then is the hostname the
  /// text before that dash. Longer hostnames were cut to 12 and stay whole.
  String get machine {
    final cut = id.lastIndexOf('-');
    if (cut <= 0 || !RegExp(r'^[0-9a-f]{8}$').hasMatch(id.substring(cut + 1))) {
      return id;
    }
    final part = id.substring(0, cut);
    final dash = part.lastIndexOf('-');
    return dash > 0 &&
            part.runes.length == 13 &&
            RegExp(r'^[0-9a-f]+$').hasMatch(part.substring(dash + 1))
        ? part.substring(0, dash)
        : part;
  }

  factory HostSummary.fromJson(Map<String, Object?> json) => HostSummary(
    id: _string(json, 'id'),
    name: _string(json, 'name'),
    platform: _string(json, 'platform'),
    status: json['status'] == null
        ? null
        : _enum(json, 'status', HostStatus.values),
    trustGeneration: json['trustGeneration'] == null
        ? null
        : _integer(json, 'trustGeneration'),
    connectionNotice: json['connectionNotice'] as String?,
    profileNotice: json['profileNotice'] as String?,
    profileReconnectRequired: json['profileReconnectRequired'] == true,
    workspaceLaunchAvailable: json['workspaceLaunchAvailable'] == true,
    lastLaunch: json['lastLaunch'] == null
        ? null
        : LaunchReceipt.fromJson(_object(json['lastLaunch'])),
    attachment: json['attachment'] == null ? null : _string(json, 'attachment'),
    hostName: json['hostName'] as String?,
    pairedOn: json['pairedOn'] as String?,
    machineProof: json['machineProof'] as String?,
    activityChanges: json['activityChanges'] == null
        ? 0
        : _integer(json, 'activityChanges'),
    load: json['load'] == null
        ? null
        : HostLoad.fromJson(_object(json['load'])),
    schedules: _list(json['schedules'] ?? [], Schedule.fromJson, maximum: 64),
    schedulesRead: json['schedulesRead'] == true,
    canSchedule: json['canSchedule'] == true,
  );
}

/// One of the numbers that say how busy a host is, null when its Atem couldn't
/// read it.
typedef HostLoadPart = ({String name, int? percent, bool high});

extension HostLoadWords on HostLoadPart {
  /// "C12", or "C--". 100 is written as 99, so it keeps its two digits.
  String get short =>
      name[0] +
      (percent == null ? '--' : '${math.min(percent!, 99)}'.padLeft(2, '0'));
  String get words => '$name ${percent == null ? '--' : '$percent %'}';
}

/// How busy a host is, as its Atem last said it: percentages.
@immutable
class HostLoad {
  const HostLoad({
    this.cpu,
    this.cpuLong = false,
    this.memory,
    this.disks = const {},
  });
  final int? cpu, memory;

  /// The CPU has been above 90 for five minutes.
  final bool cpuLong;

  /// By session, the disk with the session's folder.
  final Map<String, int> disks;

  factory HostLoad.fromJson(Map<String, Object?> json) => HostLoad(
    cpu: json['cpu'] as int?,
    cpuLong: json['cpuLong'] == true,
    memory: json['memory'] as int?,
    disks: _object(json['disks']).cast<String, int>(),
  );

  List<HostLoadPart> parts(String session) {
    final disk = disks[session];
    return [
      (name: 'CPU', percent: cpu, high: cpuLong),
      (name: 'Memory', percent: memory, high: (memory ?? 0) > 90),
      (name: 'Disk', percent: disk, high: (disk ?? 0) > 90),
    ];
  }
}

@immutable
class RecentChat {
  const RecentChat(
    this.target,
    this.name,
    this.provider,
    this.activitySince, {
    this.agent,
  });
  final AgentTarget target;
  final String name;
  final String provider;
  final int activitySince;
  final AgentSummary? agent;

  factory RecentChat.fromJson(Map<String, Object?> json) => RecentChat(
    AgentTarget.fromJson(_object(json['target'])),
    _string(json, 'name'),
    _string(json, 'provider', empty: true),
    _integer(json, 'activitySince'),
  );

  factory RecentChat.fromAgent(AgentSummary agent) => RecentChat(
    agent.target,
    agent.name,
    agent.provider,
    agent.updatedAt.millisecondsSinceEpoch,
    agent: agent,
  );
}

@immutable
class AgentSummary {
  const AgentSummary({
    required this.target,
    required this.name,
    required this.provider,
    required this.activity,
    required this.lifecycle,
    required this.updatedAt,
    this.preview = '',
    this.connected = false,
    this.chatAvailable = true,
    this.canControl = false,
    this.model,
    this.models = const [],
    this.signInNeeded = false,
  });
  final AgentTarget target;
  final String name;
  final String provider;
  final AgentActivity activity;
  final AgentLifecycle lifecycle;
  final DateTime updatedAt;
  final String preview;
  final bool connected;
  final bool chatAvailable;
  final bool canControl;

  /// The model Atem last set, and the names a controller may switch to.
  final String? model;
  final List<String> models;

  /// The provider answered a prompt with its signed-out text.
  final bool signInNeeded;

  bool get canOpenChat =>
      connected && lifecycle == AgentLifecycle.running && chatAvailable;

  factory AgentSummary.fromJson(Map<String, Object?> json) => AgentSummary(
    target: AgentTarget.fromJson(_object(json['target'])),
    name: _string(json, 'name'),
    provider: _string(json, 'provider'),
    activity: _enum(json, 'activity', AgentActivity.values),
    lifecycle: _enum(json, 'lifecycle', AgentLifecycle.values),
    updatedAt: _date(json['updatedAt']),
    preview: _string(json, 'preview', empty: true),
    connected: _bool(json, 'connected'),
    chatAvailable: json.containsKey('chatAvailable')
        ? _bool(json, 'chatAvailable')
        : true,
    canControl: _bool(json, 'canControl'),
    model: _modelName(json['model']),
    models: _modelNames(json['models']),
    signInNeeded: json['signIn'] == 'needed',
  );
}

@immutable
class ApprovalRule {
  const ApprovalRule({
    required this.id,
    required this.label,
    required this.scope,
  });
  final String id;
  final String label;
  final String scope;
  factory ApprovalRule.fromJson(Map<String, Object?> json) => ApprovalRule(
    id: _string(json, 'id'),
    label: _string(json, 'label'),
    scope: _string(json, 'scope'),
  );
}

@immutable
class SessionRule {
  const SessionRule({
    required this.target,
    required this.rule,
    required this.reviewId,
    required this.canRevoke,
  });
  final AgentTarget target;
  final ApprovalRule rule;
  final String reviewId;
  final bool canRevoke;
  factory SessionRule.fromJson(Map<String, Object?> json) => SessionRule(
    target: AgentTarget.fromJson(_object(json['target'])),
    rule: ApprovalRule.fromJson(_object(json['rule'])),
    reviewId: _string(json, 'reviewId'),
    canRevoke: _bool(json, 'canRevoke'),
  );
}

typedef AskedOption = ({String label, String description});

@immutable
class AskedQuestion {
  const AskedQuestion({
    this.header = '',
    required this.text,
    this.several = false,
    required this.options,
  });
  final String header;
  final String text;

  /// More than one of [options] can be chosen, and own words with them.
  final bool several;
  final List<AskedOption> options;

  factory AskedQuestion.fromJson(Map<String, Object?> json) => AskedQuestion(
    header: _string(json, 'header', empty: true),
    text: _string(json, 'text'),
    several: _bool(json, 'several'),
    options: _list(
      json['options'],
      (option) => (
        label: _string(option, 'label'),
        description: _string(option, 'description', empty: true),
      ),
      maximum: 8,
    ),
  );

  @override
  bool operator ==(Object other) =>
      other is AskedQuestion &&
      header == other.header &&
      text == other.text &&
      several == other.several &&
      listEquals(options, other.options);
  @override
  int get hashCode =>
      Object.hash(header, text, several, Object.hashAll(options));
}

/// The numbers of the options chosen for a question, rising from 0, and the
/// owner's own words, empty without any.
typedef AskAnswer = ({List<int> options, String words});

/// What Claude wants to know before it goes on: up to four questions, or
/// whether its plan is right.
@immutable
class Ask {
  const Ask.questions(this.questions) : plan = null;
  const Ask.plan(String this.plan) : questions = const [];

  final List<AskedQuestion> questions;

  /// Markdown.
  final String? plan;

  /// The most bytes of the owner's words, here and with a denial.
  static const maximumWords = 2048;

  /// Whether [words] can go to the host.
  static bool fits(String words) =>
      utf8.encode(words).length <= maximumWords &&
      !words.runes.any(
        (c) => (c < 32 && c != 9 && c != 10) || (c >= 127 && c <= 159),
      );

  /// Whether [answers] answer all [questions], each as it asks.
  bool takes(List<AskAnswer> answers) =>
      questions.isNotEmpty &&
      answers.length == questions.length &&
      answers.indexed.every((item) {
        final (index, (:options, :words)) = item;
        final question = questions[index];
        final given = options.length + (words.isEmpty ? 0 : 1);
        return (question.several ? given > 0 : given == 1) &&
            options.indexed.every(
              (option) =>
                  option.$2 > (option.$1 == 0 ? -1 : options[option.$1 - 1]) &&
                  option.$2 < question.options.length,
            ) &&
            fits(words);
      });

  /// Null for an ordinary approval.
  static Ask? fromJson(Map<String, Object?> json) => json['plan'] != null
      ? Ask.plan(_string(json, 'plan', maximum: 32768))
      : json['questions'] != null
      ? Ask.questions(
          _list(json['questions'], AskedQuestion.fromJson, maximum: 4),
        )
      : null;

  @override
  bool operator ==(Object other) =>
      other is Ask &&
      plan == other.plan &&
      listEquals(questions, other.questions);
  @override
  int get hashCode => Object.hash(plan, Object.hashAll(questions));
}

enum AskState {
  pending,
  answered,

  /// A plan's yes.
  allowed,
  denied,
  terminal,
  expired,
  closed;

  static AskState parse(Object? state) => switch (state) {
    'pending' => pending,
    'answered' => answered,
    'allowed' || 'always_allowed' || 'auto_allowed' => allowed,
    'denied' => denied,
    'answered_terminal' => terminal,
    'expired' => expired,
    'closed' => closed,
    _ => throw const FormatException('Invalid native state.'),
  };
}

/// What the chat has of a question or plan.
@immutable
class AskRecord {
  const AskRecord({
    required this.id,
    required this.ask,
    required this.state,
    this.answers = const [],
    this.note,
  });
  final String id;
  final Ask ask;
  final AskState state;

  /// One for each question once it is [AskState.answered], also of the
  /// terminal where the host tells them.
  final List<AskAnswer> answers;

  /// The words a denial had.
  final String? note;

  factory AskRecord.fromJson(Map<String, Object?> json) => AskRecord(
    id: _string(json, 'id'),
    ask: Ask.fromJson(json)!,
    state: AskState.parse(json['state']),
    answers: _list(
      json['answers'] ?? const [],
      (answer) => (
        options: List<int>.unmodifiable(answer['options']! as List),
        words: answer['text'] as String? ?? '',
      ),
      maximum: 4,
    ),
    note: json['note'] as String?,
  );
}

@immutable
class ApprovalRequest {
  const ApprovalRequest({
    required this.id,
    required this.target,
    required this.summary,
    required this.command,
    this.expiresAt,
    required this.reviewId,
    required this.canAnswer,
    this.receipt,
    required this.state,
    this.rules = const [],
    this.closeReason,
    this.ask,
  });
  final String id;
  final AgentTarget target;
  final String summary;
  final String command;
  final DateTime? expiresAt;
  final String reviewId;
  final bool canAnswer;
  final ChatRequestStatus? receipt;
  final ApprovalState state;
  final List<ApprovalRule> rules;
  final String? closeReason;

  /// Set when it is no tool to allow, but a question or a plan.
  final Ask? ask;
  bool isPending(DateTime now) =>
      state == ApprovalState.pending &&
      (expiresAt == null || now.isBefore(expiresAt!));
  String get key => '${target.key}:$id';
  factory ApprovalRequest.fromJson(Map<String, Object?> json) {
    final words = toolWords(
      _string(json, 'summary'),
      _string(json, 'command', empty: true),
    );
    return ApprovalRequest(
      id: _string(json, 'id'),
      target: AgentTarget.fromJson(_object(json['target'])),
      summary: words.name,
      command: words.detail,
      expiresAt: _optionalDate(json['expiresAt']),
      reviewId: _string(json, 'reviewId'),
      canAnswer: _bool(json, 'canAnswer'),
      receipt: json['receipt'] == null
          ? null
          : ChatRequestStatus.fromJson(_object(json['receipt'])),
      state: _enum(json, 'state', ApprovalState.values),
      rules: _list(json['rules'], ApprovalRule.fromJson, maximum: 32),
      closeReason: json['closeReason'] as String?,
      ask: Ask.fromJson(json),
    );
  }
}

/// An MCP server's tool in words: `mcp__atem_agora_docs_mcp__search_docs` is
/// "Agora Docs MCP", and "Search docs" below what it was asked. Any other tool
/// stays as it is. The twin of the Mac's `ToolWords`.
({String name, String detail}) toolWords(String tool, String summary) {
  List<String> split(String text) =>
      text.split(RegExp('[_-]')).where((word) => word.isNotEmpty).toList();
  String capital(String text) => text[0].toUpperCase() + text.substring(1);
  final parts = tool.split('__');
  if (parts.length > 2 && parts.first == 'mcp') {
    // Atem's own mark on the servers it gives an agent.
    final server = split(parts[1].replaceFirst(RegExp('^atem[_-]'), ''));
    final use = split(parts.skip(2).join('_'));
    if (server.isNotEmpty && use.isNotEmpty) {
      return (
        name: server
            .map((word) => word.toLowerCase() == 'mcp' ? 'MCP' : capital(word))
            .join(' '),
        detail: [
          if (summary.isNotEmpty && summary != tool) summary,
          capital(use.join(' ')),
        ].join('\n'),
      );
    }
  }
  return (name: tool, detail: summary);
}

@immutable
class ToolActivity {
  const ToolActivity({required this.title, required this.detail});
  final String title;
  final String detail;
  factory ToolActivity.fromJson(Map<String, Object?> json) {
    final words = toolWords(
      _string(json, 'title'),
      _string(json, 'detail', empty: true),
    );
    return ToolActivity(title: words.name, detail: words.detail);
  }
}

/// A file of a message, or one picked for the next.
@immutable
class ChatFile {
  const ChatFile({
    required this.id,
    required this.name,
    required this.size,
    required this.mediaType,
    this.digest,
    this.picture,
    this.removed = false,
  });
  final String id;
  final String name;
  final int size;
  final String mediaType;

  /// Only of a sent file the host still has.
  final String? digest;

  /// Where the small copy of a picture that is on this phone is.
  final String? picture;

  /// Neither the host nor this phone has it any more.
  final bool removed;

  bool get isPicture => mediaType.startsWith('image/');

  /// "84 KB" or "1.2 MB".
  String get sizeLabel {
    final kilobytes = (size / 1000).round();
    if (kilobytes < 1000) return '${size > 0 ? math.max(kilobytes, 1) : 0} KB';
    final megabytes = (size / 1000000).toStringAsFixed(1);
    return '${megabytes.replaceFirst(RegExp(r'\.0$'), '')} MB';
  }

  factory ChatFile.fromJson(Map<String, Object?> json) => ChatFile(
    id: _string(json, 'id'),
    name: _string(json, 'name'),
    size: _integer(json, 'size'),
    mediaType: _string(json, 'mediaType'),
    digest: json['digest'] as String?,
    picture: json['picture'] as String?,
    removed: json['removed'] == true,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'size': size,
    'mediaType': mediaType,
    'digest': digest,
  };
}

/// What became of getting a sent file.
enum FileOutcome {
  /// This phone has it.
  here,
  stopped,

  /// The host doesn't have it any more, as it was sent.
  notFound,

  /// The host isn't connected.
  away,

  /// Twice it wasn't the file that was sent.
  damaged,
}

/// What the card of a sent file says of it: how much has come from its host, or
/// why it hasn't.
typedef ComingFile = ({String id, int? percent, FileOutcome? failure});

enum SendingState {
  sending,

  /// Until the host is back.
  waiting,

  /// The host has it, and the chat will show it.
  sent,

  /// The host keeps it until the agent can take it. Another device may have
  /// sent it.
  kept,

  /// Its text and files belong in the message box again.
  back,

  /// The agent was working when it got it, and reads it at its next step.
  queued,

  /// Another device controls the agent.
  held,

  /// The agent has a menu open, which would take the message's keys.
  menu,
  failed,
}

final _shellCommand = RegExp(
  r'^[\s\p{Z}\p{Cf}\u0085\u034f\u115f\u1160\u17b4\u17b5\u180b-\u180f\u2065\u2800'
  r'\u3164\ufe00-\ufe0f\uffa0\ufff0-\ufff8\u{e0000}-\u{e0fff}]*!',
  unicode: true,
);

/// Whether a host takes a message for a `!` command: its first character that
/// shows something is one. As `isChatCommand` of the apps' client.
bool isShellCommand(String text) => _shellCommand.hasMatch(text);

/// A message the chat doesn't show yet.
@immutable
class SendingMessage {
  const SendingMessage({
    required this.requestId,
    required this.files,
    required this.state,
    this.text = '',
    this.sent = 0,
    this.total = 0,
    this.detail,
    this.reason,
    this.anyway = false,
    this.canCancel = false,
    this.discussed = false,
  });
  final String requestId;
  final String text;
  final List<ChatFile> files;

  /// A real-time discussion sent it.
  final bool discussed;

  /// The bytes of the files on the host, of [total].
  final int sent;
  final int total;
  final SendingState state;

  /// Why it failed, or is back.
  final String? detail;

  /// Why the host keeps it: `task`, `typing`, `approval`, `question`, `menu`
  /// or `agent`.
  final String? reason;

  /// It can go in spite of the text typed in the terminal, with those before
  /// it.
  final bool anyway;

  /// False once the host may have it, unless it is kept there.
  final bool canCancel;

  /// A `!` command. The owner confirms each try.
  bool get isCommand => isShellCommand(text);

  factory SendingMessage.fromJson(Map<String, Object?> json) => SendingMessage(
    requestId: _string(json, 'requestId'),
    text: _string(json, 'text', empty: true, maximum: 32768),
    files: _list(json['files'], ChatFile.fromJson, maximum: 10),
    sent: _integer(json, 'sent'),
    total: _integer(json, 'total'),
    state: _enum(json, 'state', SendingState.values),
    detail: json['detail'] as String?,
    reason: json['reason'] as String?,
    anyway: json['anyway'] == true,
    canCancel: _bool(json, 'canCancel'),
    discussed: _bool(json, 'discussed'),
  );
}

/// What Send Anyway did with the text typed in the terminal: it is in the
/// input again, or a key there brings it back, or nothing went.
enum AnywayResult { done, setAside, notPossible }

/// What the voice AI hears of a chat before its messages.
typedef TalkAbout = ({String agent, String chat, String repo, String host});

/// What the owner and the guests said in an earlier discussion, and what the
/// voice AI said until one of them spoke again.
typedef TalkRound = ({String user, String voice});

/// An agent a discussion can be about: Atem, "Claude on Genie".
typedef TalkAgent = ({AgentTarget target, String chat, String about});

enum TalkPhase { starting, on, over }

/// `talking`: people without the voice AI.
enum TalkActivity {
  starting,
  listening,
  speaking,
  drawing,
  asking,
  confirming,
  muted,
  talking,
  ending,
}

enum TalkEntryKind {
  user,
  guest,
  voice,
  invite,
  asked,
  news,
  trouble,
  card,
  drawing,

  /// Whether the voice AI may read a chat.
  allow,

  /// A guest wants the voice AI to hear them.
  wish,
  switched,
}

enum TalkCardState { open, sending, sent, failed }

/// Among other people it can go, and they stay.
enum TalkVoiceAI { here, coming, gone }

/// Somebody who came with the link.
typedef TalkGuest = ({int id, String name});

/// Where the canvas of a session is: a channel of Agora's Signaling, and this
/// phone's login there.
@immutable
class CanvasPlace {
  const CanvasPlace({
    required this.appId,
    required this.uid,
    required this.channel,
    required this.key,
    required this.token,
    required this.keeper,
    required this.owners,
  });
  final String appId;
  final int uid;
  final String channel;

  /// The messages are encrypted with it.
  final String key;
  final String token;

  /// The owner's device that keeps the canvas, null while none is in.
  final int? keeper;

  /// Everybody else is a guest.
  final Set<int> owners;

  factory CanvasPlace.fromJson(Map<String, Object?> json) => CanvasPlace(
    appId: _string(json, 'appId'),
    uid: _integer(json, 'uid'),
    channel: _string(json, 'channel'),
    key: _string(json, 'key'),
    token: _string(json, 'token', maximum: 8192),
    keeper: json['keeper'] as int?,
    owners: {...(json['owners']! as List).cast<int>()},
  );

  @override
  bool operator ==(Object other) =>
      other is CanvasPlace &&
      (other.appId, other.uid, other.channel, other.key, other.token) ==
          (appId, uid, channel, key, token) &&
      other.keeper == keeper &&
      setEquals(other.owners, owners);

  @override
  int get hashCode => Object.hash(channel, uid, token, keeper);
}

/// What the voice AI draws on the canvas: how many changes, and how many didn't
/// fit.
typedef TalkDrawing = ({bool isDone, int drawn, int leftOut});

/// A line of a real-time discussion, a message the voice AI wants to send,
/// something it draws, or another chat.
@immutable
class TalkEntry {
  const TalkEntry(
    this.id,
    this.kind,
    this.text, {
    this.name = '',
    this.person,
    this.link,
    this.card,
    this.note,
    this.problem,
    this.hasCanvas = false,
    this.drawing,
    this.chat = '',
    this.agent,
    this.knownUpTo,
  });
  final int id;
  final TalkEntryKind kind;
  final String text;

  /// Whose words of a guest's these are, or whose wish, with their ID then.
  final String name;
  final int? person;

  /// Of an invite, null while it is made.
  final String? link;

  /// Only of a card, with who asked for it among other people, and with why
  /// it can't be sent or wasn't.
  final TalkCardState? card;
  final String? note;
  final String? problem;

  /// The canvas goes along with the card's message.
  final bool hasCanvas;
  final TalkDrawing? drawing;

  /// What it asks about, or went to.
  final String chat;

  /// Who that chat's agent is, or whom a card was for: null for the one the
  /// discussion is about.
  final String? agent;

  /// The time of that chat's newest message.
  final DateTime? knownUpTo;

  factory TalkEntry.fromJson(Map<String, Object?> json) {
    final kind = _enum(json, 'kind', TalkEntryKind.values);
    return TalkEntry(
      _integer(json, 'id'),
      kind,
      switch (kind) {
        TalkEntryKind.drawing ||
        TalkEntryKind.allow ||
        TalkEntryKind.wish ||
        TalkEntryKind.switched ||
        TalkEntryKind.invite => '',
        _ => _string(json, 'text', empty: true, maximum: 1000000),
      },
      name: kind == TalkEntryKind.guest || kind == TalkEntryKind.wish
          ? _string(json, 'name')
          : '',
      person: json['person'] as int?,
      link: json['link'] as String?,
      card: kind == TalkEntryKind.card
          ? _enum(json, 'state', TalkCardState.values)
          : null,
      note: json['note'] as String?,
      problem: json['problem'] as String?,
      hasCanvas: json['canvas'] == true,
      drawing: kind == TalkEntryKind.drawing
          ? (
              isDone: json['state'] == 'done',
              drawn: _integer(json, 'drawn'),
              leftOut: _integer(json, 'leftOut'),
            )
          : null,
      chat: json['chat'] as String? ?? '',
      agent: json['agent'] as String?,
      knownUpTo: _moment(json, 'knownUpTo'),
    );
  }

  /// Of a line that is kept.
  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    if (text.isNotEmpty) 'text': text,
    if (name.isNotEmpty) 'name': name,
    if (card case final card?) 'state': card.name,
    if (hasCanvas) 'canvas': true,
    if (drawing case final drawing?) ...{
      'state': drawing.isDone ? 'done' : 'drawing',
      'drawn': drawing.drawn,
      'leftOut': drawing.leftOut,
    },
    if (chat.isNotEmpty) 'chat': chat,
    'agent': ?agent,
  };
}

/// A real-time discussion as the phone's native side has it.
@immutable
class TalkState {
  const TalkState({
    required this.id,
    required this.phase,
    this.activity = TalkActivity.listening,
    this.why = '',
    this.muted = false,
    this.people = const [],
    this.inRoom = false,
    this.voiceAI = TalkVoiceAI.here,
    this.voiceAIWhy = '',
    this.hears,
    this.isChanging = false,
    this.sharesScreen = false,
    this.screenTrouble,
    this.canvas,
    this.startsCanvas = false,
    this.canvasTrouble,
    this.startedAt,
    this.knownUpTo,
    this.entries = const [],
    this.target,
    this.firstAgent,
    this.remembers = 0,
  });

  /// The number it was started with.
  final int id;
  final TalkPhase phase;
  final TalkActivity activity;

  /// Why it is over, empty when the owner ended it.
  final String why;
  final bool muted;

  /// The other people. [inRoom] says whether any could come.
  final List<TalkGuest> people;
  final bool inRoom;

  /// With why it is gone.
  final TalkVoiceAI voiceAI;
  final String voiceAIWhy;

  /// The guest whom it hears, or [isChanging] to. Null is the owner.
  final int? hears;
  final bool isChanging;

  /// The others see it. Else why they don't any more.
  final bool sharesScreen;
  final String? screenTrouble;

  /// Where everybody draws on the chat's canvas. Else whether they soon do, or
  /// why they can't.
  final CanvasPlace? canvas;
  final bool startsCanvas;
  final String? canvasTrouble;
  final DateTime? startedAt;

  /// The time of the first chat's newest message that the voice AI knows.
  final DateTime? knownUpTo;
  final List<TalkEntry> entries;

  /// The cards that need the owner: a message to send, a chat to allow, or a
  /// guest's wish.
  Set<int> get waiting => {
    for (final entry in entries)
      if (entry.kind == TalkEntryKind.allow ||
          entry.kind == TalkEntryKind.wish ||
          entry.card == TalkCardState.open)
        entry.id,
  };

  /// Whose chat it is about now, and whose it was about first.
  final AgentTarget? target;
  final String? firstAgent;

  /// How many rounds of earlier discussions the voice AI knows.
  final int remembers;

  factory TalkState.fromJson(Map<String, Object?> json) {
    final canvas = json['canvas'] == null
        ? const <String, Object?>{}
        : _object(json['canvas']);
    return TalkState(
      id: _integer(json, 'id'),
      phase: _enum(json, 'state', TalkPhase.values),
      activity: _enum(json, 'activity', TalkActivity.values),
      why: json['why'] as String? ?? '',
      muted: _bool(json, 'muted'),
      people: _list(
        json['people'],
        (person) => (id: _integer(person, 'id'), name: _string(person, 'name')),
        maximum: 100,
      ),
      inRoom: _bool(json, 'inRoom'),
      voiceAI: _enum(json, 'voiceAI', TalkVoiceAI.values),
      voiceAIWhy: json['voiceAIWhy'] as String? ?? '',
      hears: json['hears'] as int?,
      isChanging: json['changing'] == true,
      sharesScreen: _bool(json, 'sharing'),
      screenTrouble: json['screenTrouble'] as String?,
      canvas: canvas['state'] == 'together'
          ? CanvasPlace.fromJson(_object(canvas['place']))
          : null,
      startsCanvas: canvas['state'] == 'starting',
      canvasTrouble: canvas['why'] as String?,
      startedAt: _moment(json, 'startedAt'),
      knownUpTo: _moment(json, 'knownUpTo'),
      entries: _list(json['entries'], TalkEntry.fromJson, maximum: 100000),
      target: AgentTarget.fromJson(_object(json['target'])),
      firstAgent: _string(json, 'firstAgent'),
      remembers: json['remembers'] as int? ?? 0,
    );
  }
}

/// The account's open session, wherever it was started, and how many are in it.
typedef FoundSession = ({String session, bool voiceAI, int people});

/// The way into a session: a new one, the account's open one, or somebody
/// else's with the secret part of its link.
@immutable
class SessionDoor {
  const SessionDoor.start() : fields = ('new', '', '');
  const SessionDoor.open(String session) : fields = ('open', session, '');
  const SessionDoor.join(String token, String name)
    : fields = ('link', token, name);
  final (String, String, String) fields;

  Map<String, Object?> toJson() => {
    fields.$1: fields.$2,
    if (fields.$3.isNotEmpty) 'name': fields.$3,
  };
  @override
  bool operator ==(Object other) =>
      other is SessionDoor && other.fields == fields;
  @override
  int get hashCode => fields.hashCode;
}

/// What the user does in a session, for the phone's native side.
@immutable
class SessionAct {
  const SessionAct._(this.method, [this.fields = const {}]);
  SessionAct.mute(bool muted) : this._('muteSession', {'muted': muted});

  /// To be heard by the voice AI, or not any more.
  SessionAct.ask(bool asks) : this._('askInSession', {'asks': asks});
  SessionAct.takeOut(int person)
    : this._('takeOutOfSession', {'person': person});
  static const end = SessionAct._('endSession');

  /// Only this phone. The others go on.
  static const leave = SessionAct._('leaveSession');
  static const addPeople = SessionAct._('addSessionPeople');
  static const turnLinkOff = SessionAct._('turnSessionLinkOff');
  static const shareScreen = SessionAct._('shareSessionScreen');
  static const stopScreen = SessionAct._('stopSessionScreen');
  final String method;
  final Map<String, Object?> fields;
}

/// Somebody else in a session. A guest has a [place], for a colour of their
/// own: no two who are there have the same.
typedef SessionPerson = ({int id, String name, bool isOwner, int place});

enum SessionPhase { starting, on, over }

enum SessionSpeaker { me, person, voiceAI }

/// What was said, as the voice AI wrote it down.
typedef SessionWords = ({int id, SessionSpeaker by, String name, String text});

/// A session as the phone's native side has it.
@immutable
class SessionState {
  const SessionState({
    required this.id,
    required this.phase,
    this.why = '',
    this.isLost = false,
    this.isGuest = false,
    this.hasVoiceAI = false,
    this.muted = false,
    this.session = '',
    this.me = 0,
    this.owner,
    this.place,
    this.people = const [],
    this.speaking = const {},
    this.answering = false,
    this.hears,
    this.asks = false,
    this.wasRefused = false,
    this.link,
    this.screen,
    this.words = const [],
    this.canvas,
    this.sharesScreen = false,
    this.screenTrouble,
    this.trouble,
  });

  /// The number it was started with.
  final int id;
  final SessionPhase phase;

  /// Why it is over, empty when the user ended it. When it [isLost], only this
  /// phone is out.
  final String why;
  final bool isLost;

  /// It is somebody else's.
  final bool isGuest;
  final bool hasVoiceAI;
  final bool muted;

  /// Empty until this phone is in.
  final String session;
  final int me;

  /// Whose it is, null for themselves.
  final String? owner;

  /// This phone's own, as a guest.
  final int? place;

  /// Everybody but this phone.
  final List<SessionPerson> people;

  /// Of them and [me]. The voice AI speaks while it is [answering].
  final Set<int> speaking;
  final bool answering;

  /// Whom the voice AI hears, null while it isn't there. This guest [asks] to
  /// be, or the owner said "Not Now".
  final int? hears;
  final bool asks, wasRefused;

  /// Null while nobody new can join, or nobody asked for one here.
  final String? link;

  /// Whose screen can be seen.
  final int? screen;
  final List<SessionWords> words;
  final CanvasPlace? canvas;

  /// The others see this phone's. Else why they don't any more.
  final bool sharesScreen;
  final String? screenTrouble;

  /// What went wrong last, while it goes on.
  final String? trouble;

  factory SessionState.fromJson(Map<String, Object?> json) => SessionState(
    id: _integer(json, 'id'),
    phase: _enum(json, 'state', SessionPhase.values),
    why: json['why'] as String? ?? '',
    isLost: json['lost'] == true,
    isGuest: _bool(json, 'guest'),
    hasVoiceAI: _bool(json, 'voiceAI'),
    muted: _bool(json, 'muted'),
    session: json['session'] as String? ?? '',
    me: json['me'] as int? ?? 0,
    owner: json['owner'] as String?,
    place: json['place'] as int?,
    people: _list(
      json['people'],
      (person) => (
        id: _integer(person, 'id'),
        name: _string(person, 'name'),
        isOwner: _bool(person, 'owner'),
        place: _integer(person, 'place'),
      ),
      maximum: 100,
    ),
    speaking: {...(json['speaking']! as List).cast<int>()},
    answering: _bool(json, 'answering'),
    hears: json['hears'] as int?,
    asks: json['asks'] == true,
    wasRefused: json['notNow'] == true,
    link: json['link'] as String?,
    screen: json['screen'] as int?,
    words: _list(
      json['words'],
      (words) => (
        id: _integer(words, 'id'),
        by: _enum(words, 'by', SessionSpeaker.values),
        name: words['name'] as String? ?? '',
        text: _string(words, 'text', maximum: 1000000),
      ),
      maximum: 1000,
    ),
    canvas: json['canvas'] == null
        ? null
        : CanvasPlace.fromJson(_object(json['canvas'])),
    sharesScreen: _bool(json, 'sharing'),
    screenTrouble: json['screenTrouble'] as String?,
    trouble: json['trouble'] as String?,
  );
}

DateTime? _moment(Map<String, Object?> json, String key) => json[key] == null
    ? null
    : DateTime.fromMillisecondsSinceEpoch(_integer(json, key));

enum NoteOutcome { done, failed, news }

/// The line Claude Code gives a finished background command, agent or monitor.
@immutable
class ChatNote {
  const ChatNote(this.summary, this.outcome);
  final String summary;
  final NoteOutcome outcome;
}

/// What a `!` command printed, and how it ended where the agent says so.
@immutable
class ShellOutput {
  const ShellOutput(this.text, {this.exitCode});
  final String text;
  final int? exitCode;

  factory ShellOutput.fromJson(Map<String, Object?> json) => ShellOutput(
    _string(json, 'text', empty: true, maximum: 16384),
    exitCode: json['exitCode'] as int?,
  );
}

@immutable
class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.role,
    required this.markdown,
    required this.createdAt,
    this.tools = const [],
    this.asks = const [],
    this.notes = const [],
    this.files = const [],
    this.discussed = false,
    this.command = false,
    this.output,
  });
  final String id;
  final MessageRole role;
  final String markdown;
  final DateTime createdAt;
  final List<ToolActivity> tools;
  final List<AskRecord> asks;
  final List<ChatNote> notes;
  final List<ChatFile> files;

  /// A real-time discussion sent it.
  final bool discussed;

  /// A command of the agent's own, such as /compact, or a shell command that
  /// it ran.
  final bool command;

  /// [markdown] as people read it: what the agent draws isn't text.
  String get words =>
      role == MessageRole.assistant ? withoutCanvas(markdown) : markdown;

  /// Null while a shell command runs, and when its output isn't known.
  final ShellOutput? output;

  /// Somebody ran it in the agent with `!`, here or in its terminal.
  bool get isShell =>
      role == MessageRole.user && command && markdown.startsWith('!');

  // What Claude Code adds to the agent's prompts in tags of its own, the size
  // of each picture, and the lines it puts around pasted text. The Mac's twin is
  // `PromptNote.split`.
  static final _notes = RegExp(
    r'^<(system-reminder|task-notification|agent-message|'
    r'local-command-(?:caveat|stdout|stderr)|'
    r'command-(?:name|message|args|contents))\b[^>\n]*>'
    // Atem may have cut a long one short.
    r'([\s\S]*?)(?:</\1>|(?![\s\S]))'
    r'|^\[Image: (?:original|source)[^\n]*\]$'
    r'|^</?pasted_content[^>\n]*>$',
    multiLine: true,
  );

  static String? _field(String note, String name) {
    final start = note.indexOf('<$name>');
    final end = start < 0 ? -1 : note.indexOf('</$name>', start);
    if (end < 0) return null;
    return note
        .substring(start + name.length + 2, end)
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ');
  }

  static ChatNote? _note(Match match) {
    if (match[1] != 'task-notification') return null;
    final summary = _field(match[2]!, 'summary');
    if (summary == null || summary.isEmpty) return null;
    return ChatNote(summary, switch (_field(match[2]!, 'status')) {
      'completed' => NoteOutcome.done,
      'failed' => NoteOutcome.failed,
      _ => NoteOutcome.news,
    });
  }

  /// The words its sender wrote and a line for each note that has one, or null
  /// when that leaves nothing.
  ChatMessage? get withoutNotes {
    if (role != MessageRole.user || isShell || !_notes.hasMatch(markdown)) {
      return this;
    }
    final words = markdown.replaceAll(_notes, '').trim();
    final notes = _notes.allMatches(markdown).map(_note).nonNulls.toList();
    if (words.isEmpty && tools.isEmpty && notes.isEmpty && files.isEmpty) {
      return null;
    }
    return ChatMessage(
      id: id,
      role: role,
      markdown: words,
      createdAt: createdAt,
      tools: tools,
      notes: notes,
      files: files,
      discussed: discussed,
    );
  }

  factory ChatMessage.fromJson(Map<String, Object?> json) => ChatMessage(
    id: _string(json, 'id'),
    role: _enum(json, 'role', MessageRole.values),
    markdown: _string(json, 'markdown', empty: true, maximum: 262144),
    createdAt: _date(json['createdAt']),
    tools: _list(json['tools'], ToolActivity.fromJson, maximum: 64),
    asks: _list(json['asks'] ?? const [], AskRecord.fromJson, maximum: 64),
    files: _list(json['files'] ?? [], ChatFile.fromJson, maximum: 10),
    discussed: _bool(json, 'discussed'),
    command: json['command'] == true,
    output: json['output'] == null
        ? null
        : ShellOutput.fromJson(_object(json['output'])),
  );
}

/// A task or another agent's message as Atem frames it for the agent
/// (host-work prompt framing v1): a tagged header naming the item and its
/// sender, then the sender's text between the tag's begin and end prompt
/// lines, with a `|` added before lines that look like a tag. Display only:
/// it decides nothing about who sent the text.
@immutable
class FramedPrompt {
  const FramedPrompt._(this.isTask, this.id, this.sender, this.text);
  final bool isTask;
  final String id;

  /// The sender's principal, such as `host:genie`.
  final String sender;
  final String text;

  static final _header = RegExp(
    r'^\[atem ([0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]{4})\] Atem (task|message) '
    r'([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}) '
    r'/ workflow \S+ from ([^\s,]+)',
  );

  static FramedPrompt? parse(String text) {
    final lines = text.split('\n');
    final header = _header.firstMatch(lines.first);
    if (header == null) return null;
    final tag = '[atem ${header[1]}]';
    final begin = RegExp(
      '^${RegExp.escape(tag)} begin prompt \\(\\d+ bytes?\\)\$',
    );
    final start = lines.indexWhere(begin.hasMatch);
    if (start < 0) return null;
    final end = lines.indexOf('$tag end prompt', start + 1);
    if (end < 0) return null;
    final prompt = lines.sublist(start + 1, end).map(_unescape).join('\n');
    return FramedPrompt._(header[2] == 'task', header[3]!, header[4]!, prompt);
  }

  // Atem's fold also catches look-alike letters; a line it escaped that
  // this misses keeps its `|`, which only shows.
  static String _unescape(String line) {
    if (!line.startsWith('|')) return line;
    final rest = line.substring(1);
    final probe = rest.replaceFirst(RegExp(r'^\|*\s*'), '').toLowerCase();
    return probe.startsWith('[atem') || probe.startsWith('[atern')
        ? rest
        : line;
  }
}

@immutable
class ChatRequestStatus {
  const ChatRequestStatus(this.id, this.status, this.detail);
  final String id;
  final String status;
  final String? detail;

  String get label => switch (status) {
    'pending' => 'Waiting for receipt',
    'outcome_unknown' => 'Outcome unknown',
    'accepted' => 'Accepted',
    'executing' => 'Running',
    'completed' => 'Completed',
    'rejected' => 'Declined',
    _ => status,
  };

  factory ChatRequestStatus.fromJson(Map<String, Object?> json) =>
      ChatRequestStatus(
        _string(json, 'requestId'),
        _string(json, 'status'),
        json['detail'] as String?,
      );
}

/// An agent's task: its entry in the host's activity list, which holds no
/// text, with what this phone knows of it.
@immutable
class AgentTask {
  const AgentTask(this.entry, {this.prompt, this.mine = false});
  final ActivityEntry entry;

  /// Only the words this phone sent in this run: no task text is saved.
  final String? prompt;

  /// This phone sent it.
  final bool mine;

  String get id => entry.id;

  /// "from Genie". [hosts] is every paired host's name by its ID.
  String sender(Map<String, String> hosts) {
    final host = entry.fromHost;
    if (mine) return 'from this phone';
    return 'from ${host == null ? 'Astation' : hosts[host] ?? host}';
  }

  factory AgentTask.fromJson(Map<String, Object?> json) => AgentTask(
    ActivityEntry.fromJson(json),
    prompt: json['prompt'] as String?,
    mine: json['mine'] == true,
  );
}

enum ScheduleState { active, paused, ended }

/// What a person decides about a schedule.
enum ScheduleAct {
  pause('pause'),
  resume('resume'),
  renew('renew'),
  letEnd('let_end'),
  end('end');

  const ScheduleAct(this.wire);
  final String wire;
}

/// Why a due run waits, or was missed.
enum ScheduleReason {
  noAgentRunning('no agent is running', 'No agent was running'),
  agentNotReady('the agent isn’t ready', 'The agent wasn’t ready'),
  agentWorking('the agent is working', 'The agent was working'),
  hostNotReady('the host isn’t ready', 'The host wasn’t ready'),
  runNotOver('the earlier run isn’t over', 'The earlier run wasn’t over'),
  byOwner('it was paused or changed', 'It was paused or changed');

  const ScheduleReason(this.waits, this.missed);
  final String waits, missed;

  static ScheduleReason parse(Object? wire) => values.firstWhere(
    (reason) =>
        reason.name.replaceAllMapped(
          RegExp('[A-Z]'),
          (letter) => '_${letter[0]!.toLowerCase()}',
        ) ==
        wire,
    orElse: () => throw const FormatException('Invalid native reason.'),
  );
}

/// A due run without a task: it waits, or it was missed.
typedef ScheduleDue = ({DateTime at, ScheduleReason reason});

/// How often a task runs and for how long, from [firstAt] or, without it, from
/// now.
typedef ScheduleTiming = ({Duration every, Duration length, DateTime? firstAt});

/// One run of a schedule: a task of its own.
@immutable
class ScheduleRun {
  const ScheduleRun(this.task, {required this.at, this.answer});

  /// As an item of the host's activity list, made when it was due.
  final ActivityEntry task;

  /// When it last changed.
  final DateTime at;

  /// The start of a completed run's answer.
  final String? answer;

  factory ScheduleRun.fromJson(Map<String, Object?> json, String sender) =>
      ScheduleRun(
        ActivityEntry.fromJson({
          ...json,
          'kind': MessageKind.task.name,
          'from': sender,
          'n': 1,
          'createdAt': json['dueAt'],
        }),
        at: _time(json, 'at'),
        answer: json['answer'] as String?,
      );
}

/// A task its host runs again and again (Atem's messages and tasks contract,
/// section 16).
@immutable
class Schedule {
  const Schedule({
    required this.id,
    required this.rev,
    required this.provider,
    required this.folder,
    this.session,
    required this.text,
    required this.every,
    required this.length,
    required this.run,
    required this.startsAt,
    required this.endsAt,
    this.state = ScheduleState.active,
    this.senderRemoved = false,
    this.asksRenewal = false,
    this.mayRenew = false,
    this.nextAt,
    this.waits,
    this.done = 0,
    this.failed = 0,
    this.missed = 0,
    this.failures = 0,
    this.last,
    this.lastMissed,
    this.endedAt,
    this.endedBy,
  });

  /// Atem's limits.
  static const shortestInterval = Duration(hours: 1),
      longestInterval = Duration(days: 30),
      shortestLength = Duration(days: 1),
      longestLength = Duration(days: 90),
      longestWait = Duration(days: 30);

  final String id;

  /// A change names the one last read. The host can change most of the rest
  /// under the same one.
  final int rev;

  /// Of the agent it was made for, as [folder] is.
  final String provider;
  final String folder;

  /// The one a run would go to now. Null while no agent matches.
  final String? session;

  /// The start of its text.
  final String text;
  final Duration every, length;

  /// How long one run may take.
  final Duration run;
  final DateTime startsAt, endsAt;
  final ScheduleState state;

  /// Paused by its host, since the device that made it was removed.
  final bool senderRemoved;
  final bool asksRenewal, mayRenew;
  final DateTime? nextAt;
  final ScheduleDue? waits;
  final int done, failed, missed;

  /// How many of its last runs in a row failed.
  final int failures;
  final ScheduleRun? last;
  final ScheduleDue? lastMissed;

  /// When its host ended it, null before that.
  final DateTime? endedAt;

  /// The device it was ended on, null when its time came.
  final String? endedBy;

  String get shownText => cut(text);

  /// A text as its host gave it, which may be only the start: it cuts one at 256
  /// bytes, before a character that doesn't fit.
  static String cut(String text) =>
      utf8.encode(text).length > 252 ? '$text…' : text;

  /// It waits for the owner's word.
  bool get asks => asksRenewal || senderRemoved;

  factory Schedule.fromJson(Map<String, Object?> json) {
    final sender = _string(json, 'sender');
    Duration span(String key) => Duration(milliseconds: _integer(json, key));
    ScheduleDue? due(String key) => switch (json[key]) {
      null => null,
      final row => (
        at: _time(_object(row), 'dueAt'),
        reason: ScheduleReason.parse(_object(row)['reason']),
      ),
    };
    return Schedule(
      id: _string(json, 'id'),
      rev: _integer(json, 'rev'),
      provider: _string(json, 'provider'),
      folder: _string(json, 'cwd', empty: true),
      session: json['session'] as String?,
      text: _string(json, 'text'),
      every: span('every'),
      length: span('length'),
      run: span('run'),
      startsAt: _time(json, 'startsAt'),
      endsAt: _time(json, 'endsAt'),
      state: _enum(json, 'state', ScheduleState.values),
      senderRemoved: json['reason'] == 'sender_removed',
      asksRenewal: _bool(json, 'asksRenewal'),
      mayRenew: _bool(json, 'mayRenew'),
      nextAt: json['nextAt'] == null ? null : _time(json, 'nextAt'),
      waits: due('waits'),
      done: _integer(json, 'done'),
      failed: _integer(json, 'failed'),
      missed: _integer(json, 'missed'),
      failures: _integer(json, 'failures'),
      last: json['last'] == null
          ? null
          : ScheduleRun.fromJson(_object(json['last']), sender),
      lastMissed: due('lastMissed'),
      endedAt: json['endedAt'] == null ? null : _time(json, 'endedAt'),
      endedBy: json['endedBy'] as String?,
    );
  }

  /// A page reads the runs again when one of these is another.
  List<Object?> get _state => [
    rev,
    session,
    text,
    endsAt,
    state,
    asksRenewal,
    mayRenew,
    nextAt,
    waits,
    done,
    failed,
    missed,
    failures,
    last?.task.id,
    last?.task.status,
    last?.task.reason,
    last?.at,
    last?.answer,
    lastMissed,
  ];

  @override
  bool operator ==(Object other) =>
      other is Schedule && id == other.id && listEquals(_state, other._state);

  @override
  int get hashCode => Object.hash(id, Object.hashAll(_state));
}

/// A schedule as its host has it now, with its whole text and its last runs,
/// newest first.
@immutable
class ScheduleDetail {
  const ScheduleDetail(this.schedule, this.text, this.runs);
  final Schedule schedule;
  final String text;
  final List<ScheduleRun> runs;

  factory ScheduleDetail.fromJson(Map<String, Object?> json) {
    final schedule = _object(json['schedule']);
    return ScheduleDetail(
      Schedule.fromJson(schedule),
      _string(json, 'text', maximum: 32768),
      _list(
        json['runs'],
        (run) => ScheduleRun.fromJson(run, _string(schedule, 'sender')),
        maximum: 64,
      ),
    );
  }
}

/// What stands above the oldest message the chat shows.
enum EarlierMessages { none, available, loading, failed }

@immutable
class Conversation {
  const Conversation({
    required this.target,
    this.messages = const [],
    this.sending = const [],
    this.loading = false,
    this.earlier = EarlierMessages.none,
    this.canRetryChat = false,
    this.controlLease,
    this.requestControlAttachment,
    this.interruptReview,
    this.notice,
    this.canSendTask = false,
    this.taskNotice,
    this.tasks = const [],
  });
  final AgentTarget target;
  final List<ChatMessage> messages;

  /// Messages on their way, oldest first. They keep a conversation
  /// listed while its host is away.
  final List<SendingMessage> sending;
  final bool loading;
  final EarlierMessages earlier;
  final bool canRetryChat;
  final String? controlLease;
  final String? requestControlAttachment;
  final String? interruptReview;
  final String? notice;

  /// Whether the host takes a task for this agent; [taskNotice] says why not.
  final bool canSendTask;
  final String? taskNotice;

  /// Newest first.
  final List<AgentTask> tasks;

  /// The words of each task the chat shows, by its ID.
  Map<String, String> get framedTasks => {
    for (final message in messages)
      if (message.role == MessageRole.user)
        if (FramedPrompt.parse(message.markdown) case final framed?
            when framed.isTask)
          framed.id: framed.text,
  };
  factory Conversation.fromJson(Map<String, Object?> json) => Conversation(
    target: AgentTarget.fromJson(_object(json['target'])),
    messages: [
      for (final message in _list(
        json['messages'],
        ChatMessage.fromJson,
        maximum: 500,
      ))
        ?message.withoutNotes,
    ],
    sending: _list(json['sending'] ?? [], SendingMessage.fromJson, maximum: 64),
    loading: _bool(json, 'loading'),
    earlier: _enum(json, 'earlier', EarlierMessages.values),
    canRetryChat:
        json.containsKey('canRetryChat') && _bool(json, 'canRetryChat'),
    controlLease: json['controlLease'] as String?,
    requestControlAttachment: json['requestControlAttachment'] as String?,
    interruptReview: json['interruptReview'] as String?,
    notice: json['notice'] as String?,
    canSendTask: json.containsKey('canSendTask') && _bool(json, 'canSendTask'),
    taskNotice: json['taskNotice'] as String?,
    tasks: _list(json['tasks'] ?? [], AgentTask.fromJson, maximum: 32),
  );
}

/// The provider sign-in a launch is waiting on (`report.check == 'signing_in'`).
@immutable
class LaunchSignIn {
  const LaunchSignIn({
    required this.provider,
    required this.state,
    this.kinds = const [],
    this.url,
    this.domain,
    this.code,
    this.userCode,
    this.expiresAt,
  });

  /// `claude` or `codex`.
  final String provider;

  /// `choose`, `opening`, `open` or `verifying`.
  final String state;

  /// With `choose`: the offered `claudeai`, `console` and `sso` kinds.
  final List<String> kinds;

  /// With `open`: an https link whose host is [domain], on the provider's list.
  final Uri? url;
  final String? domain;

  /// With `open`: `required` (paste the page's code) or `none` (confirm
  /// [userCode] on the page).
  final String? code;
  final String? userCode;
  final DateTime? expiresAt;

  static const signInDomains = {
    'claude': {'claude.ai', 'console.anthropic.com', 'platform.claude.com'},
    'codex': {'auth.openai.com'},
  };

  factory LaunchSignIn.fromJson(Map<String, Object?> json) {
    final provider = _string(json, 'provider');
    final state = _string(json, 'state');
    final domains = signInDomains[provider];
    if (domains == null ||
        !const {'choose', 'opening', 'open', 'verifying'}.contains(state)) {
      throw const FormatException('Invalid sign-in.');
    }
    final expiresAt = json['expiresAt'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            _integer(json, 'expiresAt'),
            isUtc: true,
          );
    if (state == 'choose') {
      const all = ['claudeai', 'console', 'sso'];
      final kinds = json['kinds'] == null
          ? all
          : _strings(json['kinds'], all.toSet(), maximum: all.length);
      if (provider != 'claude' || kinds.isEmpty) {
        throw const FormatException('Invalid sign-in choice.');
      }
      return LaunchSignIn(
        provider: provider,
        state: state,
        kinds: kinds,
        expiresAt: expiresAt,
      );
    }
    if (state != 'open') {
      return LaunchSignIn(
        provider: provider,
        state: state,
        expiresAt: expiresAt,
      );
    }
    final domain = _string(json, 'domain', maximum: 253);
    final link = _string(json, 'url');
    final code = _string(json, 'code');
    final userCode = code == 'none' ? _string(json, 'userCode') : null;
    // The client core's reading: the text up to the first `/`, `?` or `#`
    // after `https://` is exactly [domain], so a port or userinfo never matches.
    final authority = link.startsWith('https://')
        ? link.substring(8).split(RegExp(r'[/?#]')).first
        : null;
    if (link.length > 4096 ||
        !RegExp(r'^[\x21-\x7e]+$').hasMatch(link) ||
        authority != domain ||
        Uri.tryParse(link) == null ||
        !domains.contains(domain) ||
        !const {'required', 'none'}.contains(code) ||
        (userCode != null &&
            !RegExp(r'^[\x21-\x7e]{1,64}$').hasMatch(userCode))) {
      throw const FormatException('Invalid sign-in link.');
    }
    return LaunchSignIn(
      provider: provider,
      state: state,
      url: Uri.parse(link),
      domain: domain,
      code: code,
      userCode: userCode,
      expiresAt: expiresAt,
    );
  }
}

/// How a launch signs in to its provider, and the model it used.
@immutable
class LaunchReport {
  const LaunchReport({
    required this.mode,
    required this.check,
    this.model,
    this.refusal,
    this.signIn,
  });

  /// `none`, `env`, `oauth` or `credentials`.
  final String mode;

  /// `pending`, `key`, `signed_in`, `signing_in`, `not_checked` or `refused`.
  final String check;
  final String? model;

  /// With `refused`: `no_key`, `settings_key`, `settings_args`,
  /// `sign_in_failed`, `sign_in_expired`, `sign_in_link_rejected`,
  /// `sign_in_canceled`, or for `credentials` `cred_locked`, `cred_no_grant`,
  /// `cred_integrity`, `cred_unavailable` or `codex_args`.
  final String? refusal;
  final LaunchSignIn? signIn;

  /// Anything outside the contract hides the whole report.
  static LaunchReport? tryParse(Object? value) {
    if (value == null) return null;
    try {
      return LaunchReport._fromJson(_object(value));
    } on FormatException {
      return null;
    }
  }

  factory LaunchReport._fromJson(Map<String, Object?> json) {
    final mode = _string(json, 'mode');
    final check = _string(json, 'check');
    final refusal = json['refusal'] == null ? null : _string(json, 'refusal');
    final model = json['model'];
    if (!const {'none', 'env', 'oauth', 'credentials'}.contains(mode) ||
        !const {
          'pending',
          'key',
          'signed_in',
          'signing_in',
          'not_checked',
          'refused',
        }.contains(check) ||
        (model != null && _modelName(model) == null) ||
        (check == 'refused') != (refusal != null) ||
        (refusal != null &&
            !const {
              'no_key',
              'settings_key',
              'settings_args',
              'sign_in_failed',
              'sign_in_expired',
              'sign_in_link_rejected',
              'sign_in_canceled',
              'cred_locked',
              'cred_no_grant',
              'cred_integrity',
              'cred_unavailable',
              'codex_args',
            }.contains(refusal)) ||
        (check == 'signing_in') != (json['signIn'] != null)) {
      throw const FormatException('Invalid launch report.');
    }
    return LaunchReport(
      mode: mode,
      check: check,
      model: model as String?,
      refusal: refusal,
      signIn: check == 'signing_in'
          ? LaunchSignIn.fromJson(_object(json['signIn']))
          : null,
    );
  }
}

@immutable
class LaunchReceipt {
  const LaunchReceipt({
    required this.requestId,
    required this.status,
    this.target,
    this.refusalCode,
    this.report,
    this.detail,
  });
  final String requestId;
  final String status;
  final AgentTarget? target;
  final String? refusalCode;
  final LaunchReport? report;

  /// Why a `failed` launch failed, as the host wrote it (a fixed text
  /// naming no path).
  final String? detail;

  bool get pending => status == 'pending' || status == 'starting';

  bool get signingIn => pending && report?.signIn != null;

  LaunchReceipt updatedBy(LaunchReceipt? next) {
    if (!pending ||
        next == null ||
        next.requestId != requestId ||
        (target != null && next.target != target) ||
        next.status == 'pending') {
      return this;
    }
    // A reply without a report carries less, not contrary, information.
    if (next.report == null && report != null) {
      return LaunchReceipt(
        requestId: next.requestId,
        status: next.status,
        target: next.target,
        refusalCode: next.refusalCode,
        report: report,
        detail: next.detail,
      );
    }
    return next;
  }

  factory LaunchReceipt.fromJson(Map<String, Object?> json) {
    final status = _string(json, 'status');
    final target = json['target'] == null
        ? null
        : AgentTarget.fromJson(_object(json['target']));
    if (!const {
          'pending',
          'starting',
          'started',
          'failed',
          'outcome_unknown',
          'refused',
        }.contains(status) ||
        (status == 'started' && target == null)) {
      throw const FormatException('Invalid host launch receipt.');
    }
    return LaunchReceipt(
      requestId: _string(json, 'requestId'),
      status: status,
      target: target,
      refusalCode: status == 'refused' ? json['refusalCode'] as String? : null,
      report: LaunchReport.tryParse(json['report']),
      detail: switch (json['detail']) {
        final String text
            when status == 'failed' &&
                text.trim().isNotEmpty &&
                text.length <= 1024 =>
          text,
        _ => null,
      },
    );
  }
}

@immutable
class LaunchProfile {
  const LaunchProfile({
    required this.host,
    required this.id,
    required this.name,
    required this.provider,
    required this.revision,
    this.auth = const [],
    this.model,
    this.models = const [],
  });
  final String host;
  final String id;
  final String name;
  final String provider;
  final int revision;

  /// Approved sign-in modes (`env`, `oauth`, `none`); the first is the
  /// default. Empty when the host does not report modes.
  final List<String> auth;
  final String? model;
  final List<String> models;

  /// The models a launch may pick from.
  List<String> get modelChoices => models.isNotEmpty ? models : [?model];

  factory LaunchProfile.fromJson(Map<String, Object?> json) {
    var model = _modelName(json['model']);
    var models = _modelNames(json['models']);
    if (model != null && models.isNotEmpty && !models.contains(model)) {
      model = null;
      models = const [];
    }
    List<String> auth;
    try {
      auth = json['auth'] == null
          ? const []
          : _strings(json['auth'], const {
              'env',
              'oauth',
              'none',
              'credentials',
            }, maximum: 4);
    } on FormatException {
      auth = const [];
    }
    return LaunchProfile(
      host: _string(json, 'host'),
      id: _string(json, 'id'),
      name: _string(json, 'name'),
      provider: _string(json, 'provider'),
      revision: _integer(json, 'revision'),
      auth: auth,
      model: model,
      models: models,
    );
  }
}

@immutable
class LaunchWorkspace {
  const LaunchWorkspace({
    required this.host,
    required String this.id,
    required this.root,
    required this.path,
    this.repo,
  }) : browseScope = null;
  LaunchWorkspace._folder(
    WorkspaceBrowseScope scope,
    this.root,
    this.path, {
    this.id,
    this.repo,
  }) : host = scope.host,
       browseScope = scope;
  final String host;
  final String? id;
  final String root;
  final String path;

  /// The repo it is in, as the host names it, or null. Compared by its key,
  /// `AccountGroup.keyOf`.
  final String? repo;
  final WorkspaceBrowseScope? browseScope;
  Map<String, String> get selection =>
      id == null ? {'root': root, 'path': path} : {'id': id!};
}

typedef WorkspaceBrowseScope = ({
  String context,
  int generation,
  String host,
  int trust,
  String attachment,
  String head,
});

class WorkspaceCatalog {
  const WorkspaceCatalog(
    this.scope,
    this.roots,
    this.workspaces, {
    this.more = false,
    this.unavailableIds = const {},
    this.unavailablePaths = const {},
  });
  final WorkspaceBrowseScope scope;
  final List<String> roots;
  final List<LaunchWorkspace> workspaces;
  final Set<String> unavailableIds;
  final Set<(String, String)> unavailablePaths;
  final bool more;

  factory WorkspaceCatalog.fromJson(
    WorkspaceBrowseScope scope,
    Map<String, Object?> json,
  ) {
    final roots = json['roots'];
    if (json['kind'] != 'workspaces' ||
        roots is! List ||
        roots.length > 64 ||
        roots.any((item) => item is! String || item.isEmpty) ||
        roots.toSet().length != roots.length) {
      throw const FormatException('Invalid workspace list.');
    }
    final rows = _list(json['workspaces'], (row) => row, maximum: 256);
    if (rows.any((row) => _string(row, 'path', empty: true).isEmpty)) {
      throw const FormatException('A workspace must be below its root.');
    }
    // The wire list is sorted by ID. Present recently used workspaces first.
    final ready = rows.where((row) => row['state'] == 'ready').toList()
      ..sort((a, b) {
        final lastUsed = _integer(a, 'last_used');
        final byRecency = _integer(b, 'last_used').compareTo(lastUsed);
        return byRecency != 0
            ? byRecency
            : _string(a, 'id').compareTo(_string(b, 'id'));
      });
    final choices = [
      for (final row in ready)
        LaunchWorkspace(
          host: scope.host,
          id: _string(row, 'id'),
          root: _string(row, 'root'),
          path: _string(row, 'path'),
          repo: row['repo'] as String?,
        ),
    ];
    final unavailable = rows.where((row) => row['state'] != 'ready');
    return WorkspaceCatalog(
      scope,
      List.unmodifiable(roots.cast<String>()),
      List.unmodifiable(choices),
      unavailableIds: Set.unmodifiable({
        for (final row in unavailable) _string(row, 'id'),
      }),
      unavailablePaths: Set.unmodifiable({
        for (final row in unavailable)
          (_string(row, 'root'), _string(row, 'path')),
      }),
      more: _bool(json, 'more'),
    );
  }
}

class WorkspaceFolder {
  const WorkspaceFolder(
    this.name, {
    this.repo,
    this.workspaceId,
    this.inUse = false,
  });
  final String name;

  /// As [LaunchWorkspace.repo], for a checkout only.
  final String? repo;
  final String? workspaceId;
  final bool inUse;

  static bool validName(String name) =>
      name.isNotEmpty &&
      !name.startsWith('.') &&
      !name.contains('/') &&
      !name.contains(RegExp(r'[\x00-\x1f\x7f-\x9f]')) &&
      utf8.encode(name).length <= 255;

  factory WorkspaceFolder.fromJson(Map<String, Object?> json) {
    final name = _string(json, 'name');
    if (!validName(name)) {
      throw const FormatException('Invalid workspace folder.');
    }
    return WorkspaceFolder(
      name,
      repo: json['repo'] == null ? null : _string(json, 'repo'),
      workspaceId: json['workspace_id'] as String?,
      inUse: _bool(json, 'in_use'),
    );
  }
}

class WorkspaceDirectory {
  WorkspaceDirectory(
    WorkspaceBrowseScope scope,
    String root,
    String path,
    this.folders, {
    this.more = false,
  }) : workspace = LaunchWorkspace._folder(scope, root, path);
  final LaunchWorkspace workspace;
  final List<WorkspaceFolder> folders;
  final bool more;

  /// [repo] is the one this directory is in, which holds a folder that isn't a
  /// checkout itself.
  LaunchWorkspace child(WorkspaceFolder folder, {String? repo}) =>
      LaunchWorkspace._folder(
        workspace.browseScope!,
        workspace.root,
        workspace.path.isEmpty
            ? folder.name
            : '${workspace.path}/${folder.name}',
        id: folder.workspaceId,
        repo: folder.repo ?? repo,
      );

  LaunchWorkspace? childNamed(
    String name,
    WorkspaceCatalog catalog, {
    String? repo,
  }) {
    if (!more ||
        catalog.scope != workspace.browseScope ||
        !WorkspaceFolder.validName(name)) {
      return null;
    }
    final listed = folders.where((folder) => folder.name == name).firstOrNull;
    final childWorkspace = child(listed ?? WorkspaceFolder(name), repo: repo);
    if (utf8.encode(childWorkspace.path).length > 1024) return null;
    if (listed != null) return childWorkspace;
    return catalog.workspaces
            .where(
              (saved) =>
                  saved.root == childWorkspace.root &&
                  saved.path == childWorkspace.path,
            )
            .firstOrNull ??
        childWorkspace;
  }

  factory WorkspaceDirectory.fromJson(
    WorkspaceBrowseScope scope,
    Map<String, Object?> json,
  ) {
    final folders = _list(
      json['entries'],
      WorkspaceFolder.fromJson,
      maximum: 256,
    );
    if (json['kind'] != 'browse' ||
        folders.map((folder) => folder.name).toSet().length != folders.length) {
      throw const FormatException('The host returned duplicate folders.');
    }
    return WorkspaceDirectory(
      scope,
      _string(json, 'root'),
      _string(json, 'path', empty: true),
      folders,
      more: _bool(json, 'more'),
    );
  }
}

@immutable
class TrustedDevice {
  const TrustedDevice(
    this.genesis,
    this.head,
    this.device,
    this.roles, {
    this.name = '',
    this.online = false,
    this.lastSeen,
  });
  final String genesis, head, device;
  final List<String> roles;

  /// Station's name for the device, or empty. Shown only, as [online] and
  /// [lastSeen] are: Station isn't trusted for identity, so every action uses
  /// [device].
  final String name;

  /// What Station said of the device when this phone last connected to it.
  final bool online;

  /// Null when Station didn't say.
  final DateTime? lastSeen;

  factory TrustedDevice.fromJson(Map<String, Object?> json) {
    final genesis = _string(json, 'genesis');
    final head = _string(json, 'head');
    final roles = json['roles'];
    final hash = RegExp(r'^[0-9a-f]{64}$');
    if (!hash.hasMatch(genesis) ||
        !hash.hasMatch(head) ||
        roles is! List ||
        !roles.contains('view') ||
        roles.toSet().length != roles.length ||
        roles.any(
          (role) => !const {'view', 'control', 'manage'}.contains(role),
        )) {
      throw const FormatException('Invalid trusted device.');
    }
    final name = json['name'];
    final seen = json['lastSeen'];
    return TrustedDevice(
      genesis,
      head,
      _string(json, 'device'),
      List.unmodifiable(roles.cast<String>()),
      name: name is String && name.length <= 128 ? name : '',
      online: json['online'] == true,
      // Unix seconds, up to the year 9999.
      lastSeen: seen is int && seen > 0 && seen < 253402300800
          ? DateTime.fromMillisecondsSinceEpoch(seen * 1000, isUtc: true)
          : null,
    );
  }
}

/// A same-account device asking to manage this account. Native code verified the
/// request's own signature and shows it once Station's schedule says a phone is due.
@immutable
class ManagerRequestNotice {
  const ManagerRequestNotice(this.id, this.name, this.device, this.expires);
  final String id, name, device;
  final DateTime expires;

  factory ManagerRequestNotice.fromJson(Map<String, Object?> json) {
    final id = _string(json, 'id');
    if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(id)) {
      throw const FormatException('Invalid manager request.');
    }
    return ManagerRequestNotice(
      id,
      _string(json, 'name', maximum: 80),
      _string(json, 'device', maximum: 128),
      DateTime.fromMillisecondsSinceEpoch(
        _integer(json, 'expires'),
        isUtc: true,
      ),
    );
  }
}

/// The offer of manager access this manager phone made, while it's open or
/// accepted and not yet finished. Other device-list changes wait for it.
@immutable
class SentManagerOffer {
  const SentManagerOffer(this.device, this.expires, this.accepted);
  final String device;
  final DateTime expires;
  final bool accepted;

  factory SentManagerOffer.fromJson(Map<String, Object?> json) =>
      SentManagerOffer(
        _string(json, 'device', maximum: 128),
        DateTime.fromMillisecondsSinceEpoch(
          _integer(json, 'expires'),
          isUtc: true,
        ),
        _bool(json, 'accepted'),
      );
}

enum ManagerOfferState {
  none,
  waiting,
  added,
  declined,
  withdrawn,
  expired,
  changed,
}

/// Where this phone's offer stands after a native step. [notice] says when a
/// new manager's account keys weren't sent.
@immutable
class ManagerOfferProgress {
  const ManagerOfferProgress(
    this.state, {
    this.device,
    this.expires,
    this.notice,
  });
  final ManagerOfferState state;
  final String? device;
  final DateTime? expires;
  final String? notice;

  factory ManagerOfferProgress.fromJson(Map<String, Object?> json) {
    final state = _enum(json, 'state', ManagerOfferState.values);
    final device = json['device'];
    final expires = json['expires'];
    final notice = json['notice'];
    if ((state == ManagerOfferState.none) != (device == null) ||
        (device != null && (device is! String || device.isEmpty)) ||
        (state == ManagerOfferState.waiting) != (expires != null) ||
        (notice != null && (notice is! String || notice.length > 512))) {
      throw const FormatException('Invalid manager offer.');
    }
    return ManagerOfferProgress(
      state,
      device: device as String?,
      expires: expires == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              _integer(json, 'expires'),
              isUtc: true,
            ),
      notice: notice as String?,
    );
  }
}

@immutable
class DeviceRecoveryRequest {
  const DeviceRecoveryRequest(
    this.genesis,
    this.head,
    this.target,
    this.device,
    this.roles,
  );
  final String genesis, head, target, device;
  final List<String> roles;

  factory DeviceRecoveryRequest.fromJson(Map<String, Object?> json) {
    final hashes = [
      'genesis',
      'head',
      'target',
    ].map((key) => _string(json, key)).toList();
    final roles = json['roles'];
    if (hashes.any((hash) => !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) ||
        roles is! List ||
        roles.isEmpty ||
        roles.length > 3 ||
        roles.any(
          (role) => !const {'control', 'manage', 'view'}.contains(role),
        )) {
      throw const FormatException('Invalid device recovery request.');
    }
    return DeviceRecoveryRequest(
      hashes[0],
      hashes[1],
      hashes[2],
      _string(json, 'device'),
      List<String>.from(roles),
    );
  }
}

enum IntegrationChange {
  approve('Review access'),
  enrollSDK('Review SDK key'),
  renew('Renew access'),
  restrictSessions('Restrict sessions');

  const IntegrationChange(this.label);
  final String label;
  bool get enrolls => this == approve || this == enrollSDK;
}

enum IntegrationCleanup {
  revoking('revoking'),
  revoked('revoked'),
  awaitingHost('Revoked · waiting for host confirmation'),
  stationRemoved('Station removed');

  const IntegrationCleanup(this.label);
  final String label;

  factory IntegrationCleanup.fromJson(Map? data) {
    if (data == null ||
        data['pendingHostRevocation'] is! bool ||
        data['stationRemoved'] is! bool) {
      throw const FormatException('Invalid revocation status.');
    }
    if (data['state'] == 'revoking') return revoking;
    if (data['state'] != 'revoked') {
      throw const FormatException('Invalid revocation status.');
    }
    if (data['pendingHostRevocation'] == true) return awaitingHost;
    if (data['stationRemoved'] == true) return stationRemoved;
    return revoked;
  }
}

@immutable
class IntegrationOverview {
  IntegrationOverview.fromJson(Map<String, Object?> json)
    : records = _list(json['records'], PhoneIntegration.fromJson, maximum: 500),
      pendingElsewhere = _list(
        json['pendingElsewhere'],
        (row) => (
          name: _string(row, 'name', maximum: 320),
          station: _string(row, 'station', maximum: 2048),
        ),
        maximum: 500,
      ) {
    if (records.length + pendingElsewhere.length > 500) {
      throw const FormatException('Invalid integration count.');
    }
  }
  final List<PhoneIntegration> records;
  final List<({String name, String station})> pendingElsewhere;
}

@immutable
class PhoneIntegration {
  const PhoneIntegration(
    this.id,
    this.name,
    this.state,
    this.scopes,
    this.expiresAt, {
    this.canReview = false,
    this.canRenew = false,
    this.canRestrictSessions = false,
    this.canEnrollSDK = false,
    this.changeHead,
    this.pendingChange = IntegrationChange.approve,
    this.pendingApproval,
    this.approvedAccess,
    this.removal,
    this.removalComplete = false,
    this.removedServiceKey,
    this.pendingHostRevocation = false,
    this.stationRemoved = false,
  });
  final String id;
  final String name;
  final String state;
  final List<String> scopes;
  final DateTime expiresAt;
  final bool canReview;
  final bool canRenew, canRestrictSessions, canEnrollSDK;
  final String? changeHead;
  final IntegrationChange pendingChange;
  final String? pendingApproval;
  final ApprovedIntegrationAccess? approvedAccess;
  final IntegrationRemoval? removal;
  final bool removalComplete;
  final String? removedServiceKey;
  final bool pendingHostRevocation, stationRemoved;

  factory PhoneIntegration.fromJson(Map<String, Object?> json) =>
      PhoneIntegration(
        _string(json, 'id'),
        _string(json, 'name'),
        _string(json, 'state'),
        List<String>.unmodifiable(json['scopes'] as List),
        DateTime.parse(_string(json, 'expiresAt')),
        canReview: json['canReview'] == true,
        canEnrollSDK: json['canEnrollSDK'] == true,
        canRenew: json['canRenew'] == true,
        canRestrictSessions: json['canRestrictSessions'] == true,
        changeHead: json['changeHead'] as String?,
        pendingChange: IntegrationChange.values.byName(
          json['pendingChange'] as String? ?? 'approve',
        ),
        pendingApproval: json['pendingApproval'] as String?,
        approvedAccess: json['approvedAccess'] == null
            ? null
            : ApprovedIntegrationAccess.fromJson(
                _object(json['approvedAccess']),
              ),
        removalComplete: json['removalComplete'] == true,
        removedServiceKey: json['removalComplete'] == true
            ? json['r9Svc'] as String?
            : null,
        pendingHostRevocation: json['pendingHostRevocation'] == true,
        stationRemoved: json['stationRemoved'] == true,
        removal: json['removal'] == null
            ? null
            : IntegrationRemoval.fromJson(_object(json['removal'])),
      );
}

class ApprovedIntegrationAccess {
  ApprovedIntegrationAccess.fromJson(Map<String, Object?> json)
    : head = _string(json, 'head'),
      hosts = List<String>.unmodifiable(json['hosts'] as List),
      operations = List<String>.unmodifiable(json['operations'] as List),
      sessions = List<String>.unmodifiable(json['sessions'] as List),
      groups = List<String>.unmodifiable(json['groups'] as List),
      expires = DateTime.fromMillisecondsSinceEpoch(
        _integer(json, 'expiresAtMs'),
        isUtc: true,
      );
  final String head;
  final List<String> hosts, operations, sessions, groups;
  final DateTime expires;
}

class IntegrationRemoval {
  IntegrationRemoval.fromJson(Map<String, Object?> json)
    : service = _string(json, 'service'),
      fingerprint = _string(json, 'fingerprint'),
      head = _string(json, 'head');
  final String service;
  final String fingerprint;
  final String head;
}

class IntegrationAccessReview {
  IntegrationAccessReview.fromJson(Map<String, Object?> json)
    : change = IntegrationChange.values.byName(
        json['change'] as String? ?? 'approve',
      ),
      previousExpiry = json['previousExpiryMs'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              _integer(json, 'previousExpiryMs'),
              isUtc: true,
            ),
      integration = _string(json, 'integration'),
      name = _string(json, 'name'),
      head = _string(json, 'head'),
      service = _string(json, 'service'),
      hosts = List<String>.unmodifiable(json['hosts'] as List),
      sessions = List<String>.unmodifiable(json['sessions'] as List),
      groups = List<String>.unmodifiable(json['groups'] as List),
      operations = List<String>.unmodifiable(json['operations'] as List),
      expires = DateTime.fromMillisecondsSinceEpoch(
        _integer(json, 'expiresAtMs'),
        isUtc: true,
      ),
      fingerprint = _string(json, 'fingerprint'),
      approvalId = json['approvalId'] as String?;

  final String? approvalId;
  final IntegrationChange change;
  final DateTime? previousExpiry;

  final String integration, name, head, service, fingerprint;
  final List<String> hosts, sessions, groups, operations;
  final DateTime expires;
}

/// A host removal that didn't finish.
@immutable
class HostRemovalOffer {
  const HostRemovalOffer({
    required this.host,
    this.hostName,
    required this.generation,
    required this.reason,
    this.canCancel = false,
  });
  final String host;
  final String? hostName;
  final int generation;
  final String reason;

  /// A signed removal is saved; Cancel Removal drops it.
  final bool canCancel;
  String get hostLabel => hostName == null ? host : '\u2068$hostName\u2069';

  factory HostRemovalOffer.fromJson(Map<String, Object?> json) =>
      HostRemovalOffer(
        host: _string(json, 'host', maximum: 128),
        hostName: json['hostName'] == null
            ? null
            : _string(json, 'hostName', maximum: 256),
        generation: _integer(json, 'generation'),
        reason: _string(json, 'reason', maximum: 1000),
        canCancel: json['canCancel'] == true,
      );
}

@immutable
class CustodyNotice {
  const CustodyNotice({
    required this.id,
    required this.title,
    required this.text,
  });
  final String id;
  final String title;
  final String text;

  factory CustodyNotice.fromJson(Map<String, Object?> json) => CustodyNotice(
    id: _string(json, 'id', maximum: 64),
    title: _string(json, 'title', maximum: 400),
    text: _string(json, 'text', empty: true, maximum: 1000),
  );
}

enum KeyStatusState {
  none,
  on,
  rotating,
  rotationDue,
  waitingForKeys,
  failed,
  unavailable,
}

/// The account key. Nothing turns it on: it's made with the first account-key
/// backup and rotates by itself after a device or host is removed or demoted.
@immutable
class KeyStatus {
  const KeyStatus(
    this.state, {
    this.kid,
    this.hostsOn,
    this.hosts,
    this.reason,
    this.rowsLeft = 0,
  });
  final KeyStatusState state;

  /// 8 lowercase hex, whenever the account has a key.
  final String? kid;

  /// While rotating: hosts holding the new key, of all the account's hosts.
  final int? hostsOn, hosts;

  /// Why the last rotation failed, a full sentence.
  final String? reason;

  /// While rotating: the memories, skill versions and vaults nobody can seal
  /// under the new key. The change waits until they are deleted.
  final int rowsLeft;

  /// [rowsLeft], as a noun phrase.
  String get rows => '$rowsLeft unreadable ${rowsLeft == 1 ? 'item' : 'items'}';

  String get _rowsNote =>
      rowsLeft > 0 ? " $rows can't move to the new key." : '';

  String get text => switch (state) {
    KeyStatusState.none =>
      'No key yet. Astation makes one when it backs up your account keys.',
    KeyStatusState.on => 'On. Key $kid.',
    KeyStatusState.rotating =>
      'Changing to key $kid. $hostsOn of $hosts '
          '${hosts == 1 ? 'host uses' : 'hosts use'} it so far.$_rowsNote',
    KeyStatusState.rotationDue => 'A device or host was removed, so the key needs to change. Astation does it by itself.',
    KeyStatusState.waitingForKeys =>
      'The key change waits for this phone to receive every account key.',
    KeyStatusState.failed =>
      'The key change failed. $reason Astation tries again.',
    KeyStatusState.unavailable => 'The key status is unavailable.',
  };

  /// The Encryption tab's line: for a settled key, also how many of the
  /// account's [paired] hosts use it, which is all of them.
  String line(int paired) => state != KeyStatusState.on
      ? text
      : switch (paired) {
          0 => 'On. Key $kid. No hosts are paired yet.',
          1 => 'On. Key $kid, used by your host.',
          _ => 'On. Key $kid, used by all $paired hosts.',
        };

  factory KeyStatus.fromJson(Map<String, Object?> json) {
    final state = _enum(json, 'state', KeyStatusState.values);
    final rotating = state == KeyStatusState.rotating;
    final failed = state == KeyStatusState.failed;
    final kid = json['kid'] == null ? null : _string(json, 'kid');
    final hostsOn = rotating ? _integer(json, 'hostsOn') : null;
    final hosts = rotating ? _integer(json, 'hosts') : null;
    final reason = failed ? _string(json, 'reason', maximum: 1000) : null;
    final rowsLeft = rotating && json['rowsLeft'] != null
        ? _integer(json, 'rowsLeft')
        : 0;
    // Null where a key is optional (a due, waiting or failed rotation).
    final keyed = switch (state) {
      KeyStatusState.on || KeyStatusState.rotating => true,
      KeyStatusState.none || KeyStatusState.unavailable => false,
      KeyStatusState.rotationDue ||
      KeyStatusState.waitingForKeys ||
      KeyStatusState.failed => null,
    };
    if ((kid != null && !RegExp(r'^[0-9a-f]{8}$').hasMatch(kid)) ||
        (keyed != null && keyed != (kid != null)) ||
        (!rotating &&
            (json['hostsOn'] != null ||
                json['hosts'] != null ||
                json['rowsLeft'] != null)) ||
        (rotating && hostsOn! > hosts!) ||
        (!failed && json['reason'] != null)) {
      throw const FormatException('Invalid key status.');
    }
    return KeyStatus(
      state,
      kid: kid,
      hostsOn: hostsOn,
      hosts: hosts,
      reason: reason,
      rowsLeft: rowsLeft,
    );
  }
}

@immutable
class WorkspaceSnapshot {
  const WorkspaceSnapshot({
    required this.context,
    required this.revision,
    required this.environment,
    required this.station,
    this.canChangeEnvironment = false,
    this.account,
    this.access = DeviceAccess.notEnrolled,
    this.appVersion,
    this.groupsFolded = false,
    this.deviceName = 'This device',
    this.deviceId = '',
    this.deviceListGenesis,
    this.deviceListHead,
    this.loginAvailable = false,
    this.enrollmentAvailable = false,
    this.hostPairingAvailable = false,
    this.nativeScreen = false,
    this.integrationReviewAvailable = false,
    this.deviceInvitationAvailable = false,
    this.managerRequestAvailable = false,
    this.managerRequestApproved = false,
    this.managerSetup,
    this.setupUnfinished = false,
    this.managerOffer,
    this.managerOfferReceived = false,
    this.recoveryKitAvailable = false,
    this.managesDeviceList = false,
    this.trustedDevices = const [],
    this.keyStatus,
    this.recoveryKeyStale = false,
    this.hosts = const [],
    this.agents = const [],
    this.savedChats = const [],
    this.approvals = const [],
    this.recoveryRequests = const [],
    this.managerRequests = const [],
    this.profiles = const [],
    this.conversations = const [],
    this.rules = const [],
    this.lockRevision = 0,
    this.hostRemovals = const [],
    this.custodyNotices = const [],
    this.notice,
    this.preview = false,
  });
  final String context;
  final int revision;
  final ServerEnvironment environment;
  final String station;
  final bool canChangeEnvironment;
  final AccountSummary? account;
  final DeviceAccess access;

  /// The app's own version, "0.20.0".
  final String? appVersion;

  /// Whether the owner folded the groups in Agents, as this phone keeps it.
  final bool groupsFolded;
  final String deviceName;
  final String deviceId;
  final String? deviceListGenesis;
  final String? deviceListHead;
  final bool loginAvailable;
  final bool enrollmentAvailable;
  final bool hostPairingAvailable;

  /// A native screen (Pair host) is over the app; opening one
  /// closes the host connection.
  final bool nativeScreen;
  final bool integrationReviewAvailable;
  final bool deviceInvitationAvailable;
  final bool managerRequestAvailable;
  final bool managerRequestApproved;

  /// Set once this device holds `manage` but did not create the list:
  /// `waitingForHandoff`, `staleHandoff` or `ready`.
  final String? managerSetup;

  /// Station has no record of which account owns the hosts of the list this
  /// phone started; Finish setup makes it.
  final bool setupUnfinished;
  bool get managerSetupPending =>
      managerSetup != null && managerSetup != 'ready';

  /// The offer this manager phone made; only a manager has one.
  final SentManagerOffer? managerOffer;

  /// A manager offered this phone manager access, as of the last refresh.
  final bool managerOfferReceived;
  final bool recoveryKitAvailable;
  final bool managesDeviceList;
  final List<TrustedDevice> trustedDevices;

  /// A device as a sentence names it. Null when this phone has no name for it.
  String? nameOf(String id) => id == deviceId
      ? 'this phone'
      : trustedDevices
            .where((device) => device.device == id && device.name.isNotEmpty)
            .firstOrNull
            ?.name;

  /// Null unless this enrolled phone manages the device list.
  final KeyStatus? keyStatus;

  /// A rotation changed the key after the owner last viewed the encryption
  /// recovery key on this phone.
  final bool recoveryKeyStale;
  final List<HostSummary> hosts;
  final List<AgentSummary> agents;
  final List<RecentChat> savedChats;
  final List<ApprovalRequest> approvals;
  final List<DeviceRecoveryRequest> recoveryRequests;

  /// Manager requests this phone shows a notice for now; only a manager gets any.
  final List<ManagerRequestNotice> managerRequests;
  final List<LaunchProfile> profiles;
  final List<Conversation> conversations;
  final List<SessionRule> rules;

  /// Moves when a host's lock, or an unlock that waits, may read differently.
  final int lockRevision;
  final List<HostRemovalOffer> hostRemovals;
  final List<CustodyNotice> custodyNotices;
  final String? notice;
  final bool preview;

  bool get enrolled =>
      access == DeviceAccess.enrolled ||
      access == DeviceAccess.view ||
      access == DeviceAccess.control;

  bool get canPairFirstHost =>
      enrolled && hostPairingAvailable && hosts.isEmpty;

  factory WorkspaceSnapshot.fromJson(Map<String, Object?> json) {
    if (json['bridgeVersion'] != 1) {
      throw const FormatException('Update Astation to use this native bridge.');
    }
    final environment = _enum(json, 'environment', ServerEnvironment.values);
    final access = _enum(json, 'access', DeviceAccess.values);
    // Custody is shown only to an enrolled phone; while access is briefly
    // unavailable its part is left out rather than failing the snapshot.
    final custody = const {
      DeviceAccess.enrolled,
      DeviceAccess.view,
      DeviceAccess.control,
    }.contains(access);
    final result = WorkspaceSnapshot(
      context: _string(json, 'context'),
      hostPairingAvailable: json['hostPairingAvailable'] == true,
      nativeScreen: json['nativeScreen'] == true,
      integrationReviewAvailable: json['integrationReviewAvailable'] == true,
      deviceInvitationAvailable: json['deviceInvitationAvailable'] == true,
      managerRequestAvailable: json['managerRequestAvailable'] == true,
      managerRequestApproved: json['managerRequestApproved'] == true,
      setupUnfinished: json['setupUnfinished'] == true,
      managerSetup: switch (json['managerSetup']) {
        final String value
            when const {
              'waitingForHandoff',
              'staleHandoff',
              'ready',
            }.contains(value) =>
          value,
        _ => null,
      },
      managerOffer: json['managerOffer'] == null
          ? null
          : SentManagerOffer.fromJson(_object(json['managerOffer'])),
      managerOfferReceived: json['managerOfferReceived'] == true,
      recoveryKitAvailable: json['recoveryKitAvailable'] == true,
      managesDeviceList: json['managesDeviceList'] == true,
      trustedDevices: _list(
        json['trustedDevices'] ?? [],
        TrustedDevice.fromJson,
        maximum: 256,
      ),
      keyStatus: json['keyStatus'] == null
          ? null
          : KeyStatus.fromJson(_object(json['keyStatus'])),
      recoveryKeyStale:
          json['recoveryKeyStale'] != null && _bool(json, 'recoveryKeyStale'),
      revision: _integer(json, 'revision'),
      environment: environment,
      station: json['station'] as String? ?? environment.station,
      canChangeEnvironment: json['canChangeEnvironment'] == true,
      account: json['account'] == null
          ? null
          : AccountSummary.fromJson(_object(json['account'])),
      access: access,
      appVersion: json['appVersion'] as String?,
      groupsFolded: json['groupsFolded'] == true,
      deviceName: _string(json, 'deviceName'),
      deviceId: _string(json, 'deviceId', empty: true),
      deviceListGenesis: json['deviceListGenesis'] as String?,
      deviceListHead: json['deviceListHead'] as String?,
      loginAvailable: _bool(json, 'loginAvailable'),
      enrollmentAvailable: json.containsKey('enrollmentAvailable')
          ? _bool(json, 'enrollmentAvailable')
          : false,
      hosts: _list(json['hosts'], HostSummary.fromJson, maximum: 256),
      recoveryRequests: _list(
        json['recoveryRequests'] ?? [],
        DeviceRecoveryRequest.fromJson,
        maximum: 256,
      ),
      managerRequests: _list(
        json['managerRequests'] ?? const [],
        ManagerRequestNotice.fromJson,
        maximum: 32,
      ),
      agents: _list(json['agents'], AgentSummary.fromJson, maximum: 1024),
      savedChats: _list(
        json['savedChats'] ?? const [],
        RecentChat.fromJson,
        maximum: 32,
      ),
      approvals: _list(
        json['approvals'],
        ApprovalRequest.fromJson,
        maximum: 1024,
      ),
      profiles: _list(json['profiles'], LaunchProfile.fromJson, maximum: 1024),
      conversations: _list(
        json['conversations'],
        Conversation.fromJson,
        maximum: 64,
      ),
      rules: _list(json['rules'], SessionRule.fromJson, maximum: 1024 * 32),
      lockRevision: json['lockRevision'] == null
          ? 0
          : _integer(json, 'lockRevision'),
      hostRemovals: custody
          ? _list(
              json['hostRemovals'] ?? const [],
              HostRemovalOffer.fromJson,
              maximum: 64,
            )
          : const [],
      custodyNotices: _list(
        json['custodyNotices'] ?? const [],
        CustodyNotice.fromJson,
        maximum: 8,
      ),
      notice: json['notice'] as String?,
    );
    final account = result.account?.id;
    final hosts = {for (final host in result.hosts) host.id: host};
    final targets = result.agents.map((agent) => agent.target).toSet();
    final savedTargets = result.savedChats.map((chat) => chat.target).toSet();
    for (final host in result.hosts.where((host) => host.lastLaunch != null)) {
      final target = host.lastLaunch!.target;
      if (result.access != DeviceAccess.control ||
          result.account == null ||
          host.status != HostStatus.connected ||
          host.trustGeneration == null ||
          (target != null &&
              (target.account != account ||
                  target.host != host.id ||
                  target.trustGeneration != host.trustGeneration))) {
        throw const FormatException(
          'The saved launch belongs to a different account or host.',
        );
      }
    }
    if (savedTargets.length != result.savedChats.length ||
        savedTargets.any(
          (target) =>
              !result.enrolled ||
              result.deviceListGenesis == null ||
              result.deviceId.isEmpty ||
              target.account != account ||
              hosts[target.host]?.trustGeneration != target.trustGeneration,
        )) {
      throw const FormatException(
        'The saved chat belongs to a different device list or host.',
      );
    }
    if ((result.deviceListGenesis != null &&
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(result.deviceListGenesis!)) ||
        (result.deviceListHead != null &&
            (result.deviceListGenesis == null ||
                !RegExp(r'^[0-9a-f]{64}$').hasMatch(result.deviceListHead!))) ||
        (!result.enrolled && result.recoveryRequests.isNotEmpty) ||
        result.recoveryRequests.map((row) => row.target).toSet().length !=
            result.recoveryRequests.length ||
        hosts.length != result.hosts.length ||
        targets.length != result.agents.length ||
        result.agents.any(
          (agent) =>
              agent.target.account != account ||
              !hosts.containsKey(agent.target.host) ||
              (hosts[agent.target.host]?.trustGeneration != null &&
                  hosts[agent.target.host]!.trustGeneration !=
                      agent.target.trustGeneration),
        ) ||
        result.conversations.any(
          (chat) =>
              !targets.contains(chat.target) &&
              (chat.sending.isEmpty ||
                  chat.target.account != account ||
                  hosts[chat.target.host]?.trustGeneration !=
                      chat.target.trustGeneration),
        ) ||
        result.approvals.any(
          (approval) => !targets.contains(approval.target),
        ) ||
        result.rules.any((rule) => !targets.contains(rule.target)) ||
        result.profiles.any((profile) => !hosts.containsKey(profile.host)) ||
        result.profiles.map((p) => (p.host, p.id)).toSet().length !=
            result.profiles.length ||
        (account == null &&
            (result.hosts.isNotEmpty ||
                result.access != DeviceAccess.notEnrolled))) {
      throw const FormatException(
        'The workspace security context changed. Reconnect.',
      );
    }
    if (result.hostRemovals.map((row) => row.host).toSet().length !=
            result.hostRemovals.length ||
        result.custodyNotices.map((row) => row.id).toSet().length !=
            result.custodyNotices.length) {
      throw const FormatException('Invalid custody state.');
    }
    if (result.trustedDevices.map((row) => row.device).toSet().length !=
            result.trustedDevices.length ||
        (!result.managesDeviceList && result.trustedDevices.isNotEmpty)) {
      throw const FormatException('Invalid trusted device list.');
    }
    if (result.managerRequests.map((row) => row.id).toSet().length !=
            result.managerRequests.length ||
        (!(result.enrolled && result.managesDeviceList) &&
            result.managerRequests.isNotEmpty)) {
      throw const FormatException('Invalid manager requests.');
    }
    if ((result.managerOffer != null && !result.managesDeviceList) ||
        (result.managerOfferReceived && result.managesDeviceList)) {
      throw const FormatException('Invalid manager offer.');
    }
    return result;
  }
}

Map<String, Object?> _object(Object? value) {
  if (value is! Map) throw const FormatException('Invalid native response.');
  return Map<String, Object?>.from(value);
}

List<T> _list<T>(
  Object? value,
  T Function(Map<String, Object?>) parse, {
  required int maximum,
}) {
  if (value is! List || value.length > maximum) {
    throw const FormatException('Invalid native list.');
  }
  return List.unmodifiable(value.map((item) => parse(_object(item))));
}

String _string(
  Map<String, Object?> json,
  String key, {
  bool empty = false,
  int maximum = 4096,
}) {
  final value = json[key];
  if (value is! String || (!empty && value.isEmpty) || value.length > maximum) {
    throw FormatException('Invalid native $key.');
  }
  return value;
}

/// Distinct values from [allowed], at least one.
List<String> _strings(
  Object? value,
  Set<String> allowed, {
  required int maximum,
}) {
  if (value is! List ||
      value.isEmpty ||
      value.length > maximum ||
      value.any((item) => item is! String || !allowed.contains(item)) ||
      value.toSet().length != value.length) {
    throw const FormatException('Invalid native list.');
  }
  return List.unmodifiable(value.cast<String>());
}

final _modelPattern = RegExp(r'^[A-Za-z0-9._:/@\[\]-]{1,128}$');

String? _modelName(Object? value) =>
    value is String && _modelPattern.hasMatch(value) ? value : null;

/// 1–32 distinct model names, or none when any entry is invalid.
List<String> _modelNames(Object? value) {
  if (value is! List ||
      value.length > 32 ||
      value.any((item) => _modelName(item) == null) ||
      value.toSet().length != value.length) {
    return const [];
  }
  return List.unmodifiable(value.cast<String>());
}

int _integer(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! int || value < 0 || value > 9007199254740991) {
    throw FormatException('Invalid native $key.');
  }
  return value;
}

bool _bool(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! bool) throw FormatException('Invalid native $key.');
  return value;
}

T _enum<T extends Enum>(
  Map<String, Object?> json,
  String key,
  List<T> values,
) => values.firstWhere(
  (value) => value.name == json[key],
  orElse: () => throw FormatException('Invalid native $key.'),
);

/// In milliseconds.
DateTime _time(Map<String, Object?> json, String key) =>
    DateTime.fromMillisecondsSinceEpoch(_integer(json, key));
DateTime _date(Object? value) => value is String
    ? DateTime.parse(value).toUtc()
    : throw const FormatException('Invalid native date.');
DateTime? _optionalDate(Object? value) => value == null ? null : _date(value);
