import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/models/geo.dart';
import 'package:xcnav/models/glide_range.dart';
import 'package:xcnav/models/wind_table.dart';
import 'package:xcnav/providers/wind.dart';
import 'package:xcnav/services/glide_range_service.dart';
import 'package:xcnav/services/wind_table_service.dart';

const origin = LatLng(40, -105);
const metersPerDegLat = pi * 6371009 / 180;

/// Wind toward the east at [east] m/s, measured at [alt] meters MSL
WindEstimate est(double alt, double east, {int time = 0, double north = 0}) =>
    WindEstimate(east: east, north: north, airspeed: 12, alt: alt, time: time);

/// Live wind result: [spd] m/s toward [hdg] radians
WindSolveResult live(double spd, double hdg, {double airspeed = 10}) =>
    WindSolveResult(airspeed, spd, hdg, Offset.zero, 0, [], [], DateTime(2026));

double? excessAt(GlideRange range, double east, double north) {
  final grid = range.grid;
  final row = grid.halfSize - (north / grid.cellSize).round();
  final col = grid.halfSize + (east / grid.cellSize).round();
  final e = range.excess[row * grid.size + col];
  return e.isNaN ? null : e;
}

double? flat(LatLng latlng, int zoom) => 0;

void main() {
  group("wind table freshness", () {
    test("fresh keeps only recent bands", () {
      final table = WindTable()
        ..add(est(WindTable.bandCenter(2), 3, time: 0))
        ..add(est(WindTable.bandCenter(5), 6, time: windTableUseAge.inMilliseconds));
      final fresh = table.fresh(windTableUseAge.inMilliseconds + 1000);
      expect(fresh.bands.keys, [5]);
      // The full table is untouched
      expect(table.bands.length, 2);
    });

    test("measured only in the band or the one next to it", () {
      final table = WindTable()..add(est(WindTable.bandCenter(5), 6));
      expect(table.measuredWindAt(WindTable.bandCenter(5))!.east, 6);
      expect(table.measuredWindAt(WindTable.bandCenter(4)), isNotNull);
      expect(table.measuredWindAt(WindTable.bandCenter(6)), isNotNull);
      expect(table.measuredWindAt(WindTable.bandCenter(7)), isNull);
      expect(table.measuredWindAt(WindTable.bandCenter(3)), isNull);
    });

    test("airspeed from the nearest band", () {
      final table = WindTable()
        ..add(WindEstimate(east: 0, north: 0, airspeed: 10, alt: WindTable.bandCenter(2), time: 0))
        ..add(WindEstimate(east: 0, north: 0, airspeed: 14, alt: WindTable.bandCenter(8), time: 0));
      expect(table.airspeedAt(WindTable.bandCenter(3)), 10);
      expect(table.airspeedAt(WindTable.bandCenter(7)), 14);
      expect(WindTable().airspeedAt(100), isNull);
    });
  });

  group("WindProfile", () {
    test("samples every step and holds at the ends", () {
      final profile = WindProfile.sample((a) => (east: a / 100, north: 0), bottom: 100, top: 400, step: 100);
      expect(profile.length, 4);
      expect(profile.at(250).east, closeTo(3, 1e-9)); // nearest sample: 300
      expect(profile.at(-1000).east, 1);
      expect(profile.at(9000).east, 4);
      expect(profile.maxSpeed, 4);
    });
  });

  group("pickShownWind", () {
    final turn = est(WindTable.bandCenter(5), 2);
    final table = WindTable()
      ..add(turn)
      ..add(est(WindTable.bandCenter(8), 8));

    test("live wind at the altitude of the last turn", () {
      final shown = pickShownWind(live: live(3, pi), fresh: table, lastTurn: turn, alt: turn.alt + 30)!;
      expect(shown.fromTable, isFalse);
      expect(shown.windSpd, 3);
      expect(shown.windHdg, pi);
    });

    test("table after climbing away from the last turn", () {
      final shown = pickShownWind(live: live(3, pi), fresh: table, lastTurn: turn, alt: WindTable.bandCenter(8))!;
      expect(shown.fromTable, isTrue);
      expect(shown.windSpd, closeTo(8, 1e-9));
      expect(shown.windHdg, closeTo(pi / 2, 1e-9)); // toward the east
    });

    test("descending away counts too", () {
      final shown =
          pickShownWind(live: live(3, pi), fresh: table, lastTurn: turn, alt: turn.minAlt - windTableTakeover - 1)!;
      expect(shown.fromTable, isTrue);
    });

    test("live wind when the table has nothing measured at this altitude", () {
      final shown = pickShownWind(live: live(3, pi), fresh: table, lastTurn: turn, alt: WindTable.bandCenter(20))!;
      expect(shown.fromTable, isFalse);
    });

    test("table fills in with no live wind", () {
      final shown = pickShownWind(live: null, fresh: table, lastTurn: null, alt: turn.alt)!;
      expect(shown.fromTable, isTrue);
      expect(shown.windSpd, closeTo(2, 1e-9));
      expect(pickShownWind(live: null, fresh: WindTable(), lastTurn: null, alt: turn.alt), isNull);
    });

    test("live wind with no turn yet", () {
      final shown = pickShownWind(live: live(3, pi), fresh: table, lastTurn: null, alt: WindTable.bandCenter(8))!;
      expect(shown.fromTable, isFalse);
    });
  });

  group("WindTableService", () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    /// Circling at 12 m/s airspeed in 4 m/s wind toward the east, 1 fix a second, 10° a second.
    Iterable<Geo> circling({double alt = 1300, double ground = 1000, int seconds = 90}) sync* {
      for (int t = 0; t < seconds; t++) {
        final theta = t * 10 * pi / 180;
        final east = 12 * sin(theta) + 4, north = 12 * cos(theta);
        yield Geo(
            lat: origin.latitude,
            lng: origin.longitude,
            alt: alt,
            timestamp: 1000000 + t * 1000,
            hdg: (atan2(east, north) + 2 * pi) % (2 * pi),
            spd: sqrt(east * east + north * north))
          ..ground = ground;
      }
    }

    test("records outside acro mode, and the indicator follows", () {
      final service = WindTableService();
      Geo? last;
      for (final geo in circling()) {
        service.handleGeo(geo, gForce: const []);
        last = geo;
      }
      expect(service.gate, isNull);
      expect(service.table.bands.length, 1);
      expect(service.table.bands.values.single.east, closeTo(4, 0.2));

      // Climbed straight up 1000 ft: no live wind yet, so the table shows
      final above = Geo(lat: origin.latitude, lng: origin.longitude, alt: 1300 + 120, timestamp: last!.time + 60000);
      final shown = service.shownWind(null, above)!;
      expect(shown.fromTable, isTrue);
      expect(shown.windSpd, closeTo(4, 0.2));
      expect(shown.tableAge, inInclusiveRange(60000, 70000));
      expect(tableLabel(shown.tableAge), "TABLE");
      // Half an hour later with no turns since (cross-country): still shown, marked old
      final later = Geo(lat: origin.latitude, lng: origin.longitude, alt: 1300, timestamp: last.time + 31 * 60000);
      final old = service.shownWind(null, later)!;
      expect(old.fromTable, isTrue);
      expect(tableLabel(old.tableAge), "31m OLD");
      // 3 hours later it's gone
      final gone = Geo(lat: origin.latitude, lng: origin.longitude, alt: 1300, timestamp: last.time + 181 * 60000);
      expect(service.shownWind(null, gone), isNull);
    });

    test("measuring trusts 30 minutes, cross-country 3 hours", () {
      const minute = 60000;
      expect(windTrustAge(now: 100 * minute, lastTurn: null), windTableMaxAge);
      expect(windTrustAge(now: 100 * minute, lastTurn: 90 * minute), windTableUseAge);
      expect(windTrustAge(now: 100 * minute, lastTurn: 89 * minute), windTableMaxAge);

      final service = WindTableService();
      service.table
        ..add(est(WindTable.bandCenter(8), 5, time: 0)) // 50 minutes old
        ..add(est(WindTable.bandCenter(9), 3, time: 40 * minute)); // 10 minutes old
      // No turn for a while: both bands
      expect(service.freshTable(50 * minute).bands.keys, unorderedEquals([8, 9]));
      // A clean turn 2 minutes ago: only the last half hour
      service.lastEstimate = est(WindTable.bandCenter(9), 3, time: 48 * minute);
      expect(service.freshTable(50 * minute).bands.keys, [9]);
      expect(service.trustAge(50 * minute), windTableUseAge);
      expect(tableLabel(80 * minute), "1h20 OLD");
    });

    test("not below 100 ft", () {
      final service = WindTableService();
      for (final geo in circling(alt: 1020)) {
        service.handleGeo(geo, gForce: const []);
      }
      expect(service.gate, isNotNull);
      expect(service.table.isEmpty, isTrue);
      expect(service.recentFixes, isEmpty);
    });

    test("keeps 20 minutes of clean fixes for the wind plot", () {
      final service = WindTableService();
      for (final geo in circling()) {
        service.handleGeo(geo, gForce: const []);
      }
      expect(service.recentFixes.length, 90);
      final first = service.recentFixes.first;
      expect(first.north, closeTo(12, 0.01));
      expect(first.east, closeTo(4, 0.01));
      // 22 minutes later the old ones are gone
      service.handleGeo(
          Geo(lat: origin.latitude, lng: origin.longitude, alt: 1300, timestamp: 1000000 + 22 * 60000, spd: 5)
            ..ground = 1000,
          gForce: const []);
      expect(service.recentFixes.length, 1);
    });

    test("old fixes and fixes at other heights fade", () {
      const now = 10000000;
      GroundFix fix(int agoMs, double alt) => (time: now - agoMs, alt: alt, east: 1.0, north: 0.0);
      expect(groundFixOpacity(fix(0, 1000), now: now, alt: 1000), 1.0);
      final old = groundFixOpacity(fix(8 * 60000, 1000), now: now, alt: 1000);
      final higher = groundFixOpacity(fix(0, 1000 + 152.4), now: now, alt: 1000);
      expect(old, closeTo(exp(-1), 1e-9));
      expect(higher, closeTo(exp(-1), 1e-9));
      expect(groundFixOpacity(fix(8 * 60000, 1000 + 152.4), now: now, alt: 1000), closeTo(exp(-2), 1e-9));
      expect(groundFixOpacity(fix(0, 1000 - 152.4), now: now, alt: 1000), closeTo(higher, 1e-9));
    });
  });

  group("glide range with the wind table", () {
    GlideRange solve(GlideRangeParams params) => solveGlideRange(GlideGrid.sample(origin, 9000, flat), params);

    test("uniform profile matches a single wind", () {
      const wind = GlideWind(airspeed: 10, windSpd: 5, windHdg: pi / 2);
      final single = solve(const GlideRangeParams(alt: 1050, glideRatio: 5, margin: 50, wind: wind));
      final profiled = solve(GlideRangeParams(
          alt: 1050,
          glideRatio: 5,
          margin: 50,
          wind: wind,
          windProfile: WindProfile.sample((a) => (east: 5, north: 0), bottom: -1000, top: 1050)));
      for (int i = 0; i < single.excess.length; i++) {
        expect(profiled.excess[i].isNaN, single.excess[i].isNaN);
        if (!single.excess[i].isNaN) expect(profiled.excess[i], closeTo(single.excess[i], 1e-3));
      }
    });

    test("wind only aloft stretches the range less", () {
      // 5 m/s toward the east above 550 m, calm below. 1000 m to glide at 5:1, 10 m/s airspeed.
      // Downwind: 500 m at 7.5:1 then 500 m at 5:1 = 6250 m. Upwind: 500 m at 2.5:1 then 500 m at 5:1 = 3750 m.
      final range = solve(GlideRangeParams(
          alt: 1050,
          glideRatio: 5,
          margin: 50,
          wind: const GlideWind(airspeed: 10, windSpd: 5, windHdg: pi / 2),
          windProfile: WindProfile.sample((a) => (east: a > 550 ? 5 : 0, north: 0), bottom: -1000, top: 1050)));
      expect(excessAt(range, 5900, 0), isNotNull);
      expect(excessAt(range, 6700, 0), isNull);
      expect(excessAt(range, -3400, 0), isNotNull);
      expect(excessAt(range, -4200, 0), isNull);
    });

    test("table where measured, live wind elsewhere", () {
      // Table: 6 m/s toward the east around 1500 m. Live: 2 m/s toward the north.
      final table = WindTable()..add(est(1500, 6));
      final params = glideParams(
          alt: 1500, ground: 0, glideRatio: 6, margin: 50, wind: live(2, 0, airspeed: 11), windTable: table);
      final profile = params.windProfile!;
      expect(profile.at(1500).east, closeTo(6, 1e-9));
      expect(profile.at(300).east, 0);
      expect(profile.at(300).north, closeTo(2, 1e-9));
      expect(params.wind!.airspeed, 11);
      expect(params.wind!.windSpd, closeTo(6, 1e-9));
    });

    test("table alone: held everywhere, its airspeed", () {
      final table = WindTable()..add(est(1500, 6));
      final params = glideParams(alt: 1500, ground: 0, glideRatio: 6, margin: 50, windTable: table);
      expect(params.windProfile!.at(300).east, 6);
      expect(params.wind!.airspeed, 12);
    });

    test("no table: live wind only, as before", () {
      final params =
          glideParams(alt: 1500, ground: 0, glideRatio: 6, margin: 50, wind: live(3, pi), windTable: WindTable());
      expect(params.windProfile, isNull);
      expect(params.wind!.windSpd, 3);
    });

    test("full size grid with a profile solves quickly", () {
      final params = GlideRangeParams(
          alt: 3000,
          glideRatio: 8,
          margin: 50,
          wind: const GlideWind(airspeed: 11, windSpd: 4, windHdg: 0),
          windProfile: WindProfile.sample((a) => (east: a / 500, north: 2), bottom: -1000, top: 3000));
      final grid = GlideGrid.sample(origin, params.initialRadius(3000), flat);
      final watch = Stopwatch()..start();
      solveGlideRange(grid, params);
      expect(watch.elapsedMilliseconds, lessThan(1000));
    });
  });
}
