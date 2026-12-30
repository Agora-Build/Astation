import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

import 'account_connection.dart';
import 'account_group.dart';

const _invalid = FormatException('Invalid agent tool.');

enum ToolKind { tool, rule }

/// One thing agents are told at their start: a program on their host, or a
/// rule for working together.
@immutable
class AgentTool {
  const AgentTool({
    required this.id,
    required this.kind,
    this.builtIn = false,
    this.textChanged = false,
    this.on = true,
    this.places = const [ConnectionPlace.global],
    required this.name,
    this.command,
    this.text,
  });

  /// A tool or rule of the owner's.
  AgentTool.own({
    required this.kind,
    required String name,
    String? command,
    required String text,
  }) : id = newId(),
       builtIn = false,
       textChanged = false,
       on = true,
       places = const [ConnectionPlace.global],
       name = name.trim(),
       command = command?.trim(),
       text = text.trim();

  final String id;
  final ToolKind kind;

  /// Atem brings it. Only its tick, places and text can change.
  final bool builtIn;

  /// The owner's own words are in the place of Atem's.
  final bool textChanged;
  final bool on;
  final List<ConnectionPlace> places;
  final String name;

  /// The program Atem looks for on each host. Null for a rule, and for what
  /// Atem does itself.
  final String? command;

  /// What agents are told. Null for the one that Atem writes for each agent.
  final String? text;

  static String newId() {
    final random = Random.secure();
    return 'my-${[for (var i = 0; i < 12; i++) random.nextInt(16).toRadixString(16)].join()}';
  }

  AgentTool copyWith({bool? on, List<ConnectionPlace>? places}) => AgentTool(
    id: id,
    kind: kind,
    builtIn: builtIn,
    textChanged: textChanged,
    on: on ?? this.on,
    places: places ?? this.places,
    name: name,
    command: command,
    text: text,
  );

  /// The same with other words. Null puts a built-in one's own words back.
  AgentTool told(String? text) => AgentTool(
    id: id,
    kind: kind,
    builtIn: builtIn,
    textChanged: builtIn && text != null,
    on: on,
    places: places,
    name: name,
    command: command,
    text: text,
  );

  factory AgentTool.fromJson(Map<String, Object?> json) {
    final id = json['id'], name = json['name'], places = json['places'];
    final on = json['on'], command = json['command'], text = json['text'];
    final kind = ToolKind.values.asNameMap()[json['kind']];
    if (id is! String ||
        id.isEmpty ||
        kind == null ||
        name is! String ||
        on is! bool ||
        places is! List ||
        places.any((place) => place is! Map) ||
        command is! String? ||
        text is! String?) {
      throw _invalid;
    }
    return AgentTool(
      id: id,
      kind: kind,
      builtIn: json['builtIn'] == true,
      textChanged: json['textChanged'] == true,
      on: on,
      places: [
        for (final place in places.cast<Map>())
          ConnectionPlace.fromJson(Map<String, Object?>.from(place)),
      ],
      name: name,
      command: command,
      text: text,
    );
  }

  /// What a save writes: a built-in one's name, command and unchanged words
  /// are Atem's, so they aren't in it.
  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'on': on,
    'places': [for (final place in places) place.toJson()],
    if (!builtIn) ...{'name': name, 'command': ?command},
    if (!builtIn || textChanged) 'text': ?text,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentTool &&
      other.id == id &&
      other.kind == kind &&
      other.builtIn == builtIn &&
      other.textChanged == textChanged &&
      other.on == on &&
      listEquals(other.places, places) &&
      other.name == name &&
      other.command == command &&
      other.text == text;

  @override
  int get hashCode => Object.hash(
    id,
    kind,
    builtIn,
    textChanged,
    on,
    Object.hashAll(places),
    name,
    command,
    text,
  );

  @override
  String toString() => 'AgentTool($id)';
}

/// What a connected host says of the tools: the `version` of the list it
/// looked with, and the IDs of those whose program it doesn't have.
typedef HostTools = ({int version, Set<String> missing});

