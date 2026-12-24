import 'package:astation_mobile/src/gateway.dart' show GatewayFailure;
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart'
    show ManagerGateway, controllerOf, launch, openSecurity;

/// A manager phone that offers manager access, or (without [managesList]) a
/// phone a manager offered it to.
class OfferGateway extends ManagerGateway {
  SentManagerOffer? offerSent;
  bool received = false;
  final steps = <ManagerOfferProgress>[];
  final calls = <String>[];
  GatewayFailure? refuse;
  // The state still shows the offer after a check, as a native that hasn't
  // settled it would.
  bool keepsOffer = false;

  /// The offer's reply is lost after it was saved.
  bool loseOfferReply = false;

  /// Devices on the list besides [device].
  final more = <TrustedDevice>[];

  static final expires = DateTime.utc(2036, 12, 21, 10, 5);

  @override
  WorkspaceSnapshot state() {
    final base = super.state();
    return WorkspaceSnapshot(
      context: base.context,
      revision: base.revision,
      environment: base.environment,
      station: base.station,
      account: base.account,
      access: base.access,
      deviceId: base.deviceId,
      deviceListGenesis: base.deviceListGenesis,
      deviceListHead: base.deviceListHead,
      loginAvailable: true,
      enrollmentAvailable: true,
      managerRequestAvailable: !managesList,
      managerOffer: managesList ? offerSent : null,
      managerOfferReceived: !managesList && received,
      managesDeviceList: managesList,
      trustedDevices: managesList
          ? [...base.trustedDevices, ...more]
          : const [],
      hosts: base.hosts,
      agents: base.agents,
    );
  }

  ManagerOfferProgress next(String call) {
    calls.add(call);
    if (refuse case final failure?) throw failure;
    final step = steps.removeAt(0);
    if (!keepsOffer) {
      offerSent = step.state == ManagerOfferState.waiting
          ? SentManagerOffer(step.device!, step.expires!, false)
          : null;
    }
    emit();
    return step;
  }

  @override
  Future<ManagerOfferProgress> offerManagerAccess(
    String context,
    String account,
    TrustedDevice device,
  ) async {
    if (loseOfferReply) {
      calls.add('offer ${device.device}');
      throw const GatewayFailure(
        'manager_offer_failed',
        "The offer wasn't sent. Check the connection and try again.",
      );
    }
    return next('offer ${device.device}');
  }

  @override
  Future<ManagerOfferProgress> checkManagerOffer(
    String context,
    String account,
  ) async => next('check');
  @override
  Future<ManagerOfferProgress> withdrawManagerOffer(
    String context,
    String account,
  ) async => next('withdraw');
  @override
  Future<void> changeDeviceRole(
    String context,
    String account,
    TrustedDevice device,
    TrustedDeviceRole role,
    bool allow,
  ) async => calls.add('role ${role.name} $allow');
}

const device = 'phone-device-1';
final waiting = ManagerOfferProgress(
  ManagerOfferState.waiting,
  device: device,
  expires: OfferGateway.expires,
);

Finder switchFor(String label) =>
    find.widgetWithText(SwitchListTile, label).first;

final offerRow = find.byKey(const ValueKey('open-manager-offer'));

/// Opens Devices and the access of [name].
Future<void> openDevice(WidgetTester tester, [String name = device]) async {
  await openSecurity(tester);
  await tester.tap(find.byKey(ValueKey('device-$name')));
  await tester.pumpAndSettle();
}

