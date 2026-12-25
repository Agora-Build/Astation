import 'dart:convert';

import 'package:flutter/foundation.dart';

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

enum AgentActivity { ready, working, waiting, unknown }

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

enum TrustedDeviceRole { control, manage }

enum StationOwnershipAction { bind, transfer, unbind, retry }

class StationOwnershipReceipt {
  StationOwnershipReceipt(String text)
    : json = text,
      _fields = _object(jsonDecode(text)) {
    for (final key in ['bindingId', 'account', 'accountId', 'genesisHash']) {
      _string(_fields, key);
    }
    if (!['bound', 'unbound'].contains(_fields['bindingState']) ||
        _integer(_fields, 'version') < 1) {
      throw const FormatException('Invalid Station receipt.');
    }
  }
  final String json;
  final Map<String, Object?> _fields;
  String get owner => _fields['account'] as String;
  int get version => _fields['version'] as int;
  bool get bound => _fields['bindingState'] == 'bound';
  bool matches(StationOwnership ownership) =>
      _fields['accountId'] == ownership.accountId &&
      _fields['genesisHash'] == ownership.genesis;
}

class StationOwnership {
  StationOwnership.fromJson(Map<String, Object?> json)
    : accountId = _string(json, 'accountId'),
      genesis = _string(json, 'genesis'),
      revision = _string(json, 'revision'),
      pending = _bool(json, 'pending'),
      receipt = json['receipt'] == null
          ? null
          : StationOwnershipReceipt(_string(json, 'receipt'));

  final String accountId;
  final String genesis;
  final String revision;
  final bool pending;
  final StationOwnershipReceipt? receipt;

  StationOwnershipAction action(
    String owner,
    StationOwnershipReceipt? reference,
  ) {
    if (pending) return StationOwnershipAction.retry;
    final previous = reference ?? receipt;
    if (previous == null || !previous.bound) return StationOwnershipAction.bind;
    return previous.owner == owner
        ? StationOwnershipAction.unbind
        : StationOwnershipAction.transfer;
  }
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

  String get displayName {
    final named = hostName;
    if (named != null) return '\u2068$named\u2069 · $id';
    return id.toLowerCase().startsWith(name.toLowerCase()) ? id : '$name · $id';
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
  );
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
  bool isPending(DateTime now) =>
      state == ApprovalState.pending &&
      (expiresAt == null || now.isBefore(expiresAt!));
  String get key => '${target.key}:$id';
  factory ApprovalRequest.fromJson(Map<String, Object?> json) =>
      ApprovalRequest(
        id: _string(json, 'id'),
        target: AgentTarget.fromJson(_object(json['target'])),
        summary: _string(json, 'summary'),
        command: _string(json, 'command', empty: true),
        expiresAt: _optionalDate(json['expiresAt']),
        reviewId: _string(json, 'reviewId'),
        canAnswer: _bool(json, 'canAnswer'),
        receipt: json['receipt'] == null
            ? null
            : ChatRequestStatus.fromJson(_object(json['receipt'])),
        state: _enum(json, 'state', ApprovalState.values),
        rules: _list(json['rules'], ApprovalRule.fromJson, maximum: 32),
        closeReason: json['closeReason'] as String?,
      );
}

@immutable
class ToolActivity {
  const ToolActivity({required this.title, required this.detail});
  final String title;
  final String detail;
  factory ToolActivity.fromJson(Map<String, Object?> json) => ToolActivity(
    title: _string(json, 'title'),
    detail: _string(json, 'detail', empty: true),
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
  });
  final String id;
  final MessageRole role;
  final String markdown;
  final DateTime createdAt;
  final List<ToolActivity> tools;
  factory ChatMessage.fromJson(Map<String, Object?> json) => ChatMessage(
    id: _string(json, 'id'),
    role: _enum(json, 'role', MessageRole.values),
    markdown: _string(json, 'markdown', empty: true, maximum: 262144),
    createdAt: _date(json['createdAt']),
    tools: _list(json['tools'], ToolActivity.fromJson, maximum: 64),
  );
}

/// A task as Atem frames it for the agent (host-work prompt framing v1): a
/// tagged header naming the task, then the sender's text between the tag's
/// begin and end prompt lines, with a `|` added before lines that look like
/// a tag. Display only: it decides nothing about who sent the text.
@immutable
class FramedTask {
  const FramedTask(this.taskId, this.prompt);
  final String taskId;
  final String prompt;

  static final _header = RegExp(
    r'^\[atem ([0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]{4})\] Atem task '
    r'([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}) '
    r'/ workflow ',
  );

