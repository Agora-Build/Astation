import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import 'account_widgets.dart';
import 'activity.dart';
import 'agent_auth.dart';
import 'canvas.dart';
import 'canvas_blocks.dart';
import 'canvas_card.dart';
import 'canvas_page.dart';
import 'chat_files.dart';
import 'chat_place.dart';
import 'commands.dart';
import 'commands_page.dart';
import 'controller.dart';
import 'earlier.dart';
import 'earlier_box.dart';
import 'gateway.dart';
import 'message_status.dart';
import 'models.dart';
import 'note.dart';
import 'questions.dart';
import 'read_aloud.dart';
import 'reveal.dart';
import 'rewrite_box.dart';
import 'talk.dart';
import 'theme.dart';
import 'voice_box.dart';
import 'voice_input.dart';
import 'working_face.dart';
import 'workspace.dart';

class ConversationPane extends StatefulWidget {
  const ConversationPane({
    super.key,
    required this.controller,
    required this.target,
  });
  final WorkspaceController controller;
  final AgentTarget target;
  @override
  State<ConversationPane> createState() => _ConversationPaneState();
}

class _ConversationPaneState extends State<ConversationPane> {
  // Notes drop in under this row.
  final _title = GlobalKey();
  // The paperclip's menu stands on these.
  final _composer = LayerLink();
  double _swipe = 0;

  /// The tab that shows, and the one before it.
  ChatTab _tab = ChatTab.chat, _lastTab = ChatTab.chat;

  /// Right goes a tab back, and from Chat to Chats. Left goes a tab on.
  void _swiped(DragEndDetails details, List<ChatTab> tabs) {
    final controller = widget.controller;
    final speed = details.primaryVelocity ?? 0;
    final travel = _swipe;
    _swipe = 0;
    final fling = speed.abs() > 300;
    final right = fling ? speed > 0 : travel > 80;
    final left = fling ? speed < 0 : travel < -80;
    final index = tabs.indexOf(_tab);
    if (right) {
      index == 0
          ? controller.closeConversation()
          : controller.openChatTab(widget.target, tabs[index - 1]);
    } else if (left && index + 1 < tabs.length) {
      controller.openChatTab(widget.target, tabs[index + 1]);
    }
  }

  final _draft = TextEditingController();
  final _typing = FocusNode();
  final _boxScroll = ScrollController();
  VoiceInput get _voice => widget.controller.voice;
  late final _others = Listenable.merge([
    widget.controller.talk.running,
    widget.controller.talk.small,
    widget.controller.commands.switches,
  ]);

  final _place = ChatPlace();

  // As they last stood, for while the host is away and until the chat is back.
  AgentSummary? _agent;
  Conversation? _conversation;

  @override
  void initState() {
    super.initState();
    _voice.addListener(_spoke);
    _others.addListener(_changed);
    _place.addListener(_changed);
    // What was typed when the app last ran shows once it is read.
    widget.controller.earlier.read(widget.target).then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _voice.removeListener(_spoke);
    _others.removeListener(_changed);
    _place.dispose();
    _draft.dispose();
    _typing.dispose();
    _boxScroll.dispose();
    super.dispose();
  }

