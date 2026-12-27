import 'package:flutter/foundation.dart';

import 'account_project.dart';
import 'models.dart' show HostStatus;

/// A task asks for a result, a message doesn't. The names are the wire's.
enum MessageKind {
  message('Message'),
  task('Task');

  const MessageKind(this.label);
  final String label;
}

/// The one lifecycle messages and tasks share, in order (Atem's messages
/// and tasks contract, section 5). On the wire a status is its name.
enum MessageStatus {
  sent,
  relayed,
  delivered,
  consumed,
  working,
  paused,
  completed,
  cancelled;

  /// "Delivered"
  String get label => name[0].toUpperCase() + name.substring(1);
}

/// A reason is a contract text, matched exactly (section 6). These are the
/// ones a row acts on.
abstract final class MessageReason {
  static const failed = 'failed';

  /// A task Paused with one of these has its turn over, and a person decides.
  /// Paused with any other, its turn waits for an answer in the agent's chat
  /// and goes on by itself.
  static const turnOver = {
    'interrupted',
    failed,
    'needs a decision',
    'answer not read',
  };

  /// `<host> is offline`, the host named by its ID.
  static const offline = ' is offline';
}

/// `work_cancel`, `work_resume` and `work_done` (sections 9 and 10).
/// `work_cancel` takes a message's ID too.
enum WorkRequest { cancel, resume, done }

/// What the owner can do to an item. Try again and Resume are the same
/// request.
enum MessageAction {
  tryAgain('Try again', WorkRequest.resume),
  resume('Resume', WorkRequest.resume),
  markDone('Mark done', WorkRequest.done),
  cancel('Cancel', WorkRequest.cancel);

  const MessageAction(this.title, this.request);
  final String title;
  final WorkRequest request;
}

/// One item on one target, as a host lists it in `activity_list` (section
/// 12). An entry holds no text, context or answer, and an item sent to
/// several hosts is one entry for each.
@immutable
class ActivityEntry {
  const ActivityEntry({
    required this.id,
    required this.kind,
    required this.from,
    this.host,
    this.project,
    required this.status,
    this.reason,
    this.n = 0,
    required this.createdAt,
  });

  final String id;
  final MessageKind kind;

  /// The sender as a principal: `host:<host_id>`, `member:<device_id>`,
  /// `service:<id>` or `browser:<grant_id>`.
  final String from;

  /// The target host's ID. Null when the item is for the people in Astation.
  final String? host;

  /// Null for an item with no project.
  final String? project;
  final MessageStatus status;
  final String? reason;

  /// The target host's counter for the item; 0 before its first receipt.
  final int n;
  final DateTime createdAt;

  /// The row an entry belongs to: its item on its target.
  String get row => '$id ${host ?? 'astation'}';

  /// The ID as a row shows it. A host's `atem message` commands take 8 or
  /// more of an ID's first characters.
  String get shortId => id.length > 8 ? id.substring(0, 8) : id;

  /// The sending host's ID. Null when a device, a service or a browser sent
  /// the item.
  String? get fromHost =>
      from.startsWith('host:') ? from.substring('host:'.length) : null;

  /// A message ends at Consumed. Completed and Cancelled end either kind.
  bool get isFinal =>
      status == MessageStatus.completed ||
      status == MessageStatus.cancelled ||
      kind == MessageKind.message && status == MessageStatus.consumed;

  /// The item is held where it is: by a person, or until its reason passes.
  bool get waiting => status == MessageStatus.paused || reason != null;

  /// A task Paused with its turn over goes on only when a person decides.
  bool get needsDecision =>
      status == MessageStatus.paused && MessageReason.turnOver.contains(reason);

  /// "Truck → Genie". [hosts] is every paired host's name by its ID; a host
  /// without one shows its ID. An item from one of the account's own devices is
  /// from the owner, in Astation.
  String route(Map<String, String> hosts) {
    final sender = fromHost, target = host;
    final person = from.startsWith('member:') ? 'Astation' : from;
    return '${sender == null ? person : hosts[sender] ?? sender} → '
        '${target == null ? 'Astation' : hosts[target] ?? target}';
  }

  /// "Delivered · agent not ready"
  String line(Map<String, String> hosts) {
    final why = shownReason(hosts);
    return why == null ? status.label : '${status.label} · $why';
  }

  /// The reason as a row shows it: `<host> is offline` names the host.
  String? shownReason(Map<String, String> hosts) {
    final why = reason;
    if (why == null ||
        status != MessageStatus.relayed ||
        !why.endsWith(MessageReason.offline)) {
      return why;
    }
    final id = why.substring(0, why.length - MessageReason.offline.length);
    return '${hosts[id] ?? id}${MessageReason.offline}';
  }

  /// The steps the bar draws: a message's four, or a task's six with Paused
  /// in Working's place while it is paused. None for a cancelled item, whose
  /// entry doesn't say where it stopped.
  List<MessageStatus> get steps => status == MessageStatus.cancelled
      ? const []
      : [
          MessageStatus.sent,
          MessageStatus.relayed,
          MessageStatus.delivered,
          MessageStatus.consumed,
          if (kind == MessageKind.task) ...[
            status == MessageStatus.paused
                ? MessageStatus.paused
                : MessageStatus.working,
            MessageStatus.completed,
          ],
        ];

