import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'account_connection.dart';
import 'account_project.dart';

const _invalid = FormatException('Invalid item.');

enum ScopedKind {
  credential('Add credential', 'Name, e.g. FISH_AUDIO_API_KEY'),
  fact('Add fact', 'One short, lasting fact'),
  vault('New vault', 'What it’s for');

  const ScopedKind(this.addButton, this.hint);

  /// The button over the list, and its sheet's title.
  final String addButton;

  /// What the sheet's first field asks for.
  final String hint;
}

/// A credential, a fact or a vault. Each is in exactly one of Atem's four
/// scopes.
@immutable
class ScopedItem {
  const ScopedItem({
    this.id = '',
    required this.kind,
    required this.name,
    this.description = '',
    this.detail = '',
    required this.scope,
    this.service,
    this.isDefault = false,
  });

  /// What its store names it by. Empty until it is saved.
  final String id;
  final ScopedKind kind;

  /// A credential's name, a fact's text, or what a vault is for.
  final String name;

  /// What agents should use a credential for. Every host reads it.
  final String description;

  /// What its store knows of it: "version 2 · last used by Genie at 21:40".
  final String detail;
  final ConnectionPlace scope;

  /// Groups a credential with the other keys for one service.
  final String? service;

  /// Agents that ask for its service without a name get this one.
  final bool isDefault;

  /// "Notarizes the Mac app · version 1 · never fetched"
  String get summary => [
    if (description.isNotEmpty) description,
    if (detail.isNotEmpty) detail,
  ].join(' · ');

  ScopedItem copyWith({String? id, ConnectionPlace? scope, bool? isDefault}) =>
      ScopedItem(
        id: id ?? this.id,
        kind: kind,
        name: name,
        description: description,
        detail: detail,
        scope: scope ?? this.scope,
        service: service,
        isDefault: isDefault ?? this.isDefault,
      );

  factory ScopedItem.fromJson(Map<String, Object?> json) {
    final id = json['id'], kind = json['kind'], name = json['name'];
    final description = json['description'], detail = json['detail'];
    final scope = json['scope'], service = json['service'];
    final isDefault = json['isDefault'];
    if (id is! String ||
        id.isEmpty ||
        kind is! String ||
        !ScopedKind.values.any((value) => value.name == kind) ||
        name is! String ||
        description is! String ||
        detail is! String ||
        scope is! Map ||
        service is! String? ||
        isDefault is! bool) {
      throw _invalid;
    }
    return ScopedItem(
      id: id,
      kind: ScopedKind.values.byName(kind),
      name: name,
      description: description,
      detail: detail,
      scope: ConnectionPlace.fromJson(Map<String, Object?>.from(scope)),
      service: service,
      isDefault: isDefault,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'name': name,
    'description': description,
    'detail': detail,
    'scope': scope.toJson(),
    'service': service,
    'isDefault': isDefault,
  };

  @override
  bool operator ==(Object other) =>
      other is ScopedItem &&
      other.id == id &&
      other.kind == kind &&
      other.name == name &&
      other.description == description &&
      other.detail == detail &&
      other.scope == scope &&
      other.service == service &&
      other.isDefault == isDefault;

  @override
  int get hashCode => Object.hash(
    id,
    kind,
    name,
    description,
    detail,
    scope,
    service,
    isDefault,
  );

  @override
  String toString() => 'ScopedItem(${toJson()})';
}

enum ScopedOp { add, changeValue, move, copy, makeDefault, delete }

/// One change to the scoped lists.
@immutable
class ScopedChange {
  /// A new item, with a credential's value.
  const ScopedChange.add(this.item, {this.value})
    : op = ScopedOp.add,
      to = null;

  /// Change value: the credential's new value takes the place of the old
  /// one. Its scope, name, description, service and default stay.
  const ScopedChange.changeValue(this.item, String this.value)
    : op = ScopedOp.changeValue,
      to = null;

  /// Change scope: the item leaves its scope for another.
  const ScopedChange.move(this.item, ConnectionPlace this.to)
    : op = ScopedOp.move,
      value = null;