  void _spoke() {
    setState(() {});
    // The newest words show, also in a full box.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final box = _typing.context;
      if (box?.mounted != true || _voice.written?.$1 != _draft.text) return;
      box!.findAncestorStateOfType<EditableTextState>()?.bringIntoView(
        _draft.selection.extent,
      );
    });
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final live = controller.agent(widget.target);
    if (live == null && _voice.listeningIn == widget.target) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _voice.done());
    }
    final current = controller.conversation(widget.target);
    final loaded =
        live != null &&
        current != null &&
        !(current.loading && current.messages.isEmpty);
    if (live != null) _agent = live;
    if (loaded) _conversation = current;
    final agent = _agent;
    if (agent == null || live == null && _conversation == null) {
      final host = controller.host(widget.target.host);
      final status = host?.status;
      // Station is asked whether it reaches the host while this shows.
      return HostListWatch(
        controller: controller,
        child: Material(
          color: AppColors.surface,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                IconButton(
                  tooltip: 'Back to chats',
                  onPressed: controller.closeConversation,
                  icon: const Icon(Icons.chevron_left),
                ),
                TalkPill(controller),
                Expanded(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          controller.hostName(widget.target.host),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        if (status == HostStatus.connecting)
                          const Text('Connecting to host…')
                        else ...[
                          if (status != null) ...[
                            Row(
                              key: const ValueKey('chat-page-host-status'),
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                HostStatusDot(status: status),
                                const SizedBox(width: 6),
                                Text(
                                  status.label,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: AppColors.muted,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                          ],
                          OutlinedButton(
                            onPressed:
                                controller.foreground &&
                                    !controller.busy &&
                                    status != HostStatus.offline
                                ? () => controller.reconnectConversation(
                                    widget.target,
                                  )
                                : null,
                            child: const Text('Reconnect to chat'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (_sending() case final sending when sending.isNotEmpty)
                  Flexible(
                    child: SingleChildScrollView(
                      reverse: true,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: sending,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }
    final conversation = _conversation ?? current;
    final connected = live?.connected == true;
    final load = controller.load(agent.target);
    final sending = _sending();
    final approvals = [
      for (final request
          in controller.snapshot?.approvals ?? const <ApprovalRequest>[])
        if (request.target == agent.target) request,
    ];
    final messages = _place.follow(
      conversation?.messages ?? const [],
      approvals.map((request) => request.id),
      isLoading: conversation?.loading == true,
    );
    // Only a host that answered about tasks gets the switch.
    final tasksOffered =
        conversation != null &&
        (conversation.canSendTask ||
            conversation.taskNotice != null ||
            conversation.tasks.isNotEmpty);
    final tabs = [
      ChatTab.chat,
      if (tasksOffered) ChatTab.tasks,
      if (controller.commands.offered(widget.target)) ChatTab.commands,
    ];
    final chosen = controller.chatTab(widget.target);
    final tab = tabs.contains(chosen) ? chosen : ChatTab.chat;
    if (tab != _tab) {
      _lastTab = _tab;
      _tab = tab;
    }
    final taskMode = tab == ChatTab.tasks;
    final files = controller.files(widget.target);
    final withFiles =
        files.isNotEmpty || controller.pickingFiles == agent.target;
    final talking = controller.talk.running.value;
    final addsFiles =
        controller.pickingFiles == null && controller.canOperate(agent.target);
    final draft = controller.draft(widget.target);
    if (_draft.text != draft) {
      _draft.value = TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(
          offset: switch (_voice.written) {
            (final text, final cursor) when text == draft => cursor,
            _ => draft.length,
          },
        ),
      );
    }
    return Material(
      color: AppColors.surface,
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            Padding(
              key: _title,
              padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
              child: Row(
                children: [
                  IconButton(
                    tooltip: 'Back to chats',
                    onPressed: controller.closeConversation,
                    icon: const Icon(Icons.chevron_left),
                  ),
                  ProviderSymbol(provider: agent.provider),
                  const SizedBox(width: 10),
                  Expanded(
                    child: InkWell(
                      onTap: () =>
                          showConversationSwitcher(context, controller),
                      onLongPress: () =>
                          showConversationSwitcher(context, controller),
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 5),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              agent.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            DefaultTextStyle.merge(
                              style: const TextStyle(
                                fontSize: 12,
                                color: AppColors.muted,
                              ),
                              child: Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      controller.hostName(agent.target.host),
                                      key: const ValueKey('chat-header-host'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  if (load != null) ...[
                                    const Text(' · '),
                                    HostLoadText(load),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (agent.models.length > 1)
                    Container(
                      constraints: const BoxConstraints(maxWidth: 132),
                      padding: const EdgeInsets.only(left: 6),
                      child: ModelChip(
                        controller: controller,
                        agent: agent,
                        onPressed: () => _chooseModel(controller, agent),
                      ),
                    ),
                  IconButton(
                    tooltip: 'Chat details',
                    onPressed: live == null
                        ? null
                        : () => showAgentDetails(context, controller, agent),
                    icon: const Icon(Icons.more_horiz),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            if (tabs.length > 1)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
                child: _Tabs(
                  tabs,
                  open: tab,
                  tasks: tasksOffered
                      ? conversation.tasks
                            .where((task) => !task.entry.isFinal)
                            .length
                      : 0,
                  onOpen: (tab) => controller.openChatTab(agent.target, tab),
                ),
              ),
            if (live?.connected == false && tab != ChatTab.commands)
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  'Reconnecting. Messages will not be replayed.',
                  style: TextStyle(fontSize: 12, color: AppColors.muted),
                ),
              ),
            Expanded(
              child: GestureDetector(
                key: const ValueKey('conversation-swipe'),
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: (_) => _swipe = 0,
                onHorizontalDragUpdate: (details) =>
                    _swipe += details.primaryDelta ?? 0,
                onHorizontalDragEnd: (details) => _swiped(details, tabs),
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  layoutBuilder: (current, previous) => Stack(
                    fit: StackFit.expand,
                    children: [
                      ...previous,
                      ?current,
                      // Messages disappear under its ground.
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: ColoredBox(
                          color: AppColors.surface,
                          child: TalkPill(controller),
                        ),
                      ),
                    ],
                  ),
                  // Each slides in from its own side, and out to it.
                  transitionBuilder: (child, animation) {
                    final own = (child.key! as ValueKey<ChatTab>).value;
                    final other = own == tab ? _lastTab : tab;
                    return FadeTransition(
                      opacity: animation,
                      child: SlideTransition(
                        position: Tween(
                          begin: Offset(
                            own.index > other.index ? .25 : -.25,
                            0,
                          ),
                          end: Offset.zero,
                        ).animate(animation),
                        child: child,
                      ),
                    );
                  },
                  child: tab == ChatTab.commands
                      ? CommandThread(
                          key: const ValueKey(ChatTab.commands),
                          controller: controller,
                          target: agent.target,
                        )
                      : taskMode
                      ? _TaskThread(
                          key: const ValueKey(ChatTab.tasks),
                          controller: controller,
                          conversation: conversation!,
                          onAsk: _askTask,
                        )
                      : ChatTimeline(
                          key: const ValueKey(ChatTab.chat),
                          place: _place,
                          canvas: widget.controller.earlier.canvas(
                            agent.target,
                          ),
                          above: TalkPill.room(context, controller),
                          children: [
                            if (loaded &&
                                current.earlier != EarlierMessages.none)
                              OlderMessages(
                                state: current.earlier,
                                oldest: current.messages.firstOrNull?.id,
                                load: () =>
                                    controller.loadEarlier(agent.target),
                              ),
                            if (conversation?.notice case final String notice)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 12,
                                ),
                                child: Text(
                                  notice,
                                  style: const TextStyle(
                                    color: AppColors.muted,
                                    fontSize: 12,
                                    height: 1.7,
                                  ),
                                ),
                              ),
                            if (conversation?.canRetryChat == true)
                              TextButton(
                                onPressed:
                                    connected &&
                                        controller.foreground &&
                                        !controller.busy
                                    ? () => controller.retryChat(agent.target)
                                    : null,
                                child: const Text('Retry chat'),
                              ),
                            if (live != null && (conversation?.loading ?? true))
                              const Center(
                                child: Padding(
                                  padding: EdgeInsets.all(30),
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                              ),
                            if (conversation != null &&
                                !conversation.loading &&
                                conversation.notice == null &&
                                conversation.messages.isEmpty &&
                                sending.isEmpty)
                              const Padding(
                                padding: EdgeInsets.symmetric(vertical: 40),
                                child: Text(
                                  'Start a chat with this agent.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: AppColors.muted),
                                ),
                              ),
                            for (final (index, message) in messages.indexed)
                              MessageView(
                                key: ValueKey(('message', message.id)),
                                message: message,
                                previous: index == 0
                                    ? null
                                    : messages[index - 1],
                                next: messages.elementAtOrNull(index + 1),
                                provider: agent.provider,
                                controller: controller,
                                target: agent.target,
                                writing:
                                    index + 1 == messages.length &&
                                    connected &&
                                    agent.activity == AgentActivity.working,
                                onReplyWithAi:
                                    live?.canControl == true &&
                                        controller.snapshot?.access ==
                                            DeviceAccess.control
                                    ? (asked) => _replyWithAi(message, asked)
                                    : null,
                                onProblem: _problem,
                              ),
                            ...sending,
                            for (final request in approvals)
                              Padding(
                                key: ValueKey(('approval', request.id)),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                ),
                                child: ApprovalCard(
                                  controller: controller,
                                  request: request,
                                ),
                              ),
                            if (connected &&
                                agent.activity == AgentActivity.working)
                              _AgentWorking(
                                key: const ValueKey('agent-working'),
                                provider: agent.provider,
                                replying:
                                    messages.lastOrNull?.role ==
                                    MessageRole.assistant,
                              ),
                          ],
                        ),
                ),
              ),
            ),
            if (live == null)
              _HostAway(controller: controller, target: agent.target)
            else if (tab == ChatTab.commands)
              CommandBox(
                controller: controller,
                target: agent.target,
                talk: talking
                    ? TalkButton(
                        running: true,
                        onPressed: () =>
                            showTalk(context, controller, agent.target),
                      )
                    : null,
              )
            else
              Padding(
                padding: EdgeInsets.fromLTRB(
                  12,
                  6,
                  12,
                  10 + MediaQuery.viewInsetsOf(context).bottom,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (agent.signInNeeded)
                      SignInNeededBanner(provider: agent.provider),
                    if (taskMode)
                      _TaskOptions(
                        controller: controller,
                        target: agent.target,
                        conversation: conversation!,
                      ),
                    // Ready needs no label and Working has its own bubble.
                    if (!agent.connected ||
                        agent.lifecycle == AgentLifecycle.stopped ||
                        agent.activity == AgentActivity.waiting ||
                        agent.activity == AgentActivity.unknown)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
                        child: AgentStatus(agent: agent, fontSize: 12),
                      ),
                    CompositedTransformTarget(
                      link: _composer,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (!taskMode)
                            FilesToSend(
                              files: files,
                              notes: controller.fileNotes(agent.target),
                              reading: controller.pickingFiles == agent.target,
                              onOpen: (file) {
                                controller.stopFile();
                                openChatFile(
                                  context,
                                  controller.gateway,
                                  file,
                                  below: _title,
                                );
                              },
                              onRemove: (file) =>
                                  controller.removeFile(agent.target, file),
                            ),
                          if (!taskMode)
                            ValueListenableBuilder(
                              valueListenable: _draft,
                              builder: (context, _, _) => ListenableBuilder(
                                listenable: Listenable.merge([
                                  controller.rewriter,
                                  controller.earlier,
                                ]),
                                builder: (context, _) =>
                                    controller.rewriter.offers(agent.target)
                                    ? RewriteRow(
                                        controller.rewriter,
                                        agent.target,
                                        onProblem: _problem,
                                      )
                                    : const SizedBox.shrink(),
                              ),
                            ),
                          if (!taskMode)
                            ValueListenableBuilder(
                              valueListenable: _draft,
                              builder: (context, draft, _) {
                                final commands = ChatCommand.starting(
                                  draft.text,
                                );
                                if (commands.isNotEmpty) {
                                  return CommandMenu(
                                    commands,
                                    onPick: (command) =>
                                        _open(agent.target, command),
                                  );
                                }
                                return switch (controller.walk(agent.target)) {
                                  final walk? => WalkLine(
                                    walk,
                                    onBack: () =>
                                        controller.endWalk(agent.target),
                                  ),
                                  null => const SizedBox.shrink(),
                                };
                              },
                            ),
                          if (!taskMode)
                            ValueListenableBuilder(
                              valueListenable: _draft,
                              builder: (context, draft, _) =>
                                  isShellCommand(draft.text) &&
                                      controller.commandNote(agent.target) ==
                                          null &&
                                      controller.commands.runsInChat(
                                        agent.target,
                                      )
                                  ? Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        6,
                                        0,
                                        6,
                                        8,
                                      ),
                                      child: Text(
                                        'Shell command on '
                                        '${controller.hostName(agent.target.host)}, '
                                        'run by ${providerName(agent.provider)}',
                                        key: const ValueKey('shell-line'),
                                        style: smallText,
                                      ),
                                    )
                                  : const SizedBox.shrink(),
                            ),
                          MessageBox(
                            fieldKey: const ValueKey('message-composer'),
                            takesShell: !taskMode,
                            controller: _draft,
                            focusNode: _typing,
                            scroll: _boxScroll,
                            onSwipe: taskMode
                                ? null
                                : (older) => _walk(agent.target, older),
                            listening: _voice.listeningIn == agent.target
                                ? ListeningRow(_voice)
                                : null,
                            voice: _voice,
                            onSpeak:
                                !taskMode &&
                                    !talking &&
                                    agent.connected &&
                                    controller.foreground
                                ? () => _speak(agent.target)
                                : null,
                            hint: taskMode
                                ? 'Describe a task…'
                                : 'Message your agent…',
                            enabled: agent.connected && controller.foreground,
                            maxLength: 32768,
                            onChanged: (value) =>
                                controller.saveDraft(agent.target, value),
                            onPasteFiles: taskMode || !addsFiles
                                ? null
                                : () => controller.addFiles(
                                    agent.target,
                                    FileSource.paste,
                                  ),
                            canPasteFiles: controller.gateway.canPasteFiles,
                            leading: taskMode
                                ? null
                                : IconButton(
                                    tooltip: 'Add photos or files',
                                    icon: const Icon(
                                      Icons.attach_file_rounded,
                                      size: 20,
                                    ),
                                    color: AppColors.muted,
                                    onPressed: addsFiles
                                        ? () => _addFiles(agent.target)
                                        : null,
                                  ),
                            buttons: (written) => [
                              if (conversation?.interruptReview
                                  case final review?)
                                IconButton(
                                  tooltip: 'Interrupt response',
                                  icon: const Icon(Icons.stop_circle_outlined),
                                  onPressed: controller.canOperate(agent.target)
                                      ? () => _interrupt(
                                          controller,
                                          agent.target,
                                          review,
                                        )
                                      : null,
                                ),
                              if (!taskMode && !talking)
                                VoiceButton(
                                  _voice,
                                  onPressed:
                                      agent.connected && controller.foreground
                                      ? () => _speak(agent.target)
                                      : null,
                                ),
                              if (talking ||
                                  !taskMode && !written && !withFiles)
                                TalkButton(
                                  running: talking,
                                  onPressed:
                                      talking ||
                                          controller.canOperate(agent.target)
                                      ? () => showTalk(
                                          context,
                                          controller,
                                          agent.target,
                                        )
                                      : null,
                                  onEarlier: () => showEarlierTalks(
                                    context,
                                    controller,
                                    agent.target,
                                  ),
                                ),
                              if (taskMode || written || withFiles)
                                sendButton(
                                  key: const ValueKey('send-message'),
                                  tooltip: taskMode ? 'Send task' : 'Send',
                                  onPressed: taskMode
                                      ? written &&
                                                controller.canSendTask(
                                                  agent.target,
                                                )
                                            ? () => _sendTask(
                                                controller,
                                                agent.target,
                                              )
                                            : null
                                      : controller.pickingFiles !=
                                                agent.target &&
                                            controller.canOperate(agent.target)
                                      ? () => _send(controller, agent.target)
                                      : null,
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (controller.snapshot?.access == DeviceAccess.view)
                      const Padding(
                        padding: EdgeInsets.only(top: 8),
                        child: Text(
                          'View access',
                          style: TextStyle(
                            fontSize: 10,
                            color: AppColors.muted,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _addFiles(AgentTarget target) async {
    final source = await showFileMenu(context, _composer);
    if (source == null || !mounted) return;
    source == FileSource.canvas
        ? await showCanvas(
            context,
            widget.controller,
            target,
            agent: providerName(_agent?.provider ?? ''),
          )
        : await widget.controller.addFiles(target, source);
  }

  void _walk(AgentTarget target, bool older) {
    final walk = widget.controller.walk(target);
    if (older && walk != null && walk.isAtEnd) {
      // The list has the others.
      unawaited(_show(target, ChatCommand.history));
      return;
    }
    widget.controller.walkBy(target, older: older);
    // It is read from its start.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _boxScroll.hasClients) _boxScroll.jumpTo(0);
    });
  }

  Future<void> _open(AgentTarget target, ChatCommand command) {
    widget.controller.fillBox(target, '');
    return _show(target, command);
  }

  Future<void> _show(AgentTarget target, ChatCommand command) async {
    final controller = widget.controller;
    final picked = await showEarlier(
      context,
      controller: controller,
      target: target,
      command: command,
    );
    if (picked == null || !mounted || controller.selected != target) return;
    controller.fillBox(target, picked);
    _typing.requestFocus();
  }

  Future<void> _speak(AgentTarget target) async {
    final cursor = _draft.selection;
    if (!await _voice.hasModel()) {
      if (!mounted || await showSpeechModelSheet(context, _voice) != true) {
        return;
      }
    }
    if (!mounted || widget.controller.selected != target) return;
    await _voice.start(target, cursor: cursor, onProblem: _problem);
  }

  /// The messages that the chat itself doesn't show yet.
  List<Widget> _sending() => [
    for (final message
        in widget.controller.conversation(widget.target)?.sending ??
            const <SendingMessage>[])
      if (message.state != SendingState.back)
        _SendingMessage(
          key: ValueKey(('sending', message.requestId)),
          controller: widget.controller,
          target: widget.target,
          provider: _agent?.provider ?? '',
          message: message,
        ),
  ];

  Future<void> _chooseModel(
    WorkspaceController controller,
    AgentSummary agent,
  ) async {
    final target = agent.target;
    final picked = await showModelPicker(context, agent);
    if (!mounted ||
        picked == null ||
        picked == controller.agent(target)?.model ||
        controller.selected != target) {
      return;
    }
    final result = await controller.setModel(target, picked);
    if (!mounted || result == null || controller.selected != target) return;
    final name = modelLabel(picked);
    showNote(
      context,
      switch (result.status) {
        'completed' => 'Switched to $name',
        _ when wentThrough(result.status) => 'Switching to $name…',
        _ => 'Couldn’t switch to $name: ${_reason(result)}',
      },
      problem: !wentThrough(result.status),
      below: _title,
    );
  }

  Future<void> _interrupt(
    WorkspaceController controller,
    AgentTarget target,
    String review,
  ) async {
    final result = await controller.interruptTurn(target, review);
    if (!mounted || result == null || controller.selected != target) return;
    showNote(
      context,
      switch (result.status) {
        'completed' => 'Interrupted',
        _ when wentThrough(result.status) => 'Interrupting…',
        _ => 'Couldn’t interrupt: ${_reason(result)}',
      },
      problem: !wentThrough(result.status),
      below: _title,
    );
  }

  Future<void> _sendTask(
    WorkspaceController controller,
    AgentTarget target,
  ) async {
    final original = _draft.text;
    await _askTask(() => controller.sendTask(target));
    if (!mounted || controller.selected != target) return;
    // The new task shows at the foot of the list.
    if (_draft.text == original && controller.draft(target).isEmpty) {
      _draft.clear();
    }
  }

  Future<void> _replyWithAi(ChatMessage message, List<AiAsked> asked) async {
    final problem = await widget.controller.draftReply(
      widget.target,
      message,
      asked: asked,
    );
    if (problem != null) _problem(problem);
  }

  void _problem(String text) {
    if (mounted) showNote(context, text, problem: true, below: _title);
  }

  /// One request about a task. A failure shows as a note, and the task stays
  /// where it is.
  Future<void> _askTask(Future<void> Function() request) async {
    final controller = widget.controller;
    await request();
    if (!mounted || controller.selected != widget.target) return;
    if (controller.error case final problem?) {
      showNote(context, problem, problem: true, below: _title);
      controller.clearError();
    }
  }

  Future<void> _send(WorkspaceController controller, AgentTarget target) async {
    final original = _draft.text;
    if (ChatCommand.of(original) case final command?) {
      return _open(target, command);
    }
    final page = context;
    final sent = await controller.send(
      target,
      confirm: (asked) => _confirmInChat(page, controller, target, asked),
    );
    if (!sent) return;
    _place.goToNewest?.call();
    if (mounted &&
        controller.selected == target &&
        _draft.text == original &&
        controller.draft(target).isEmpty) {
      _draft.clear();
    }
  }
}

/// Asks the owner about a chat's `!` command.
Future<void> _confirmInChat(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target,
  CommandQuestion asked,
) {
  if (!context.mounted) {
    controller.commands.cancel(asked);
    return Future.value();
  }
  FocusManager.instance.primaryFocus?.unfocus();
  return showCommandQuestion(
    context,
    controller,
    asked,
    target: target,
    inChat: true,
  );
}

/// Stands in place of the box while the chat's host is away. The host comes
/// back by itself; the button is for when that failed.
class _HostAway extends StatefulWidget {
  const _HostAway({required this.controller, required this.target});
  final WorkspaceController controller;
  final AgentTarget target;
  @override
  State<_HostAway> createState() => _HostAwayState();
}

class _HostAwayState extends State<_HostAway> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _hideKeyboard());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Once a keyboard stayed after its box had gone. Flutter hides it once, but
  // iOS can put it back when the app becomes active again.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _hideKeyboard();
  }

  void _hideKeyboard() {
    // Another field, as in a sheet over the chat, keeps it.
    final focused = FocusManager.instance.primaryFocus?.context;
    if (!mounted ||
        focused?.mounted == true &&
            focused!.findAncestorWidgetOfExactType<EditableText>() != null) {
      return;
    }
    SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final status = controller.host(widget.target.host)?.status;
    // Station is asked whether it reaches the host while this shows.
    return HostListWatch(
      controller: controller,
      child: Container(
        key: const ValueKey('chat-host-away'),
        constraints: const BoxConstraints(minHeight: 72),
        padding: const EdgeInsets.fromLTRB(20, 6, 12, 10),
        child: Row(
          children: [
            if (status != null) ...[
              HostStatusDot(status: status),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Text(
                status == HostStatus.connecting
                    ? 'Connecting to host…'
                    : status?.label ?? '',
                style: const TextStyle(fontSize: 13, color: AppColors.muted),
              ),
            ),
            if (status == null || status.canConnect)
              OutlinedButton(
                onPressed: controller.foreground && !controller.busy
                    ? () => controller.reconnectConversation(widget.target)
                    : null,
                child: const Text('Reconnect to chat'),
              ),
            if (controller.talk.running.value) ...[
              const SizedBox(width: 8),
              TalkButton(
                running: true,
                onPressed: () => showTalk(context, controller, widget.target),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Where the owner writes, with the buttons at its end: to the agent, or about
/// a message in [_Explanation], or a command.
class MessageBox extends StatelessWidget {
  const MessageBox({
    super.key,
    required this.fieldKey,
    required this.controller,
    required this.hint,
    required this.buttons,
    this.maxLength,
    this.isCommand = false,
    this.takesShell = false,
    this.enabled = true,
    this.onChanged,
    this.leading,
    this.canPasteFiles,
    this.onPasteFiles,
    this.focusNode,
    this.listening,
    this.voice,
    this.onSpeak,
    this.scroll,
    this.onSwipe,
  });
  final Key fieldKey;
  final TextEditingController controller;
  final String hint;
  final int? maxLength;

  /// The words go to a shell exactly as they are typed.
  final bool isCommand;

  /// What begins with `!` goes to a shell too.
  final bool takesShell;
  final bool enabled;
  final ValueChanged<String>? onChanged;
  final Widget? leading;
  final Future<bool> Function()? canPasteFiles;

  /// Null where the box takes only words.
  final VoidCallback? onPasteFiles;

  /// [written]: the box has words in it.
  final List<Widget> Function(bool written) buttons;
  final FocusNode? focusNode;

  /// Stands under the words in place of all buttons.
  final Widget? listening;

  /// Held down while the keyboard is closed, the box listens, also where the
  /// microphone is too far for the thumb.
  final VoiceInput? voice;
  final VoidCallback? onSpeak;
  final ScrollController? scroll;

  /// With [scroll]: a swipe up (true) or down in the words.
  final ValueChanged<bool>? onSwipe;

  static const _words = TextStyle(
    fontSize: 16,
    height: 1.4,
    leadingDistribution: TextLeadingDistribution.even,
  );
  static const command = TextStyle(
    fontFamily: 'PlexMono',
    fontSize: 14,
    height: 1.6,
    leadingDistribution: TextLeadingDistribution.even,
  );

  @override
  Widget build(BuildContext context) => Container(
    padding: listening == null
        ? EdgeInsets.fromLTRB(leading == null ? 16 : 0, 4, 4, 4)
        : const EdgeInsets.fromLTRB(7, 4, 7, 7),
    decoration: BoxDecoration(
      color: AppColors.surface,
      border: Border.all(color: const Color(0xFFD5DDC8)),
      borderRadius: BorderRadius.circular(24),
    ),
    child: Column(
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (listening == null) ?leading,
            // Stays the same one, with its cursor, when the buttons go.
            Expanded(
              key: const ValueKey('field'),
              child: _heldToSpeak(switch (scroll) {
                final scroll? => BoxSwipe(
                  scroll: scroll,
                  onSwipe: enabled && listening == null ? onSwipe : null,
                  child: takesShell
                      ? ValueListenableBuilder(
                          valueListenable: controller,
                          builder: (_, value, _) =>
                              _field(isShell: isShellCommand(value.text)),
                        )
                      : _field(),
                ),
                null => _field(),
              }),
            ),
            if (listening == null)
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: controller,
                builder: (context, value, _) => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: buttons(value.text.trim().isNotEmpty),
                ),
              ),
          ],
        ),
        ?listening,
      ],
    ),
  );

  Widget _heldToSpeak(Widget field) => switch (voice) {
    final voice? => HoldToSpeak(
      voice,
      start: listening == null && onSpeak != null
          ? () {
              // Hidden with Back, the keyboard would come up afterwards.
              focusNode?.unfocus();
              onSpeak!();
            }
          : null,
      selectsText: true,
      child: field,
    ),
    null => field,
  };

  Widget _field({bool isShell = false}) => Padding(
    // One line is as tall as the send button's 48 px target, so it
    // centers on the button.
    padding: listening == null
        ? const EdgeInsets.symmetric(vertical: 12.8)
        : const EdgeInsets.fromLTRB(10, 10, 10, 8),
    child: TextField(
      key: fieldKey,
      controller: controller,
      focusNode: focusNode,
      scrollController: scroll,
      onChanged: onChanged,
      enabled: enabled,
      // The keyboard goes, the cursor stays, and both are back afterwards.
      readOnly: listening != null,
      showCursor: true,
      minLines: 1,
      maxLines: 6,
      maxLength: maxLength,
      textCapitalization: isCommand
          ? TextCapitalization.none
          : TextCapitalization.sentences,
      autocorrect: !isCommand,
      enableSuggestions: !isCommand,
      enableIMEPersonalizedLearning: !isCommand,
      // They can't change while one types, so no box a `!` command goes in has them.
      smartDashesType: isCommand || takesShell
          ? SmartDashesType.disabled
          : null,
      smartQuotesType: isCommand || takesShell
          ? SmartQuotesType.disabled
          : null,
      contextMenuBuilder: (_, field) => PasteMenu(
        field,
        canPaste: () async => onPasteFiles != null && await canPasteFiles!(),
        onPaste: () => onPasteFiles?.call(),
      ),
      decoration: InputDecoration(
        hintText: hint,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        disabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        filled: false,
        isDense: true,
        contentPadding: EdgeInsets.zero,
        counterText: '',
      ),
      style: isCommand || isShell ? command : _words,
    ),
  );
}

Widget sendButton({
  Key? key,
  required String tooltip,
  IconData icon = Icons.arrow_upward,
  required VoidCallback? onPressed,
}) => IconButton.filled(
  key: key,
  tooltip: tooltip,
  onPressed: onPressed,
  style: IconButton.styleFrom(
    backgroundColor: AppColors.deep,
    foregroundColor: Colors.white,
    disabledBackgroundColor: AppColors.sage,
    disabledForegroundColor: AppColors.muted,
    minimumSize: const Size(40, 40),
    fixedSize: const Size(40, 40),
  ),
  icon: Icon(icon, size: 20),
);

/// Chat | Tasks | CMD: a sliding pill, with the count of tasks still open.
class _Tabs extends StatelessWidget {
  const _Tabs(
    this.tabs, {
    required this.open,
    required this.tasks,
    required this.onOpen,
  });
  final List<ChatTab> tabs;
  final ChatTab open;
  final int tasks;
  final ValueChanged<ChatTab> onOpen;

  static const _motion = Duration(milliseconds: 220);

  @override
  Widget build(BuildContext context) => Center(
    child: Container(
      key: const ValueKey('composer-mode'),
      width: tabs.length == 2 ? 256 : 324,
      height: 40,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: AppColors.sage,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.line),
      ),
      child: Stack(
        // The label row fills the pill, so its labels center in it.
        fit: StackFit.expand,
        children: [
          AnimatedAlign(
            duration: _motion,
            curve: Curves.easeOutCubic,
            alignment: Alignment(
              tabs.indexOf(open) * 2 / (tabs.length - 1) - 1,
              0,
            ),
            child: FractionallySizedBox(
              widthFactor: 1 / tabs.length,
              heightFactor: 1,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(17),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x1A2C3A24),
                      blurRadius: 6,
                      offset: Offset(0, 1.5),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Row(
            children: [
              for (final tab in tabs)
                switch (tab) {
                  ChatTab.chat => _segment(
                    tab,
                    'Chat',
                    Icons.chat_bubble_outline_rounded,
                  ),
                  ChatTab.tasks => _segment(
                    tab,
                    'Tasks',
                    Icons.checklist_rounded,
                    count: tasks,
                  ),
                  ChatTab.commands => _segment(
                    tab,
                    'CMD',
                    Icons.terminal_rounded,
                  ),
                },
            ],
          ),
        ],
      ),
    ),
  );

  Widget _segment(ChatTab tab, String label, IconData icon, {int count = 0}) {
    final selected = tab == open;
    final color = selected ? AppColors.ink : AppColors.muted;
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        label: count > 0 ? '$label, $count open' : label,
        excludeSemantics: true,
        child: GestureDetector(
          key: ValueKey(('mode', label)),
          behavior: HitTestBehavior.opaque,
          onTap: selected ? null : () => onOpen(tab),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              TweenAnimationBuilder<Color?>(
                duration: _motion,
                tween: ColorTween(end: selected ? AppColors.deep : color),
                builder: (_, value, _) => Icon(icon, size: 17, color: value),
              ),
              const SizedBox(width: 7),
              Flexible(
                child: AnimatedDefaultTextStyle(
                  duration: _motion,
                  style: TextStyle(
                    fontFamily: 'PlexSans',
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: color,
                    letterSpacing: .1,
                  ),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.fade,
                    softWrap: false,
                  ),
                ),
              ),
              if (count > 0) ...[
                const SizedBox(width: 6),
                Container(
                  key: const ValueKey('open-tasks'),
                  constraints: const BoxConstraints(minWidth: 18),
                  height: 18,
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: AppColors.olive,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(
                    '$count',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: AppColors.surface,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A task's deadline, above the composer in Tasks.
class _TaskOptions extends StatelessWidget {
  const _TaskOptions({
    required this.controller,
    required this.target,
    required this.conversation,
  });
  final WorkspaceController controller;
  final AgentTarget target;
  final Conversation conversation;

  @override
  Widget build(BuildContext context) {
    if (!conversation.canSendTask) {
      final notice = conversation.taskNotice;
      return notice == null
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
              child: Text(
                notice,
                key: const ValueKey('task-notice'),
                style: const TextStyle(fontSize: 12, color: AppColors.amber),
              ),
            );
    }
    final deadline = controller.taskDeadline(target);
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          PopupMenuButton<Duration>(
            key: const ValueKey('task-deadline'),
            tooltip: 'Task deadline',
            position: PopupMenuPosition.under,
            onSelected: (value) => controller.setTaskDeadline(target, value),
            itemBuilder: (_) => [
              for (final item in WorkspaceController.taskDeadlines)
                PopupMenuItem(
                  value: item,
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(_hours(item)),
                    subtitle: Text(switch (item.inHours) {
                      1 => 'A stuck task frees the agent soon',
                      4 => 'For longer jobs',
                      _ => 'The longest Atem allows; a stalled task holds the agent all day',
                    }),
                  ),
                ),
            ],
            child: _MenuChip(
              Icons.timer_outlined,
              '${_hours(deadline)} deadline',
            ),
          ),
        ],
      ),
    );
  }
}

String _hours(Duration value) => '${value.inHours} h';

class _MenuChip extends StatelessWidget {
  const _MenuChip(this.icon, this.label);
  final IconData icon;
  final String label;
  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(maxWidth: 220),
    padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
    decoration: BoxDecoration(
      color: AppColors.surface,
      border: Border.all(color: AppColors.line),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 15, color: AppColors.deep),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12.5, color: AppColors.deep),
          ),
        ),
        const Icon(Icons.expand_more_rounded, size: 17, color: AppColors.deep),
      ],
    ),
  );
}

/// The agent's tasks, oldest first, so a new one lands by the composer.
class _TaskThread extends StatelessWidget {
  const _TaskThread({
    super.key,
    required this.controller,
    required this.conversation,
    required this.onAsk,
  });
  final WorkspaceController controller;
  final Conversation conversation;

  /// Runs a request of a task's buttons and shows why it failed.
  final ValueChanged<Future<void> Function()> onAsk;

  @override
  Widget build(BuildContext context) {
    final tasks = conversation.tasks;
    if (tasks.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 36),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.checklist_rounded, size: 34, color: AppColors.olive),
              SizedBox(height: 16),
              Text(
                'No tasks yet',
                style: TextStyle(fontFamily: 'PlexSerif', fontSize: 24),
              ),
              SizedBox(height: 10),
              Text(
                'Describe one below. Atem keeps it until the agent finishes '
                'or its deadline passes.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: AppColors.muted,
                  fontSize: 13,
                  height: 1.6,
                ),
              ),
            ],
          ),
        ),
      );
    }
    final paired = controller.snapshot?.hosts ?? const <HostSummary>[];
    final hosts = {for (final host in paired) host.id: hostTitle(host, paired)};
    final framed = conversation.framedTasks;
    final now = DateTime.now();
    final dates = MaterialLocalizations.of(context);
    final use24Hour = MediaQuery.alwaysUse24HourFormatOf(context);
    return ChatTimeline(
      above: TalkPill.room(context, controller),
      children: [
        const SizedBox(height: 8),
        for (final task in tasks.reversed)
          TaskTile(
            key: ValueKey(('task', task.id)),
            controller: controller,
            target: conversation.target,
            task: task,
            words: task.prompt ?? framed[task.id],
            origin:
                '${task.sender(hosts)} · '
                '${activityTime(task.entry.createdAt, now, dates, use24Hour: use24Hour)}',
            reason: task.entry.shownReason(hosts),
            onAsk: onAsk,
          ),
      ],
    );
  }
}

