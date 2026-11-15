import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/models/acro_log.dart';
import 'package:xcnav/models/flight_log.dart';
import 'package:xcnav/models/fuel_report.dart';
import 'package:xcnav/models/geo.dart';
import 'package:xcnav/settings_service.dart';
import 'package:xcnav/units.dart';
import 'package:xcnav/widgets/log_summary.dart';
import 'package:xcnav/util.dart';

/// 300 s log, GPS at 1 Hz, g at 20 Hz, starting [startHeight] m above flat ground at 0 m.
/// Two maneuvers at 2.5 g sinking 5 m/s: 60-90 s and 150-170 s. Level at 1 g otherwise.
FlightLog acroFlight({double startHeight = 1000, bool withG = true}) {
  bool maneuvering(double t) => (t >= 60 && t < 90) || (t >= 150 && t < 170);
  double alt = startHeight;
  final samples = <Geo>[];
  for (int t = 0; t <= 300; t++) {
    if (maneuvering(t - 1)) alt -= 5;
    samples.add(Geo(lat: 40, lng: -105, alt: alt, timestamp: t * 1000, hdg: 0, spd: 10)..ground = 0);
  }
  final g = <TimestampValue<double>>[
    if (withG)
      for (int ms = 0; ms <= 300000; ms += 50) TimestampValue(ms, maneuvering(ms / 1000) ? 2.5 : 1.0)
  ];
  return FlightLog(samples: samples, gForceSamples: g);
}

void main() {
  test("finds each maneuver as a run", () {
    final stats = AcroLogStats(detectAcroRuns(acroFlight(), hardDeck: 300));
    expect(stats.count, 2);
    final [first, second] = stats.runs;
    expect(first.start, closeTo(60000, 500));
    expect(second.start, closeTo(150000, 500));
    // Ends a few seconds after the maneuver, once the sink settles
    expect(first.duration.inSeconds, inInclusiveRange(30, 36));
    expect(second.duration.inSeconds, inInclusiveRange(20, 26));
    expect(stats.duration, first.duration + second.duration);
    expect(stats.elevLost, closeTo(250, 15));
  });

  test("nothing without g samples", () {
    expect(detectAcroRuns(acroFlight(withG: false), hardDeck: 300), isEmpty);
  });

  test("nothing below the hard deck", () {
    expect(detectAcroRuns(acroFlight(startHeight: 250), hardDeck: 300), isEmpty);
  });

  test("a run still going at the end of the log counts", () {
    // Log stops 10 s into the second maneuver
    final full = acroFlight();
    final cut = FlightLog(
        samples: full.samples.where((s) => s.time <= 160000).toList(),
        gForceSamples: full.gForceSamples.where((g) => g.time <= 160000).toList());
    expect(detectAcroRuns(cut, hardDeck: 300).length, 2);
  });

  test("cached per log and hard deck", () {
    final log = acroFlight();
    final a = acroLogStats(log, hardDeck: 300);
    expect(identical(acroLogStats(log, hardDeck: 300), a), isTrue);
    expect(acroLogStats(log, hardDeck: 2000).count, 0);
  });

  test("G-Force tab dots: acro runs in time order with the g-force events", () async {
    SharedPreferences.setMockInitialValues({});
    settingsMgr = SettingsMgr(await SharedPreferences.getInstance());
    final log = acroFlight();
    final tapped = <String>[];
    final dots =
        gForceDots(log, onEvent: (i) => tapped.add("event $i"), onAcroRun: (run) => tapped.add("run ${run.start}"));
    final acro = dots.where((d) => d.acro).toList();
    expect(acro.length, 2);
    expect(dots.length, log.gForceEvents.length + 2);
    for (int i = 1; i < dots.length; i++) {
      expect(dots[i].center, greaterThanOrEqualTo(dots[i - 1].center));
    }
    expect(acro.first.maxG, 2.5);
    acro.last.onTap();
    expect(tapped.single, startsWith("run 1"));
  });

  test("altitude gained per fuel", () {
    // 600 m gained on 4 L
    final stat = FuelStat(4, const Duration(hours: 1), 0, 4, 0, 0, 0, 600);
    final expected = unitConverters[UnitType.distFine]!(600) / unitConverters[UnitType.fuel]!(4);
    expect(LogSummary.altPerFuel(stat), expected.round().toString());
    expect(LogSummary.altPerFuel(FuelStat(0, const Duration(hours: 1), 0, 0, 0, 0, 0, 600)), "?");
  });
}
