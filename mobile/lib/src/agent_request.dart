import 'package:flutter/foundation.dart';

import 'account_connection.dart';
import 'account_group.dart';
import 'mcp_server.dart';
import 'scoped_item.dart';

const _invalid = FormatException('Invalid request.');

enum AgentRequestKind {
  /// Access to a named value.
  credential,

  /// Access to what a connection brings.
  connection,

  /// A message to Astation, for something that has no name yet.
  need,
}

/// The owner's answer, as Atem writes it.
enum AgentAnswer { session, repo, group, host, global, denied }

/// What the host says of an answer. `ended`: the request already had an
/// answer, or it ended with its session.
enum AgentAnswerOutcome { recorded, ended }

/// What an agent on a host asks the owner for: access to a credential or a
/// connection it sees by name, or something that isn't in the list.
@immutable
class AgentRequest {
  const AgentRequest({
    required this.id,
    required this.kind,
    this.ref = '',
    required this.why,
    required this.host,
    this.session,
    this.agent,
    this.workspace,
    this.group,
    this.repo,
    this.expiresAt,
  });

  final String id;
  final AgentRequestKind kind;

  /// A reference, a service or an App ID, as the agent wrote it. Empty when
  /// it needs something new.
  final String ref;

  /// The agent's reason, or its message.
  final String why;

  /// The host it came from.
  final String host;

  /// The asking session. Null from a terminal.
  final String? session;

  /// The session's agent, "Claude Code", and its workspace.
  final String? agent, workspace;

  /// The session's group and repo, when it has them.
  final String? group, repo;

  /// When the host stops waiting for an answer, a day after it was asked.
  /// Every request by name has one.
  final DateTime? expiresAt;

  /// The host no longer takes an answer, so the request isn't offered.
  bool expired(DateTime now) => expiresAt?.isAfter(now) == false;

  /// "Claude Code on Genie". From a terminal, the host alone.
  String who(Map<String, String> hosts) {
    final name = hosts[host] ?? host;
    return agent == null ? name : '$agent on $name';
  }

  /// The card's title.
  String get asks => kind == AgentRequestKind.need
      ? 'Needs something'
      : 'Asks for ${credentialName(ref)}';

  String get quote => '“$why”';

  /// An agent gets its MCP servers at its start, so access for a session that
  /// runs already would do nothing.
  bool get isMcpServer => credentialName(ref) != ref;

  /// Where an approval gives access. This session's row is in the asking
  /// host's scope and names the session. Null for a denial, and for a choice
  /// the request carries nothing for.
  ConnectionPlace? place(AgentAnswer answer) {
    final repo = this.repo, group = this.group;
    return switch (answer) {
      AgentAnswer.session =>
        session == null || isMcpServer ? null : ConnectionPlace.host(host),
      AgentAnswer.repo => repo == null ? null : ConnectionPlace.repo(repo),
      AgentAnswer.group => group == null ? null : ConnectionPlace.group(group),
      AgentAnswer.host => ConnectionPlace.host(host),
      AgentAnswer.global => ConnectionPlace.global,
      AgentAnswer.denied => null,
    };
  }

  factory AgentRequest.fromJson(Map<String, Object?> json) {
    final id = json['id'], kind = json['kind'], ref = json['ref'] ?? '';
    final why = json['why'], host = json['host'], session = json['session'];
    final agent = json['agent'], workspace = json['workspace'];
    final group = json['group'], repo = json['repo'];
    final expiresAt = json['expiresAt'];
    if (id is! String ||
        id.isEmpty ||
        kind is! String ||
        !AgentRequestKind.values.any((value) => value.name == kind) ||
        ref is! String ||
        // Only a request by name has a reference.
        ref.isEmpty != (kind == AgentRequestKind.need.name) ||
        why is! String ||
        host is! String ||
        host.isEmpty ||
        session is! String? ||
        agent is! String? ||
        workspace is! String? ||
        group is! String? ||
        repo is! String? ||
        expiresAt is! int? ||
        // A request by name ends a day after it was made.
        expiresAt == null && kind != AgentRequestKind.need.name) {
      throw _invalid;
    }
    return AgentRequest(
      id: id,
      kind: AgentRequestKind.values.byName(kind),
      ref: ref,
      why: why,
      host: host,
      session: session,
      agent: agent,
      workspace: workspace,
      group: group,
      repo: repo,
      expiresAt: expiresAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(expiresAt, isUtc: true),
    );
  }

