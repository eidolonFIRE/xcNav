import 'dart:math';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:xcnav/models/acro.dart';
import 'package:xcnav/models/wind_table.dart';
import 'package:xcnav/providers/wind.dart';
import 'package:xcnav/services/acro_service.dart';
import 'package:xcnav/settings_service.dart';
import 'package:xcnav/units.dart';
import 'package:xcnav/widgets/wind_table_section.dart';

/// Wind table and acro predictions, mostly for debugging.
class ViewWindTable extends StatefulWidget {
  const ViewWindTable({super.key});

  @override
  State<ViewWindTable> createState() => _ViewWindTableState();
}

class _ViewWindTableState extends State<ViewWindTable> {
  static const _dim = TextStyle(color: Colors.grey, fontSize: 13);

  @override
  void initState() {
    super.initState();
    acroService.load();
  }

  String _dist(double meters) =>
      "${printValue(UnitType.distFine, meters, decimals: 0)} ${getUnitStr(UnitType.distFine)}";
  String _coarse(double meters) =>
      "${printValue(UnitType.distCoarse, meters, decimals: 2)} ${getUnitStr(UnitType.distCoarse)}";
  String _speed(double mps) => "${printValue(UnitType.speed, mps, decimals: 0)} ${getUnitStr(UnitType.speed)}";
  String _vario(double mps) => "${printValue(UnitType.vario, mps, decimals: 0)} ${getUnitStr(UnitType.vario)}";

  /// Distance and compass direction of an offset in meters east and north
  String _offset(WindVector m) {
    final dist = sqrt(m.east * m.east + m.north * m.north);
    const names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"];
    final hdg = (atan2(m.east, m.north) * 180 / pi + 360) % 360;
    return "${_coarse(dist)} ${names[((hdg + 22.5) ~/ 45) % 8]}";
  }

  Widget _card(String title, List<Widget> children, {Widget? trailing}) {
    return Card(
      color: Colors.grey.shade900,
      margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(title, style: Theme.of(context).textTheme.titleMedium)),
            if (trailing != null) trailing,
          ]),
          const SizedBox(height: 6),
          ...children,
        ]),
      ),
    );
  }

  Widget _row(String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(children: [Expanded(child: Text(label, style: _dim)), Text(value)]),
      );

  Widget _table(AcroService acro) {
    final ref = acro.groundRef;
    return WindTableGrid(
        table: acro.table,
        trustAge: acro.winds.trustAge(DateTime.now().millisecondsSinceEpoch),
        currentBand: acro.height == null || ref == null ? null : WindTable.bandFor(acro.height! + ref));
  }

  @override
  Widget build(BuildContext context) {
    final liveWind = Provider.of<Wind>(context).result;
    return ListenableBuilder(
        listenable: acroService,
        builder: (context, _) {
          final acro = acroService;
          final prediction = acro.prediction;
          final wp = acro.acroWaypoint;
          final refName = switch (acro.groundRefSource) {
            AcroGroundRef.waypoint => "ground at \"${wp?.name}\"",
            AcroGroundRef.launch => "launch",
            AcroGroundRef.here => "ground below you",
            null => "unknown",
          };
          final run = acro.lastRun;
          return ListView(padding: const EdgeInsets.only(bottom: 16), children: [
            // --- Table
            _card(
                "Wind Table",
                [
                  _row("Recording", acro.tableGate == null ? "Yes" : "No: ${acro.tableGate}"),
                  _row("Turn so far",
                      "${acro.fitter.sampleCount} fixes, track swung ${(acro.fitter.span * 180 / pi).round()}°"),
                  _row(
                      "Airspeed held",
                      acro.fitter.airspeed == null
                          ? "not yet (${QuarterTurnWindFitter.minAirspeedFits} fits)"
                          : acro.height == null || acro.groundRef == null
                              ? "${_speed(acro.fitter.airspeed!)} at sea level"
                              : _speed(acro.fitter.airspeed! / sqrt(densityRatio(acro.height! + acro.groundRef!)))),
                  _row("Height & hard deck from", refName),
                  if (liveWind != null)
                    _row("Live wind (xcNav)",
                        "${((liveWind.windHdg * 180 / pi + 180) % 360).round()}° at ${_speed(liveWind.windSpd)}"),
                  const Divider(),
                  _table(acro),
                ],
                trailing: IconButton(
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
                                      acroService.clearTable();
                                      Navigator.pop(context);
                                    },
                                    child: const Text("Clear")),
                              ],
                            )))),

            // --- Reserve predictions
            _card("If You Throw Your Reserve", [
              _row("Height now", acro.height == null ? "-" : _dist(acro.height!)),
              _row("Hard deck", _dist(settingsMgr.acroHardDeck.value)),
              if (prediction == null)
                const Text("Needs wind (table or live) and a height above the ground.", style: _dim)
              else ...[
                for (final l in prediction.throwNow)
                  _row(
                      "Now, ${_vario(l.rate)} reserve",
                      wp == null
                          ? "drifts ${_offset(metersBetween(l.throwAt, l.landAt))}"
                          : _fromWp(wp.latlng.first, l)),
                for (final l in prediction.throwAtHardDeck)
                  if (l.throwHeight != prediction.landings.first.throwHeight)
                    _row(
                        "At hard deck, ${_vario(l.rate)} reserve",
                        wp == null
                            ? "drifts ${_offset(metersBetween(l.throwAt, l.landAt))}"
                            : _fromWp(wp.latlng.first, l)),
                if (wp != null) ...[
                  _row("Lower third lands", _offset(metersBetween(wp.latlng.first, prediction.lowerThirdCenter))),
                  if (prediction.startAt != null)
                    _row("Acro start point",
                        "${_offset(metersBetween(wp.latlng.first, prediction.startAt!))} of \"${wp.name}\""),
                ] else
                  const Text("Add a waypoint named \"$acroWaypointName\" to see landings relative to it.", style: _dim),
              ],
            ]),

            // --- Acro descent rate
            _card("Acro Descent", [
              _row("Average used", _vario(settingsMgr.acroDescentRate.value)),
              _row("Runs learned", "${settingsMgr.acroDescentRuns.value}"),
              _row("Run in progress",
                  acro.runDetector.running ? "Yes, ${_entryName(acro.runDetector.runEntry)} entry" : "No"),
              _row("Rotation now",
                  acro.rotationRecord.isEmpty ? "no gyro data" : "${acro.rotationRecord.last.value.round()}°/s"),
              if (run != null)
                _row("Last run",
                    "${_entryName(run.entry)}, ${_vario(run.descentRate)}, ${run.duration.inSeconds}s${run.endedAtHardDeck ? ", to hard deck" : ""}${run.accepted ? "" : " (not used)"}"),
            ]),
          ]);
        });
  }

  String _entryName(AcroEntry? entry) => switch (entry) {
        AcroEntry.stall => "stall",
        AcroEntry.sharpTurn => "sharp turn",
        AcroEntry.gLoad => "g-load",
        null => "-",
      };

  String _fromWp(LatLng wpLatLng, ReserveLanding l) => "${_offset(metersBetween(wpLatLng, l.landAt))} of Acro";
}