class TaskTile extends StatelessWidget {
  const TaskTile({
    super.key,
    required this.controller,
    required this.target,
    required this.task,
    required this.words,
    required this.origin,
    required this.reason,
    required this.onAsk,
  });
  final WorkspaceController controller;
  final AgentTarget target;
  final AgentTask task;

  /// Null while this phone doesn't know them.
  final String? words;

  /// "from Genie · 9:41 AM"
  final String origin;
  final String? reason;
  final ValueChanged<Future<void> Function()> onAsk;

  @override
  Widget build(BuildContext context) {
    final entry = task.entry, words = this.words, reason = this.reason;
    final color = switch (entry.status) {
      MessageStatus.cancelled => AppColors.muted,
      MessageStatus.paused => AppColors.amber,
      MessageStatus.completed => AppColors.deep,
      _ => AppColors.live,
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
      decoration: BoxDecoration(
        color: AppColors.paper,
        border: Border.all(color: AppColors.line),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                key: const ValueKey('task-status'),
                padding: const EdgeInsets.fromLTRB(8, 3, 9, 3),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      entry.status.label,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: color,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  origin,
                  textAlign: TextAlign.end,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: AppColors.muted),
                ),
              ),
              const SizedBox(width: 8),
            ],
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Text(
              words ?? 'Task ${entry.shortId}',
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                height: 1.45,
                color: words == null ? AppColors.muted : AppColors.ink,
              ),
            ),
          ),
          if (reason != null)
            Padding(
              padding: const EdgeInsets.only(top: 6, right: 8),
              child: Text(
                reason,
                style: TextStyle(
                  fontSize: 12,
                  color: entry.status == MessageStatus.paused
                      ? AppColors.amber
                      : AppColors.muted,
                ),
              ),
            ),
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerRight,
            child: Wrap(
              alignment: WrapAlignment.end,
              children: [
                if (entry.isFinal) ...[
                  if (words != null)
                    _TaskAction(
                      key: const ValueKey('task-again'),
                      icon: Icons.replay_rounded,
                      label: 'Send again',
                      onPressed: controller.canSendTask(target)
                          ? () => onAsk(
                              () => controller.sendTaskAgain(target, words),
                            )
                          : null,
                    ),
                  _TaskAction(
                    key: const ValueKey('task-delete'),
                    icon: Icons.delete_outline_rounded,
                    label: 'Delete',
                    color: AppColors.muted,
                    onPressed: () =>
                        onAsk(() => controller.removeTask(target, task.id)),
                  ),
                ] else if (entry.needsDecision)
                  for (final action in entry.actions)
                    _decision(action, action.title, switch (action) {
                      MessageAction.tryAgain => Icons.replay_rounded,
                      MessageAction.resume => Icons.play_arrow_rounded,
                      MessageAction.markDone => Icons.check_rounded,
                      MessageAction.cancel => Icons.close_rounded,
                    })
                else
                  _decision(
                    MessageAction.cancel,
                    'Stop',
                    Icons.stop_circle_outlined,
                    color: AppColors.amber,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _decision(
    MessageAction action,
    String label,
    IconData icon, {
    Color color = AppColors.deep,
  }) => _TaskAction(
    icon: icon,
    label: label,
    color: color,
    onPressed: controller.canReview(target)
        ? () => onAsk(() => controller.decideTask(target, task.id, action))
        : null,
  );
}

class _TaskAction extends StatelessWidget {
  const _TaskAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.color = AppColors.deep,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final Color color;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: color,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
    ),
    icon: Icon(icon, size: 17),
    label: Text(label),
  );
}

