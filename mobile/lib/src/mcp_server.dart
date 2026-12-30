import 'package:flutter/foundation.dart';

import 'account_connection.dart';
import 'account_group.dart';
import 'agent_tool.dart' show ToolRules;

const _invalid = FormatException('Invalid MCP server.');

/// What a page calls a credential's reference: "MCP server GitHub" for
/// `MCP:GitHub`, and the reference itself for any other.
String credentialName(String ref) =>
    ref.length > 4 && ref.substring(0, 4).toUpperCase() == 'MCP:'
    ? 'MCP server ${ref.substring(4)}'
    : ref;

/// Where a server gets a key: a header, a variable of its program, or what
/// stands after the `?` of its address.
enum McpKeyKind {
  header('header'),
  variable('variable'),
  query('in the address');

  const McpKeyKind(this.label);

  /// In Credentials, after the server's name.
  final String label;
}

/// One key of a server. A read never brings its value.
@immutable
class McpKey {
  const McpKey(this.kind, this.name);
  final McpKeyKind kind;

  /// A header's or a variable's. The address has only one, with no name of
  /// its own.
  final String name;

  String get title => name.isEmpty ? 'Key' : name;

  factory McpKey.fromJson(Map<String, Object?> json) {
    final kind = McpKeyKind.values.asNameMap()[json['kind']];
    final name = json['name'];
    if (kind == null || name is! String?) throw _invalid;
    return McpKey(kind, name ?? '');
  }

  @override
  bool operator ==(Object other) =>
      other is McpKey && other.kind == kind && other.name == name;

  @override
  int get hashCode => Object.hash(kind, name);

  @override
  String toString() => 'McpKey(${kind.name} $name)';
}

/// A key as a save sends it. With no [value] the stored one stays.
class McpKeyEdit {
  const McpKeyEdit(this.key, [this.value]);
  final McpKey key;
  final String? value;

  Map<String, Object?> toJson() => {
    'kind': key.kind.name,
    'name': key.name,
    'value': ?value,
  };

  /// Never the value.
  @override
  String toString() => 'McpKeyEdit($key)';
}

/// A program or an address that gives agents tools, as saved. Its keys have
/// names here and no values.
@immutable
class McpServer {
  const McpServer({
    this.ref,
    required this.name,
    this.on = true,
    this.places = const [ConnectionPlace.global],
    this.url,
    this.command,
    this.args = const [],
    this.keys = const [],
  });

  /// Atem's reference to it, `MCP:<name>`. Null until it is saved.
  final String? ref;
  final String name;
  final bool on;
  final List<ConnectionPlace> places;

  /// Its address, without what stands after the `?`. Null for a program.
  final String? url;
  final String? command;
  final List<String> args;
  final List<McpKey> keys;

  /// The program and its arguments on one line.
  String get line => CommandLine.join([?command, ...args]);

  McpServer copyWith({bool? on, List<ConnectionPlace>? places}) => McpServer(
    ref: ref,
    name: name,
    on: on ?? this.on,
    places: places ?? this.places,
    url: url,
    command: command,
    args: args,
    keys: keys,
  );

  factory McpServer.fromJson(Map<String, Object?> json) {
    final ref = json['ref'], name = json['name'], on = json['on'];
    final places = json['places'], keys = json['keys'];
    final url = json['url'], command = json['command'], args = json['args'];
    if (ref is! String ||
        ref.isEmpty ||
        name is! String ||
        on is! bool ||
        places is! List ||
        places.any((place) => place is! Map) ||
        url is! String? ||
        command is! String? ||
        (url == null) == (command == null) ||
        args is! List? ||
        args?.any((arg) => arg is! String) == true ||
        keys is! List ||
        keys.any((key) => key is! Map)) {
      throw _invalid;
    }
    return McpServer(
      ref: ref,
      name: name,
      on: on,
      places: [
        for (final place in places.cast<Map>())
          ConnectionPlace.fromJson(Map<String, Object?>.from(place)),
      ],
      url: url,
      command: command,
      args: [...?args?.cast<String>()],
      keys: [
        for (final key in keys.cast<Map>())
          McpKey.fromJson(Map<String, Object?>.from(key)),
      ],
    );
  }

  /// What a save sends, with the new values in [keys]. Without them every
  /// key keeps its stored one.
  Map<String, Object?> toJson([List<McpKeyEdit>? keys]) => {
    'ref': ?ref,
    'name': name,
    'on': on,
    'places': [for (final place in places) place.toJson()],
    'url': ?url,
    'command': ?command,
    'args': args,
    'keys': [
      for (final key in keys ?? [for (final key in this.keys) McpKeyEdit(key)])
        key.toJson(),
    ],
  };

