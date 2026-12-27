import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'reveal.dart';

/// What a page says while this phone hasn't been allowed to use
/// Agora.Build's Portal, over its [continueToPortal] button.
const portalConsent =
    'Allow Astation to read and approve your integrations, to read your Agora projects and their certificates in Agora.Build Portal, and to connect to this Station.';
const continueToPortal = 'Continue to Agora.Build';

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
  IntegrationOverview? overview;
  String? error;
  bool busy = false;
  bool needsConsent = false;
  int? removalOperation;
  Timer? grantExpiry;
  final expandedIntegrations = <String>{};
  String? get expandedIntegration => expandedIntegrations.lastOrNull;
  String? cleanupNotice;
  String? cleanupHead;
  int cleanupGeneration = 0;
  Timer? cleanupTimer;
  Future<void> lastCleanupRead = Future.value();
  bool wasForeground = true;
  final confirmedCleanup = <PhoneIntegration, IntegrationCleanup>{};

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
    widget.controller.addListener(checkCleanupContext);
    load();
  }

  @override
  void dispose() {
    widget.controller.removeListener(checkCleanupContext);
    stopCleanup();
    grantExpiry?.cancel();
    final id = removalOperation;
    if (id != null) {
      unawaited(
        widget.controller.gateway.cancelIntegrationChange(
          widget.reviewed.context,
          id,
        ),
      );
    }
    super.dispose();
  }

  void stopCleanup() {
    cleanupGeneration++;
    cleanupTimer?.cancel();
    cleanupHead = null;
    cleanupNotice = null;
  }

  void checkCleanupContext() {
    final foreground = widget.controller.foreground;
    final resumed = !wasForeground && foreground;
    wasForeground = foreground;
    if (cleanupHead != null &&
        (!current ||
            !foreground ||
            widget.controller.snapshot?.deviceListHead != cleanupHead)) {
      stopCleanup();
    } else if (resumed && current && !busy) {
      followCleanup();
    }
  }

  void followCleanup() {
    stopCleanup();
    final record = overview?.records
        .where((row) => row.id == expandedIntegration)
        .firstOrNull;
    if (record == null ||
        record.state != 'revoking' ||
        confirmedCleanup.containsKey(record) ||
        record.removedServiceKey == null ||
        record.changeHead == null ||
        record.changeHead != widget.controller.snapshot?.deviceListHead) {
      return;
    }
    cleanupHead = record.changeHead;
    final generation = cleanupGeneration;
    bool watching() =>
        mounted &&
        generation == cleanupGeneration &&
        current &&
        widget.controller.foreground &&
        !busy &&
        widget.controller.snapshot?.deviceListHead == record.changeHead &&
        ModalRoute.of(context)?.isCurrent == true;
    const delays = [1, 2, 4, 8, 15, 30, 30, 30];
    void schedule(int attempt) {
      cleanupTimer = Timer(Duration(seconds: delays[attempt]), () {
        // Rapid selection changes share one outstanding Portal read.
        lastCleanupRead = lastCleanupRead.then((_) async {
          if (!watching()) return;
          try {
            final status = await widget.controller.gateway
                .readIntegrationRevocation(widget.reviewed, record);
            if (!watching()) return;
            if (status != IntegrationCleanup.revoking) {
              setState(() {
                confirmedCleanup[record] = status;
                stopCleanup();
              });
            } else if (attempt + 1 < delays.length) {
              schedule(attempt + 1);
            } else {
              setState(
                () => cleanupNotice = 'Station cleanup is still pending. Refresh integrations to check again.',
              );
            }
          } on Exception catch (error) {
            if (!watching()) return;
            if (error is GatewayFailure &&
                error.code == 'portal_unavailable' &&
                attempt + 1 < delays.length) {
              schedule(attempt + 1);
            } else {
              setState(
                () => cleanupNotice = 'Could not confirm Station cleanup. Refresh integrations to check again.',
              );
            }
          }
        });
      });
    }

    schedule(0);
  }

  void scheduleGrantExpiry() {
    grantExpiry?.cancel();
    final now = DateTime.now();
    final expirations =
        overview?.records
            .map((record) => record.approvedAccess?.expires)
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
    final id = nextIntegrationOperation();
    setState(() {
      busy = true;
      error = null;
      removalOperation = id;
      stopCleanup();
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
      stopCleanup();
      confirmedCleanup.clear();
      overview = null;
      needsConsent = false;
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
          result?.records.any((record) {
            final head =
                record.changeHead ??
                record.removal?.head ??
                record.approvedAccess?.head;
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
        overview = result;
        needsConsent = result == null;
        scheduleGrantExpiry();
      }
    } catch (failure) {
      if (mounted && current) {
        needsConsent =
            failure is GatewayFailure &&
            failure.code == 'integration_access_unavailable';
        error = failure is GatewayFailure
            ? failure.message
            : 'Could not read integrations. Try again.';
      }
    } finally {
      if (mounted) {
        setState(() => busy = false);
        if (current && widget.controller.foreground) followCleanup();
      }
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
          child: RevealNewContent(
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
                      const Text(portalConsent),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: () => load(authorize: true),
                        child: const Text(continueToPortal),
                      ),
                    ] else if (error != null)
                      TextButton(
                        onPressed: load,
                        child: const Text('Try again'),
                      )
                    else if (overview?.records.isEmpty == true)
                      const Text('No integrations on this Station.')
                    else
                      for (final record
                          in overview?.records ?? const <PhoneIntegration>[])
                        ExpansionTile(
                          key: ValueKey(record.id),
                          initiallyExpanded: expandedIntegrations.contains(
                            record.id,
                          ),
                          onExpansionChanged: (open) {
                            final previous = expandedIntegration;
                            setState(() {
                              if (open) {
                                expandedIntegrations.add(record.id);
                              } else {
                                expandedIntegrations.remove(record.id);
                              }
                              if (previous != expandedIntegration) {
                                followCleanup();
                              }
                            });
                          },
                          tilePadding: EdgeInsets.zero,
                          title: Text(record.name),
                          subtitle: Text(statusLabel(record)),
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
                                title: const Text(
                                  'Service on this device list',
                                ),
                                subtitle: SelectableText(
                                  '${removal.service}\n${removal.fingerprint}',
                                ),
                              ),
                              TextButton(
                                onPressed: () => remove(record, removal),
                                child: const Text('Remove revoked access'),
                              ),
                            ],
                            if (record.removalComplete &&
                                record.changeHead ==
                                    widget.controller.snapshot?.deviceListHead)
                              ListTile(
                                leading: const Icon(Icons.check),
                                title: const Text(
                                  'Access removed from this device list',
                                ),
                                subtitle:
                                    expandedIntegration == record.id &&
                                        cleanupNotice != null
                                    ? Text(cleanupNotice!)
                                    : null,
                              )
                            else if (record.removalComplete)
                              const ListTile(
                                title: Text(
                                  'Device list changed. Refresh integrations to check removal.',
                                ),
                              ),
                            for (final change in changesFor(record))
                              TextButton(
                                onPressed: () async {
                                  final state = widget.controller.snapshot;
                                  if (!current ||
                                      state?.deviceListHead == null) {
                                    return;
                                  }
                                  stopCleanup();
                                  await Navigator.of(context).push<void>(
                                    MaterialPageRoute(
                                      builder: (_) => _IntegrationAccessPage(
                                        controller: widget.controller,
                                        reviewed: state!,
                                        record: record,
                                        change: change,
                                      ),
                                    ),
                                  );
                                  if (mounted && current) await load();
                                },
                                child: Text(
                                  record.pendingApproval == null
                                      ? change.label
                                      : change.enrolls
                                      ? 'Continue saved approval'
                                      : 'Finish signed change',
                                ),
                              ),
                          ],
                        ),
                    if (overview?.pendingElsewhere.isNotEmpty == true) ...[
                      const SizedBox(height: 16),
                      Text(
                        'Awaiting host confirmation',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const Text(
                        'These integrations were revoked at removed Stations.',
                      ),
                      for (final row in overview!.pendingElsewhere)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(row.name),
                          subtitle: SelectableText(row.station),
                        ),
                    ],
                  ],
                ],
              ],
            ),
          ),
        ),
      );
    },
  );

  String statusLabel(PhoneIntegration record) {
    if (record.changeHead == widget.controller.snapshot?.deviceListHead) {
      final confirmed = confirmedCleanup[record];
      if (confirmed != null) return confirmed.label;
    }
    if (record.pendingHostRevocation) {
      return IntegrationCleanup.awaitingHost.label;
    }
    if (record.stationRemoved) return IntegrationCleanup.stationRemoved.label;
    return record.state.replaceAll('_', ' ');
  }

  Iterable<IntegrationChange> changesFor(PhoneIntegration record) sync* {
    if (record.pendingApproval != null) {
      yield record.pendingChange;
      return;
    }
    final now = DateTime.now();
    if (!record.expiresAt.isAfter(now)) return;
    if (record.canReview) yield IntegrationChange.approve;
    if (record.changeHead != widget.controller.snapshot?.deviceListHead) return;
    if (record.canEnrollSDK) yield IntegrationChange.enrollSDK;
    if (record.canRenew) yield IntegrationChange.renew;
    final access = record.approvedAccess;
    if (access == null ||
        access.head != widget.controller.snapshot?.deviceListHead ||
        !access.expires.isAfter(now)) {
      return;
    }
    if (record.canRestrictSessions) yield IntegrationChange.restrictSessions;
  }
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
    required this.change,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;
  final PhoneIntegration record;
  final IntegrationChange change;

  @override
  State<_IntegrationAccessPage> createState() => _IntegrationAccessPageState();
}

