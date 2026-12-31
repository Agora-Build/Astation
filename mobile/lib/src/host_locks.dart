import 'dart:async';

import 'package:flutter/material.dart';

import 'account_connection.dart';
import 'account_widgets.dart';
import 'commands_page.dart';
import 'controller.dart';
import 'gateway.dart';
import 'host_lock.dart';
import 'models.dart';
import 'note.dart';
import 'theme.dart';
import 'workspace.dart' show HostStatusDot;

/// A time as a sentence has it: "at 9:12 PM" today, else "on Dec 21".
String lockTime(
  DateTime date,
  DateTime now,
  MaterialLocalizations dates, {
  bool use24Hour = false,
}) {
  final local = date.toLocal();
  return DateUtils.isSameDay(local, now)
      ? 'at ${dates.formatTimeOfDay(TimeOfDay.fromDateTime(local), alwaysUse24HourFormat: use24Hour)}'
      : 'on ${dates.formatShortMonthDay(local)}';
}

/// The paired hosts' locks, for the cards, rows and sheets that show them.
class HostLocks extends ChangeNotifier {
  HostLocks(this.controller, this.reviewed, {DateTime Function()? now})
    : now = now ?? DateTime.now;
  final WorkspaceController controller;

  /// The manager's state the locks are read on.
  final WorkspaceSnapshot reviewed;

  /// The time, for whether a lock began today.
  final DateTime Function() now;

  final _locks = <String, HostLock>{};

  /// The reads begun of each host, so an older one's answer never replaces a
  /// newer one's.
  final _reads = <String, int>{};
  bool _disposed = false;

  /// Still the manager and account the locks were read on.
  bool get _current => managesAccount(controller, reviewed);

  List<HostSummary> get _hosts =>
      controller.snapshot?.hosts ?? const <HostSummary>[];

  /// Null while nothing says. Only a manager sees a lock.
  HostLock? of(HostSummary host) => _current ? _locks[host.id] : null;

  /// The lock whose latest change the sheet says: an offline host's is the
  /// last one it reported.
  HostLock? changed(HostSummary host) =>
      controller.host(host.id)?.status == HostStatus.offline
      ? controller.reportedLocks[host.id]
      : of(host);

  /// Unlock automatically is on until it is turned off.
  bool automatic(HostSummary host) => of(host)?.automatic ?? true;

  /// The host as a sentence names it.
  String name(HostSummary host) => hostTitle(host, _hosts);

  /// A manager device as a sentence names it. Null without a name.
  String? deviceName(String? id) {
    final state = controller.snapshot;
    if (id == null || state == null) return null;
    if (id == state.deviceId) return 'this phone';
    for (final device in state.trustedDevices) {
      if (device.device == id && device.name.isNotEmpty) return device.name;
    }
    return null;
  }

  /// The paired hosts whose unlock waits for the owner.
  List<HostSummary> get asking => [
    for (final host in _hosts)
      if (of(host)?.request != null) host,
  ];

  /// Reads every paired host's lock.
  Future<void> read() async {
    if (!_current) return;
    await Future.wait([for (final host in _hosts) _read(host.id)]);
  }

  Future<void> _read(String host) async {
    final read = _begin(host);
    try {
      final lock = await controller.gateway.hostLock(
        reviewed.context,
        reviewed.account!.id,
        host,
      );
      if (read == _reads[host]) _set(host, lock);
    } catch (_) {
      // A lock that can't be read stays as it was.
    }
  }

  int _begin(String host) => _reads[host] = (_reads[host] ?? 0) + 1;

  void _set(String host, HostLock lock) {
    if (_disposed) return;
    _locks[host] = lock;
    if (lock.state != null) controller.reportedLocks[host] = lock;
    notifyListeners();
  }

  /// Lock host. An offline host locks when it is back.
  Future<void> lock(HostSummary host) => _change(
    host,
    (context, account) =>
        controller.gateway.lockHost(context, account, host.id),
  );

  /// For every agent until the host is locked, or for [session] alone: the
  /// one that asks.
  Future<void> unlock(HostSummary host, [HostLockSession? session]) =>
      _change(host, (context, account) async {
        await controller.gateway.unlockHost(
          context,
          account,
          host.id,
          session?.id,
          HostLockPage.unlockReason(name(host), session),
        );
        _answered(host.id);
      });

