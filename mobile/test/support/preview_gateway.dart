import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/agent_request.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/host_lock.dart';
import 'package:astation_mobile/src/message_status.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/scoped_item.dart';
import 'package:astation_mobile/src/session_access.dart';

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

  /// Whether this phone may use Agora.Build's Portal. While it may not, a
  /// read of the connections fails as [GatewayFailure.needsConsent].
  bool portalAllowed = true;

  /// How many times the owner was sent to Agora.Build to allow it.
  int portalRequests = 0;

  /// What that fails with, as a sign-in the owner cancels does.
  String? portalFailure;

  @override
  Future<void> authorizeIntegrations(
    String context,
    String account,
    String genesis,
  ) async {
    portalRequests++;
    final failure = portalFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    portalAllowed = true;
  }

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

  /// The account's projects, the hosts with a messaging key on the list, and
  /// the repos the hosts report.
  List<AccountProject> projects = [];
  Set<String> projectKeys = {};
  List<String> seenRepos = [];

  /// Counts the changes to the projects. A read's `revision` is this number,
  /// and a change based on another is refused as stale; a test raises it to
  /// stand for another device's change.
  int projectRevision = 0;

  /// The device check's reason for each project change, in order.
  final projectReasons = <String>[];

  /// For each project removed, whether its memory and vaults moved to Global.
  final projectRemovals = <bool>[];

  /// What the next project change fails with, as a declined check does.
  String? projectFailure;

  /// What a read of the projects fails with.
  String? projectReadFailure;

  void _projectChange(String reason, String revision) {
    final failure = projectFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    if (revision != '$projectRevision') {
      throw const GatewayFailure(GatewayFailure.stale, 'The projects changed.');
    }
    projectReasons.add(reason);
    projectRevision++;
  }

  @override
  Future<AccountProjects> accountProjects(
    String context,
    String account,
  ) async {
    final failure = projectReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    return (
      projects: [...projects],
      keys: {...projectKeys},
      repos: [...seenRepos],
      revision: '$projectRevision',
    );
  }

  /// The repo key rule as the contract words it; the apps take it from the
  /// shared core.
  @override
  Future<String?> repoKey(String remote) async {
    if (remote.contains(RegExp(r'[\p{Cc}\p{Cf}\p{Z}]', unicode: true)) ||
        remote.toLowerCase().startsWith('local:')) {
      return null;
    }
    var text = remote.replaceAllMapped(
      RegExp('[A-Z]'),
      (match) => match[0]!.toLowerCase(),
    );
    final scheme = RegExp(r'^[a-z][a-z0-9+.-]*://').firstMatch(text);
    if (scheme != null) text = text.substring(scheme.end);
    final slash = text.indexOf('/');
    var host = slash < 0 ? text : text.substring(0, slash);
    var path = slash < 0 ? '' : text.substring(slash + 1);
    // Credentials end at the last `@` before the path.
    host = host.substring(host.lastIndexOf('@') + 1);
    final colon = host.indexOf(':');
    if (colon >= 0) {
      final after = host.substring(colon + 1);
      // With no scheme `host:path` is the scp form; anything else is a port.
      if (!RegExp(r'^[0-9]*$').hasMatch(after)) {
        if (scheme != null) return null;
        path = slash < 0 ? after : '$after/$path';
      }
      host = host.substring(0, colon);
    }
    for (var before = ''; before != path;) {
      before = path;
      path = path.replaceAll(RegExp(r'^/+|/+$'), '');
      if (path.endsWith('.git')) path = path.substring(0, path.length - 4);
    }
    return host.isEmpty || path.isEmpty ? null : '$host/$path';
  }

  @override
  Future<void> setAccountProject(
    String context,
    String account,
    AccountProject project,
    String reason,
    String revision,
  ) async {
    _projectChange(reason, revision);
    final index = projects.indexWhere((row) => row.id == project.id);
    projects = [
      for (final (at, row) in projects.indexed) at == index ? project : row,
      if (index < 0) project,
    ];
  }

  @override
  Future<void> removeAccountProject(
    String context,
    String account,
    String project,
    String reason,
    String revision, {
    required bool moveToGlobal,
  }) async {
    _projectChange(reason, revision);
    projectRemovals.add(moveToGlobal);
    projects = [
      for (final row in projects)
        if (row.id != project) row,
    ];
  }

  /// The account's connections, as last saved.
  List<AccountConnection> connections = [];

  /// The list of names handed over with the last save.
  Map<String, Object?>? connectionNames;

  /// Counts the saves of the connections, as [projectRevision] does the
  /// project changes.
  int connectionRevision = 0;

  /// The device check's reason for each connection save, in order.
  final connectionReasons = <String>[];

  /// What the next connection save fails with, as a declined check does.
  String? connectionFailure;

  /// What a read of the connections fails with.
  String? connectionReadFailure;

  @override
  Future<AccountConnections> accountConnections(
    String context,
    String account,
  ) async {
    if (!portalAllowed) {
      throw const GatewayFailure(
        GatewayFailure.needsConsent,
        'Allow this phone on Agora.Build.',
      );
    }
    final failure = connectionReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    return (connections: [...connections], revision: '$connectionRevision');
  }

  @override
  Future<void> saveAccountConnections(
    String context,
    String account,
    List<AccountConnection> connections,
    ConnectionNames names,
    String reason,
    String revision,
  ) async {
    final failure = connectionFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    if (revision != '$connectionRevision') {
      throw const GatewayFailure(
        GatewayFailure.stale,
        'The connections changed.',
      );
    }
    connectionReasons.add(reason);
    connectionRevision++;
    // A service has one default, so a named value's gives way.
    final services = [
      for (final row in names.defaults)
        if (row['project_id'] == null) row['service'] as String,
    ];
    scoped = [
      for (final row in scoped)
        row.isDefault &&
                services.any((service) => sameService(service, row.service!))
            ? row.copyWith(isDefault: false)
            : row,
    ];
    this.connections = [...connections];
    connectionNames = names.toJson();
  }

  /// The account's credentials, facts and vaults, as last saved.
  List<ScopedItem> scoped = [];

  /// Each change to them, in order, and the device check's reason for it:
  /// null for a fact or a vault.
  final scopedChanges = <ScopedChange>[];
  final scopedReasons = <String?>[];

  /// What the next change to them fails with, as a declined check does.
  String? scopedFailure;

  /// What a read of them fails with.
  String? scopedReadFailure;

  @override
  Future<List<ScopedItem>> scopedItems(
    String context,
    String account,
    ScopedKind kind,
  ) async {
    final failure = scopedReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    return [
      for (final item in scoped)
        if (item.kind == kind) item,
    ];
  }

  @override
  Future<void> saveScopedItem(
    String context,
    String account,
    ScopedChange change,
    String? reason,
  ) async {
    final failure = scopedFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    scopedChanges.add(change);
    scopedReasons.add(reason);
    final item = change.item, added = 'new-${scopedChanges.length}';
    scoped = switch (change.op) {
      ScopedOp.add => [...scoped, item.copyWith(id: added)],
      // Only its value changes, which the list doesn't hold.
      ScopedOp.changeValue => scoped,
      ScopedOp.move => [
        for (final row in scoped)
          row.id == item.id ? row.copyWith(scope: change.to) : row,
      ],
      ScopedOp.copy => [
        ...scoped,
        item.copyWith(id: added, scope: change.to, isDefault: false),
      ],
      ScopedOp.makeDefault => [
        for (final row in scoped)
          row.service != null && sameService(row.service!, item.service!)
              ? row.copyWith(isDefault: row.id == item.id)
              : row,
      ],
      ScopedOp.delete => [
        for (final row in scoped)
          if (row.id != item.id) row,
      ],
    };
    // A service has one default, so a connection's gives way.
    if (change.op == ScopedOp.makeDefault) {
      connections = [
        for (final connection in connections)
          sameService(connection.service, item.service!)
              ? connection.makeDefault(null)
              : connection,
      ];
      connectionRevision++;
    }
  }

  /// What a host answers to a read of a project's activity, by
  /// "host after". Any other read answers an empty last page.
  final activityPages = <String, ActivityAnswer>{};

  /// What a read fails with, by "host after" too.
  final activityFailures = <String, GatewayFailure>{};

  /// Each read, in order, as "host project after".
  final activityReads = <String>[];

  /// Each decision sent, in order.
  final workRequests = <(String host, String id, WorkRequest request)>[];

  /// What the next decision fails with.
  String? workFailure;

  @override
  Future<ActivityAnswer> projectActivity(
    String context,
    String account,
    String host,
    String project,
    int after,
  ) async {
    activityReads.add('$host $project $after');
    final failure = activityFailures['$host $after'];
    if (failure != null) throw failure;
    return activityPages['$host $after'] ??
        (entries: const <ActivityEntry>[], next: after, more: false);
  }

  @override
  Future<void> sendWorkRequest(
    String context,
    String account,
    String host,
    String id,
    WorkRequest request,
  ) async {
    final failure = workFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    workRequests.add((host, id, request));
  }

  /// What agents wait for, oldest first.
  List<AgentRequest> openRequests = [];

  /// Each answer, in order, with the device check's reason: null for a
  /// denial.
  final requestAnswers = <({String id, AgentAnswer answer, String? reason})>[];

  /// Each reply, in order.
  final requestReplies = <({String id, String text})>[];

  /// What the host says of the next answer.
  AgentAnswerOutcome requestOutcome = AgentAnswerOutcome.recorded;

  /// What the next read, answer or reply fails with, as a declined check
  /// does.
  String? requestFailure;

  void _requestCall() {
    final failure = requestFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
  }

  void _requestClosed(AgentRequest request) => openRequests = [
    for (final row in openRequests)
      if (row.id != request.id) row,
  ];

  @override
  Future<List<AgentRequest>> agentRequests(
    String context,
    String account,
  ) async {
    _requestCall();
    return [...openRequests];
  }

  @override
  Future<AgentAnswerOutcome> answerAgentRequest(
    String context,
    String account,
    AgentRequest request,
    AgentAnswer answer,
    String? reason,
  ) async {
    _requestCall();
    requestAnswers.add((id: request.id, answer: answer, reason: reason));
    _requestClosed(request);
    // An approval for this session gives the asking agent its row.
    if (answer == AgentAnswer.session &&
        requestOutcome == AgentAnswerOutcome.recorded) {
      forOneSession = [
        ...forOneSession,
        SessionAccess(
          id: request.id,
          name: request.ref,
          host: request.host,
          agent: request.agent,
        ),
      ];
    }
    return requestOutcome;
  }

  @override
  Future<void> replyToAgentRequest(
    String context,
    String account,
    AgentRequest request,
    String text,
  ) async {
    _requestCall();
    requestReplies.add((id: request.id, text: text));
    _requestClosed(request);
  }

  /// What agents have for one session, oldest first.
  List<SessionAccess> forOneSession = [];

  /// Each one removed, in order.
  final sessionRemovals = <String>[];

  /// What the next removal fails with.
  String? sessionFailure;

  /// What a read of them fails with.
  String? sessionReadFailure;

  @override
  Future<List<SessionAccess>> sessionAccesses(
    String context,
    String account,
  ) async {
    final failure = sessionReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    return [...forOneSession];
  }

  @override
  Future<void> removeSessionAccess(
    String context,
    String account,
    SessionAccess access,
  ) async {
    final failure = sessionFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    sessionRemovals.add(access.id);
    forOneSession = [
      for (final row in forOneSession)
        if (row.id != access.id) row,
    ];
  }

  /// Each host's lock, by its ID. A host with none has reported nothing.
  Map<String, HostLock> hostLocks = {};

  /// Each change to a lock, in order, with the device check's reason: null
  /// where there is no check.
  final lockChanges = <({String host, String change, String? reason})>[];

  /// What the next change to a lock fails with, as a declined check does.
  String? lockFailure;

  /// What a read of a lock fails with.
  String? lockReadFailure;

  void _lockChange(
    String host,
    String change,
    String? reason,
    HostLock Function(HostLock lock) next,
  ) {
    final failure = lockFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    lockChanges.add((host: host, change: change, reason: reason));
    hostLocks[host] = next(hostLocks[host] ?? const HostLock());
  }

  /// The host's next report, with no request left open. A host that has
  /// reported nothing isn't there to change.
  HostLock _reports(
    HostLock lock,
    HostLockMode state,
    HostLockCause cause, [
    List<HostLockSession> sessions = const [],
  ]) => lock.state == null
      ? lock
      : HostLock(
          state: HostLockState(
            state: state,
            since: clock,
            cause: cause,
            sessions: sessions,
          ),
          automatic: lock.automatic,
        );

  @override
  Future<HostLock> hostLock(String context, String account, String host) async {
    final failure = lockReadFailure;
    if (failure != null) throw GatewayFailure('preview', failure);
    return hostLocks[host] ?? const HostLock();
  }

  @override
  Future<void> lockHost(String context, String account, String host) async =>
      _lockChange(
        host,
        'lock',
        null,
        (lock) => _reports(lock, HostLockMode.locked, HostLockCause.manager),
      );

  @override
  Future<void> unlockHost(
    String context,
    String account,
    String host,
    String? session,
    String reason,
  ) async => _lockChange(
    host,
    session == null ? 'unlock' : 'unlock $session',
    reason,
    (lock) {
      if (session == null) {
        return _reports(lock, HostLockMode.unlocked, HostLockCause.grant);
      }
      final asking = lock.request?.session;
      return _reports(lock, HostLockMode.session, HostLockCause.grant, [
        asking?.id == session
            ? asking!
            : HostLockSession(id: session, name: session),
      ]);
    },
  );

  @override
  Future<void> denyHostUnlock(
    String context,
    String account,
    String host,
    String request,
  ) async => _lockChange(host, 'deny $request', null, (lock) => lock.answered);

  @override
  Future<void> endHostSessions(
    String context,
    String account,
    String host,
  ) async => _lockChange(
    host,
    'end',
    null,
    (lock) => _reports(lock, HostLockMode.locked, HostLockCause.sessionEnd),
  );

  @override
  Future<void> setAutomaticUnlock(
    String context,
    String account,
    String host,
    bool on,
    String? reason,
  ) async => _lockChange(
    host,
    'automatic ${on ? 'on' : 'off'}',
    reason,
    (lock) => HostLock(state: lock.state, automatic: on, request: lock.request),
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
  bool genieOnline = true;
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
  final Map<String, LaunchReceipt> _receipts = {};
  final Map<String, _SignInLaunch> _signIns = {};
  ControllerReference? holder;
  ControllerReference? lastTakeover;
  String? lastDecision;
  String? lastRule;
  Uri? lastExternal;
  Uri? lastSignIn;
  Completer<CommandResult>? commandBarrier;

  List<LaunchProfile> profiles = const [
    LaunchProfile(
      host: 'genie-preview',
      id: 'codex',
      name: 'Codex',
      provider: 'Codex',
      revision: 1,
    ),
    LaunchProfile(
      host: 'genie-preview',
      id: 'claude',
      name: 'Claude',
      provider: 'Claude',
      revision: 1,
      auth: ['oauth', 'env'],
      model: 'sonnet',
      models: ['sonnet', 'opus'],
    ),
  ];
  String claudeModel = 'sonnet';
  AgentActivity claudeActivity = AgentActivity.waiting;

  /// What the Codex chat offers for tasks, and the tasks it lists.
  List<TaskRoute> taskRoutes = const [];
  String? taskNotice;
  List<AgentTask> tasks = [];
  final sentTasks = <(String, Duration, TaskRoute)>[];
  final cancelledTasks = <String>[];
  final stoppedTasks = <String>[];
  final removedTasks = <String>[];
  final readTasks = <String>[];
  bool claudeSignInNeeded = false;

  /// Start goes through `opening` until the next query.
  bool openingStep = false;

  /// A Codex device sign-in completes on the next query.
  bool deviceConfirmed = false;

  /// Every launch fails its sign-in check with this refusal.
  String? launchRefusal;

  /// A failed launch's host detail (workspaces Stage 2), for the next launch.
  String? launchFailureDetail;
  String? lastAuth;
  String? lastModel;
  String? lastSignInKind;
  String? lastSignInCode;
  String? lastSetModel;
  int signInCancels = 0;

  /// Holds each launch check until completed, then answers with the launch
  /// as it was when asked: an old reply arriving late.
  Completer<void>? queryGate;

  /// Whether the host summary carries the latest launch, as the native
  /// journal does once it has caught up.
  bool journalLaunch = true;

  /// Like the native apps, carry only these chats' messages (null: all).
  Set<AgentTarget>? openChats;

  /// Whether agent rows carry the host's own preview line.
  bool hostPreviews = true;

  /// The Codex session has ended and left the host's list.
  bool codexEnded = false;

  /// More paired hosts, after Genie and Studio.
  List<HostSummary> extraHosts = const [];
  List<UnlockRequest> unlockRequests = const [];
  List<HostRemovalOffer> hostRemovals = const [];
  List<CustodyNotice> custodyNotices = const [];

  /// Chats this phone saved, as the native store lists them.
  List<RecentChat> savedChats = const [];
  bool genieConnecting = false;

  /// Genie's status while neither connected nor connecting; null while
  /// Station hasn't said whether it reaches Genie.
  HostStatus? genieAway = HostStatus.available;

  /// Offers Pair an Atem, and counts the requests.
  bool hostPairing = false;

  /// Pair an Atem is open over the app.
  bool nativeScreen = false;
  int pairRequests = 0;

  /// connectHost records the host, then throws this.
  Object? connectFailure;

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
    deviceName: deviceName ?? 'Preview phone',
    hostPairingAvailable: signedIn && hostPairing,
    nativeScreen: nativeScreen,
    deviceId: 'preview-device',
    savedChats: signedIn ? savedChats : const [],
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
              status: genieConnecting
                  ? HostStatus.connecting
                  : genieOnline
                  ? HostStatus.connected
                  : genieAway,
              trustGeneration: 1,
              workspaceLaunchAvailable: true,
              attachment: 'preview-attachment',
              lastLaunch: access == DeviceAccess.control && journalLaunch
                  ? _receipts.values.lastOrNull
                  : null,
            ),
            const HostSummary(
              id: 'studio-preview',
              name: 'Studio',
              platform: 'macOS',
              status: HostStatus.offline,
            ),
            ...extraHosts,
          ],
    agents: !signedIn
        ? const []
        : [
            if (!codexEnded)
              AgentSummary(
                target: codex,
                name: 'Astation mobile',
                provider: 'Codex',
                activity: AgentActivity.ready,
                lifecycle: AgentLifecycle.running,
                updatedAt: clock.subtract(const Duration(minutes: 2)),
                preview: hostPreviews
                    ? 'The layout is in place. Ready to run the mobile tests.'
                    : '',
                connected: true,
                canControl: true,
              ),
            AgentSummary(
              target: claude,
              name: 'Relay reliability',
              provider: 'Claude',
              activity: claudeActivity,
              lifecycle: AgentLifecycle.running,
              updatedAt: clock.subtract(const Duration(minutes: 9)),
              preview: hostPreviews
                  ? 'I need your approval to run the test suite.'
                  : '',
              connected: true,
              canControl: true,
              model: claudeModel,
              models: const ['sonnet', 'opus'],
              signInNeeded: claudeSignInNeeded,
            ),
            ..._launches.values,
          ],
    profiles: !signedIn ? const [] : profiles,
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
            if (!codexEnded && (openChats?.contains(codex) ?? true))
              Conversation(
                target: codex,
                taskRoutes: taskRoutes,
                taskNotice: taskNotice,
                tasks: tasks,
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
            if (openChats?.contains(claude) ?? true)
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
              if (openChats?.contains(agent.target) ?? true)
                Conversation(
                  target: agent.target,
                  messages: sent[agent.target] ?? const [],
                ),
          ],
    rules: signedIn ? List.unmodifiable(rules) : const [],
    unlockRequests: signedIn ? unlockRequests : const [],
    hostRemovals: signedIn ? hostRemovals : const [],
    custodyNotices: signedIn ? custodyNotices : const [],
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

  /// The development launch's `--astation-open` target, taken once.
  String? openTarget;
  @override
  Future<String?> takeOpenTarget() async {
    final target = openTarget;
    openTarget = null;
    return target;
  }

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
    _receipts.clear();
    _signIns.clear();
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
  Future<void> pairHost(String context) async {
    pairRequests++;
    throw const GatewayFailure('preview', 'Pairing requires the native app.');
  }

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
    String kid,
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
  Future<void> takeManagerKeys(String context, String account) async {}

  @override
  Future<void> reviewManagerRequests(
    String context,
    String account, {
    String? request,
  }) async => throw const GatewayFailure(
    'preview',
    'Manager requests need an enrolled manager.',
  );

  @override
  Future<void> inviteDevice(String context, String account) async =>
      throw const GatewayFailure(
        'preview',
        'Open Devices and Security on a manager.',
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
  Future<ManagerOfferProgress> offerManagerAccess(
    String context,
    String account,
    TrustedDevice device,
  ) async => throw const GatewayFailure(
    'preview',
    'Offering manager access requires a trusted manager.',
  );
  @override
  Future<ManagerOfferProgress> checkManagerOffer(
    String context,
    String account,
  ) async => const ManagerOfferProgress(ManagerOfferState.none);
  @override
  Future<ManagerOfferProgress> withdrawManagerOffer(
    String context,
    String account,
  ) async => const ManagerOfferProgress(ManagerOfferState.none);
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
  final custodyCalls = <String>[];
  @override
  Future<void> approveUnlock(String context, String id) async =>
      custodyCalls.add('approve $id');
  @override
  Future<void> releaseOldKey(String context, String id) async =>
      custodyCalls.add('releaseOldKey $id');
  @override
  Future<void> denyUnlock(
    String context,
    String id, {
    bool revoke = false,
  }) async => custodyCalls.add('${revoke ? 'denyAndRevoke' : 'deny'} $id');
  @override
  Future<void> retryHostRemoval(String context, String host) async =>
      custodyCalls.add('retry $host');
  @override
  Future<void> cancelHostRemoval(String context, String host) async =>
      custodyCalls.add('cancel $host');
  @override
  Future<void> dismissHostRemoval(String context, String host) async =>
      custodyCalls.add('later $host');
  @override
  Future<void> dismissCustodyNotice(String context, String id) async =>
      custodyCalls.add('dismiss $id');
  @override
  Future<void> changeAccountKey(String context, String account) async =>
      custodyCalls.add('changeKey');
  @override
  Future<bool> leaveKeyRowsBehind(String context, String kid) async {
    custodyCalls.add('leaveRows $kid');
    return true;
  }

  @override
  Future<String> sendTask(
    String context,
    AgentTarget target,
    String text, {
    required Duration deadline,
    required TaskRoute route,
  }) async {
    sentTasks.add((text, deadline, route));
    final id = 'task-${sentTasks.length}';
    tasks = [
      AgentTask(id: id, state: 'sent', prompt: text, deadline: deadline),
      ...tasks,
    ];
    emit();
    return id;
  }

  @override
  Future<void> cancelTask(
    String context,
    AgentTarget target,
    String taskId,
  ) async {
    cancelledTasks.add(taskId);
  }

  @override
  Future<void> stopTask(
    String context,
    AgentTarget target,
    String taskId,
  ) async {
    stoppedTasks.add(taskId);
  }

  @override
  Future<void> removeTask(
    String context,
    AgentTarget target,
    String taskId,
  ) async {
    removedTasks.add(taskId);
    tasks = [...tasks.where((task) => task.id != taskId)];
    emit();
  }

  @override
  Future<void> readTaskResult(
    String context,
    AgentTarget target,
    String taskId,
  ) async {
    readTasks.add(taskId);
  }

  int forgetCalls = 0;
  String? deviceName;

  @override
  Future<void> renameDevice(String context, String name) async {
    if (name.contains('\t')) {
      throw const GatewayFailure('invalid_name', 'Use up to 64 characters.');
    }
    deviceName = name.trim().isEmpty ? null : name.trim();
    emit();
  }

  @override
  Future<void> forgetRemovedDevice(String context, String account) async {
    forgetCalls++;
    access = DeviceAccess.notEnrolled;
    emit();
  }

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
  Future<void> openSignIn(Uri uri) async {
    lastSignIn = uri;
  }

  @override
  Future<void> connectHost(
    String context,
    String host,
    int trustGeneration,
  ) async {
    connects.add(host);
    if (connectFailure case final failure?) throw failure;
  }

  final connects = <String>[];

  /// Each watchHostPresence call, as (context, visible).
  final presenceWatches = <(String, bool)>[];
  @override
  Future<void> watchHostPresence(String context, bool visible) async =>
      presenceWatches.add((context, visible));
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
    LaunchWorkspace workspace, {
    String? auth,
    String? model,
  }) async {
    final id = 'preview-launch-${++commandCount}';
    lastAuth = auth;
    lastModel = model;
    final launch = (scope: scope, profile: profile, workspace: workspace);
    final mode = auth ?? profile.auth.firstOrNull;
    final used = model ?? profile.model;
    final claude = profile.provider.toLowerCase().contains('claude');
    if (launchFailureDetail case final detail?) {
      return _record(
        id,
        LaunchReceipt(requestId: id, status: 'failed', detail: detail),
      );
    }
    if (mode == null && used == null) {
      return _record(id, _start(id, launch, null));
    }
    LaunchReport report(
      String check, {
      String? refusal,
      LaunchSignIn? signIn,
    }) => LaunchReport(
      mode: mode ?? 'none',
      check: check,
      model: used,
      refusal: refusal,
      signIn: signIn,
    );
    if (launchRefusal case final refusal?) {
      return _record(
        id,
        LaunchReceipt(
          requestId: id,
          status: 'failed',
          report: report('refused', refusal: refusal),
        ),
      );
    }
    if (mode == 'oauth') {
      _signIns[id] = launch;
      return _record(
        id,
        LaunchReceipt(
          requestId: id,
          status: 'starting',
          report: report(
            'signing_in',
            signIn: claude
                ? const LaunchSignIn(
                    provider: 'claude',
                    state: 'choose',
                    kinds: ['claudeai', 'console', 'sso'],
                  )
                : LaunchSignIn(
                    provider: 'codex',
                    state: 'open',
                    url: Uri.parse('https://auth.openai.com/codex/device'),
                    domain: 'auth.openai.com',
                    code: 'none',
                    userCode: 'WXYZ-1234',
                  ),
          ),
        ),
      );
    }
    return _record(
      id,
      _start(
        id,
        launch,
        report(mode == 'env' && claude ? 'key' : 'not_checked'),
      ),
    );
  }

  LaunchReceipt _record(String id, LaunchReceipt receipt) {
    _receipts[id] = receipt;
    emit();
    return receipt;
  }

  LaunchReceipt _start(String id, _SignInLaunch launch, LaunchReport? report) {
    final profile = launch.profile;
    final target = AgentTarget(
      account: codex.account,
      host: profile.host,
      trustGeneration: launch.scope.trust,
      session: 'preview-session-$commandCount',
      processGeneration: 'preview-process-$commandCount',
    );
    final offered =
        profile.provider.toLowerCase().contains('claude') &&
        profile.modelChoices.length > 1;
    _launches[id] = AgentSummary(
      target: target,
      name: launch.workspace.path.isEmpty
          ? launch.workspace.root
          : launch.workspace.path,
      provider: profile.provider,
      activity: AgentActivity.ready,
      lifecycle: AgentLifecycle.running,
      updatedAt: clock,
      connected: true,
      canControl: true,
      model: report?.model,
      models: offered ? profile.modelChoices : const [],
    );
    return LaunchReceipt(
      requestId: id,
      status: 'started',
      target: target,
      report: report,
    );
  }

  LaunchReceipt _signingIn(String id, LaunchSignIn signIn) {
    final report = _receipts[id]!.report!;
    return _record(
      id,
      LaunchReceipt(
        requestId: id,
        status: 'starting',
        report: LaunchReport(
          mode: report.mode,
          check: 'signing_in',
          model: report.model,
          signIn: signIn,
        ),
      ),
    );
  }

  LaunchSignIn _signIn(String id, String host, int trust, String state) {
    final launch = _signIns[id];
    final signIn = _receipts[id]?.report?.signIn;
    if (launch == null ||
        launch.scope.host != host ||
        launch.scope.trust != trust ||
        signIn == null ||
        (state != '*' && signIn.state != state)) {
      throw const GatewayFailure(
        'invalid_request',
        'The sign-in is not waiting for this.',
      );
    }
    return signIn;
  }

  static final _claudeOpen = LaunchSignIn(
    provider: 'claude',
    state: 'open',
    url: Uri.parse('https://claude.ai/oauth/authorize?code=true'),
    domain: 'claude.ai',
    code: 'required',
  );

  @override
  Future<LaunchReceipt> signInStart(
    String context,
    String host,
    int trust,
    String requestId,
    String kind,
  ) async {
    _signIn(requestId, host, trust, 'choose');
    lastSignInKind = kind;
    return _signingIn(
      requestId,
      openingStep
          ? const LaunchSignIn(provider: 'claude', state: 'opening')
          : _claudeOpen,
    );
  }

  @override
  Future<LaunchReceipt> signInCode(
    String context,
    String host,
    int trust,
    String requestId,
    String code,
  ) async {
    _signIn(requestId, host, trust, 'open');
    lastSignInCode = code;
    return _signingIn(
      requestId,
      const LaunchSignIn(provider: 'claude', state: 'verifying'),
    );
  }

  @override
  Future<LaunchReceipt> signInCancel(
    String context,
    String host,
    int trust,
    String requestId,
  ) async {
    _signIn(requestId, host, trust, '*');
    signInCancels++;
    _signIns.remove(requestId);
    final report = _receipts[requestId]!.report!;
    return _record(
      requestId,
      LaunchReceipt(
        requestId: requestId,
        status: 'failed',
        report: LaunchReport(
          mode: report.mode,
          check: 'refused',
          model: report.model,
          refusal: 'sign_in_canceled',
        ),
      ),
    );
  }

  @override
  Future<LaunchReceipt> queryLaunch(
    String context,
    String host,
    int trust,
    String requestId,
  ) async {
    if (queryGate case final gate?) {
      final asked = _receipts[requestId]!;
      await gate.future;
      return asked;
    }
    final receipt = _receipts[requestId];
    final launch = _signIns[requestId];
    final signIn = receipt?.report?.signIn;
    if (launch != null && signIn != null) {
      _signIn(requestId, host, trust, '*');
      if (signIn.state == 'opening') return _signingIn(requestId, _claudeOpen);
      if (signIn.state == 'verifying' ||
          (signIn.code == 'none' && deviceConfirmed)) {
        _signIns.remove(requestId);
        return _record(
          requestId,
          _start(
            requestId,
            launch,
            LaunchReport(
              mode: 'oauth',
              check: 'signed_in',
              model: receipt!.report!.model,
            ),
          ),
        );
      }
      return receipt!;
    }
    final target = receipt?.target;
    if (receipt == null ||
        (target != null &&
            (target.host != host || target.trustGeneration != trust))) {
      throw const GatewayFailure(
        'unknown_launch',
        'The launch is unavailable.',
      );
    }
    return receipt;
  }

  @override
  Future<CommandResult> setModel(
    String context,
    AgentTarget target,
    String model,
  ) async {
    commandCount++;
    lastSetModel = model;
    if (target == claude) {
      claudeModel = model;
    } else {
      for (final entry in _launches.entries.toList()) {
        final agent = entry.value;
        if (agent.target != target) continue;
        _launches[entry.key] = AgentSummary(
          target: agent.target,
          name: agent.name,
          provider: agent.provider,
          activity: agent.activity,
          lifecycle: agent.lifecycle,
          updatedAt: agent.updatedAt,
          connected: agent.connected,
          canControl: agent.canControl,
          model: model,
          models: agent.models,
        );
      }
    }
    emit();
    return CommandResult(
      requestId: 'preview-model-$commandCount',
      status: 'completed',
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

typedef _SignInLaunch = ({
  WorkspaceBrowseScope scope,
  LaunchProfile profile,
  LaunchWorkspace workspace,
});
