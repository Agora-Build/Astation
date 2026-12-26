import 'package:flutter/foundation.dart';

import 'account_project.dart';
import 'models.dart';

const _invalid = FormatException('Invalid host lock.');

Map<String, Object?> _map(Object? value) {
  if (value is! Map) throw _invalid;
  return Map<String, Object?>.from(value);
}

DateTime _time(Object? value) {
  if (value is! int) throw _invalid;
  return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
}

/// A session a host is unlocked for, or one that asks to be.
@immutable
class HostLockSession {
  const HostLockSession({required this.id, required this.name, this.project});

  final String id;

  /// Its agent and workspace: "Claude Code in Astation".
  final String name;

  /// Its project's name, when it has one.
  final String? project;

  factory HostLockSession.fromJson(Map<String, Object?> json) {
    final id = json['id'], name = json['name'], project = json['project'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        name.isEmpty ||
        project is! String?) {
      throw _invalid;
    }
    return HostLockSession(id: id, name: name, project: project);
  }

  @override
  bool operator ==(Object other) =>
      other is HostLockSession &&
      other.id == id &&
      other.name == name &&
      other.project == project;

  @override
  int get hashCode => Object.hash(id, name, project);

  @override
  String toString() => 'HostLockSession($id, $name, $project)';
}

/// Whether a host's keys are open. The names are Atem's.
enum HostLockMode {
  locked,
  unlocked,

  /// Locked, except for the sessions the host is unlocked for.
  session,
}

/// What put a host in its state, as Atem writes it.
enum HostLockCause {
  start('start'),
  command('command'),
  manager('manager'),
  removed('removed'),
  grant('grant'),
  sessionEnd('session_end');

  const HostLockCause(this.wire);
  final String wire;
}

/// A host's lock, as its `cred` report states it.
@immutable
class HostLockState {
  const HostLockState({
    required this.state,
    required this.since,
    required this.cause,
    this.by,
    this.sessions = const [],
  });

  final HostLockMode state;

  /// When the state began, on the host's clock.
  final DateTime since;
  final HostLockCause cause;

  /// The manager device whose lock or unlock caused it, by its ID.
  final String? by;

  /// The sessions the host is unlocked for.
  final List<HostLockSession> sessions;

  /// `since` is in milliseconds.
  factory HostLockState.fromJson(Map<String, Object?> json) {
    final state = json['state'], cause = json['cause'], by = json['by'];
    final sessions = json['sessions'] ?? const <Object?>[];
    final mode = HostLockMode.values.where((value) => value.name == state);
    final why = HostLockCause.values.where((value) => value.wire == cause);
    if (mode.isEmpty || why.isEmpty || by is! String? || sessions is! List) {
      throw _invalid;
    }
    return HostLockState(
      state: mode.first,
      since: _time(json['since']),
      cause: why.first,
      by: by,
      sessions: [
        for (final row in sessions) HostLockSession.fromJson(_map(row)),
      ],
    );
  }
}

/// The condition of an automatic unlock that failed.
enum HostLockChange {
  /// The host's link comes from another network than at its last unlock.
  network('A different network', 'It restarted on a different network'),

  /// Another link claims to be this host.
  copy(
    'Another machine says it is this host',
    'Another machine says it is this host',
  ),

  /// Its machine proof is missing or doesn't verify.
  machine('A different machine', 'It restarted on a different machine'),

  /// The key copy is older than 7 days, so a stale-key confirmation is due.
  oldKey(
    'Its key copy is more than 7 days old',
    'Its key copy is more than 7 days old',
  ),

  /// A condition that couldn't be checked.
  unchecked(
    'Astation couldn’t check',
    'It restarted and what changed couldn’t be checked',
  );

  const HostLockChange(this.text, this._lead);

  /// The sheet's "What changed".
  final String text;
  final String _lead;

  /// What the card says of it.
  String get sentence => '$_lead, so Astation didn’t unlock it by itself.';
}

/// An unlock a host has open that waits for the owner.
@immutable
class HostUnlockRequest {
  /// The host, by itself after it started. [change] is why Astation didn't
  /// answer by itself.
  const HostUnlockRequest.auto(this.id, HostLockChange this.change)
    : session = null,
      why = null;

  /// `atem cred unlock` in a terminal, or Unlock host on another device.
  const HostUnlockRequest.person(this.id, {this.why})
    : change = null,
      session = null;

  /// A session that needs a credential.
  const HostUnlockRequest.session(
    this.id,
    HostLockSession this.session, {
    this.why,
  }) : change = null;

  final String id;
  final HostLockChange? change;
  final HostLockSession? session;

  /// The asker's reason, when it gave one.
  final String? why;

  /// The sheet's "Asked by".
  String get askedBy {
    if (change != null) return 'Atem on this host, after a restart';
    final session = this.session;
    if (session == null) return 'Someone in a terminal on this host';
    final project = session.project;
    return project == null ? session.name : '${session.name}, project $project';
  }

