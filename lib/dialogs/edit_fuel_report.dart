import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:xcnav/models/fuel_report.dart';
import 'package:xcnav/units.dart';
import 'package:xcnav/util.dart';
import 'package:xcnav/widgets/time_picker.dart';

/// [toDisplayTime] and [fromDisplayTime] optionally map times to/from the timezone shown in the picker.
Future<FuelReport?> dialogEditFuelReport(
    {required BuildContext context,
    required DateTime time,
    required DateTimeRange validRange,
    double? amount,
    DateTime Function(DateTime)? toDisplayTime,
    DateTime Function(DateTime)? fromDisplayTime}) async {
  if (toDisplayTime != null) {
    time = toDisplayTime(time);
    validRange = DateTimeRange(start: toDisplayTime(validRange.start), end: toDisplayTime(validRange.end));
  }
  return showDialog<FuelReport?>(
      context: context,
      routeSettings: const RouteSettings(name: "/dialog/edit_fuel_report"),
      builder: (context) {
        final amountFormKey = GlobalKey<FormState>(debugLabel: "FuelReportFormKey");
        final fuelAmountController =
            TextEditingController(text: amount == null ? null : printDoubleSimple(amount, decimals: 2));

        return StatefulBuilder(builder: (context, setState) {
          return AlertDialog(
            // The keyboard opens right away; scroll instead of overflowing
            scrollable: true,
            title: Text("Report Fuel Level".tr()),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                WheelPickerTime(
                  textStyle: const TextStyle(fontSize: 26.0, height: 1.2),
                  initialTime: time,
                  validRange: validRange,
                  onTimeChanged: (newTime) {
                    setState(() {
                      // Clamp time to valid range if provided
                      if (newTime.isBefore(validRange.start)) {
                        time = validRange.start;
                      } else if (newTime.isAfter(validRange.end)) {
                        time = validRange.end;
                      } else {
                        time = newTime;
                      }
                    });
                  },
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 100,
                      child: Form(
                        key: amountFormKey,
                        child: TextFormField(
                          controller: fuelAmountController,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 24),
                          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: false),
                          autofocus: true,
                          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9\.]'))],
                          validator: (value) {
                            if (value != null) {
                              if (value.trim().isEmpty) return "Empty".tr();
                            }
                            return null;
                          },
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(10.0),
                      child: Text(
                        getUnitStr(UnitType.fuel),
                        style: const TextStyle(fontSize: 24),
                      ),
                    )
                  ],
                )
              ],
            ),
            actions: [
              if (amount != null)
                ElevatedButton.icon(
                  onPressed: () {
                    Navigator.pop(context, FuelReport(DateTime.fromMillisecondsSinceEpoch(0), 0));
                  },
                  icon: const Icon(
                    Icons.delete,
                    color: Colors.red,
                  ),
                  label: Text("btn.Delete".tr()),
                ),
              ElevatedButton.icon(
                  onPressed: () {
                    if (amountFormKey.currentState?.validate() ?? false) {
                      Navigator.pop(context,
                          FuelReport(fromDisplayTime?.call(time) ?? time, parseAsDouble(fuelAmountController.text) ?? 0));
                    }
                  },
                  icon: const Icon(
                    Icons.check,
                    color: Colors.lightGreen,
                  ),
                  label: Text("btn.Save".tr()))
            ],
          );
        });
      });
}
