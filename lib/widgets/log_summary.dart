import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:xcnav/models/acro_log.dart';
import 'package:xcnav/models/climb_stats.dart';
import 'package:xcnav/models/flight_log.dart';
import 'package:xcnav/models/fuel_report.dart';
import 'package:xcnav/settings_service.dart';
import 'package:xcnav/units.dart';

class LogSummary extends StatelessWidget {
  LogSummary({
    super.key,
    required this.log,
    this.onClimbSelected,
  });

  final FlightLog log;

  /// Fork: a best climb row was tapped: show that stretch.
  final void Function(DateTimeRange range)? onClimbSelected;

  /// Fork: a best climb row: tap it to see that stretch on the altitude chart.
  Widget climbRow(String title, Duration window, double rate) {
    final best = logBestClimb(log, window: window);
    final onTap = onClimbSelected;
    return InkWell(
      onTap: best == null || onTap == null
          ? null
          : () => onTap(DateTimeRange(
              start: DateTime.fromMillisecondsSinceEpoch(best.start),
              end: DateTime.fromMillisecondsSinceEpoch(best.end))),
      child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text.rich(TextSpan(children: [
          TextSpan(text: title),
          if (best != null && onTap != null)
            const WidgetSpan(child: Icon(Icons.zoom_in, size: 18, color: Colors.yellowAccent)),
        ])),
        Text.rich(
          richValue(UnitType.vario, rate, decimals: 1, unitStyle: unitStyle),
          textAlign: TextAlign.end,
        ),
      ]),
    );
  }
  final dateFormat = DateFormat("h:mm a");
  static const unitStyle = TextStyle(color: Colors.grey, fontSize: 12);

  final scrollController = ScrollController();

  /// Altitude gained per unit of fuel burned, in the pilot's units. "?" with no fuel burned.
  static String altPerFuel(FuelStat stat) => stat.amount > 0
      ? (unitConverters[UnitType.distFine]!(stat.altGained) / unitConverters[UnitType.fuel]!(stat.amount))
          .round()
          .toString()
      : "?";

  /// Height that shows every row of [log]'s summary without scrolling, including the log screen's padding around it.
  static double heightFor(FlightLog log, TextScaler textScaler) {
    final showFuelStats = log.fuelReportController.getSumFuelStat(log.samples) != null;
    final rows = 13 + (showFuelStats ? 3 : 0); // Fork: +2 for the 1 and 3 min climbs
    final dividers = 2 + (showFuelStats ? 1 : 0);
    // Rows are 16 px text at 1.5 line height; 20 px padding around; a little to spare
    return rows * textScaler.scale(16) * 1.5 + dividers * 10 + 20 + 8;
  }

  @override
  Widget build(BuildContext context) {
    final showFuelStats = log.fuelReportController.getSumFuelStat(log.samples) != null;
    final acro = acroLogStats(log, hardDeck: settingsMgr.acroHardDeck.value);
    return DefaultTextStyle.merge(
      style: const TextStyle(fontSize: 16, height: 1.5),
      child: Scrollbar(
        thumbVisibility: true,
        trackVisibility: true,
        controller: scrollController,
        child: Padding(
          padding: const EdgeInsets.only(right: 10),
          child: ListView(shrinkWrap: true, controller: scrollController, children: [
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text("log_summary.Duration".tr()),
              Text.rich(
                  richHrMin(
                      duration: log.durationTime,
                      longUnits: false,
                      // valueStyle: Theme.of(context).textTheme.bodyMedium!,
                      unitStyle: unitStyle),
                  textAlign: TextAlign.end)
            ]),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text("log_summary.Distance".tr()),
              Text.rich(
                richValue(UnitType.distCoarse, log.durationDist, decimals: 1, unitStyle: unitStyle),
                textAlign: TextAlign.end,
              ),
            ]),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text("log_summary.Avg Speed".tr()),
              Text.rich(
                richValue(UnitType.speed, log.meanSpd, decimals: 1, unitStyle: unitStyle),
                textAlign: TextAlign.end,
              ),
            ]),
            const Divider(
              height: 10,
            ),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text.rich(TextSpan(children: [
                WidgetSpan(
                    child: Icon(
                  Icons.vertical_align_top,
                  size: 20,
                )),
                TextSpan(text: "log_summary.Max Altitude".tr()),
              ])),
              Text.rich(
                richValue(UnitType.distFine, log.maxAlt, decimals: 1, unitStyle: unitStyle),
                textAlign: TextAlign.end,
              ),
            ]),
            // Fork: best climbs, tap to see them
            climbRow("log_summary.Best 30sec Climb".tr(), const Duration(seconds: 30), log.bestClimb),
            for (final minutes in const [1, 3])
              climbRow("Best $minutes min Climb", Duration(minutes: minutes),
                  logBestClimb(log, window: Duration(minutes: minutes))?.rate ?? 0),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text.rich(TextSpan(children: [
                WidgetSpan(
                    child: Icon(
                  Icons.show_chart,
                  size: 20,
                )),
                TextSpan(text: "log_summary.Total Elev Gain".tr())
              ])),
              Text.rich(
                richValue(UnitType.distFine, log.altGained, decimals: 0, unitStyle: unitStyle),
                textAlign: TextAlign.end,
              ),
            ]),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text.rich(TextSpan(children: [
                WidgetSpan(child: Transform.flip(flipY: true, child: Icon(Icons.show_chart, size: 20))),
                TextSpan(text: "Total Acro Elev")
              ])),
              Text.rich(
                richValue(UnitType.distFine, acro.elevLost, decimals: 0, unitStyle: unitStyle),
                textAlign: TextAlign.end,
              ),
            ]),
            const Divider(
              height: 10,
            ),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text("log_summary.Max G-Force".tr()),
              Text(
                printDouble(value: log.maxG(), digits: 2, decimals: 2),
                textAlign: TextAlign.end,
              ),
            ]),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text("log_summary.Duration_2G".tr()),
              Text.rich(
                richMinSec(duration: log.durationOver2G, unitStyle: unitStyle),
                textAlign: TextAlign.end,
              ),
            ]),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text("Acro Runs"),
              Text("${acro.count}", textAlign: TextAlign.end),
            ]),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text("Acro Duration"),
              Text.rich(
                richMinSec(duration: acro.duration, unitStyle: unitStyle),
                textAlign: TextAlign.end,
              ),
            ]),

            // --- Fuel Stats
            if (showFuelStats)
              Divider(
                height: 10,
              ),
            if (showFuelStats)
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                Text("log_summary.Fuel Burn Rate".tr()),
                Text.rich(TextSpan(children: [
                  TextSpan(
                      text: printValue(UnitType.fuel, log.fuelReportController.getSumFuelStat(log.samples)?.rate ?? 0,
                              decimals: 1) ??
                          "?"),
                  TextSpan(text: fuelRateStr, style: unitStyle)
                ])),
              ]),
            if (showFuelStats)
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                Text("log_summary.Fuel Efficiency".tr()),
                Text.rich(TextSpan(children: [
                  TextSpan(
                      text: printValue(
                              UnitType.distCoarse,
                              (log.fuelReportController.getSumFuelStat(log.samples)?.mpl ?? 0) /
                                  unitConverters[UnitType.fuel]!(1),
                              decimals: 1) ??
                          "?"),
                  TextSpan(text: fuelEffStr, style: unitStyle)
                ]))
              ]),
            if (showFuelStats)
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                Text("Alt Gain per Fuel"),
                Text.rich(TextSpan(children: [
                  TextSpan(text: altPerFuel(log.fuelReportController.getSumFuelStat(log.samples)!)),
                  TextSpan(
                      text: " ${getUnitStr(UnitType.distFine)}/${getUnitStr(UnitType.fuel)}", style: unitStyle)
                ]))
              ]),
          ]),
        ),
      ),
    );
  }
}