  @override
  bool operator ==(Object other) =>
      other is McpServer &&
      other.ref == ref &&
      other.name == name &&
      other.on == on &&
      listEquals(other.places, places) &&
      other.url == url &&
      other.command == command &&
      listEquals(other.args, args) &&
      listEquals(other.keys, keys);

  @override
  int get hashCode => Object.hash(
    ref,
    name,
    on,
    Object.hashAll(places),
    url,
    command,
    Object.hashAll(args),
    Object.hashAll(keys),
  );

  @override
  String toString() => 'McpServer(${ref ?? name})';
}

/// What a read of the servers gives. `revision` names it, for the save that
/// is based on it.
typedef McpServers = ({List<McpServer> servers, String revision});

/// Why the shared core won't take a server or its JSON: its `code`, the
/// `member` that is about, and the header or variable in it. Never a value.
typedef McpRefusal = ({String code, String? member, String? name});

/// One server that pasted JSON names. With a [refusal] it has only a name;
/// with a [nameRefusal] it needs another one.
class PastedServer {
  const PastedServer({
    required this.name,
    this.nameRefusal,
    this.url,
    this.command,
    this.args = const [],
    this.keys = const [],
    this.refusal,
  });
  final String name;

  /// The code of why the name can't be used.
  final String? nameRefusal;
  final String? url, command;
  final List<String> args;

  /// With the values the JSON gave, for the form alone.
  final List<McpKeyEdit> keys;
  final McpRefusal? refusal;

  factory PastedServer.fromJson(Map<String, Object?> json) => PastedServer(
    name: json['name'] as String,
    nameRefusal: json['nameRefusal'] as String?,
    url: json['url'] as String?,
    command: json['command'] as String?,
    args: [...?(json['args'] as List?)?.cast<String>()],
    keys: [
      for (final key in (json['keys'] as List? ?? const []).cast<Map>())
        McpKeyEdit(
          McpKey.fromJson(Map<String, Object?>.from(key)),
          key['value'] as String?,
        ),
    ],
    refusal: mcpRefusal(json['refusal']),
  );

  /// Never a value.
  @override
  String toString() => 'PastedServer($name)';
}

typedef PastedServers = ({List<PastedServer> servers, McpRefusal? refusal});

McpRefusal? mcpRefusal(Object? json) => switch (json) {
  {'code': final String code} => (
    code: code,
    member: (json as Map)['member'] as String?,
    name: json['name'] as String?,
  ),
  _ => null,
};

/// A command typed on one line: spaces split it, "…" and '…' keep theirs, and
/// what touches is one word. Nothing in it is expanded.
abstract final class CommandLine {
  static final _space = RegExp(r'[ \t\r\n]');

  /// The words of [line]. Null while a quote is open.
  static List<String>? split(String line) {
    final words = <String>[];
    StringBuffer? word;
    String? quote;
    for (final rune in line.runes) {
      final char = String.fromCharCode(rune);
      if (quote != null) {
        char == quote ? quote = null : word!.write(char);
      } else if (char == '"' || char == "'") {
        quote = char;
        word ??= StringBuffer();
      } else if (_space.hasMatch(char)) {
        if (word != null) words.add('$word');
        word = null;
      } else {
        (word ??= StringBuffer()).write(char);
      }
    }
    if (quote != null) return null;
    return [...words, if (word != null) '$word'];
  }

  /// [words] on one line, which [split] gives back.
  static String join(List<String> words) => words.map(_quoted).join(' ');

  static String _quoted(String word) {
    if (word.isNotEmpty && !word.contains(RegExp('[ \\t\\r\\n"\']'))) {
      return word;
    }
    if (!word.contains('"')) return '"$word"';
    // A quote stands between the other kind.
    return word.splitMapJoin(
      '"',
      onMatch: (_) => "'\"'",
      onNonMatch: (part) => part.isEmpty ? '' : '"$part"',
    );
  }
}

/// The wording for MCP servers in Connections and in Credentials.
abstract final class McpRules {
  static const title = 'MCP servers';
  static const add = 'Add an MCP server';
  static const text = 'The server’s own instructions say what to fill in.';
  static const none = 'None yet.';
  static const hint =
      'If an agent asks before it uses a tool, its own settings decide.';
  static const unsaved = ToolRules.unsaved;
  static const reopen = 'Go back and open Connections again.';