  /// Where the item is in [steps]; -1 for a cancelled one.
  int get current => steps.indexOf(status);

  /// Cancel until Consumed for a message and until Completed for a task. A
  /// task Paused with its turn over waits for a decision: Try again when it
  /// failed, otherwise Resume or Mark done.
  List<MessageAction> get actions {
    if (isFinal) return const [];
    if (!needsDecision) return const [MessageAction.cancel];
    return reason == MessageReason.failed
        ? const [MessageAction.tryAgain, MessageAction.cancel]
        : const [
            MessageAction.resume,
            MessageAction.markDone,
            MessageAction.cancel,
          ];
  }

  /// Whether this entry replaces [listed], the same row as an earlier read
  /// or another host gave it. A reader keeps the highest `n`. At the same
  /// `n` the later status is a host's own record: Sent then Relayed before
  /// the target's first receipt, or a cancel.
  bool replaces(ActivityEntry listed) =>
      row == listed.row &&
      kind == listed.kind &&
      (n != listed.n ? n > listed.n : status.index > listed.status.index);

  /// The host a decision is sent to: of the item's two hosts one this phone
  /// is connected to, else one that isn't offline, and the target when it is
  /// both. The sending host passes it on.
  String? sendTo(HostStatus? Function(String host) status) {
    final hosts = [?host, ?fromHost];
    return hosts
            .where((host) => status(host) == HostStatus.connected)
            .firstOrNull ??
        hosts.where((host) => status(host) != HostStatus.offline).firstOrNull;
  }

  /// An entry as the gateway hands it over. `createdAt` is in milliseconds.
  factory ActivityEntry.fromJson(Map<String, Object?> json) {
    final id = json['id'], kind = json['kind'], from = json['from'];
    final host = json['host'], project = json['project'];
    final status = json['status'], reason = json['reason'], n = json['n'];
    final createdAt = json['createdAt'];
    if (id is! String ||
        id.isEmpty ||
        kind is! String ||
        !MessageKind.values.any((value) => value.name == kind) ||
        from is! String ||
        from.isEmpty ||
        host is! String? ||
        project is! String? ||
        status is! String ||
        !MessageStatus.values.any((value) => value.name == status) ||
        reason is! String? ||
        n is! int ||
        n < 0 ||
        createdAt is! int) {
      throw const FormatException('Invalid activity.');
    }
    return ActivityEntry(
      id: id,
      kind: MessageKind.values.byName(kind),
      from: from,
      host: host,
      project: project,
      status: MessageStatus.values.byName(status),
      reason: reason,
      n: n,
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt, isUtc: true),
    );
  }

  @override
  String toString() =>
      'ActivityEntry($row, ${kind.name}, ${status.name}, $reason, $n)';
}

/// What a host answers to `activity_list {project_id, after}`: at most 64
/// entries in ascending `seq`, the next page's `after`, and whether there is
/// one.
typedef ActivityAnswer = ({List<ActivityEntry> entries, int next, bool more});

/// A project's messages and tasks, newest first, with one row for an item on
/// each of its targets.
class ActivityList {
  static const none = 'No messages or tasks yet.';
  static const messagingOff =
      'Enable messaging to let these hosts talk to each other.';
  static const unread = 'Couldn’t read this project’s messages and tasks.';

  /// The project's [hosts] whose items this phone can't read now.
  static String notShown(List<String> hosts) =>
      'Not shown: ${ProjectRules.names(hosts)}. This phone isn’t connected to ${hosts.length == 1 ? 'it' : 'them'}.';
  static const notSent = 'The request wasn’t sent. Try again.';

  /// `stale_target`: `after` is beyond the host's last `seq`, so the read
  /// starts again from 0.
  static const staleTarget = 'stale_target';

  /// The owner declined the device's check that connects to another host.
  static const declined = 'owner_declined';

  final _entries = <ActivityEntry>[];

  /// The host whose read gave each row its entry.
  final _readers = <String, String>{};

  List<ActivityEntry> get entries => List.unmodifiable(_entries);

  /// An entry as [reader] lists it: a new row, or a listed row's newer state.
  /// At the same `n` and status, a host's later listing replaces its own
  /// earlier one: its reason may have changed.
  void take(ActivityEntry entry, [String? reader]) {
    final index = _entries.indexWhere((listed) => listed.row == entry.row);
    if (index >= 0) {
      final listed = _entries[index];
      final again =
          reader != null &&
          reader == _readers[entry.row] &&
          entry.kind == listed.kind &&
          entry.n == listed.n &&
          entry.status == listed.status;
      if (!again && !entry.replaces(listed)) return;
      _entries[index] = entry;
    } else {
      _entries
        ..add(entry)
        ..sort((one, other) {
          final newest = other.createdAt.compareTo(one.createdAt);
          return newest != 0 ? newest : one.row.compareTo(other.row);
        });
    }
    if (reader != null) _readers[entry.row] = reader;
  }
}
