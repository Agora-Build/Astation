import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'account_widgets.dart';
import 'controller.dart';
import 'models.dart';
import 'note.dart';
import 'theme.dart';

const deviceSetupUnavailable =
    'Device setup is not available in this build yet.';
const removedDeviceTitle = 'Removed from trusted devices';
const removedDeviceMessage =
    'This phone was removed from the account’s trusted devices, so it can’t reach your agents or approve changes. '
    'To use it again, set it up as a new device and ask a manager to add it.';
const lostManagersHelp =
    'If every manager is lost, sign in on a replacement phone or Mac and use your Recovery Kit there.';
const managerOnlyHelp =
    'Only a manager can change devices, hosts and projects, and open Credentials, Connections and Integrations.';
const managerKeysWaitingHelp =
    'They arrive by themselves once Astation is open on another manager.';
const managerKeysChangedHelp =
    'The account keys changed. The new ones arrive by themselves once Astation is open on another manager.';

/// Something that waits for the owner, or that this phone may ask for.
class AskCard extends StatelessWidget {
  const AskCard({
    super.key,
    required this.title,
    required this.text,
    this.textKey,
    this.button,
  });
  final String title;
  final String text;
  final Key? textKey;
  final Widget? button;

  @override
  Widget build(BuildContext context) => QuietCard(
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
        if (button case final button?) ...[const SizedBox(height: 12), button],
      ],
    ),
  );
}

/// What a phone without manager access may do about it.
class ManagerAccessCard extends StatelessWidget {
  const ManagerAccessCard({
    super.key,
    required this.controller,
    required this.state,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot state;

  @override
  Widget build(BuildContext context) {
    final approved = state.managerRequestApproved;
    final pending = state.managerSetupPending || approved;
    final offered = state.managerOfferReceived && !pending;
    const key = ValueKey('manager-access');
    final ask = controller.foreground && !controller.busy
        ? () => controller.requestManagerAccess(state)
        : null;
    return AskCard(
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
      button: !state.managerRequestAvailable
          ? null
          : approved
          // For an approval its manager never finishes.
          ? OutlinedButton(
              key: key,
              onPressed: ask,
              child: const Text('Ask again'),
            )
          : FilledButton(
              key: key,
              onPressed: ask,
              child: Text(
                offered ? 'Accept manager access' : 'Ask to be a manager',
              ),
            ),
    );
  }
}

/// What a phone that isn't on the account's device list says beside its setup button.
String deviceSetupText(WorkspaceSnapshot state) => switch (state.access) {
  DeviceAccess.unavailable => 'Device access status is unavailable.',
  _ when !state.enrollmentAvailable => deviceSetupUnavailable,
  DeviceAccess.pending =>
    'Continue the saved request to finish setup on this phone.',
  _ => 'Set up this phone to see your hosts and chats.',
};

class RemovedDeviceCard extends StatelessWidget {
  const RemovedDeviceCard({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) => QuietCard(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Row(
          children: [
            Icon(Icons.block_outlined, size: 18),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                removedDeviceTitle,
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        const SizedBox(height: 9),
        const Text(
          '$removedDeviceMessage $lostManagersHelp',
          style: TextStyle(fontSize: 12, height: 1.6, color: AppColors.muted),
        ),
        const SizedBox(height: 12),
        SetUpAsNewDeviceButton(controller: controller),
      ],
    ),
  );
}

class SetUpAsNewDeviceButton extends StatelessWidget {
  const SetUpAsNewDeviceButton({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => OutlinedButton(
      onPressed: !controller.canForgetRemovedDevice
          ? null
          : () async {
              final approved = await showDialog<bool>(
                context: context,
                builder: (dialog) => AlertDialog(
                  title: const Text('Set up as a new device?'),
                  content: const Text(
                    'This phone forgets its removed identity and starts setup with a new one. A manager must add it again.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialog, false),
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(dialog, true),
                      child: const Text('Set up again'),
                    ),
                  ],
                ),
              );
              if (approved == true) await controller.forgetRemovedDevice();
            },
      child: const Text('Set up as a new device'),
    ),
  );
}

/// Opens the phone's own setup, and says here why it stopped.
class DeviceAccessButton extends StatefulWidget {
  const DeviceAccessButton({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  State<DeviceAccessButton> createState() => _DeviceAccessButtonState();
}

class _DeviceAccessButtonState extends State<DeviceAccessButton> {
  String? _problem;

  Future<void> _start() async {
    setState(() => _problem = null);
    final problem = await widget.controller.enrollDevice();
    if (mounted) setState(() => _problem = problem);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        OutlinedButton(
          onPressed: widget.controller.canEnroll ? _start : null,
          child: Text(
            widget.controller.snapshot?.access == DeviceAccess.pending
                ? 'Continue setup'
                : 'Set up access',
          ),
        ),
        if (_problem case final problem?) ...[
          const SizedBox(height: 12),
          Semantics(liveRegion: true, child: Text(problem)),
        ],
      ],
    ),
  );
}

/// This phone's name as Station and new device-list entries show it, with a
/// rename action.
class DeviceNameRow extends StatelessWidget {
  const DeviceNameRow({super.key, required this.controller, this.noteBelow});
  final WorkspaceController controller;

  /// The page's title row, which the saved note sits under.
  final GlobalKey? noteBelow;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => AccountRow(
      title: controller.snapshot?.deviceName ?? '',
      sub: 'Your Mac and other devices show this name',
      wrap: true,
      wrapTitle: true,
      trailing: TextButton(
        key: const ValueKey('rename-device'),
        onPressed: controller.busy
            ? null
            : () => _renameDevice(context, controller, noteBelow),
        child: const Text('Rename'),
      ),
    ),
  );
}

Future<void> _renameDevice(
  BuildContext context,
  WorkspaceController controller,
  GlobalKey? noteBelow,
) async {
  var input = controller.snapshot?.deviceName ?? '';
  String? message;
  var saving = false;
  final saved = await showDialog<bool>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (dialog, change) {
        Future<void> save() async {
          change(() => saving = true);
          final failure = await controller.renameDevice(input);
          if (!dialog.mounted) return;
          if (failure == null) {
            Navigator.pop(dialog, true);
          } else {
            change(() {
              saving = false;
              message = failure;
            });
          }
        }

        return AlertDialog(
          title: const Text('Device name'),
          content: TextFormField(
            key: const ValueKey('device-name-field'),
            initialValue: input,
            autofocus: true,
            // The core's limit, without a counter crowding the hint.
            inputFormatters: [LengthLimitingTextInputFormatter(64)],
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(
              helperText: 'Your Mac and other devices show this name. Leave it empty to use the phone’s own.',
              helperMaxLines: 3,
              errorText: message,
              errorMaxLines: 2,
            ),
            onChanged: (value) => input = value,
            onFieldSubmitted: (_) {
              if (!saving) save();
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: saving ? null : save,
              child: const Text('Save'),
            ),
          ],
        );
      },
    ),
  );
  if (saved == true && context.mounted) {
    showNote(context, 'Device name saved', below: noteBelow);
  }
}