class _IntegrationAccessPageState extends State<_IntegrationAccessPage> {
  final hosts = <String>{};
  final sessions = TextEditingController();
  final projects = TextEditingController();
  final publicKey = TextEditingController();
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
    if (widget.change == IntegrationChange.restrictSessions) {
      sessions.text = widget.record.approvedAccess?.sessions.join('\n') ?? '';
    }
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
        widget.controller.gateway.cancelIntegrationChange(
          widget.reviewed.context,
          id,
        ),
      );
    }
    widget.controller.removeListener(onContextChange);
    sessions.dispose();
    projects.dispose();
    publicKey.dispose();
    super.dispose();
  }

  Future<void> approve(String approval, {required bool resume}) async {
    if (!current || busy || retired) return;
    final id = nextIntegrationOperation();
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
          SnackBar(
            content: Text(
              widget.change.enrolls
                  ? 'Portal confirmed the integration approval.'
                  : 'The signed access change was recorded.',
            ),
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
    if (busy || retired || !current || !canPrepare) return;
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
        change: widget.change,
        sdkPublicKey: widget.change == IntegrationChange.enrollSDK
            ? publicKey.text.trim()
            : null,
        hosts: picked,
        sessions: selectedSessions,
        projects: selectedProjects,
        markTasks: marks,
      );
      if (!mounted || retired || !current) return;
      if (candidate.integration != widget.record.id ||
          candidate.change != widget.change ||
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

  bool get canPrepare {
    switch (widget.change) {
      case IntegrationChange.approve:
        return hosts.isNotEmpty;
      case IntegrationChange.enrollSDK:
        return hosts.isNotEmpty && publicKey.text.trim().isNotEmpty;
      case IntegrationChange.renew:
        return true;
      case IntegrationChange.restrictSessions:
        final selected = restriction(sessions.text);
        final previous = widget.record.approvedAccess!.sessions;
        return selected.isNotEmpty &&
            (previous.isEmpty ||
                (selected.length < previous.length &&
                    selected.every(previous.contains)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = review;
    final available = widget.reviewed.hosts.where(
      (host) => host.trustGeneration != null,
    );
    final dates = MaterialLocalizations.of(context);
    String dateTime(DateTime date) {
      final local = date.toLocal();
      return '${dates.formatFullDate(local)} · ${dates.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
    }

    return Scaffold(
      appBar: AppBar(title: Text(widget.change.label)),
      body: SafeArea(
        child: RevealNewContent(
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
                    child: Text(
                      widget.change.enrolls
                          ? 'Finish approval'
                          : 'Finish change',
                    ),
                  ),
                ] else if (result == null) ...[
                  if (widget.record.approvedAccess case final grant?
                      when widget.change == IntegrationChange.renew)
                    _ApprovedAccessDetails(grant),
                  if (widget.change == IntegrationChange.enrollSDK)
                    TextField(
                      controller: publicKey,
                      enabled: !busy,
                      autocorrect: false,
                      enableSuggestions: false,
                      minLines: 2,
                      maxLines: 4,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: 'SDK public signing key',
                        helperText:
                            'Paste the R9 public key JSON from the SDK holder.',
                      ),
                    ),
                  if (widget.change.enrolls) ...[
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
                  ],
                  if (widget.change != IntegrationChange.renew)
                    TextField(
                      controller: sessions,
                      onChanged: (_) => setState(() {}),
                      enabled: !busy,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        labelText:
                            widget.change == IntegrationChange.restrictSessions
                            ? 'Session IDs to keep'
                            : 'Allowed session IDs',
                        helperText:
                            widget.change == IntegrationChange.restrictSessions
                            ? 'Keep at least one session.'
                            : 'Leave empty for all sessions on the selected hosts.',
                      ),
                    ),
                  if (widget.change.enrolls) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: projects,
                      enabled: !busy,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: const InputDecoration(
                        labelText: 'Allowed project IDs',
                        helperText: 'Leave empty for all projects on the selected hosts.',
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
                  ],
                  const SizedBox(height: 16),
                  if (error != null) Text(error!),
                  if (busy)
                    const LinearProgressIndicator()
                  else
                    FilledButton(
                      onPressed: canPrepare ? prepare : null,
                      child: const Text('Review proposed access'),
                    ),
                ] else ...[
                  Text(
                    result.change == IntegrationChange.enrollSDK
                        ? 'Compare the SHA-256 fingerprint with the SDK holder before approving view access.'
                        : 'The Station operator can read and process agent content allowed by these permissions.',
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
                    if (result.previousExpiry case final previous?
                        when result.change == IntegrationChange.renew)
                      ('Previous expiration', dateTime(previous)),
                    ('Expires', dateTime(result.expires)),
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
      ),
    );
  }
}
