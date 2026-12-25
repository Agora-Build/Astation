import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

import 'account_widgets.dart';
import 'controller.dart';
import 'device_access.dart';
import 'manager_offer.dart';
import 'models.dart';
import 'note.dart';
import 'reveal.dart';
import 'theme.dart';
import 'workspace.dart' show HostStatusDot, OpenTargetAnchor;

const _muted = TextStyle(color: AppColors.muted, height: 1.6);

/// What a device may do, and what that covers.
enum _Access {
  view('View only', 'Reads chats only'),
  control('Can control agents', 'Chats with agents and answers approvals'),
  manager('Manager', 'Also changes devices, hosts, projects and credentials');

  const _Access(this.label, this.covers);
  final String label, covers;

  static _Access of(TrustedDevice device) => device.roles.contains('manage')
      ? manager
      : device.roles.contains('control')
      ? control
      : view;
}

/// What Station said of [device], or null when it said nothing.
String? _presence(TrustedDevice device) {
  if (device.online) return 'Online';
  final seen = device.lastSeen;
  if (seen == null) return null;
  final past = DateTime.now().difference(seen);
  if (past.inMinutes < 1) return 'Last seen just now';
  final (count, unit) = past.inDays > 0
      ? (past.inDays, 'day')
      : past.inHours > 0
      ? (past.inHours, 'hour')
      : (past.inMinutes, 'minute');
  return 'Last seen $count $unit${count == 1 ? '' : 's'} ago';
}

/// Narrow enough to leave the row's text its room at large text sizes.
Widget _accessPill(_Access access) => ConstrainedBox(
  constraints: const BoxConstraints(maxWidth: 130),
  child: AccountPill(access.label, plain: access != _Access.manager),
);

