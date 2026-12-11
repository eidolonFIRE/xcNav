import 'dart:math';
import 'dart:typed_data';

import 'package:latlong2/latlong.dart';
import 'package:xcnav/models/glide_range.dart';
import 'package:xcnav/models/waypoint.dart';
import 'package:xcnav/models/wind_table.dart';

/// Meters per degree of latitude. (Same earth radius as latlong2's `Distance`)
const double _metersPerDegLat = pi * 6371009 / 180;

/// Name of the waypoint that marks the center of the acro box. Case and surrounding spaces don't matter.
const String acroWaypointName = "Acro";

/// A single-point waypoint named [acroWaypointName].
bool isAcroWaypoint(Waypoint wp) =>
    !wp.isPath && wp.latlng.isNotEmpty && wp.name.trim().toLowerCase() == acroWaypointName.toLowerCase();

/// First acro waypoint (see [isAcroWaypoint]).
Waypoint? findAcroWaypoint(Iterable<Waypoint> waypoints) => waypoints.where(isAcroWaypoint).firstOrNull;

/// [latlng] moved [east] and [north] meters. Flat earth: fine over the few miles of an acro box.
LatLng offsetMeters(LatLng latlng, double east, double north) => LatLng(latlng.latitude + north / _metersPerDegLat,
    latlng.longitude + east / (_metersPerDegLat * cos(latlng.latitude * pi / 180)));

/// Meters east and north from [from] to [to].
WindVector metersBetween(LatLng from, LatLng to) => (
      east: (to.longitude - from.longitude) * _metersPerDegLat * cos(from.latitude * pi / 180),
      north: (to.latitude - from.latitude) * _metersPerDegLat,
    );

// ============================================================================================
//
// Acro runs and the learned descent rate
//
// ============================================================================================

/// What started an acro run.
enum AcroEntry {
  /// The wing stalled: the pilot dropped, so g fell well under 1.
  stall,

  /// A hard turn or spin-up: the phone rotated fast.
  sharpTurn,

  /// Over 2 g with no stall or fast rotation seen first.
  gLoad,
}

class AcroRun {
  /// Milliseconds since epoch
  final int start;
  final int end;

  /// Meters
  final double startAlt;
  final double endAlt;

  final AcroEntry entry;

  /// Ended by passing the hard deck (otherwise the pilot stopped maneuvering)
  final bool endedAtHardDeck;

  /// Long and deep enough to learn the descent rate from
  final bool accepted;

  const AcroRun(
      {required this.start,
      required this.end,
      required this.startAlt,
      required this.endAlt,
      required this.entry,
      required this.endedAtHardDeck,
      required this.accepted});

  Duration get duration => Duration(milliseconds: end - start);

  /// m/s, positive down
  double get descentRate => end > start ? (startAlt - endAlt) / (end - start) * 1000 : 0;
}

/// Finds acro runs from the entry into a maneuver, and measures how fast they came down.
///
/// A run starts on a stall (g under [stallG] for [stallHoldMs], confirmed by [stallSink] over the next
/// [stallConfirmMs]), a sharp turn (rotation at [turnRate] or more for [turnHoldMs]), or g over [startG] for [gHoldMs],
/// backdated to where the entry began. Runs only start while [armed] (above the hard deck), so landing flares don't
/// count.
///
/// A run ends at the hard deck, or once nothing acro-like ([quietG], [quietLowG], [quietRate], [activeSink]) is seen
/// for [quietMs].
///
/// Thresholds are tuned on the author's flight logs: a stall into a heli dips to about 0.4-0.6 g, while throttle chops
/// and thermals sag to 0.6-0.7 g with no sink after.
class AcroRunDetector {
  static const double stallG = 0.7;
  static const int stallHoldMs = 250;

  /// Sink (m/s) averaged from 3 s to [stallConfirmMs] after a stall, needed to count it. 700 ft/min.
  static const double stallSink = 3.556;
  static const int stallConfirmMs = 15000;

  /// Degrees per second, total rotation in any direction (works with the phone in a pocket)
  static const double turnRate = 60;
  static const int turnHoldMs = 1000;

  static const double startG = 2.0;
  static const int gHoldMs = 250;

  static const double quietG = 1.3;
  static const double quietLowG = 0.7;
  static const double quietRate = 30;

