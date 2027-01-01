import 'package:astation_mobile/src/models.dart';

import 'preview_gateway.dart';

/// The people of the design, in a session of this phone's.
const mina = (id: 1301, name: 'Mina', isOwner: false, place: 0);
const tom = (id: 1302, name: 'Tom', isOwner: false, place: 1);

/// Whose session it is, for a guest.
const lee = (id: 1201, name: 'Lee', isOwner: true, place: 0);

CanvasPlace livePlace(
  int uid, {
  int? keeper = 1201,
  Set<int> owners = const {1201},
}) => CanvasPlace(
  appId: 'app',
  uid: uid,
  channel: 'c',
  key: 'k',
  token: 't',
  keeper: keeper,
  owners: owners,
);

extension NativeSession on PreviewGateway {
  /// What the phone's native side says of the newest session.
  void tellSession({
    SessionPhase phase = SessionPhase.on,
    String why = '',
    bool isLost = false,
    bool isGuest = false,
    bool hasVoiceAI = false,
    bool muted = false,
    String? session,
    int? me,
    List<SessionPerson> people = const [],
    Set<int> speaking = const {},
    bool answering = false,
    int? hears,
    bool asks = false,
    bool wasRefused = false,
    String? link,
    int? screen,
    List<SessionWords> words = const [],
    bool draws = true,
    CanvasPlace? canvas,
    bool sharesScreen = false,
    String? screenTrouble,
    String? trouble,
  }) {
    final isOn = phase == SessionPhase.on;
    final own = me ?? (isGuest ? 1303 : 1201);
    sessionStates.add(
      SessionState(
        id: sessions.last.id,
        phase: phase,
        why: why,
        isLost: isLost,
        isGuest: isGuest,
        hasVoiceAI: hasVoiceAI,
        muted: muted,
        session: session ?? (phase == SessionPhase.starting ? '' : 'd1'),
        me: own,
        owner: isGuest ? 'Lee' : null,
        place: isGuest ? 2 : null,
        people: people,
        speaking: speaking,
        answering: answering,
        hears: hears,
        asks: asks,
        wasRefused: wasRefused,
        link: link,
        screen: screen,
        words: words,
        canvas: canvas ?? (isOn && draws ? livePlace(own) : null),
        sharesScreen: sharesScreen,
        screenTrouble: screenTrouble,
        trouble: trouble,
      ),
    );
  }
}