/// Devices, encryption, recovery and this phone, on one page inside Account.
class DevicesSecurityPage extends StatefulWidget {
  const DevicesSecurityPage({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  State<DevicesSecurityPage> createState() => _DevicesSecurityPageState();
}

class _DevicesSecurityPageState extends State<DevicesSecurityPage> {
  final _title = GlobalKey();

  WorkspaceController get controller => widget.controller;
  bool get _idle => controller.foreground && !controller.busy;

  @override
  Widget build(BuildContext context) {
    final state = controller.snapshot!;
    final tab = controller.securityTab ?? SecurityTab.devices;
    // Built in full, not lazily, so an open target's section exists to take it.
    return RevealNewContent(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                key: const ValueKey('back-to-account'),
                style: TextButton.styleFrom(
                  padding: const EdgeInsetsDirectional.only(end: 12),
                ),
                onPressed: () => controller.showSecurity(null),
                icon: const Icon(Icons.chevron_left),
                label: const Text('Account'),
              ),
            ),
            Text(
              'Devices and Security',
              key: _title,
              style: const TextStyle(fontFamily: 'PlexSerif', fontSize: 30),
            ),
            const SizedBox(height: 16),
            SegmentedButton<SecurityTab>(
              showSelectedIcon: false,
              style: const ButtonStyle(
                padding: WidgetStatePropertyAll(
                  EdgeInsets.symmetric(horizontal: 6),
                ),
              ),
              segments: [
                for (final tab in SecurityTab.values)
                  ButtonSegment(
                    value: tab,
                    // Four names fit one row at any text size.
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(tab.label, maxLines: 1),
                    ),
                  ),
              ],
              selected: {tab},
              onSelectionChanged: (picked) =>
                  controller.showSecurity(picked.first),
            ),
            const SizedBox(height: 18),
            ...switch (tab) {
              SecurityTab.devices => _devices(state),
              SecurityTab.encryption => _encryption(state),
              SecurityTab.recovery => _recovery(state),
              SecurityTab.thisPhone => _thisPhone(state),
            },
          ],
        ),
      ),
    );
  }

  List<Widget> _devices(WorkspaceSnapshot state) {
    if (state.access == DeviceAccess.revoked) {
      return [RemovedDeviceCard(controller: controller)];
    }
    if (!state.enrolled) {
      final setup =
          state.access == DeviceAccess.notEnrolled ||
          state.access == DeviceAccess.pending;
      return [
        OpenTargetAnchor(
          key: const ValueKey('open-device-setup'),
          controller: controller,
          target: setup ? OpenTarget.managerSetup : null,
          open: (context) => showDeviceAccess(context, controller),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Your trusted devices authorize access to your account’s Atem instances.',
              ),
              const SizedBox(height: 16),
              const Text(
                'Create a device list to pair your first Atem. To use an existing list, scan a manager’s invitation or restore from its Recovery Kit.',
                style: _muted,
              ),
              if (setup) ...[
                const SizedBox(height: 20),
                DeviceAccessButton(controller: controller),
              ],
            ],
          ),
        ),
      ];
    }
    final manager = state.managesDeviceList;
    final offer = manager ? state.managerOffer : null;
    final others = manager ? state.trustedDevices : const <TrustedDevice>[];
    final asks = state.managerRequestAvailable;
    return [
      if (manager)
        for (final request in state.managerRequests) ...[
          _askCard(
            key: ValueKey('manager-request-${request.id}'),
            title: '${request.name} asks to be a manager',
            text: 'Type the code it shows to approve it.',
            button: FilledButton(
              key: ValueKey('manager-request-review-${request.id}'),
              onPressed: _idle
                  ? () => controller.reviewManagerRequests(
                      state,
                      request: request.id,
                    )
                  : null,
              child: const Text('Review'),
            ),
          ),
          const SizedBox(height: 12),
        ],
      if (!manager || state.managerSetupPending) ...[
        OpenTargetAnchor(
          key: const ValueKey('open-manager-access'),
          controller: controller,
          target: asks || state.managerSetupPending
              ? OpenTarget.managerSetup
              : null,
          child: _managerCard(state, asks),
        ),
        const SizedBox(height: 12),
      ],
      OpenTargetAnchor(
        key: const ValueKey('open-trusted-devices'),
        controller: controller,
        target: OpenTarget.trustedDevices,
        child: AccountCard(
          rows: [
            _deviceRow(
              key: const ValueKey('device-this-phone'),
              name: state.deviceName,
              access: _access(state),
              line: 'This phone',
              online: true,
              onTap: () => controller.showSecurity(SecurityTab.thisPhone),
            ),
            for (final device in others)
              if (offer?.device == device.device)
                _offerRow(state, offer!, device)
              else
                _deviceRow(
                  key: ValueKey('device-${device.device}'),
                  name: _nameOf(device),
                  access: _Access.of(device),
                  line: _presence(device),
                  online: device.online,
                  onTap: () => _openDevice(state, device),
                ),
            // An offer to a device the list no longer shows.
            if (offer != null &&
                !others.any((row) => row.device == offer.device))
              _offerRow(state, offer),
          ],
        ),
      ),
      if (state.deviceInvitationAvailable) ...[
        const SizedBox(height: 12),
        OutlinedButton(
          key: const ValueKey('add-device'),
          onPressed: controller.busy
              ? null
              : () => controller.inviteDevice(state),
          child: const Text('Add a device'),
        ),
      ],
      // Kept while only opening this sends the account keys to a manager that
      // is still without them, once its request's card is gone.
      if (manager && !state.preview)
        ListTile(
          key: const ValueKey('review-manager-requests'),
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.admin_panel_settings_outlined),
          title: const Text('Review Manager Requests'),
          trailing: state.managerRequests.isEmpty
              ? null
              : Text(
                  '${state.managerRequests.length}',
                  style: const TextStyle(color: AppColors.amber),
                ),
          onTap: _idle ? () => controller.reviewManagerRequests(state) : null,
        ),
    ];
  }

  /// A card that asks for something, with the button that answers it.
  Widget _askCard({
    Key? key,
    required String title,
    required String text,
    Key? textKey,
    Widget? button,
  }) => QuietCard(
    key: key,
    color: AppColors.sage,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 9),
        Text(
          text,
          key: textKey,
          style: const TextStyle(
            fontSize: 12,
            height: 1.6,
            color: AppColors.muted,
          ),
        ),
        if (button != null) ...[const SizedBox(height: 12), button],
      ],
    ),
  );

  Widget _managerCard(WorkspaceSnapshot state, bool asks) {
    final pending = state.managerSetupPending;
    final offered = state.managerOfferReceived && !pending;
    return _askCard(
      title: pending
          ? 'Waiting for the account keys'
          : 'This phone isn’t a manager',
      text: pending
          ? state.managerSetup == 'staleHandoff'
                ? managerKeysChangedHelp
                : managerKeysWaitingHelp
          : offered
          ? 'A manager offered this phone manager access.'
          : managerOnlyHelp,
      textKey: offered ? const ValueKey('manager-offer-received') : null,
      button: asks
          ? FilledButton(
              key: const ValueKey('manager-access'),
              onPressed: _idle
                  ? () => controller.requestManagerAccess(state)
                  : null,
              child: Text(
                state.managerRequestApproved
                    ? 'Manager Request Approved'
                    : offered
                    ? 'Accept manager access'
                    : 'Ask to be a manager',
              ),
            )
          : null,
    );
  }

  /// Station's name for the device when it gave one, else the device ID.
  String _nameOf(TrustedDevice device) =>
      device.name.isEmpty ? device.device : device.name;

  /// A device in the card. [online] colors the dot; null draws none. Without
  /// a [line] its place stays, so one that arrives later doesn't resize the
  /// row.
  Widget _deviceRow({
    required Key key,
    required String name,
    _Access? access,
    String? line,
    bool? online,
    VoidCallback? onTap,
  }) => AccountRow(
    key: key,
    leading: const Icon(
      Icons.devices_other_rounded,
      size: 22,
      color: AppColors.muted,
    ),
    title: name,
    dot: line == null || online == null
        ? null
        : HostStatusDot(
            status: online ? HostStatus.connected : HostStatus.offline,
          ),
    sub: line ?? ' ',
    wrap: true,
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (access != null) ...[_accessPill(access), const SizedBox(width: 8)],
        const Icon(Icons.chevron_right, size: 17, color: AppColors.muted),
      ],
    ),
    onTap: onTap,
  );

  Widget _offerRow(
    WorkspaceSnapshot state,
    SentManagerOffer offer, [
    TrustedDevice? device,
  ]) => _deviceRow(
    key: const ValueKey('open-manager-offer'),
    name: device == null ? offer.device : _nameOf(device),
    access: device == null ? null : _Access.of(device),
    line: offer.accepted
        ? 'Accepted. Open to finish.'
        : 'Waiting for you to accept on it.',
    onTap: !controller.foreground
        ? null
        : () => _openManagerOffer(state, offer.device),
  );

  Future<void> _openDevice(
    WorkspaceSnapshot state,
    TrustedDevice device,
  ) async {
    final name = _nameOf(device);
    late VoidCallback next;
    final done = await _openSheet(
      _DeviceSheet(
        device: device,
        name: name,
        onSave: (access) => _change(state, device, () async {
          if (access == _Access.manager) {
            next = () => _openManagerOffer(state, device.device, device);
            return null;
          }
          next = () => showNote(
            context,
            '$name: ${access.label.toLowerCase()}.',
            below: _title,
          );
          return controller.changeDeviceRole(
            state,
            device,
            control: access == _Access.control,
          );
        }),
        onRemove: () => next = () => _removeDevice(state, device),
      ),
    );
    if (done && mounted) next();
  }

  Future<void> _removeDevice(
    WorkspaceSnapshot state,
    TrustedDevice device,
  ) async {
    final name = _nameOf(device);
    final removed = await _openSheet(
      ConfirmSheet(
        title: 'Remove $name?',
        text: 'Use this when it’s lost, sold or no longer yours. You don’t need the device. It can no longer reach your agents or approve changes, and hosts refuse it as soon as they see the updated list. Your account key changes by itself.',
        button: 'Remove with $deviceCheck',
        destructive: true,
        onSave: () => _change(
          state,
          device,
          () => controller.removeTrustedDevice(state, device),
        ),
      ),
    );
    if (removed && mounted) {
      showNote(context, '$name removed.', below: _title);
    }
  }

  Future<bool> _openSheet(Widget sheet) async =>
      await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => sheet,
      ) ??
      false;

  /// Null once [change] is done, else why not.
  Future<String?> _change(
    WorkspaceSnapshot state,
    TrustedDevice device,
    Future<String?> Function() change,
  ) async {
    // One offer at a time: nothing else changes while it waits.
    if (controller.snapshot?.managerOffer != null) {
      return 'You offered manager access to a device. Withdraw the offer or wait for it to end, then try again.';
    }
    if (controller.busy) return WorkspaceController.notNow;
    if (!controller.trustedDeviceCurrent(state, device)) {
      showNote(context, changedElsewhere, problem: true, below: _title);
      return changedElsewhere;
    }
    return change();
  }

  /// Opens the offer page: [offering] makes a new offer to that device;
  /// without it, the open offer to [device] is shown again.
  void _openManagerOffer(
    WorkspaceSnapshot state,
    String device, [
    TrustedDevice? offering,
  ]) {
    if (offering != null &&
        !controller.canOfferManagerAccess(state, offering)) {
      return;
    }
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => ManagerOfferScreen(
            controller: controller,
            reviewed: state,
            device: device,
            offering: offering,
          ),
        ),
      ),
    );
  }

  List<Widget> _encryption(WorkspaceSnapshot state) => [
    const Text(
      'Memory, vaults and skills are encrypted before they leave your devices. Station can’t read them.',
      style: _muted,
    ),
    const SizedBox(height: 12),
    if (state.keyStatus case final key?) ...[
      ListTile(
        key: const ValueKey('account-key-status'),
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.lock_outline),
        title: const Text('Account key'),
        subtitle: Text(key.line(state.hosts.length)),
      ),
      if (state.managesDeviceList)
        ListTile(
          key: const ValueKey('change-account-key'),
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.autorenew_rounded),
          title: const Text('Change the key'),
          subtitle: const Text(
            'This happens by itself when you remove a device or host.',
          ),
          // Only a settled key: a change in progress finishes first.
          trailing: key.state == KeyStatusState.on
              ? TextButton(
                  onPressed: _idle
                      ? () => controller.changeAccountKey(state)
                      : null,
                  child: const Text('Change'),
                )
              : null,
        ),
      if (state.managesDeviceList && key.canLeaveRows)
        ListTile(
          key: const ValueKey('leave-key-rows'),
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.playlist_remove_rounded),
          title: const Text('Leave rows behind'),
          onTap: _idle ? () => _leaveKeyRows(state, key) : null,
        ),
    ] else
      const Text('A manager shows the account key.', style: _muted),
  ];

  /// An in-app confirmation only: no biometric prompt.
  Future<void> _leaveKeyRows(WorkspaceSnapshot reviewed, KeyStatus key) async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Leave ${key.rows} behind?'),
        content: const Text(
          "No host knows the project these rows belong to, so they can't move to the new key. They stay on Station, but no device or host can read them again. The key switch then finishes.",
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Leave behind'),
          ),
        ],
      ),
    );
    if (leave != true || !mounted) return;
    await controller.leaveKeyRowsBehind(reviewed);
  }

  List<Widget> _recovery(WorkspaceSnapshot state) {
    final kit =
        state.enrolled &&
        state.managesDeviceList &&
        state.recoveryKitAvailable &&
        state.deviceListGenesis != null;
    final key = state.managesDeviceList && state.keyStatus?.kid != null;
    return [
      if (kit && key) ...[
        const Text(
          'For when you lose your devices. Keep both of these somewhere other than this phone.',
          style: _muted,
        ),
        const SizedBox(height: 12),
      ],
      if (kit)
        ListTile(
          key: const ValueKey('show-recovery-kit'),
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.key_outlined),
          title: const Text('Recovery Kit'),
          subtitle: const Text(
            'Gets your account back if every manager is lost',
          ),
          trailing: TextButton(
            onPressed: _idle ? () => controller.showRecoveryKit(state) : null,
            child: const Text('Show'),
          ),
        ),
      if (key)
        ListTile(
          key: const ValueKey('show-encryption-recovery-key'),
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.key_outlined),
          title: const Text('Encryption recovery key'),
          subtitle: state.recoveryKeyStale
              ? const Text(
                  'The key changed. Save the new one.',
                  key: ValueKey('recovery-key-stale'),
                  style: TextStyle(color: AppColors.amber),
                )
              : const Text('Opens your encrypted memory, vaults and skills'),
          trailing: TextButton(
            onPressed: _idle
                ? () => controller.showEncryptionRecoveryKey(state)
                : null,
            child: const Text('Show'),
          ),
        ),
      if (!kit && !key)
        const Text(
          'A manager keeps the Recovery Kit and the encryption recovery key.',
          style: _muted,
        ),
      const SizedBox(height: 16),
      const Text(lostManagersHelp, style: _muted),
    ];
  }

  /// What this phone may do. Null until a device list verifies the phone.
  _Access? _access(WorkspaceSnapshot state) => state.managesDeviceList
      ? _Access.manager
      : switch (state.access) {
          DeviceAccess.control => _Access.control,
          DeviceAccess.view => _Access.view,
          _ => null,
        };

  List<Widget> _thisPhone(WorkspaceSnapshot state) => [
    AccountCard(
      rows: [
        DeviceNameRow(controller: controller, noteBelow: _title),
        if (_access(state) case final access?) ...[
          AccountRow(
            title: 'Access',
            sub: access == _Access.manager
                ? 'Pairs hosts, changes devices, projects and credentials'
                : access.covers,
            wrap: true,
            trailing: _accessPill(access),
          ),
          const AccountRow(
            title: 'Station',
            sub: 'This phone’s key is verified',
            wrap: true,
            trailing: AccountPill('Verified'),
          ),
          AccountRow(
            title: '${deviceCheck[0].toUpperCase()}${deviceCheck.substring(1)}',
            sub: 'For pairing, projects, messaging, credentials and devices',
            wrap: true,
            trailing: const AccountPill('Always'),
          ),
          // The iPhone doesn't run the check by itself yet.
          if (defaultTargetPlatform == TargetPlatform.android)
            const AccountRow(
              title: 'Device checks',
              sub: 'Run by themselves when a change is saved',
              wrap: true,
              trailing: AccountPill('On'),
            ),
        ] else
          AccountRow(
            title: 'Access',
            sub: switch (state.access) {
              DeviceAccess.pending => 'Device setup in progress',
              DeviceAccess.enrolled => 'Device enrollment saved',
              DeviceAccess.revoked => removedDeviceTitle,
              DeviceAccess.unavailable => 'Device access status unavailable',
              _ => 'Not yet enrolled',
            },
            wrap: true,
          ),
      ],
    ),
    const SizedBox(height: 14),
    if (state.deviceId.isNotEmpty)
      SelectableText(
        state.deviceId,
        style: const TextStyle(fontFamily: 'PlexMono', fontSize: 11),
      ),
    if (state.access == DeviceAccess.notEnrolled ||
        state.access == DeviceAccess.pending) ...[
      const SizedBox(height: 18),
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: DeviceAccessButton(controller: controller),
      ),
    ],
    if (state.access == DeviceAccess.revoked) ...[
      const SizedBox(height: 18),
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: SetUpAsNewDeviceButton(controller: controller),
      ),
    ],
  ];
}

