import 'dart:math';

import 'package:flutter/material.dart';
import 'package:xcnav/models/geo.dart';
import 'package:xcnav/models/wind_table.dart';
import 'package:xcnav/providers/my_telemetry.dart';
import 'package:xcnav/services/wind_table_service.dart';
import 'package:xcnav/units.dart';

/// The wind table's measured bands, highest first. The band at [currentBand] is highlighted, stale ones are grey.
class WindTableGrid extends StatelessWidget {
  final WindTable table;
  final int? currentBand;

  /// Older bands aren't used: shown grey. See [WindTableService.trustAge].
  final Duration trustAge;

  const WindTableGrid({super.key, required this.table, this.currentBand, this.trustAge = windTableUseAge});

  static const _dim = TextStyle(color: Colors.grey, fontSize: 13);

  String _dist(double meters) =>
      "${printValue(UnitType.distFine, meters, decimals: 0)} ${getUnitStr(UnitType.distFine)}";

  /// A band as "1000-1500 ft" MSL
  String _range(int band) =>
      "${printValue(UnitType.distFine, WindTable.bandBottom(band), decimals: 0)}-${_dist(WindTable.bandBottom(band + 1))}";
  String _speed(double mps) => "${printValue(UnitType.speed, mps, decimals: 0)} ${getUnitStr(UnitType.speed)}";

  String _age(int ms) {
    final minutes = (DateTime.now().millisecondsSinceEpoch - ms) ~/ 60000;
    return minutes < 1 ? "now" : (minutes < 60 ? "${minutes}m" : "${minutes ~/ 60}h${minutes % 60}m");
  }

  Widget _windArrow(double towardHdg) => Transform.rotate(
      angle: towardHdg, child: const Icon(Icons.arrow_upward, size: 18, color: Colors.lightBlueAccent));

  @override
  Widget build(BuildContext context) {
    final keys = table.bands.keys.toList()..sort((a, b) => b.compareTo(a));
    if (keys.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(8),
        child: Text("Empty. Fills in from GPS whenever you circle (not during acro), one band per 500 ft MSL.",
            style: _dim),
      );
    }
    final current = currentBand;
    const header = TextStyle(color: Colors.grey, fontSize: 12);
    return Table(
      columnWidths: const {
        0: FlexColumnWidth(1.9),
        1: FlexColumnWidth(1.4),
        2: FlexColumnWidth(1.1),
        3: FlexColumnWidth(1.1),
        4: FlexColumnWidth(0.6),
        5: FlexColumnWidth(0.9),
      },
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: [
        TableRow(children: [
          const Text("MSL", style: header),
          const Text("From", style: header),
          const Text("Wind", style: header),
          const Text("Airspd", style: header),
          const Text("Fits", style: header),
          const Text("Age", style: header),
        ]),
        // Measured layers only, highest first
        for (final key in keys)
          () {
            final band = table.bands[key]!;
            // Grey: too old for the wind indicator, glide range and reserve predictions
            final stale = DateTime.now().millisecondsSinceEpoch - band.updated > trustAge.inMilliseconds;
            final style = TextStyle(color: key == current ? Colors.amber : (stale ? Colors.grey : null));
            return TableRow(children: [
              Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(_range(key), style: style)),
              Row(children: [
                _windArrow(band.fromHdg + pi),
                Text(" ${(band.fromHdg * 180 / pi).round().toString().padLeft(3, "0")}°", style: style),
              ]),
              Text(_speed(band.speed), style: style),
              Text(_speed(band.airspeed), style: style),
              Text("${band.count}", style: style),
              Text(_age(band.updated), style: style),
            ]);
          }(),
      ],
    );
  }
}

/// Older ground speed points for the wind dialog's circle fit, in its frame (x east, y south), each with how
/// strongly to draw it: fully just now at this altitude, fading with altitude difference and age.
List<({double x, double y, double opacity})> windPlotHistory(Geo? geo) {
  final fixes = windTableService.recentFixes;
  if (fixes.isEmpty) return const [];
  final now = geo?.time ?? fixes.last.time;
  final alt = geo?.alt ?? fixes.last.alt;
  return [for (final f in fixes) (x: f.east, y: -f.north, opacity: groundFixOpacity(f, now: now, alt: alt))];
}

/// The wind table, for under the wind dialog's circle fit. The band you're in is highlighted.
class WindTableSection extends StatelessWidget {
  const WindTableSection({super.key});

  static const _dim = TextStyle(color: Colors.grey, fontSize: 13);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
        listenable: windTableService,
        builder: (context, _) {
          final alt = myTelemetry.geo?.alt;
          final gate = windTableService.gate;
          return Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                Expanded(child: Text("Wind by Altitude", style: Theme.of(context).textTheme.titleMedium)),
                IconButton(
                    tooltip: "Clear wind table",
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => showDialog(
                        context: context,
                        builder: (context) => AlertDialog(
                              title: const Text("Clear the wind table?"),
                              actions: [
                                TextButton(onPressed: () => Navigator.pop(context), child: const Text("Cancel")),
                                TextButton(
                                    onPressed: () {
                                      windTableService.clear();
                                      Navigator.pop(context);
                                    },
                                    child: const Text("Clear")),
                              ],
                            ))),
              ]),
              Text(gate == null ? "Recording" : "Not recording: $gate", style: _dim),
              const SizedBox(height: 4),
              WindTableGrid(
                  table: windTableService.table,
                  currentBand: alt == null ? null : WindTable.bandFor(alt),
                  trustAge: windTableService.trustAge(DateTime.now().millisecondsSinceEpoch)),
            ]),
          );
        });
  }
}
