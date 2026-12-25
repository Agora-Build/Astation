import 'dart:async';

import 'package:flutter/material.dart';

import 'account_widgets.dart';
import 'controller.dart';
import 'device_access.dart';
import 'manager_offer.dart';
import 'models.dart';
import 'reveal.dart';
import 'theme.dart';
import 'workspace.dart' show ManagerRequestNotices, OpenTargetAnchor;

const _muted = TextStyle(color: AppColors.muted, height: 1.6);

/// Devices, encryption, recovery and this phone, on one page inside Account.
class DevicesSecurityPage extends StatefulWidget {
  const DevicesSecurityPage({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  State<DevicesSecurityPage> createState() => _DevicesSecurityPageState();
}

class _DevicesSecurityPageState extends State<DevicesSecurityPage> {
  final _title = GlobalKey();

  /// The device whose access is open for editing.
  String? _open;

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
      if (manager && state.managerRequests.isNotEmpty)
        ManagerRequestNotices(controller: controller),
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
        child: Column(
          children: [
            ListTile(
              key: const ValueKey('device-this-phone'),
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.smartphone_rounded),
              title: Text(state.deviceName),
              subtitle: Text(
                manager
                    ? 'This phone · Manager'
                    : state.access == DeviceAccess.control
                    ? 'This phone · Can control agents'
                    : state.access == DeviceAccess.view
                    ? 'This phone · View only'
                    : 'This phone',
              ),
              trailing: const Icon(Icons.chevron_right, size: 17),
              onTap: () => controller.showSecurity(SecurityTab.thisPhone),
            ),
            for (final device in others) ..._deviceRow(state, device, offer),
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
      // Kept until a new manager gets the account keys by itself: opening
      // this sends them.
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

  Widget _managerCard(WorkspaceSnapshot state, bool asks) {
    final pending = state.managerSetupPending;
    final offered = state.managerOfferReceived && !pending;
    return QuietCard(
      color: AppColors.sage,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            pending
                ? 'Waiting for the account keys'
                : 'This phone isn’t a manager',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 9),
          Text(
            pending
                ? state.managerSetup == 'staleHandoff'
                      ? managerKeysChangedHelp
                      : managerKeysWaitingHelp
                : offered
                ? 'A manager offered this phone manager access.'
                : managerOnlyHelp,
            key: offered ? const ValueKey('manager-offer-received') : null,
            style: const TextStyle(
              fontSize: 12,
              height: 1.6,
              color: AppColors.muted,
            ),
          ),
          if (asks) ...[
            const SizedBox(height: 12),
            FilledButton(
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
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _deviceRow(
    WorkspaceSnapshot state,
    TrustedDevice device,
    SentManagerOffer? offer,
  ) {
    if (offer?.device == device.device) {
      return [_offerRow(state, offer!, device.name)];
    }
    final open = _open == device.device;
    // One offer at a time: nothing else changes while it waits.
    final enabled = _idle && offer == null;
    return [
      ListTile(
        key: ValueKey('device-${device.device}'),
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.devices_other_rounded),
        title: _deviceTitle(device.device, device.name),
        subtitle: Text(
          device.roles.contains('manage')
              ? 'Manager'
              : device.roles.contains('control')
              ? 'Can control agents'
              : 'View only',
        ),
        trailing: Icon(open ? Icons.expand_less : Icons.expand_more),
        onTap: () => setState(() => _open = open ? null : device.device),
      ),
      if (open) ...[
        for (final role in TrustedDeviceRole.values)
          SwitchListTile(
            title: Text(switch (role) {
              TrustedDeviceRole.control => 'Control agents',
              TrustedDeviceRole.manage => 'Manage devices and account access',
            }),
            value: device.roles.contains(role.name),
            // Turning manage on makes an offer the device accepts.
            onChanged: !enabled
                ? null
                : (allow) => role == TrustedDeviceRole.manage && allow
                      ? _openManagerOffer(state, device.device, device)
                      : controller.changeDeviceRole(state, device, role, allow),
          ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: !enabled
                ? null
                : () => controller.removeTrustedDevice(state, device),
            child: const Text('Remove device'),
          ),
        ),
      ],
    ];
  }

  static const _deviceId = TextStyle(fontFamily: 'PlexMono', fontSize: 12);

  /// Station's name for the device when it gave one, else the device ID. One
  /// line of the title's height either way, so a name that arrives later
  /// doesn't resize the row.
  Widget _deviceTitle(String id, String name) => Builder(
    builder: (context) => Text(
      name.isEmpty ? id : name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: name.isEmpty ? _deviceId : null,
      strutStyle: StrutStyle.fromTextStyle(
        DefaultTextStyle.of(context).style,
        forceStrutHeight: true,
      ),
    ),
  );

  Widget _offerRow(
    WorkspaceSnapshot state,
    SentManagerOffer offer, [
    String name = '',
  ]) => ListTile(
    key: const ValueKey('open-manager-offer'),
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.devices_other_rounded),
    title: _deviceTitle(offer.device, name),
    subtitle: Text(
      offer.accepted
          ? 'Accepted. Open to finish.'
          : 'Waiting for you to accept on it.',
    ),
    trailing: const Icon(Icons.chevron_right, size: 17),
    onTap: !controller.foreground
        ? null
        : () => _openManagerOffer(state, offer.device),
  );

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

  /// What this phone may do, as Devices names it, and what that covers. Null
  /// until a device list verifies the phone.
  (String, String)? _access(WorkspaceSnapshot state) => state.managesDeviceList
      ? ('Manager', 'Pairs hosts, changes devices, projects and credentials')
      : switch (state.access) {
          DeviceAccess.control => (
            'Can control agents',
            'Chats with agents and answers approvals',
          ),
          DeviceAccess.view => ('View only', 'Reads chats only'),
          _ => null,
        };

  List<Widget> _thisPhone(WorkspaceSnapshot state) => [
    AccountCard(
      rows: [
        DeviceNameRow(controller: controller, noteBelow: _title),
        if (_access(state) case (final role, final covers)) ...[
          AccountRow(
            title: 'Access',
            sub: covers,
            wrap: true,
            pills: [AccountPill(role, plain: role != 'Manager')],
          ),
          const AccountRow(
            title: 'Station',
            sub: 'This phone’s key is verified',
            wrap: true,
            pills: [AccountPill('Verified')],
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