  static FramedTask? parse(String text) {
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
    return FramedTask(header[2]!, prompt);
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
  const ChatRequestStatus(this.id, this.status, this.detail, {this.kind});
  final String id;
  final String status;
  final String? detail;
  final String? kind;

  String get label => switch (status) {
    'pending' => 'Waiting for receipt',
    'takeoverRequired' => 'Another controller holds the session',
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
        kind: json['kind'] as String?,
      );
}

/// An owner-approved route on the host that carries tasks to an agent.
@immutable
class TaskRoute {
  const TaskRoute({
    required this.id,
    required this.revision,
    required this.label,
  });
  final String id;
  final int revision;
  final String label;
  factory TaskRoute.fromJson(Map<String, Object?> json) => TaskRoute(
    id: _string(json, 'id', maximum: 256),
    revision: _integer(json, 'revision'),
    label: _string(json, 'label', maximum: 256),
  );
  @override
  bool operator ==(Object other) =>
      other is TaskRoute && other.id == id && other.revision == revision;
  @override
  int get hashCode => Object.hash(id, revision);
}

/// What reading a task's result found.
@immutable
class TaskReply {
  const TaskReply(this.state, [this.text]);
  final String state;
  final String? text;
  factory TaskReply.fromJson(Map<String, Object?> json) => TaskReply(
    _string(json, 'state', maximum: 32),
    json['text'] is String ? json['text'] as String : null,
  );
}

/// A task this phone sent to an agent, in Atem's own states.
@immutable
class AgentTask {
  const AgentTask({
    required this.id,
    required this.state,
    this.detail,
    this.prompt,
    this.sentAt,
    this.deadline,
    this.cancelling = false,
    this.cancelRefusal,
    this.stopping = false,
    this.stopResult,
    this.reply,
  });
  final String id;

  /// Atem's state, or `sent` before the host's first receipt.
  final String state;
  final String? detail;

  /// Known only in the run that sent it: saved history keeps no task text.
  final String? prompt;
  final DateTime? sentAt;
  final Duration? deadline;
  final bool cancelling;
  final String? cancelRefusal;
  final bool stopping;

  /// What the last Stop got: `stopping`, `not running`, or Atem's refusal.
  final String? stopResult;
  final TaskReply? reply;

  static const finished = {
    'completed',
    'failed',
    'cancelled',
    'expired',
    'outcome_unknown',
  };
  bool get isFinished => finished.contains(state);

  /// Its agent hasn't started it, so Atem can withdraw it.
  bool get notStarted => const {'sent', 'queued', 'blocked'}.contains(state);

  /// Its agent's turn is under way, so Atem can stop it.
  bool get isRunning =>
      const {'submitting', 'submitted', 'running'}.contains(state);

  /// Its turn ended: deleting it only stops following it.
  bool get isRemovable => isFinished || state == 'awaiting_result';
  bool get hasResult => state == 'completed' || state == 'failed';
  bool get wasStopped => detail == 'turn interrupted';

  String get label => switch (state) {
    'sent' => 'Sent',
    'queued' => 'Queued',
    'blocked' when detail == 'paused' => 'Paused',
    'blocked' => 'Waiting',
    'submitting' => 'Starting',
    'submitted' || 'running' => 'Running',
    'awaiting_result' when wasStopped => 'Stopped',
    'awaiting_result' => 'Waiting for result',
    'completed' => 'Done',
    'failed' => 'Failed',
    'cancelled' => 'Deleted',
    'expired' => 'Expired',
    'outcome_unknown' => 'Outcome unknown',
    _ => state,
  };

  factory AgentTask.fromJson(Map<String, Object?> json) {
    final deadline = json['deadline'];
    return AgentTask(
      id: _string(json, 'id', maximum: 64),
      state: _string(json, 'state', maximum: 64),
      detail: json['detail'] is String ? json['detail'] as String : null,
      prompt: json['prompt'] is String ? json['prompt'] as String : null,
      sentAt: _optionalDate(json['sentAt']),
      deadline: deadline is int && deadline > 0
          ? Duration(milliseconds: deadline)
          : null,
      cancelling: json['cancelling'] == true,
      cancelRefusal: json['cancelRefusal'] is String
          ? json['cancelRefusal'] as String
          : null,
      stopping: json['stopping'] == true,
      stopResult: json['stopResult'] is String
          ? json['stopResult'] as String
          : null,
      reply: json['reply'] == null
          ? null
          : TaskReply.fromJson(_object(json['reply'])),
    );
  }
}

@immutable
class Conversation {
  const Conversation({
    required this.target,
    this.messages = const [],
    this.requests = const [],
    this.loading = false,
    this.canLoadEarlier = false,
    this.canRetryChat = false,
    this.controlLease,
    this.requestControlAttachment,
    this.interruptReview,
    this.notice,
    this.taskRoutes = const [],
    this.taskNotice,
    this.tasks = const [],
  });
  final AgentTarget target;
  final List<ChatMessage> messages;
  final List<ChatRequestStatus> requests;
  final bool loading;
  final bool canLoadEarlier;
  final bool canRetryChat;
  final String? controlLease;
  final String? requestControlAttachment;
  final String? interruptReview;
  final String? notice;

