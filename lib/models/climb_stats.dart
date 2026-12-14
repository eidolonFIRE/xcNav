// Fork: where in a log the best climb happened, for the log screen's altitude chart.
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:xcnav/models/flight_log.dart';
import 'package:xcnav/models/geo.dart';
import 'package:xcnav/units.dart';

/// A stretch of a log: [start] and [end] in ms since epoch, [rate] in m/s.
typedef ClimbWindow = ({int start, int end, double rate});

/// The fastest climb over at least [window], found the same way as [FlightLog.bestClimb], so it matches the
/// "Best 30sec Climb" stat. Null when the log is too short or never climbs.
ClimbWindow? bestClimbWindow(List<Geo> samples, {Duration window = const Duration(seconds: 30)}) {
  ClimbWindow? best;
  int right = 0;
  for (int left = 0; left < samples.length; left++) {
    while (right < samples.length && samples[right].time - samples[left].time < window.inMilliseconds) {
      right++;
    }
    if (right >= samples.length - 1) break;
    final rate = (samples[right].alt - samples[left].alt) / (samples[right].time - samples[left].time) * 1000;
    if (rate > (best?.rate ?? 0)) {
      best = (start: samples[left].time, end: samples[right].time, rate: rate);
    }
  }
  return best;
}

final _cache = Expando<({int length, Map<int, ClimbWindow?> best})>();

/// [bestClimbWindow] of [log], worked out once per log and window.
ClimbWindow? logBestClimb(FlightLog log, {Duration window = const Duration(seconds: 30)}) {
  var cached = _cache[log];
  if (cached == null || cached.length != log.samples.length) {
    cached = (length: log.samples.length, best: {});
    _cache[log] = cached;
  }
  return cached.best.putIfAbsent(window.inMilliseconds, () => bestClimbWindow(log.samples, window: window));
}

/// [logBestClimb], but only when some of it is within [view]. No [view] means everything is in view.
ClimbWindow? logBestClimbInView(FlightLog log, Duration window, DateTimeRange? view) {
  final best = logBestClimb(log, window: window);
  if (best == null || view == null) return best;
  final inView = best.end >= view.start.millisecondsSinceEpoch && best.start <= view.end.millisecondsSinceEpoch;
  return inView ? best : null;
}

/// The best climbs the log screen shows: window, color, short name. Warm hues against the cyan altitude line, so they
/// read as one family and blend where they overlap.
const List<({Duration window, Color color, String name})> bestClimbKinds = [
  (window: Duration(seconds: 30), color: Color(0xFFFFEB3B), name: "30s"), // yellow
  (window: Duration(minutes: 2), color: Color(0xFFFF9800), name: "2m"), // orange
  (window: Duration(minutes: 10), color: Color(0xFFFF4081), name: "10m"), // rose
];

/// Bands over [log]'s best climbs, widest first so the narrower ones sit on top. Wider bands are fainter: where they
/// nest, the overlap warms toward the shortest one instead of stacking into a solid block. Only bands within [view].
List<VerticalRangeAnnotation> bestClimbBands(FlightLog log, {DateTimeRange? view}) => [
      for (final (i, kind) in bestClimbKinds.indexed.toList().reversed)
        if (logBestClimbInView(log, kind.window, view) case final best?)
          VerticalRangeAnnotation(
              x1: best.start.toDouble(), x2: best.end.toDouble(), color: kind.color.withAlpha(const [90, 60, 40][i])),
    ];

/// Dashes for the [index]th of [count] lines drawn at the same spot: each takes every [count]th dash slot, so the
/// colors alternate along the line. Slots are [dash] long with [gap] after.
List<int> alternatingDashes(int index, int count, {int dash = 6, int gap = 4}) {
  final slot = dash + gap;
  final period = slot * count;
  if (index == 0) return [dash, period - dash];
  // A zero-length first dash, then a gap, shifts this color's dashes along by [index] slots
  return [0, index * slot, dash, period - index * slot - dash];
}

/// Dashed lines in each band's color at its start and end, so it's clear where the bands overlap. Ends closer than
/// [mergeMs] would draw on top of each other, so they become one line between them whose dashes take turns in each
/// window's color (30 s, 2 min, 10 min order). Each band's start line carries its label, so the label scrolls with the
/// chart. Only bands within [view].
List<VerticalLine> bestClimbEdges(FlightLog log, {int mergeMs = 0, DateTimeRange? view}) {
  final edges = <({int x, int kind, bool start})>[];
  for (final (kind, k) in bestClimbKinds.indexed) {
    final best = logBestClimbInView(log, k.window, view);
    if (best == null) continue;
    edges.add((x: best.start, kind: kind, start: true));
    edges.add((x: best.end, kind: kind, start: false));
  }
  edges.sort((a, b) => a.x.compareTo(b.x));

  // Group ends that are close together
  final groups = <List<({int x, int kind, bool start})>>[];
  for (final edge in edges) {
    if (groups.isNotEmpty && edge.x - groups.last.first.x <= mergeMs) {
      groups.last.add(edge);
    } else {
      groups.add([edge]);
    }
  }

  return [
    for (final group in groups)
      ...() {
        final x = group.map((e) => e.x).reduce((a, b) => a + b) / group.length;
        final kinds = (group.map((e) => e.kind).toSet().toList())..sort();
        return [
          for (final (i, kind) in kinds.indexed)
            VerticalLine(
                x: x,
                color: bestClimbKinds[kind].color,
                strokeWidth: 1.5,
                dashArray: alternatingDashes(i, kinds.length),
                label: group.any((e) => e.kind == kind && e.start)
                    ? bestClimbLabel(kind, logBestClimb(log, window: bestClimbKinds[kind].window)!.rate)
                    : null),
        ];
      }(),
  ];
}

/// Label for the start of the [kind]th best climb: its name and [rate], just right of the line. Each kind sits on its
/// own row, below the chart's title, so labels on nearby lines don't cover each other.
VerticalLineLabel bestClimbLabel(int kind, double rate) {
  final k = bestClimbKinds[kind];
  return VerticalLineLabel(
    show: true,
    alignment: Alignment.topRight,
    padding: EdgeInsets.only(left: 3, top: 18.0 + kind * 16),
    style: TextStyle(color: k.color, fontSize: 12, fontWeight: FontWeight.bold, backgroundColor: Colors.black54),
    labelResolver: (_) => " ${k.name} ${printValue(UnitType.vario, rate, decimals: 1)} ${getUnitStr(UnitType.vario)} ",
  );
}