class EmptyConversation extends StatelessWidget {
  const EmptyConversation({super.key});
  @override
  Widget build(BuildContext context) => const ColoredBox(
    color: AppColors.surface,
    child: Center(
      child: Padding(
        padding: EdgeInsets.all(30),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.chat_bubble_outline_rounded,
              size: 36,
              color: AppColors.olive,
            ),
            SizedBox(height: 24),
            Text(
              'Your next chat',
              textAlign: TextAlign.center,
              style: TextStyle(fontFamily: 'PlexSerif', fontSize: 28),
            ),
            SizedBox(height: 12),
            Text(
              'Choose an agent to see messages, tool activity and approvals.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: AppColors.muted,
                fontSize: 13,
                height: 1.7,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class ChatTimeline extends StatefulWidget {
  const ChatTimeline({
    super.key,
    this.canvas,
    this.place,
    this.above = 0,
    required this.children,
  });

  /// It draws thing by thing when the end of the chat is in sight.
  final ChatCanvas? canvas;

  /// It says what is new while one reads further up.
  final ChatPlace? place;

  /// Room above the first row.
  final double above;
  final List<Widget> children;

  @override
  State<ChatTimeline> createState() => _ChatTimelineState();
}

class _ChatTimelineState extends State<ChatTimeline> {
  static const center = ValueKey('newer-chat-messages');
  final scroll = ScrollController(keepScrollOffset: false);
  Key? anchor;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
        _isMoving = false;
      }
    });
    widget.canvas?.watchers.add(_seesEnd);
    widget.place?.goToNewest = _goToNewest;
    if (widget.place != null) scroll.addListener(_moved);
  }

  @override
  void didUpdateWidget(ChatTimeline old) {
    super.didUpdateWidget(old);
    if (old.canvas == widget.canvas) return;
    old.canvas?.watchers.remove(_seesEnd);
    widget.canvas?.watchers.add(_seesEnd);
  }

  bool _seesEnd() =>
      ModalRoute.isCurrentOf(context) == true &&
      !MediaQuery.disableAnimationsOf(context) &&
      scroll.hasClients &&
      scroll.position.extentAfter < 1;

  /// By itself: as it opens, and on its way to the newest message.
  bool _isMoving = true;

  /// What the button says on that way. It stays there for a second tap, which
  /// would stop the chat.
  String? _news;

  void _moved() {
    if (!_isMoving) widget.place?.stands(scroll.position.extentAfter);
  }

  Future<void> _goToNewest() async {
    if (_isMoving || !scroll.hasClients) return;
    _isMoving = true;
    // The newest message becomes the scroll origin, and nothing in between is
    // laid out.
    setState(() {
      _news = widget.place?.news;
      anchor = null;
    });
    widget.place?.comesBack();
    scroll.jumpTo(0);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) await glide(scroll.position, scroll.position.maxScrollExtent);
    if (!mounted) return;
    setState(() => _news = null);
    _isMoving = false;
    _moved();
  }

  @override
  void dispose() {
    widget.canvas?.watchers.remove(_seesEnd);
    widget.place?.closes();
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.children;
    var index = anchor == null
        ? -1
        : rows.indexWhere((row) => row.key == anchor);
    if (index < 0) {
      index = rows.lastIndexWhere(
        (row) => row is MessageView || row is CommandTitle,
      );
      if (index < 0) index = rows.indexWhere((row) => row.key != null);
      anchor = index < 0 ? null : rows[index].key;
    }
    // Keep one message at the scroll origin. Older pages grow upward and
    // new replies grow downward without moving a reader between them.
    final split = index < 0 ? rows.length : index;
    final list = GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: AnchoredScrollView(
          primary: false,
          controller: scroll,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          anchor: 1,
          center: center,
          semanticChildCount: rows.length,
          physics: const StayAtEndPhysics(),
          slivers: [
            SliverList(
              delegate: SliverChildListDelegate(
                [
                  ...rows.sublist(0, split).reversed,
                  SizedBox(height: 18 + widget.above),
                ],
                semanticIndexCallback: (_, i) =>
                    i < split ? split - 1 - i : null,
              ),
            ),
            SliverList(
              key: center,
              delegate: SliverChildListDelegate(
                rows.sublist(split),
                semanticIndexOffset: split,
              ),
            ),
          ],
        ),
      ),
    );
    if (widget.place == null) return list;
    final news = _news ?? widget.place?.news;
    return Stack(
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (_) {
            _moved();
            return false;
          },
          child: list,
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 10,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            child: news == null
                ? const SizedBox.shrink()
                : NewMessagesButton(
                    key: const ValueKey('new-messages'),
                    news,
                    onPressed: _goToNewest,
                  ),
          ),
        ),
      ],
    );
  }
}

/// One message. The agent's reply is plain text on the page, and all it does
/// until the next message from someone else reads as one: only its first
/// message is headed, and tools it uses one after another share a panel.
class MessageView extends StatelessWidget {
  const MessageView({
    super.key,
    required this.message,
    required this.provider,
    required this.controller,
    this.previous,
    this.next,
    this.target,
    this.writing = false,
    this.onReplyWithAi,
    this.onProblem,
  });
  final ChatMessage message;
  final ChatMessage? previous;
  final ChatMessage? next;
  final String provider;
  final WorkspaceController controller;
  final AgentTarget? target;

  /// The agent is still working on this message.
  final bool writing;

