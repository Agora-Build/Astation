import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'reveal.dart';
import 'talk.dart';
import 'theme.dart';

/// A manager phone's offer of manager access to [device], made as the Mac
/// makes one: the device accepts on its own screen, then this phone adds the
/// role. With [offering] set the offer is made on opening; otherwise the open
/// offer is shown again and finished if it was accepted.
class ManagerOfferScreen extends StatefulWidget {
  const ManagerOfferScreen({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.device,
    this.offering,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;
  final String device;
  final TrustedDevice? offering;

  @override
  State<ManagerOfferScreen> createState() => _ManagerOfferScreenState();
}

class _ManagerOfferScreenState extends State<ManagerOfferScreen> {
  static const checkEvery = Duration(seconds: 3);

  ManagerOfferProgress? progress;
  String? problem;
  bool working = false;
  bool paused = false;
  bool closed = false;
  Timer? timer;

  // Bumped when a check is superseded, so its late reply is dropped.
  int attempt = 0;

  String get owner => widget.reviewed.account!.id;
  AstationGateway get gateway => widget.controller.gateway;
  bool get waiting => progress?.state == ManagerOfferState.waiting;

  bool get sameContext {
    final state = widget.controller.snapshot;
    return state != null &&
        state.context == widget.reviewed.context &&
        state.account?.id == owner &&
        state.deviceId == widget.reviewed.deviceId;
  }

  @override
  void initState() {
    super.initState();
    widget.controller.offerPageOpened();
    widget.controller.addListener(sync);
    if (widget.offering != null) {
      unawaited(offer(widget.offering!));
    } else {
      unawaited(check());
    }
  }

  /// Checks pause while the app is away and resume when it's back.
  void sync() {
    if (closed || !mounted) return;
    if (!sameContext) {
      close(
        'The account changed. Open Account again to review manager access.',
      );
    } else if (!widget.controller.foreground) {
      if (paused) return;
      timer?.cancel();
      attempt++;
      setState(() => paused = true);
    } else if (paused) {
      setState(() => paused = false);
      if (waiting || progress == null) unawaited(check());
    }
  }

  Future<void> offer(TrustedDevice device) async {
    final mine = ++attempt;
    setState(() => working = true);
    try {
      final result = await gateway.offerManagerAccess(
        widget.reviewed.context,
        owner,
        device,
      );
      if (mine == attempt && mounted) show(result);
    } catch (error) {
      if (mine != attempt || !mounted) return;
      // A lost reply can leave the offer saved, and maybe sent: if so, show it.
      if (error is! GatewayFailure || error.code != 'context_changed') {
        try {
          final saved = await gateway.checkManagerOffer(
            widget.reviewed.context,
            owner,
          );
          if (mine != attempt || !mounted) return;
          if (saved.state != ManagerOfferState.none) return show(saved);
        } catch (_) {
          if (mine != attempt || !mounted) return;
          // Station may hold it: keep checking, as a reopened offer does.
          progress = null;
          return fail(error);
        }
      }
      fail(error, ended: true);
    }
  }

  Future<void> check({bool withdraw = false}) async {
    timer?.cancel();
    final mine = ++attempt;
    setState(() => working = true);
    try {
      final result = withdraw
          ? await gateway.withdrawManagerOffer(widget.reviewed.context, owner)
          : await gateway.checkManagerOffer(widget.reviewed.context, owner);
      if (mine == attempt && mounted) show(result);
    } catch (error) {
      if (mine == attempt && mounted) fail(error);
    }
  }

  void show(ManagerOfferProgress result) {
    setState(() {
      working = false;
      problem = null;
      progress = result;
    });
    schedule();
  }

  /// A failed step keeps what was shown and tries again while the offer waits.
  void fail(Object error, {bool ended = false}) {
    final message = error is GatewayFailure
        ? error.message
        : 'The connection changed. Try again.';
    if (error is GatewayFailure && error.code == 'context_changed') {
      close(message);
      return;
    }
    setState(() {
      working = false;
      problem = message;
    });
    if (!ended) schedule();
  }

  void schedule() {
    timer?.cancel();
    // Also while the first check hasn't answered, so a reopened offer recovers.
    if (closed || paused || !(waiting || progress == null)) return;
    if (!widget.controller.foreground) return;
    final mine = attempt;
    timer = Timer(checkEvery, () {
      if (mine == attempt && mounted) unawaited(check());
    });
  }

  void close(String message) {
    closed = true;
    timer?.cancel();
    attempt++;
    if (mounted) {
      setState(() {
        working = false;
        problem = message;
      });
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(sync);
    widget.controller.offerPageClosed();
    closed = true;
    timer?.cancel();
    attempt++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final device = progress?.device ?? widget.device;
    final result = progress;
    // An offer that never started shows why in place of the steps.
    final unsent = result == null && widget.offering != null && !working;
    final (String title, String detail) = switch (result?.state) {
      null when unsent => (
        'Offer not sent',
        problem ?? 'Make the offer again from Devices and Security.',
      ),
      null => (
        widget.offering != null ? 'Offering manager access' : 'Checking…',
        widget.offering != null
            ? 'Confirm on this phone to offer manager access to $device.'
            : 'Checking the offer to $device.',
      ),
      ManagerOfferState.none => (
        'No open offer',
        'This phone has no manager offer waiting.',
      ),
      ManagerOfferState.waiting => (
        'Waiting for $device',
        'On that device, open Account > Devices and Security and accept. The offer '
            'expires at ${clockTime(context, result!.expires!)}. '
            "Keep this screen open until it's done.",
      ),
      ManagerOfferState.added => (
        'Manager added',
        '$device can now manage this account. On that device, open Account '
            'to finish setup.',
      ),
      ManagerOfferState.declined => (
        'Offer declined',
        '$device declined the offer.',
      ),
      ManagerOfferState.withdrawn => (
        'Offer withdrawn',
        "The device can't accept it anymore.",
      ),
      ManagerOfferState.expired => (
        'Offer expired',
        'Make a new offer if you still want $device to manage this account.',
      ),
      ManagerOfferState.changed => (
        'Device list changed',
        'The device list changed before $device became a manager. Make a new '
            'offer.',
      ),
    };
    final notes = [
      ?result?.notice,
      if (paused && waiting) 'Paused while Astation is in the background.',
      if (!unsent) ?problem,
    ];
    return Scaffold(
      appBar: AppBar(title: const Text('Manager access')),
      bottomNavigationBar: SafeArea(child: TalkPill(widget.controller)),
      body: SafeArea(
        child: RevealNewContent(
          child: ListView(
            padding: const EdgeInsets.all(22),
            children: [
              Text(
                title,
                key: const ValueKey('manager-offer-title'),
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 12),
              Text(detail),
              for (final note in notes) ...[
                const SizedBox(height: 12),
                Text(note, style: const TextStyle(color: AppColors.muted)),
              ],
              const SizedBox(height: 22),
              if (waiting && !closed)
                OutlinedButton(
                  key: const ValueKey('withdraw-manager-offer'),
                  onPressed: working || paused
                      ? null
                      : () => unawaited(check(withdraw: true)),
                  child: const Text('Withdraw offer'),
                )
              else if (!working || closed)
                FilledButton(
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: const Text('Done'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