/// What a read of the tools gives. `version` is the saved list's own, 0 while
/// there is none; `revision` names the read, which a save passes back.
/// `needsUpdate`: a newer Astation wrote the list, so this one can't read it
/// and mustn't write over it.
@immutable
class AgentTools {
  const AgentTools({
    required this.revision,
    this.version = 0,
    this.needsUpdate = false,
    this.entries = const [],
    this.hosts = const {},
  });

  final String revision;
  final int version;
  final bool needsUpdate;

  /// Each kind in the order agents read it.
  final List<AgentTool> entries;

  /// Only of the hosts that are connected and say so, by their ID.
  final Map<String, HostTools> hosts;

  factory AgentTools.fromJson(Map<String, Object?> json) {
    final revision = json['revision'], version = json['version'];
    final entries = json['entries'], hosts = json['hosts'];
    if (revision is! String ||
        version is! int ||
        entries is! List ||
        hosts is! Map?) {
      throw _invalid;
    }
    return AgentTools(
      revision: revision,
      version: version,
      needsUpdate: json['needsUpdate'] == true,
      entries: [
        for (final entry in entries.cast<Map>())
          AgentTool.fromJson(Map<String, Object?>.from(entry)),
      ],
      hosts: {
        for (final MapEntry(key: id, value: host)
            in (hosts ?? const {}).entries)
          id as String: (
            version: (host as Map)['version'] as int,
            missing: {...(host['missing'] as List).cast<String>()},
          ),
      },
    );
  }

  List<AgentTool> of(ToolKind kind) => [
    for (final entry in entries)
      if (entry.kind == kind) entry,
  ];
}

/// Why the shared core won't take a list: its `code`, and the entry at
/// `index` of its `kind`.
typedef ToolsRefusal = ({String code, ToolKind? kind, int? index});

/// The Agent Tools page's wording.
abstract final class ToolRules {
  static const title = 'Agent Tools';
  static const lead = 'What your agents know from the start.';
  static const summary = 'What your agents know from the start';
  static const needsUpdate = 'Update Astation to see and change these.';
  static const saved = 'Saved for all your devices. New agents get it.';
  static const unsaved = 'The change wasn’t saved. Try again.';
  static const reopen = 'Go back and open Agent Tools again.';

  static String part(ToolKind kind) => switch (kind) {
    ToolKind.tool => 'On your hosts',
    ToolKind.rule => 'Working together',
  };
  static String none(ToolKind kind) => switch (kind) {
    ToolKind.tool => 'No tools yet.',
    ToolKind.rule => 'No rules yet.',
  };
  static String add(ToolKind kind) => switch (kind) {
    ToolKind.tool => 'Add a tool',
    ToolKind.rule => 'Add a rule',
  };
  static String addText(ToolKind kind) => switch (kind) {
    ToolKind.tool => 'A program that is on one of your hosts already.',
    ToolKind.rule => 'How your agents work with each other.',
  };
  static String nameHint(ToolKind kind) => switch (kind) {
    ToolKind.tool => 'GitHub command line',
    ToolKind.rule => 'One agent merges',
  };
  static const commandHint = 'gh';
  static String textHint(ToolKind kind) => switch (kind) {
    ToolKind.tool => 'When to use it, and how to start.',
    ToolKind.rule => 'What they should do, in a few sentences.',
  };

  static String switched(AgentTool tool, bool on) => on
      ? 'New agents get ${tool.name}.'
      : 'New agents no longer get ${tool.name}.';
  static String removeTitle(AgentTool tool) => 'Remove ${tool.name}?';
  static const removeText = 'Agents you start afterwards aren’t told about it.';
  static String removed(AgentTool tool) => '${tool.name} is removed.';

  /// Atem writes this one for each agent, so it has no text to change.
  static const written =
      'Atem writes this text for each agent, because Claude and Codex keep memory in different ways. Never put a key or password in either.';

