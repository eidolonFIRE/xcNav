import 'dart:math';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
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
      final samples = [for (int t = 0; t < 800; t++) Geo(alt: 300.0 + 2 * min(t, 120), timestamp: 1000000 + t * 1000)];
      final log = FlightLog(samples: samples);
      expect(logBestClimb(log, window: const Duration(minutes: 2))!.rate, closeTo(2, 1e-9));
      expect(logBestClimb(log, window: const Duration(minutes: 10))!.rate, closeTo(240 / 600, 1e-9));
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

      // Climb hard from 0 to 60 s then level: the 30 s and 2 min windows both start at 0 s
      final samples = [for (int t = 0; t < 400; t++) Geo(alt: 300.0 + 3 * min(t, 60), timestamp: 1000000 + t * 1000)];
      final edges = bestClimbEdges(FlightLog(samples: samples));
      final atStart = edges.where((e) => e.x == 1000000).toList();
      expect(atStart.map((e) => e.color!.toARGB32() & 0xFFFFFF),
          containsAll([bestClimbKinds[0].color.toARGB32() & 0xFFFFFF, bestClimbKinds[1].color.toARGB32() & 0xFFFFFF]));
      expect(atStart.map((e) => e.dashArray!.length).toSet(), {2, 4});
    });

    test("ends a moment apart merge into one alternating line", () {
      // 2 m/s to 89 s, 4 m/s to 119 s, 0.5 m/s to 121 s, then level:
      // 30 s best is 89-119 s; 2 min best is 0-120 s, so their ends are 1 s apart
      double alt(int t) => t <= 89 ? 2.0 * t : (t <= 119 ? 178 + 4.0 * (t - 89) : 298 + 0.5 * (min(t, 121) - 119));
      final samples = [for (int t = 0; t < 400; t++) Geo(alt: 300.0 + alt(t), timestamp: 1000000 + t * 1000)];
      final log = FlightLog(samples: samples);
      List<VerticalLine> nearEnds(List<VerticalLine> lines) =>
          lines.where((e) => e.x > 1000000 + 118000 && e.x < 1000000 + 121000).toList();

      // Apart: two plain lines, one per window
      final apart = nearEnds(bestClimbEdges(log));
      expect(apart.map((e) => e.x).toSet().length, 2);
      expect(apart.every((e) => e.dashArray!.length == 2), isTrue);

      // Merged: one x, the two colors taking turns
      final merged = nearEnds(bestClimbEdges(log, mergeMs: 2000));
      expect(merged.length, 2);
      expect(merged.map((e) => e.x).toSet().length, 1);
      expect(merged.map((e) => e.dashArray!.length).toSet(), {2, 4});
    });

    test("only bands within view", () {
      // 2 m/s from 100 s to 220 s, level elsewhere: the best climbs sit in 100-220 s, the 10 min one in 0-600 s
      final samples = [
        for (int t = 0; t < 900; t++) Geo(alt: 300.0 + 2 * (min(max(t, 100), 220) - 100), timestamp: 1000000 + t * 1000)
      ];
      final log = FlightLog(samples: samples);
      DateTimeRange view(int startS, int endS) => DateTimeRange(
          start: DateTime.fromMillisecondsSinceEpoch(1000000 + startS * 1000),
          end: DateTime.fromMillisecondsSinceEpoch(1000000 + endS * 1000));

      expect(bestClimbBands(log).length, 3);
      expect(bestClimbBands(log, view: view(0, 900)).length, 3);
      // Partly in view still shows
      expect(bestClimbBands(log, view: view(0, 110)), isNotEmpty);
      // Entirely outside the view: nothing
      expect(bestClimbBands(log, view: view(620, 900)), isEmpty);
      expect(bestClimbEdges(log, view: view(620, 900)), isEmpty);
      expect(bestClimbEdges(log, view: view(0, 900)), isNotEmpty);

      // Each band's start line carries its label, the end lines don't
      final labeled = bestClimbEdges(log).where((e) => e.label.show).toList();
      expect(labeled.length, 3);
      for (final (kind, k) in bestClimbKinds.indexed) {
        final line = labeled.firstWhere((e) => e.label.labelResolver(e).contains(" ${k.name} "));
        expect(line.x, logBestClimb(log, window: k.window)!.start);
        expect(line.color, bestClimbKinds[kind].color);
      }
    });

    test("none for a short or sinking log", () {
      expect(bestClimbWindow([for (int t = 0; t < 20; t++) Geo(alt: 100.0 + t, timestamp: t * 1000)]), isNull);
      expect(bestClimbWindow([for (int t = 0; t < 100; t++) Geo(alt: 1000.0 - t, timestamp: t * 1000)]), isNull);
    });
  });
}
