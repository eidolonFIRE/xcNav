import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// Asks the user to confirm deleting something. Resolves true only if they pressed Delete.
Future<bool> confirmDelete(BuildContext context, String message) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text("dialog.confirm.please".tr()),
      content: Text(message),
      actions: [
        TextButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_forever, color: Colors.red),
            label: Text("btn.Delete".tr())),
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text("btn.Cancel".tr())),
      ],
    ),
  );
  return result ?? false;
}
