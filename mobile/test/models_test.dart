import 'package:astation_mobile/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> workspace() => {
  'bridgeVersion': 1,
  'context': 'native-context',
  'revision': 1,
  'environment': 'development',
  'account': {'id': 'account-a', 'name': 'Owner'},
  'access': 'control',
  'deviceName': 'Phone',
  'deviceId': 'member-a',
  'loginAvailable': true,
  'hosts': [
    {'id': 'host-a', 'name': 'Genie', 'platform': 'Linux', 'online': true},
  ],
  'agents': [
    {
      'target': target(),
      'name': 'Mobile',
      'provider': 'Codex',
      'activity': 'unknown',
      'lifecycle': 'running',
      'updatedAt': '2026-11-03T12:00:00Z',
      'preview': '',
      'connected': true,
      'canControl': true,
    },
  ],
  'approvals': [],
  'profiles': [],
  'conversations': [],
  'rules': [],
};
Map<String, Object?> target() => {
  'account': 'account-a',
  'host': 'host-a',
  'trustGeneration': 1,
  'session': 'session-a',
  'processGeneration': 'process-a',
};

void main() {
  test('a host ID names its machine the way Atem built it', () {
    // IDs from Atem's own build_atem_id tests, and real hosts.
    for (final (id, machine) in [
      ('Genie-dc1649f-956631ec', 'Genie'),
      ('Genie-0fed436-b744b8c3', 'Genie'),
      ('Genie-c6ed4e4-af571944', 'Genie'),
      ('mbp-e29b41d4a-550e8400', 'mbp'),
      ('dev-1-abcdef0-12345678', 'dev-1'),
      ('我的电脑-34567890-abcdef12', '我的电脑'),
      ('私のパソコン端末-e29b-550e8400', '私のパソコン端末'),
      // Hostnames of 12 or more characters were cut and carry no filler.
      ('Brents-Stati-491a943f', 'Brents-Stati'),
      ('Ezras-MacBoo-f74cd032', 'Ezras-MacBoo'),
      ('MacBookPro20-550e8400', 'MacBookPro20'),
      ('ip-10-0-0-12-12345678', 'ip-10-0-0-12'),
      ('ip-10-0-0-13-87654321', 'ip-10-0-0-13'),
      ('web-e29b41d4-550e8400', 'web-e29b41d4'),
      ('e29b41d4a716-550e8400', 'e29b41d4a716'),
      // Not Atem's shape: the whole ID.
      ('genie-preview', 'genie-preview'),
      ('atem', 'atem'),
      ('Genie-0fed43X-b744b8c3', 'Genie-0fed43X'),
    ]) {
      expect(
        HostSummary(
          id: id,
          name: id,
          platform: 'Atem host',
          online: null,
        ).machine,
        machine,
        reason: id,
      );
    }
  });

  test('an account keeps only a real name and an https picture', () {
    final full = AccountSummary.fromJson({
      'id': 'ab1',
      'name': ' Ada Lovelace ',
      'picture': 'https://images.example/ada.png',
    });
    expect(full.name, 'Ada Lovelace');
    expect(full.displayName, 'Ada Lovelace');
    expect(full.picture, Uri.parse('https://images.example/ada.png'));
    for (final json in [
      {'id': 'ab1'},
      {'id': 'ab1', 'name': '  ', 'picture': 'http://images.example/a.png'},
      {'id': 'ab1', 'name': 7, 'picture': 'https:///a.png'},
      {'id': 'ab1', 'picture': 'https://a.example/${'a' * 2048}'},
    ]) {
      final account = AccountSummary.fromJson(json);
      expect(account.name, isNull, reason: '$json');
      expect(account.displayName, 'Agora.Build account');
      expect(account.picture, isNull, reason: '$json');
    }
  });

  test('a chat carries its task routes and tasks in Atem\'s states', () {
    final chat = Conversation.fromJson({
      'target': target(),
      'messages': [],
      'loading': false,
      'canLoadEarlier': false,
      'taskRoutes': [
        {'id': 'phone', 'revision': 2, 'label': 'Phone tasks'},
      ],
      'tasks': [
        {
          'id': 'task-a',
          'state': 'blocked',
          'detail': 'paused',
          'prompt': 'Run the suite',
          'sentAt': '2026-11-03T12:00:00Z',
          'deadline': 14400000,
        },
        {
          'id': 'task-b',
          'state': 'completed',
          'reply': {'state': 'answered', 'text': 'All green'},
        },
        {'id': 'task-c', 'state': 'cancelled', 'cancelRefusal': 'busy'},
      ],
    });
    expect(chat.taskRoutes.single.revision, 2);
    expect(chat.taskNotice, isNull);
    final [paused, done, deleted] = chat.tasks;
    expect(paused.label, 'Paused');
    expect(paused.notStarted, isTrue);
    expect(paused.deadline, const Duration(hours: 4));
    expect(paused.prompt, 'Run the suite');
    expect(done.label, 'Done');
    expect(done.hasResult, isTrue);
    expect(done.reply?.text, 'All green');
    expect(deleted.label, 'Deleted');
    expect(deleted.isFinished, isTrue);
    expect(deleted.cancelRefusal, 'busy');

    final plain = Conversation.fromJson({
      'target': target(),
      'messages': [],
      'loading': false,
      'canLoadEarlier': false,
      'taskNotice': 'No task route on the host covers this agent.',
    });
    expect(plain.taskRoutes, isEmpty);
    expect(plain.tasks, isEmpty);
    expect(plain.taskNotice, contains('No task route'));
    expect(const AgentTask(id: 'x', state: 'submitted').label, 'Running');
    expect(const AgentTask(id: 'x', state: 'blocked').label, 'Waiting');
    expect(
      const AgentTask(id: 'x', state: 'awaiting_result').notStarted,
      isFalse,
    );
  });

  test('a native screen over the app is reported only when said', () {
    expect(WorkspaceSnapshot.fromJson(workspace()).nativeScreen, isFalse);
    expect(
      WorkspaceSnapshot.fromJson(workspace()..['nativeScreen'] = true)
          .nativeScreen,
      isTrue,
    );
  });

  test('device enrollment requires an explicit native capability', () {
    expect(
      WorkspaceSnapshot.fromJson(workspace()).enrollmentAvailable,
      isFalse,
    );
    expect(
      WorkspaceSnapshot.fromJson(workspace()..['enrollmentAvailable'] = true)
          .enrollmentAvailable,
      isTrue,
    );
    expect(
      () => WorkspaceSnapshot.fromJson(
        workspace()..['enrollmentAvailable'] = 'true',
      ),
      throwsFormatException,
    );
  });

  test('native presentation cannot enable design preview', () {
    final json = workspace()..['preview'] = true;
    final parsed = WorkspaceSnapshot.fromJson(json);
    expect(parsed.preview, isFalse);
    expect(parsed.agents.single.activity, AgentActivity.unknown);
    expect(parsed.agents.single.lifecycle, AgentLifecycle.running);
  });
  test('all target generations participate in equality', () {
    final original = AgentTarget.fromJson(target());
    for (final entry in <String, Object?>{
      'account': 'other',
      'host': 'other',
      'trustGeneration': 2,
      'session': 'other',
      'processGeneration': 'other',
    }.entries) {
      final changed = target()..[entry.key] = entry.value;
      expect(AgentTarget.fromJson(changed), isNot(original));
    }
    expect(AgentTarget.fromJson(target()), original);
  });
  test('cross-account, unlisted host and duplicate targets are rejected', () {
    for (final field in ['account', 'host']) {
      final json = workspace();
      final agent = (json['agents'] as List).single as Map<String, Object?>;
      (agent['target'] as Map)[field] = 'other';
      expect(() => WorkspaceSnapshot.fromJson(json), throwsFormatException);
    }
    final duplicate = workspace();
    (duplicate['agents'] as List).add((duplicate['agents'] as List).single);
    expect(() => WorkspaceSnapshot.fromJson(duplicate), throwsFormatException);
  });
  test(
    'approval and conversation from an old process cannot attach to a new one',
    () {
      for (final list in ['approvals', 'conversations', 'rules']) {
        final json = workspace();
        final stale = target()..['processGeneration'] = 'retired-process';
        json[list] = [
          switch (list) {
            'approvals' => {
              'id': 'approval-a',
              'target': stale,
              'summary': 'Run tests',
              'command': 'npm test',
              'expiresAt': '2026-11-03T12:05:00Z',
              'reviewId': 'first-review',
              'canAnswer': true,
              'state': 'pending',
              'rules': [],
            },
            'rules' => {
              'target': stale,
              'reviewId': 'rule-review',
              'canRevoke': true,
              'rule': {'id': 'rule-a', 'label': 'npm test', 'scope': 'session'},
            },
            _ => {
              'target': stale,
              'messages': [],
              'loading': false,
              'canLoadEarlier': false,
            },
          },
        ];
        expect(() => WorkspaceSnapshot.fromJson(json), throwsFormatException);
      }
    },
  );
  test('signed-out state cannot carry live data or authority', () {
    final json = workspace()..['account'] = null;
    expect(() => WorkspaceSnapshot.fromJson(json), throwsFormatException);
    json['hosts'] = [];
    json['agents'] = [];
    expect(() => WorkspaceSnapshot.fromJson(json), throwsFormatException);
    json['access'] = 'notEnrolled';
    expect(WorkspaceSnapshot.fromJson(json).account, isNull);
  });
  test('version, enum and safe integer limits are enforced', () {
    for (final entry in <String, Object?>{
      'bridgeVersion': 2,
      'revision': 9007199254740992,
      'access': 'manager-admin',
      'environment': 'other',
    }.entries) {
      final json = workspace()..[entry.key] = entry.value;
      expect(() => WorkspaceSnapshot.fromJson(json), throwsFormatException);
    }
  });

  group('agent sign-in and models', () {
    Map<String, Object?> profile([Map<String, Object?> extra = const {}]) => {
      'host': 'host-a',
      'id': 'claude-default',
      'name': 'Claude',
      'provider': 'claude',
      'revision': 4,
      ...extra,
    };
    Map<String, Object?> launch(Object? report) => {
      'requestId': 'launch-a',
      'status': 'starting',
      'report': report,
    };
    Map<String, Object?> open([Map<String, Object?> extra = const {}]) => {
      'mode': 'oauth',
      'check': 'signing_in',
      'model': 'sonnet',
      'signIn': {
        'provider': 'claude',
        'state': 'open',
        'url': 'https://claude.ai/oauth/authorize?code=true',
        'domain': 'claude.ai',
        'code': 'required',
        'expiresAt': 1765560000000,
        ...extra,
      },
    };

    test('snapshots without the new fields still parse', () {
      final json = workspace()..['profiles'] = [profile()];
      final parsed = WorkspaceSnapshot.fromJson(json);
      final launchProfile = parsed.profiles.single;
      expect(launchProfile.auth, isEmpty);
      expect(launchProfile.model, isNull);
      expect(launchProfile.modelChoices, isEmpty);
      final agent = parsed.agents.single;
      expect(agent.model, isNull);
      expect(agent.models, isEmpty);
      expect(agent.signInNeeded, isFalse);
      expect(LaunchReceipt.fromJson(launch(null)).report, isNull);
    });

    test('profiles and sessions carry modes and models', () {
      final json = workspace()
        ..['profiles'] = [
          profile({
            'auth': ['oauth', 'env', 'none'],
            'model': 'opus[1m]',
            'models': ['sonnet', 'opus[1m]'],
          }),
        ];
      final agent = (json['agents'] as List).single as Map<String, Object?>;
      agent
        ..['model'] = 'sonnet'
        ..['models'] = ['sonnet', 'opus']
        ..['signIn'] = 'needed';
      final parsed = WorkspaceSnapshot.fromJson(json);
      expect(parsed.profiles.single.auth, ['oauth', 'env', 'none']);
      expect(parsed.profiles.single.model, 'opus[1m]');
      expect(parsed.profiles.single.modelChoices, ['sonnet', 'opus[1m]']);
      expect(parsed.agents.single.model, 'sonnet');
      expect(parsed.agents.single.models, ['sonnet', 'opus']);
      expect(parsed.agents.single.signInNeeded, isTrue);
      expect(
        LaunchProfile.fromJson(profile({'model': 'sonnet'})).modelChoices,
        ['sonnet'],
      );
    });

    test('invalid modes and models are dropped, not shown', () {
      for (final auth in [
        ['native'],
        ['default'],
        ['credentials'],
        ['env', 'env'],
        <String>[],
        'env',
        ['env', 'oauth', 'none', 'env'],
      ]) {
        expect(LaunchProfile.fromJson(profile({'auth': auth})).auth, isEmpty);
      }
      for (final models in [
        ['sonnet', 'bad name'],
        ['sonnet', 'sonnet'],
        [for (var i = 0; i < 33; i++) 'm$i'],
        ['x' * 129],
        'sonnet',
      ]) {
        expect(
          LaunchProfile.fromJson(profile({'models': models})).models,
          isEmpty,
        );
      }
      final outside = LaunchProfile.fromJson(
        profile({
          'model': 'haiku',
          'models': ['sonnet', 'opus'],
        }),
      );
      expect(outside.model, isNull);
      expect(outside.modelChoices, isEmpty);
      final json = workspace();
      ((json['agents'] as List).single as Map<String, Object?>)
        ..['model'] = 'not a model'
        ..['models'] = [1, 2]
        ..['signIn'] = 'yes';
      final agent = WorkspaceSnapshot.fromJson(json).agents.single;
      expect(agent.model, isNull);
      expect(agent.models, isEmpty);
      expect(agent.signInNeeded, isFalse);
    });

    test('a launch report parses its sign-in link', () {
      final report = LaunchReceipt.fromJson(launch(open())).report!;
      expect(report.mode, 'oauth');
      expect(report.check, 'signing_in');
      expect(report.model, 'sonnet');
      expect(report.signIn!.url!.host, 'claude.ai');
      expect(report.signIn!.code, 'required');
      expect(report.signIn!.expiresAt!.millisecondsSinceEpoch, 1765560000000);
      final choose = LaunchReceipt.fromJson(
        launch({
          'mode': 'oauth',
          'check': 'signing_in',
          'signIn': {'provider': 'claude', 'state': 'choose'},
        }),
      ).report!;
      expect(choose.signIn!.kinds, ['claudeai', 'console', 'sso']);
      final device = LaunchReceipt.fromJson(
        launch(
          open({
            'provider': 'codex',
            'url': 'https://auth.openai.com/codex/device',
            'domain': 'auth.openai.com',
            'code': 'none',
            'userCode': 'WXYZ-1234',
          }),
        ),
      ).report!;
      expect(device.signIn!.userCode, 'WXYZ-1234');
      final refused = LaunchReceipt.fromJson({
        'requestId': 'launch-a',
        'status': 'failed',
        'report': {'mode': 'env', 'check': 'refused', 'refusal': 'no_key'},
      });
      expect(refused.report!.refusal, 'no_key');
      expect(refused.status, 'failed');
    });

    test('only a failed launch keeps a usable detail', () {
      LaunchReceipt receipt(String status, Object? detail) =>
          LaunchReceipt.fromJson({
            'requestId': 'launch-a',
            'status': status,
            'detail': detail,
          });
      expect(
        receipt('failed', 'its workspace was never ready').detail,
        'its workspace was never ready',
      );
      expect(receipt('failed', null).detail, isNull);
      expect(receipt('failed', '   ').detail, isNull);
      expect(receipt('failed', 'x' * 1025).detail, isNull);
      expect(receipt('failed', 7).detail, isNull);
      expect(receipt('starting', 'a starting launch has none').detail, isNull);
    });

    test('a report outside the contract is dropped with the receipt kept', () {
      for (final report in <Object?>[
        {'mode': 'native', 'check': 'signed_in'},
        {'mode': 'default', 'check': 'not_checked'},
        {'mode': 'oauth', 'check': 'logged_in'},
        {'mode': 'env', 'check': 'refused'},
        {'mode': 'env', 'check': 'refused', 'refusal': 'no_money'},
        {'mode': 'env', 'check': 'key', 'refusal': 'no_key'},
        {'mode': 'oauth', 'check': 'signing_in'},
        {'mode': 'env', 'check': 'key', 'model': 'bad model'},
        open({'state': 'waiting'}),
        open({'provider': 'gemini'}),
        open({'code': 'maybe'}),
        open({'url': 'http://claude.ai/oauth'}),
        open({'url': 'https://claude.ai.example.org/oauth'}),
        open({'url': 'https://evil.example/', 'domain': 'evil.example'}),
        open({'url': 'https://user@claude.ai/oauth'}),
        open({'url': 'https://claude.ai:8443/oauth'}),
        open({'url': 'https://claude.ai:443/oauth'}),
        open({'url': 'https://Claude.ai/oauth'}),
        open({'url': 'https://claude.ai/o auth'}),
        open({'url': 'https://claude.ai/${'a' * 4096}'}),
        open({'code': 'none'}),
        open({'expiresAt': -1}),
        open({
          'url': 'https://auth.openai.com/codex/device',
          'domain': 'auth.openai.com',
        }),
        {
          'mode': 'oauth',
          'check': 'signing_in',
          'signIn': {'provider': 'codex', 'state': 'choose'},
        },
        {
          'mode': 'oauth',
          'check': 'signing_in',
          'signIn': {
            'provider': 'claude',
            'state': 'choose',
            'kinds': ['claudeai', 'bedrock'],
          },
        },
        'signed_in',
      ]) {
        final receipt = LaunchReceipt.fromJson(launch(report));
        expect(receipt.report, isNull, reason: '$report');
        expect(receipt.status, 'starting');
      }
    });

    test('a launch reply without a report keeps the known report', () {
      final known = LaunchReceipt.fromJson(launch(open()));
      final next = known.updatedBy(
        const LaunchReceipt(requestId: 'launch-a', status: 'starting'),
      );
      expect(next.report?.signIn?.state, 'open');
      final verifying = LaunchReceipt.fromJson(
        launch({
          'mode': 'oauth',
          'check': 'signing_in',
          'signIn': {'provider': 'claude', 'state': 'verifying'},
        }),
      );
      expect(known.updatedBy(verifying).report?.signIn?.state, 'verifying');
    });
  });
}