  /// Sinking this fast (m/s, over the last 6 s) keeps a run going through the steady parts. 500 ft/min.
  static const double activeSink = 2.54;
  static const int quietMs = 20000;

  /// Shortest run worth learning from
  static const int minDurationMs = 15000;

  /// Smallest altitude loss worth learning from (meters). 150 ft.
  static const double minDrop = 45.72;

  /// Plausible descent rates (m/s). About 200 to 8,000 ft/min.
  static const double minRate = 1;
  static const double maxRate = 40;

  /// Altitude history (time ms, meters), so a backdated start can look up its altitude.
  final List<(int, double)> _alts = [];
  static const int _altHistoryMs = 180000;

  /// Runs may start. Set false below the hard deck.
  bool armed = true;

  int? _lowSince;
  int? _highSince;
  int? _turnSince;
  int? _lastActive;

  /// A stall waiting for the sink to confirm it: (where the drop began, when it triggered)
  (int, int)? _pendingStall;

  /// Start of the run in progress (ms)
  int? runStart;
  AcroEntry? runEntry;

  bool get running => runStart != null;

  void reset() {
    _alts.clear();
    _lowSince = null;
    _highSince = null;
    _turnSince = null;
    _lastActive = null;
    _pendingStall = null;
    runStart = null;
    runEntry = null;
  }

  void addAlt(int time, double alt) {
    if (_alts.isNotEmpty && time <= _alts.last.$1) return;
    _alts.add((time, alt));
    while (_alts.length > 2 && time - _alts.first.$1 > _altHistoryMs && (runStart == null || _alts[1].$1 < runStart!)) {
      _alts.removeAt(0);
    }
  }

  /// Altitude at [time], interpolated between samples.
  double? altAt(int time) {
    if (_alts.isEmpty) return null;
    if (time <= _alts.first.$1) return _alts.first.$2;
    for (int i = 1; i < _alts.length; i++) {
      if (_alts[i].$1 >= time) {
        final (t0, a0) = _alts[i - 1];
        final (t1, a1) = _alts[i];
        return a0 + (a1 - a0) * (time - t0) / (t1 - t0);
      }
    }
    return _alts.last.$2;
  }

  void _start(int since, AcroEntry entry) {
    if (running || !armed) return;
    // A stall just before is where this maneuver began
    final stall = _pendingStall;
    _pendingStall = null;
    runStart = stall?.$1 ?? since;
    runEntry = stall == null ? entry : AcroEntry.stall;
  }

  /// G-load magnitude (1 = level flight)
  void addG(int time, double g) {
    if (g < stallG) {
      _lowSince ??= time;
      if (time - _lowSince! >= stallHoldMs && !running && armed && _pendingStall == null) {
        _pendingStall = (_lowSince!, time);
      }
    } else {
      _lowSince = null;
    }
    if (g > startG) {
      _highSince ??= time;
      if (time - _highSince! >= gHoldMs) _start(_highSince!, AcroEntry.gLoad);
    } else {
      _highSince = null;
    }
    if (g >= quietG || g < quietLowG) _lastActive = time;
  }

  /// Rotation rate (degrees per second, any axis)
  void addRotation(int time, double degPerSec) {
    if (degPerSec >= turnRate) {
      _turnSince ??= time;
      if (time - _turnSince! >= turnHoldMs) _start(_turnSince!, AcroEntry.sharpTurn);
    } else {
      _turnSince = null;
    }
    if (degPerSec >= quietRate) _lastActive = time;
  }