  /// Routes that carry a task to this agent; empty when [taskNotice] says why.
  final List<TaskRoute> taskRoutes;
  final String? taskNotice;

  /// Newest first.
  final List<AgentTask> tasks;
  factory Conversation.fromJson(Map<String, Object?> json) => Conversation(
    target: AgentTarget.fromJson(_object(json['target'])),
    messages: _list(json['messages'], ChatMessage.fromJson, maximum: 500),
    requests: _list(
      json['requests'] ?? [],
      ChatRequestStatus.fromJson,
      maximum: 16,
    ),
    loading: _bool(json, 'loading'),
    canLoadEarlier: _bool(json, 'canLoadEarlier'),
    canRetryChat:
        json.containsKey('canRetryChat') && _bool(json, 'canRetryChat'),
    controlLease: json['controlLease'] as String?,
    requestControlAttachment: json['requestControlAttachment'] as String?,
    interruptReview: json['interruptReview'] as String?,
    notice: json['notice'] as String?,
    taskRoutes: _list(
      json['taskRoutes'] ?? [],
      TaskRoute.fromJson,
      maximum: 16,
    ),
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
  }) : browseScope = null;
  LaunchWorkspace._folder(
    WorkspaceBrowseScope scope,
    this.root,
    this.path, [
    this.id,
  ]) : host = scope.host,
       browseScope = scope;
  final String host;
  final String? id;
  final String root;
  final String path;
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
    this.project,
    this.workspaceId,
    this.inUse = false,
  });
  final String name;
  final String? project;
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
      project: json['project'] == null ? null : _string(json, 'project'),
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

  LaunchWorkspace child(WorkspaceFolder folder) => LaunchWorkspace._folder(
    workspace.browseScope!,
    workspace.root,
    workspace.path.isEmpty ? folder.name : '${workspace.path}/${folder.name}',
    folder.workspaceId,
  );

  LaunchWorkspace? childNamed(String name, WorkspaceCatalog catalog) {
    if (!more ||
        catalog.scope != workspace.browseScope ||
        !WorkspaceFolder.validName(name)) {
      return null;
    }
    final listed = folders.where((folder) => folder.name == name).firstOrNull;
    final childWorkspace = child(listed ?? WorkspaceFolder(name));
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
      projects = List<String>.unmodifiable(json['projects'] as List),
      expires = DateTime.fromMillisecondsSinceEpoch(
        _integer(json, 'expiresAtMs'),
        isUtc: true,
      );
  final String head;
  final List<String> hosts, operations, sessions, projects;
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
      projects = List<String>.unmodifiable(json['projects'] as List),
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
  final List<String> hosts, sessions, projects, operations;
  final DateTime expires;
}

/// Where the owner is in one unlock: Approve (Face ID, Touch ID or the device
/// credential) first, then Release Old Key when the copy is older than a week.
enum UnlockStage { review, releaseOldKey }

/// A host's checked name in a bidi isolate, beside its atem_id.
String custodyHostLabel(String host, String? name) =>
    name == null ? host : '\u2068$name\u2069 ($host)';

/// A locked host asking this phone, one of its custodians, for its storage key.
@immutable
class UnlockRequest {
  const UnlockRequest({
    required this.id,
    required this.host,
    this.hostName,
    required this.bootId,
    required this.requested,
    required this.keyMade,
    this.lastRelease,
    this.staleKey,
    this.stage = UnlockStage.review,
    this.authenticating = false,
  });
  final String id;
  final String host;
  final String? hostName;
  final String bootId;
  final DateTime requested;
  final DateTime keyMade;
  final DateTime? lastRelease;

  /// Set when the copy is older than a week: Approve then asks Release Old Key.
  final String? staleKey;
  final UnlockStage stage;
  final bool authenticating;
  String get hostLabel => custodyHostLabel(host, hostName);