  /// Copy to: a separate item in another scope. A credential's copy is no
  /// service's default.
  const ScopedChange.copy(this.item, ConnectionPlace this.to)
    : op = ScopedOp.copy,
      value = null;

  /// The credential becomes its service's default, in place of any other:
  /// a named one, or one a connection brings.
  const ScopedChange.makeDefault(this.item)
    : op = ScopedOp.makeDefault,
      to = null,
      value = null;

  const ScopedChange.delete(this.item)
    : op = ScopedOp.delete,
      to = null,
      value = null;

  final ScopedOp op;
  final ScopedItem item;
  final ConnectionPlace? to;
  final String? value;

  Map<String, Object?> toJson() => {
    'op': op.name,
    'item': item.toJson(),
    'to': ?to?.toJson(),
    'value': ?value,
  };

  @override
  bool operator ==(Object other) =>
      other is ScopedChange &&
      other.op == op &&
      other.item == item &&
      other.to == to &&
      other.value == value;

  @override
  int get hashCode => Object.hash(op, item, to, value);

  /// Never the value.
  @override
  String toString() => 'ScopedChange(${op.name}, $item, $to)';
}

/// What a sheet gives: a change to save, with the sentence the device's check
/// shows for a credential; why not; or nothing to save.
@immutable
class ScopedEdit {
  const ScopedEdit.save(ScopedChange this.change, [this.reason])
    : refusal = null;
  const ScopedEdit.refused(String this.refusal) : change = null, reason = null;
  const ScopedEdit.unchanged() : change = null, reason = null, refusal = null;

  final ScopedChange? change;

  /// Null for a fact or a vault, which is saved at once.
  final String? reason;
  final String? refusal;

  @override
  bool operator ==(Object other) =>
      other is ScopedEdit &&
      other.change == change &&
      other.reason == reason &&
      other.refusal == refusal;

  @override
  int get hashCode => Object.hash(change, reason, refusal);

  @override
  String toString() => 'ScopedEdit($change, $reason, $refusal)';
}

typedef ScopedRow = ({ScopedItem item, String detail, bool unused});

/// `title` is "Everywhere" for Global, else the scope's name. `detail` is a
/// row's description and detail, or what a closer scope does to it; `unused`
/// when a closer scope has its own, so the project's agents never get it.
typedef ScopedGroup = ({
  ConnectionPlace place,
  String title,
  String who,
  List<ScopedRow> rows,
});

/// A connection's item at the top of Credentials. Its connection decides
/// where it works.
typedef ConnectedRow = ({
  String connection,
  String item,
  String title,
  List<String> pills,
  String detail,
});

/// What a read of a list gives. `unfinished` is only ever set for credentials.
typedef ScopedItemsAnswer = ({List<ScopedItem> items, bool unfinished});

/// The scoped lists' wording and rules, the same as on the Mac. `hosts` is
/// every paired host's name by its ID, in the order the phone lists them.
abstract final class ScopedList {
  static const allCredentials =
      'Everything agents can ask to use. Every host sees the names and descriptions. Values go only where you give access.';
  static const unfinished =
      'Credentials weren’t fully updated after a change to your hosts or projects.';
  static const nothing = 'Nothing here yet.';
  static const fromConnections = 'From connections';
  static const connectionsNote = 'Agents use these and never see the key';
  static const named = 'Named by you';
  static const everyHost = 'Every paired host';
  static const deleted = 'Deleted.';

  /// The Global vault where hosts look up repo names. Atem keeps it, so it
  /// isn't listed among the owner's vaults.
  static const repoDirectory = 'atem.repos';

  /// "Git repo", "Project", "Host" or "Global".
  static String label(ConnectionPlace place) => switch (place.scope) {
    'repo' => 'Git repo',
    'project' => 'Project',
    'host' => 'Host',
    _ => 'Global',
  };

  /// "Everywhere", the project's or the host's name, or the repo's short
  /// name.
  static String name(
    ConnectionPlace place,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) => place == ConnectionPlace.global
      ? 'Everywhere'
      : ConnectionRules.placeName(place, projects, hosts);