  /// `expiresAt` is in milliseconds.
  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    if (ref.isNotEmpty) 'ref': ref,
    'why': why,
    'host': host,
    'session': ?session,
    'agent': ?agent,
    'workspace': ?workspace,
    'group': ?group,
    'repo': ?repo,
    'expiresAt': ?expiresAt?.millisecondsSinceEpoch,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentRequest &&
      other.id == id &&
      other.kind == kind &&
      other.ref == ref &&
      other.why == why &&
      other.host == host &&
      other.session == session &&
      other.agent == agent &&
      other.workspace == workspace &&
      other.group == group &&
      other.repo == repo &&
      other.expiresAt == expiresAt;

  @override
  int get hashCode => Object.hash(
    id,
    kind,
    ref,
    why,
    host,
    session,
    agent,
    workspace,
    group,
    repo,
    expiresAt,
  );

  @override
  String toString() => 'AgentRequest(${toJson()})';
}

/// One scope to pick. `reason` is what the device's check shows, and `saved`
/// what the phone says once the host has the answer.
typedef RequestChoice = ({
  AgentAnswer answer,
  String title,
  String detail,
  String reason,
  String saved,
});

/// Review request, for one asked for by name: where the access applies, or
/// Deny. `hosts` is every paired host's name by its ID.
class AgentRequestReview {
  AgentRequestReview(
    AgentRequest request,
    List<AccountGroup> groups,
    Map<String, String> hosts,
  ) : title = 'Let agents use ${credentialName(request.ref)}?',
      text = '${request.who(hosts)} asks for it: ${request.quote}',
      hint =
          '${request.kind == AgentRequestKind.credential ? 'With access, an agent can also read the value. ' : ''}'
          '${request.isMcpServer ? 'Every agent you start there afterwards gets it, until you remove it.' : 'With any other choice than this session, every agent there can use it until you remove it.'}',
      choices = [
        for (final answer in AgentAnswer.values)
          ?_choice(request, answer, groups, hosts),
      ];

  static const label = 'Choose the scope';
  static const denied = 'Denied. The agent was told.';
  static const ended = 'The agent’s session has ended.';
  static const unsent = 'The answer wasn’t sent. Try again.';
  static const stale = 'Review the request again.';

  final String title, text, hint;

  /// Only what the request carries enough for.
  final List<RequestChoice> choices;

  /// This session is picked first. A request with no session waits for a
  /// choice.
  AgentAnswer? get initial =>
      choices.any((choice) => choice.answer == AgentAnswer.session)
      ? AgentAnswer.session
      : null;

  static RequestChoice? _choice(
    AgentRequest request,
    AgentAnswer answer,
    List<AccountGroup> groups,
    Map<String, String> hosts,
  ) {
    final place = request.place(answer);
    if (place == null) return null;
    final who = request.who(hosts), ref = credentialName(request.ref);
    if (answer == AgentAnswer.session) {
      return (
        answer: answer,
        title: 'This session',
        detail: 'Only $who, until it stops',
        reason: 'Let $who use $ref until it stops',
        saved: 'Approved for this session. The agent was told.',
      );
    }
    // A group this phone doesn't have can't be named.
    if (answer == AgentAnswer.group &&
        !groups.any((group) => group.id == place.id)) {
      return null;
    }
    // A repo's credentials go to the hosts of the groups that have it, so
    // one must have both the repo and the asking host.
    if (answer == AgentAnswer.repo &&
        !groups.any(
          (group) =>
              group.repos.contains(place.id) &&
              group.hosts.contains(request.host),
        )) {
      return null;
    }
    final name = ScopedList.name(place, groups, hosts);
    return (
      answer: answer,
      title: switch (answer) {
        AgentAnswer.repo => 'This Git repo: $name',
        AgentAnswer.group => 'This group: $name',
        AgentAnswer.host => 'This host: $name',
        _ => ConnectionRules.everyHost,
      },
      // A connection's repo says what Change access says of one.
      detail:
          answer == AgentAnswer.repo &&
              request.kind == AgentRequestKind.connection
          ? 'Agents working in this repo'
          : ScopedList.who(place, ScopedKind.credential, groups, hosts),
      reason: 'Let agents use $ref in $name',
      saved: 'Approved for $name. The agent was told.',
    );
  }
}

/// The sheet for an agent that needs something: add it, or reply.
abstract final class AgentNeed {
  static const placeholder = 'Never put a password or key here';
  static const empty = 'Write a message first.';
  static const sent = 'Sent to the agent’s chat.';
  static const unsent = 'The reply wasn’t sent. Try again.';

  /// "Claude Code on Truck needs something"
  static String title(AgentRequest request, Map<String, String> hosts) =>
      '${request.who(hosts)} needs something';

  /// The message to send. Null when nothing is written.
  static String? text(String input) {
    final text = input.trim();
    return text.isEmpty ? null : text;
  }
}
