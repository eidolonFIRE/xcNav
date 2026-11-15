import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/models/geo.dart';
import 'package:xcnav/models/wind_table.dart';
import 'package:xcnav/providers/wind.dart';
import 'package:xcnav/util.dart';

/// Wind for the wind indicator. [windHdg] is radians, the direction the wind blows toward.
typedef ShownWind = ({double windSpd, double windHdg, bool fromTable});

/// Lowest and highest g over the 2 seconds before [now] (ms).
({double? minG, double? maxG}) recentG(List<TimestampValue<double>> gForce, int now) {
  double? maxG, minG;
  for (int i = gForce.length - 1; i >= 0 && gForce[i].time > now - 2000; i--) {
    maxG = max(maxG ?? 0, gForce[i].value);
    minG = min(minG ?? double.infinity, gForce[i].value);
  }
  return (minG: minG, maxG: maxG);
}

/// Pick the wind to show at [alt] (meters MSL).
///
/// The live wind is shown, unless the pilot has climbed or descended more than [windTableTakeover] from the last clean
/// turn ([lastTurn]) and the wind table ([fresh], only recent bands) measured the wind at [alt]. The next clean turn
/// switches back to the live wind. The table also fills in while there's no live wind.
ShownWind? pickShownWind({WindSolveResult? live, WindTable? fresh, WindEstimate? lastTurn, double? alt}) {
  final tableWind = alt == null ? null : fresh?.measuredWindAt(alt);
  final leftTurn = lastTurn != null &&
      alt != null &&
      (alt < lastTurn.minAlt - windTableTakeover || alt > lastTurn.maxAlt + windTableTakeover);
  if (tableWind != null && (live == null || leftTurn)) {
    return (
      windSpd: sqrt(tableWind.east * tableWind.east + tableWind.north * tableWind.north),
      windHdg: (atan2(tableWind.east, tableWind.north) + 2 * pi) % (2 * pi),
      fromTable: true
    );
  }
  if (live == null) return null;
  return (windSpd: live.windSpd, windHdg: live.windHdg, fromTable: false);
}

/// The wind table: wind by altitude, learned from turns. Records in any flight, acro mode or not.
///
/// In acro mode the acro service feeds it (it knows about acro runs and rotation). Otherwise the app does, through
/// [handleGeo].
class WindTableService with ChangeNotifier {
  WindTable table = WindTable();
  final QuarterTurnWindFitter fitter = QuarterTurnWindFitter();

  /// Why the wind table isn't recording right now. Null while recording.
  String? gate = "No GPS yet";

  /// Newest turn fitted
  WindEstimate? lastEstimate;

  bool _loaded = false;
  Timer? _saveTimer;

  // Changed with the band height (100 ft -> 500 ft) so old band numbers are not misread
  static const _prefsKey = "acro.windTable500";

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw != null) {
        final loaded = WindTable.fromJson(jsonDecode(raw) as Map<String, dynamic>);
        // Keep anything recorded before the load finished
        loaded.bands.addAll(table.bands);
        table = loaded;
        table.expire(DateTime.now().millisecondsSinceEpoch);
        notifyListeners();
      }
    } catch (err, trace) {
      debugPrint("Failed to load wind table: $err\n$trace");
    }
  }

  void _scheduleSave() {
    _saveTimer ??= Timer(const Duration(seconds: 10), () async {
      _saveTimer = null;
      final prefs = await SharedPreferences.getInstance();
      prefs.setString(_prefsKey, jsonEncode(table.toJson()));
    });
  }

  void clear() {
    table.clear();
    fitter.clear();
    lastEstimate = null;
    _scheduleSave();
    notifyListeners();
  }

  /// Feed a GPS fix. [height] is meters above the ground. See [windTableGate] for the rest.
  void record(Geo geo,
      {required double? height, bool acroRun = false, double? minG, double? maxG, double? maxRotation}) {
    load();
    gate = windTableGate(height: height, acroRun: acroRun, minG: minG, maxG: maxG, maxRotation: maxRotation);
    if (gate == null) {
      final est = fitter.add(time: geo.time, alt: geo.alt, hdg: geo.hdg, spd: geo.spd);
      if (est != null) {
        table.add(est);
        lastEstimate = est;
        _scheduleSave();
      }
    } else {
      fitter.reset();
    }
    if (table.expire(geo.time)) _scheduleSave();
    notifyListeners();
  }

  /// Feed a GPS fix in flight outside acro mode. The gyro is off, so only g-load keeps acro out.
  void handleGeo(Geo geo, {required List<TimestampValue<double>> gForce, double? launchAlt}) {
    final ground = geo.ground ?? launchAlt;
    final g = recentG(gForce, geo.time);
    record(geo, height: ground == null ? null : geo.alt - ground, minG: g.minG, maxG: g.maxG);
  }

  /// Recent bands only. See [windTableUseAge].
  WindTable freshTable(int nowMs) => table.fresh(nowMs);

  /// Wind for the wind indicator at [geo]. See [pickShownWind].
  ShownWind? shownWind(WindSolveResult? live, Geo? geo) => pickShownWind(
      live: live, fresh: geo == null ? null : freshTable(geo.time), lastTurn: lastEstimate, alt: geo?.alt);
}

final windTableService = WindTableService();