  /// Whether a project's agents get what is kept in [place].
  static bool applies(ConnectionPlace place, AccountProject project) =>
      switch (place.scope) {
        'project' => place.id == project.id,
        'host' => project.hosts.contains(place.id),
        'repo' => project.repos.contains(place.id),
        _ => true,
      };

  /// The hosts whose agents get what a scope holds. A repo's credentials go
  /// to the hosts of every project that has the repo; its facts and vaults
  /// to any agent working in it.
  static String who(
    ConnectionPlace place,
    ScopedKind kind,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) => switch (place.scope) {
    'global' => everyHost,
    'repo' when kind != ScopedKind.credential => 'Agents working in this repo',
    _ => ConnectionRules.who(place, projects, hosts),
  };

  /// The items by scope: Git repos, projects, hosts, then Global. A project's
  /// list has only what applies to its agents. A scope with nothing is left
  /// out.
  static List<ScopedGroup> groups(
    ScopedKind kind,
    List<ScopedItem> items, {
    AccountProject? project,
    required List<AccountProject> projects,
    required Map<String, String> hosts,
  }) {
    final all = [
      for (final item in items)
        if (item.kind == kind &&
            !(kind == ScopedKind.vault &&
                item.scope == ConnectionPlace.global &&
                item.name == repoDirectory) &&
            (project == null || applies(item.scope, project)))
          item,
    ];
    final repos =
        project?.repos ??
        {
          for (final item in all)
            if (item.scope.scope == 'repo') item.scope.id!,
        };
    final places = [
      for (final repo in repos) ConnectionPlace.repo(repo),
      for (final row in projects) ConnectionPlace.project(row.id),
      for (final id in hosts.keys) ConnectionPlace.host(id),
      ConnectionPlace.global,
    ];
    ScopedRow row(ScopedItem item) {
      final closer = project == null ? null : hidden(item, all, project, hosts);
      return (
        item: item,
        detail: closer ?? item.summary,
        unused: closer?.startsWith('Not used') ?? false,
      );
    }

    return [
      for (final place in places)
        if (all.any((item) => item.scope == place))
          (
            place: place,
            title: name(place, projects, hosts),
            who: who(place, kind, projects, hosts),
            rows: [
              for (final item in all)
                if (item.scope == place) row(item),
            ],
          ),
    ];
  }

  /// What a closer scope does to a credential in a project, where one of the
  /// same name is used instead: every closer scope that has its own, in the
  /// order agents look (repo, project, host). Null when the project's agents
  /// always get this one.
  static String? hidden(
    ScopedItem item,
    List<ScopedItem> among,
    AccountProject project,
    Map<String, String> hosts,
  ) {
    if (item.kind != ScopedKind.credential) return null;
    final closer = [
      for (final other in among)
        if (other.id != item.id &&
            other.kind == ScopedKind.credential &&
            sameName(other.name, item.name) &&
            applies(other.scope, project))
          other.scope,
    ];
    final scope = item.scope.scope;
    final repos = [
      if (scope != 'repo')
        for (final place in closer)
          if (place.scope == 'repo') AccountProject.shortName(place.id!),
    ];
    final own = [
      if (scope == 'global')
        for (final place in closer)
          if (place.scope == 'host') hosts[place.id] ?? place.id!,
    ];
    // The project's own goes to every agent in the project, so this one is
    // never used here.
    if ((scope == 'host' || scope == 'global') &&
        closer.any((place) => place.scope == 'project')) {
      final names = [...repos, project.name, ...own];
      return 'Not used here: ${ProjectRules.names(names)} ${names.length == 1 ? 'has its' : 'have their'} own';
    }
    if (repos.isEmpty && own.isEmpty) return null;
    final inRepos = 'in ${repos.join(' and ')}';
    final onHosts = 'on ${ProjectRules.names(own)}';
    if (own.isEmpty) return 'Except $inRepos: the repo has its own';
    if (repos.isEmpty) return 'Except $onHosts: the host has its own';
    return 'Except $inRepos and $onHosts: each has its own';
  }

  /// Atem compares credential names ignoring ASCII case, and a name has only
  /// ASCII.
  static bool sameName(String one, String other) =>
      one.toLowerCase() == other.toLowerCase();

