import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

import 'account_project.dart';

const _invalid = FormatException('Invalid connection.');

/// A place where agents can use something a connection brings: one of Atem's
/// four scopes.
@immutable
class ConnectionPlace {
  const ConnectionPlace._(this.scope, this.id);
  const ConnectionPlace.repo(String repo) : this._('repo', repo);
  const ConnectionPlace.project(String id) : this._('project', id);
  const ConnectionPlace.host(String id) : this._('host', id);

  /// Every host.
  static const global = ConnectionPlace._('global', null);

  /// The scope's kind, as Atem writes it.
  final String scope;

  /// A repo key, a project's ID or a host's ID. Null for every host.
  final String? id;

  factory ConnectionPlace.fromJson(Map<String, Object?> json) {
    final scope = json['scope'], id = json['id'];
    if (scope == 'global' && id == null) return global;
    if (scope is! String ||
        !const {'repo', 'project', 'host'}.contains(scope) ||
        id is! String ||
        id.isEmpty) {
      throw _invalid;
    }
    return ConnectionPlace._(scope, id);
  }

  Map<String, Object?> toJson() => {'scope': scope, 'id': ?id};

  @override
  bool operator ==(Object other) =>
      other is ConnectionPlace && other.scope == scope && other.id == id;

  @override
  int get hashCode => Object.hash(scope, id);

  @override
  String toString() => 'ConnectionPlace(${toJson()})';
}

/// A default set on a host with `atem cred default`: for a project's agents
/// there, or with none for the host itself.
typedef HostDefault = ({String host, String? project});

/// One thing a connection brings: for Agora Console, an Agora project.
@immutable
class ConnectionItem {
  const ConnectionItem({
    required this.id,
    required this.name,
    this.ref,
    this.description = '',
    this.places = const [],
    this.isDefault = false,
    this.defaultIn = const [],
    this.hostDefaults = const [],
  });

  final String id;
  final String name;

  /// Atem's reference to it, `Service:name`, with the name as the core's
  /// display-name check gives it. Null when the service or the name can't be
  /// part of one.
  final String? ref;
  final String description;
  final List<ConnectionPlace> places;

  /// Its service's default for the account.
  final bool isDefault;

  /// Projects where it is the default instead.
  final List<String> defaultIn;

  /// Where a host set it as its own default. Only shown: it is changed on the
  /// host, so a save doesn't carry it.
  final List<HostDefault> hostDefaults;

  ConnectionItem copyWith({
    String? description,
    List<ConnectionPlace>? places,
    bool? isDefault,
    List<String>? defaultIn,
    List<HostDefault>? hostDefaults,
  }) => ConnectionItem(
    id: id,
    name: name,
    ref: ref,
    description: description ?? this.description,
    places: places ?? this.places,
    isDefault: isDefault ?? this.isDefault,
    defaultIn: defaultIn ?? this.defaultIn,
    hostDefaults: hostDefaults ?? this.hostDefaults,
  );

