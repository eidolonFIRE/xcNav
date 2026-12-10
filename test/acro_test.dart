import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:xcnav/fake_path.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/models/acro.dart';
import 'package:xcnav/models/geo.dart';
import 'package:xcnav/models/glide_range.dart';
import 'package:xcnav/models/waypoint.dart';
import 'package:xcnav/models/wind_table.dart';
import 'package:xcnav/providers/active_plan.dart';
import 'package:xcnav/services/acro_service.dart';
import 'package:xcnav/services/reserve_reach_service.dart';
import 'package:xcnav/settings_service.dart';
import 'package:xcnav/util.dart';
import 'package:xcnav/widgets/waypoint_marker.dart' show colorOptions;

const origin = LatLng(40, -105);

/// Wind toward the east at [speed] m/s, at every altitude
WindAt eastWind(double speed) => (alt) => (east: speed, north: 0.0);

double meters(LatLng a, LatLng b) {
  final m = metersBetween(a, b);
  return sqrt(m.east * m.east + m.north * m.north);
}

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

  group("drift", () {
    test("uniform wind", () {
      final d = drift(eastWind(5), from: 300, to: 0, rate: 3)!;
      expect(d.east, closeTo(500, 1e-6));
      expect(d.north, closeTo(0, 1e-9));
    });

    test("unknown wind", () {
      expect(drift((alt) => null, from: 300, to: 0, rate: 3), isNull);
    });
  });

  group("acro runs", () {
    /// Acro from 1000 m down at 5 m/s, pulling 2.5 g, with g samples at 10 Hz.
    AcroRun? fly(AcroRunDetector detector, {required double hardDeck, int seconds = 200, double ground = 0}) {
      for (int t = 0; t <= seconds * 10; t++) {
        final time = 10000 + t * 100;
        detector.addG(time, t < 5 ? 1.0 : 2.5);
        if (t % 10 == 0) {
          final alt = 1000 - max(0, t - 5) * 0.5;
          detector.addAlt(time, alt);
          final run = detector.update(time, height: alt - ground, hardDeck: hardDeck);
          if (run != null) return run;
        }
      }
      return null;
    }

    test("ends at the hard deck and measures the descent rate", () {
      final detector = AcroRunDetector();
      final run = fly(detector, hardDeck: 300)!;
      expect(run.endedAtHardDeck, isTrue);
      expect(run.accepted, isTrue);
      expect(run.descentRate, closeTo(5, 0.1));
      // Backdated to the first sample over 2 g
      expect(run.start, 10500);
      expect(run.entry, AcroEntry.gLoad);
    });

    test("ends once the pilot stops maneuvering", () {
      final detector = AcroRunDetector();
      // Down at 5 m/s while maneuvering, then level
      for (int t = 0; t <= 600; t++) {
        final time = t * 100;
        detector.addG(time, t < 300 ? 2.5 : 1.0);
        if (t % 10 == 0) detector.addAlt(time, 1000 - min(t, 300) * 0.5);
      }
      expect(detector.running, isTrue);
      final run = detector.update(300 * 100 + AcroRunDetector.quietMs, height: 500, hardDeck: 300)!;
      expect(run.endedAtHardDeck, isFalse);
      expect(run.duration.inMilliseconds, 29900);
      expect(run.descentRate, closeTo(5, 0.1));
    });

    test("a bump over 2 g isn't a run", () {
      final detector = AcroRunDetector();
      for (int t = 0; t < 3; t++) {
        detector.addG(t * 100, 3.0);
      }
      detector.addG(300, 1.0);
      expect(detector.running, isFalse);
    });

    test("exactly 2 g isn't over 2 g", () {
      final detector = AcroRunDetector();
      for (int t = 0; t < 20; t++) {
        detector.addG(t * 100, 2.0);
      }
      expect(detector.running, isFalse);
    });

    /// 2 s level, 0.6 s under [stallG] from 2000 ms, then 1 g, sinking [sink] m/s from the stall on. Altitude every 1 s.
    AcroRunDetector stall({required double sink, double stallG = 0.4, int seconds = 30}) {
      final detector = AcroRunDetector();
      for (int t = 0; t <= seconds * 10; t++) {
        final time = t * 100;
        detector.addG(time, t >= 20 && t < 26 ? stallG : 1.0);
        if (t % 10 == 0) {
          detector.addAlt(time, 1000 - max(0, t - 20) / 10 * sink);
          detector.update(time, height: 1000, hardDeck: 300);
        }
      }
      return detector;
    }

    test("stall entry starts a run where the drop began, once the sink confirms it", () {
      // 1000 ft/min down after a stall into a heli
      final detector = stall(sink: 5);
      expect(detector.running, isTrue);
      expect(detector.runEntry, AcroEntry.stall);
      expect(detector.runStart, 2000);
    });

    test("a stall waits for the sink before starting a run", () {
      final detector = stall(sink: 5, seconds: 10);
      expect(detector.running, isFalse);
    });

    test("a throttle chop or thermal sag without sink isn't a run", () {
      // 0.65 g sag, then 300 ft/min down
      final detector = stall(sink: 1.5, stallG: 0.65);
      expect(detector.running, isFalse);
    });

    test("a brief low-g bump isn't a stall", () {
      final detector = AcroRunDetector();
      detector.addG(0, 0.3);
      detector.addG(100, 0.3);
      detector.addG(200, 1.0);
      detector.addAlt(0, 1000);
      detector.addAlt(20000, 900);
      detector.update(20000, height: 900, hardDeck: 300);
      expect(detector.running, isFalse);
    });

    test("over 2 g right after a stall starts at the stall", () {
      final detector = AcroRunDetector();
      for (int t = 0; t < 26; t++) {
        detector.addG(t * 100, t >= 20 ? 0.4 : 1.0);
      }
      for (int t = 26; t < 40; t++) {
        detector.addG(t * 100, 2.5);
      }
      expect(detector.running, isTrue);
      expect(detector.runEntry, AcroEntry.stall);
      expect(detector.runStart, 2000);
    });

    test("a steady fast descent keeps the run going", () {
      final detector = AcroRunDetector();
      // 3 s over 2 g, then 1 g while still coming down at 800 ft/min for a minute
      for (int t = 0; t <= 600; t++) {
        final time = t * 100;
        detector.addG(time, t < 30 ? 2.5 : 1.0);
        if (t % 10 == 0) {
          detector.addAlt(time, 1000 - t / 10 * 4);
          expect(detector.update(time, height: 1000 - t / 10 * 4, hardDeck: 300), isNull);
        }
      }
      expect(detector.running, isTrue);
    });

    test("sharp turn starts a run where the rotation began", () {
      final detector = AcroRunDetector();
      for (int t = 0; t <= 12; t++) {
        detector.addRotation(5000 + t * 100, 90);
      }
      expect(detector.running, isTrue);
      expect(detector.runEntry, AcroEntry.sharpTurn);
      expect(detector.runStart, 5000);
    });

    test("normal turns don't start a run", () {
      final detector = AcroRunDetector();
      for (int t = 0; t <= 300; t++) {
        detector.addRotation(t * 100, 25);
        detector.addG(t * 100, 1.2);
      }
      expect(detector.running, isFalse);
    });

    test("nothing starts below the hard deck", () {
      final detector = AcroRunDetector()..armed = false;
      for (int t = 0; t <= 20; t++) {
        detector.addRotation(t * 100, 90);
        detector.addG(t * 100, 0.2);
      }
      expect(detector.running, isFalse);
    });

    test("rotating keeps the run going without g", () {
      final detector = AcroRunDetector();
      detector.addAlt(0, 1000);
      for (int t = 0; t <= 300; t++) {
        detector.addRotation(t * 100, t < 20 ? 90 : 40);
        detector.addG(t * 100, 1.0);
      }
      detector.addAlt(30000, 850);
      expect(detector.update(30000, height: 550, hardDeck: 300), isNull);
      expect(detector.running, isTrue);
    });

    test("short runs aren't learned from", () {
      final detector = AcroRunDetector();
      final run = fly(detector, hardDeck: 960)!;
      expect(run.endedAtHardDeck, isTrue);
      expect(run.accepted, isFalse);
    });

    /// Clips of the owner's logged flights: g (as logged) and height above the ground, no positions.
    group("logged flights", () {
      final clips = jsonDecode(File("test/fixtures/acro_entries.json").readAsStringSync()) as List;

      /// Replays a clip with g on a 100 ms grid, like the live record. Returns the detector.
      AcroRunDetector replay(Map clip) {
        final g = (clip["g"] as List).map((p) => (p[0] as int, (p[1] as num).toDouble())).toList();
        final alt = (clip["alt"] as List).map((p) => (p[0] as int, (p[1] as num).toDouble())).toList();
        final detector = AcroRunDetector();
        int gi = 0, ai = 0;
        for (int time = g.first.$1; time <= g.last.$1; time += 100) {
          while (gi + 1 < g.length && g[gi + 1].$1 <= time) {
            gi++;
          }
          final (t0, v0) = g[gi];
          final (t1, v1) = g[min(gi + 1, g.length - 1)];
          detector.addG(time, t1 > t0 ? v0 + (v1 - v0) * (time - t0) / (t1 - t0) : v0);
          while (ai < alt.length && alt[ai].$1 <= time) {
            detector.addAlt(alt[ai].$1, alt[ai].$2);
            detector.update(alt[ai].$1, height: alt[ai].$2, hardDeck: 304.8);
            ai++;
          }
        }
        return detector;
      }

      test("a stall into a heli starts a run, the throttle chop at the climb top doesn't", () {
        final detector = replay(clips.firstWhere((c) => c["expect"] == "stall"));
        expect(detector.running, isTrue);
        expect(detector.runEntry, AcroEntry.stall);
        // The heli entry was 46 s into the clip; the climb top 18 s in
        expect(detector.runStart, inInclusiveRange(44000, 48000));
      });

      test("a thermal sag and a single bump don't start runs", () {
        for (final clip in clips.where((c) => c["expect"] == null)) {
          expect(replay(clip).running, isFalse, reason: clip["name"]);
        }
      });
    });

    test("learned rate follows recent runs", () {
      var (rate, runs) = learnDescentRate(5, 0, 6);
      expect((rate, runs), (6, 1));
      (rate, runs) = learnDescentRate(rate, runs, 8);
      expect(rate, closeTo(7, 1e-9));
      for (int i = 0; i < 50; i++) {
        (rate, runs) = learnDescentRate(rate, runs, 4);
      }
      expect(rate, closeTo(4, 0.01));
    });
  });

  group("reserve landings", () {
    test("throw now vs. at the hard deck", () {
      final p = predictReserveLandings(
          from: origin, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [3], windAt: eastWind(5))!;
      // Now: 300 s under reserve at 5 m/s
      final now = metersBetween(origin, p.throwNow.single.landAt);
      expect(now.east, closeTo(1500, 1));
      expect(now.north, closeTo(0, 1));
      // Hard deck: 120 s of acro then 100 s under reserve
      final hd = p.throwAtHardDeck.single;
      expect(metersBetween(origin, hd.throwAt).east, closeTo(600, 1));
      expect(metersBetween(origin, hd.landAt).east, closeTo(1100, 1));
      expect(hd.radius, greaterThan(reserveSpotBase));
      expect(p.landings.length, reserveThrowSteps + 1);
    });

    test("every enabled reserve", () {
      final p = predictReserveLandings(
          from: origin, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [3, 4.5, 0], windAt: eastWind(5))!;
      expect(p.throwNow.length, 2);
      expect(p.landings.length, 2 * (reserveThrowSteps + 1));
      expect(p.landings.map((l) => l.reserve).toSet(), {0, 1});
      // Only reserve 2 set: still tagged as reserve 2
      final second = predictReserveLandings(
          from: origin, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [0, 4.5], windAt: eastWind(5))!;
      expect(second.landings.map((l) => l.reserve).toSet(), {1});
    });

    test("below the hard deck it's just throw now", () {
      final p = predictReserveLandings(
          from: origin, height: 200, hardDeck: 300, acroRate: 5, reserveRates: [3], windAt: eastWind(5))!;
      expect(p.landings.length, 1);
      expect(p.landings.single.lowerThird, isTrue);
    });

    test("start point puts the lower third on the waypoint", () {
      const target = LatLng(40.01, -105);
      final p = predictReserveLandings(
          from: origin,
          height: 900,
          hardDeck: 300,
          acroRate: 5,
          reserveRates: [3],
          windAt: eastWind(5),
          target: target)!;
      // Flying the same run from the start point
      final fromStart = predictReserveLandings(
          from: p.startAt!, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [3], windAt: eastWind(5))!;
      expect(meters(fromStart.lowerThirdCenter, target), lessThan(1));
      // Upwind of the target
      expect(metersBetween(target, p.startAt!).east, lessThan(-1000));
      // The low throws land closer to the target than the high ones
      final lowest = meters(fromStart.throwAtHardDeck.single.landAt, target);
      final highest = meters(fromStart.throwNow.single.landAt, target);
      expect(lowest, lessThan(highest));
    });

    test("needs wind", () {
      expect(
          predictReserveLandings(
              from: origin, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [3], windAt: (alt) => null),
          isNull);
      expect(
          predictReserveLandings(
              from: origin, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [0], windAt: eastWind(5)),
          isNull);
    });

    test("zone covers the landing spots and nothing far off", () {
      final p = predictReserveLandings(
          from: origin, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [3], windAt: eastWind(5))!;
      final zone = reserveZoneRange(p.landings);
      final grid = zone.grid;
      bool insideAt(LatLng latlng) {
        final m = metersBetween(grid.origin, latlng);
        final row = grid.halfSize - (m.north / grid.cellSize).round();
        final col = grid.halfSize + (m.east / grid.cellSize).round();
        if (row < 0 || col < 0 || row >= grid.size || col >= grid.size) return false;
        return zone.isReachable(row, col);
      }

      for (final l in p.landings) {
        expect(insideAt(l.landAt), isTrue);
      }
      // Between two spots
      expect(insideAt(offsetMeters(origin, 1300, 0)), isTrue);
      // Well north of the band
      expect(insideAt(offsetMeters(origin, 1300, 400)), isFalse);
    });

    test("steerable reach: forward speed times time under the reserve", () {
      final p = predictReserveLandings(
          from: origin,
          height: 900,
          hardDeck: 300,
          acroRate: 5,
          reserveRates: [3, 4],
          reserveSpeeds: [4],
          windAt: eastWind(5))!;
      // Reserve 1: 300 s under it from 900 m, 100 s from the hard deck. Reserve 2 has no speed: drift only.
      expect(p.throwNow.firstWhere((l) => l.reserve == 0).reach, closeTo(1200, 1e-6));
      expect(p.throwAtHardDeck.firstWhere((l) => l.reserve == 0).reach, closeTo(400, 1e-6));
      expect(p.landings.where((l) => l.reserve == 1).every((l) => l.reach == 0), isTrue);
      expect(reserveReachOutline(p.landings.where((l) => l.reserve == 1).toList()), isNull);
      // Same hands-off spots with or without speed
      final drift = predictReserveLandings(
          from: origin, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [3, 4], windAt: eastWind(5))!;
      expect(meters(drift.throwNow.first.landAt, p.throwNow.first.landAt), lessThan(1e-6));
    });

    test("reach ring wraps every spot's reach", () {
      final p = predictReserveLandings(
          from: origin,
          height: 900,
          hardDeck: 300,
          acroRate: 5,
          reserveRates: [3],
          reserveSpeeds: [4],
          windAt: eastWind(5))!;
      final ring = reserveReachOutline(p.landings)!;
      expect(ring.first, ring.last);
      // Ray casting, in local meters
      bool insideRing(LatLng latlng) {
        final pt = metersBetween(origin, latlng);
        final pts = ring.map((r) => metersBetween(origin, r)).toList();
        bool inside = false;
        for (int i = 0, j = pts.length - 1; i < pts.length; j = i++) {
          final a = pts[i], b = pts[j];
          if ((a.north > pt.north) != (b.north > pt.north) &&
              pt.east < (b.east - a.east) * (pt.north - a.north) / (b.north - a.north) + a.east) {
            inside = !inside;
          }
        }
        return inside;
      }

      for (final l in p.landings) {
        // Just inside the edge of its reach, on all sides
        for (final (e, n) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)]) {
          final d = (l.radius + l.reach) * 0.97;
          expect(insideRing(offsetMeters(l.landAt, e * d, n * d)), isTrue);
        }
      }
      // Throw now: 1500 m east, reach 1200 m + spot. Well past that is out.
      expect(insideRing(offsetMeters(origin, 1500, 1800)), isFalse);
      expect(insideRing(offsetMeters(origin, 4000, 0)), isFalse);
    });

    test("steerable reserve throw from the Sep 8 2026 log", () {
      // Steady under the reserve from 3,083 ft to 162 ft in 297 s: 596 ft/min, 8.8 mph through the air.
      // Wind 4-5 mph moved it 428 m; the pilot steered it another 493 m and landed 700 m from the throw.
      const rate = 596 / 196.85, speed = 8.8 * 0.44704;
      const throwHeight = (3083 - 162) / 3.281;
      final p = predictReserveLandings(
          from: origin,
          height: throwHeight,
          hardDeck: throwHeight,
          acroRate: 5,
          reserveRates: [rate],
          reserveSpeeds: [speed],
          windAt: (h) => (east: 428 / 297, north: 0.0))!;
      final l = p.throwNow.single;
      expect(metersBetween(origin, l.landAt).east, closeTo(428, 5));
      // The hands-off spot misses where the pilot landed; the steerable reach covers it
      final landed = offsetMeters(origin, 428 + 493 * sin(266 * pi / 180), 493 * cos(266 * pi / 180));
      expect(meters(l.landAt, landed), greaterThan(l.radius));
      expect(meters(l.landAt, landed), lessThan(l.radius + l.reach));
    });
  });

  group("steerable reach over terrain", () {
    // 4 m/s forward, 3 m/s down, 2 m/s east wind, thrown 900 m above ground at 1000 m MSL
    const groundRef = 1000.0;
    ReservePrediction predict({List<double> speeds = const [4]}) => predictReserveLandings(
        from: origin,
        height: 900,
        hardDeck: 300,
        acroRate: 5,
        reserveRates: [3],
        reserveSpeeds: speeds,
        windAt: eastWind(2))!;

    ReserveReachJob job(ReserveLanding l, GroundSampler sampler) {
      final params = reserveGlideParams(l, groundRef: groundRef, windAt: eastWind(2));
      return (GlideGrid.sample(l.throwAt, reserveGridRadius(l, params), sampler), params);
    }

    bool inRings(List<List<LatLng>> rings, LatLng latlng) {
      bool inside = false;
      for (final ring in rings) {
        final pt = metersBetween(origin, latlng);
        final pts = ring.map((r) => metersBetween(origin, r)).toList();
        for (int i = 0, j = pts.length - 1; i < pts.length; j = i++) {
          final a = pts[i], b = pts[j];
          if ((a.north > pt.north) != (b.north > pt.north) &&
              pt.east < (b.east - a.east) * (pt.north - a.north) / (b.north - a.north) + a.east) {
            inside = !inside;
          }
        }
      }
      return inside;
    }

    test("flat ground: drift plus forward speed times time under it, all around", () {
      final l = predict().throwNow.single;
      final reach = solveReserveReach([job(l, (latlng, zoom) => groundRef)]);
      expect(reach.hasUnknown, isFalse);
      // 300 s under it: drifts 600 m east, can fly 1200 m any way from there
      expect(metersBetween(origin, l.landAt).east, closeTo(600, 1));
      for (final (e, n) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)]) {
        expect(inRings(reach.rings, offsetMeters(l.landAt, e * 1100, n * 1100)), isTrue, reason: "inside ($e, $n)");
        expect(inRings(reach.rings, offsetMeters(l.landAt, e * 1350, n * 1350)), isFalse, reason: "outside ($e, $n)");
      }
    });

    test("higher ground ends the glide sooner", () {
      final l = predict().throwNow.single;
      // Ground 300 m higher everywhere: 200 s under it, drifts 400 m, flies 800 m
      final reach = solveReserveReach([job(l, (latlng, zoom) => groundRef + 300)]);
      final center = offsetMeters(origin, 400, 0);
      expect(inRings(reach.rings, offsetMeters(center, 0, 700)), isTrue);
      expect(inRings(reach.rings, offsetMeters(center, 0, 950)), isFalse);
      expect(inRings(reach.rings, offsetMeters(center, -950, 0)), isFalse);
    });

    test("a ridge blocks the way past it", () {
      final l = predict().throwNow.single;
      // A wall 1,000 m high, 300 m north of the throw
      double? ridge(LatLng latlng, int zoom) {
        final north = metersBetween(origin, latlng).north;
        return north > 300 && north < 500 ? groundRef + 1000 : groundRef;
      }

      final reach = solveReserveReach([job(l, ridge)]);
      expect(inRings(reach.rings, offsetMeters(l.landAt, 0, -1000)), isTrue);
      expect(inRings(reach.rings, offsetMeters(l.landAt, 0, 800)), isFalse);
    });

    test("unloaded ground is reported", () {
      final l = predict().throwNow.single;
      expect(solveReserveReach([job(l, (latlng, zoom) => null)]).hasUnknown, isTrue);
    });

    test("throws spread from now to the hard deck", () {
      final throws = reserveTerrainThrowsOf(predict().landings);
      expect(throws.length, reserveTerrainThrows);
      expect(throws.first.throwHeight, 900);
      expect(throws.last.throwHeight, closeTo(300, 1e-6));
      expect(reserveTerrainThrowsOf(predict(speeds: [0]).landings), isEmpty);
    });

    test("service: terrain outline per steerable reserve", () async {
      final service = ReserveReachService(
          sampler: (latlng, zoom) => groundRef, solver: (jobs) async => solveReserveReach(jobs));
      service.update(predict(), groundRef: groundRef, windAt: eastWind(2));
      await Future.delayed(Duration.zero);
      await Future.delayed(Duration.zero);
      expect(service.rings.value.keys, [0]);
      // Hard deck throw: 120 s of acro (600 m), 100 s under it (200 m drift, 400 m reach)
      expect(inRings(service.rings.value[0]!, offsetMeters(origin, 800, 350)), isTrue);
      service.update(null);
      expect(service.rings.value, isEmpty);
    });
  });

  group("zone cutout", () {
    test("reserve 1 is cut where it overlaps reserve 2", () {
      final p = predictReserveLandings(
          from: origin, height: 900, hardDeck: 300, acroRate: 5, reserveRates: [3, 3.6], windAt: eastWind(5))!;
      final first = reserveZoneRange(p.landings.where((l) => l.reserve == 0).toList());
      final second = reserveZoneRange(p.landings.where((l) => l.reserve == 1).toList());
      final cut = subtractZone(first, second);

      bool inside(GlideRange zone, LatLng latlng) {
        final g = zone.grid;
        final m = metersBetween(g.origin, latlng);
        final row = g.halfSize - (m.north / g.cellSize).round();
        final col = g.halfSize + (m.east / g.cellSize).round();
        return row >= 0 && col >= 0 && row < g.size && col < g.size && zone.isReachable(row, col);
      }

      int kept = 0, removed = 0;
      final n = first.grid.size;
      for (int row = 0; row < n; row++) {
        for (int col = 0; col < n; col++) {
          if (!first.isReachable(row, col)) continue;
          final center = first.grid.cellCenter(row, col);
          if (cut.isReachable(row, col)) {
            kept++;
            expect(inside(second, center), isFalse);
          } else {
            removed++;
          }
        }
      }
      expect(kept, greaterThan(0));
      expect(removed, greaterThan(0));
    });
  });

  group("acro waypoint", () {
    test("found by name, any case", () {
      final wps = [
        Waypoint(name: "LZ", latlngs: [origin]),
        Waypoint(name: " acro ", latlngs: [origin]),
      ];
      expect(findAcroWaypoint(wps)?.name, " acro ");
    });

    test("paths and other names aren't used", () {
      final wps = [
        Waypoint(name: "Acro", latlngs: [origin, const LatLng(40.1, -105)]),
        Waypoint(name: "Acro box", latlngs: [origin]),
      ];
      expect(findAcroWaypoint(wps), isNull);
    });
  });

  group("acro service", () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test("an Acro waypoint turns purple and turns acro mode on", () async {
      settingsMgr = SettingsMgr(await SharedPreferences.getInstance());
      final plan = ActivePlan();
      final service = AcroService(groundAt: (latlng) => null);
      final other = Waypoint(name: "LZ", latlngs: [origin]);
      plan.waypoints[other.id] = other;
      service.onPlanChanged(plan);
      await Future.delayed(Duration.zero);
      expect(settingsMgr.acroMode.value, isFalse);

      final acro = Waypoint(name: "acro", latlngs: [origin]);
      plan.waypoints[acro.id] = acro;
      service.onPlanChanged(plan);
      await Future.delayed(Duration.zero);
      expect(settingsMgr.acroMode.value, isTrue);
      expect(acro.color, colorOptions["purple"]!.toARGB32());
      expect(other.color, isNull);

      // Turning it off sticks until another Acro waypoint shows up
      settingsMgr.acroMode.value = false;
      service.onPlanChanged(plan);
      expect(settingsMgr.acroMode.value, isFalse);
    });

    test("a new Acro waypoint deletes the old ones", () async {
      // settingsMgr was set up by the test above
      final plan = ActivePlan();
      final service = AcroService(groundAt: (latlng) => null);
      final lz = Waypoint(name: "LZ", latlngs: [origin]);
      final first = Waypoint(name: "Acro", latlngs: [origin]);
      plan.waypoints[lz.id] = lz;
      plan.waypoints[first.id] = first;
      service.onPlanChanged(plan);
      await Future.delayed(Duration.zero);
      expect(plan.waypoints.keys.toSet(), {lz.id, first.id});

      // Added
      final second = Waypoint(name: "ACRO ", latlngs: [offsetMeters(origin, 500, 0)], newId: "second");
      plan.waypoints[second.id] = second;
      service.onPlanChanged(plan);
      await Future.delayed(Duration.zero);
      expect(plan.waypoints.keys.toSet(), {lz.id, second.id});
      expect(second.color, colorOptions["purple"]!.toARGB32());

      // Renamed
      lz.name = "acro";
      service.onPlanChanged(plan);
      await Future.delayed(Duration.zero);
      expect(plan.waypoints.keys.toSet(), {lz.id});

      // Several at once (a plan loaded with duplicates): only the last stays
      final a = Waypoint(name: "Acro", latlngs: [origin], newId: "a");
      final b = Waypoint(name: "Acro", latlngs: [origin], newId: "b");
      plan.waypoints[a.id] = a;
      plan.waypoints[b.id] = b;
      service.onPlanChanged(plan);
      await Future.delayed(Duration.zero);
      expect(plan.waypoints.keys.toSet(), {b.id});
      expect(findAcroWaypoint(plan.waypoints.values), b);
    });

    test("climbing turns fill the wind table, then predict landings", () {
      final service = AcroService(groundAt: (latlng) => 1000);
      final acroWp = Waypoint(name: "Acro", latlngs: [origin]);
      for (final f in climbingTurn(seconds: 120, startAlt: 1100)) {
        final geo =
            Geo(lat: origin.latitude, lng: origin.longitude, alt: f.alt, timestamp: f.time, hdg: f.hdg, spd: f.spd);
        service.update(geo,
            gForce: <TimestampValue<double>>[], waypoints: [acroWp], hardDeck: 300, acroRate: 5, reserveRates: [3]);
      }
      expect(service.groundRefSource, AcroGroundRef.waypoint);
      expect(service.height, closeTo(280, 1));
      expect(service.table.bands.length, greaterThanOrEqualTo(2));
      for (final band in service.table.bands.values) {
        expect(band.east, closeTo(4, 0.2));
      }
      // Below the hard deck: throw now only, drifting east
      final p = service.prediction!;
      expect(p.landings.length, 1);
      expect(metersBetween(origin, p.landings.single.landAt).east, greaterThan(300));
    });

    test("the spoofed test flight circling a selected waypoint fills the wind table", () {
      final service = AcroService(groundAt: (latlng) => null);
      final fake = FakeFlight()..initFakeFlight(Geo(lat: origin.latitude, lng: origin.longitude, alt: 300));
      // Waypoint just ahead; climbing toward a high target altitude the whole time
      final target = offsetMeters(origin, 0, 300);
      // Fixes 3 s apart, like the app's spoofing timer
      Geo prev = Geo(lat: origin.latitude, lng: origin.longitude, alt: 300, timestamp: 0);
      for (int step = 1; step <= 200; step++) {
        final pos = fake.genFakeLocationFlight(target, prev, targetAlt: 5000);
        final here = LatLng(pos.latitude, pos.longitude);
        final geo = Geo(
            lat: pos.latitude,
            lng: pos.longitude,
            alt: pos.altitude,
            timestamp: step * 3000,
            hdg: latlngCalc.bearing(prev.latlng, here) * pi / 180,
            spd: latlngCalc.distance(prev.latlng, here) / 3)
          ..ground = 0;
        service.update(geo,
            gForce: <TimestampValue<double>>[], waypoints: const [], hardDeck: 300, acroRate: 5, reserveRates: [3]);
        prev = geo;
      }
      expect(service.table.bands.length, greaterThanOrEqualTo(3));
    });

    test("level circles count too", () {
      final service = AcroService(groundAt: (latlng) => null);
      for (final f in climbingTurn(climb: 0)) {
        final geo =
            Geo(lat: origin.latitude, lng: origin.longitude, alt: f.alt, timestamp: f.time, hdg: f.hdg, spd: f.spd)
              ..ground = 1000;
        service.update(geo,
            gForce: <TimestampValue<double>>[], waypoints: const [], hardDeck: 300, acroRate: 5, reserveRates: [3]);
      }
      expect(service.groundRefSource, AcroGroundRef.here);
      expect(service.tableGate, isNull);
      expect(service.table.bands.length, 1);
      expect(service.table.bands.values.single.east, closeTo(4, 0.2));
      expect(service.prediction, isNotNull);
    });

    test("heights come from the ground below before launch", () {
      final service = AcroService(groundAt: (latlng) => null);
      // App restarted mid-flight: "launch" is 400 m up
      final geo = Geo(lat: origin.latitude, lng: origin.longitude, alt: 900, timestamp: 1000)..ground = 100;
      service.update(geo,
          gForce: <TimestampValue<double>>[],
          launchAlt: 500,
          waypoints: const [],
          hardDeck: 300,
          acroRate: 5,
          reserveRates: [3]);
      expect(service.groundRefSource, AcroGroundRef.here);
      expect(service.height, 800);

      // No ground data: launch is all there is
      service.update(Geo(lat: origin.latitude, lng: origin.longitude, alt: 900, timestamp: 2000),
          gForce: <TimestampValue<double>>[],
          launchAlt: 500,
          waypoints: const [],
          hardDeck: 300,
          acroRate: 5,
          reserveRates: [3]);
      expect(service.groundRefSource, AcroGroundRef.launch);
      expect(service.height, 400);
    });

    test("acro is left out of the wind table", () {
      final service = AcroService(groundAt: (latlng) => null);
      final gForce = <TimestampValue<double>>[];
      for (final f in climbingTurn(climb: -3)) {
        // Pulling 2.5 g the whole time
        for (int ms = 0; ms < 1000; ms += 100) {
          gForce.add(TimestampValue(f.time - 1000 + ms, 2.5));
        }
        final geo =
            Geo(lat: origin.latitude, lng: origin.longitude, alt: f.alt, timestamp: f.time, hdg: f.hdg, spd: f.spd)
              ..ground = 1000;
        service.update(geo, gForce: gForce, waypoints: const [], hardDeck: 300, acroRate: 5, reserveRates: [3]);
      }
      expect(service.runDetector.running, isTrue);
      expect(service.tableGate, isNotNull);
      expect(service.table.isEmpty, isTrue);
    });
  });
}
