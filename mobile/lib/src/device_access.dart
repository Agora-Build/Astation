import 'package:flutter/material.dart';

import 'controller.dart';
import 'models.dart';
import 'theme.dart';
import 'reveal.dart';

const deviceSetupUnavailable =
    'Device setup is not available in this build yet.';
const removedDeviceTitle = 'Removed from trusted devices';
const removedDeviceMessage =
    'This phone was removed from the account’s trusted devices, so it can’t reach your agents or approve changes. '
    'To use it again, set it up as a new device and ask a manager to add it.';
const lostManagersHelp =
    'If every manager is lost, restore from your Recovery Kit on a replacement phone or Mac: '
    'sign in there and choose Restore from Recovery Kit.';
const managerOnlyHelp =
    'Only a manager can add devices, pair hosts or approve changes.';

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

class DeviceAccessButton extends StatelessWidget {
  const DeviceAccessButton({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) => OutlinedButton(
    onPressed: () => showDeviceAccess(context, controller),
    child: Text(
      controller.snapshot?.access == DeviceAccess.pending
          ? 'Continue setup'
          : controller.snapshot?.enrollmentAvailable == true
          ? 'Set up access'
          : 'View setup status',
    ),
  );
}

Future<void> showDeviceAccess(
  BuildContext context,
  WorkspaceController controller,
) {
  final reviewed = controller.snapshot;
  String? setupError;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheetContext) => StatefulBuilder(
      builder: (context, setSheetState) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final state = controller.snapshot;
          final changed =
              state?.context != reviewed?.context ||
              state?.account == null ||
              state?.account?.id != reviewed?.account?.id;
          final verified =
              state?.access == DeviceAccess.view ||
              state?.access == DeviceAccess.control;
          return RevealNewContent(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 30),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Device access',
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 20),
                  if (changed)
                    const Text(
                      'Your account changed. Close this screen and open device setup again.',
                    )
                  else ...[
                    const ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        Icons.check_circle_outline,
                        color: AppColors.olive,
                      ),
                      title: Text('Signed in to Agora.Build'),
                      subtitle: Text(
                        'Your account sign-in is saved on this device.',
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      state!.access == DeviceAccess.enrolled
                          ? 'Device enrollment is saved on this phone.'
                          : state.access == DeviceAccess.pending
                          ? 'Continue your saved device request.'
                          : state.access == DeviceAccess.unavailable
                          ? 'Device access status is unavailable.'
                          : verified
                          ? 'This device is verified.'
                          : state.access == DeviceAccess.revoked
                          ? removedDeviceMessage
                          : state.enrollmentAvailable
                          ? 'Open device setup to manage access for this phone.'
                          : deviceSetupUnavailable,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        height: 1.6,
                      ),
                    ),
                    if (!verified && !state.enrollmentAvailable) ...[
                      const SizedBox(height: 10),
                      const Text(
                        'This build supports account sign-in, but cannot add trusted phones yet. '
                        'Agent chats and approvals stay locked until this device is verified. '
                        'Signing in again will not enable access.',
                        style: TextStyle(color: AppColors.muted, height: 1.6),
                      ),
                    ],
                    const SizedBox(height: 18),
                    Text(
                      state.station,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.muted,
                      ),
                    ),
                    if ((state.access == DeviceAccess.notEnrolled ||
                            state.access == DeviceAccess.pending) &&
                        state.enrollmentAvailable) ...[
                      const SizedBox(height: 20),
                      FilledButton(
                        onPressed: !controller.canEnroll
                            ? null
                            : () async {
                                setSheetState(() => setupError = null);
                                await controller.enrollDevice();
                                if (sheetContext.mounted &&
                                    controller.snapshot?.context ==
                                        reviewed?.context) {
                                  setSheetState(
                                    () => setupError = controller.error,
                                  );
                                }
                              },
                        child: Text(
                          controller.busy
                              ? 'Starting setup...'
                              : state.access == DeviceAccess.pending
                              ? 'Continue device setup'
                              : 'Start device setup',
                        ),
                      ),
                    ],
                    if (state.canPairFirstHost) ...[
                      const SizedBox(height: 20),
                      FilledButton.icon(
                        onPressed: controller.busy || !controller.foreground
                            ? null
                            : () async {
                                Navigator.of(sheetContext)
                                    .popUntil((route) => route is! PopupRoute);
                                controller.selectTab(WorkspaceTab.agents);
                                await controller.pairHost();
                              },
                        icon: const Icon(Icons.add_link_rounded),
                        label: const Text('Pair an Atem'),
                      ),
                    ],
                    if (state.access == DeviceAccess.revoked) ...[
                      const SizedBox(height: 20),
                      SetUpAsNewDeviceButton(controller: controller),
                    ],
                    if (setupError != null) ...[
                      const SizedBox(height: 16),
                      Semantics(liveRegion: true, child: Text(setupError!)),
                    ],
                  ],
                  const SizedBox(height: 20),
                  TextButton(
                    onPressed: () => Navigator.pop(sheetContext),
                    child: const Text('Close'),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
}