  /// Check whether the run in progress has ended. [height] and [hardDeck] are meters above the ground.
  AcroRun? update(int now, {required double? height, required double hardDeck}) {
    // A stall only counts if the glider then comes down fast: throttle chops and thermals don't
    final stall = _pendingStall;
    if (stall != null && now - stall.$2 >= stallConfirmMs) {
      _pendingStall = null;
      final a = altAt(stall.$2 + 3000), b = altAt(stall.$2 + stallConfirmMs);
      if (!running && a != null && b != null && (a - b) / (stallConfirmMs - 3000) * 1000 >= stallSink) {
        runStart = stall.$1;
        runEntry = AcroEntry.stall;
      }
    }
    if (_alts.isNotEmpty && _alts.first.$1 <= now - 6000) {
      final before = altAt(now - 6000), here = altAt(now);
      if (before != null && here != null && (before - here) / 6 >= activeSink) _lastActive = now;
    }

    final start = runStart;
    final entry = runEntry;
    if (start == null || entry == null) return null;
    final lastActive = max(_lastActive ?? start, start);
    int? end;
    bool atHardDeck = false;
    if (height != null && height <= hardDeck && now > start) {
      end = now;
      atHardDeck = true;
    } else if (now - lastActive >= quietMs) {
      end = lastActive;
    }
    if (end == null) return null;

    runStart = null;
    runEntry = null;
    _lowSince = null;
    _highSince = null;
    _turnSince = null;
    final startAlt = altAt(start);
    final endAlt = altAt(end);
    if (startAlt == null || endAlt == null) return null;
    final rate = end > start ? (startAlt - endAlt) / (end - start) * 1000 : 0;
    final ok = end - start >= minDurationMs && startAlt - endAlt >= minDrop && rate >= minRate && rate <= maxRate;
    return AcroRun(
        start: start,
        end: end,
        startAlt: startAlt,
        endAlt: endAlt,
        entry: entry,
        endedAtHardDeck: atHardDeck,
        accepted: ok);
  }
}

/// Runs the learned descent rate averages over. Older runs fade out past this, so the rate follows the pilot.
const int acroRateMemory = 10;

/// New average descent rate and run count after adding [rate].
(double, int) learnDescentRate(double average, int runs, double rate) {
  if (runs <= 0) return (rate, 1);
  final n = min(runs, acroRateMemory - 1);
  return ((average * n + rate) / (n + 1), runs + 1);
}

// ============================================================================================
//
// Reserve landing predictions
//
// ============================================================================================

/// Size of the landing spot right under a throw (meters): the box the pilot maneuvers in.
const double reserveSpotBase = 30;

/// Landing spots spread by this fraction of the drift distance, for wind error.
const double reserveSpotGrowth = 0.2;

/// Throw heights checked between the hard deck and the current height
const int reserveThrowSteps = 30;

class ReserveLanding {
  /// Meters above the ground
  final double throwHeight;

  /// Reserve descent rate (m/s)
  final double rate;

  /// Which reserve: index into the reserve rates given to [predictReserveLandings]
  final int reserve;

  final LatLng throwAt;
  final LatLng landAt;

  /// Meters
  final double radius;

  /// How far a steerable reserve can fly from [landAt] (meters): its forward speed times the time under it.
  /// 0 for a reserve that only drifts.
  final double reach;

  /// Forward speed of the reserve (m/s). 0 for one that only drifts.
  final double speed;

  /// In the lowest third of the run, where landing near the acro waypoint matters most
  final bool lowerThird;

  const ReserveLanding(
      {required this.throwHeight,
      required this.rate,
      required this.reserve,
      required this.throwAt,
      required this.landAt,
      required this.radius,
      this.reach = 0,
      this.speed = 0,
      required this.lowerThird});
}

class ReservePrediction {
  /// Throws from the current height down to the hard deck, for each reserve, highest first.
  final List<ReserveLanding> landings;

  /// Where to start the run, at the current height, so lower third throws land on the acro waypoint.
  final LatLng? startAt;

  /// Mean landing spot of the lower third throws
  final LatLng lowerThirdCenter;

  const ReservePrediction({required this.landings, required this.startAt, required this.lowerThirdCenter});

  List<ReserveLanding> get lowerThird => landings.where((l) => l.lowerThird).toList();

  /// Throw right now, for each reserve
  List<ReserveLanding> get throwNow => landings.where((l) => l.throwHeight == landings.first.throwHeight).toList();

  /// Throw at the hard deck, for each reserve
  List<ReserveLanding> get throwAtHardDeck =>
      landings.where((l) => l.throwHeight == landings.last.throwHeight).toList();
}