  /// Takes what the owner asked about the message before. Null where this
  /// phone can't write to the agent.
  final ValueChanged<List<AiAsked>>? onReplyWithAi;

  /// Shows why Share or Listen didn't work.
  final ValueChanged<String>? onProblem;

  static bool _wordless(ChatMessage message) => message.markdown.trim().isEmpty;

  @override
  Widget build(BuildContext context) {
    final role = message.role;
    if (role == MessageRole.user) return _sent(context);
    final words = !_wordless(message);
    final next = this.next?.role == role ? this.next : null;
    return Padding(
      padding: EdgeInsets.only(
        bottom: _toolsBelow
            ? 0
            : next != null
            ? 14
            : 22,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (previous?.role != role)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: role == MessageRole.assistant
                  ? _AgentLine(provider: provider, time: message.createdAt)
                  : const Text(
                      'Activity',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.muted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
            ),
          if (words) ..._answer(context),
          if (message.tools.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: words ? 10 : 0),
              child: _tools(),
            ),
          for (final ask in _asks)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: AskView(ask, provider: provider),
            ),
          // A step on the way to the answer needs no buttons: holding its words
          // copies them.
          if (role == MessageRole.assistant &&
              words &&
              (message.tools.isEmpty
                  ? next == null || !_wordless(next)
                  : next == null && !writing))
            ListenableBuilder(
              listenable: controller.readAloud,
              builder: (context, _) =>
                  controller.readAloud.message == message.id
                  ? _Player(controller.readAloud)
                  : _actions(context),
            ),
        ],
      ),
    );
  }

  /// The agent's words, with a card or a line where it draws.
  List<Widget> _answer(BuildContext context) {
    final target = this.target;
    final parts = message.role == MessageRole.assistant && target != null
        ? canvasParts(message.markdown)
        : const <MessagePart>[];
    if (target == null || !parts.any((part) => part.isCanvas)) {
      return [chatMarkdown(context, controller, message.words)];
    }
    final canvas = controller.earlier.canvas(target);
    final agent = providerName(provider);
    var block = 0;
    return [
      for (final (index, part) in parts.indexed) ...[
        if (index > 0) const SizedBox(height: 8),
        if (part.isCanvas)
          CanvasAnswer(
            canvas: canvas,
            agent: agent,
            message: message.id,
            block: block++,
            part: part,
            writing: writing,
            onOpen: () => showCanvas(context, controller, target, agent: agent),
          )
        else
          chatMarkdown(context, controller, part.text, whole: message.words),
      ],
    ];
  }

  /// One that waits has its card at the end of the chat, where this phone may
  /// answer it.
  Iterable<AskRecord> get _asks => message.asks.where(
    (ask) =>
        ask.state != AskState.pending ||
        controller.snapshot?.access != DeviceAccess.control,
  );

  bool get _toolsAbove =>
      _wordless(message) &&
      previous?.role == message.role &&
      previous!.tools.isNotEmpty &&
      previous!.asks.isEmpty;

  bool get _toolsBelow =>
      message.tools.isNotEmpty &&
      message.asks.isEmpty &&
      next?.role == message.role &&
      _wordless(next!) &&
      next!.tools.isNotEmpty;

  Widget _tools() {
    final above = _toolsAbove, below = _toolsBelow;
    return Container(
      padding: EdgeInsets.fromLTRB(12, above ? 0 : 5, 8, below ? 0 : 5),
      decoration: BoxDecoration(
        color: AppColors.paper,
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(above ? 0 : 14),
          bottom: Radius.circular(below ? 0 : 14),
        ),
      ),
      child: Column(
        children: [for (final tool in message.tools) _ToolRow(tool)],
      ),
    );
  }

  Widget _actions(BuildContext context) {
    final reply = writing ? null : onReplyWithAi;
    final target = this.target;
    return _MessageActions(
      text: message.words,
      drafting:
          target != null &&
          controller.draftingReply == (target: target, message: message.id),
      busy: controller.draftingReply != null,
      onShare: () => controller.gateway
          .share(message.words)
          .catchError(
            (_) =>
                onProblem?.call('Couldn’t open the share window. Try again.'),
          ),
      onListen: writing || controller.talk.running.value
          ? null
          : () {
              controller.voice.done();
              controller.readAloud.start(message, onProblem: onProblem);
            },
      onReply: reply == null ? null : () => reply(const []),
      onExplain: writing || target == null
          ? null
          : () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              useSafeArea: true,
              builder: (_) =>
                  _Explanation(controller, target, message, onReply: reply),
            ),
    );
  }

  /// Claude Code's own notes as lines, then what the owner or another agent
  /// sent this one, or somebody ran in it.
  Widget _sent(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (message.isShell)
        Padding(
          padding: const EdgeInsets.only(bottom: 22),
          child: _Terminal(message, running: writing),
        )
      else if (message.command)
        _command(context),
      for (final note in message.notes) _NoteLine(note, message.createdAt),
      if (!message.command && (!_wordless(message) || message.notes.isEmpty))
        _bubble(context),
    ],
  );

  /// A command of the agent's own is no message to it.
  Widget _command(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 22),
    child: Text.rich(
      TextSpan(
        text: 'You sent ',
        children: [
          TextSpan(
            text: message.markdown,
            style: const TextStyle(
              fontFamily: 'PlexMono',
              color: AppColors.ink,
            ),
          ),
          TextSpan(
            text:
                ' to ${provider.isEmpty ? 'the agent' : providerName(provider)}'
                ' · ${_time(context, message.createdAt)}',
          ),
        ],
      ),
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
      textAlign: TextAlign.center,
      style: const TextStyle(
        fontSize: 12.5,
        height: 1.4,
        color: AppColors.muted,
      ),
    ),
  );

  Widget _bubble(BuildContext context) {
    final framed = FramedPrompt.parse(message.markdown);
    final id = target?.host;
    final host = id == null ? 'the host' : controller.hostName(id);
    final body = _bubbleBody(
      context,
      controller,
      framed?.text ?? message.markdown,
      message.files,
      host,
      target: target,
      onCanvas: target == null
          ? null
          : () => _openSentCanvas(context, controller, target!, provider),
    );
    final place = message.discussed
        ? fromDiscussion
        : filesPlace(message.files, host);
    return _OwnBubble(
      foot: place == null
          ? null
          : MessageFoot('$place · ${_time(context, message.createdAt)}'),
      child: framed == null ? body : _framed(framed, body),
    );
  }

  /// What Atem brought shows its words under a label: a task's with its status
  /// and a way to its card when Tasks lists it, a message's with its sender.
  Widget _framed(FramedPrompt framed, Widget body) {
    final target = this.target;
    final task = target == null || !framed.isTask
        ? null
        : controller
              .conversation(target)
              ?.tasks
              .where((item) => item.id == framed.id)
              .firstOrNull;
    final host = framed.sender.startsWith('host:')
        ? framed.sender.substring(5)
        : null;
    final sender = host == null
        ? 'Message from an agent'
        : 'Message from ${controller.hostName(host)}';
    final label = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          framed.isTask ? Icons.checklist_rounded : Icons.forum_outlined,
          size: 16,
          color: AppColors.olive,
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            !framed.isTask
                ? sender
                : task == null
                ? 'Task'
                : 'Task · ${task.entry.status.label}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.deep,
            ),
          ),
        ),
        if (task != null)
          const Icon(
            Icons.chevron_right_rounded,
            size: 18,
            color: AppColors.deep,
          ),
      ],
    );
    return Column(
      key: ValueKey(('framed-prompt', framed.id)),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (task != null && target != null)
          Semantics(
            button: true,
            label: 'See task in Tasks',
            child: InkWell(
              key: const ValueKey('framed-task-open'),
              borderRadius: BorderRadius.circular(6),
              onTap: () => controller.openChatTab(target, ChatTab.tasks),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: label,
              ),
            ),
          )
        else
          label,
        const SizedBox(height: 4),
        body,
      ],
    );
  }
}

/// The words of one's own message, then its files.
Widget _bubbleBody(
  BuildContext context,
  WorkspaceController controller,
  String text,
  List<ChatFile> files,
  String host, {
  required AgentTarget? target,
  VoidCallback? onCanvas,
}) {
  final words = _LongText(
    text,
    builder: (part) => chatMarkdown(context, controller, part, whole: text),
  );
  if (files.isEmpty) return words;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      if (text.trim().isNotEmpty) ...[words, const SizedBox(height: 6)],
      MessageFiles(
        files,
        host: host,
        coming: controller.comingFile,
        onOpen: (file) => target == null
            ? openChatFile(context, controller.gateway, file)
            : openSentFile(context, controller, target, file),
        onCanvas: onCanvas,
      ),
    ],
  );
}

/// The chat has one canvas, on the device it was sent from.
Future<void> _openSentCanvas(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target,
  String provider,
) async {
  await controller.earlier.read(target);
  if (!context.mounted) return;
  if (controller.earlier.canvas(target).isEmpty) {
    showNote(context, 'This canvas was cleared, or is on another device.');
  } else {
    await showCanvas(
      context,
      controller,
      target,
      agent: provider.isEmpty ? 'The agent' : providerName(provider),
    );
  }
}

class _OwnBubble extends StatelessWidget {
  const _OwnBubble({required this.child, this.foot, this.space = 22});
  final Widget child;
  final Widget? foot;

  /// Left free below.
  final double space;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: space),
    child: LayoutBuilder(
      builder: (context, constraints) => Align(
        alignment: Alignment.centerRight,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.86),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: const BoxDecoration(
                  color: AppColors.sage,
                  borderRadius: BorderRadius.only(
                    topLeft: Radius.circular(18),
                    topRight: Radius.circular(18),
                    bottomLeft: Radius.circular(18),
                    bottomRight: Radius.circular(6),
                  ),
                ),
                child: child,
              ),
              ?foot,
            ],
          ),
        ),
      ),
    ),
  );
}

/// A message the chat doesn't show yet.
class _SendingMessage extends StatelessWidget {
  const _SendingMessage({
    super.key,
    required this.controller,
    required this.target,
    required this.provider,
    required this.message,
  });
  final WorkspaceController controller;
  final AgentTarget target;
  final String provider;
  final SendingMessage message;

  @override
  Widget build(BuildContext context) {
    final host = controller.hostName(target.host);
    return _OwnBubble(
      // The line's buttons reach below it.
      space:
          message.state == SendingState.sent ||
              message.state == SendingState.queued ||
              message.state == SendingState.kept && !message.canCancel
          ? 22
          : 4,
      foot: SendingLine(
        message: message,
        part: controller.sendingPart(message),
        host: host,
        agent: provider.isEmpty ? 'The agent' : providerName(provider),
        arrived: _time(context, controller.arrivedAt(message)),
        onCancel: () => controller.cancelFiles(target, message),
        onRetry: ({required takeover}) => message.isCommand
            ? controller.runCommand(
                target,
                message.text,
                again: message,
                confirm: (asked) =>
                    _confirmInChat(context, controller, target, asked),
              )
            : controller.retryFiles(message, takeover: takeover),
        onAnyway: () => controller.sendAnyway(target),
      ),
      child: message.isCommand
          ? Text(message.text, style: MessageBox.command)
          : _bubbleBody(
              context,
              controller,
              message.text,
              message.files,
              host,
              target: target,
              onCanvas: () =>
                  _openSentCanvas(context, controller, target, provider),
            ),
    );
  }
}

String _time(BuildContext context, DateTime time) => activityTime(
  time,
  DateTime.now(),
  MaterialLocalizations.of(context),
  use24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
);

/// What a background command, agent or monitor of Claude Code came to.
class _NoteLine extends StatelessWidget {
  const _NoteLine(this.note, this.time);
  final ChatNote note;
  final DateTime time;

