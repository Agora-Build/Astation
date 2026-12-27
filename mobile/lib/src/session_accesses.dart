import 'package:flutter/foundation.dart';

import 'account_widgets.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'session_access.dart';

/// What agents have for one session, for the account's Credentials.
class SessionAccesses extends ChangeNotifier {
  SessionAccesses(this.controller, this.reviewed);
  final WorkspaceController controller;

  /// The manager's state the list is read on.
  final WorkspaceSnapshot reviewed;

  List<SessionAccess> _list = const [];
  bool _disposed = false;

  /// The reads begun, so an older one's answer never replaces a newer one's.
  int _reads = 0;

  /// Still the manager and account the list was read on.
  bool get _current => managesAccount(controller, reviewed);

  /// Oldest first. Only a manager sees them.
  List<SessionAccess> get list => _current ? _list : const [];

  Future<void> read() async {
    if (!_current) return;
    final read = ++_reads;
    try {
      final list = await controller.gateway.sessionAccesses(
        reviewed.context,
        reviewed.account!.id,
      );
      if (read == _reads) _set(list);
    } catch (_) {
      // A list that can't be read stays as it was.
    }
  }

  /// Ends it now, as when its agent stops: nothing is confirmed, and there
  /// is no check on the device. The row goes once the removal went, and the
  /// list is read again. One that didn't go throws, and the row stays.
  Future<void> remove(SessionAccess access) async {
    if (!_current) {
      throw const GatewayFailure('context_changed', SessionAccess.stale);
    }
    await controller.gateway.removeSessionAccess(
      reviewed.context,
      reviewed.account!.id,
      access,
    );
    // A read begun before the removal still lists it.
    _reads++;
    _set([
      for (final row in _list)
        if (row.id != access.id) row,
    ]);
    await read();
  }

  void _set(List<SessionAccess> list) {
    if (_disposed) return;
    _list = list;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
