import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';

class IntegrationsPage extends StatefulWidget {
  const IntegrationsPage({
    super.key,
    required this.controller,
    required this.reviewed,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;

  @override
  State<IntegrationsPage> createState() => _IntegrationsPageState();
}

class _IntegrationsPageState extends State<IntegrationsPage> {
  List<PhoneIntegration>? records;
  String? error;
  bool busy = false;
  bool needsConsent = false;
  int? removalOperation;
  Timer? grantExpiry;

  bool get current {
    final state = widget.controller.snapshot;
    final original = widget.reviewed;
    return state != null &&
        state.enrolled &&
        state.managesDeviceList &&
        state.integrationReviewAvailable &&
        state.context == original.context &&
        state.account?.id == original.account?.id &&
        state.deviceId == original.deviceId &&
        state.station == original.station &&
        state.deviceListGenesis == original.deviceListGenesis;
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    grantExpiry?.cancel();
    final id = removalOperation;
    if (id != null) {
      unawaited(
        widget.controller.gateway.cancelHostSendingChange(
          widget.reviewed.context,
          id,
        ),
      );
    }
    super.dispose();
  }

  void scheduleGrantExpiry() {
    grantExpiry?.cancel();
    final now = DateTime.now();
    final expirations =
        records
            ?.map((record) => record.approvedAccess?.expires)
            .whereType<DateTime>()
            .where((date) => date.isAfter(now))
            .toList() ??
        [];
    if (expirations.isEmpty) return;
    expirations.sort();
    grantExpiry = Timer(expirations.first.difference(now), () {
      if (!mounted) return;
      setState(scheduleGrantExpiry);
    });
  }

  Future<void> remove(
    PhoneIntegration record,
    IntegrationRemoval removal,
  ) async {
    if (!current || !widget.controller.foreground || busy) return;
    final latest = widget.controller.snapshot!;
    if (latest.deviceListHead != removal.head) {
      await load();
      if (mounted && current && error == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'The device list changed. Review the updated access.',
            ),
          ),
        );
      }
      return;
    }
    final id = nextHostSendingOperation();
    setState(() {
      busy = true;
      error = null;
      removalOperation = id;
    });
    try {
      await widget.controller.gateway.removeRevokedIntegration(
        latest,
        record.id,
        removal,
        id,
      );
      if (!mounted || !current) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Removed ${record.name} from this device list.'),
        ),
      );
    } catch (failure) {
      if (mounted && current) {
        error = failure is GatewayFailure
            ? failure.message
            : 'Refresh integrations to check the removal.';
      }
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          removalOperation = null;
        });
      }
    }
    if (mounted && current && error == null) await load();
  }

  Future<void> load({bool authorize = false}) async {
    if (busy || !current || !widget.controller.foreground) return;
    grantExpiry?.cancel();
    setState(() {
      busy = true;
      error = null;
      records = null;
    });
    final original = widget.reviewed;
    try {
      final result = await widget.controller.gateway.reviewIntegrations(
        original.context,
        original.account!.id,
        original.deviceListGenesis!,
        authorize: authorize,
      );
      bool headChanged() =>
          result?.any((record) {
            final head = record.removal?.head ?? record.approvedAccess?.head;
            return head != null &&
                head != widget.controller.snapshot?.deviceListHead;
          }) ??
          false;
      if (mounted && current && headChanged()) {
        await widget.controller.refresh();
        if (headChanged()) {
          throw const GatewayFailure(
            'context_changed',
            'The device list changed. Refresh integrations to review the latest access.',
          );
        }
      }
      if (mounted && current) {
        records = result;
        needsConsent = result == null;
        scheduleGrantExpiry();
      }
    } catch (failure) {
      if (mounted && current) {
        error = failure is GatewayFailure
            ? failure.message
            : 'Could not read integrations. Try again.';
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final visible = current && widget.controller.foreground;
      return Scaffold(
        appBar: AppBar(
          title: const Text('Integrations'),
          actions: [
            if (visible && !busy && !needsConsent)
              IconButton(
                onPressed: load,
                tooltip: 'Refresh integrations',
                icon: const Icon(Icons.refresh),
              ),
          ],
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              if (!current)
                const Text(
                  'Account or manager access changed. Reopen integrations.',
                )
              else if (visible) ...[
                SelectableText(widget.reviewed.station),
                const SizedBox(height: 16),
                if (busy)
                  const LinearProgressIndicator()
                else ...[
                  if (error != null) Text(error!),
                  if (needsConsent) ...[
                    const Text(
                      'Allow Astation to read and approve your integrations in Agora.Build Portal and connect to this Station.',
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: () => load(authorize: true),
                      child: const Text('Continue to Agora.Build'),
                    ),
                  ] else if (error != null)
                    TextButton(onPressed: load, child: const Text('Try again'))
                  else if (records?.isEmpty == true)
                    const Text('No integrations on this Station.')
                  else
                    for (final record in records ?? const <PhoneIntegration>[])
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: Text(record.name),
                        subtitle: Text(record.state.replaceAll('_', ' ')),
                        children: [
                          ListTile(
                            title: const Text('Requested access'),
                            subtitle: Text(record.scopes.join(', ')),
                          ),
                          ListTile(
                            title: const Text('Integration expires'),
                            subtitle: Text(
                              MaterialLocalizations.of(context)
                                  .formatFullDate(record.expiresAt.toLocal()),
                            ),
                          ),
                          ListTile(
                            title: const Text('Integration ID'),
                            subtitle: SelectableText(record.id),
                          ),
                          if (record.approvedAccess case final grant?
                              when grant.head ==
                                      widget
                                          .controller
                                          .snapshot
                                          ?.deviceListHead &&
                                  grant.expires.isAfter(DateTime.now()))
                            _ApprovedAccessDetails(grant)
                          else if (const {
                            'ready',
                            'provisioning',
                            'waiting_for_host',
                          }.contains(record.state))
                            const ListTile(
                              title: Text(
                                'No current access verified on this device list.',
                              ),
                            ),
                          if (record.removal case final removal?) ...[
                            ListTile(
                              title: const Text('Service on this device list'),
                              subtitle: SelectableText(
                                '${removal.service}\n${removal.fingerprint}',
                              ),
                            ),
                            TextButton(
                              onPressed: () => remove(record, removal),
                              child: const Text('Remove revoked access'),
                            ),
                          ],
                          if (record.removalComplete)
                            const ListTile(
                              leading: Icon(Icons.check),
                              title: Text(
                                'Access removed from this device list',
                              ),
                            ),
                          if (record.pendingApproval != null ||
                              (record.canReview &&
                                  record.expiresAt.isAfter(DateTime.now())))
                            TextButton(
                              onPressed: () async {
                                final state = widget.controller.snapshot;
                                if (!current || state?.deviceListHead == null) {
                                  return;
                                }
                                await Navigator.of(context).push<void>(
                                  MaterialPageRoute(
                                    builder: (_) => _IntegrationAccessPage(
                                      controller: widget.controller,
                                      reviewed: state!,
                                      record: record,
                                    ),
                                  ),
                                );
                                if (mounted && current) await load();
                              },
                              child: Text(
                                record.pendingApproval == null
                                    ? 'Review access'
                                    : 'Continue saved approval',
                              ),
                            ),
                        ],
                      ),
                ],
              ],
            ],
          ),
        ),
      );
    },
  );
}