/// Where the reserve would land if thrown anywhere from now down to the hard deck.
///
/// The pilot drifts with the wind during the run at [acroRate], throws at some height, then drifts under the reserve
/// at its rate. Each landing spot is where the reserve lands hands off (pure drift). [reserveSpeeds] (m/s, same order
/// as [reserveRates]) are the forward speeds of steerable reserves: each spot also gets the reach the pilot could steer
/// to. [height] and [hardDeck] are meters above the ground, [windAt] takes meters above the ground. Null when the wind
/// isn't known.
ReservePrediction? predictReserveLandings(
    {required LatLng from,
    required double height,
    required double hardDeck,
    required double acroRate,
    required List<double> reserveRates,
    List<double> reserveSpeeds = const [],
    required WindAt windAt,
    LatLng? target}) {
  // Reserves in use: (index, rate)
  final rates = [
    for (int i = 0; i < reserveRates.length; i++)
      if (reserveRates[i] > 0) (i, reserveRates[i])
  ];
  if (rates.isEmpty || acroRate <= 0 || height <= 0) return null;

  final bottom = max(0.0, min(height, hardDeck));
  final steps = height > bottom ? reserveThrowSteps : 0;
  final lowerThirdTop = bottom + (height - bottom) / 3;

  final landings = <ReserveLanding>[];
  double sumEast = 0, sumNorth = 0;
  int count = 0;
  for (int i = 0; i <= steps; i++) {
    final throwHeight = steps == 0 ? height : height - (height - bottom) * i / steps;
    final run = drift(windAt, from: height, to: throwHeight, rate: acroRate);
    if (run == null) return null;
    final throwAt = offsetMeters(from, run.east, run.north);
    final lowerThird = steps == 0 || throwHeight <= lowerThirdTop + 1e-6;
    for (final (reserve, rate) in rates) {
      final under = drift(windAt, from: throwHeight, to: 0, rate: rate);
      if (under == null) return null;
      final east = run.east + under.east;
      final north = run.north + under.north;
      final driftDist =
          sqrt(run.east * run.east + run.north * run.north) + sqrt(under.east * under.east + under.north * under.north);
      final speed = reserve < reserveSpeeds.length ? max(0.0, reserveSpeeds[reserve]) : 0.0;
      landings.add(ReserveLanding(
          throwHeight: throwHeight,
          rate: rate,
          reserve: reserve,
          throwAt: throwAt,
          landAt: offsetMeters(from, east, north),
          radius: reserveSpotBase + reserveSpotGrowth * driftDist,
          reach: speed * throwHeight / rate,
          speed: speed,
          lowerThird: lowerThird));
      if (lowerThird) {
        sumEast += east;
        sumNorth += north;
        count++;
      }
    }
  }

  final meanEast = sumEast / count;
  final meanNorth = sumNorth / count;
  LatLng? startAt;
  if (target != null) startAt = offsetMeters(target, -meanEast, -meanNorth);
  return ReservePrediction(
      landings: landings, startAt: startAt, lowerThirdCenter: offsetMeters(from, meanEast, meanNorth));
}

/// Points around each spot's circle when outlining the steerable reach
const int _reachCirclePoints = 48;

/// Outline of everywhere a steerable reserve could land: each landing spot grown by its reach, wrapped in one convex
/// ring (closed: the last point repeats the first). Null when none of [landings] can be steered.
///
/// Convex is close enough: the reach grows with throw height, so the spots' circles make a cone with no deep dents.
List<LatLng>? reserveReachOutline(List<ReserveLanding> landings) {
  final steerable = landings.where((l) => l.reach > 0).toList();
  if (steerable.isEmpty) return null;
  final origin = steerable.first.landAt;
  final points = <(double, double)>[];
  for (final l in steerable) {
    final c = metersBetween(origin, l.landAt);
    final r = l.radius + l.reach;
    for (int i = 0; i < _reachCirclePoints; i++) {
      final a = 2 * pi * i / _reachCirclePoints;
      points.add((c.east + r * cos(a), c.north + r * sin(a)));
    }
  }
  // Convex hull, monotone chain
  points.sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
  double cross((double, double) o, (double, double) a, (double, double) b) =>
      (a.$1 - o.$1) * (b.$2 - o.$2) - (a.$2 - o.$2) * (b.$1 - o.$1);
  final hull = <(double, double)>[];
  for (final pass in [points, points.reversed.toList()]) {
    final start = hull.length;
    for (final p in pass) {
      while (hull.length >= start + 2 && cross(hull[hull.length - 2], hull.last, p) <= 0) {
        hull.removeLast();
      }
      hull.add(p);
    }
    hull.removeLast();
  }
  return [for (final p in hull) offsetMeters(origin, p.$1, p.$2), offsetMeters(origin, hull.first.$1, hull.first.$2)];
}