  factory ConnectionItem.fromJson(Map<String, Object?> json) {
    final id = json['id'], name = json['name'], ref = json['ref'];
    final description = json['description'], places = json['places'];
    final isDefault = json['isDefault'], defaultIn = json['defaultIn'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        ref is! String? ||
        description is! String ||
        places is! List ||
        places.any((place) => place is! Map) ||
        isDefault is! bool ||
        defaultIn is! List ||
        defaultIn.any((project) => project is! String)) {
      throw _invalid;
    }
    return ConnectionItem(
      id: id,
      name: name,
      ref: ref,
      description: description,
      places: [
        for (final place in places.cast<Map>())
          ConnectionPlace.fromJson(Map<String, Object?>.from(place)),
      ],
      isDefault: isDefault,
      defaultIn: List.unmodifiable(defaultIn.cast<String>()),
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'ref': ref,
    'description': description,
    'places': [for (final place in places) place.toJson()],
    'isDefault': isDefault,
    'defaultIn': defaultIn,
  };

  @override
  bool operator ==(Object other) =>
      other is ConnectionItem &&
      other.id == id &&
      other.name == name &&
      other.ref == ref &&
      other.description == description &&
      listEquals(other.places, places) &&
      other.isDefault == isDefault &&
      listEquals(other.defaultIn, defaultIn) &&
      listEquals(other.hostDefaults, hostDefaults);

  @override
  int get hashCode => Object.hash(
    id,
    name,
    ref,
    description,
    Object.hashAll(places),
    isDefault,
    Object.hashAll(defaultIn),
    Object.hashAll(hostDefaults),
  );

  @override
  String toString() => 'ConnectionItem(${toJson()})';
}

/// A service you sign in to on Agora.Build, whose API hands over the key,
/// with what it brings: for Agora Console, the Agora projects. A host learns
/// of an item only once Atem can see it, and seeing one never gives its key.
@immutable
class AccountConnection {
  const AccountConnection({
    required this.id,
    required this.source,
    required this.service,
    this.does = '',
    this.only = const {},
    required this.items,
    this.needsSignIn = false,
  });

  final String id;

  /// Where you sign in: "Agora Console".
  final String source;

  /// What agents ask for: "Agora".
  final String service;

  /// What agents do with it: "Get RTC and RTM tokens".
  final String does;

  /// The items ticked for Atem to see. One the connection gains later isn't
  /// among them, so it stays hidden. A new connection starts with none.
  final Set<String> only;
  final List<ConnectionItem> items;

  /// The sign-in ended: [items] are what is saved, and nothing of it changes
  /// until you sign in again.
  final bool needsSignIn;

  /// The items Atem can refer to. References that differ only in ASCII case
  /// are one to Atem, so the first keeps it.
  Set<String> get nameable {
    final taken = <String>{};
    return {
      for (final item in items)
        if (item.ref case final ref? when taken.add(_asciiLowercase(ref)))
          item.id,
    };
  }

  /// What Atem can see: what is ticked, of the items it can refer to.
  Set<String> get _visible => nameable.intersection(only);

  bool sees(ConnectionItem item) => _visible.contains(item.id);

  List<ConnectionItem> get shown {
    final ids = _visible;
    return [
      for (final item in items)
        if (ids.contains(item.id)) item,
    ];
  }

  List<ConnectionItem> get hidden {
    final ids = _visible;
    return [
      for (final item in items)
        if (!ids.contains(item.id)) item,
    ];
  }

  /// "Agora: Astation dev"
  String fullName(ConnectionItem item) => '$service: ${item.name}';

  /// "Hidden from Atem: Billing, Sandbox", when something is.
  String? get hiddenLine {
    final names = [for (final item in hidden) item.name];
    return names.isEmpty ? null : 'Hidden from Atem: ${names.join(', ')}';
  }

  AccountConnection _with(Set<String> only, List<ConnectionItem> items) =>
      AccountConnection(
        id: id,
        source: source,
        service: service,
        does: does,
        only: only,
        items: items,
        needsSignIn: needsSignIn,
      );

  /// Choose what Atem sees: an item that becomes hidden loses its access and
  /// its defaults.
  AccountConnection see(Set<String> only) {
    final ids = _with(only, items)._visible;
    return _with(only, [
      for (final item in items)
        ids.contains(item.id)
            ? item
            : item.copyWith(
                places: const [],
                isDefault: false,
                defaultIn: const [],
              ),
    ]);
  }

  /// Make default: [item] of [connection] is its service's default
  /// everywhere, or in [project]. A service has one of each, whichever of
  /// its connections brings it.
  static List<AccountConnection> withDefault(
    List<AccountConnection> all,
    AccountConnection connection,
    String item, {
    String? project,
  }) => [
    for (final row in all)
      sameService(row.service, connection.service)
          ? row.makeDefault(
              row.id == connection.id ? item : null,
              project: project,
            )
          : row,
  ];

