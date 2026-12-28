import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

/// A project on the account: one signed `project_set` entry in the device
/// list. Its repos come from the project's sealed repo document, so Station
/// sees only their digest.
@immutable
class AccountProject {
  const AccountProject({
    required this.id,
    required this.name,
    required this.address,
    required this.hosts,
    required this.messaging,
    this.repos = const [],
    this.reposHidden = false,
  });

  static const reservedAddress = 'astation';

  /// A UUID that never changes. A `project_set` with a live ID replaces that
  /// project, a rename included.
  final String id;

  /// 1 to 64 characters, under the core's display-name rule.
  final String name;

  /// What senders type in `--to`, made from the name.
  final String address;

  /// Up to 64 paired hosts.
  final List<String> hosts;
  final bool messaging;

  /// Up to 256 repo keys (`github.com/org/repo`), sorted.
  final List<String> repos;

  /// This phone lacks the account key the repos are sealed with, so [repos]
  /// is empty. Never so on a manager.
  final bool reposHidden;

  /// "2 hosts · Messaging on"
  String get summary =>
      '${counted(hosts.length, 'host')} · Messaging ${messaging ? 'on' : 'off'}';

  static String counted(int count, String noun) =>
      '$count $noun${count == 1 ? '' : 's'}';

  /// The address a name gives: its ASCII letters and digits, with one hyphen
  /// for each run of anything else, at most 32 characters. Null when nothing
  /// is left, or it is the reserved one.
  static String? addressFrom(String name) {
    var address = name
        .split(RegExp('[^A-Za-z0-9]+'))
        .where((part) => part.isNotEmpty)
        .join('-');
    if (address.length > 32) address = address.substring(0, 32);
    if (address.endsWith('-')) {
      address = address.substring(0, address.length - 1);
    }
    return address.isEmpty || address.toLowerCase() == reservedAddress
        ? null
        : address;
  }

  /// The repos' names as Git spells them, by key, as the projects were last
  /// read. They are shown, and a save sends them.
  static Map<String, String> repoLabels = const {};

  /// A repo's name as Git spells it. Its key for a repo that [repoLabels]
  /// doesn't have.
  static String label(String repo) => repoLabels[repo] ?? repo;

  /// "Agora-Build/Astation" for a GitHub remote; any other remote in full.
  static String shortName(String repo) => repo.startsWith('github.com/')
      ? label(repo).substring('github.com/'.length)
      : label(repo);

  /// A random UUID (version 4), in lowercase.
  static String newId() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = bytes[6] & 0x0f | 0x40;
    bytes[8] = bytes[8] & 0x3f | 0x80;
    final hex = [
      for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0'),
    ].join();
    return [
      hex.substring(0, 8),
      hex.substring(8, 12),
      hex.substring(12, 16),
      hex.substring(16, 20),
      hex.substring(20),
    ].join('-');
  }

  AccountProject copyWith({
    String? name,
    String? address,
    List<String>? hosts,
    bool? messaging,
    List<String>? repos,
  }) => AccountProject(
    id: id,
    name: name ?? this.name,
    address: address ?? this.address,
    hosts: hosts ?? this.hosts,
    messaging: messaging ?? this.messaging,
    repos: repos ?? this.repos,
  );

  factory AccountProject.fromJson(Map<String, Object?> json) {
    List<String> strings(String key) {
      final value = json[key];
      if (value is! List || value.any((item) => item is! String)) {
        throw const FormatException('Invalid project.');
      }
      return List.unmodifiable(value.cast<String>());
    }

    final id = json['id'], name = json['name'], address = json['address'];
    final messaging = json['messaging'];
    final hidden = json.containsKey('repos') && json['repos'] == null;
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        name.isEmpty ||
        address is! String ||
        address.isEmpty ||
        messaging is! bool) {
      throw const FormatException('Invalid project.');
    }
    return AccountProject(
      id: id,
      name: name,
      address: address,
      hosts: strings('hosts'),
      messaging: messaging,
      repos: hidden ? const [] : strings('repos'),
      reposHidden: hidden,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'address': address,
    'hosts': hosts,
    'messaging': messaging,
    'repos': repos,
  };

  @override
  bool operator ==(Object other) =>
      other is AccountProject &&
      other.id == id &&
      other.name == name &&
      other.address == address &&
      listEquals(other.hosts, hosts) &&
      other.messaging == messaging &&
      listEquals(other.repos, repos);

  @override
  int get hashCode => Object.hash(
    id,
    name,
    address,
    Object.hashAll(hosts),
    messaging,
    Object.hashAll(repos),
  );

  @override
  String toString() => 'AccountProject(${toJson()})';
}