  /// What Atem sees of the connections, and in a project only what its agents
  /// can use.
  static List<ConnectedRow> connected(
    List<AccountConnection> connections, {
    AccountProject? project,
    required List<AccountProject> projects,
    required Map<String, String> hosts,
  }) => [
    for (final connection in connections)
      for (final item in connection.shown)
        if (ConnectionRules.places(item, projects, hosts) case final places
            when project == null ||
                places.any((place) => applies(place, project)))
          (
            connection: connection.id,
            item: item.id,
            title: connection.fullName(item),
            pills: ConnectionRules.pills(item, projects, hosts),
            detail: item.description.isNotEmpty
                ? item.description
                : places.isEmpty
                ? ConnectionRules.noAccessYet
                : [
                    for (final place in places)
                      ConnectionRules.placeName(place, projects, hosts),
                  ].join(', '),
          ),
  ];

  /// The credentials a project's hosts read because they are in it: its own
  /// and its repos', both what connections bring and the named ones.
  static List<String> ofProject(
    AccountProject project,
    List<ScopedItem> items,
    List<AccountConnection> connections,
  ) {
    bool own(ConnectionPlace place) =>
        place == ConnectionPlace.project(project.id) ||
        place.scope == 'repo' && project.repos.contains(place.id);
    return [
      for (final connection in connections)
        for (final item in connection.shown)
          if (item.places.any(own)) connection.fullName(item),
      for (final item in items)
        if (item.kind == ScopedKind.credential && own(item.scope)) item.name,
    ];
  }

  /// An item's own sheet: "Project: truck-genie. Claude Code in this project
  /// · version 2".
  static String about(
    ScopedItem item,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) => [
    '${label(item.scope)}: ${name(item.scope, projects, hosts)}.',
    if (item.summary.isNotEmpty) item.summary,
  ].join(' ');

  /// What the device's check shows for deleting a credential. A fact or a
  /// vault is deleted at once.
  static String? deleteReason(ScopedItem item) =>
      item.kind == ScopedKind.credential ? 'Delete ${item.name}' : null;

  static String defaultReason(ScopedItem item) =>
      'Make ${item.name} the default for ${item.service}';

  static String defaultSaved(ScopedItem item) =>
      '${item.name} is the default for ${item.service}.';
}

enum ScopeMode { add, move, copy }

typedef ScopeChoice = ({ConnectionPlace place, String name, String who});

/// One of the four scopes in the sheet. With no `choices` the row can't be
/// picked and says `empty`; `initial` is its choice when the sheet opens.
typedef ScopeRow = ({
  String scope,
  String title,
  List<ScopeChoice> choices,
  String empty,
  ConnectionPlace? initial,
});

/// The sheet that Add, Change scope and Copy to share: what it says, and the
/// scopes it offers.
class ScopePick {
  /// [project] is the page's own, where a new item starts. [repos] are the
  /// ones the hosts report; every project's are offered too.
  ScopePick.add(
    ScopedKind kind, {
    AccountProject? project,
    required List<AccountProject> projects,
    required Map<String, String> hosts,
    List<String> repos = const [],
  }) : this._(ScopeMode.add, kind, null, project, projects, hosts, repos);

  ScopePick.move(
    ScopedItem item, {
    required List<AccountProject> projects,
    required Map<String, String> hosts,
    List<String> repos = const [],
  }) : this._(ScopeMode.move, item.kind, item, null, projects, hosts, repos);

  ScopePick.copy(
    ScopedItem item, {
    required List<AccountProject> projects,
    required Map<String, String> hosts,
    List<String> repos = const [],
  }) : this._(ScopeMode.copy, item.kind, item, null, projects, hosts, repos);