  static const nameHint = 'GitHub';
  static const addressHint = 'https://…';
  static const commandHint = 'npx @playwright/mcp';
  static const keyHint =
      'Agents use it through this server, but don’t see it. You find it in Credentials too.';
  static const pastedKeyHint =
      'The key from the JSON. Agents use it, but don’t see it.';
  static const variableHint = 'Put keys here, not in the command.';
  static const commandNote =
      'It runs on the host as your own user, like the agent itself.';
  static const inAddress = 'In the address';
  static const jsonLabel = 'JSON from its instructions';
  static const pick = 'It has several servers. Pick one to fill in.';

  static String editTitle(McpServer server) => 'Edit ${server.name}';
  static String removeTitle(McpServer server) => 'Remove ${server.name}?';
  static const removeText =
      'Agents you start afterwards don’t get it. Its key is deleted.';
  static String removed(McpServer server) => '${server.name} is removed.';
  static String switched(McpServer server, bool on) => on
      ? 'New agents get ${server.name}.'
      : 'New agents no longer get ${server.name}.';
  static String morePlaces(int count) =>
      '$count places now. Change them all under Access.';

  /// "Web address · has a key", "Runs on the host · no key"
  static String about(McpServer server) =>
      '${server.url != null ? 'Web address' : 'Runs on the host'} · ${server.keys.isEmpty ? 'no key' : 'has a key'}';

  /// "For Portal"
  static String places(
    McpServer server,
    List<AccountGroup> groups,
    Map<String, String> hosts,
  ) => ToolRules.places(server.places, groups, hosts);

  /// The name a pasted server starts with in the form.
  static String formName(String name) =>
      name.isEmpty ? '' : name[0].toUpperCase() + name.substring(1);

  // In Credentials.
  static String keyLine(McpServer server, McpKey key) =>
      '${server.name} · ${key.kind.label}';
  static String changeText(McpServer server, McpKey key) =>
      key.kind == McpKeyKind.query
      ? 'What stands after the ? of ${server.name}’s address. The new one takes the place of the old one.'
      : '${key.name} of ${server.name}. The new value takes the place of the old one.';

  /// A web server's usual key is a header with this name, and its value
  /// begins with "Bearer".
  static const authorization = 'Authorization';
  static String valueHint(McpKeyKind kind, String name) =>
      name.toLowerCase() == authorization.toLowerCase()
      ? 'Bearer …'
      : kind == McpKeyKind.header
      ? 'Its value'
      : 'Value';

  // Refusals.
  static const badName =
      "Use a name of 1 to 32 letters, digits, spaces, '_' or '-', starting and ending with a letter or digit.";
  static const nameTaken = 'Another server has this name.';
  static const badAddress =
      'Enter an https:// address. An http:// one works only for this host itself, with no key.';
  static const badQuery =
      'What stands after the ? of the address has a space, a # or a character that isn’t allowed there.';
  static const badCommand =
      'Start with the program’s name, or its whole path, then its arguments.';
  static const openQuote = 'A quote in the command isn’t closed.';
  static const badHeaders =
      'Use up to 16 headers, each with its own name and a value in plain letters, digits and signs.';
  static const badVariables =
      'Use up to 16 variables, each with its own name of letters, digits and _, not starting with a digit.';
  static const sse =
      'This is an SSE server, an older kind that agents don’t get. Look for a streamable HTTP address in its instructions.';
  static const tooLong = 'That is too long to save.';
  static const notJson = 'This isn’t the JSON of an MCP server.';

  /// A refused member's name comes from the pasted text and can be as long.
  static String _short(String name) => name.runes.length > 40
      ? '${String.fromCharCodes(name.runes.take(40))}…'
      : name;

  /// The words for a refusal, of a save or of pasted JSON.
  static String refusal(McpRefusal refusal) {
    final (:code, :member, :name) = refusal;
    return switch (code) {
      'name' => badName,
      'name_twice' => nameTaken,
      'url' => badAddress,
      'query' => badQuery,
      'address' =>
        'A server has an address or a command, and only one of them.',
      'command' || 'args' => badCommand,
      'headers' => badHeaders,
      'env' => badVariables,
      // An empty one is refused as its length too.
      'length' when member == 'url' => badAddress,
      'length' when member == 'command' => badCommand,
      'length' || 'size' => tooLong,
      'member' =>
        'Astation can’t use “${_short(member ?? '')}” in a server’s settings.',
      'sse' => sse,
      'placeholder' =>
        'Put the key itself in place of \${…}: ${[?member, ?name].map(_short).join(' › ')}.',
      'not_object' || 'json' || 'servers' => notJson,
      _ => unsaved,
    };
  }
}