/// What the Projects page reads: the device list's projects, the hosts whose
/// messaging key is on the list, and the repos the hosts report. `revision`
/// names this read; a save passes it back, and is refused when the projects
/// changed since.
typedef AccountProjects = ({
  List<AccountProject> projects,
  Set<String> keys,
  List<String> repos,
  String revision,
});

/// What a sheet's fields give: a project to save, with the sentence the
/// device's check shows, or why not.
@immutable
class ProjectEdit {
  const ProjectEdit.save(AccountProject this.project, this.text);
  const ProjectEdit.refused(this.text) : project = null;

  /// Null when refused.
  final AccountProject? project;

  /// The check's reason, or the refusal.
  final String text;
}

/// The Projects page's wording and rules, the same as on the Mac.
abstract final class ProjectRules {
  static const lead =
      'Group hosts and repos, and let those hosts message each other.';
  static const noProjects = 'No projects yet.';
  static const reposHidden =
      'The account key changed, and only managers have the new one. Ask to be a manager to see the repos.';
  static const noName = 'Give it a name.';
  static const nameTaken = 'A project with that name already exists.';
  static const noAddress =
      'Senders type the name in --to, so it needs letters or digits from A to Z and 0 to 9, and it can’t be “astation”.';
  static const needsTwoHosts =
      'Pick at least two hosts to turn on messaging, or untick it.';
  static const cannotJoin = 'Connect it once to add it to a project';
  static const hostsText =
      'A host you add gets this project’s credentials, memory and vaults.';
  static const reposText = 'Pick from your hosts’ repos, or type another.';
  static const renameText =
      'Senders use this name in --to. Nothing else changes.';
  static const deleteText =
      'Its hosts stay paired and its repos aren’t touched. Its credentials are deleted.';
  static const moveToGlobal = 'Move its memory and vaults to Global';
  static const deleteToo = 'Delete its memory and vaults too';

  /// The device list's bounds.
  static const maxProjects = 64, maxHosts = 64, maxRepos = 256;
  static const tooManyProjects =
      'An account can have up to 64 projects. Delete one first.';
  static const tooManyHosts = 'A project can have up to 64 hosts.';
  static const tooManyRepos = 'A project can have up to 256 repos.';
  static const nameTooLong = 'Use a name of up to 64 characters.';
  static const badName = 'Use a name on one line, with no control characters.';
  static const noRepoKey = 'Type a Git remote like github.com/owner/repo.';

  /// What the Hosts sheet says of the [hosts] that leave: [credentials] are
  /// the project's, which they could read, or null when they didn't load.
  static String leaving(List<String> hosts, List<String>? credentials) {
    if (credentials == null) {
      return hosts.length == 1
          ? '${hosts.single} leaves the project. It stays paired.'
          : '${names(hosts)} leave the project. They stay paired.';
    }
    final one = credentials.length == 1;
    return '${names(hosts)} could read ${names(credentials)}. You can change ${one ? 'it' : 'them'} at ${one ? 'its' : 'their'} provider.';
  }

  /// "Truck", "Truck and Genie", "Truck, Genie and Mac mini"
  static String names(List<String> names) => names.length <= 2
      ? names.join(' and ')
      : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';

  /// The Messaging row's sentence; [names] are the project's hosts.
  static String messaging(AccountProject project, List<String> names) =>
      project.messaging
      ? '${ProjectRules.names(names)} can send each other messages and tasks'
      : project.hosts.length < 2
      ? 'Add at least two hosts first'
      : 'These hosts can’t message each other';