  @override
  Widget build(BuildContext context) {
    final (icon, label) = switch (note.outcome) {
      NoteOutcome.done => (Icons.check_rounded, 'Completed'),
      NoteOutcome.failed => (Icons.close_rounded, 'Failed'),
      NoteOutcome.news => (Icons.notifications_none_rounded, 'Update'),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 22),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              icon,
              size: 14,
              color: AppColors.muted,
              semanticLabel: label,
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              '${note.summary} · ${_time(context, time)}',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: AppColors.muted,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Who replies, and since when.
class _AgentLine extends StatelessWidget {
  const _AgentLine({required this.provider, this.time});
  final String provider;
  final DateTime? time;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      ProviderSymbol(provider: provider, size: 22),
      const SizedBox(width: 8),
      Text(
        provider.isEmpty
            ? 'Agent'
            : '${provider[0].toUpperCase()}${provider.substring(1)}',
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
      if (time case final time?) ...[
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            _time(context, time),
            style: const TextStyle(fontSize: 12, color: AppColors.muted),
          ),
        ),
      ],
    ],
  );
}

/// Agents often put an address in code marks; it's a link all the same.
class _CodeLink extends md.InlineSyntax {
  _CodeLink() : super(r'`(https?://[^\s`]+)`', startCharacter: 0x60);

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(
      md.Element.text('a', match[1]!)..attributes['href'] = match[1]!,
    );
    return true;
  }
}

/// [whole]: the message a folded [text] is part of.
Widget chatMarkdown(
  BuildContext context,
  WorkspaceController controller,
  String text, {
  String? whole,
}) => SelectionArea(
  contextMenuBuilder: (_, selection) =>
      AdaptiveTextSelectionToolbar.buttonItems(
        anchors: selection.contextMenuAnchors,
        buttonItems: [
          // Second, so a narrow menu doesn't fold it away.
          ...selection.contextMenuButtonItems.take(1),
          ContextMenuButtonItem(
            label: 'Copy message',
            onPressed: () {
              Clipboard.setData(ClipboardData(text: whole ?? text));
              selection.hideToolbar();
            },
          ),
          ...selection.contextMenuButtonItems.skip(1),
        ],
      ),
  child: MarkdownBody(
    data: text,
    imageBuilder: (_, _, alt) => Text(
      alt?.isNotEmpty == true ? '[Image: $alt]' : '[Image]',
      style: const TextStyle(
        color: AppColors.muted,
        fontStyle: FontStyle.italic,
      ),
    ),
    inlineSyntaxes: [_CodeLink()],
    onTapLink: (shown, href, _) => _openLink(context, controller, shown, href),
    styleSheet: MarkdownStyleSheet(
      p: const TextStyle(fontSize: 15.5, height: 1.5, color: AppColors.ink),
      pPadding: EdgeInsets.zero,
      blockSpacing: 9,
      listBullet: const TextStyle(
        fontSize: 15.5,
        height: 1.5,
        color: AppColors.olive,
      ),
      code: const TextStyle(
        fontFamily: 'PlexMono',
        fontSize: 13,
        height: 1.5,
        color: AppColors.deep,
        backgroundColor: AppColors.paper,
      ),
      codeblockPadding: const EdgeInsets.all(12),
      codeblockDecoration: BoxDecoration(
        color: AppColors.paper,
        border: Border.all(color: AppColors.line),
        borderRadius: BorderRadius.circular(12),
      ),
      blockquotePadding: const EdgeInsets.fromLTRB(12, 2, 0, 2),
      blockquoteDecoration: const BoxDecoration(
        border: Border(left: BorderSide(color: AppColors.line, width: 3)),
      ),
      tableHead: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      tableHeadAlign: TextAlign.left,
      tableBody: const TextStyle(fontSize: 14, height: 1.4),
      tableCellsPadding: const EdgeInsets.symmetric(
        horizontal: 10,
        vertical: 8,
      ),
      tableBorder: TableBorder.all(
        color: AppColors.line,
        borderRadius: BorderRadius.circular(10),
      ),
      horizontalRuleDecoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AppColors.line)),
      ),
      h1: const TextStyle(fontSize: 21, fontWeight: FontWeight.w600),
      h2: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
      h3: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      a: const TextStyle(
        color: AppColors.deep,
        decoration: TextDecoration.underline,
      ),
    ),
  ),
);

/// Under an agent's reply: Copy, Share and Listen, then Reply with AI, which
/// drafts an answer in the message box, and Explain with AI, which opens
/// [_Explanation].
class _MessageActions extends StatefulWidget {
  const _MessageActions({
    required this.text,
    required this.drafting,
    required this.busy,
    required this.onShare,
    this.onListen,
    this.onReply,
    this.onExplain,
  });
  final String text;

  /// The AI is writing the answer to this message.
  final bool drafting;

  /// The AI is writing one to some message.
  final bool busy;
  final VoidCallback onShare;
  final VoidCallback? onListen;
  final VoidCallback? onReply;
  final VoidCallback? onExplain;
  @override
  State<_MessageActions> createState() => _MessageActionsState();
}

class _MessageActionsState extends State<_MessageActions> {
  Timer? _copied;

  @override
  void dispose() {
    _copied?.cancel();
    super.dispose();
  }

  void _copy() {
    Clipboard.setData(ClipboardData(text: widget.text));
    _copied?.cancel();
    setState(() {
      _copied = Timer(
        const Duration(seconds: 2),
        () => setState(() => _copied = null),
      );
    });
  }

  @override
  Widget build(BuildContext context) => Transform.translate(
    offset: const Offset(-8, 2),
    // Where all five don't fit, the two with words go to the next line
    // together.
    child: Wrap(
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _SmallIcon(
              icon: _copied == null ? Icons.copy_outlined : Icons.check,
              label: _copied == null ? 'Copy' : 'Copied',
              onPressed: _copy,
            ),
            _SmallIcon(
              icon: Icons.ios_share,
              label: 'Share',
              onPressed: widget.onShare,
            ),
            if (widget.onListen case final listen?)
              _SmallIcon(
                icon: Icons.volume_up_outlined,
                label: 'Listen',
                onPressed: listen,
              ),
          ],
        ),
        Wrap(
          children: [
            if (widget.drafting)
              _action(
                icon: const SizedBox.square(
                  dimension: 13,
                  child: CircularProgressIndicator(strokeWidth: 1.5),
                ),
                label: 'Writing a reply…',
              )
            else if (widget.onReply case final reply?)
              _action(
                icon: const Icon(Icons.auto_awesome_outlined, size: 15),
                label: 'Reply with AI',
                onPressed: widget.busy ? null : reply,
              ),
            if (widget.onExplain case final explain?)
              _action(
                icon: const Icon(Icons.lightbulb_outline, size: 16),
                label: 'Explain with AI',
                onPressed: explain,
              ),
          ],
        ),
      ],
    ),
  );

  Widget _action({
    required Widget icon,
    required String label,
    VoidCallback? onPressed,
  }) => TextButton(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: AppColors.muted,
      disabledForegroundColor: AppColors.muted,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      minimumSize: const Size(0, 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        icon,
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            label,
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
          ),
        ),
      ],
    ),
  );
}

class _SmallIcon extends StatelessWidget {
  const _SmallIcon({
    required this.icon,
    required this.label,
    required this.onPressed,
  });
  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: label,
    onPressed: onPressed,
    icon: Icon(icon, size: 17),
    color: AppColors.muted,
    padding: EdgeInsets.zero,
    style: IconButton.styleFrom(
      fixedSize: const Size(33, 32),
      minimumSize: Size.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
  );
}

/// Stands where the actions were while their message is read aloud.
class _Player extends StatelessWidget {
  const _Player(this.reading);
  final ReadAloud reading;

  @override
  Widget build(BuildContext context) {
    final speed = '${reading.speed}'.replaceFirst('.0', '');
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(top: 6),
        padding: const EdgeInsets.symmetric(horizontal: 4),
        decoration: BoxDecoration(
          color: AppColors.sage,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _button(
              label: reading.paused ? 'Continue' : 'Pause',
              onPressed: reading.paused ? reading.resume : reading.pause,
              child: Icon(
                reading.paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                size: 19,
              ),
            ),
            const Flexible(
              child: Text(
                'Reading aloud',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
            _button(
              label: 'Speed $speed×',
              onPressed: reading.nextSpeed,
              child: ExcludeSemantics(
                child: Text('$speed×', style: const TextStyle(fontSize: 13)),
              ),
            ),
            _button(
              label: 'Stop',
              onPressed: reading.stop,
              child: const Icon(Icons.close_rounded, size: 18),
            ),
          ],
        ),
      ),
    );
  }

  Widget _button({
    required String label,
    required VoidCallback onPressed,
    required Widget child,
  }) => IconButton(
    tooltip: label,
    onPressed: onPressed,
    icon: child,
    color: AppColors.ink,
    padding: const EdgeInsets.symmetric(horizontal: 6),
    style: IconButton.styleFrom(
      minimumSize: const Size(38, 36),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
  );
}

/// What a message says in plain words, and the owner's own questions about
/// it. Closing it forgets them.
class _Explanation extends StatefulWidget {
  const _Explanation(
    this.controller,
    this.target,
    this.message, {
    this.onReply,
  });
  final WorkspaceController controller;
  final AgentTarget target;
  final ChatMessage message;
  final ValueChanged<List<AiAsked>>? onReply;
  @override
  State<_Explanation> createState() => _ExplanationState();
}

/// [question] is null for the explanation itself.
class _Round {
  _Round(this.question);
  final String? question;
  final key = GlobalKey();
  String? answer;
  String? problem;
}

class _ExplanationState extends State<_Explanation> {
  final _box = TextEditingController();
  final _scroll = ScrollController();
  final _rounds = [_Round(null)];

  @override
  void initState() {
    super.initState();
    unawaited(_answer(_rounds.single));
  }

  @override
  void dispose() {
    _box.dispose();
    _scroll.dispose();
    super.dispose();
  }

  bool get _waiting =>
      _rounds.last.answer == null && _rounds.last.problem == null;

  List<AiAsked> get _asked => [
    for (final round in _rounds)
      if ((round.question, round.answer) case (final question?, final answer?))
        (question: question, answer: answer),
  ];

  Future<void> _answer(_Round round) async {
    final (:text, :problem) = await widget.controller.explain(
      widget.target,
      widget.message,
      asked: [
        // A further question can be about the explanation.
        if ((round.question, _rounds.first) case (
          _?,
          _Round(question: null, :final answer?),
        ))
          (question: 'Explain this message.', answer: answer),
        ..._asked,
      ],
      question: round.question,
    );
    if (!mounted) return;
    setState(() {
      round.answer = text;
      round.problem = problem;
      if (problem != null && _box.text.isEmpty) {
        _box.text = round.question ?? '';
      }
    });
    if (round.question != null) _show(round);
  }

