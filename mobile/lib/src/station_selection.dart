import 'package:flutter/material.dart';

import 'models.dart';
import 'reveal.dart';

Future<String?> chooseStation(BuildContext context, WorkspaceSnapshot state) {
  final builtIn = state.environment.station;
  var custom = state.station != builtIn;
  var address = custom ? state.station : '';
  String? error;
  return showDialog<String>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: const Text('Choose Station'),
        content: RevealNewContent(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('Built-in')),
                    ButtonSegment(value: true, label: Text('Custom')),
                  ],
                  selected: {custom},
                  onSelectionChanged: (value) => update(() {
                    custom = value.single;
                    error = null;
                  }),
                ),
                const SizedBox(height: 16),
                if (custom)
                  TextFormField(
                    initialValue: address,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: 'Registered Station URL',
                      hintText: 'https://station.example.com',
                      errorText: error,
                      errorMaxLines: 2,
                    ),
                    onChanged: (value) {
                      address = value.trim();
                      if (error != null) update(() => error = null);
                    },
                  )
                else
                  SelectableText(builtIn),
                if (state.account != null) ...[
                  const SizedBox(height: 16),
                  const Text(
                    'Changing Station closes your connections and signs you out on this phone.',
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (custom) {
                final uri = Uri.tryParse(address);
                if (uri == null ||
                    uri.scheme != 'https' ||
                    uri.host.isEmpty ||
                    !uri.host.contains('.') ||
                    uri.origin != address) {
                  update(
                    () => error =
                        'Enter the exact HTTPS origin registered in Portal.',
                  );
                  return;
                }
              }
              Navigator.pop(dialog, custom ? address : builtIn);
            },
            child: const Text('Use Station'),
          ),
        ],
      ),
    ),
  );
}