// --------------------------------------------------------------------------------------------
// Steerable reach over terrain
// --------------------------------------------------------------------------------------------

/// Throws solved over terrain for each steerable reserve, spread from now down to the hard deck
const int reserveTerrainThrows = 7;

/// Most cells per side of the combined reach grid
const int _reachMaxCells = 400;

/// One throw to solve over terrain: the ground around the throw point and the reserve's glide from it.
typedef ReserveReachJob = (GlideGrid, GlideRangeParams);

/// The reserve's glide from [l]'s throw point, flown at its forward speed through the wind at each altitude.
///
/// [groundRef] is the ground (meters MSL) that throw heights are measured from. [windAt] takes meters above it.
/// The glide ends where it meets the ground below, so higher ground ends it sooner and valleys let it go farther.
GlideRangeParams reserveGlideParams(ReserveLanding l, {required double groundRef, required WindAt windAt}) {
  final alt = groundRef + l.throwHeight;
  // Glides can end in valleys below the reference ground
  final profile = WindProfile.sample((a) => windAt(a - groundRef) ?? (east: 0.0, north: 0.0),
      bottom: groundRef - 500, top: alt + 15);
  final here = profile.at(alt);
  return GlideRangeParams(
      alt: alt,
      glideRatio: l.speed / l.rate,
      margin: 0,
      wind: GlideWind(
          airspeed: l.speed,
          windSpd: sqrt(here.east * here.east + here.north * here.north),
          windHdg: atan2(here.east, here.north)),
      windProfile: profile);
}

/// How far the grid for [l]'s throw should reach (meters): farthest it could go over flat ground, downwind, with room
/// for valleys.
double reserveGridRadius(ReserveLanding l, GlideRangeParams params) {
  final maxWind = max(params.wind?.windSpd ?? 0, params.windProfile?.maxSpeed ?? 0);
  final drift = metersBetween(l.throwAt, l.landAt);
  final reach = sqrt(drift.east * drift.east + drift.north * drift.north) + l.reach;
  return (max(reach, (l.speed + maxWind) * l.throwHeight / l.rate) * 1.4 + 2 * glideMinCellSize)
      .clamp(glideMinRadius, glideMaxRadius)
      .toDouble();
}

/// The throws of one steerable reserve to solve over terrain: up to [reserveTerrainThrows], always the first and last.
List<ReserveLanding> reserveTerrainThrowsOf(List<ReserveLanding> landings) {
  final steerable = landings.where((l) => l.speed > 0 && l.throwHeight > 0).toList();
  if (steerable.length <= reserveTerrainThrows) return steerable;
  return [
    for (int i = 0; i < reserveTerrainThrows; i++)
      steerable[(i * (steerable.length - 1) / (reserveTerrainThrows - 1)).round()]
  ];
}

class ReserveReach {
  /// Closed outlines of everywhere the reserve could be steered to (the last point repeats the first). More than one
  /// when terrain splits the area.
  final List<List<LatLng>> rings;

  /// Some glides were cut short because the ground isn't loaded yet, so the area is too small.
  final bool hasUnknown;

  const ReserveReach({required this.rings, required this.hasUnknown});
}

/// Solve each throw over its terrain and outline everywhere any of them reaches. Runs in the background.
ReserveReach solveReserveReach(List<ReserveReachJob> jobs) {
  final ranges = [for (final (grid, params) in jobs) solveGlideRange(grid, params)];
  if (ranges.isEmpty) return const ReserveReach(rings: [], hasUnknown: false);

  // One grid covering them all
  double south = double.infinity, north = -double.infinity, west = double.infinity, east = -double.infinity;
  double cellSize = double.infinity;
  for (final r in ranges) {
    final b = r.grid.bounds;
    south = min(south, b.south);
    north = max(north, b.north);
    west = min(west, b.west);
    east = max(east, b.east);
    cellSize = min(cellSize, r.grid.cellSize);
  }
  final origin = LatLng((south + north) / 2, (west + east) / 2);
  final span = metersBetween(LatLng(south, west), LatLng(north, east));
  final reach = max(span.east.abs(), span.north.abs()) / 2;
  cellSize = max(cellSize, 2 * reach / _reachMaxCells);
  final halfSize = max(1, (reach / cellSize).ceil());
  final n = 2 * halfSize + 1;
  final grid = GlideGrid(origin: origin, cellSize: cellSize, halfSize: halfSize, ground: Float32List(n * n));

  final inside = Uint8List(n * n);
  for (int row = 0; row < n; row++) {
    for (int col = 0; col < n; col++) {
      final center = grid.cellCenter(row, col);
      for (final range in ranges) {
        final g = range.grid;
        final m = metersBetween(g.origin, center);
        final r = g.halfSize - (m.north / g.cellSize).round();
        final c = g.halfSize + (m.east / g.cellSize).round();
        if (r >= 0 && c >= 0 && r < g.size && c < g.size && range.isReachable(r, c)) {
          inside[row * n + col] = 1;
          break;
        }
      }
    }
  }
  return ReserveReach(rings: outlineCells(grid, inside), hasUnknown: ranges.any((r) => r.hasUnknown));
}