/// One other device: what it may do, and removing it.
class _DeviceSheet extends StatefulWidget {
  const _DeviceSheet({
    required this.device,
    required this.name,
    required this.onSave,
    required this.onRemove,
  });
  final TrustedDevice device;
  final String name;
  final Future<String?> Function(_Access) onSave;

  /// The sheet closes, and the caller opens the one that removes the device.
  final VoidCallback onRemove;

  @override
  State<_DeviceSheet> createState() => _DeviceSheetState();
}

class _DeviceSheetState extends State<_DeviceSheet> with SheetSaving {
  late final before = _Access.of(widget.device);
  late _Access picked = before;

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: widget.name,
    text: _presence(widget.device),
    problem: problem,
    button: 'Save access',
    onSave: saving
        ? null
        : picked == before
        ? () => Navigator.pop(context, false)
        : () => run(() => widget.onSave(picked)),
    second: OutlinedButton(
      key: const ValueKey('remove-device'),
      style: OutlinedButton.styleFrom(
        foregroundColor: Theme.of(context).colorScheme.error,
      ),
      onPressed: saving
          ? null
          : () {
              widget.onRemove();
              Navigator.pop(context, true);
            },
      child: const Text('Remove device'),
    ),
    children: [
      const SizedBox(height: 6),
      RadioGroup<_Access>(
        groupValue: picked,
        onChanged: (access) => setState(() => picked = access ?? picked),
        child: Column(
          children: [
            for (final access in _Access.values)
              RadioListTile<_Access>(
                key: ValueKey('access-${access.name}'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: access,
                title: Text(access.label, style: const TextStyle(fontSize: 14)),
                subtitle: Text(access.covers, style: smallText),
              ),
          ],
        ),
      ),
    ],
  );
}