  /// What the card says of it.
  String get asks =>
      change?.sentence ?? '${session?.name ?? askedBy} asks to unlock it.';

  /// `by` says who asks: `auto` with its `change`, `person`, or `session`
  /// with its `session`.
  factory HostUnlockRequest.fromJson(Map<String, Object?> json) {
    final id = json['id'], by = json['by'], why = json['why'];
    if (id is! String || id.isEmpty || why is! String?) throw _invalid;
    switch (by) {
      case 'auto':
        final change = HostLockChange.values.where(
          (value) => value.name == json['change'],
        );
        if (change.isEmpty) throw _invalid;
        return HostUnlockRequest.auto(id, change.first);
      case 'person':
        return HostUnlockRequest.person(id, why: why);
      case 'session':
        return HostUnlockRequest.session(
          id,
          HostLockSession.fromJson(_map(json['session'])),
          why: why,
        );
      default:
        throw _invalid;
    }
  }
}

/// What the phone reads of a host's lock.
@immutable
class HostLock {
  const HostLock({
    this.state,
    this.automatic = true,
    this.request,
    this.copied = false,
  });

  /// Null until the host has reported one to this phone.
  final HostLockState? state;

  /// Unlock automatically. On until a lock statement switches it off.
  final bool automatic;

  /// The unlock that waits for the owner.
  final HostUnlockRequest? request;

  /// Another machine says it is this host, so Astation locked it by itself.
  final bool copied;

  /// Null while nothing says. A host that asks to be unlocked is locked,
  /// whatever it last reported.
  bool? get isLocked {
    if (request != null) return true;
    final state = this.state;
    return state == null ? null : state.state != HostLockMode.unlocked;
  }

  /// The same lock once its request has an answer.
  HostLock get answered =>
      HostLock(state: state, automatic: automatic, copied: copied);

  /// What doesn't apply is absent: `state` until the host reports one,
  /// `automatic` while the host has no lock statement, and `request` while
  /// none waits.
  factory HostLock.fromJson(Map<String, Object?> json) {
    final state = json['state'], request = json['request'];
    final automatic = json['automatic'] ?? true;
    if (automatic is! bool) throw _invalid;
    return HostLock(
      state: state == null ? null : HostLockState.fromJson(_map(state)),
      automatic: automatic,
      request: request == null
          ? null
          : HostUnlockRequest.fromJson(_map(request)),
      copied: json['copied'] == true,
    );
  }
}

/// What the phone says of a host's lock. `host` is the host's name, and
/// `when` says a time as a sentence has it: "at 9:12 PM" today, else
/// "on Dec 21".
abstract final class HostLockPage {
  static const section = 'Locked hosts';
  static const unlockButton = 'Unlock host';
  static const endButton = 'End now';
  static const lockButton = 'Lock host';
  static const removeButton = 'Remove host';
  static const automatic = 'Unlock automatically';
  static const lockText =
      'Its keys are cleared from memory. Agents there can’t use credentials, '
      'and memory doesn’t sync, until you unlock it here, on a Mac, or with '
      'atem cred unlock. Astation won’t unlock it by itself.';
  static const removeText =
      'It leaves every project, its own credentials, memory and vaults are '
      'deleted, and your account key changes. If it’s online, it locks at '
      'once. To use it again, pair it again.';

  /// Remove host, of a host that could use the Agora projects [named], or null
  /// when they couldn't be read.
  static String certificates(List<String>? named) =>
      '${named == null ? 'Astation couldn’t check which Agora projects it could use' : 'It could use ${ProjectRules.names(named)}'}. '
      'If someone you don’t trust may have used this host while it was '
      'unlocked, also change the certificate in Agora Console.';
  static const denied = 'Denied. It stays locked.';
  static const unsent = 'The lock wasn’t changed. Try again.';
  static const stale = 'Open the page again.';

  /// "Locked" or "Unlocked". Null for an offline host, and while nothing
  /// says whether it is locked.
  static String? word(HostLock? lock, HostStatus? status) {
    final locked = lock?.isLocked;
    if (status == HostStatus.offline || locked == null) return null;
    return locked ? 'Locked' : 'Unlocked';
  }

  /// A paired host's line: "Connected · Locked".
  static String status(HostLock? lock, HostStatus? status) =>
      [?status?.label, ?word(lock, status)].join(' · ');

  /// What the host's sheet says of a locked host. Null while it isn't.
  static String? locked(HostLock? lock) {
    if (lock?.isLocked != true) return null;
    final state = lock?.state;
    if (state?.state != HostLockMode.session) {
      return 'Locked. Agents there can’t use credentials.';
    }
    final served = [for (final session in state!.sessions) session.name];
    return 'Locked, except for ${ProjectRules.names(served)}. That ends when the agent stops.';
  }

  /// What the sheet says under Unlock automatically.
  static String automaticText(bool on) => on
      ? 'After a restart, unless something changed'
      : 'It asks you after every restart';

  static String automaticButton(bool on) => on ? 'Turn off' : 'Turn on';