/// Closed outlines around the cells of [grid] marked 1 in [inside] (marching squares through the cell centers).
List<List<LatLng>> outlineCells(GlideGrid grid, Uint8List inside) {
  final n = grid.size;
  // Padded by one outside cell on every side, so every outline closes. p, q are padded row and column.
  bool at(int p, int q) => p >= 1 && q >= 1 && p <= n && q <= n && inside[(p - 1) * n + (q - 1)] == 1;
  final w = n + 2;
  // Points sit halfway along the line between two cell centers: across (q to q+1) or down (p to p+1)
  int across(int p, int q) => (p * w + q) * 2;
  int down(int p, int q) => (p * w + q) * 2 + 1;

  final links = <int, List<int>>{};
  void link(int a, int b) {
    links.putIfAbsent(a, () => []).add(b);
    links.putIfAbsent(b, () => []).add(a);
  }

  for (int p = 0; p <= n; p++) {
    for (int q = 0; q <= n; q++) {
      final top = across(p, q), bottom = across(p + 1, q), left = down(p, q), right = down(p, q + 1);
      final c = (at(p, q) ? 8 : 0) | (at(p, q + 1) ? 4 : 0) | (at(p + 1, q + 1) ? 2 : 0) | (at(p + 1, q) ? 1 : 0);
      switch (c) {
        case 1 || 14:
          link(left, bottom);
        case 2 || 13:
          link(bottom, right);
        case 3 || 12:
          link(left, right);
        case 4 || 11:
          link(top, right);
        case 6 || 9:
          link(top, bottom);
        case 7 || 8:
          link(top, left);
        case 5:
          link(top, right);
          link(left, bottom);
        case 10:
          link(top, left);
          link(bottom, right);
      }
    }
  }

  LatLng pointOf(int id) {
    final cell = id ~/ 2;
    final p = cell ~/ w, q = cell % w;
    final isDown = id.isOdd;
    final row = p - 1 + (isDown ? 0.5 : 0.0);
    final col = q - 1 + (isDown ? 0.0 : 0.5);
    return offsetMeters(grid.origin, (col - grid.halfSize) * grid.cellSize, (grid.halfSize - row) * grid.cellSize);
  }

  final rings = <List<LatLng>>[];
  final seen = <int>{};
  for (final start in links.keys) {
    if (seen.contains(start)) continue;
    final ring = <LatLng>[];
    int? prev;
    int here = start;
    while (true) {
      seen.add(here);
      ring.add(pointOf(here));
      final next = links[here]!.firstWhere((x) => x != prev && !seen.contains(x), orElse: () => -1);
      if (next < 0) break;
      prev = here;
      here = next;
    }
    if (ring.length >= 3) rings.add([...ring, ring.first]);
  }
  return rings;
}

/// Cell size limits for the landing zone raster (meters)
const double _zoneMinCell = 5;
const int _zoneCellsPerRadius = 40;