  factory UnlockRequest.fromJson(Map<String, Object?> json) => UnlockRequest(
    id: _string(json, 'id', maximum: 64),
    host: _string(json, 'host', maximum: 128),
    hostName: json['hostName'] == null
        ? null
        : _string(json, 'hostName', maximum: 256),
    bootId: _string(json, 'bootId', empty: true, maximum: 200),
    requested: _date(json['requested']),
    keyMade: _date(json['keyMade']),
    lastRelease: _optionalDate(json['lastRelease']),
    staleKey: json['staleKey'] == null
        ? null
        : _string(json, 'staleKey', maximum: 1000),
    stage: _enum(json, 'stage', UnlockStage.values),
    authenticating: json['authenticating'] == true,
  );
}

/// A Deny and Revoke whose host removal didn't finish.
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
  String get hostLabel => custodyHostLabel(host, hostName);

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
    this.leavingRows = false,
  });
  final KeyStatusState state;

  /// 8 lowercase hex, whenever the account has a key.
  final String? kid;

  /// While rotating: hosts holding the new key, of all the account's hosts.
  final int? hostsOn, hosts;

  /// Why the last rotation failed, a full sentence.
  final String? reason;

  /// While rotating: the most rows a host reports it can't move (no host
  /// knows their project), and whether the owner chose to leave them behind.
  final int rowsLeft;
  final bool leavingRows;

  /// The owner may choose to leave the rows behind, so the switch finishes.
  bool get canLeaveRows =>
      state == KeyStatusState.rotating && rowsLeft > 0 && !leavingRows;

  /// The number of rows, as a noun phrase.
  String get rows => '$rowsLeft ${rowsLeft == 1 ? 'row' : 'rows'}';

  String get _rowsNote => leavingRows
      ? ' The rows no host could move are being left behind.'
      : rowsLeft > 0
      ? " $rows can't move to the new key: no host knows their project."
      : '';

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
    final leavingRows = rotating && json['leavingRows'] != null
        ? _bool(json, 'leavingRows')
        : false;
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
                json['rowsLeft'] != null ||
                json['leavingRows'] != null)) ||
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
      leavingRows: leavingRows,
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
    this.unlockRequests = const [],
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
  final String deviceName;
  final String deviceId;
  final String? deviceListGenesis;
  final String? deviceListHead;
  final bool loginAvailable;
  final bool enrollmentAvailable;
  final bool hostPairingAvailable;

  /// A native screen (Pair an Atem) is over the app; opening one
  /// closes the host connection.
  final bool nativeScreen;
  final bool integrationReviewAvailable;
  final bool deviceInvitationAvailable;
  final bool managerRequestAvailable;
  final bool managerRequestApproved;

  /// Set once this device holds `manage` but did not create the list:
  /// `waitingForHandoff`, `staleHandoff` or `ready`.
  final String? managerSetup;
  bool get managerSetupPending =>
      managerSetup != null && managerSetup != 'ready';

  /// The offer this manager phone made; only a manager has one.
  final SentManagerOffer? managerOffer;

  /// A manager offered this phone manager access, as of the last refresh.
  final bool managerOfferReceived;
  final bool recoveryKitAvailable;
  final bool managesDeviceList;
  final List<TrustedDevice> trustedDevices;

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

  /// Unlocks waiting for the owner, in order: only the first is answered.
  final List<UnlockRequest> unlockRequests;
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
        maximum: 8,
      ),
      rules: _list(json['rules'], SessionRule.fromJson, maximum: 1024 * 32),
      unlockRequests: custody
          ? _list(
              json['unlockRequests'] ?? const [],
              UnlockRequest.fromJson,
              maximum: 64,
            )
          : const [],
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
        'The saved conversation belongs to a different device list or host.',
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
        result.conversations.any((chat) => !targets.contains(chat.target)) ||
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
    if (result.unlockRequests.map((row) => row.id).toSet().length !=
            result.unlockRequests.length ||
        result.hostRemovals.map((row) => row.host).toSet().length !=
            result.hostRemovals.length ||
        result.custodyNotices.map((row) => row.id).toSet().length !=
            result.custodyNotices.length) {
      throw const FormatException('Invalid unlock custody state.');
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
DateTime _date(Object? value) => value is String
    ? DateTime.parse(value).toUtc()
    : throw const FormatException('Invalid native date.');
DateTime? _optionalDate(Object? value) => value == null ? null : _date(value);
