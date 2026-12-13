import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';

Future<void> showHostStorageStatus(
  BuildContext context,
  WorkspaceController controller,
  WorkspaceSnapshot reviewed,
  HostSummary host,
) async {
  final status = await controller.hostStorageStatus(reviewed, host);
  if (!context.mounted ||
      status == null ||
      controller.tab != WorkspaceTab.account ||
      !controller.canReviewPairedHost(reviewed, host) ||
      ModalRoute.of(context)?.isCurrent != true) {
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (context) => ListenableBuilder(
      listenable: controller,
      builder: (context, _) => AlertDialog(
        title: const Text('Storage key status'),
        scrollable: true,
        content: Text(
          controller.canReviewPairedHost(reviewed, host)
              ? '${host.displayName}\n\n${status.description}'
              : 'Close this check and reopen the current host.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    ),
  );
}

class HostConnectionsTile extends StatefulWidget {
  const HostConnectionsTile({
    super.key,
    required this.controller,
    required this.reviewed,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;

  @override
  State<HostConnectionsTile> createState() => _HostConnectionsTileState();
}

class _HostConnectionsTileState extends State<HostConnectionsTile> {
  bool busy = false;
  bool applying = false;
  String? error;

  bool current(WorkspaceSnapshot reviewed) {
    final now = widget.controller.snapshot;
    return now != null &&
        now.enrolled &&
        now.managesDeviceList &&
        widget.controller.foreground &&
        now.context == reviewed.context &&
        now.station == reviewed.station &&
        now.account?.id == reviewed.account?.id &&
        now.deviceId == reviewed.deviceId &&
        now.deviceListGenesis == reviewed.deviceListGenesis &&
        now.deviceListHead == reviewed.deviceListHead &&
        now.transportPolicy?.id == reviewed.transportPolicy?.id;
  }

  Future<void> review() async {
    final reviewed = widget.reviewed;
    final controller = widget.controller;
    if (busy ||
        !current(reviewed) ||
        reviewed.hosts.isEmpty ||
        reviewed.hosts.any((host) => host.trustGeneration == null)) {
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    bool? desired = reviewed.transportPolicy?.matches == true
        ? reviewed.transportPolicy?.relayOnly
        : null;
    try {
      final choice = await showDialog<bool>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, update) => ListenableBuilder(
            listenable: controller,
            builder: (context, _) {
              final valid = mounted && current(reviewed);
              return AlertDialog(
                title: const Text('Host connections'),
                scrollable: true,
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(reviewed.station),
                    const SizedBox(height: 12),
                    const Text(
                      'Your phone will contact these hosts. Offline hosts keep the request for their next connection.',
                    ),
                    const SizedBox(height: 12),
                    for (final host in reviewed.hosts)
                      SelectableText(
                        '${host.id} · generation ${host.trustGeneration}',
                      ),
                    const SizedBox(height: 16),
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment(value: true, label: Text('Relay only')),
                        ButtonSegment(
                          value: false,
                          label: Text('Direct and relay'),
                        ),
                      ],
                      emptySelectionAllowed: desired == null,
                      selected: {if (desired != null) desired!},
                      onSelectionChanged: valid
                          ? (selection) => update(() {
                              desired = selection.firstOrNull;
                            })
                          : null,
                    ),
                    if (!valid)
                      const Text(
                        'The device list or request changed. Reopen this review.',
                      ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: valid && desired != null
                        ? () => Navigator.pop(context, desired)
                        : null,
                    child: const Text('Confirm'),
                  ),
                ],
              );
            },
          ),
        ),
      );
      if (!mounted || choice == null || !current(reviewed)) return;
      setState(() => applying = true);
      await controller.gateway.requestTransportPolicy(reviewed, choice);
    } catch (failure) {
      if (mounted && current(reviewed)) {
        setState(
          () => error = failure is GatewayFailure
              ? failure.message
              : 'Refresh the device list and review again.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          applying = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final request = widget.reviewed.transportPolicy;
    String status = 'Choose how your hosts connect';
    if (request != null) {
      if (!request.matches) {
        status = 'Review the changed hosts or Station';
      } else if (request.conflicts.isNotEmpty) {
        status = 'Another manager changed a host policy. Review again.';
      } else {
        final hosts = widget.reviewed.hosts;
        final acknowledged = hosts
            .where(
              (host) =>
                  request.acknowledged.contains(host.id) ||
                  (host.online == true && host.confirmedPolicyID == request.id),
            )
            .length;
        final mode = request.relayOnly ? 'Relay only' : 'Direct and relay';
        status =
            '$mode requested · $acknowledged of ${hosts.length} acknowledged';
      }
    }
    return ListTile(
      title: const Text('Host connections'),
      subtitle: Text(
        applying ? 'Requesting the setting on your hosts…' : error ?? status,
      ),
      trailing: applying
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.chevron_right),
      onTap: busy ? null : review,
    );
  }
}
