import 'package:flutter/material.dart';

import 'account_connection.dart';
import 'account_widgets.dart';
import 'theme.dart';

/// Every place where agents can use something, to tick.
class AccessSheet extends StatefulWidget {
  const AccessSheet({
    super.key,
    required this.access,
    this.checked = true,
    required this.onSave,
  });
  final ConnectionAccess access;

  /// The save asks for the device's check.
  final bool checked;
  final Future<String?> Function(List<ConnectionPlace>) onSave;

  @override
  State<AccessSheet> createState() => _AccessSheetState();
}

class _AccessSheetState extends State<AccessSheet> with SheetSaving {
  late final ticked = widget.access.ticked;

  @override
  Widget build(BuildContext context) {
    final access = widget.access;
    final everywhere = ticked.contains(ConnectionPlace.global);
    return AccountSheet(
      title: access.title,
      text: ConnectionAccess.text,
      problem: problem,
      button: widget.checked ? 'Save with $deviceCheck' : 'Save',
      onSave: saving
          ? null
          : () => run(
              () async =>
                  access.refusal(ticked) ??
                  await widget.onSave(access.places(ticked)),
            ),
      children: [
        const SizedBox(height: 6),
        for (final part in access.parts) ...[
          if (part.title.isNotEmpty) SectionLabel(part.title),
          for (final row in part.rows)
            SheetTick(
              key: ValueKey('access-${row.place.scope}-${row.place.id ?? ''}'),
              title: row.title,
              sub: row.detail,
              value: ticked.contains(row.place),
              // Every host covers the rest.
              onChanged: everywhere && row.place != ConnectionPlace.global
                  ? null
                  : (on) => setState(
                      () =>
                          on ? ticked.add(row.place) : ticked.remove(row.place),
                    ),
            ),
        ],
      ],
    );
  }
}