/// Landing zone as a grid, drawn with the glide range's look.
///
/// Each landing spot is a disc. Consecutive spots of the same reserve are joined, so the zone is a continuous band.
GlideRange reserveZoneRange(List<ReserveLanding> landings) {
  assert(landings.isNotEmpty);
  // Center and reach of the zone
  double minLat = double.infinity, maxLat = -double.infinity, minLng = double.infinity, maxLng = -double.infinity;
  double maxRadius = 0;
  for (final l in landings) {
    minLat = min(minLat, l.landAt.latitude);
    maxLat = max(maxLat, l.landAt.latitude);
    minLng = min(minLng, l.landAt.longitude);
    maxLng = max(maxLng, l.landAt.longitude);
    maxRadius = max(maxRadius, l.radius);
  }
  final origin = LatLng((minLat + maxLat) / 2, (minLng + maxLng) / 2);
  double reach = 0;
  for (final l in landings) {
    final m = metersBetween(origin, l.landAt);
    reach = max(reach, sqrt(m.east * m.east + m.north * m.north) + l.radius);
  }
  reach = max(reach, maxRadius) * 1.05;
  final cellSize = max(_zoneMinCell, reach / _zoneCellsPerRadius);
  final halfSize = max(1, (reach / cellSize).ceil());
  final n = 2 * halfSize + 1;
  final grid = GlideGrid(origin: origin, cellSize: cellSize, halfSize: halfSize, ground: Float32List(n * n));

  final inside = Uint8List(n * n);

  /// Mark cells within the capsule from a to b (cell units), radius growing from ra to rb.
  void capsule(double ax, double ay, double ra, double bx, double by, double rb) {
    final r = max(ra, rb);
    final c0 = max(0, (min(ax, bx) - r).floor());
    final c1 = min(n - 1, (max(ax, bx) + r).ceil());
    final r0 = max(0, (min(ay, by) - r).floor());
    final r1 = min(n - 1, (max(ay, by) + r).ceil());
    final dx = bx - ax, dy = by - ay;
    final len2 = dx * dx + dy * dy;
    for (int row = r0; row <= r1; row++) {
      for (int col = c0; col <= c1; col++) {
        final t = len2 == 0 ? 0.0 : (((col - ax) * dx + (row - ay) * dy) / len2).clamp(0.0, 1.0);
        final px = ax + dx * t - col, py = ay + dy * t - row;
        final rr = ra + (rb - ra) * t;
        if (px * px + py * py <= rr * rr) inside[row * n + col] = 1;
      }
    }
  }

  (double, double) toCell(LatLng latlng) {
    final m = metersBetween(origin, latlng);
    return (halfSize + m.east / cellSize, halfSize - m.north / cellSize);
  }

  final byRate = <double, List<ReserveLanding>>{};
  for (final l in landings) {
    byRate.putIfAbsent(l.rate, () => []).add(l);
  }
  for (final spots in byRate.values) {
    for (int i = 0; i < spots.length; i++) {
      final (ax, ay) = toCell(spots[i].landAt);
      final ra = spots[i].radius / cellSize;
      if (i + 1 < spots.length) {
        final (bx, by) = toCell(spots[i + 1].landAt);
        capsule(ax, ay, ra, bx, by, spots[i + 1].radius / cellSize);
      } else {
        capsule(ax, ay, ra, ax, ay, ra);
      }
    }
  }

  final excess = Float32List(n * n);
  for (int i = 0; i < n * n; i++) {
    excess[i] = inside[i] == 1 ? 0 : double.nan;
  }
  return GlideRange(
      grid: grid,
      params: const GlideRangeParams(alt: 0, glideRatio: 1, margin: 0),
      excess: excess,
      unknown: Uint8List(n * n),
      touchesEdge: false,
      hasUnknown: false);
}

/// [zone] with every cell that falls inside [cut] removed. The grids don't need to line up.
GlideRange subtractZone(GlideRange zone, GlideRange cut) {
  final n = zone.grid.size;
  final excess = Float32List.fromList(zone.excess);
  final cutGrid = cut.grid;
  for (int row = 0; row < n; row++) {
    for (int col = 0; col < n; col++) {
      if (excess[row * n + col].isNaN) continue;
      final m = metersBetween(cutGrid.origin, zone.grid.cellCenter(row, col));
      final r = cutGrid.halfSize - (m.north / cutGrid.cellSize).round();
      final c = cutGrid.halfSize + (m.east / cutGrid.cellSize).round();
      if (r >= 0 && c >= 0 && r < cutGrid.size && c < cutGrid.size && cut.isReachable(r, c)) {
        excess[row * n + col] = double.nan;
      }
    }
  }
  return GlideRange(
      grid: zone.grid,
      params: zone.params,
      excess: excess,
      unknown: zone.unknown,
      touchesEdge: false,
      hasUnknown: false);
}