  void _ask() {
    final round = _Round(_box.text.trim());
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _box.clear();
      _rounds
        ..removeWhere((round) => round.problem != null)
        ..add(round);
    });
    unawaited(_answer(round));
    _show(round);
  }

  /// Glides to the question, so its answer is read from the start.
  void _show(_Round round) => WidgetsBinding.instance.addPostFrameCallback((_) {
    final shown = round.key.currentContext?.findRenderObject();
    if (shown == null || !_scroll.hasClients) return;
    final top = RenderAbstractViewport.of(shown).getOffsetToReveal(shown, 0);
    unawaited(glide(_scroll.position, top.offset - 10));
  });

  void _writeReply() {
    final asked = _asked;
    Navigator.pop(context);
    widget.onReply!(asked);
  }

  @override
  Widget build(BuildContext context) {
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return LayoutBuilder(
      builder: (context, space) => Container(
        height: math.min(space.maxHeight, space.maxHeight * .72 + keyboard),
        padding: EdgeInsets.only(
          bottom: keyboard + MediaQuery.paddingOf(context).bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(
              title: 'Explain with AI',
              hint: 'Only you see this. The agent doesn’t.',
              onClose: () => Navigator.pop(context),
            ),
            const Divider(height: 1),
            Expanded(
              child: SingleChildScrollView(
                controller: _scroll,
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.only(left: 10),
                      margin: const EdgeInsets.only(bottom: 12),
                      decoration: const BoxDecoration(
                        border: Border(
                          left: BorderSide(color: AppColors.line, width: 3),
                        ),
                      ),
                      child: Text(
                        plainLine(widget.message.words),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: AppColors.muted,
                        ),
                      ),
                    ),
                    for (final round in _rounds) _round(round),
                    if (!_waiting &&
                        _asked.isNotEmpty &&
                        widget.onReply != null)
                      ListenableBuilder(
                        listenable: widget.controller,
                        builder: (context, _) => OutlinedButton(
                          onPressed: widget.controller.draftingReply == null
                              ? _writeReply
                              : null,
                          child: const Text('Write my reply'),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: MessageBox(
                fieldKey: const ValueKey('explain-question'),
                controller: _box,
                hint: 'Ask about this message',
                maxLength: 4000,
                buttons: (written) => [
                  sendButton(
                    tooltip: 'Ask',
                    onPressed: written && !_waiting ? _ask : null,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _round(_Round round) => Column(
    key: round.key,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (round.question case final question?)
        Align(
          alignment: Alignment.centerRight,
          child: Container(
            margin: const EdgeInsets.only(left: 40, top: 4, bottom: 12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: AppColors.sage,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(
              question,
              style: const TextStyle(fontSize: 15, height: 1.45),
            ),
          ),
        ),
      if (round.answer case final answer?)
        chatMarkdown(context, widget.controller, answer)
      else if (round.problem case final problem?)
        Text(problem, style: const TextStyle(color: AppColors.muted))
      else
        const Row(
          children: [
            SizedBox.square(
              dimension: 15,
              child: CircularProgressIndicator(strokeWidth: 1.5),
            ),
            SizedBox(width: 10),
            Text(
              'Reading the message…',
              style: TextStyle(color: AppColors.muted),
            ),
          ],
        ),
      const SizedBox(height: 14),
    ],
  );
}

/// A tool the agent used, on one line: its name, then the command or file. A
/// tap shows all of it.
class _ToolRow extends StatefulWidget {
  const _ToolRow(this.tool);
  final ToolActivity tool;

  @override
  State<_ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<_ToolRow> {
  bool open = false;

  static IconData _icon(String tool) => switch (tool.toLowerCase()) {
    'bash' || 'shell' || 'exec_command' => Icons.terminal_rounded,
    'read' => Icons.description_outlined,
    'write' ||
    'edit' ||
    'multiedit' ||
    'notebookedit' ||
    'apply_patch' => Icons.edit_outlined,
    'glob' || 'grep' => Icons.search_rounded,
    'webfetch' || 'websearch' || 'web_search' => Icons.public_rounded,
    _ => Icons.build_outlined,
  };

  // What a command begins with to set itself up: a folder or a variable.
  static final _setup = RegExp(
    r'^(?:(?:cd\s+\S+|(?:export\s+)?\w+=[^\s;&]*)\s*(?:&&|;)\s*)+(?=\S)',
  );
  static final _home = RegExp(r'/(?:home|Users)/[^/\s]+(?=/)');

  /// What tells it from the others: a command without its setup, or the end
  /// of a long path.
  static String _preview(String detail) {
    final parts = detail.split('/');
    return detail.startsWith('/') && parts.length > 3 && !detail.contains(' ')
        ? '…/${parts.sublist(parts.length - 2).join('/')}'
        : detail.replaceFirst(_setup, '').replaceAll(_home, '~');
  }

  @override
  Widget build(BuildContext context) {
    final detail = widget.tool.detail.trim();
    const mono = TextStyle(
      fontFamily: 'PlexMono',
      fontSize: 12,
      height: 1.4,
      color: AppColors.muted,
    );
    return Semantics(
      button: detail.isNotEmpty,
      expanded: detail.isEmpty ? null : open,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: detail.isEmpty ? null : () => setState(() => open = !open),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    _icon(widget.tool.title),
                    size: 15,
                    color: AppColors.olive,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    flex: detail.isEmpty ? 1 : 0,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: detail.isEmpty ? double.infinity : 130,
                      ),
                      child: Text(
                        widget.tool.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                  if (detail.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: open
                          ? const SizedBox.shrink()
                          : Text(
                              _preview(detail),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: mono,
                            ),
                    ),
                    Icon(
                      open
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 17,
                      color: AppColors.muted,
                    ),
                  ],
                ],
              ),
              if (open)
                Padding(
                  padding: const EdgeInsets.fromLTRB(23, 4, 4, 2),
                  child: SelectionArea(
                    child: Text(
                      detail,
                      style: mono.copyWith(color: AppColors.ink),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// What somebody ran in the agent with `!`, as a terminal shows it: the
/// command, then what it printed.
class _Terminal extends StatelessWidget {
  const _Terminal(this.message, {required this.running});
  final ChatMessage message;

  /// Unless its output is there already.
  final bool running;

  static const _text = TextStyle(
    fontFamily: 'PlexMono',
    fontSize: 12.5,
    height: 1.5,
    color: Color(0xFFF1F3EC),
  );
  static const _prompt = Color(0xFFA3C585);
  static const _quiet = Color(0xFFBCC5B6);

  @override
  Widget build(BuildContext context) {
    final output = message.output;
    // Not its line breaks at the ends. Spaces at the start may line it up.
    final printed = CommandOutput.columns(
      output?.text.replaceAll(RegExp(r'^\n+|\n+$'), '') ?? '',
    );
    final isBlank = printed.trim().isEmpty;
    final code = output?.exitCode ?? 0;
    final state = output == null && running
        ? 'Running'
        : code != 0
        ? 'Exit $code'
        : null;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 13),
      decoration: BoxDecoration(
        color: AppColors.ink,
        borderRadius: BorderRadius.circular(14),
      ),
      child: SelectionArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // The arrow itself, not its square, starts the line.
                Transform.translate(
                  offset: const Offset(-6, 0),
                  child: const Icon(
                    Icons.chevron_right_rounded,
                    size: 19,
                    color: _prompt,
                    semanticLabel: 'Command',
                  ),
                ),
                Expanded(
                  child: Text(
                    message.markdown.substring(1).trimLeft(),
                    style: _text.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                if (state != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: Text(
                      state,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.5625,
                        color: code != 0 ? const Color(0xFFF2A79D) : _quiet,
                      ),
                    ),
                  ),
              ],
            ),
            if (output != null)
              _Printed(
                isBlank ? 'No output' : printed,
                style: isBlank
                    ? const TextStyle(fontSize: 12.5, color: _quiet)
                    : _text.copyWith(color: _quiet),
                button: _prompt,
              ),
          ],
        ),
      ),
    );
  }
}

/// What a command printed. Much of it starts folded.
class _Printed extends StatefulWidget {
  const _Printed(this.text, {required this.style, required this.button});
  final String text;
  final TextStyle style;
  final Color button;

  @override
  State<_Printed> createState() => _PrintedState();
}

class _PrintedState extends State<_Printed> {
  bool open = false;

  /// How it starts, or null when folding away the rest would be more in the
  /// way than the text.
  late final _start = () {
    final lines = widget.text.split('\n');
    if (lines.length <= 9 && widget.text.length <= 600) return null;
    final start = lines.take(6).join('\n');
    return start.length > 400 ? '${start.substring(0, 400)}…' : start;
  }();

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(open ? widget.text : _start ?? widget.text, style: widget.style),
      if (_start != null)
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: widget.button,
            padding: EdgeInsets.zero,
            minimumSize: const Size(44, 32),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            textStyle: const TextStyle(
              fontFamily: 'PlexSans',
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
          onPressed: () => setState(() => open = !open),
          child: Text(open ? 'Show less' : 'Show all'),
        ),
    ],
  );
}

/// A long message starts folded, so the reply after it is near.
class _LongText extends StatefulWidget {
  const _LongText(this.text, {required this.builder});
  final String text;
  final Widget Function(String text) builder;

  @override
  State<_LongText> createState() => _LongTextState();
}

class _LongTextState extends State<_LongText> {
  static const _lines = 8;
  static const _length = 300;
  bool open = false;

  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    final lines = text.split('\n');
    // Folding away only a little would be more in the way than the text.
    if (text.length <= _length * 2 && lines.length <= _lines * 2) {
      return widget.builder(text);
    }
    var start = lines.take(_lines).join('\n');
    if (start.length > _length) {
      start = String.fromCharCodes(start.runes.take(_length));
      final word = start.lastIndexOf(RegExp(r'\s'));
      if (word > _length ~/ 2) start = start.substring(0, word);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        widget.builder(open ? text : '${start.trimRight()}…'),
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: AppColors.deep,
            padding: EdgeInsets.zero,
            minimumSize: const Size(0, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: () => setState(() => open = !open),
          child: Text(open ? 'Show less' : 'Show all'),
        ),
      ],
    );
  }
}

class _AgentWorking extends StatelessWidget {
  const _AgentWorking({
    super.key,
    required this.provider,
    required this.replying,
  });
  final String provider;

  /// Its reply has begun above, so it isn't headed again.
  final bool replying;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!replying) ...[
          _AgentLine(provider: provider),
          const SizedBox(height: 10),
        ],
        const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            WorkingFace(),
            SizedBox(width: 9),
            Text(
              'Working…',
              style: TextStyle(fontSize: 14, color: AppColors.muted),
            ),
          ],
        ),
      ],
    ),
  );
}

/// Opens the address the reader tapped. One behind other words is shown first.
Future<void> _openLink(
  BuildContext context,
  WorkspaceController controller,
  String shown,
  String? href,
) async {
  final uri = Uri.tryParse(href ?? '');
  if (uri == null ||
      !const ['https', 'http'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return;
  }
  if (Uri.tryParse(shown) == uri) return controller.openExternal(uri);
  final open = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Open in browser?'),
      content: SelectableText(uri.toString()),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Open link'),
        ),
      ],
    ),
  );
  if (open == true) await controller.openExternal(uri);
}

class ApprovalCard extends StatelessWidget {
  const ApprovalCard({
    super.key,
    required this.controller,
    required this.request,
  });
  final WorkspaceController controller;
  final ApprovalRequest request;
  @override
  Widget build(BuildContext context) {
    if (request.ask != null) {
      return QuestionCard(controller: controller, request: request);
    }
    final pending = request.isPending(controller.now());
    final enabled =
        pending && request.canAnswer && controller.canReview(request.target);
    final card = QuietCard(
      color: pending ? const Color(0xFFFBF8EF) : AppColors.sage,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                pending
                    ? Icons.verified_user_outlined
                    : Icons.check_circle_outline,
                size: 18,
                color: pending ? AppColors.amber : AppColors.olive,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  pending
                      ? request.receipt?.label ?? 'Needs your approval'
                      : request.state == ApprovalState.autoAllowed
                      ? 'Allowed by a session rule'
                      : request.closeReason ??
                            (request.state == ApprovalState.pending
                                ? 'Expired'
                                : 'Already answered'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            request.summary,
            style: const TextStyle(fontSize: 12, height: 1.6),
          ),
          if (request.command.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: CodeLabel(request.command),
            ),
          if (pending)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: enabled
                      ? () => controller.answer(request, 'allowOnce')
                      : null,
                  child: const Text('Allow once'),
                ),
                if (request.rules.isNotEmpty)
                  OutlinedButton(
                    onPressed: enabled ? () => _always(context) : null,
                    child: const Text('Always allow'),
                  ),
                TextButton(
                  onPressed: enabled ? () => _deny(context) : null,
                  child: const Text('Deny'),
                ),
              ],
            ),
        ],
      ),
    );
    if (!pending) return card;
    return GestureDetector(
      key: ValueKey(request.reviewId),
      excludeFromSemantics: true,
      onTap: () => unawaited(controller.markApprovalSeen(request)),
      child: card,
    );
  }

  Future<void> _always(BuildContext context) async {
    unawaited(controller.markApprovalSeen(request));
    final rule = await showDialog<ApprovalRule>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Always allow this rule?'),
        content: RevealNewContent(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Choose the exact rule offered by this agent.'),
                for (final rule in request.rules)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      rule.label,
                      style: const TextStyle(
                        fontFamily: 'PlexMono',
                        fontSize: 12,
                      ),
                    ),
                    subtitle: Text('Scope: ${rule.scope}'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.pop(context, rule),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    if (rule != null) {
      await controller.answer(request, 'allowAlways', rule: rule);
    }
  }

  Future<void> _deny(BuildContext context) async {
    unawaited(controller.markApprovalSeen(request));
    final message = TextEditingController();
    final deny = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Deny this request?'),
        content: TextField(
          controller: message,
          minLines: 2,
          maxLines: 4,
          maxLength: Ask.maximumWords,
          decoration: const InputDecoration(
            labelText: 'Message to the agent (optional)',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Deny'),
          ),
        ],
      ),
    );
    final text = message.text;
    message.dispose();
    if (deny == true) {
      await controller.answer(
        request,
        'deny',
        message: text.isEmpty ? null : text,
      );
    }
  }
}

