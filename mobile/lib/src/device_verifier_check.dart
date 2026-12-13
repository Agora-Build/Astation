import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'reveal.dart';

class DeviceVerifierScreen extends StatefulWidget {
  const DeviceVerifierScreen({
    super.key,
    required this.controller,
    required this.reviewed,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;

  @override
  State<DeviceVerifierScreen> createState() => _DeviceVerifierScreenState();
}

class _DeviceVerifierScreenState extends State<DeviceVerifierScreen>
    with WidgetsBindingObserver {
  DeviceVerifierCheck? run;
  Timer? timer;
  bool stopped = false;
  String status = 'Opening the signed device list...';
  String get owner => widget.reviewed.account!.id;
  AstationGateway get gateway => widget.controller.gateway;

  bool get current {
    if (!mounted || stopped) return false;
    final state = widget.controller.snapshot;
    return widget.controller.foreground &&
        state?.enrolled == true &&
        state?.context == widget.reviewed.context &&
        state?.account?.id == owner &&
        state?.deviceId == widget.reviewed.deviceId;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(checkContext);
    unawaited(open());
  }

  void checkContext() {
    if (!current && !stopped) {
      close('The device or account changed. Reopen this check from Account.');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && !stopped) {
      close('Reopen this check when the phone is unlocked.');
    }
  }

  Future<void> open() async {
    final native = gateway;
    try {
      final session = await native.beginVerifierCheck(
        widget.reviewed.context,
        owner,
      );
      if (!current || session.member != widget.reviewed.deviceId) {
        await native.endVerifierCheck(session.id);
        if (mounted && !stopped) {
          close('The device changed. Reopen this check from Account.');
        }
        return;
      }
      setState(() {
        run = session;
        status = 'Waiting for a manager request.';
      });
      await poll(session);
    } catch (error) {
      if (current) {
        close(
          error is GatewayFailure
              ? error.message
              : 'Could not open the compatibility check.',
        );
      }
    }
  }

  Future<void> poll(DeviceVerifierCheck session) async {
    if (!current || run != session) return;
    try {
      final count = await gateway.pollVerifierCheck(
        widget.reviewed.context,
        owner,
        session.id,
      );
      if (!current) return;
      setState(
        () => status = count == 0
            ? 'Waiting for a manager request.'
            : 'Answered $count compatibility ${count == 1 ? "request" : "requests"}.',
      );
    } catch (error) {
      if (!current) return;
      if (error is GatewayFailure && error.code == 'context_changed') {
        close(error.message);
        return;
      }
      setState(
        () => status = 'Station has not confirmed this check. Retrying...',
      );
    }
    if (current) {
      timer = Timer(const Duration(seconds: 4), () => unawaited(poll(session)));
    }
  }

  void retire() {
    stopped = true;
    timer?.cancel();
    final id = run?.id;
    if (id != null) {
      unawaited(gateway.endVerifierCheck(id).catchError((Object _) {}));
    }
    run = null;
  }

  void close(String message) {
    retire();
    if (mounted) setState(() => status = message);
  }

  @override
  void dispose() {
    widget.controller.removeListener(checkContext);
    WidgetsBinding.instance.removeObserver(this);
    retire();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = run;
    return Scaffold(
      appBar: AppBar(title: const Text('Device compatibility')),
      body: SafeArea(
        child: RevealNewContent(
          child: ListView(
            padding: const EdgeInsets.all(22),
            children: [
              if (session != null) ...[
                Text(
                  'Verifier version ${session.version}',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 12),
                const Text(
                  'Keep this screen open while a manager checks this phone. Match the slot and process ID on the managing device.',
                ),
                const SizedBox(height: 22),
                for (final value in [
                  ('Device', session.member),
                  ('Slot', session.slot),
                  ('Process ID', session.process),
                ])
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(value.$1),
                    subtitle: SelectableText(value.$2),
                  ),
                const SizedBox(height: 12),
              ],
              Text(status),
            ],
          ),
        ),
      ),
    );
  }
}