  /// The item with [id] is the only default here, everywhere or in
  /// [project]; with no [id], nothing is.
  AccountConnection makeDefault(String? id, {String? project}) => _with(only, [
    for (final item in items)
      project == null
          ? item.copyWith(isDefault: item.id == id)
          : item.copyWith(
              defaultIn: [
                for (final other in item.defaultIn)
                  if (other != project) other,
                if (item.id == id) project,
              ],
            ),
  ]);

  AccountConnection update(
    String id,
    ConnectionItem Function(ConnectionItem) change,
  ) => _with(only, [
    for (final item in items) item.id == id ? change(item) : item,
  ]);

  /// The connection with the defaults its hosts report, each
  /// `{host, ref, project?}`. Atem compares references ignoring ASCII case.
  AccountConnection withHostDefaults(List<Object?> rows) => _with(only, [
    for (final item in items)
      item.copyWith(
        hostDefaults: [
          for (final row in rows)
            if (row case {'host': final String host, 'ref': final String ref}
                when item.ref != null &&
                    _asciiLowercase(ref) == _asciiLowercase(item.ref!))
              (host: host, project: (row as Map)['project'] as String?),
        ],
      ),
  ]);

  factory AccountConnection.fromJson(Map<String, Object?> json) {
    final id = json['id'], source = json['source'], service = json['service'];
    final does = json['does'], only = json['only'];
    final items = json['items'];
    if (id is! String ||
        id.isEmpty ||
        source is! String ||
        service is! String ||
        does is! String ||
        only is! List ||
        only.any((item) => item is! String) ||
        items is! List ||
        items.any((item) => item is! Map)) {
      throw _invalid;
    }
    return AccountConnection(
      id: id,
      source: source,
      service: service,
      does: does,
      only: only.cast<String>().toSet(),
      items: [
        for (final item in items.cast<Map>())
          ConnectionItem.fromJson(Map<String, Object?>.from(item)),
      ],
      needsSignIn: json['needsSignIn'] == true,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'source': source,
    'service': service,
    'does': does,
    'only': [...only]..sort(),
    'items': [for (final item in items) item.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      other is AccountConnection &&
      other.id == id &&
      other.source == source &&
      other.service == service &&
      other.does == does &&
      setEquals(other.only, only) &&
      listEquals(other.items, items) &&
      other.needsSignIn == needsSignIn;

  @override
  int get hashCode => Object.hash(
    id,
    source,
    service,
    does,
    Object.hashAllUnordered(only),
    Object.hashAll(items),
    needsSignIn,
  );

  @override
  String toString() => 'AccountConnection(${toJson()})';
}

/// What a read of the connections gives. `revision` names the read; a save
/// passes it back, and is refused when the connections changed since.
typedef AccountConnections = ({
  List<AccountConnection> connections,
  String revision,
});

String _asciiLowercase(String text) =>
    text.replaceAllMapped(RegExp('[A-Z]'), (match) => match[0]!.toLowerCase());

/// Atem takes two service names that differ only in ASCII case as one.
bool sameService(String one, String other) =>
    _asciiLowercase(one) == _asciiLowercase(other);

/// What hosts read of the connections, in the shape of Atem's list of names:
/// an entry for each item Atem can see, and the defaults. An item Atem can't
/// see has no entry.
@immutable
class ConnectionNames {
  factory ConnectionNames(List<AccountConnection> connections) {
    final entries = <Map<String, Object?>>[];
    final defaults = <Map<String, Object?>>[];
    for (final connection in connections) {
      for (final item in connection.shown) {
        final ref = item.ref!;
        entries.add({
          'ref': ref,
          'description': ConnectionDescription.listed(item.description),
          // Where agents can use it: one row of its key for each.
          'scopes': [for (final place in item.places) place.toJson()],
        });
        if (item.isDefault) {
          defaults.add({'service': connection.service, 'ref': ref});
        }
        for (final project in item.defaultIn) {
          defaults.add({
            'service': connection.service,
            'ref': ref,
            'project_id': project,
          });
        }
      }
    }
    return ConnectionNames._(entries, defaults);
  }
  const ConnectionNames._(this.entries, this.defaults);

  /// `ref`, `description` and `scopes` for each.
  final List<Map<String, Object?>> entries;

  /// `service` and `ref`, with `project_id` unless it is for everywhere.
  final List<Map<String, Object?>> defaults;

  Map<String, Object?> toJson() => {'entries': entries, 'defaults': defaults};
}

/// The Connections page's wording. `hosts` is every paired host's name by
/// its ID, in the order the phone lists them.
abstract final class ConnectionRules {
  static const lead =
      'Services you sign in to on Agora.Build. Each one brings its own keys and keeps them up to date. Atem sees only what you tick, and never a key.';
  static const footer =
      'Not a service you can sign in to? Add its key in Credentials.';
  static const empty = 'No connections yet.';
  static const needsSignIn = 'Needs sign-in';

  /// Under a connection whose sign-in ended.
  static String signedOut(String source) =>
      'Your $source sign-in ended. Agents can still use what’s saved, but it isn’t updated and can’t change until you sign in again.';
  static const noDescription = 'None. Agents see only the name.';
  static const noAccess = 'No access yet. Agents see it and can ask.';
  static const noAccessYet = 'No access yet';
  static const noHosts = 'No hosts yet';
  static const everyHost = 'Every host';

  static const _scopes = ['repo', 'project', 'host', 'global'];

  static AccountProject? _project(String id, List<AccountProject> projects) =>
      projects.where((project) => project.id == id).firstOrNull;

  /// The item's places by scope: Git repos, projects, hosts, then every
  /// host. One whose project or host this phone doesn't list isn't shown.
  static List<ConnectionPlace> places(
    ConnectionItem item,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) => [
    for (final scope in _scopes)
      for (final place in item.places)
        if (place.scope == scope &&
            switch (scope) {
              'project' => _project(place.id!, projects) != null,
              'host' => hosts.containsKey(place.id),
              _ => true,
            })
          place,
  ];

  /// "agora-build/astation", "truck-genie", "Genie", "Every host"
  static String placeName(
    ConnectionPlace place,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) => switch (place.scope) {
    'repo' => AccountProject.shortName(place.id!),
    'project' => _project(place.id!, projects)?.name ?? place.id!,
    'host' => hosts[place.id] ?? place.id!,
    _ => everyHost,
  };

  /// "Project: truck-genie", "Every host"
  static String placeTitle(
    ConnectionPlace place,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) {
    final name = placeName(place, projects, hosts);
    return switch (place.scope) {
      'repo' => 'Git repo: $name',
      'project' => 'Project: $name',
      'host' => 'Host: $name',
      _ => name,
    };
  }

  /// The hosts a project's agents run on: "Truck and Genie".
  static String projectHosts(
    AccountProject project,
    Map<String, String> hosts,
  ) => project.hosts.isEmpty
      ? noHosts
      : ProjectRules.names([for (final id in project.hosts) hosts[id] ?? id]);

  /// Who can use it in [place]: "Truck and Genie", "Only Genie".
  static String who(
    ConnectionPlace place,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) {
    switch (place.scope) {
      case 'repo':
        // The hosts of every project that has the repo.
        final ids = {
          for (final project in projects)
            if (project.repos.contains(place.id)) ...project.hosts,
        };
        return ids.isEmpty
            ? '$noHosts: add the repo to a project'
            : ProjectRules.names([for (final id in ids) hosts[id] ?? id]);
      case 'project':
        final project = _project(place.id!, projects);
        return project == null ? noHosts : projectHosts(project, hosts);
      case 'host':
        return 'Only ${hosts[place.id] ?? place.id}';
      default:
        return 'All agents on your account';
    }
  }

  /// What [host] can use of the [connections]: "Agora: Astation dev".
  static List<String> ofHost(
    String host,
    List<AccountConnection> connections,
    List<AccountProject> projects,
  ) {
    final own = projects.where((project) => project.hosts.contains(host));
    bool reaches(ConnectionPlace place) => switch (place.scope) {
      'repo' => own.any((project) => project.repos.contains(place.id)),
      'project' => own.any((project) => project.id == place.id),
      'host' => place.id == host,
      _ => true,
    };
    return [
      for (final connection in connections)
        for (final item in connection.shown)
          if (item.places.any(reaches)) connection.fullName(item),
    ];
  }

  /// A row's pills: "Default", or "Default in truck-genie" for each project.
  /// One that a host set for itself says so: "Default in truck-genie, on
  /// Genie" or "Default on Genie".
  static List<String> pills(
    ConnectionItem item,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) => [
    if (item.isDefault)
      'Default'
    else
      for (final id in item.defaultIn)
        if (_project(id, projects) case final project?)
          'Default in ${project.name}',
    ...[
      for (final (:host, :project) in item.hostDefaults)
        if (hosts[host] case final name?)
          if (project == null)
            'Default on $name'
          else if (_project(project, projects) case final project?)
            'Default in ${project.name}, on $name',
    ]..sort(),
  ];

  /// A row's second line: "Test calls for Astation · truck-genie, Genie".
  static String summary(
    ConnectionItem item,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) {
    final names = [
      for (final place in places(item, projects, hosts))
        placeName(place, projects, hosts),
    ];
    return [
      if (item.description.isNotEmpty) item.description,
      names.isEmpty ? noAccessYet : names.join(', '),
    ].join(' · ');
  }

  /// The Default row's sentence on an item's page.
  static String defaultLine(
    ConnectionItem item,
    List<AccountProject> projects,
  ) {
    if (item.isDefault) return 'Agents get this one when they don’t name one';
    final names = [
      for (final id in item.defaultIn) ?_project(id, projects)?.name,
    ];
    return names.isEmpty
        ? 'Agents have to ask for it by name'
        : 'Only in ${names.join(', ')}';
  }

  static String keyLine(AccountConnection connection) =>
      'Comes from ${connection.source}. Agents never see it.';
}

/// Choose what Atem can see: every connection with what it brings, ticked or
/// not, saved with one check.
class ConnectionPick {
  ConnectionPick(List<AccountConnection> connections)
    : _ticked = {
        for (final connection in connections)
          connection.id: {for (final item in connection.shown) item.id},
      };

  static const title = 'Choose what Atem can see';
  static const text =
      'Every host sees the name and description of what you tick, never the value. Anything else stays in Astation, and hosts don’t know it exists.';
  static const reason = 'Change what Atem can see';
  static const saved = 'Saved. Hosts see only what you ticked.';

  final Map<String, Set<String>> _ticked;

  /// The connections whose ticks were changed. Any other is saved as it is.
  final _touched = <String>{};

  /// A tick counts only on an item Atem can refer to.
  Set<String> _kept(AccountConnection connection) =>
      connection.nameable.intersection(_ticked[connection.id] ?? const {});

  bool ticked(AccountConnection connection, ConnectionItem item) =>
      _kept(connection).contains(item.id);

  /// The connection's own tick: all of it, none of it, or null for some.
  bool? all(AccountConnection connection) {
    final count = _kept(connection).length;
    return count == 0
        ? false
        : count == connection.nameable.length
        ? true
        : null;
  }

  void tick(AccountConnection connection, ConnectionItem item, bool on) {
    final ids = _ticked.putIfAbsent(connection.id, () => {});
    on ? ids.add(item.id) : ids.remove(item.id);
    _touched.add(connection.id);
  }

  /// Ticking a whole connection ticks everything in it now.
  void tickAll(AccountConnection connection, bool on) {
    _ticked[connection.id] = on ? {...connection.nameable} : {};
    _touched.add(connection.id);
  }

  /// How many of the connection's items are ticked.
  String say(AccountConnection connection) {
    final ticked = _kept(connection).length, has = connection.items.length;
    return ticked == 0
        ? 'Hidden from Atem'
        : ticked == has
        ? 'All $has. New ones stay hidden'
        : '$ticked of $has. New ones stay hidden';
  }

  /// "Used in truck-genie, Genie", else its description.
  static String detail(
    ConnectionItem item,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) {
    final places = ConnectionRules.places(item, projects, hosts);
    if (places.isEmpty) {
      return item.description.isEmpty ? 'No description' : item.description;
    }
    final names = [
      for (final place in places)
        place == ConnectionPlace.global
            ? 'every host'
            : ConnectionRules.placeName(place, projects, hosts),
    ];
    return 'Used in ${names.join(', ')}';
  }

  /// What unticking takes away: "Agents lose Agora: Playground. Agora will
  /// have no default."
  String note(
    List<AccountConnection> connections,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) {
    final lines = <String>[];
    for (final connection in connections) {
      final kept = _kept(connection);
      final lost = [
        for (final item in connection.shown)
          if (!kept.contains(item.id)) item,
      ];
      for (final item in lost) {
        if (ConnectionRules.places(item, projects, hosts).isNotEmpty) {
          lines.add('Agents lose ${connection.fullName(item)}.');
        }
      }
      if (kept.isNotEmpty && lost.any((item) => item.isDefault)) {
        lines.add('${connection.service} will have no default.');
      }
    }
    return lines.join(' ');
  }

  /// What to save for [connection]. One whose ticks weren't changed, or with
  /// nothing to tick yet, keeps what it had.
  AccountConnection apply(AccountConnection connection) =>
      connection.nameable.isEmpty || !_touched.contains(connection.id)
      ? connection
      : connection.see(_kept(connection));
}

/// Change access: one list to tick, with every host, the projects, the hosts
/// and the Git repos.
class ConnectionAccess {
  ConnectionAccess(
    ConnectionItem item,
    AccountConnection connection,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) : _places = item.places,
      title = 'Access for ${connection.fullName(item)}',
      reason = 'Change where agents can use ${connection.fullName(item)}',
      groups = [
        (
          title: '',
          rows: const [
            (
              place: ConnectionPlace.global,
              title: ConnectionRules.everyHost,
              detail: 'All agents on your account',
            ),
          ],
        ),
        (
          title: 'Projects',
          rows: [
            for (final project in projects)
              (
                place: ConnectionPlace.project(project.id),
                title: project.name,
                detail: ConnectionRules.projectHosts(project, hosts),
              ),
          ],
        ),
        (
          title: 'Hosts',
          rows: [
            for (final MapEntry(key: id, value: name) in hosts.entries)
              (
                place: ConnectionPlace.host(id),
                title: name,
                detail: 'All agents on this host',
              ),
          ],
        ),
        (
          title: 'Git repos',
          rows: [
            for (final repo in _repos(item, projects))
              (
                place: ConnectionPlace.repo(repo),
                title: AccountProject.shortName(repo),
                detail: 'Agents working in this repo',
              ),
          ],
        ),
      ].where((group) => group.rows.isNotEmpty).toList();

  static const text = 'Tick every place where agents can use it.';
  static const saved = 'Access saved.';

  /// Atem's bound for the scopes of one entry in the list of names.
  static const most = 64;
  static const tooMany = 'Tick up to 64 places, or Every host.';

  final List<ConnectionPlace> _places;
  final String title;

  /// What the device's check shows.
  final String reason;

  /// A group with nothing to tick isn't listed.
  final List<({String title, List<AccessRow> rows})> groups;

  /// The repos an item can be given to: every project's, and any it already
  /// has.
  static List<String> _repos(
    ConnectionItem item,
    List<AccountProject> projects,
  ) => {
    for (final project in projects) ...project.repos,
    for (final place in item.places)
      if (place.scope == 'repo') place.id!,
  }.toList()..sort();

  Iterable<ConnectionPlace> get _offered => [
    for (final group in groups)
      for (final row in group.rows) row.place,
  ];

  /// The places ticked that the list still offers.
  Set<ConnectionPlace> ticked(ConnectionItem item) =>
      item.places.toSet().intersection(_offered.toSet());

  /// Why [ticked] can't be saved, or null when it can.
  String? refusal(Set<ConnectionPlace> ticked) =>
      places(ticked).length > most ? tooMany : null;

  /// What to save, in the list's order, with the places the list doesn't
  /// offer as they are. Every host covers the rest, so it is saved alone.
  List<ConnectionPlace> places(Set<ConnectionPlace> ticked) =>
      ticked.contains(ConnectionPlace.global)
      ? const [ConnectionPlace.global]
      : [
          for (final place in _offered)
            if (ticked.contains(place)) place,
          for (final place in _places)
            if (!_offered.contains(place)) place,
        ];
}

typedef AccessRow = ({ConnectionPlace place, String title, String detail});

/// Make default: everywhere, or only in one project.
class ConnectionDefault {
  ConnectionDefault(
    ConnectionItem item,
    AccountConnection connection,
    List<AccountProject> projects,
    Map<String, String> hosts,
  ) : title = 'Make ${item.name} the default ${connection.service}?',
      text =
          'Agents that ask for ${connection.service} without a name get the default. They still need access to it.',
      rows = [
        (
          project: null,
          title: 'Everywhere',
          detail: 'Unless a project has its own',
          reason: 'Make ${item.name} the default ${connection.service}',
        ),
        for (final project in projects)
          (
            project: project.id,
            title: 'Only in ${project.name}',
            detail: ConnectionRules.projectHosts(project, hosts),
            reason:
                'Make ${item.name} the default ${connection.service} in ${project.name}',
          ),
      ];

  static const saved = 'Default saved.';

  final String title, text;

  final List<DefaultRow> rows;
}

/// `project` is null for everywhere; `reason` is what the device's check
/// shows.
typedef DefaultRow = ({
  String? project,
  String title,
  String detail,
  String reason,
});

/// An item's description, which every host reads.
abstract final class ConnectionDescription {
  static const title = 'Description';
  static const text =
      'Agents read this to pick the right one. Don’t put a password or key here.';
  static const placeholder = 'What agents should use it for';
  static const saved = 'Description saved.';
  static const limit = 120;

  /// Atem's bound for a description in the list of names, in UTF-8.
  static const bytes = 256;

  static String reason(ConnectionItem item, AccountConnection connection) =>
      'Change the description of ${connection.fullName(item)}';

  /// What the sheet saves: one line of at most 120 characters and 256 bytes,
  /// with no control or format character.
  static String clean(String input) => _cut(input, limit);

  /// A description as the list of names takes it: Atem's rule alone, so one
  /// saved elsewhere keeps what the rule allows.
  static String listed(String input) => _cut(input, null);

  static String _cut(String input, int? most) {
    final line = input
        .split(RegExp('[\n\r\t\u000B\u000C\u0085\u2028\u2029]+'))
        .where((part) => part.isNotEmpty)
        .join(' ')
        .replaceAll(RegExp(r'[\p{Cc}\p{Cf}]', unicode: true), '')
        .trim();
    var text = most == null ? line.characters : line.characters.take(most);
    while (utf8.encode(text.string).length > bytes) {
      text = text.skipLast(1);
    }
    return text.string;
  }
}
