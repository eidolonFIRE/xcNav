import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:xcnav/models/climb_stats.dart';
import 'package:xcnav/models/flight_log.dart';
import 'package:xcnav/models/geo.dart';

void main() {
  group("best climb window", () {
    test("finds the strongest 30 s and matches the log's Best 30sec Climb", () {
      final rand = Random(4);
      double alt = 300;
      final samples = <Geo>[];
      for (int t = 0; t < 600; t++) {
        // A strong 40 s climb from 200 s, gentle wandering elsewhere
        alt += (t >= 200 && t < 240) ? 4 : rand.nextDouble() - 0.5;
        samples.add(Geo(lat: 40, lng: -105, alt: alt, timestamp: 1000000 + t * 1000));
      }
      final best = bestClimbWindow(samples)!;
      expect(best.start, greaterThanOrEqualTo(1000000 + 200 * 1000 - 1000));
      expect(best.end, lessThanOrEqualTo(1000000 + 240 * 1000 + 1000));
      expect(best.end - best.start, 30000);
      expect(best.rate, closeTo(4, 0.1));
      expect(best.rate, FlightLog(samples: samples).bestClimb);
    });

    test("longer windows: sustained climb, cached per window", () {
      // 2 m/s for 2 minutes, then level
      final samples = [
        for (int t = 0; t < 400; t++) Geo(alt: 300.0 + 2 * min(t, 120), timestamp: 1000000 + t * 1000)
      ];
      final log = FlightLog(samples: samples);
      expect(logBestClimb(log, window: const Duration(minutes: 1))!.rate, closeTo(2, 1e-9));
      expect(logBestClimb(log, window: const Duration(minutes: 3))!.rate, closeTo(240 / 180, 1e-9));
      expect(logBestClimb(log)!.rate, closeTo(2, 1e-9));
      expect(identical(logBestClimb(log), logBestClimb(log)), isTrue);
    });

    test("shared ends alternate colors", () {
      // One color: plain dashes
      expect(alternatingDashes(0, 1), [6, 4]);
      // Three colors share 30 px: each draws 6 px in its own 10 px slot
      expect(alternatingDashes(0, 3), [6, 24]);
      expect(alternatingDashes(1, 3), [0, 10, 6, 14]);
      expect(alternatingDashes(2, 3), [0, 20, 6, 4]);
      for (int i = 0; i < 3; i++) {
        expect(alternatingDashes(i, 3).reduce((a, b) => a + b), 30);
      }

      // Climb hard from 0 to 60 s then level: the 30 s and 1 min windows both start at 0 s
      final samples = [for (int t = 0; t < 400; t++) Geo(alt: 300.0 + 3 * min(t, 60), timestamp: 1000000 + t * 1000)];
      final edges = bestClimbEdges(FlightLog(samples: samples));
      final atStart = edges.where((e) => e.x == 1000000).toList();
      expect(atStart.map((e) => e.color!.toARGB32() & 0xFFFFFF),
          containsAll([bestClimbKinds[0].color.toARGB32() & 0xFFFFFF, bestClimbKinds[1].color.toARGB32() & 0xFFFFFF]));
      expect(atStart.map((e) => e.dashArray!.length).toSet(), {2, 4});
    });

    test("ends a moment apart merge into one alternating line", () {
      // 30 s best is 0-30 s; 1 min best is 1-61 s, so their starts are 1 s apart
      final samples = [
        for (int t = 0; t < 400; t++)
          Geo(alt: 300.0 + (t <= 30 ? 4.0 * t : 120 + 2.0 * (min(t, 61) - 30)), timestamp: 1000000 + t * 1000)
      ];
      final log = FlightLog(samples: samples);
      final apart = bestClimbEdges(log);
      final merged = bestClimbEdges(log, mergeMs: 2000);
      expect(merged.length, lessThan(apart.length + 1));
      final shared = merged.where((e) => e.dashArray!.length == 4).toList();
      expect(shared, isNotEmpty);
      // Lines that alternate share one x
      for (final line in shared) {
        expect(merged.where((e) => e.x == line.x).length, greaterThan(1));
      }
    });

    test("none for a short or sinking log", () {
      expect(bestClimbWindow([for (int t = 0; t < 20; t++) Geo(alt: 100.0 + t, timestamp: t * 1000)]), isNull);
      expect(bestClimbWindow([for (int t = 0; t < 100; t++) Geo(alt: 1000.0 - t, timestamp: t * 1000)]), isNull);
    });
  });
}
