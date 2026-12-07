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

  Future<void> load({bool authorize = false}) async {
    if (busy || !current || !widget.controller.foreground) return;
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
      if (mounted && current) {
        records = result;
        needsConsent = result == null;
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
                            title: const Text('Expires'),
                            subtitle: Text(
                              MaterialLocalizations.of(context)
                                  .formatFullDate(record.expiresAt.toLocal()),
                            ),
                          ),
                          ListTile(
                            title: const Text('Integration ID'),
                            subtitle: SelectableText(record.id),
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