class _ApprovedAccessDetails extends StatelessWidget {
  const _ApprovedAccessDetails(this.grant);
  final ApprovedIntegrationAccess grant;

  @override
  Widget build(BuildContext context) {
    final dates = MaterialLocalizations.of(context);
    final local = grant.expires.toLocal();
    return Column(
      children: [
        for (final (label, value) in [
          ('Approved operations', grant.operations.join(', ')),
          ('Atem hosts', grant.hosts.join('\n')),
          (
            'Sessions',
            grant.sessions.isEmpty
                ? 'All on approved hosts'
                : grant.sessions.join('\n'),
          ),
          (
            'Projects',
            grant.projects.isEmpty
                ? 'All on approved hosts'
                : grant.projects.join('\n'),
          ),
          (
            'Device-list access expires',
            '${dates.formatFullDate(local)} · ${dates.formatTimeOfDay(TimeOfDay.fromDateTime(local))}',
          ),
        ])
          ListTile(title: Text(label), subtitle: SelectableText(value)),
      ],
    );
  }
}

class _IntegrationAccessPage extends StatefulWidget {
  const _IntegrationAccessPage({
    required this.controller,
    required this.reviewed,
    required this.record,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;
  final PhoneIntegration record;

  @override
  State<_IntegrationAccessPage> createState() => _IntegrationAccessPageState();
}

class _IntegrationAccessPageState extends State<_IntegrationAccessPage> {
  final hosts = <String>{};
  final sessions = TextEditingController();
  final projects = TextEditingController();
  bool marks = false, busy = false, retired = false;
  String? error;
  IntegrationAccessReview? review;
  int? approvalOperation;

  bool get current {
    final state = widget.controller.snapshot;
    final original = widget.reviewed;
    return widget.controller.foreground &&
        state != null &&
        state.enrolled &&
        state.managesDeviceList &&
        state.context == original.context &&
        state.account?.id == original.account?.id &&
        state.deviceId == original.deviceId &&
        state.station == original.station &&
        state.deviceListGenesis == original.deviceListGenesis &&
        state.deviceListHead == original.deviceListHead;
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(onContextChange);
  }

  void onContextChange() {
    if (approvalOperation == null && !current && !retired) {
      setState(() {
        retired = true;
        review = null;
      });
    }
  }

  @override
  void dispose() {
    final id = approvalOperation;
    if (id != null) {
      unawaited(
        widget.controller.gateway.cancelHostSendingChange(
          widget.reviewed.context,
          id,
        ),
      );
    }
    widget.controller.removeListener(onContextChange);
    sessions.dispose();
    projects.dispose();
    super.dispose();
  }

  Future<void> approve(String approval, {required bool resume}) async {
    if (!current || busy || retired) return;
    final id = nextHostSendingOperation();
    setState(() {
      busy = true;
      error = null;
      approvalOperation = id;
    });
    try {
      await widget.controller.gateway.approveIntegrationAccess(
        widget.reviewed,
        widget.record.id,
        approval,
        id,
        resume: resume,
      );
      if (!mounted) return;
      final latest = widget.controller.snapshot;
      if (latest?.context == widget.reviewed.context &&
          latest?.account?.id == widget.reviewed.account?.id) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Portal confirmed the integration approval.'),
          ),
        );
      }
      Navigator.of(context).pop();
    } catch (failure) {
      if (mounted) {
        setState(
          () => error = failure is GatewayFailure
              ? failure.message
              : 'Reopen integrations to check the saved approval.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          approvalOperation = null;
          busy = false;
          retired = retired || !current;
        });
      }
    }
  }

  List<String> restriction(String value) =>
      value
          .split(RegExp(r'[,\s]+'))
          .where((item) => item.isNotEmpty)
          .toSet()
          .toList()
        ..sort();

  Future<void> prepare() async {
    if (busy || retired || !current || hosts.isEmpty) return;
    FocusScope.of(context).unfocus();
    final picked = hosts.toList()..sort();
    final selectedSessions = restriction(sessions.text),
        selectedProjects = restriction(projects.text);
    if (picked.length > 64 ||
        selectedSessions.length > 64 ||
        selectedProjects.length > 64) {
      setState(
        () => error = 'Choose up to 64 hosts, sessions or projects per list.',
      );
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final candidate = await widget.controller.gateway.reviewIntegrationAccess(
        widget.reviewed,
        widget.record.id,
        hosts: picked,
        sessions: selectedSessions,
        projects: selectedProjects,
        markTasks: marks,
      );
      if (!mounted || retired || !current) return;
      if (candidate.integration != widget.record.id ||
          candidate.head != widget.reviewed.deviceListHead ||
          !candidate.expires.isAfter(DateTime.now())) {
        throw const GatewayFailure(
          'changed',
          'The access request changed. Reopen integrations.',
        );
      }
      setState(() => review = candidate);
    } catch (failure) {
      if (mounted && !retired) {
        setState(
          () => error = failure is GatewayFailure
              ? failure.message
              : 'Could not verify this access request.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = review;
    final available = widget.reviewed.hosts.where(
      (host) => host.trustGeneration != null,
    );
    final local = result?.expires.toLocal();
    final dates = MaterialLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Review access')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            if (approvalOperation != null)
              const LinearProgressIndicator()
            else if (retired || !current)
              const Text(
                'Reopen integrations to review the current account and device list.',
              )
            else ...[
              Text(
                result?.name ?? widget.record.name,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              SelectableText(widget.reviewed.station),
              const SizedBox(height: 20),
              if (widget.record.pendingApproval case final saved?) ...[
                const Text(
                  'Continue delivery of the grant already signed on this phone.',
                ),
                if (error != null) Text(error!),
                FilledButton(
                  onPressed: busy ? null : () => approve(saved, resume: true),
                  child: const Text('Finish approval'),
                ),
              ] else if (result == null) ...[
                Text(
                  'Allowed Atem hosts',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                if (available.isEmpty)
                  const Text('Pair an Atem host to review access.'),
                for (final host in available)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(host.displayName),
                    value: hosts.contains(host.id),
                    onChanged: busy
                        ? null
                        : (on) => setState(() {
                            if (on == true) {
                              hosts.add(host.id);
                            } else {
                              hosts.remove(host.id);
                            }
                          }),
                  ),
                TextField(
                  controller: sessions,
                  enabled: !busy,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'Allowed session IDs',
                    helperText:
                        'Leave empty for all sessions on the selected hosts.',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: projects,
                  enabled: !busy,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'Allowed project hashes',
                    helperText:
                        'Leave empty for all projects on the selected hosts.',
                  ),
                ),
                if (widget.record.scopes.contains('agent.prompt'))
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Allow annotated mark tasks'),
                    subtitle: const Text(
                      'Send annotated screenshots to agents on the selected hosts.',
                    ),
                    value: marks,
                    onChanged: busy
                        ? null
                        : (on) => setState(() => marks = on == true),
                  ),
                const SizedBox(height: 16),
                if (error != null) Text(error!),
                if (busy)
                  const LinearProgressIndicator()
                else
                  FilledButton(
                    onPressed: hosts.isEmpty ? null : prepare,
                    child: const Text('Review proposed access'),
                  ),
              ] else ...[
                const Text(
                  'The Station operator can read and process agent content allowed by these permissions.',
                ),
                for (final (label, value) in [
                  ('Operations', result.operations.join(', ')),
                  ('Atem hosts', result.hosts.join('\n')),
                  (
                    'Sessions',
                    result.sessions.isEmpty
                        ? 'All on selected hosts'
                        : result.sessions.join('\n'),
                  ),
                  (
                    'Projects',
                    result.projects.isEmpty
                        ? 'All on selected hosts'
                        : result.projects.join('\n'),
                  ),
                  (
                    'Expires',
                    '${dates.formatFullDate(local!)} · ${dates.formatTimeOfDay(TimeOfDay.fromDateTime(local))}',
                  ),
                  ('Service', result.service),
                  ('Key fingerprint (SHA-256)', result.fingerprint),
                ])
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(label),
                    subtitle: SelectableText(value),
                  ),
                if (result.approvalId case final id?) ...[
                  if (error != null) Text(error!),
                  FilledButton(
                    onPressed: busy ? null : () => approve(id, resume: false),
                    child: const Text('Approve on this phone'),
                  ),
                ] else
                  const Text('Access is pending a manager signature.'),
                TextButton(
                  onPressed: () => setState(() => review = null),
                  child: const Text('Edit access'),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