Future<void> showConversationSwitcher(
  BuildContext context,
  WorkspaceController controller,
) async {
  final box = context.findRenderObject() as RenderBox?;
  final anchor = box?.localToGlobal(Offset.zero) ?? Offset.zero;
  await showDialog<void>(
    context: context,
    anchorPoint: anchor,
    builder: (context) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 520),
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(22, 22, 22, 14),
                child: Text(
                  'Switch chat',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w500),
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: RevealNewContent(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final chat in controller.recentChats)
                        ListTile(
                          leading: ProviderSymbol(provider: chat.provider),
                          title: Text(
                            chat.name,
                            style: const TextStyle(fontSize: 13),
                          ),
                          subtitle: Text(
                            [
                              if (chat.provider.isNotEmpty) chat.provider,
                              controller.hostName(chat.target.host),
                            ].join(' · '),
                            style: const TextStyle(fontSize: 10),
                          ),
                          trailing: chat.target == controller.selected
                              ? const Icon(Icons.check, size: 18)
                              : null,
                          onTap: () {
                            Navigator.pop(context);
                            if (chat.agent != null) {
                              controller.selectConversation(chat.target);
                            } else {
                              controller.reopenChat(chat.target);
                            }
                          },
                        ),
                    ],
                  ),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.dns_outlined),
                title: const Text('Show all agents'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.pop(context);
                  controller.selectTab(WorkspaceTab.agents);
                },
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// "C12M43D84", or the same in words, with what is high in red.
class HostLoadText extends StatelessWidget {
  const HostLoadText(this.parts, {super.key, this.inWords = false});
  final List<HostLoadPart> parts;
  final bool inWords;

  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      children: [
        for (final (index, part) in parts.indexed) ...[
          if (inWords && index > 0) const TextSpan(text: ' · '),
          TextSpan(
            text: inWords ? part.words : part.short,
            style: part.high
                ? TextStyle(color: Theme.of(context).colorScheme.error)
                : null,
          ),
        ],
      ],
    ),
    maxLines: inWords ? null : 1,
    style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
    semanticsLabel: parts.map((part) => part.words).join(', '),
  );
}

/// Which of the two stand above the message box once words are in it.
class _AboveTheBox extends StatelessWidget {
  const _AboveTheBox(this.earlier);
  final Earlier earlier;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: earlier,
    builder: (_, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionLabel('Above the message box'),
        for (final (rewrite, title, detail) in const [
          (AiAction.polish, 'Polish', 'Makes a clear message of your words.'),
          (
            AiAction.translate,
            'Translate',
            'Puts your words into another language.',
          ),
        ])
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(title),
            subtitle: Text(detail),
            trailing: RowSwitch(
              label: title,
              value: earlier.shows(rewrite),
              onChanged: (on) => earlier.show(rewrite, on),
            ),
          ),
        const Text(
          'For all chats on this phone.',
          style: TextStyle(fontSize: 12, color: AppColors.muted),
        ),
      ],
    ),
  );
}

Future<void> showAgentDetails(
  BuildContext context,
  WorkspaceController controller,
  AgentSummary agent,
) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (sheetContext) => ListenableBuilder(
    listenable: controller,
    builder: (_, _) => RevealNewContent(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 6, 22, 26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!agent.chatAvailable) ...[
              const Text(
                'Agent access',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 20),
            ],
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: ProviderSymbol(provider: agent.provider),
              title: Text(agent.name),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(controller.hostName(agent.target.host)),
                  if (controller.load(agent.target) case final load?)
                    HostLoadText(load, inWords: true),
                ],
              ),
              trailing: const Icon(Icons.swap_horiz),
              onTap: () {
                Navigator.pop(sheetContext);
                showConversationSwitcher(context, controller);
              },
              onLongPress: () {
                Navigator.pop(sheetContext);
                showConversationSwitcher(context, controller);
              },
            ),
            const Text(
              'Touch and hold to switch chats',
              style: TextStyle(fontSize: 10, color: AppColors.muted),
            ),
            if (!agent.chatAvailable)
              for (final request in controller.pendingApprovals.where(
                (row) => row.target == agent.target,
              ))
                ApprovalCard(request: request, controller: controller),
            if (agent.chatAvailable) _AboveTheBox(controller.earlier),
            const SectionLabel('Approval rules'),
            for (final item
                in controller.snapshot?.rules.where(
                      (item) => item.target == agent.target,
                    ) ??
                    <SessionRule>[])
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  item.rule.label,
                  style: const TextStyle(fontFamily: 'PlexMono', fontSize: 11),
                ),
                subtitle: Text('Scope: ${item.rule.scope}'),
                trailing: TextButton(
                  onPressed:
                      item.canRevoke && controller.canReview(agent.target)
                      ? () => controller.revokeRule(item)
                      : null,
                  child: const Text('Revoke'),
                ),
              ),
            if (!(controller.snapshot?.rules.any(
                  (item) => item.target == agent.target,
                ) ??
                false))
              const Text(
                'No always-allow rules are active.',
                style: TextStyle(fontSize: 12, color: AppColors.muted),
              ),
            const SizedBox(height: 14),
            if (controller.conversation(agent.target)?.requestControlAttachment
                case final attachment?)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.pan_tool_outlined, size: 20),
                title: const Text('Request control'),
                onTap:
                    controller.selected == agent.target &&
                        controller.canReview(agent.target)
                    ? () async {
                        final granted = await controller.requestControl(
                          agent.target,
                          attachment,
                        );
                        if (granted == false &&
                            sheetContext.mounted &&
                            ModalRoute.of(sheetContext)?.isCurrent == true &&
                            controller.selected == agent.target &&
                            controller.host(agent.target.host)?.attachment ==
                                attachment) {
                          await showDialog<void>(
                            context: sheetContext,
                            builder: (context) => AlertDialog(
                              title: const Text('Control unavailable'),
                              content: const Text(
                                'The phone could not confirm control. If another device holds it, release control there and try again.',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(context),
                                  child: const Text('OK'),
                                ),
                              ],
                            ),
                          );
                        }
                      }
                    : null,
              ),
            if (controller.conversation(agent.target)?.controlLease
                case final lease?) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.pan_tool_outlined, size: 20),
                title: const Text('Release control'),
                subtitle: const Text(
                  'Let another device control this agent while you keep reading.',
                ),
                onTap:
                    controller.selected == agent.target &&
                        controller.canOperate(agent.target)
                    ? () => controller.releaseControl(agent.target, lease)
                    : null,
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.stop_circle_outlined, size: 20),
                title: const Text('Stop agent'),
                onTap:
                    controller.selected == agent.target &&
                        controller.canOperate(agent.target)
                    ? () => _confirmStop(sheetContext, controller, agent, lease)
                    : null,
              ),
            ],
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.history, size: 20),
              title: const Text(
                'Activity & request status',
                style: TextStyle(fontSize: 13),
              ),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () {
                Navigator.pop(sheetContext);
                _activity(context, controller, agent);
              },
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text(
                'Connection details',
                style: TextStyle(fontSize: 12),
              ),
              children: [
                SelectableText(
                  '${agent.target.host}\nSession: ${agent.target.session}\nProcess: ${agent.target.processGeneration}',
                  style: const TextStyle(fontFamily: 'PlexMono', fontSize: 10),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  ),
);

Future<void> _confirmStop(
  BuildContext sheet,
  WorkspaceController controller,
  AgentSummary agent,
  String lease,
) async {
  final scope = controller.snapshot?.context;
  if (scope == null) return;
  final host = controller.hostName(agent.target.host);
  final confirmed = await showDialog<bool>(
    context: sheet,
    builder: (context) => AlertDialog(
      title: Text('Stop ${agent.name}?'),
      content: Text(
        'This ends the running agent process on $host and any work it is doing.',
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Stop agent'),
        ),
      ],
    ),
  );
  if (confirmed != true ||
      !sheet.mounted ||
      ModalRoute.of(sheet)?.isCurrent != true) {
    return;
  }
  final answer = await controller.stopAgent(scope, agent.target, lease);
  if (!sheet.mounted ||
      controller.snapshot?.context != scope ||
      ModalRoute.of(sheet)?.isCurrent != true) {
    return;
  }
  // Shown from the root overlay, so it stays as the sheet closes.
  showNote(sheet, switch (answer?.status) {
    null => controller.error ?? 'Control changed. Review the agent again.',
    'completed' => 'Agent stopped',
    final status when wentThrough(status) => 'Stopping the agent…',
    _ => 'Couldn’t stop the agent: ${_reason(answer!)}',
  }, problem: answer == null || !wentThrough(answer.status));
  Navigator.pop(sheet);
}

/// A request the host took, or is still taking.
bool wentThrough(String status) =>
    const {'pending', 'accepted', 'executing', 'completed'}.contains(status);

String _reason(CommandResult result) =>
    result.detail ??
    ChatRequestStatus(result.requestId, result.status, null).label;

Future<void> _activity(
  BuildContext context,
  WorkspaceController controller,
  AgentSummary agent,
) async {
  final request = TextEditingController();
  CommandResult? result;
  final contextID = controller.snapshot?.context;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final current = controller.agent(agent.target);
          if (current == null || controller.snapshot?.context != contextID) {
            return const Padding(
              padding: EdgeInsets.all(22),
              child: Text('Reconnect to view this activity.'),
            );
          }
          final conversation = controller.conversation(current.target);
          return RevealNewContent(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                22,
                6,
                22,
                24 + MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Activity & request status',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 18),
                  AgentStatus(agent: current),
                  const SizedBox(height: 20),
                  for (final message
                      in conversation?.messages ?? <ChatMessage>[])
                    if (message.markdown.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          message.words,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12, height: 1.6),
                        ),
                      ),
                  if (conversation?.requests.isNotEmpty == true) ...[
                    const SectionLabel('Recent requests'),
                    for (final item in conversation!.requests)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(switch (item.kind) {
                          'interrupt' => 'Interrupt · ${item.label}',
                          'stop' => 'Stop agent · ${item.label}',
                          'model' => 'Switch model · ${item.label}',
                          _ => item.label,
                        }),
                        subtitle: Text(
                          item.id,
                          style: const TextStyle(
                            fontFamily: 'PlexMono',
                            fontSize: 10,
                          ),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: controller.busy
                            ? null
                            : () async {
                                final value = await controller.lookup(
                                  current.target,
                                  item.id,
                                );
                                if (context.mounted &&
                                    controller.snapshot?.context == contextID) {
                                  setState(() => result = value);
                                }
                              },
                      ),
                  ],
                  const SectionLabel('Receipt lookup'),
                  const Text(
                    'Check the outcome of an existing request. A lookup never sends it again.',
                    style: TextStyle(
                      color: AppColors.muted,
                      fontSize: 12,
                      height: 1.7,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: request,
                    decoration: const InputDecoration(labelText: 'Request ID'),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton(
                    onPressed: controller.busy
                        ? null
                        : () async {
                            if (request.text.trim().isEmpty) return;
                            final value = await controller.lookup(
                              agent.target,
                              request.text,
                            );
                            if (context.mounted &&
                                controller.snapshot?.context == contextID) {
                              setState(() => result = value);
                            }
                          },
                    child: const Text('Check receipt'),
                  ),
                  if (result != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        '${result!.status}\n${result!.detail ?? ''}',
                        style: const TextStyle(fontSize: 12, height: 1.7),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
  request.dispose();
}