void main() {
  test('reads offer steps and refuses inconsistent ones', () {
    final step = ManagerOfferProgress.fromJson({
      'state': 'waiting',
      'device': device,
      'expires': 1_800_000_000_000,
    });
    expect(step.state, ManagerOfferState.waiting);
    expect(
      step.expires,
      DateTime.fromMillisecondsSinceEpoch(1_800_000_000_000, isUtc: true),
    );
    expect(
      ManagerOfferProgress.fromJson({
        'state': 'added',
        'device': device,
        'notice': 'Keys not sent.',
      }).notice,
      'Keys not sent.',
    );
    expect(
      ManagerOfferProgress.fromJson({'state': 'none'}).state,
      ManagerOfferState.none,
    );
    for (final bad in <Map<String, Object?>>[
      {'state': 'waiting', 'device': device},
      {'state': 'added', 'device': device, 'expires': 1},
      {'state': 'none', 'device': device},
      {'state': 'declined'},
      {'state': 'accepted', 'device': device},
    ]) {
      expect(() => ManagerOfferProgress.fromJson(bad), throwsFormatException);
    }
  });

  test('only a manager has a sent offer and only a non-manager a notice', () {
    Map<String, Object?> snapshot({
      required bool manages,
      Object? offer,
      bool received = false,
    }) => {
      'bridgeVersion': 1,
      'context': 'c',
      'revision': 1,
      'environment': 'development',
      'access': 'enrolled',
      'deviceName': 'Phone',
      'deviceId': 'me',
      'loginAvailable': true,
      'account': {'id': 'owner'},
      'hosts': const [],
      'agents': const [],
      'approvals': const [],
      'profiles': const [],
      'conversations': const [],
      'rules': const [],
      'managesDeviceList': manages,
      'managerOffer': offer,
      'managerOfferReceived': received,
    };
    final offer = {'device': device, 'expires': 5, 'accepted': true};
    final manager = WorkspaceSnapshot.fromJson(
      snapshot(manages: true, offer: offer),
    );
    expect(manager.managerOffer?.device, device);
    expect(manager.managerOffer?.accepted, isTrue);
    expect(
      WorkspaceSnapshot.fromJson(snapshot(manages: false, received: true))
          .managerOfferReceived,
      isTrue,
    );
    expect(
      () => WorkspaceSnapshot.fromJson(snapshot(manages: false, offer: offer)),
      throwsFormatException,
    );
    expect(
      () => WorkspaceSnapshot.fromJson(snapshot(manages: true, received: true)),
      throwsFormatException,
    );
  });

  testWidgets('turning manage on offers it, then waits for the device', (
    tester,
  ) async {
    final gateway = OfferGateway()
      ..steps.addAll([
        waiting,
        waiting,
        const ManagerOfferProgress(ManagerOfferState.added, device: device),
      ]);
    await launch(tester, gateway, 'account');
    await openDevice(tester);
    await tester.tap(switchFor('Manage devices and account access'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device']);
    expect(find.text('Waiting for $device'), findsOneWidget);
    expect(find.textContaining('Keep this screen open'), findsOneWidget);
    // Checked again every few seconds while the offer waits.
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device', 'check']);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('Manager added'), findsOneWidget);
    expect(
      find.text(
        '$device can now manage this account. On that device, open Account to finish setup.',
      ),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 10));
    expect(gateway.calls, hasLength(3), reason: 'no checks once it ended');
    await gateway.dispose();
  });

  testWidgets('withdrawing ends the offer', (tester) async {
    final gateway = OfferGateway()
      ..steps.addAll([
        waiting,
        const ManagerOfferProgress(ManagerOfferState.withdrawn, device: device),
      ]);
    await launch(tester, gateway, 'account');
    await openDevice(tester);
    await tester.tap(switchFor('Manage devices and account access'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('withdraw-manager-offer')));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device', 'withdraw']);
    expect(find.text('Offer withdrawn'), findsOneWidget);
    expect(find.text("The device can't accept it anymore."), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a refused offer says why', (tester) async {
    final gateway = OfferGateway()
      ..refuse = const GatewayFailure(
        'manager_offer_failed',
        "The offer wasn't confirmed.",
      );
    await launch(tester, gateway, 'account');
    await openDevice(tester);
    await tester.tap(switchFor('Manage devices and account access'));
    await tester.pumpAndSettle();
    expect(find.text('Offer not sent'), findsOneWidget);
    expect(find.text("The offer wasn't confirmed."), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an offer whose reply was lost is read back', (tester) async {
    final gateway = OfferGateway()
      ..loseOfferReply = true
      ..steps.add(waiting);
    await launch(tester, gateway, 'account');
    await openDevice(tester);
    await tester.tap(switchFor('Manage devices and account access'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device', 'check']);
    expect(find.text('Waiting for $device'), findsOneWidget);
    expect(find.text('Offer not sent'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a lost offer reply whose check also fails keeps checking', (
    tester,
  ) async {
    final gateway = OfferGateway()
      ..loseOfferReply = true
      ..steps.add(waiting);
    await launch(tester, gateway, 'account');
    await openDevice(tester);
    gateway.refuse = const GatewayFailure(
      'manager_offer_failed',
      "Couldn't check the offer. Check the connection and try again.",
    );
    await tester.tap(switchFor('Manage devices and account access'));
    await tester.pump();
    await tester.pump();
    expect(gateway.calls, ['offer $device', 'check']);
    gateway.refuse = null;
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device', 'check', 'check']);
    expect(find.text('Waiting for $device'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an unanswered offer past its expiry is settled by itself', (
    tester,
  ) async {
    final gateway = OfferGateway()
      ..offerSent = SentManagerOffer(device, DateTime.utc(2026), false)
      ..steps.add(
        const ManagerOfferProgress(ManagerOfferState.expired, device: device),
      );
    await launch(tester, gateway, 'account');
    await tester.pumpAndSettle();
    expect(gateway.calls, ['check']);
    await openDevice(tester);
    expect(offerRow, findsNothing);
    expect(
      tester
          .widget<SwitchListTile>(
            switchFor('Manage devices and account access'),
          )
          .onChanged,
      isNotNull,
    );
    await gateway.dispose();
  });

  // Review fix (#384, Codex): the background settle cleared the ended offer
  // first, so the open page's next check read "No open offer".
  testWidgets('an open offer page alone checks an offer past its deadline', (
    tester,
  ) async {
    final gateway = OfferGateway()
      ..steps.addAll([
        ManagerOfferProgress(
          ManagerOfferState.waiting,
          device: device,
          expires: DateTime.utc(2026),
        ),
        const ManagerOfferProgress(ManagerOfferState.expired, device: device),
      ]);
    await launch(tester, gateway, 'account');
    await openDevice(tester);
    await tester.tap(switchFor('Manage devices and account access'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device']);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device', 'check']);
    expect(find.text('Offer expired'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an ended offer is settled once its page closes', (tester) async {
    final gateway = OfferGateway()
      ..steps.addAll([
        ManagerOfferProgress(
          ManagerOfferState.waiting,
          device: device,
          expires: DateTime.utc(2026),
        ),
        const ManagerOfferProgress(ManagerOfferState.expired, device: device),
      ]);
    await launch(tester, gateway, 'account');
    await openDevice(tester);
    await tester.tap(switchFor('Manage devices and account access'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device']);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(gateway.calls, ['offer $device', 'check']);
    expect(offerRow, findsNothing);
    await gateway.dispose();
  });

  testWidgets('a failed settle of an ended offer tries again later', (
    tester,
  ) async {
    final gateway = OfferGateway()
      ..offerSent = SentManagerOffer(device, DateTime.utc(2026), false)
      ..refuse = const GatewayFailure(
        'manager_offer_failed',
        "Couldn't check the offer. Check the connection and try again.",
      )
      ..steps.add(
        const ManagerOfferProgress(ManagerOfferState.expired, device: device),
      );
    await launch(tester, gateway, 'account');
    await tester.pump();
    expect(gateway.calls, ['check']);
    gateway.refuse = null;
    await tester.pump(const Duration(seconds: 10));
    expect(gateway.calls, ['check']);
    await tester.pump(const Duration(seconds: 25));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['check', 'check']);
    await openSecurity(tester);
    expect(offerRow, findsNothing);
    await gateway.dispose();
  });

  testWidgets('an ended offer Station still holds open is checked again', (
    tester,
  ) async {
    final gateway = OfferGateway()
      ..offerSent = SentManagerOffer(device, DateTime.utc(2026), false)
      ..steps.addAll([
        ManagerOfferProgress(
          ManagerOfferState.waiting,
          device: device,
          expires: DateTime.utc(2026),
        ),
        const ManagerOfferProgress(ManagerOfferState.expired, device: device),
      ]);
    await launch(tester, gateway, 'account');
    await tester.pump();
    expect(gateway.calls, ['check']);
    await tester.pump(const Duration(seconds: 10));
    expect(gateway.calls, ['check']);
    await tester.pump(const Duration(seconds: 25));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['check', 'check']);
    await openSecurity(tester);
    expect(offerRow, findsNothing);
    await gateway.dispose();
  });

  testWidgets('an ended offer the state still shows is checked again', (
    tester,
  ) async {
    final gateway = OfferGateway()
      ..offerSent = SentManagerOffer(device, DateTime.utc(2026), false)
      ..keepsOffer = true
      ..steps.addAll([
        const ManagerOfferProgress(ManagerOfferState.expired, device: device),
        const ManagerOfferProgress(ManagerOfferState.expired, device: device),
      ]);
    await launch(tester, gateway, 'account');
    await tester.pump();
    expect(gateway.calls, ['check']);
    await tester.pump(const Duration(seconds: 10));
    expect(gateway.calls, ['check']);
    await tester.pump(const Duration(seconds: 25));
    await tester.pump();
    expect(gateway.calls, ['check', 'check']);
    gateway.offerSent = null;
    gateway.emit();
    await tester.pumpAndSettle();
    await gateway.dispose();
  });

  testWidgets('an offer finished by itself shows what is still owed', (
    tester,
  ) async {
    const notice =
        "The account keys weren't sent. On this phone, open Review Manager "
        'Requests, then send them.';
    final gateway = OfferGateway()
      ..offerSent = SentManagerOffer(device, DateTime.utc(2026), false)
      ..steps.add(
        const ManagerOfferProgress(
          ManagerOfferState.added,
          device: device,
          notice: notice,
        ),
      );
    await launch(tester, gateway, 'account');
    await tester.pumpAndSettle();
    expect(gateway.calls, ['check']);
    expect(find.text(notice), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an open offer holds other device changes and reopens', (
    tester,
  ) async {
    const other = 'tablet-device-2';
    final gateway = OfferGateway()
      ..more.add(TrustedDevice('3' * 64, '4' * 64, other, const ['view']))
      ..offerSent = SentManagerOffer(device, OfferGateway.expires, false)
      ..steps.add(
        const ManagerOfferProgress(ManagerOfferState.added, device: device),
      );
    await launch(tester, gateway, 'account');
    await openDevice(tester, other);
    expect(offerRow, findsOneWidget);
    expect(find.text('Waiting for the device to accept.'), findsOneWidget);
    for (final label in [
      'Control agents',
      'Manage devices and account access',
    ]) {
      expect(tester.widget<SwitchListTile>(switchFor(label)).onChanged, isNull);
    }
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Remove device'))
          .onPressed,
      isNull,
    );
    await tester.ensureVisible(offerRow);
    await tester.pumpAndSettle();
    await tester.tap(offerRow);
    await tester.pumpAndSettle();
    expect(gateway.calls, ['check']);
    expect(find.text('Manager added'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a reopened offer whose first check fails tries again', (
    tester,
  ) async {
    final gateway = OfferGateway()
      ..offerSent = SentManagerOffer(device, OfferGateway.expires, false)
      ..steps.add(
        const ManagerOfferProgress(ManagerOfferState.added, device: device),
      );
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    await tester.ensureVisible(offerRow);
    await tester.pumpAndSettle();
    gateway.refuse = const GatewayFailure(
      'manager_offer_failed',
      "Couldn't check the offer. Check the connection and try again.",
    );
    await tester.tap(offerRow);
    await tester.pump();
    await tester.pump();
    expect(gateway.calls, ['check']);
    expect(find.text('Manager added'), findsNothing);
    gateway.refuse = null;
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['check', 'check']);
    expect(find.text('Manager added'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('control still changes directly and manage never does', (
    tester,
  ) async {
    final gateway = OfferGateway();
    await launch(tester, gateway, 'account');
    await openDevice(tester);
    await tester.tap(switchFor('Control agents'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['role control false']);
    final controller = controllerOf(tester);
    final state = controller.snapshot!;
    await controller.changeDeviceRole(
      state,
      state.trustedDevices.single,
      TrustedDeviceRole.manage,
      true,
    );
    expect(gateway.calls, ['role control false']);
    await gateway.dispose();
  });

  testWidgets('an offered phone sees a notice in Devices', (tester) async {
    final gateway = OfferGateway()
      ..managesList = false
      ..received = true;
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    expect(
      find.text('A manager offered this phone manager access.'),
      findsOneWidget,
    );
    expect(find.text('Accept manager access'), findsOneWidget);
    gateway
      ..received = false
      ..emit();
    await tester.pumpAndSettle();
    expect(
      find.text('A manager offered this phone manager access.'),
      findsNothing,
    );
    expect(find.text('Ask to be a manager'), findsOneWidget);
    await gateway.dispose();
  });
}