  ScopePick._(
    this.mode,
    this.kind,
    this.item,
    AccountProject? project,
    List<AccountProject> projects,
    Map<String, String> hosts,
    List<String> repos,
  ) : title = switch (mode) {
        ScopeMode.add => kind.addButton,
        ScopeMode.move => 'Change scope',
        ScopeMode.copy => 'Copy ${item!.name} to',
      },
      text = switch (mode) {
        ScopeMode.add => 'Pick where agents should find it.',
        ScopeMode.move => item!.name,
        ScopeMode.copy => 'It stays where it is. The copy is separate, so changing one later doesn’t change the other.',
      },
      button = mode == ScopeMode.copy ? 'Copy' : 'Save',
      rows = _rows(kind, item?.scope, project, projects, hosts, repos),
      initial = switch (mode) {
        ScopeMode.add =>
          projects.isNotEmpty
              ? 'project'
              : hosts.isNotEmpty
              ? 'host'
              : null,
        ScopeMode.move => item!.scope.scope,
        ScopeMode.copy => null,
      };

  static const noText = 'Write something first.';
  static const noScope = 'Pick a scope.';
  static const inScope = 'It’s already in this scope.';
  static const badName =
      "Use a name of 1 to 64 letters, digits, '.', '_' or '-', starting with a letter or digit.";
  static const reservedName = 'atem.names';
  static const nameReserved =
      'Atem keeps its list of names under that name. Pick another.';
  static const badValue = 'Enter a value with no NUL character.';
  static const valueShown =
      'This value has several lines, so it is shown while you edit it.';
  static const longValue =
      'Use a shorter value: it can have about 65,000 bytes at most.';
  static const vaultReserved =
      'Atem keeps its list of repos under that name. Pick another.';

  /// Atem's bound for a sealed value, the wrapping around it included.
  static const maxSealed = 65536;

  /// Why a credential's value can't be saved, or null when it can.
  static String? valueRefusal(String value) =>
      value.isEmpty || value.contains('\u0000')
      ? badValue
      : sealedBytes(value) > maxSealed
      ? longValue
      : null;

  /// The bytes of a named value as it is sealed.
  static int sealedBytes(String value) =>
      utf8.encode(jsonEncode({'v': 1, 'kind': 'value', 'value': value})).length;
  static const badService =
      "Use a service name of 1 to 32 letters, digits, spaces, '.', '_' or '-', starting and ending with a letter or digit.";

  static final _name = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$');
  static final _service = RegExp(
    r'^[A-Za-z0-9]([A-Za-z0-9 ._-]{0,30}[A-Za-z0-9])?$',
  );

  final ScopeMode mode;
  final ScopedKind kind;

  /// Null for a new item.
  final ScopedItem? item;
  final String title, text;

  /// "Save" or "Copy". A credential's also names the device's check.
  final String button;
  final List<ScopeRow> rows;

  /// The row picked when the sheet opens: the item's own, or for a new item
  /// the project, else the host. Never Global, and none for a copy.
  final String? initial;

  bool get checked => kind == ScopedKind.credential;

  static List<ScopeRow> _rows(
    ScopedKind kind,
    ConnectionPlace? own,
    AccountProject? project,
    List<AccountProject> projects,
    Map<String, String> hosts,
    List<String> repos,
  ) {
    ScopeRow offer(
      String scope,
      String title,
      List<ConnectionPlace> places,
      String empty, [
      ConnectionPlace? first,
    ]) => (
      scope: scope,
      title: title,
      choices: [
        for (final place in places)
          (
            place: place,
            name: ScopedList.name(place, projects, hosts),
            who: ScopedList.who(place, kind, projects, hosts),
          ),
      ],
      empty: empty,
      initial: places.contains(own)
          ? own
          : places.contains(first)
          ? first
          : places.firstOrNull,
    );
    final offered = {
      ...repos,
      for (final each in projects) ...each.repos,
      if (own?.scope == 'repo') own!.id!,
    }.toList()..sort();
    return [
      offer('repo', 'Git repo', [
        for (final repo in offered) ConnectionPlace.repo(repo),
      ], 'No repos yet'),
      offer(
        'project',
        'Project',
        [for (final each in projects) ConnectionPlace.project(each.id)],
        'No projects yet',
        project == null ? null : ConnectionPlace.project(project.id),
      ),
      offer('host', 'Host', [
        for (final id in hosts.keys) ConnectionPlace.host(id),
      ], ConnectionRules.noHosts),
      offer('global', 'Global', const [ConnectionPlace.global], ''),
    ];
  }