  /// The request ends, and the host stays locked.
  Future<void> deny(HostSummary host, HostUnlockRequest request) =>
      _change(host, (context, account) async {
        await controller.gateway.denyHostUnlock(
          context,
          account,
          host.id,
          request.id,
        );
        _answered(host.id, request.id);
      });

  /// The request is gone here too, in case the read that follows fails.
  void _answered(String host, [String? request]) {
    final lock = _locks[host], asked = lock?.request;
    if (asked == null || (request != null && asked.id != request)) return;
    _set(host, lock!.answered);
  }

  /// End now: the host stops serving the sessions it was unlocked for.
  Future<void> endSessions(HostSummary host) => _change(
    host,
    (context, account) =>
        controller.gateway.endHostSessions(context, account, host.id),
  );

  /// Turning Unlock automatically on is confirmed on the device. Turning it
  /// off is only when the lock was set by a device that no longer manages the
  /// account.
  Future<void> setAutomatic(HostSummary host, bool on) => _change(
    host,
    (context, account) => controller.gateway.setAutomaticUnlock(
      context,
      account,
      host.id,
      on,
      HostLockPage.automaticReason(name(host), on),
    ),
  );

  /// The host's lock is read again once the change went. One that didn't go
  /// throws.
  Future<void> _change(
    HostSummary host,
    Future<void> Function(String context, String account) work,
  ) async {
    if (!_current) {
      throw const GatewayFailure('context_changed', HostLockPage.stale);
    }
    // A read begun before the change says what was before it.
    _begin(host.id);
    try {
      await work(reviewed.context, reviewed.account!.id);
    } catch (_) {
      // Nothing changed: the read that was set aside is made again.
      unawaited(_read(host.id));
      rethrow;
    }
    await _read(host.id);
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The paired hosts' locks, while a page shows them on a manager.
class HostLocksScope extends StatelessWidget {
  const HostLocksScope({
    super.key,
    required this.controller,
    required this.builder,
  });
  final WorkspaceController controller;

  /// Null locks on a device that doesn't manage the account.
  final Widget Function(BuildContext context, HostLocks? locks) builder;

  @override
  Widget build(BuildContext context) => ManagerScope<HostLocks>(
    controller: controller,
    open: (state) => HostLocks(controller, state),
    read: (locks) => locks.read(),
    builder: builder,
  );
}

/// Null once [change] went, else why not.
Future<String?> _try(Future<void> Function() change) async {
  try {
    await change();
    return null;
  } catch (error) {
    return error is GatewayFailure ? error.message : HostLockPage.unsent;
  }
}

extension on SheetSaving {
  /// Makes [change], and shows [done] under the title once it went.
  Future<void> send(
    Future<void> Function() change,
    String done,
    GlobalKey? below,
  ) => run(() async {
    final failure = await _try(change);
    // Shown from the root overlay, so it stays as the sheet closes.
    if (failure == null && mounted) showNote(context, done, below: below);
    return failure;
  });
}

ButtonStyle _red(BuildContext context) => OutlinedButton.styleFrom(
  foregroundColor: Theme.of(context).colorScheme.error,
);

/// Chats' Locked hosts: a card for each paired host whose unlock waits for
/// the owner. Nothing while none does.
class LockedHostCards extends StatelessWidget {
  const LockedHostCards({
    super.key,
    required this.locks,
    required this.onRemove,
    this.noteBelow,
  });
  final HostLocks locks;

  /// Opens [showRemoveHost].
  final ValueChanged<HostSummary> onRemove;

  /// The page's title, which notes show under.
  final GlobalKey? noteBelow;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: locks,
    builder: (context, _) {
      final asking = locks.asking;
      if (asking.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionLabel(
            HostLockPage.section,
            trailing: Text(
              '${asking.length}',
              style: const TextStyle(color: AppColors.amber, fontSize: 12),
            ),
          ),
          for (final host in asking)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _card(context, host, locks.of(host)!.request!),
            ),
        ],
      );
    },
  );

  Widget _card(
    BuildContext context,
    HostSummary host,
    HostUnlockRequest request,
  ) => QuietCard(
    key: ValueKey('locked-host-${host.id}'),
    color: AppColors.sage,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          HostLockPage.cardTitle(locks.name(host)),
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Text(
          request.asks,
          style: const TextStyle(
            fontSize: 12,
            height: 1.6,
            color: AppColors.muted,
          ),
        ),
        const SizedBox(height: 12),
        FilledButton(
          key: ValueKey('locked-host-review-${host.id}'),
          onPressed: () => showModalBottomSheet<bool>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            builder: (_) => _UnlockSheet(
              locks: locks,
              host: host,
              request: request,
              onRemove: onRemove,
              noteBelow: noteBelow,
            ),
          ),
          child: const Text('Review'),
        ),
      ],
    ),
  );
}

