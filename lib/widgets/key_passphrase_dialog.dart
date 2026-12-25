import 'package:flutter/material.dart';

Future<String?> requestKeyPassphrase(BuildContext context, String prompt) {
  var passphrase = '';
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: const Text('Unlock SSH key'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(prompt),
          const SizedBox(height: 16),
          TextField(
            autofocus: true,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: 'Key passphrase',
              border: OutlineInputBorder(),
            ),
            onChanged: (value) => passphrase = value,
            onSubmitted: (value) => Navigator.pop(ctx, value),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, passphrase),
          child: const Text('Unlock'),
        ),
      ],
    ),
  );
}
