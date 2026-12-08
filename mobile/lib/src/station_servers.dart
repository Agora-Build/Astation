import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'host_sending.dart';
import 'member_processes.dart';
import 'models.dart';
import 'messaging_projects.dart';

class StationServersTile extends StatefulWidget {
  const StationServersTile({
    super.key,
    required this.controller,
    required this.reviewed,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;

  @override
  State<StationServersTile> createState() => _StationServersTileState();
}

class _StationServersTileState extends State<StationServersTile> {
  bool busy = false;
  String? message;
  String? hostMessage;

  bool get current {
    if (!mounted) return false;
    final state = widget.controller.snapshot;
    final reviewed = widget.reviewed;
    return state != null &&
        state.enrolled &&
        state.managesDeviceList &&
        state.context == reviewed.context &&
        state.account?.id == reviewed.account?.id &&
        state.deviceId == reviewed.deviceId &&
        widget.controller.foreground;
  }

  Future<void> review() async {
    if (busy || !current) return;
    final owner = widget.reviewed.account!.id;
    final epoch = widget.reviewed.context;
    final controller = widget.controller;
    final gateway = controller.gateway;
    setState(() {
      busy = true;
      message = 'Loading Station servers...';
    });
    try {
      final row = await gateway.reviewStationServers(epoch, owner);
      if (!mounted || !current) return;
      setState(() => message = null);
      String? selectedStation;
      final approved = await showDialog<bool>(
        context: context,
        builder: (context) => ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            final removed =
                row.previous
                    ?.where((id) => !row.servers.contains(id))
                    .toList() ??
                [];
            return AlertDialog(
              title: const Text('Review Station servers'),
              scrollable: true,
              content: !current
                  ? const Text('Reopen this review on the managing account.')
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText(row.station),
                        const SizedBox(height: 12),
                        const Text(
                          'Each server on this list must support a change before your phone can sign it.',
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Revision ${row.revision}',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        for (final id in row.servers) SelectableText(id),
                        if (removed.isNotEmpty) ...[
                          const SizedBox(height: 16),
                          Text(
                            'Servers being removed',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          for (final id in removed) SelectableText(id),
                        ],
                        if (row.accepted) ...[
                          const SizedBox(height: 12),
                          const Text('This list is already approved.'),
                        ],
                        if (row.otherStations.isNotEmpty) ...[
                          const SizedBox(height: 16),
                          const Text(
                            'Other Stations reviewed for this device list',
                          ),
                          for (final origin in row.otherStations)
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(origin),
                              subtitle: const Text(
                                'Sign in for compatibility checks',
                              ),
                              trailing: const Icon(Icons.open_in_new),
                              onTap: () {
                                selectedStation = origin;
                                Navigator.pop(context, false);
                              },
                            ),
                        ],
                      ],
                    ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(row.accepted || !current ? 'Close' : 'Cancel'),
                ),
                if (!row.accepted && current)
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Approve list'),
                  ),
              ],
            );
          },
        ),
      );
      if (!current) return;
      if (selectedStation case final origin?) {
        await gateway.authorizeVerifierStation(epoch, owner, row.id, origin);
        if (current) {
          setState(() => message = 'Verifier access approved for $origin.');
        }
        return;
      }
      if (approved != true) return;
      setState(() => message = 'Confirm the list on this phone.');
      await gateway.acceptStationServers(epoch, owner, row.id);
      if (current) setState(() => message = 'Station server list approved.');
    } catch (error) {
      if (current) {
        setState(
          () => message = error is GatewayFailure
              ? error.message
              : 'Reopen the Station server review.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> checkHosts() async {
    if (busy || !current) return;
    final controller = widget.controller;
    final reviewed = widget.reviewed;
    bool sameAccount() =>
        current &&
        controller.snapshot?.context == reviewed.context &&
        controller.snapshot?.account?.id == reviewed.account?.id &&
        controller.snapshot?.deviceId == reviewed.deviceId;
    setState(() {
      busy = true;
      hostMessage = 'Checking paired hosts...';
    });
    try {
      final reports = await controller.gateway.inspectHostVerifiers(
        reviewed.context,
        reviewed.account!.id,
      );
      if (!mounted || !sameAccount()) return;
      setState(() => hostMessage = null);
      await showDialog<void>(
        context: context,
        builder: (context) => ListenableBuilder(
          listenable: controller,
          builder: (context, _) => AlertDialog(
            title: const Text('Paired host compatibility'),
            scrollable: true,
            content: !sameAccount()
                ? const Text('Reopen the check on the managing account.')
                : reports.isEmpty
                ? const Text(
                    'There are no paired Atem hosts on this device list.',
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${reports.where((row) => row.version != null).length} of ${reports.length} hosts returned a compatibility report.',
                      ),
                      const SizedBox(height: 12),
                      for (final row in reports)
                        if (row.version == null)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(row.host),
                            subtitle: const Text('No current report'),
                          )
                        else
                          ExpansionTile(
                            tilePadding: EdgeInsets.zero,
                            title: Text(row.host),
                            subtitle: Text('Verifier v${row.version}'),
                            children: [
                              Align(
                                alignment: Alignment.centerLeft,
                                child: SelectableText(row.actions.join(', ')),
                              ),
                            ],
                          ),
                    ],
                  ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
            ],
          ),
        ),
      );
    } catch (error) {
      if (sameAccount()) {
        setState(
          () => hostMessage = error is GatewayFailure
              ? error.message
              : 'Reopen the paired host check.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          if (!sameAccount()) hostMessage = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      if (widget.reviewed.hostSendingManagementAvailable)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Host sending access'),
          trailing: const Icon(Icons.chevron_right),
          onTap: busy || !current
              ? null
              : () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => HostSendingPage(
                      controller: widget.controller,
                      reviewed: widget.reviewed,
                    ),
                  ),
                ),
        ),
      if (widget.reviewed.hostSendingManagementAvailable)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Messaging projects'),
          trailing: const Icon(Icons.chevron_right),
          onTap: busy || !current
              ? null
              : () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => MessagingProjectsPage(
                      controller: widget.controller,
                      reviewed: widget.reviewed,
                    ),
                  ),
                ),
        ),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Review Station servers'),
        subtitle: message == null ? null : Text(message!),
        trailing: const Icon(Icons.chevron_right),
        onTap: busy ? null : review,
      ),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Check paired hosts'),
        subtitle: hostMessage == null ? null : Text(hostMessage!),
        trailing: const Icon(Icons.chevron_right),
        onTap: busy ? null : checkHosts,
      ),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Review device processes'),
        trailing: const Icon(Icons.chevron_right),
        onTap: busy || !current
            ? null
            : () {
                final page = MemberProcessesPage(
                  controller: widget.controller,
                  reviewed: widget.reviewed,
                );
                Navigator.of(context)
                    .push(MaterialPageRoute<void>(builder: (_) => page));
              },
      ),
    ],
  );
}