  static String enableText(List<String> names) =>
      '${ProjectRules.names(names)} can send each other messages and tasks. They’re encrypted to the receiving host; Station only relays them.';

  /// Add project's Create.
  static ProjectEdit create({
    required String name,
    required List<String> hosts,
    required List<String> repos,
    required bool messaging,
    required List<AccountProject> existing,
    String? id,
  }) {
    final named = _named(name, existing);
    if (named.refusal case final refusal?) return ProjectEdit.refused(refusal);
    if (existing.length >= maxProjects) {
      return const ProjectEdit.refused(tooManyProjects);
    }
    if (hosts.length > maxHosts) return const ProjectEdit.refused(tooManyHosts);
    if (repos.length > maxRepos) return const ProjectEdit.refused(tooManyRepos);
    if (messaging && hosts.length < 2) {
      return const ProjectEdit.refused(needsTwoHosts);
    }
    return ProjectEdit.save(
      AccountProject(
        id: id ?? AccountProject.newId(),
        name: named.name,
        address: named.address,
        hosts: hosts,
        messaging: messaging,
        repos: [...repos]..sort(),
      ),
      'Create ${named.name}',
    );
  }

  /// Rename project: the address follows the name.
  static ProjectEdit rename(
    AccountProject project,
    String name,
    List<AccountProject> existing,
  ) {
    final named = _named(name, [
      for (final other in existing)
        if (other.id != project.id) other,
    ]);
    if (named.refusal case final refusal?) return ProjectEdit.refused(refusal);
    return ProjectEdit.save(
      project.copyWith(name: named.name, address: named.address),
      'Rename ${project.name}',
    );
  }

  /// Hosts in the project: messaging needs two, so fewer turns it off.
  static ProjectEdit hosts(AccountProject project, List<String> hosts) =>
      hosts.length > maxHosts
      ? const ProjectEdit.refused(tooManyHosts)
      : ProjectEdit.save(
          project.copyWith(
            hosts: hosts,
            messaging: project.messaging && hosts.length >= 2,
          ),
          'Change the hosts in ${project.name}',
        );

  /// Repos in the project: the ticked ones and [added], the repo key the
  /// shared core made of another the owner typed. A key is listed once.
  static ProjectEdit repos(
    AccountProject project,
    List<String> ticked, [
    String? added,
  ]) {
    final repos = {...ticked, ?added}.toList()..sort();
    return repos.length > maxRepos
        ? const ProjectEdit.refused(tooManyRepos)
        : ProjectEdit.save(
            project.copyWith(repos: repos),
            'Change the repos in ${project.name}',
          );
  }

  /// [names] are the project's hosts.
  static ProjectEdit enable(AccountProject project, List<String> names) =>
      ProjectEdit.save(
        project.copyWith(messaging: true),
        'Let ${ProjectRules.names(names)} message each other',
      );

  static ProjectEdit turnOff(AccountProject project) => ProjectEdit.save(
    project.copyWith(messaging: false),
    'Turn off messaging in ${project.name}',
  );

  static String deleteReason(AccountProject project) =>
      'Delete ${project.name}';

  static ({String name, String address, String? refusal}) _named(
    String input,
    List<AccountProject> existing,
  ) {
    final name = input.trim();
    ({String name, String address, String? refusal}) refused(String text) =>
        (name: name, address: '', refusal: text);
    if (name.isEmpty) return refused(noName);
    // The list takes 1 to 256 bytes with no control character; a display
    // name is 1 to 64 characters.
    if (name.contains(RegExp(r'[\u0000-\u001F\u007F-\u009F]'))) {
      return refused(badName);
    }
    if (name.characters.length > 64 || utf8.encode(name).length > 256) {
      return refused(nameTooLong);
    }
    final address = AccountProject.addressFrom(name);
    if (address == null) return refused(noAddress);
    // The device list compares addresses ignoring ASCII case.
    if (existing.any(
      (other) =>
          other.name.toLowerCase() == name.toLowerCase() ||
          other.address.toLowerCase() == address.toLowerCase(),
    )) {
      return refused(nameTaken);
    }
    return (name: name, address: address, refusal: null);
  }
}