  static String cardTitle(String host) => '$host is locked';

  /// The sheet's "Locked": how and when. Null unless the whole host is
  /// locked.
  static String? since(HostLockState? state, String Function(DateTime) when) {
    if (state == null || state.state != HostLockMode.locked) return null;
    final at = when(state.since);
    return switch (state.cause) {
      HostLockCause.start => 'When it restarted $at',
      HostLockCause.manager => 'By you $at',
      HostLockCause.command => 'With atem cred lock $at',
      _ => at[0].toUpperCase() + at.substring(1),
    };
  }

  /// The host's sheet, of the latest change: when and why, and by whom.
  /// [device] is the manager's name, when a manager's lock or unlock caused
  /// it.
  static String changed(
    HostLockState state,
    String Function(DateTime) when, {
    String? device,
    bool copied = false,
  }) {
    final at = when(state.since), from = device == null ? '' : ' from $device';
    if (state.state == HostLockMode.session) return 'Last unlocked $at$from.';
    if (state.state == HostLockMode.unlocked) return 'Unlocked $at$from.';
    return switch (state.cause) {
      HostLockCause.start => 'Locked $at, when it restarted.',
      HostLockCause.manager when copied =>
        'Locked by Astation $at, because another machine says it is this host.',
      HostLockCause.manager => 'Locked by you $at$from.',
      HostLockCause.command => 'Locked $at with atem cred lock.',
      HostLockCause.sessionEnd =>
        'Locked $at, when the agent it was unlocked for stopped.',
      HostLockCause.removed || HostLockCause.grant => 'Locked $at.',
    };
  }

  /// The machine proof the host gives, from its [kind] in the device list.
  static String? machineProof(String? kind) => switch (kind) {
    'secure_enclave' => 'Machine proof: Secure Enclave',
    'tpm2' => 'Machine proof: TPM',
    'fingerprint' => 'Machine proof: Fingerprint (weaker)',
    _ => null,
  };

  static String lockTitle(String host) => 'Lock $host?';

  static String lockNote(HostStatus? status) =>
      'Agents signed in on the host itself keep running, and so do messages between hosts.'
      '${status == HostStatus.offline ? ' It’s offline now, so it locks when it’s back.' : ''}';

  /// What the device's check shows for an unlock.
  static String unlockReason(String host, [HostLockSession? session]) =>
      'Unlock $host${session == null ? '' : ' for ${session.name}'}';

  /// What the device's check shows for Unlock automatically.
  static String automaticReason(String host, bool on) =>
      '${on ? 'Unlock' : 'Stop unlocking'} $host by itself after a restart';

  static String didLock(String host, HostStatus? status) =>
      status == HostStatus.offline
      ? '$host locks when it’s back online.'
      : '$host is locked.';

  static String didUnlock(String host, [HostLockSession? session]) =>
      '$host is unlocked${session == null ? '' : ' for ${session.name}'}.';

  static String didEnd(String host) => '$host is locked for every agent.';

  static String didSetAutomatic(String host, bool on) => on
      ? '$host is unlocked by itself after a restart.'
      : '$host asks you after every restart.';
}

typedef UnlockLine = ({String label, String value});

/// For every agent until the host is locked, or for the asking session
/// alone.
typedef UnlockChoice = ({bool untilLocked, String title, String detail});

/// "Unlock Truck?": who asks, why, since when it is locked and what changed.
class HostUnlockReview {
  HostUnlockReview(
    HostUnlockRequest request, {
    required HostLockState? state,
    required String host,
    required String Function(DateTime) when,
  }) : title = 'Unlock $host?',
       session = request.session,
       // A request with no reason has no Why, and Locked needs the host's
       // report.
       lines = [
         (label: 'Asked by', value: request.askedBy),
         if (request.why case final why?) (label: 'Why', value: '“$why”'),
         if (HostLockPage.since(state, when) case final since?)
           (label: 'Locked', value: since),
         (label: 'What changed', value: request.change?.text ?? 'Nothing'),
       ],
       choices = switch (request.session) {
         null => const [],
         final session => [
           (
             untilLocked: false,
             title: 'This session',
             detail:
                 'Only ${session.name}, until it stops. $host stays locked for everything else.',
           ),
           (
             untilLocked: true,
             title: 'Until locked',
             detail: 'Every agent on $host, until you lock it.',
           ),
         ],
       },
       text =
           '${request.session == null ? 'Agents there can use their credentials again, until you lock it. ' : ''}'
           'If you didn’t expect this, deny it.';

  static const label = 'For how long?';

  final String title, text;
  final List<UnlockLine> lines;

  /// The session that asks. None for the host's own request, or a person's.
  final HostLockSession? session;

  /// Only when a session asks. This session is picked first.
  final List<UnlockChoice> choices;

  /// Remove host is offered unless a session asks.
  bool get offersRemove => session == null;

  /// Whom an approval unlocks for. Null: the whole host.
  HostLockSession? unlocksFor({required bool untilLocked}) =>
      untilLocked ? null : session;
}