  /// What a tool is for, in the owner's words: ours for Atem's own, and the
  /// text itself for the owner's.
  static String what(AgentTool tool) =>
      _what[tool.builtIn ? tool.id : ''] ?? tool.text ?? '';
  static const _what = {
    'files': 'Agents show you a page, picture or folder as a link.',
    'memory': 'Agents keep facts for later, find them again, and share longer notes with each other.',
    'dialf': 'See and use a phone: its screen, taps, calls and texts.',
    'audictl': 'List and switch audio devices, volume and sample rate.',
    'review': 'For work to review, agents make a web page, ask each other, and update it when all agree.',
  };

  /// A row's last line: where a tool is, or whom a rule is for. Null while
  /// nothing is known. [hosts] is every paired host's name by its ID.
  static String? line(
    AgentTool tool,
    AgentTools tools,
    List<AccountGroup> groups,
    Map<String, String> hosts,
  ) => tool.kind == ToolKind.rule
      ? places(tool.places, groups, hosts)
      : installed(tool, tools, hosts);

  /// "For Every host", "For Portal, Genie"
  static String places(
    List<ConnectionPlace> places,
    List<AccountGroup> groups,
    Map<String, String> hosts,
  ) {
    final names = [
      for (final place in ConnectionRules.listed(places, groups, hosts))
        ConnectionRules.placeName(place, groups, hosts),
    ];
    return 'For ${names.isEmpty ? 'nobody yet' : names.join(', ')}';
  }

  /// Which hosts have the tool's program, of what the connected ones say. The
  /// owner's own tool is unknown to a host that hasn't read this list yet.
  static String? installed(
    AgentTool tool,
    AgentTools tools,
    Map<String, String> hosts,
  ) {
    if (tool.command == null) return 'On all your hosts';
    final heard = {for (final id in hosts.keys) id: ?tools.hosts[id]};
    final known = {
      for (final MapEntry(key: id, value: host) in heard.entries)
        if (tool.builtIn || host.version >= tools.version) id: host,
    };
    if (known.isEmpty) {
      return heard.isEmpty ? null : 'Atem is looking for it on your hosts.';
    }
    String names(bool missing) => GroupRules.names([
      for (final MapEntry(key: id, value: host) in known.entries)
        if (host.missing.contains(tool.id) == missing) hosts[id]!,
    ]);
    final have = names(false), lack = names(true);
    final all = known.length == hosts.length;
    if (lack.isEmpty) return all ? 'On all your hosts' : 'On $have';
    if (have.isEmpty) return all ? 'Not on your hosts yet' : 'Not on $lack yet';
    return 'Only on $have';
  }

  /// Under a tool's name on its own sheet.
  static String told(
    AgentTool tool,
    AgentTools tools,
    Map<String, String> hosts,
  ) {
    if (tool.kind == ToolKind.rule) {
      return 'Every agent reads this at its start.';
    }
    final line = installed(tool, tools, hosts);
    return [
      if (line != null) line.endsWith('.') ? line : '$line.',
      'This is what Atem tells an agent when it starts.',
    ].join(' ');
  }

  static const badCommand =
      'Only the program’s name, without a path or arguments.';
  static const longTool = 'Up to 300 characters.';
  static const longRule = 'Up to 1,000 characters.';
  static const tooLong =
      'The texts of all that is ticked are too long together. Shorten one, or untick one.';
  static const tooMany = 'There can be 32 tools and 32 rules.';

  /// The words for a refusal of [entries].
  static String refusal(ToolsRefusal refusal, List<AgentTool> entries) {
    final (:code, :kind, :index) = refusal;
    final named = index == null
        ? null
        : entries
              .where((entry) => entry.kind == kind)
              .elementAtOrNull(index)
              ?.name;
    return switch (code) {
      'count' => tooMany,
      'name' =>
        (named ?? '').characters.length > 64
            ? GroupRules.nameTooLong
            : GroupRules.badName,
      'command' => badCommand,
      'text' => kind == ToolKind.rule ? longRule : longTool,
      'total' => tooLong,
      _ => unsaved,
    };
  }
}
