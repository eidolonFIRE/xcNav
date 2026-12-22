import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:xcnav/models/wind_table.dart';

/// GPS fixes around a steady climbing turn: [airspeed] m/s through the air, wind blowing toward the east.
List<({int time, double alt, double hdg, double spd})> climbingTurn(
    {double airspeed = 12,
    double wind = 4,
    double degPerSec = 10,
    double climb = 1.5,
    int seconds = 72,
    double startAlt = 1600,
    int start = 0}) {
  final fixes = <({int time, double alt, double hdg, double spd})>[];
  for (int t = 0; t <= seconds; t++) {
    final heading = t * degPerSec * pi / 180;
    final east = airspeed * sin(heading) + wind;
    final north = airspeed * cos(heading);
    fixes.add((
      time: start + t * 1000,
      alt: startAlt + climb * t,
      hdg: (atan2(east, north) + 2 * pi) % (2 * pi),
      spd: sqrt(east * east + north * north)
    ));
  }
  return fixes;
}

void main() {
  group("circle fit", () {
    test("points on a circle", () {
      final xs = <double>[], ys = <double>[];
      for (int i = 0; i < 6; i++) {
        final a = i * 0.3;
        xs.add(3 + 10 * cos(a));
        ys.add(-2 + 10 * sin(a));
      }
      final fit = fitCircleTaubin(xs, ys)!;
      expect(fit.cx, closeTo(3, 1e-6));
      expect(fit.cy, closeTo(-2, 1e-6));
      expect(fit.r, closeTo(10, 1e-6));
      expect(fit.rms, closeTo(0, 1e-6));
    });

    test("too few points", () {
      expect(fitCircleTaubin([1, 2], [1, 2]), isNull);
    });

    test("heading span wraps through north", () {
      expect(headingSpan([350 * pi / 180, 10 * pi / 180]), closeTo(20 * pi / 180, 1e-9));
      expect(headingSpan([0, pi / 2, pi]), closeTo(pi, 1e-9));
    });
  });

  group("quarter turn wind", () {
    test("finds the wind on each quarter of a steady turn", () {
      final fitter = QuarterTurnWindFitter();
      final estimates = <WindEstimate>[];
      for (final f in climbingTurn()) {
        final est = fitter.add(time: f.time, alt: f.alt, hdg: f.hdg, spd: f.spd);
        if (est != null) estimates.add(est);
      }
      // 720° of turn, one estimate each 90° or so
      expect(estimates.length, greaterThanOrEqualTo(6));
      for (final est in estimates) {
        expect(est.east, closeTo(4, 0.1));
        expect(est.north, closeTo(0, 0.1));
        expect(est.airspeed, closeTo(12, 0.1));
      }
    });

    test("a slow turn in a 1000 ft/min climb still fits", () {
      final fitter = QuarterTurnWindFitter();
      int fits = 0;
      // 90° every 20 s, climbing 1000 ft/min
      for (final f in climbingTurn(degPerSec: 4.5, climb: 1000 / 196.85, seconds: 120)) {
        if (fitter.add(time: f.time, alt: f.alt, hdg: f.hdg, spd: f.spd) != null) fits++;
      }
      expect(fits, greaterThanOrEqualTo(4));
    });

    test("holds the airspeed once fits agree, scaled for thinner air", () {
      final fitter = QuarterTurnWindFitter();
      expect(fitter.airspeed, isNull);
      for (final f in climbingTurn(climb: 0)) {
        fitter.add(time: f.time, alt: f.alt, hdg: f.hdg, spd: f.spd);
      }
      // 12 m/s true airspeed at 1600 m is less at sea level
      expect(fitter.airspeed, closeTo(12 * sqrt(densityRatio(1600)), 0.05));
      fitter.reset();
      expect(fitter.airspeed, isNotNull);
      fitter.clear();
      expect(fitter.airspeed, isNull);
    });

    test("a short noisy arc finds the wind better with the airspeed held", () {
      // 70° of a turn, wind 4 m/s east, airspeed 12, ground speed off by up to 0.6 m/s
      final xs = <double>[], ys = <double>[];
      for (int i = 0; i <= 7; i++) {
        final a = i * 10 * pi / 180;
        final noise = (i % 3 - 1) * 0.6;
        xs.add(4 + (12 + noise) * sin(a));
        ys.add((12 + noise) * cos(a));
      }
      final free = fitCircleTaubin(xs, ys)!;
      final held = fitCircleFixedRadius(xs, ys, 12, [(free.cx, free.cy)])!;
      final freeErr = sqrt(pow(free.cx - 4, 2) + pow(free.cy, 2));
      final heldErr = sqrt(pow(held.cx - 4, 2) + pow(held.cy, 2));
      expect(heldErr, lessThan(0.5));
      expect(heldErr, lessThan(freeErr));
    });

    test("moves to a new airspeed when several fits agree on it", () {
      final fitter = QuarterTurnWindFitter();
      for (final f in climbingTurn(climb: 0)) {
        fitter.add(time: f.time, alt: f.alt, hdg: f.hdg, spd: f.spd);
      }
      // Other wing: 16 m/s
      for (final f in climbingTurn(climb: 0, airspeed: 16, start: 100000)) {
        fitter.add(time: f.time, alt: f.alt, hdg: f.hdg, spd: f.spd);
      }
      expect(fitter.airspeed, closeTo(16 * sqrt(densityRatio(1600)), 0.05));
    });

    test("snap turns don't count", () {
      final fitter = QuarterTurnWindFitter();
      // 90° in 3 s
      for (final f in climbingTurn(degPerSec: 30, seconds: 4)) {
        expect(fitter.add(time: f.time, alt: f.alt, hdg: f.hdg, spd: f.spd), isNull);
      }
    });

    test("straight flight never fits", () {
      final fitter = QuarterTurnWindFitter();
      for (final f in climbingTurn(degPerSec: 0)) {
        expect(fitter.add(time: f.time, alt: f.alt, hdg: f.hdg, spd: f.spd), isNull);
      }
    });

    test("records in any normal flight, never in acro", () {
      // Climbing, level or gliding: all fine
      expect(windTableGate(height: 200, acroRun: false, minG: 0.9, maxG: 1.2, maxRotation: 25), isNull);
      expect(windTableGate(height: 200, acroRun: false), isNull);
      expect(windTableGate(height: null, acroRun: false), isNotNull);
      expect(windTableGate(height: 20, acroRun: false), isNotNull);
      expect(windTableGate(height: 200, acroRun: true), isNotNull);
      expect(windTableGate(height: 200, acroRun: false, maxG: 1.4), isNotNull);
      expect(windTableGate(height: 200, acroRun: false, minG: 0.5), isNotNull);
      expect(windTableGate(height: 200, acroRun: false, maxRotation: 70), isNotNull);
    });
  });

  group("wind table", () {
    WindEstimate est(double alt, double east, {int time = 0}) =>
        WindEstimate(east: east, north: 0, airspeed: 12, alt: alt, time: time);

    test("interpolates between bands and holds past the ends", () {
      final table = WindTable()
        ..add(est(WindTable.bandCenter(10), 2))
        ..add(est(WindTable.bandCenter(20), 12));
      expect(table.windAt(WindTable.bandCenter(15))!.east, closeTo(7, 1e-9));
      expect(table.windAt(0)!.east, 2);
      expect(table.windAt(10000)!.east, 12);
      expect(WindTable().windAt(100), isNull);
    });

    test("a turn fills every band it passed through", () {
      final table = WindTable()
        ..add(const WindEstimate(east: 3, north: 0, airspeed: 12, alt: 280, minAlt: 100, maxAlt: 470, time: 0));
      expect(table.bands.keys.toList()..sort(), [0, 1, 2, 3]);
    });

    test("estimates count half as much every 10 minutes", () {
      const halfLife = 10 * 60000;
      // Same time: an even average
      final even = WindBand(east: 0, north: 0, airspeed: 12, updated: 0)..add(est(0, 10, time: 0));
      expect(even.east, closeTo(5, 1e-9));
      // 10 minutes newer: the old one counts half, so 2/3 of the way
      final newer = WindBand(east: 0, north: 0, airspeed: 12, updated: 0)..add(est(0, 9, time: halfLife));
      expect(newer.east, closeTo(6, 1e-9));
      expect(newer.weight, closeTo(1.5, 1e-9));
      // Arriving 10 minutes late (older than the band): it counts half
      final late = WindBand(east: 0, north: 0, airspeed: 12, updated: halfLife)..add(est(0, 9, time: 0));
      expect(late.east, closeTo(3, 1e-9));
      expect(late.updated, halfLife);
      // Two hours old with lots of turns behind it: a fresh turn still all but replaces it
      final stale = WindBand(east: 0, north: 0, airspeed: 12, count: 50, weight: 20, updated: 0)
        ..add(est(0, 10, time: 12 * halfLife));
      expect(stale.east, greaterThan(9.9));
      expect(stale.count, 51);
      // Several fresh turns agreeing count more than one
      final agreed = WindBand(east: 10, north: 0, airspeed: 12, updated: 0);
      for (int i = 1; i <= 4; i++) {
        agreed.add(est(0, 10, time: i * 1000));
      }
      agreed.add(est(0, 0, time: 5000));
      expect(agreed.east, closeTo(10 * 5 / 6, 0.01));
    });

    test("old bands expire", () {
      final table = WindTable()
        ..add(est(100, 2, time: 0))
        ..add(est(500, 2, time: windTableMaxAge.inMilliseconds));
      expect(table.expire(windTableMaxAge.inMilliseconds + 1), isTrue);
      expect(table.bands.length, 1);
    });

    test("saves and loads", () {
      final table = WindTable()..add(est(300, 3, time: 1234));
      final loaded = WindTable.fromJson(table.toJson());
      expect(loaded.bands.keys, table.bands.keys);
      expect(loaded.windAt(300)!.east, 3);
      expect(loaded.bands.values.first.updated, 1234);
      expect(loaded.bands.values.first.weight, table.bands.values.first.weight);
    });

    test("wind direction is where it blows from", () {
      // Blowing toward the east is a west wind
      expect(WindBand(east: 5, north: 0, airspeed: 12, updated: 0).fromHdg, closeTo(3 * pi / 2, 1e-9));
    });
  });
}
