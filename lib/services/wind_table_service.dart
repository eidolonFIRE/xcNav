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
/// [tableAge] (ms): how old the table's wind is, when it's from the table.
typedef ShownWind = ({double windSpd, double windHdg, bool fromTable, int? tableAge});

/// A GPS fix's ground velocity (m/s east and north), with its altitude (meters MSL) and time (ms).
typedef GroundFix = ({int time, double alt, double east, double north});

/// How long [WindTableService.recentFixes] keeps fixes
const Duration groundFixHistory = Duration(minutes: 20);

/// Fixes this far from the current altitude (meters) fade to about a third. ~500 ft, one wind table band.
const double groundFixFadeAlt = 152.4;

/// Fixes this old fade to about a third.
const Duration groundFixFadeAge = Duration(minutes: 8);

/// How strongly to draw [fix] on the wind plot (0 to 1): fully for fixes just now at [alt], fading with the
/// altitude difference and with age.
double groundFixOpacity(GroundFix fix, {required int now, required double alt}) {
  final altFade = exp(-(fix.alt - alt).abs() / groundFixFadeAlt);
  final ageFade = exp(-max(0, now - fix.time) / groundFixFadeAge.inMilliseconds);
  return altFade * ageFade;
}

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
/// turn ([lastTurn]) and the wind table ([fresh], only trusted bands) measured the wind at [alt]. The next clean turn
/// switches back to the live wind. The table also fills in while there's no live wind. [now] (ms) dates the table wind.
ShownWind? pickShownWind({WindSolveResult? live, WindTable? fresh, WindEstimate? lastTurn, double? alt, int? now}) {
  final tableWind = alt == null ? null : fresh?.measuredWindAt(alt);
  final leftTurn = lastTurn != null &&
      alt != null &&
      (alt < lastTurn.minAlt - windTableTakeover || alt > lastTurn.maxAlt + windTableTakeover);
  if (tableWind != null && (live == null || leftTurn)) {
    return (
      windSpd: sqrt(tableWind.east * tableWind.east + tableWind.north * tableWind.north),
      windHdg: (atan2(tableWind.east, tableWind.north) + 2 * pi) % (2 * pi),
      fromTable: true,
      tableAge: now == null ? null : fresh!.ageAt(alt!, now)
    );
  }
  if (live == null) return null;
  return (windSpd: live.windSpd, windHdg: live.windHdg, fromTable: false, tableAge: null);
}

/// The wind indicator's label for table wind: "TABLE", or how old it is once older than [windTableUseAge]
/// ("45m OLD", "1h20 OLD"), which only happens on a cross-country leg with no fresh turns.
String tableLabel(int? ageMs) {
  if (ageMs == null || ageMs <= windTableUseAge.inMilliseconds) return "TABLE";
  final minutes = ageMs ~/ 60000;
  return minutes < 60 ? "${minutes}m OLD" : "${minutes ~/ 60}h${(minutes % 60).toString().padLeft(2, "0")} OLD";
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

  /// Clean fixes (the ones the table records from) over the last [groundFixHistory], oldest first. For the wind plot.
  final List<GroundFix> recentFixes = [];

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
    recentFixes.clear();
    _scheduleSave();
    notifyListeners();
  }

  /// Feed a GPS fix. [height] is meters above the ground. See [windTableGate] for the rest.
  void record(Geo geo,
      {required double? height, bool acroRun = false, double? minG, double? maxG, double? maxRotation}) {
    load();
    gate = windTableGate(height: height, acroRun: acroRun, minG: minG, maxG: maxG, maxRotation: maxRotation);
    if (gate == null && geo.spd > 1) {
      recentFixes.add((time: geo.time, alt: geo.alt, east: geo.spd * sin(geo.hdg), north: geo.spd * cos(geo.hdg)));
    }
    final cutoff = geo.time - groundFixHistory.inMilliseconds;
    while (recentFixes.isNotEmpty && recentFixes.first.time < cutoff) {
      recentFixes.removeAt(0);
    }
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

  /// How old a band may be and still be used now. See [windTrustAge].
  Duration trustAge(int nowMs) => windTrustAge(now: nowMs, lastTurn: lastEstimate?.time);

  /// Trusted bands only: the wind indicator, glide range and reserve predictions use these. See [trustAge].
  WindTable freshTable(int nowMs) => table.fresh(nowMs, maxAge: trustAge(nowMs));

  /// Wind for the wind indicator at [geo]. See [pickShownWind].
  ShownWind? shownWind(WindSolveResult? live, Geo? geo) => pickShownWind(
      live: live,
      fresh: geo == null ? null : freshTable(geo.time),
      lastTurn: lastEstimate,
      alt: geo?.alt,
      now: geo?.time);
}

final windTableService = WindTableService();
