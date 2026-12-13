import 'package:flutter/material.dart';

Future<bool> runTransactionAction(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
    return true;
  } catch (error) {
    if (context.mounted) {
      final message = error is StateError
          ? error.message.toString()
          : 'Could not update this transaction. Please try again.';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
    return false;
  }
}