/// "Unlock Truck?": who asks, then Approve, or Deny.
class _UnlockSheet extends StatefulWidget {
  const _UnlockSheet({
    required this.locks,
    required this.host,
    required this.request,
    required this.onRemove,
    required this.noteBelow,
  });
  final HostLocks locks;
  final HostSummary host;
  final HostUnlockRequest request;
  final ValueChanged<HostSummary> onRemove;
  final GlobalKey? noteBelow;

  @override
  State<_UnlockSheet> createState() => _UnlockSheetState();
}

class _UnlockSheetState extends State<_UnlockSheet> with SheetSaving {
  /// This session is picked first.
  bool untilLocked = false;

  @override
  void initState() {
    super.initState();
    widget.locks.addListener(_answered);
  }

  @override
  void dispose() {
    widget.locks.removeListener(_answered);
    super.dispose();
  }

  /// A request answered elsewhere leaves nothing to review.
  void _answered() {
    if (saving || !mounted || ModalRoute.of(context)?.isCurrent != true) return;
    if (widget.locks.of(widget.host)?.request?.id != widget.request.id) {
      Navigator.pop(context, false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final locks = widget.locks, host = widget.host, name = locks.name(host);
    final now = locks.now(), dates = MaterialLocalizations.of(context);
    final review = HostUnlockReview(
      widget.request,
      state: locks.of(host)?.state,
      host: name,
      when: (date) => lockTime(
        date,
        now,
        dates,
        use24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
      ),
    );
    final session = review.unlocksFor(untilLocked: untilLocked);
    return AccountSheet(
      title: review.title,
      problem: problem,
      button: 'Approve with $deviceCheck',
      onSave: saving
          ? null
          : () => send(
              () => locks.unlock(host, session),
              HostLockPage.didUnlock(name, session),
              widget.noteBelow,
            ),
      second: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OutlinedButton(
            key: const ValueKey('host-unlock-deny'),
            onPressed: saving
                ? null
                : () => send(
                    () => locks.deny(host, widget.request),
                    HostLockPage.denied,
                    widget.noteBelow,
                  ),
            child: const Text('Deny'),
          ),
          if (review.offersRemove) ...[
            const SizedBox(height: 10),
            OutlinedButton(
              key: const ValueKey('host-unlock-remove'),
              style: _red(context),
              // The sheet closes, and the caller opens Remove host.
              onPressed: saving
                  ? null
                  : () {
                      Navigator.pop(context, false);
                      widget.onRemove(host);
                    },
              child: const Text(HostLockPage.removeButton),
            ),
          ],
        ],
      ),
      children: [
        const SizedBox(height: 14),
        AccountCard(
          rows: [
            for (final line in review.lines)
              AccountRow(
                key: ValueKey('unlock-line-${line.label}'),
                title: line.label,
                sub: line.value,
                wrap: true,
              ),
          ],
        ),
        if (review.choices.isNotEmpty) ...[
          sheetLabel(HostUnlockReview.label),
          RadioGroup<bool>(
            groupValue: untilLocked,
            onChanged: (picked) => setState(() => untilLocked = picked == true),
            child: Column(
              children: [
                for (final choice in review.choices)
                  RadioListTile<bool>(
                    key: ValueKey(
                      choice.untilLocked
                          ? 'unlock-until-locked'
                          : 'unlock-this-session',
                    ),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    value: choice.untilLocked,
                    title: Text(
                      choice.title,
                      style: const TextStyle(fontSize: 14),
                    ),
                    subtitle: Text(choice.detail, style: smallText),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),
        Text(review.text, style: mutedText),
      ],
    );
  }
}

/// A row of Account › Paired hosts: the host, its status with Locked or
/// Unlocked after it, and its options.
class PairedHostRow extends StatelessWidget {
  const PairedHostRow({
    super.key,
    required this.locks,
    required this.host,
    required this.onRemove,
    this.onTap,
    this.enabled = true,
    this.noteBelow,
  });
  final HostLocks locks;
  final HostSummary host;

  /// Whether its options open.
  final bool enabled;

  /// Opens [showRemoveHost].
  final ValueChanged<HostSummary> onRemove;
  final VoidCallback? onTap;

  /// The page's title, which notes show under.
  final GlobalKey? noteBelow;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: locks,
    builder: (context, _) => ListTile(
      // Under the title of Paired hosts, in its size.
      contentPadding: const EdgeInsetsDirectional.only(start: 40),
      title: Text(locks.name(host), style: const TextStyle(fontSize: 13)),
      subtitle: Row(
        key: ValueKey('paired-host-status-${host.id}'),
        children: [
          HostStatusDot(status: host.status),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              HostLockPage.status(locks.of(host), host.status),
              style: const TextStyle(fontSize: 11),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      onTap: onTap,
      trailing: IconButton(
        key: ValueKey('host-options-${host.id}'),
        tooltip: 'Options for ${locks.name(host)}',
        onPressed: enabled ? () => _options(context) : null,
        icon: const Icon(Icons.more_vert),
      ),
    ),
  );

  /// The host's sheet, then what was picked on it.
  Future<void> _options(BuildContext context) async {
    final picked = await showModalBottomSheet<_HostAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _HostSheet(locks: locks, host: host),
    );
    if (picked == null || !context.mounted) return;
    final name = locks.name(host);
    switch (picked) {
      case _HostAction.unlock:
        await _change(
          context,
          () => locks.unlock(host),
          HostLockPage.didUnlock(name),
        );
      case _HostAction.endNow:
        await _change(
          context,
          () => locks.endSessions(host),
          HostLockPage.didEnd(name),
        );
      case _HostAction.lock:
        await showModalBottomSheet<bool>(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          builder: (_) =>
              _LockSheet(locks: locks, host: host, noteBelow: noteBelow),
        );
      case _HostAction.automatic:
        final on = !locks.automatic(host);
        await _change(
          context,
          () => locks.setAutomatic(host, on),
          HostLockPage.didSetAutomatic(name, on),
        );
      case _HostAction.remove:
        onRemove(host);
    }
  }

  /// A change with no sheet of its own: [done], or why it didn't go, shows
  /// under the title.
  Future<void> _change(
    BuildContext context,
    Future<void> Function() change,
    String done,
  ) async {
    final failure = await _try(change);
    if (!context.mounted) return;
    showNote(
      context,
      failure ?? done,
      problem: failure != null,
      below: noteBelow,
    );
  }
}

enum _HostAction { unlock, endNow, lock, automatic, remove }

/// A paired host's sheet: how it is locked, Unlock host or Lock host, Unlock
/// automatically, and Remove host.
class _HostSheet extends StatelessWidget {
  const _HostSheet({required this.locks, required this.host});
  final HostLocks locks;
  final HostSummary host;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: locks,
    builder: (context, _) {
      final lock = locks.of(host), locked = HostLockPage.locked(lock);
      final automatic = locks.automatic(host), last = locks.changed(host);
      final now = locks.now(), dates = MaterialLocalizations.of(context);
      final lines = {
        if (host.pairedOn case final device?)
          'host-paired': 'Paired on $device',
        'host-machine': ?HostLockPage.machineProof(host.machineProof),
        'host-locked': ?locked,
        if (last?.state case final state?)
          'host-changed': HostLockPage.changed(
            state,
            (date) => lockTime(
              date,
              now,
              dates,
              use24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
            ),
            device: locks.deviceName(state.by),
            copied: last!.copied,
          ),
      };
      VoidCallback pick(_HostAction action) =>
          () => Navigator.pop(context, action);
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 6, 22, 26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(locks.name(host), style: sheetTitleText),
            for (final MapEntry(:key, value: line) in lines.entries) ...[
              const SizedBox(height: 8),
              Text(line, key: ValueKey(key), style: mutedText),
            ],
            const SizedBox(height: 14),
            if (locked == null)
              OutlinedButton(
                key: const ValueKey('host-lock'),
                onPressed: pick(_HostAction.lock),
                child: const Text(HostLockPage.lockButton),
              )
            else ...[
              FilledButton(
                key: const ValueKey('host-unlock'),
                onPressed: pick(_HostAction.unlock),
                child: const Text(HostLockPage.unlockButton),
              ),
              if (lock?.state?.state == HostLockMode.session) ...[
                const SizedBox(height: 10),
                OutlinedButton(
                  key: const ValueKey('host-end-now'),
                  onPressed: pick(_HostAction.endNow),
                  child: const Text(HostLockPage.endButton),
                ),
              ],
            ],
            AccountRow(
              key: const ValueKey('host-automatic'),
              title: HostLockPage.automatic,
              sub: HostLockPage.automaticText(automatic),
              wrap: true,
              trailing: TextButton(
                key: const ValueKey('host-automatic-change'),
                onPressed: pick(_HostAction.automatic),
                child: Text(HostLockPage.automaticButton(automatic)),
              ),
            ),
            RunCommandsRow(controller: locks.controller, host: host.id),
            OutlinedButton(
              key: const ValueKey('host-remove'),
              style: _red(context),
              onPressed: pick(_HostAction.remove),
              child: const Text(HostLockPage.removeButton),
            ),
            TextButton(
              key: const ValueKey('sheet-cancel'),
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
          ],
        ),
      );
    },
  );
}

/// Asks before [host] is removed, then notes under [below] how it went.
/// [reviewed] is the state the page shows the host on.
Future<void> showRemoveHost(
  BuildContext context,
  WorkspaceController controller,
  WorkspaceSnapshot reviewed,
  HostSummary host, {
  GlobalKey? below,
}) async {
  // The page can be gone by the time a request's sheet closes.
  if (!context.mounted) return;
  final name = hostTitle(host, reviewed.hosts);
  String? failure;
  final done = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => ConfirmSheet(
      title: 'Remove $name?',
      text: HostLockPage.removeText,
      button: 'Remove with $deviceCheck',
      destructive: true,
      children: [_Certificates(controller, reviewed, host.id)],
      onSave: () async {
        if (controller.busy) return WorkspaceController.notNow;
        failure = controller.canReviewPairedHost(reviewed, host)
            ? await controller.removeHost(reviewed, host)
            : changedElsewhere;
        // It stays on the sheet while the host is there to try again on.
        return failure == changedElsewhere || controller.host(host.id) == null
            ? null
            : failure;
      },
    ),
  );
  if (done != true || !context.mounted) return;
  showNote(
    context,
    failure ?? '$name removed.',
    problem: failure != null,
    below: below,
  );
}

