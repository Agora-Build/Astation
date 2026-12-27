import 'dart:async';

import 'package:flutter/material.dart';

import 'account_project.dart';
import 'account_widgets.dart';
import 'agent_request.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'note.dart';
import 'scoped_item.dart';
import 'session_accesses.dart';
import 'theme.dart';

/// What agents on the account's hosts wait for, for the cards that show it.
class AgentRequests extends ChangeNotifier {
  AgentRequests(
    this.controller,
    this.reviewed, {
    this.sessions,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;
  final WorkspaceController controller;

  /// The manager's state the requests are read on.
  final WorkspaceSnapshot reviewed;

  /// Credentials' list of what agents have for one session, which an
  /// approval for this session adds to.
  final SessionAccesses? sessions;
  final DateTime Function() _now;

  List<AgentRequest> _open = const [];
  List<AccountProject> _projects = const [];
  bool _disposed = false;

  /// The requests answered here. A read begun before an answer still lists
  /// its request, and must not bring it back.
  final _closed = <String>{};

  /// The reads begun, so an older one's answer never replaces a newer one's.
  int _reads = 0;

  /// Still the manager and account the requests were read on.
  bool get _current => managesAccount(controller, reviewed);

  /// Oldest first, without those past their expiry. Only a manager sees
  /// them.
  List<AgentRequest> get open {
    if (!_current) return const [];
    final now = _now();
    return [
      for (final request in _open)
        if (!request.expired(now)) request,
    ];
  }

  /// The account's projects, which name a request's own.
  List<AccountProject> get projects => _projects;

  /// Every paired host's name by its ID.
  Map<String, String> get hosts {
    final paired = controller.snapshot?.hosts ?? const <HostSummary>[];
    return {for (final host in paired) host.id: hostTitle(host, paired)};
  }

  Future<void> read() async {
    if (!_current) return;
    final gateway = controller.gateway, account = reviewed.account!.id;
    final read = ++_reads;
    try {
      final open = await gateway.agentRequests(reviewed.context, account);
      final loaded = await gateway.accountProjects(reviewed.context, account);
      if (_disposed || read != _reads) return;
      _open = [
        for (final request in open)
          if (!_closed.contains(request.id)) request,
      ];
      _projects = loaded.projects;
      notifyListeners();
    } catch (_) {
      // A list that can't be read stays as it was.
    }
  }

  /// Approve where [answer] says, or deny. The request leaves the list once
  /// the host has the answer, or says it had ended. One past its expiry has
  /// ended, and nothing is written for it. An answer that didn't go throws,
  /// and the request stays. Once an approval for this session went, the list
  /// of those is read again.
  Future<AgentAnswerOutcome> answer(
    AgentRequest request,
    AgentAnswer answer,
    String? reason,
  ) async {
    _check();
    if (request.expired(_now())) {
      _close(request);
      return AgentAnswerOutcome.ended;
    }
    final outcome = await controller.gateway.answerAgentRequest(
      reviewed.context,
      reviewed.account!.id,
      request,
      answer,
      reason,
    );
    _close(request);
    if (answer == AgentAnswer.session &&
        outcome == AgentAnswerOutcome.recorded) {
      unawaited(sessions?.read());
    }
    return outcome;
  }

  /// A message to the chat of the agent that needs something.
  Future<void> reply(AgentRequest request, String text) async {
    _check();
    await controller.gateway.replyToAgentRequest(
      reviewed.context,
      reviewed.account!.id,
      request,
      text,
    );
    _close(request);
  }

  void _check() {
    if (!_current) {
      throw const GatewayFailure('context_changed', AgentRequestReview.stale);
    }
  }

  void _close(AgentRequest request) {
    _closed.add(request.id);
    if (_disposed) return;
    _open = [
      for (final row in _open)
        if (row.id != request.id) row,
    ];
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// One request, drawn as a card of the approvals deck: who asks, for what,
/// and why.
class AgentRequestCard extends StatelessWidget {
  const AgentRequestCard({
    super.key,
    required this.requests,
    required this.request,
    required this.onAddCredential,
    required this.onAddConnection,
    this.noteBelow,
  });
  final AgentRequests requests;
  final AgentRequest request;

  /// Open Add credential, and where a connection is added, for an agent that
  /// needs something.
  final VoidCallback onAddCredential, onAddConnection;

  /// The page's title, which notes show under.
  final GlobalKey? noteBelow;

  @override
  Widget build(BuildContext context) => QuietCard(
    color: const Color(0xFFFBF8EF),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              switch (request.kind) {
                AgentRequestKind.credential => Icons.key_outlined,
                AgentRequestKind.connection => Icons.power_outlined,
                AgentRequestKind.need => Icons.chat_bubble_outline,
              },
              size: 18,
              color: AppColors.amber,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    request.asks,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    request.who(requests.hosts),
                    style: const TextStyle(
                      fontSize: 10,
                      color: AppColors.muted,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(
              Icons.verified_user_outlined,
              size: 17,
              color: AppColors.amber,
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(request.why, style: const TextStyle(fontSize: 14, height: 1.5)),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: ValueKey('review-request-${request.id}'),
          onPressed: () => showModalBottomSheet<bool>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            builder: (_) => request.kind == AgentRequestKind.need
                ? _NeedSheet(
                    requests: requests,
                    request: request,
                    onAddCredential: onAddCredential,
                    onAddConnection: onAddConnection,
                    noteBelow: noteBelow,
                  )
                : _ReviewSheet(
                    requests: requests,
                    request: request,
                    noteBelow: noteBelow,
                  ),
          ),
          label: const Text('Review request'),
          icon: const Icon(Icons.chevron_right, size: 17),
        ),
      ],
    ),
  );
}

/// "Let agents use NPM_TOKEN?": one scope to pick, then Approve, or Deny.
class _ReviewSheet extends StatefulWidget {
  const _ReviewSheet({
    required this.requests,
    required this.request,
    required this.noteBelow,
  });
  final AgentRequests requests;
  final AgentRequest request;
  final GlobalKey? noteBelow;

  @override
  State<_ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends State<_ReviewSheet> with SheetSaving {
  late final review = AgentRequestReview(
    widget.request,
    widget.requests.projects,
    widget.requests.hosts,
  );
  late AgentAnswer? picked = review.initial;

  /// The choice approved, or null to deny. Null once the host has it.
  Future<String?> _send(RequestChoice? choice) async {
    try {
      final outcome = await widget.requests.answer(
        widget.request,
        choice?.answer ?? AgentAnswer.denied,
        choice?.reason,
      );
      if (!mounted) return null;
      // Shown from the root overlay, so it stays as the sheet closes.
      final ended = outcome == AgentAnswerOutcome.ended;
      showNote(
        context,
        ended
            ? AgentRequestReview.ended
            : choice?.saved ?? AgentRequestReview.denied,
        problem: ended,
        below: widget.noteBelow,
      );
      return null;
    } catch (error) {
      return error is GatewayFailure
          ? error.message
          : AgentRequestReview.unsent;
    }
  }

  void _approve() {
    final choice = review.choices
        .where((row) => row.answer == picked)
        .firstOrNull;
    run(() async => choice == null ? ScopePick.noScope : await _send(choice));
  }

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: review.title,
    text: review.text,
    problem: problem,
    button: 'Approve with $deviceCheck',
    onSave: saving ? null : _approve,
    second: OutlinedButton(
      key: const ValueKey('request-deny'),
      style: OutlinedButton.styleFrom(
        foregroundColor: Theme.of(context).colorScheme.error,
      ),
      onPressed: saving ? null : () => run(() => _send(null)),
      child: const Text('Deny'),
    ),
    children: [
      sheetLabel(AgentRequestReview.label),
      RadioGroup<AgentAnswer>(
        groupValue: picked,
        onChanged: (answer) => setState(() => picked = answer),
        child: Column(
          children: [
            for (final choice in review.choices)
              RadioListTile<AgentAnswer>(
                key: ValueKey('answer-${choice.answer.name}'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: choice.answer,
                title: Text(
                  choice.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14),
                ),
                subtitle: Text(choice.detail, style: smallText),
              ),
          ],
        ),
      ),
      const SizedBox(height: 10),
      Text(review.hint, style: mutedText),
    ],
  );
}

/// "Claude Code on Truck needs something": add it, or reply.
class _NeedSheet extends StatefulWidget {
  const _NeedSheet({
    required this.requests,
    required this.request,
    required this.onAddCredential,
    required this.onAddConnection,
    required this.noteBelow,
  });
  final AgentRequests requests;
  final AgentRequest request;
  final VoidCallback onAddCredential, onAddConnection;
  final GlobalKey? noteBelow;

  @override
  State<_NeedSheet> createState() => _NeedSheetState();
}

class _NeedSheetState extends State<_NeedSheet> with SheetSaving {
  String message = '';

  Future<String?> _send() async {
    final text = AgentNeed.text(message);
    if (text == null) return AgentNeed.empty;
    try {
      await widget.requests.reply(widget.request, text);
      if (mounted) {
        showNote(context, AgentNeed.sent, below: widget.noteBelow);
      }
      return null;
    } catch (error) {
      return error is GatewayFailure ? error.message : AgentNeed.unsent;
    }
  }

  /// The sheet closes, and the caller opens where it is added.
  void _add(VoidCallback open) {
    Navigator.pop(context, false);
    open();
  }

  @override
  Widget build(BuildContext context) => AccountSheet(
    title: AgentNeed.title(widget.request, widget.requests.hosts),
    text: widget.request.quote,
    problem: problem,
    button: 'Send reply',
    outlined: true,
    onSave: saving ? null : () => run(_send),
    children: [
      const SizedBox(height: 14),
      FilledButton(
        key: const ValueKey('need-credential'),
        onPressed: saving ? null : () => _add(widget.onAddCredential),
        child: const Text('Add a credential'),
      ),
      const SizedBox(height: 10),
      OutlinedButton(
        key: const ValueKey('need-connection'),
        onPressed: saving ? null : () => _add(widget.onAddConnection),
        child: const Text('Add a connection'),
      ),
      sheetLabel('Or reply'),
      const SizedBox(height: 8),
      TextField(
        key: const ValueKey('need-reply'),
        textCapitalization: TextCapitalization.sentences,
        textInputAction: TextInputAction.done,
        decoration: const InputDecoration(hintText: AgentNeed.placeholder),
        onChanged: (text) => message = text,
      ),
    ],
  );
}
