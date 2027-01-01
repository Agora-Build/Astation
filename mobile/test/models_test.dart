import 'dart:convert';
import 'dart:io';

import 'package:astation_mobile/src/message_status.dart';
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
    {
      'id': 'host-a',
      'name': 'Genie',
      'platform': 'Linux',
      'status': 'connected',
    },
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
  test('a discussion is read as both phones send it', () {
    final states = jsonDecode(
      File(
        '../native-remote/Tests/AstationRemoteTests/Fixtures/talk-state.json',
      ).readAsStringSync(),
    ) as List;
    final [
      starting,
      on,
      muted,
      over,
      making,
      together,
      alone,
      changing, //
    ] = [
      for (final state in states)
        TalkState.fromJson({
          ...state as Map<String, Object?>,
          'id': 7,
          'target': const {
            'account': 'account-a',
            'host': 'host-a',
            'trustGeneration': 1,
            'session': 'claude-session',
            'processGeneration': 'process-a',
          },
          'sharing': true,
          'screenTrouble': 'Why',
        }),
    ];
    expect((on.sharesScreen, on.screenTrouble), (true, 'Why'));
    expect(starting.phase, TalkPhase.starting);
    expect(starting.startedAt, isNull);
    expect(starting.knownUpTo?.millisecondsSinceEpoch, 60000);
    expect((on.id, on.target?.session), (7, 'claude-session'));
    expect(on.firstAgent, 'Claude');
    expect(on.activity, TalkActivity.confirming);
    expect(on.startedAt?.millisecondsSinceEpoch, 1000000000);
    expect(on.entries.map((entry) => entry.kind), [
      TalkEntryKind.voice,
      TalkEntryKind.user,
      TalkEntryKind.asked,
      TalkEntryKind.news,
      TalkEntryKind.trouble,
      TalkEntryKind.card,
      TalkEntryKind.card,
    ]);
    expect(on.entries.last.card, TalkCardState.open);
    expect(muted.muted, isTrue);
    expect(muted.entries.last.card, TalkCardState.failed);
    expect(muted.entries.last.problem, 'Another device controls this agent.');
    expect(over.phase, TalkPhase.over);
    expect(over.why, 'The discussion ended because it was quiet.');

    expect(over.people, isEmpty);
    expect((over.inRoom, over.voiceAI), (false, TalkVoiceAI.here));
    expect(making.entries.last.kind, TalkEntryKind.invite);
    expect(making.entries.last.link, isNull);
    expect(together.inRoom, isTrue);
    expect(together.people, const [
      (id: 1401, name: 'Mina'),
      (id: 1301, name: 'Tom'),
    ]);
    expect(together.entries[1].link, 'https://agora.build/stoa/j/1');
    expect(together.entries[4].name, 'Tom');
    expect(together.entries[5].note, 'Tom asked for it. Only you can send it.');
    final wish = together.entries.last;
    expect(
      (wish.kind, wish.person, wish.name),
      (TalkEntryKind.wish, 1401, 'Mina'),
    );
    expect(together.waiting, {5, 6});
    expect((together.hears, together.isChanging), (1301, false));
    expect((changing.hears, changing.isChanging), (1301, true));
    expect((alone.hears, alone.isChanging), (null, false));
    expect(alone.activity, TalkActivity.talking);
    expect(alone.voiceAI, TalkVoiceAI.gone);
    expect(alone.voiceAIWhy, 'The voice AI left after 30 minutes.');
  });

  test('a message still waiting keeps the chat of a host that is away', () {
    Map<String, Object?> away({
      List<Object?>? sending,
      int trust = 1,
      String account = 'account-a',
    }) => {
      ...workspace(),
      'hosts': [
        {
          'id': 'host-a',
          'name': 'Genie',
          'platform': 'Linux',
          'status': 'offline',
          'trustGeneration': 1,
        },
      ],
      'agents': <Object?>[],
      'conversations': [
        {
          'target': {...target(), 'trustGeneration': trust, 'account': account},
          'messages': <Object?>[],
          'loading': true,
          'earlier': 'none',
          'sending': ?sending,
        },
      ],
    };
    final waiting = [
      {
        'requestId': 'request',
        'text': '',
        'files': [
          {
            'id': 'file',
            'name': 'a.log',
            'size': 84000,
            'mediaType': 'text/plain',
          },
        ],
        'sent': 0,
        'total': 84000,
        'state': 'waiting',
        'canCancel': true,
        'discussed': false,
      },
    ];
    final chat = WorkspaceSnapshot.fromJson(away(sending: waiting))
        .conversations
        .single;
    expect(chat.sending.single.state, SendingState.waiting);
    expect(chat.sending.single.files.single.sizeLabel, '84 KB');
    expect(
      (chat.sending.single.reason, chat.sending.single.anyway),
      (null, false),
    );
    final kept = SendingMessage.fromJson({
      ...waiting.single,
      'state': 'kept',
      'reason': 'typing',
      'anyway': true,
    });
    expect(
      (kept.state, kept.reason, kept.anyway),
      (SendingState.kept, 'typing', true),
    );
    for (final refused in [
      away(),
      away(sending: waiting, trust: 2),
      away(sending: waiting, account: 'account-b'),
    ]) {
      expect(() => WorkspaceSnapshot.fromJson(refused), throwsFormatException);
    }
  });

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
          status: HostStatus.available,
        ).machine,
        machine,
        reason: id,
      );
    }
  });

  test('a host shows its name, and its ID’s end only beside a namesake', () {
    HostSummary host(String id, String? name) => HostSummary.fromJson({
      'id': id,
      'name': id,
      'platform': 'Atem host',
      'status': 'available',
      'hostName': ?name,
    });
    final genie = host('Genie-0fed43X-b744b8c3', '私のパソコン');
    final unnamed = host('Genie-0fed43X-11112222', null);
    expect(hostTitle(genie, [genie, unnamed]), '\u2068私のパソコン\u2069');
    expect(hostTitle(unnamed, [genie, unnamed]), 'Genie-0fed43X-11112222');
    final other = host('Truck-0fed43X-33334444', '私のパソコン');
    expect(hostTitle(genie, [genie, other]), '\u2068私のパソコン\u2069 · b744b8c3');
    expect(hostTitle(other, [genie, other]), '\u2068私のパソコン\u2069 · 33334444');
  });

  test('a host’s load is written as Atem writes it', () {
    List<HostLoadPart> parts(Map<String, Object?> json) =>
        HostLoad.fromJson(json).parts('a');
    final full = parts({
      'cpu': 7,
      'cpuLong': false,
      'memory': 43,
      'disks': {'a': 100},
    });
    expect(full.map((part) => part.short), ['C07', 'M43', 'D99']);
    expect(full.map((part) => part.words), [
      'CPU 7 %',
      'Memory 43 %',
      'Disk 100 %',
    ]);
    expect(full.map((part) => part.high), [false, false, true]);
    final busy = parts({
      'cpu': 97,
      'cpuLong': false,
      'memory': 90,
      'disks': {'b': 95},
    });
    expect(busy.map((part) => part.high), [
      false,
      false,
      false,
    ], reason: 'a short build stays quiet');
    expect(busy.last.short, 'D--');
    expect(
      parts({
        'cpu': null,
        'cpuLong': true,
        'memory': null,
        'disks': <String, Object?>{},
      }).map((part) => part.short),
      ['C--', 'M--', 'D--'],
    );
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

  test('a chat carries its tasks as the host lists them', () {
    const mine = '7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a';
    const framed = 'b7e20b49-bdc7-4436-b996-6fee5ed487a6';
    const tag = '[atem ABAB-RYEP-CREZ]';
    final chat = Conversation.fromJson({
      'target': target(),
      'messages': [
        {
          'id': 'framed',
          'role': 'user',
          'markdown':
              '$tag Atem task $framed / workflow w from host:truck\n'
              '$tag begin prompt (8 bytes)\nTell me\n$tag end prompt',
          'createdAt': '2026-12-25T06:00:00Z',
          'tools': [],
          'discussed': false,
        },
      ],
      'loading': false,
      'earlier': 'none',
      'canSendTask': true,
      'tasks': [
        {
          'id': mine,
          'kind': 'task',
          'from': 'member:phone',
          'host': 'host',
          'status': 'paused',
          'reason': 'needs a decision',
          'n': 4,
          'createdAt': 1793264005000,
          'prompt': 'Run the suite',
          'mine': true,
        },
        {
          'id': framed,
          'kind': 'task',
          'from': 'host:truck',
          'host': 'host',
          'group': 'p1',
          'status': 'completed',
          'n': 5,
          'createdAt': 1793264004000,
        },
        {
          'id': 'fc116ea5-0000-4000-8000-000000000001',
          'kind': 'task',
          'from': 'member:mac',
          'host': 'host',
          'status': 'cancelled',
          'reason': 'expired',
          'n': 0,
          'createdAt': 1793264003000,
        },
      ],
    });
    expect(chat.canSendTask, isTrue);
    expect(chat.taskNotice, isNull);
    final [own, other, expired] = chat.tasks;
    expect(own.entry.status, MessageStatus.paused);
    expect(own.entry.needsDecision, isTrue);
    expect(own.entry.actions, [
      MessageAction.resume,
      MessageAction.markDone,
      MessageAction.cancel,
    ]);
    expect(own.prompt, 'Run the suite');
    expect(own.sender(const {}), 'from this phone');
    expect(other.entry.isFinal, isTrue);
    expect(other.prompt, isNull);
    expect(other.mine, isFalse);
    expect(other.sender(const {'truck': 'Truck'}), 'from Truck');
    expect(other.sender(const {}), 'from truck');
    expect(expired.entry.reason, 'expired');
    expect(expired.sender(const {}), 'from Astation');
    // The chat has the words of a task this phone didn't send.
    expect(chat.framedTasks, {framed: 'Tell me'});

    final plain = Conversation.fromJson({
      'target': target(),
      'messages': [],
      'loading': false,
      'earlier': 'none',
      'taskNotice': 'Tasks need control access on this phone.',
    });
    expect(plain.canSendTask, isFalse);
    expect(plain.tasks, isEmpty);
    expect(plain.taskNotice, contains('control access'));
  });

  test('a chat refuses a task in one of the old states', () {
    expect(
      () => Conversation.fromJson({
        'target': target(),
        'messages': [],
        'loading': false,
        'earlier': 'none',
        'tasks': [
          {'id': 'task-a', 'state': 'queued'},
        ],
      }),
      throwsFormatException,
    );
  });

  test('the app\'s version is optional', () {
    expect(WorkspaceSnapshot.fromJson(workspace()).appVersion, isNull);
    expect(
      WorkspaceSnapshot.fromJson(workspace()..['appVersion'] = '0.20.0')
          .appVersion,
      '0.20.0',
    );
  });

  test('the groups are folded only when said', () {
    expect(WorkspaceSnapshot.fromJson(workspace()).groupsFolded, isFalse);
    expect(
      WorkspaceSnapshot.fromJson(workspace()..['groupsFolded'] = true)
          .groupsFolded,
      isTrue,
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
              'earlier': 'none',
            },
          },
        ];
        expect(() => WorkspaceSnapshot.fromJson(json), throwsFormatException);
      }
    },
  );
  test('a trusted device takes Station’s name when it is a usable one', () {
    TrustedDevice device(Object? name) => TrustedDevice.fromJson({
      'genesis': '1' * 64,
      'head': '2' * 64,
      'device': 'astation-a',
      'roles': ['view'],
      'name': ?name,
    });
    expect(device('Truck').name, 'Truck');
    for (final bad in [null, 7, 'x' * 129]) {
      expect(device(bad).name, '', reason: '$bad');
    }
  });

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

  group('account key status', () {
    WorkspaceSnapshot parse(Map<String, Object?> extra) =>
        WorkspaceSnapshot.fromJson({...workspace(), ...extra});
    KeyStatus? status(Object? json) => parse({'keyStatus': json}).keyStatus;

    test('each state parses with the fields it carries', () {
      expect(parse({}).keyStatus, isNull);
      expect(status(null), isNull);
      for (final (json, state, kid, hostsOn, hosts, reason) in [
        ({'state': 'none'}, KeyStatusState.none, null, null, null, null),
        (
          {'state': 'on', 'kid': '0a1b2c3d'},
          KeyStatusState.on,
          '0a1b2c3d',
          null,
          null,
          null,
        ),
        (
          {'state': 'rotating', 'kid': 'ffee0011', 'hostsOn': 1, 'hosts': 3},
          KeyStatusState.rotating,
          'ffee0011',
          1,
          3,
          null,
        ),
        (
          {'state': 'rotating', 'kid': 'ffee0011', 'hostsOn': 0, 'hosts': 0},
          KeyStatusState.rotating,
          'ffee0011',
          0,
          0,
          null,
        ),
        (
          {'state': 'rotationDue'},
          KeyStatusState.rotationDue,
          null,
          null,
          null,
          null,
        ),
        (
          {'state': 'rotationDue', 'kid': '0a1b2c3d'},
          KeyStatusState.rotationDue,
          '0a1b2c3d',
          null,
          null,
          null,
        ),
        (
          {'state': 'waitingForKeys', 'kid': '0a1b2c3d'},
          KeyStatusState.waitingForKeys,
          '0a1b2c3d',
          null,
          null,
          null,
        ),
        (
          {'state': 'failed', 'reason': 'Station refused the change.'},
          KeyStatusState.failed,
          null,
          null,
          null,
          'Station refused the change.',
        ),
        (
          {'state': 'failed', 'kid': '0a1b2c3d', 'reason': 'Try later.'},
          KeyStatusState.failed,
          '0a1b2c3d',
          null,
          null,
          'Try later.',
        ),
        (
          {'state': 'unavailable'},
          KeyStatusState.unavailable,
          null,
          null,
          null,
          null,
        ),
      ]) {
        final parsed = status(json)!;
        expect(parsed.state, state, reason: '$json');
        expect(parsed.kid, kid, reason: '$json');
        expect(parsed.hostsOn, hostsOn, reason: '$json');
        expect(parsed.hosts, hosts, reason: '$json');
        expect(parsed.reason, reason, reason: '$json');
      }
      // Absent and null fields are the same.
      expect(
        status({
          'state': 'on',
          'kid': '0a1b2c3d',
          'hostsOn': null,
          'hosts': null,
          'reason': null,
        })!.state,
        KeyStatusState.on,
      );
    });

    test('a status outside the contract fails the snapshot', () {
      for (final json in <Object?>[
        'on',
        ['on'],
        7,
        <String, Object?>{},
        {'state': null},
        {'state': 1},
        {'state': 'off'},
        {'state': 'enabling'},
        {'state': 'disabling'},
        {'state': 'On', 'kid': '0a1b2c3d'},
        // A key on or rotating always has a kid; none and unavailable never.
        {'state': 'on'},
        {'state': 'rotating', 'hostsOn': 0, 'hosts': 1},
        {'state': 'none', 'kid': '0a1b2c3d'},
        {'state': 'unavailable', 'kid': '0a1b2c3d'},
        // A kid is 8 lowercase hex.
        {'state': 'on', 'kid': ''},
        {'state': 'on', 'kid': '0A1B2C3D'},
        {'state': 'on', 'kid': '0a1b2c3'},
        {'state': 'on', 'kid': '0a1b2c3d4'},
        {'state': 'on', 'kid': '0a1b2c3g'},
        {'state': 'on', 'kid': 12345678},
        {'state': 'rotationDue', 'kid': 'key'},
        // Host counts only while rotating, both, and at most every host.
        {'state': 'rotating', 'kid': 'ffee0011', 'hosts': 1},
        {'state': 'rotating', 'kid': 'ffee0011', 'hostsOn': 1},
        {'state': 'rotating', 'kid': 'ffee0011', 'hostsOn': 2, 'hosts': 1},
        {'state': 'rotating', 'kid': 'ffee0011', 'hostsOn': -1, 'hosts': 1},
        {'state': 'rotating', 'kid': 'ffee0011', 'hostsOn': '1', 'hosts': 1},
        {'state': 'rotating', 'kid': 'ffee0011', 'hostsOn': 1, 'hosts': 1.5},
        {'state': 'on', 'kid': '0a1b2c3d', 'hostsOn': 1, 'hosts': 1},
        {'state': 'on', 'kid': '0a1b2c3d', 'hosts': 1},
        {'state': 'rotationDue', 'hostsOn': 0},
        // A reason only for a failed rotation, and always there.
        {'state': 'failed'},
        {'state': 'failed', 'kid': '0a1b2c3d'},
        {'state': 'failed', 'reason': ''},
        {'state': 'failed', 'reason': 7},
        {'state': 'failed', 'reason': 'x' * 1001},
        {'state': 'on', 'kid': '0a1b2c3d', 'reason': 'Fine.'},
        {'state': 'rotationDue', 'reason': 'A host was removed.'},
        {'state': 'waitingForKeys', 'reason': 'Keys missing.'},
        {'state': 'waitingForKeys', 'hostsOn': 0, 'hosts': 1},
        // Rows left only while rotating, as a count.
        {'state': 'on', 'kid': '0a1b2c3d', 'rowsLeft': 37},
        {
          'state': 'rotating',
          'kid': 'ffee0011',
          'hostsOn': 0,
          'hosts': 1,
          'rowsLeft': -1,
        },
        {
          'state': 'rotating',
          'kid': 'ffee0011',
          'hostsOn': 0,
          'hosts': 1,
          'rowsLeft': '37',
        },
      ]) {
        expect(() => status(json), throwsFormatException, reason: '$json');
      }
    });

    test('rows left read only while rotating', () {
      final rotating = {
        'state': 'rotating',
        'kid': 'ffee0011',
        'hostsOn': 0,
        'hosts': 1,
      };
      expect(status(rotating)!.rowsLeft, 0);
      expect(status({...rotating, 'rowsLeft': 37})!.rowsLeft, 37);
      expect(status({...rotating, 'rowsLeft': null})!.rowsLeft, 0);
    });

    test('each state reads as a plain sentence', () {
      for (final (status, text) in [
        (
          const KeyStatus(KeyStatusState.none),
          'No key yet. Astation makes one when it backs up your account keys.',
        ),
        (
          const KeyStatus(KeyStatusState.on, kid: '0a1b2c3d'),
          'On. Key 0a1b2c3d.',
        ),
        (
          const KeyStatus(
            KeyStatusState.rotating,
            kid: 'ffee0011',
            hostsOn: 2,
            hosts: 3,
          ),
          'Changing to key ffee0011. 2 of 3 hosts use it so far.',
        ),
        (
          const KeyStatus(
            KeyStatusState.rotating,
            kid: 'ffee0011',
            hostsOn: 1,
            hosts: 2,
          ),
          'Changing to key ffee0011. 1 of 2 hosts use it so far.',
        ),
        (
          const KeyStatus(
            KeyStatusState.rotating,
            kid: 'ffee0011',
            hostsOn: 1,
            hosts: 1,
          ),
          'Changing to key ffee0011. 1 of 1 host uses it so far.',
        ),
        (
          const KeyStatus(
            KeyStatusState.rotating,
            kid: 'ffee0011',
            hostsOn: 0,
            hosts: 1,
          ),
          'Changing to key ffee0011. 0 of 1 host uses it so far.',
        ),
        (
          const KeyStatus(
            KeyStatusState.rotating,
            kid: 'ffee0011',
            hostsOn: 0,
            hosts: 0,
          ),
          'Changing to key ffee0011. 0 of 0 hosts use it so far.',
        ),
        (
          const KeyStatus(
            KeyStatusState.rotating,
            kid: 'ffee0011',
            hostsOn: 0,
            hosts: 1,
            rowsLeft: 37,
          ),
          "Changing to key ffee0011. 0 of 1 host uses it so far. 37 unreadable items can't move to the new key.",
        ),
        (
          const KeyStatus(
            KeyStatusState.rotating,
            kid: 'ffee0011',
            hostsOn: 1,
            hosts: 2,
            rowsLeft: 1,
          ),
          "Changing to key ffee0011. 1 of 2 hosts use it so far. 1 unreadable item can't move to the new key.",
        ),
        (
          const KeyStatus(KeyStatusState.rotationDue),
          'A device or host was removed, so the key needs to change. Astation does it by itself.',
        ),
        (
          const KeyStatus(KeyStatusState.rotationDue, kid: '0a1b2c3d'),
          'A device or host was removed, so the key needs to change. Astation does it by itself.',
        ),
        (
          const KeyStatus(KeyStatusState.waitingForKeys, kid: '0a1b2c3d'),
          'The key change waits for this phone to receive every account key.',
        ),
        (
          const KeyStatus(
            KeyStatusState.failed,
            reason: 'This phone doesn\'t have every account key.',
          ),
          'The key change failed. This phone doesn\'t have every account key. Astation tries again.',
        ),
        (
          const KeyStatus(KeyStatusState.unavailable),
          'The key status is unavailable.',
        ),
      ]) {
        expect(status.text, text);
        if (status.state != KeyStatusState.on) expect(status.line(2), text);
      }
    });

    test('a settled key says how many hosts use it', () {
      const key = KeyStatus(KeyStatusState.on, kid: '0a1b2c3d');
      expect(key.line(0), 'On. Key 0a1b2c3d. No hosts are paired yet.');
      expect(key.line(1), 'On. Key 0a1b2c3d, used by your host.');
      expect(key.line(5), 'On. Key 0a1b2c3d, used by all 5 hosts.');
    });

    test('a stale recovery key is said only when native says so', () {
      expect(parse({}).recoveryKeyStale, isFalse);
      expect(parse({'recoveryKeyStale': null}).recoveryKeyStale, isFalse);
      expect(parse({'recoveryKeyStale': false}).recoveryKeyStale, isFalse);
      expect(parse({'recoveryKeyStale': true}).recoveryKeyStale, isTrue);
      for (final value in ['true', 1]) {
        expect(
          () => parse({'recoveryKeyStale': value}),
          throwsFormatException,
          reason: '$value',
        );
      }
    });

    test('encryption v1 is gone from the snapshot', () {
      // Unknown keys are ignored like any other.
      final old = parse({'encryptionMode': 'on'});
      expect(old.keyStatus, isNull);
      expect(old.recoveryKeyStale, isFalse);
      // An unknown setup step is no step, as for any other unknown value.
      final waiting = parse({'managerSetup': 'waitingForEncryption'});
      expect(waiting.managerSetup, isNull);
      expect(waiting.managerSetupPending, isFalse);
      for (final step in ['waitingForHandoff', 'staleHandoff', 'ready']) {
        expect(parse({'managerSetup': step}).managerSetup, step);
      }
    });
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

    test('the credentials mode and its refusals parse', () {
      final json = workspace()
        ..['profiles'] = [
          profile({
            'auth': ['credentials', 'oauth', 'env', 'none'],
          }),
        ];
      expect(WorkspaceSnapshot.fromJson(json).profiles.single.auth, [
        'credentials',
        'oauth',
        'env',
        'none',
      ]);
      final key = LaunchReceipt.fromJson(
        launch({'mode': 'credentials', 'check': 'key'}),
      ).report;
      expect(key?.mode, 'credentials');
      for (final refusal in [
        'no_key',
        'cred_locked',
        'cred_no_grant',
        'cred_integrity',
        'cred_unavailable',
      ]) {
        final report = LaunchReceipt.fromJson(
          launch({
            'mode': 'credentials',
            'check': 'refused',
            'refusal': refusal,
          }),
        ).report;
        expect(report?.refusal, refusal);
      }
    });

    test('settings_args parses in every mode', () {
      for (final mode in ['none', 'env', 'oauth', 'credentials']) {
        final report = LaunchReceipt.fromJson(
          launch({
            'mode': mode,
            'check': 'refused',
            'refusal': 'settings_args',
          }),
        ).report;
        expect(report?.refusal, 'settings_args', reason: mode);
      }
    });

    test('codex_args parses for a credentials launch', () {
      final report = LaunchReceipt.fromJson(
        launch({
          'mode': 'credentials',
          'check': 'refused',
          'refusal': 'codex_args',
        }),
      ).report;
      expect(report?.refusal, 'codex_args');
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
        ['keychain'],
        ['env', 'env'],
        <String>[],
        'env',
        ['env', 'oauth', 'none', 'credentials', 'env'],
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
  test('a chat leaves out what Claude Code adds to its prompts', () {
    List<ChatMessage> read(List<String> sent, {String role = 'user'}) =>
        Conversation.fromJson({
          'target': target(),
          'messages': [
            for (final (index, text) in sent.indexed)
              {
                'id': '$index',
                'role': role,
                'markdown': text,
                'createdAt': '2026-12-25T06:00:00Z',
                'tools': [],
                'discussed': false,
              },
          ],
          'loading': false,
          'earlier': 'none',
        }).messages;
    List<String> shown(List<String> sent, {String role = 'user'}) =>
        read(sent, role: role).map((message) => message.markdown).toList();

    const done =
        '<task-notification>\n<task-id>b1</task-id>\n</task-notification>';
    expect(
      shown([
        done,
        '<system-reminder>\n[NOT USER INPUT]\n$done\n</system-reminder>',
        '<system-reminder>\ncut short by Atem',
        '[Image: original 1080x2460, displayed at 878x2000. Multiply by 1.23.]',
        '<system-reminder>\nnote\n</system-reminder>\nIs it done?',
        '\n\n<pasted_content id="4d50">\nPasted\n</pasted_content id="4d50">\n',
        'Why does <system-reminder> show up?',
        'Why?\n<command-palette open />\nTell me',
      ]),
      [
        'Is it done?',
        'Pasted',
        'Why does <system-reminder> show up?',
        'Why?\n<command-palette open />\nTell me',
      ],
    );
    final started = DateTime.now();
    shown([
      '<task-notification>\n${'<summary>\n' * 25000}',
      '<system-reminder\n' * 15000,
    ]);
    expect(DateTime.now().difference(started).inSeconds, lessThan(2));
    expect(shown([done], role: 'assistant'), [done]);

    String note(String status) =>
        '<task-notification>\n<task-id>b1</task-id>\n'
        '<output-file>/tmp/b1.output</output-file>\n$status'
        '<summary>Background command "Wait"\nended</summary>\n'
        '</task-notification>';
    final noted = read([
      '${note('<status>completed</status>\n')}\n'
          '${note('<status>failed</status>\n')}',
      '${note('')}\nIs it done?',
    ]);
    expect(noted.map((message) => message.markdown), ['', 'Is it done?']);
    expect(noted.first.notes.map((note) => note.outcome), [
      NoteOutcome.done,
      NoteOutcome.failed,
    ]);
    expect(noted.last.notes.single.outcome, NoteOutcome.news);
    expect(noted.last.notes.single.summary, 'Background command "Wait" ended');
  });

  test('what a host takes for a shell command', () {
    for (final text in [
      '!ls',
      '!',
      '!!',
      ' !ls',
      '\n\t!ls',
      '\u00a0\u200b !ls',
      '\u2028!ls',
      '\ufeff!ls',
      '\u200e!ls',
      '\u{e0001}!ls',
      '\u2800!ls',
      '\u3164!ls',
      '\uffa0!ls',
      '\u115f!ls',
      '\u1160!ls',
      '\u034f!ls',
      '\u17b4!ls',
      '\u180b!ls',
      '\ufe0f!ls',
      '\u{e0100}!ls',
      ' \u2800\ufe0f\n\u3164!ls',
    ]) {
      expect(isShellCommand(text), isTrue, reason: text.runes.toString());
    }
    for (final text in [
      '',
      ' \u2800\n',
      'ls',
      'ls !',
      '\u2800ls!',
      '/config',
      r'\!ls',
      '\u001b!ls',
      '\uff01ls',
      '\u00a1ls',
    ]) {
      expect(isShellCommand(text), isFalse, reason: text.runes.toString());
    }
  });

  test('a shell command keeps its text and has what it printed', () {
    ChatMessage read(
      Map<String, Object?> more, {
      String text = '!ls -la',
      String role = 'user',
    }) => ChatMessage.fromJson({
      'id': 'one',
      'role': role,
      'markdown': text,
      'createdAt': '2026-12-30T10:24:00.000',
      'tools': <Object?>[],
      'discussed': false,
      ...more,
    }).withoutNotes!;

    final running = read({'command': true, 'output': null});
    expect((running.isShell, running.output), (true, null));
    final done = read({
      'command': true,
      'output': {'text': 'a\nb\n', 'exitCode': 1},
    });
    expect((done.markdown, done.output?.text), ('!ls -la', 'a\nb\n'));
    expect(done.output?.exitCode, 1);
    final quiet = read({
      'command': true,
      'output': {'text': '', 'exitCode': null},
    });
    expect((quiet.output?.text, quiet.output?.exitCode), ('', null));
    // As it was typed, whatever is in it.
    const odd = '!echo x\n<system-reminder>y</system-reminder>';
    expect(read({'command': true}, text: odd).markdown, odd);

    expect(read({'command': true}, text: '/compact').isShell, isFalse);
    expect(read({}, text: '!ls').isShell, isFalse);
    expect(read({'command': true}, role: 'assistant').isShell, isFalse);
    const tag = '<bash-input>ls</bash-input>';
    expect(read({}, text: tag).markdown, tag);
    expect(
      () => read({
        'command': true,
        'output': {'text': 'a' * 16385},
      }),
      throwsFormatException,
    );
  });
  group('a task or message Atem framed for the agent', () {
    // Atem's published host-work prompt framing v1 vector, SDK release asset
    // host-work-prompt-framing-v1.json (sha256 69858f60…).
    final vector = jsonDecode(
      File('test/fixtures/host-work-prompt-framing-v1.json').readAsStringSync(),
    ) as Map<String, Object?>;

    test('shows the sender\'s words of each rendered task', () {
      final prompts = (vector['prompts'] as List).cast<Map<String, Object?>>();
      var tasks = 0;
      for (final case_ in prompts) {
        final input = case_['input'] as Map<String, Object?>;
        final header = input['header'] as Map<String, Object?>;
        final framed = FramedPrompt.parse(case_['rendered'] as String);
        if (header['kind'] == 'message') {
          expect(framed?.isTask, isFalse, reason: case_['name'] as String);
          expect(framed?.sender, header['sender']);
          continue;
        }
        if (header['kind'] != 'task') {
          expect(framed, isNull, reason: case_['name'] as String);
          continue;
        }
        tasks++;
        final text = input['text'] as String;
        expect(framed?.id, header['task_id'], reason: case_['name'] as String);
        // Atem ends the block with a newline of its own unless the text has one.
        expect(
          framed?.text,
          text.endsWith('\n') ? text.substring(0, text.length - 1) : text,
          reason: case_['name'] as String,
        );
      }
      expect(tasks, 8);
    });

    test('drops only the bar Atem added before a tag-like line', () {
      const head =
          '[atem 7QK2-M9XD-4TPA] Atem task 3f2a6c1e-8b7d-4c2a-9e1f-0a1b2c3d4e5f '
          '/ workflow 9c1e0b7d-2a3b-4c5d-8e6f-7a8b9c0d1e2f from local\n'
          '[atem 7QK2-M9XD-4TPA] begin prompt (1 bytes)\n';
      const tail = '\n[atem 7QK2-M9XD-4TPA] end prompt';
      final cases = (vector['escape'] as List).cast<Map<String, Object?>>();
      final exact = {
        'a guessed tag ends the block',
        'an earlier tag of the same session',
        'upper case',
        'mixed case',
        'leading spaces',
        'a leading tab',
      };
      var recovered = 0;
      for (final case_ in cases) {
        final escaped = case_['escaped'] as String;
        final text = case_['text'] as String;
        if (escaped.contains('\n') || text.contains('\n')) continue;
        final shown = FramedPrompt.parse('$head$escaped$tail')?.text;
        // A look-alike this simple fold misses keeps its bar; nothing else changes.
        expect(shown, anyOf(text, escaped), reason: case_['name'] as String);
        if (exact.contains(case_['name'])) {
          expect(shown, text, reason: case_['name'] as String);
        }
        if (shown == text) recovered++;
      }
      expect(recovered, greaterThanOrEqualTo(exact.length));
    });

    test('names the sender of a message', () {
      final framed = FramedPrompt.parse(
        '[atem ABAB-RYEP-CREZ] Atem message b7e20b49-bdc7-4436-b996-6fee5ed487a6 '
        '/ workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe from host:genie\n'
        '[atem ABAB-RYEP-CREZ] begin prompt (12 bytes)\nTell me time\n'
        '[atem ABAB-RYEP-CREZ] end prompt\n'
        '[atem ABAB-RYEP-CREZ] Answer with: atem message reply b7e20b49',
      );
      expect(framed?.isTask, isFalse);
      expect(framed?.sender, 'host:genie');
      expect(framed?.text, 'Tell me time');
    });

    test('leaves other messages alone', () {
      expect(FramedPrompt.parse('Tell me time'), isNull);
      expect(
        FramedPrompt.parse(
          '[atem ABAB-RYEP-CREZ] Atem task b7e20b49-bdc7-4436-b996-6fee5ed487a6 '
          '/ workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe from member:a\n'
          '[atem ABAB-RYEP-CREZ] begin prompt (12 bytes)\nTell me time',
        ),
        isNull,
      );
      expect(
        FramedPrompt.parse(
          'Look: [atem ABAB-RYEP-CREZ] Atem task b7e20b49-bdc7-4436-b996-6fee5ed487a6 '
          '/ workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe from member:a\n'
          '[atem ABAB-RYEP-CREZ] begin prompt (2 bytes)\nhi\n'
          '[atem ABAB-RYEP-CREZ] end prompt',
        ),
        isNull,
      );
    });
  });
}
