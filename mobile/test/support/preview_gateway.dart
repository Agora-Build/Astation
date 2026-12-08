import 'dart:async';

import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';

/// In-memory hosts and agents for the interactive design preview and Flutter tests.
class PreviewGateway implements AstationGateway {
  @override
  Future<void> removeRevokedIntegration(
    WorkspaceSnapshot state,
    String integration,
    IntegrationRemoval removal,
    int id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );

  @override
  Future<void> approveIntegrationAccess(
    WorkspaceSnapshot state,
    String integration,
    String approval,
    int id, {
    required bool resume,
  }) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );
  @override
  Future<IntegrationAccessReview> reviewIntegrationAccess(
    WorkspaceSnapshot state,
    String integration, {
    required IntegrationChange change,
    String? sdkPublicKey,
    required List<String> hosts,
    required List<String> sessions,
    required List<String> projects,
    required bool markTasks,
  }) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );

  @override
  Future<IntegrationCleanup> readIntegrationRevocation(
    WorkspaceSnapshot state,
    PhoneIntegration removed,
  ) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );

  @override
  Future<IntegrationOverview?> reviewIntegrations(
    String context,
    String account,
    String genesis, {
    required bool authorize,
  }) async => throw const GatewayFailure(
    'preview',
    'Open integrations on an enrolled manager.',
  );
  @override
  Future<MessagingProjects> messagingProjects(
    String context,
    String account,
  ) async => throw const GatewayFailure(
    'preview',
    'Open messaging projects on an enrolled manager.',
  );
  @override
  Future<void> changeMessagingProject(
    String context,
    String account,
    String genesis,
    ProjectChange change,
    int id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open messaging projects on an enrolled manager.',
  );
  @override
  Future<HostSendingAccess> hostSenders(String context, String account) async =>
      throw const GatewayFailure(
        'preview',
        'Open host sending access on an enrolled manager.',
      );
  @override
  Future<bool> resumeHostChange(
    String context,
    String account,
    String genesis,
    String entryHash,
    int id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open host sending access on an enrolled manager.',
  );
  @override
  Future<HostStorageStatus> hostStorageStatus(
    WorkspaceSnapshot reviewed,
    HostSummary host,
  ) async => HostStorageStatus.unpairedHere;

  @override
  Future<HostMessagingSetting> checkHostMessaging(
    String context,
    String account,
    HostSender row,
    int id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open host sending access on an enrolled manager.',
  );
  @override
  Future<void> confirmHostMessagingKey(
    String context,
    String account,
    HostSender row,
    int id, {
    bool retirePrevious = false,
  }) async => throw const GatewayFailure(
    'preview',
    'Open host sending access on an enrolled manager.',
  );
  @override
  Future<void> changeHostSending(
    String context,
    String account,
    HostSender row,
    bool interrupt,
    int id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open host sending access on an enrolled manager.',
  );
  @override
  Future<void> cancelHostSendingChange(String context, int id) async {}
  PreviewGateway({this.signedIn = false, DateTime? clock})
    : clock = clock ?? DateTime.now();

  final DateTime clock;
  final _changes = StreamController<WorkspaceSnapshot>.broadcast();
  bool signedIn;
  bool foreground = true;
  DeviceAccess access = DeviceAccess.control;
  int revision = 0;
  int generation = 0;
  int commandCount = 0;
  ServerEnvironment environment = ServerEnvironment.development;
  final _stations = <ServerEnvironment, String>{};
  final Set<String> answered = {};
  final List<SessionRule> rules = [];
  final Map<AgentTarget, List<ChatMessage>> sent = {};
  final Map<String, AgentSummary> _launches = {};
  ControllerReference? holder;
  ControllerReference? lastTakeover;
  String? lastDecision;
  String? lastRule;
  Uri? lastExternal;
  Completer<CommandResult>? commandBarrier;

  static const codex = AgentTarget(
    account: 'preview-account',
    host: 'genie-preview',
    trustGeneration: 1,
    session: 'codex-preview',
    processGeneration: 'process-codex-1',
  );
  static const claude = AgentTarget(
    account: 'preview-account',
    host: 'genie-preview',
    trustGeneration: 1,
    session: 'claude-preview',
    processGeneration: 'process-claude-1',
  );

  WorkspaceSnapshot state() => WorkspaceSnapshot(
    context: 'preview-$generation',
    revision: revision,
    environment: environment,
    station: _stations[environment] ?? environment.station,
    canChangeEnvironment: true,
    account: signedIn
        ? const AccountSummary(id: 'preview-account', name: 'Brent Guo')
        : null,
    access: signedIn ? access : DeviceAccess.notEnrolled,
    deviceName: 'Preview phone',
    deviceId: 'preview-device',
    deviceListGenesis: signedIn ? '1' * 64 : null,
    deviceListHead: signedIn ? '2' * 64 : null,
    loginAvailable: true,
    preview: true,
    hosts: !signedIn
        ? const []
        : [
            HostSummary(
              id: 'genie-preview',
              name: 'Genie',
              platform: 'Linux',
              online: true,
              trustGeneration: 1,
              workspaceLaunchAvailable: true,
              attachment: 'preview-attachment',
              lastLaunch: access == DeviceAccess.control && _launches.isNotEmpty
                  ? LaunchReceipt(
                      requestId: _launches.keys.last,
                      status: 'started',
                      target: _launches.values.last.target,
                    )
                  : null,
            ),
            const HostSummary(
              id: 'studio-preview',
              name: 'Studio',
              platform: 'macOS',
              online: false,
            ),
          ],
    agents: !signedIn
        ? const []
        : [
            AgentSummary(
              target: codex,
              name: 'Astation mobile',
              provider: 'Codex',
              activity: AgentActivity.ready,
              lifecycle: AgentLifecycle.running,
              updatedAt: clock.subtract(const Duration(minutes: 2)),
              preview: 'The layout is in place. Ready to run the mobile tests.',
              connected: true,
              canControl: true,
            ),
            AgentSummary(
              target: claude,
              name: 'Relay reliability',
              provider: 'Claude',
              activity: AgentActivity.waiting,
              lifecycle: AgentLifecycle.running,
              updatedAt: clock.subtract(const Duration(minutes: 9)),
              preview: 'I need your approval to run the test suite.',
              connected: true,
              canControl: true,
            ),
            ..._launches.values,
          ],
    profiles: !signedIn
        ? const []
        : const [
            LaunchProfile(
              host: 'genie-preview',
              id: 'codex',
              name: 'Codex',
              provider: 'Codex',
              revision: 1,
            ),
          ],
    approvals: !signedIn
        ? const []
        : [
            ApprovalRequest(
              id: 'approval-test',
              reviewId: 'preview-test',
              canAnswer: true,
              target: claude,
              summary: 'Run the relay test suite',
              command: 'cargo test --bin station-relay-server',
              expiresAt: clock.add(const Duration(hours: 2)),
              state: answered.contains('approval-test')
                  ? ApprovalState.answered
                  : ApprovalState.pending,
              closeReason: answered.contains('approval-test')
                  ? 'Answered on this preview device'
                  : null,
              rules: const [
                ApprovalRule(
                  id: 'rule-test',
                  label: 'cargo test --bin station-relay-server',
                  scope: 'session',
                ),
              ],
            ),
            ApprovalRequest(
              id: 'approval-docs',
              reviewId: 'preview-docs',
              canAnswer: true,
              target: codex,
              summary: 'Read the project documentation',
              command: 'cat README.md',
              expiresAt: clock.add(const Duration(hours: 2)),
              state: answered.contains('approval-docs')
                  ? ApprovalState.answered
                  : ApprovalState.pending,
            ),
          ],
    conversations: !signedIn
        ? const []
        : [
            Conversation(
              target: codex,
              messages: [
                ChatMessage(
                  id: 'codex-1',
                  role: MessageRole.user,
                  markdown: 'How does the mobile foundation look?',
                  createdAt: clock.subtract(const Duration(minutes: 3)),
                ),
                ChatMessage(
                  id: 'codex-2',
                  role: MessageRole.assistant,
                  markdown:
                      'The layout is in place. **Here is what I would build next.**\n\n'
                      '1. Keep the phone composer within reach.\n2. Put approvals beside their exact conversation.\n'
                      '3. Preserve drafts when you switch agents.\n\n'
                      '```dart\nawait client.refresh();\n```\n\n'
                      'See the [Astation project](https://github.com/Agora-Build/Astation).',
                  createdAt: clock.subtract(const Duration(minutes: 2)),
                  tools: const [
                    ToolActivity(
                      title: 'Reviewed the mobile layout',
                      detail: 'Phone, tablet and separating hinges.',
                    ),
                  ],
                ),
                ...?sent[codex],
              ],
            ),
            Conversation(
              target: claude,
              messages: [
                ChatMessage(
                  id: 'claude-1',
                  role: MessageRole.assistant,
                  markdown: 'The relay changes are ready. I need your approval to run the test suite.',
                  createdAt: clock.subtract(const Duration(minutes: 9)),
                ),
                ...?sent[claude],
              ],
            ),
            for (final agent in _launches.values)
              Conversation(
                target: agent.target,
                messages: sent[agent.target] ?? const [],
              ),
          ],
    rules: signedIn ? List.unmodifiable(rules) : const [],
  );

  void emit() {
    revision++;
    _changes.add(state());
  }

  Future<void> dispose() => _changes.close();
  @override
  Stream<WorkspaceSnapshot> get changes => _changes.stream;
  @override
  Future<WorkspaceSnapshot> readState() async => state();
  @override
  Future<void> signIn({bool chooseAccount = false}) async {
    signedIn = true;
    generation++;
    emit();
  }

  @override
  Future<void> signOut() async {
    signedIn = false;
    sent.clear();
    _launches.clear();
    generation++;
    emit();
  }

  @override
  Future<void> selectEnvironment(ServerEnvironment value) async {
    environment = value;
    await signOut();
  }

  @override
  Future<void> selectStation(String context, String station) async {
    if (context != state().context || station == state().station) return;
    _stations[environment] = station;
    await signOut();
  }

  @override
  Future<void> refresh() async => emit();
  @override
  Future<String> reviewStationOwnership(String context, String account) async =>
      'none';
  @override
  Future<StationOwnership?> stationOwnership(
    String context,
    String account,
  ) async => null;
  @override
  Future<StationOwnership> changeStationOwnership(
    String context,
    String account,
    StationOwnershipAction action,
    String revision,
    String? reference,
  ) async => throw const GatewayFailure(
    'preview',
    'Open Station Settings on an enrolled manager.',
  );
  @override
  Future<void> setForeground(bool value) async {
    foreground = value;
  }

  @override
  Future<void> pairHost(String context) async =>
      throw const GatewayFailure('preview', 'Pairing requires the native app.');
  @override
  Future<DeviceVerifierCheck> beginVerifierCheck(
    String context,
    String account,
  ) async => throw const GatewayFailure(
    'preview',
    'Open this check on an enrolled device.',
  );
  @override
  Future<int> pollVerifierCheck(
    String context,
    String account,
    String id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open this check on an enrolled device.',
  );
  @override
  Future<void> endVerifierCheck(String id) async {}
  @override
  Future<List<ProcessMember>> processMembers(
    String context,
    String account,
  ) async => throw const GatewayFailure(
    'preview',
    'Open Station settings on an enrolled manager.',
  );
  @override
  Future<List<MemberProcessReport>> checkMemberProcesses(
    String context,
    String account,
    String member,
    int id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open the live check on an enrolled manager.',
  );
  @override
  Future<void> cancelMemberProcessCheck(String context, int id) async {}
  @override
  Future<MemberProcessReview> reviewMemberProcesses(
    String context,
    String account,
    String member,
  ) async => throw const GatewayFailure(
    'preview',
    'Open Station settings on an enrolled manager.',
  );
  @override
  Future<void> acceptMemberProcesses(
    String context,
    String account,
    String id,
    List<String> lines,
  ) async => throw const GatewayFailure(
    'preview',
    'Open Station settings on an enrolled manager.',
  );
  @override
  Future<List<HostVerifierReport>> inspectHostVerifiers(
    String context,
    String account,
  ) async => throw const GatewayFailure(
    'preview',
    'Open Station settings on an enrolled manager.',
  );
  @override
  Future<StationServerReview> reviewStationServers(
    String context,
    String account,
  ) async => throw const GatewayFailure(
    'preview',
    'Open Station settings on an enrolled manager.',
  );
  @override
  Future<void> acceptStationServers(
    String context,
    String account,
    String id,
  ) async => throw const GatewayFailure(
    'preview',
    'Open Station settings on an enrolled manager.',
  );
  @override
  Future<void> authorizeVerifierStation(
    String context,
    String account,
    String id,
    String station,
  ) async => throw const GatewayFailure(
    'preview',
    'Open Station settings on an enrolled manager.',
  );
  @override
  Future<void> showRecoveryKit(
    String context,
    String account,
    String genesis,
  ) async => throw const GatewayFailure(
    'preview',
    'Open the Recovery Kit on its trusted manager.',
  );
  @override
  Future<void> showEncryptionRecoveryKey(
    String context,
    String account,
    String genesis,
    AccountEncryptionMode mode,
  ) async => throw const GatewayFailure(
    'preview',
    'Open the encryption recovery key on its trusted manager.',
  );
  @override
  Future<void> requestManagerAccess(String context, String account) async =>
      throw const GatewayFailure(
        'preview',
        'Manager requests need an enrolled device.',
      );

  @override
  Future<void> inviteDevice(String context, String account) async =>
      throw const GatewayFailure(
        'preview',
        'Open Devices & security on a manager.',
      );
  @override
  Future<void> changeDeviceRole(
    String context,
    String account,
    TrustedDevice device,
    TrustedDeviceRole role,
    bool allow,
  ) async => throw const GatewayFailure(
    'preview',
    'Changing device access requires a trusted manager.',
  );
  @override
  Future<void> removeTrustedDevice(
    String context,
    String account,
    TrustedDevice device,
  ) async => throw const GatewayFailure(
    'preview',
    'Removing a device requires a trusted manager.',
  );
  @override
  Future<void> requestTransportPolicy(
    WorkspaceSnapshot reviewed,
    bool relayOnly,
  ) async => throw const GatewayFailure(
    'preview',
    'Changing host connections requires a trusted manager.',
  );
  @override
  Future<void> removeHost(
    String context,
    String account,
    String genesis,
    String head,
    String host,
    int trust,
  ) async => throw const GatewayFailure(
    'preview',
    'Removing a host requires a trusted manager.',
  );
  @override
  Future<void> decideRecovery(
    String context,
    String account,
    DeviceRecoveryRequest request,
    bool allow,
  ) async => throw const GatewayFailure(
    'preview',
    'Recovery decisions require the enrolled manager.',
  );
  @override
  Future<void> changeHomeEncryption(
    String context,
    String account,
    AccountEncryptionMode from,
  ) async => throw const GatewayFailure(
    'preview',
    'Encryption changes require the home manager.',
  );
  @override
  Future<void> openDeviceTasks() async => throw const GatewayFailure(
    'native_unavailable',
    'Open tasks on the enrolled phone.',
  );
  @override
  Future<void> enrollDevice() async => throw const GatewayFailure(
    'preview',
    'Enrollment is unavailable in a design preview.',
  );
  @override
  Future<void> openExternal(Uri uri) async {
    lastExternal = uri;
  }

  @override
  Future<void> connectHost(
    String context,
    String host,
    int trustGeneration,
  ) async {}
  @override
  Future<void> watchConversation(String context, AgentTarget target) async {}
  @override
  Future<void> leaveConversation(String context, AgentTarget target) async {}
  @override
  Future<bool> requestControl(
    String context,
    AgentTarget target,
    String attachment,
  ) async => false;
  @override
  Future<void> releaseControl(
    String context,
    AgentTarget target,
    String lease,
  ) async {}
  @override
  Future<CommandResult> stopAgent(
    String context,
    AgentTarget target,
    String lease,
  ) async {
    commandCount++;
    return CommandResult(
      requestId: 'preview-stop-$commandCount',
      status: 'completed',
    );
  }

  @override
  Future<void> loadEarlier(String context, AgentTarget target) async {}
  @override
  Future<CommandResult> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    ControllerReference? takeover,
  }) async {
    commandCount++;
    lastTakeover = takeover;
    if (commandBarrier != null) return commandBarrier!.future;
    if (holder != null &&
        (takeover?.session != holder!.session ||
            takeover?.epoch != holder!.epoch)) {
      return CommandResult(
        requestId: 'preview-held',
        status: 'takeoverRequired',
        controller: holder,
      );
    }
    sent
        .putIfAbsent(target, () => [])
        .add(
          ChatMessage(
            id: 'sent-$commandCount',
            role: MessageRole.user,
            markdown: text,
            createdAt: clock,
          ),
        );
    emit();
    return CommandResult(
      requestId: 'preview-$commandCount',
      status: 'completed',
      detail: 'Preview only; no agent command was sent.',
    );
  }

  @override
  Future<CommandResult> interruptTurn(
    String context,
    AgentTarget target,
    String review,
  ) async {
    commandCount++;
    return CommandResult(
      requestId: 'preview-interrupt-$commandCount',
      status: 'completed',
    );
  }

  @override
  Future<void> markApprovalSeen(
    String context,
    ApprovalRequest request,
  ) async {}

  @override
  Future<CommandResult> answerApproval(
    String context,
    ApprovalRequest request,
    String decision, {
    String? ruleId,
    String? message,
  }) async {
    commandCount++;
    lastDecision = decision;
    lastRule = ruleId;
    answered.add(request.id);
    if (decision == 'allowAlways') {
      rules.add(
        SessionRule(
          target: request.target,
          reviewId: 'preview-rule-$commandCount',
          canRevoke: true,
          rule: request.rules.firstWhere((rule) => rule.id == ruleId),
        ),
      );
    }
    emit();
    return const CommandResult(
      requestId: 'preview-approval',
      status: 'completed',
    );
  }

  @override
  Future<CommandResult> revokeRule(String context, SessionRule rule) async {
    commandCount++;
    rules.removeWhere(
      (item) => item.target == rule.target && item.reviewId == rule.reviewId,
    );
    emit();
    return const CommandResult(
      requestId: 'preview-revoke',
      status: 'completed',
    );
  }

  @override
  Future<WorkspaceCatalog> listWorkspaces(WorkspaceBrowseScope scope) async {
    if (!signedIn ||
        scope.context != state().context ||
        scope.host != codex.host ||
        access != DeviceAccess.control) {
      throw const GatewayFailure('workspace_changed', 'Reconnect to the host.');
    }
    return WorkspaceCatalog(
      scope,
      const ['Dev', 'Projects'],
      [
        LaunchWorkspace(
          host: scope.host,
          id: 'ws-aaaaaaaaaaaa',
          root: 'Dev',
          path: 'Agora.Build/Astation',
        ),
        LaunchWorkspace(
          host: scope.host,
          id: 'ws-bbbbbbbbbbbb',
          root: 'Dev',
          path: 'Agora.Build/Atem',
        ),
      ],
    );
  }

  @override
  Future<WorkspaceDirectory> browseWorkspace(
    WorkspaceBrowseScope scope,
    String root,
    String path,
  ) async {
    const directories = {
      ('Dev', ''): [WorkspaceFolder('Agora.Build'), WorkspaceFolder('Notes')],
      ('Dev', 'Agora.Build'): [
        WorkspaceFolder(
          'Astation',
          workspaceId: 'ws-aaaaaaaaaaaa',
          project: 'agora-build/astation',
          inUse: true,
        ),
        WorkspaceFolder(
          'Atem',
          workspaceId: 'ws-bbbbbbbbbbbb',
          project: 'agora-build/atem',
        ),
      ],
      ('Dev', 'Agora.Build/Astation'): <WorkspaceFolder>[],
      ('Dev', 'Agora.Build/Atem'): <WorkspaceFolder>[],
      ('Dev', 'Notes'): <WorkspaceFolder>[],
      ('Projects', ''): [WorkspaceFolder('Mobile prototype')],
      ('Projects', 'Mobile prototype'): <WorkspaceFolder>[],
    };
    final folders = directories[(root, path)];
    if (!signedIn ||
        access != DeviceAccess.control ||
        scope.context != state().context ||
        scope.host != codex.host ||
        scope.trust != codex.trustGeneration ||
        scope.attachment != 'preview-attachment' ||
        folders == null) {
      throw const GatewayFailure(
        'folder_unavailable',
        'This folder is unavailable.',
      );
    }
    return WorkspaceDirectory(scope, root, path, folders);
  }

  @override
  Future<LaunchReceipt> launchAgent(
    WorkspaceBrowseScope scope,
    LaunchProfile profile,
    LaunchWorkspace workspace,
  ) async {
    final id = 'preview-launch-${++commandCount}';
    final target = AgentTarget(
      account: codex.account,
      host: profile.host,
      trustGeneration: scope.trust,
      session: 'preview-session-$commandCount',
      processGeneration: 'preview-process-$commandCount',
    );
    _launches[id] = AgentSummary(
      target: target,
      name: workspace.path.isEmpty ? workspace.root : workspace.path,
      provider: profile.provider,
      activity: AgentActivity.ready,
      lifecycle: AgentLifecycle.running,
      updatedAt: clock,
      connected: true,
      canControl: true,
    );
    emit();
    return LaunchReceipt(requestId: id, status: 'started', target: target);
  }

  @override
  Future<LaunchReceipt> queryLaunch(
    String context,
    String host,
    int trust,
    String requestId,
  ) async {
    final target = _launches[requestId]?.target;
    if (target == null ||
        target.host != host ||
        target.trustGeneration != trust) {
      throw const GatewayFailure(
        'unknown_launch',
        'The launch is unavailable.',
      );
    }
    return LaunchReceipt(
      requestId: requestId,
      status: 'started',
      target: target,
    );
  }

  @override
  Future<CommandResult> lookupReceipt(
    String context,
    AgentTarget target,
    String requestId,
  ) async => CommandResult(
    requestId: requestId,
    status: 'completed',
    detail: 'Sample receipt. No live request.',
  );
}
