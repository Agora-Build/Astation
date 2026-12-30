import 'package:flutter/foundation.dart';

import 'mcp_server.dart';

const _invalid = FormatException('Invalid session access.');

/// What one running agent has from an approval for "This session": a
/// credential or a connection, until the agent stops.
@immutable
class SessionAccess {
  const SessionAccess({
    required this.id,
    required this.name,
    required this.host,
    this.agent,
  });

  static const title = 'For one session';
  static const note = 'Ends when the agent stops';
  static const stale = 'Go back and open this page again.';
  static const unsaved = 'The change wasn’t saved. Try again.';

  /// What its store names it by.
  final String id;

  /// The credential or the connection, as the agent asked for it.
  final String name;

  /// [name], as the page shows it.
  String get shown => credentialName(name);

  /// The host the agent runs on.
  final String host;

  /// The session's agent: "Claude Code".
  final String? agent;

  /// "Claude Code on Genie". [hosts] is every paired host's name by its ID.
  String who(Map<String, String> hosts) {
    final name = hosts[host] ?? host;
    return agent == null ? name : '$agent on $name';
  }

  /// What Remove says once it went.
  String removed(Map<String, String> hosts) =>
      '${who(hosts)} can’t use $shown any more.';

  factory SessionAccess.fromJson(Map<String, Object?> json) {
    final id = json['id'], name = json['name'];
    final host = json['host'], agent = json['agent'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        name.isEmpty ||
        host is! String ||
        host.isEmpty ||
        agent is! String?) {
      throw _invalid;
    }
    return SessionAccess(id: id, name: name, host: host, agent: agent);
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'host': host,
    'agent': ?agent,
  };

  @override
  bool operator ==(Object other) =>
      other is SessionAccess &&
      other.id == id &&
      other.name == name &&
      other.host == host &&
      other.agent == agent;

  @override
  int get hashCode => Object.hash(id, name, host, agent);

  @override
  String toString() => 'SessionAccess(${toJson()})';
}
