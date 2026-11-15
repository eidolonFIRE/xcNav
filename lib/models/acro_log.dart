import 'dart:math';

import 'package:collection/collection.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:xcnav/models/acro.dart';
import 'package:xcnav/models/flight_log.dart';
import 'package:xcnav/settings_service.dart';

/// Acro runs found in a saved flight log, by replaying it through [AcroRunDetector] like the live app.
///
/// G is fed on a 100 ms grid, like the live accelerometer record. Logs have no gyro data, so runs that only start
/// from fast rotation (a sharp turn with no stall or g) aren't found. Heights are from the logged ground, or from the
/// first sample when there's no ground. Runs only start above [hardDeck] (meters) and end there, as in flight.
List<AcroRun> detectAcroRuns(FlightLog log, {required double hardDeck}) {
  final samples = log.samples;
  final g = log.gForceSamples;
  if (samples.length < 2 || g.length < 2) return const [];

  final detector = AcroRunDetector();
  final runs = <AcroRun>[];
  final launchAlt = samples.first.alt;
  double? height;

  void step(int time) {
    final run = detector.update(time, height: height, hardDeck: hardDeck);
    if (run != null) runs.add(run);
  }

  int gi = 0, si = 0;
  final start = max(samples.first.time, g.first.time);
  final end = samples.last.time;
  for (int time = start; time <= end; time += 100) {
    // Altitude first, so a run that starts now can look its altitude up
    while (si < samples.length && samples[si].time <= time) {
      final s = samples[si++];
      height = s.alt - (s.ground ?? launchAlt);
      detector.armed = height > hardDeck;
      detector.addAlt(s.time, s.alt);
      step(s.time);
    }
    if (time >= g.first.time && time <= g.last.time) {
      while (gi + 1 < g.length - 1 && g[gi + 1].time <= time) {
        gi++;
      }
      final a = g[gi], b = g[gi + 1];
      detector.addG(
          time, b.time > a.time ? a.value + (b.value - a.value) * (time - a.time) / (b.time - a.time) : a.value);
    }
  }
  // Finish a run still going when the log ends
  if (detector.running) {
    height = null;
    step(end + AcroRunDetector.quietMs);
  }
  return runs;
}

/// Totals for the log summary.
class AcroLogStats {
  final List<AcroRun> runs;

  const AcroLogStats(this.runs);

  int get count => runs.length;

  Duration get duration => runs.fold(Duration.zero, (sum, run) => sum + run.duration);

  /// Altitude lost over all runs, start to end (meters)
  double get elevLost => runs.fold(0.0, (sum, run) => sum + max(0.0, run.startAlt - run.endAlt));
}

final _cache = Expando<(Object, AcroLogStats)>();

/// [detectAcroRuns], cached per log. Recomputed if the log's samples or [hardDeck] change.
AcroLogStats acroLogStats(FlightLog log, {required double hardDeck}) {
  final key = (
    hardDeck,
    log.samples.length,
    log.samples.firstOrNull?.time,
    log.samples.lastOrNull?.time,
    log.gForceSamples.length
  );
  final cached = _cache[log];
  if (cached != null && cached.$1 == key) return cached.$2;
  final stats = AcroLogStats(detectAcroRuns(log, hardDeck: hardDeck));
  _cache[log] = (key, stats);
  return stats;
}

/// Time span of [run]
DateTimeRange acroRunRange(AcroRun run) => DateTimeRange(
    start: DateTime.fromMillisecondsSinceEpoch(run.start), end: DateTime.fromMillisecondsSinceEpoch(run.end));

/// One dot under the G-Force tab chart: a g-force event or an acro run.
typedef GForceDot = ({double center, double maxG, bool acro, VoidCallback onTap});

/// Dots for [log]'s g-force events and acro runs, in time order. [onEvent] gets the g-force event's index.
List<GForceDot> gForceDots(FlightLog log,
    {required void Function(int index) onEvent, required void Function(AcroRun run) onAcroRun}) {
  final g = log.gForceSamples;
  double maxIn(int start, int end) => end > start ? g.sublist(start, end).map((e) => e.value).max : 1;
  final dots = <GForceDot>[
    for (final (i, e) in log.gForceEvents.indexed)
      (
        center: e.timeRange.start.millisecondsSinceEpoch + e.timeRange.duration.inMilliseconds / 2,
        maxG: maxIn(e.gForceIndeces.start, e.gForceIndeces.end),
        acro: false,
        onTap: () => onEvent(i)
      ),
    for (final run in acroLogStats(log, hardDeck: settingsMgr.acroHardDeck.value).runs)
      (
        center: (run.start + run.end) / 2,
        maxG: maxIn(log.timeToGForceSampleIndex(DateTime.fromMillisecondsSinceEpoch(run.start)),
            log.timeToGForceSampleIndex(DateTime.fromMillisecondsSinceEpoch(run.end)) + 1),
        acro: true,
        onTap: () => onAcroRun(run)
      ),
  ];
  dots.sort((a, b) => a.center.compareTo(b.center));
  return dots;
}

/// Green bands over [log]'s acro runs, for the log screen's time charts.
RangeAnnotations acroRangeAnnotations(FlightLog log) => RangeAnnotations(verticalRangeAnnotations: [
      for (final run in acroLogStats(log, hardDeck: settingsMgr.acroHardDeck.value).runs)
        VerticalRangeAnnotation(
            x1: run.start.toDouble(), x2: run.end.toDouble(), color: Colors.greenAccent.withAlpha(70))
    ]);