  /// "Saved in truck-genie.", "Copied to Everywhere."
  String saved(ConnectionPlace place) {
    final name = [
      for (final row in rows)
        for (final choice in row.choices)
          if (choice.place == place) choice.name,
    ].firstOrNull;
    return '${mode == ScopeMode.copy ? 'Copied to' : 'Saved in'} $name.';
  }

  /// Save or Copy, with what the sheet's fields hold for a new item and the
  /// scope picked. [among] are the account's items of the same kind, and
  /// [connections] what brings other keys.
  ScopedEdit edit({
    String name = '',
    String value = '',
    String description = '',
    String service = '',
    required ConnectionPlace? to,
    required List<ScopedItem> among,
    List<AccountConnection> connections = const [],
  }) {
    // Only a credential's name is one to a scope.
    bool taken(String name, {String? except}) => among.any(
      (other) =>
          other.kind == ScopedKind.credential &&
          other.id != except &&
          other.scope == to &&
          ScopedList.sameName(other.name, name),
    );
    final item = this.item;
    if (item == null) {
      final named = name.trim();
      if (named.isEmpty) return const ScopedEdit.refused(noText);
      if (to == null) return const ScopedEdit.refused(noScope);
      // In any scope, as a vault can move to Global.
      if (kind == ScopedKind.vault &&
          named.toLowerCase() == ScopedList.repoDirectory) {
        return const ScopedEdit.refused(vaultReserved);
      }
      if (kind != ScopedKind.credential) {
        return ScopedEdit.save(
          ScopedChange.add(ScopedItem(kind: kind, name: named, scope: to)),
        );
      }
      if (!_name.hasMatch(named)) return const ScopedEdit.refused(badName);
      if (named.toLowerCase() == reservedName) {
        return const ScopedEdit.refused(nameReserved);
      }
      if (valueRefusal(value) case final refusal?) {
        return ScopedEdit.refused(refusal);
      }
      final group = service.trim();
      if (group.isNotEmpty && !_service.hasMatch(group)) {
        return const ScopedEdit.refused(badService);
      }
      if (taken(named)) return const ScopedEdit.refused(inScope);
      // Another key of the service, named or brought by a connection.
      final first =
          !among.any(
            (other) =>
                other.service != null && sameService(other.service!, group),
          ) &&
          !connections.any(
            (connection) =>
                sameService(connection.service, group) &&
                connection.shown.isNotEmpty,
          );
      return ScopedEdit.save(
        ScopedChange.add(
          ScopedItem(
            kind: kind,
            name: named,
            description: ConnectionDescription.clean(description),
            scope: to,
            service: group.isEmpty ? null : group,
            // The first key saved for a service is its default.
            isDefault: group.isNotEmpty && first,
          ),
          value: value,
        ),
        'Save $named',
      );
    }
    if (to == null) return const ScopedEdit.refused(noScope);
    if (mode == ScopeMode.move) {
      if (to == item.scope) return const ScopedEdit.unchanged();
      if (taken(item.name, except: item.id)) {
        return const ScopedEdit.refused(inScope);
      }
      return ScopedEdit.save(
        ScopedChange.move(item, to),
        checked ? 'Save ${item.name}' : null,
      );
    }
    if (to == item.scope || taken(item.name)) {
      return const ScopedEdit.refused(inScope);
    }
    return ScopedEdit.save(
      ScopedChange.copy(item, to),
      checked ? 'Copy ${item.name}' : null,
    );
  }
}

/// Change value: a credential's new value, saved where the credential is.
abstract final class ValueChange {
  static const title = 'Change value';
  static const hint = 'New value';
  static const saved = 'Value changed.';

  static String text(ScopedItem item) =>
      '${item.name}. The new value takes the place of the old one.';

  /// The change, with the sentence the device's check shows; or why not.
  static ScopedEdit edit(ScopedItem item, String value) {
    final refusal = ScopePick.valueRefusal(value);
    return refusal != null
        ? ScopedEdit.refused(refusal)
        : ScopedEdit.save(
            ScopedChange.changeValue(item, value),
            'Change the value of ${item.name}',
          );
  }
}