/// Under Remove host's text: the Agora projects the host could use, and when
/// to change their certificate. Nothing until they are read, and nothing when
/// there are none.
class _Certificates extends StatefulWidget {
  const _Certificates(this.controller, this.reviewed, this.host);
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;
  final String host;

  @override
  State<_Certificates> createState() => _CertificatesState();
}

class _CertificatesState extends State<_Certificates> {
  List<String>? named = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  Future<void> _read() async {
    final gateway = widget.controller.gateway;
    final context = widget.reviewed.context;
    final account = widget.reviewed.account!.id;
    try {
      final read = await gateway.accountConnections(context, account);
      final groups = (await gateway.accountGroups(context, account)).groups;
      if (!mounted) return;
      setState(
        () => named = ConnectionRules.ofHost(
          widget.host,
          read.connections,
          groups,
        ),
      );
    } catch (_) {
      if (mounted) setState(() => named = null);
    }
  }

  @override
  Widget build(BuildContext context) => named?.isEmpty ?? false
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            HostLockPage.certificates(named),
            key: const ValueKey('host-certificates'),
            style: mutedText,
          ),
        );
}

/// "Lock Truck?"
class _LockSheet extends StatefulWidget {
  const _LockSheet({
    required this.locks,
    required this.host,
    required this.noteBelow,
  });
  final HostLocks locks;
  final HostSummary host;
  final GlobalKey? noteBelow;

  @override
  State<_LockSheet> createState() => _LockSheetState();
}

class _LockSheetState extends State<_LockSheet> with SheetSaving {
  @override
  Widget build(BuildContext context) {
    final locks = widget.locks, host = widget.host;
    return AccountSheet(
      title: HostLockPage.lockTitle(locks.name(host)),
      text: HostLockPage.lockText,
      problem: problem,
      button: HostLockPage.lockButton,
      onSave: saving
          ? null
          : () => send(
              () => locks.lock(host),
              HostLockPage.didLock(locks.name(host), host.status),
              widget.noteBelow,
            ),
      children: [
        const SizedBox(height: 14),
        Text(HostLockPage.lockNote(host.status), style: mutedText),
      ],
    );
  }
}
