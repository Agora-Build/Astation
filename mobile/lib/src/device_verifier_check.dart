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

class _DeviceVerifierScreenState extends State<DeviceVerifierScreen> {
  static const retryAfter = Duration(seconds: 4);
  static const paused = 'Paused while Astation is in the background.';

  /// The native run answering now; null while opening, paused or closed.
  DeviceVerifierCheck? run;

  /// The last opened run, kept on screen while the check reopens.
  DeviceVerifierCheck? shown;
  Timer? timer;
  bool stopped = false;
  bool suspended = false;

  // Bumped whenever the native run ends, so its late replies are dropped.
  int attempt = 0;
  String status = 'Opening the signed device list…';
  String get owner => widget.reviewed.account!.id;
  AstationGateway get gateway => widget.controller.gateway;

  /// Only a definite change ends the check. A blank device ID or unavailable
  /// access means the list is reloading (after an unlock or a failed refresh);
  /// each reopen checks the native member again.
  bool get sameContext {
    final state = widget.controller.snapshot;
    if (state == null ||
        state.context != widget.reviewed.context ||
        state.account?.id != owner) {
      return false;
    }
    return (state.deviceId.isEmpty ||
            state.deviceId == widget.reviewed.deviceId) &&
        (state.enrolled || state.access == DeviceAccess.unavailable);
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(sync);
    if (widget.controller.foreground) {
      unawaited(open());
    } else {
      suspended = true;
      status = paused;
    }
  }

  /// Leaving the foreground ends the native run; coming back reopens it.
  void sync() {
    if (stopped || !mounted) return;
    if (!sameContext) {
      close('The device or account changed. Reopen this check from Account.');
    } else if (!widget.controller.foreground) {
      if (suspended) return;
      suspended = true;
      endRun();
      setState(() => status = paused);
    } else if (suspended) {
      suspended = false;
      setState(() => status = 'Reopening the check…');
      unawaited(open());
    }
  }

  Future<void> open() async {
    final mine = ++attempt;
    try {
      final session = await gateway.beginVerifierCheck(
        widget.reviewed.context,
        owner,
      );
      if (mine != attempt ||
          !mounted ||
          session.member != widget.reviewed.deviceId) {
        unawaited(
          gateway.endVerifierCheck(session.id).catchError((Object _) {}),
        );
        if (mine == attempt && mounted) {
          close('The device changed. Reopen this check from Account.');
        }
        return;
      }
      setState(() {
        run = shown = session;
        status = 'Waiting for a manager request.';
      });
      await poll(session, mine);
    } catch (error) {
      if (mine != attempt || !mounted) return;
      if (error is GatewayFailure && error.code == 'verifier_unavailable') {
        setState(() => status = '${error.message} Retrying…');
        timer = Timer(retryAfter, () {
          if (mine == attempt) unawaited(open());
        });
        return;
      }
      close(
        error is GatewayFailure
            ? error.message
            : 'Could not open the compatibility check.',
      );
    }
  }

  Future<void> poll(DeviceVerifierCheck session, int mine) async {
    if (mine != attempt) return;
    try {
      final count = await gateway.pollVerifierCheck(
        widget.reviewed.context,
        owner,
        session.id,
      );
      if (mine != attempt || !mounted) return;
      setState(
        () => status = count == 0
            ? 'Waiting for a manager request.'
            : 'Answered $count compatibility ${count == 1 ? "request" : "requests"}.',
      );
    } catch (error) {
      if (mine != attempt || !mounted) return;
      if (error is GatewayFailure && error.code == 'context_changed') {
        close(error.message);
        return;
      }
      setState(
        () => status =
            '${error is GatewayFailure ? error.message : 'The check failed.'} Retrying…',
      );
    }
    if (mine == attempt) {
      timer = Timer(retryAfter, () => unawaited(poll(session, mine)));
    }
  }

  void endRun() {
    attempt++;
    timer?.cancel();
    final id = run?.id;
    if (id != null) {
      unawaited(gateway.endVerifierCheck(id).catchError((Object _) {}));
    }
    run = null;
  }

  void close(String message) {
    stopped = true;
    endRun();
    if (mounted) {
      setState(() {
        shown = null;
        status = message;
      });
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(sync);
    stopped = true;
    endRun();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = shown;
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
