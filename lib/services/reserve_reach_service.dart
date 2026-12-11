import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';
import 'package:xcnav/dem_service.dart';
import 'package:xcnav/models/acro.dart';
import 'package:xcnav/models/glide_range.dart';
import 'package:xcnav/models/wind_table.dart';

typedef ReserveReachSolver = Future<ReserveReach> Function(List<ReserveReachJob> jobs);

Future<ReserveReach> _solveInBackground(List<ReserveReachJob> jobs) => compute(solveReserveReach, jobs);

/// Where each steerable reserve could be steered to, over the terrain and through the wind table.
///
/// Fed by the map's reserve layer, so it only runs while acro mode shows it.
class ReserveReachService {
  /// Outlines per reserve index. A reserve is missing until its terrain is loaded: draw the flat ring instead.
  final ValueNotifier<Map<int, List<List<LatLng>>>> rings = ValueNotifier({});

  /// Never recompute more often than this.
  static const minInterval = Duration(seconds: 3);

  final GroundSampler sampler;
  final ReserveReachSolver solver;

  ReserveReachService({this.sampler = sampleDemAtZoom, this.solver = _solveInBackground});

  bool _busy = false;
  DateTime? _lastRun;

  /// Bumped on [clear] so a run that finishes afterward is dropped.
  int _generation = 0;

  void clear() {
    _generation++;
    _lastRun = null;
    if (rings.value.isNotEmpty) rings.value = {};
  }

  /// Recompute for [prediction]. [groundRef] (meters MSL) is what its throw heights are measured from; [windAt]
  /// takes meters above it.
  void update(ReservePrediction? prediction, {double? groundRef, WindAt? windAt}) {
    if (prediction == null || groundRef == null || windAt == null) {
      clear();
      return;
    }
    if (_busy) return;
    final now = clock.now();
    if (_lastRun != null && now.difference(_lastRun!) < minInterval) return;
    _lastRun = now;

    // Grids are sampled here: the ground tiles live on this isolate
    final jobs = <int, List<ReserveReachJob>>{};
    for (final reserve in prediction.landings.map((l) => l.reserve).toSet()) {
      final throws = reserveTerrainThrowsOf(prediction.landings.where((l) => l.reserve == reserve).toList());
      for (final l in throws) {
        final params = reserveGlideParams(l, groundRef: groundRef, windAt: windAt);
        jobs.putIfAbsent(reserve, () => []).add((GlideGrid.sample(l.throwAt, reserveGridRadius(l, params), sampler), params));
      }
    }
    if (jobs.isEmpty) {
      clear();
      return;
    }

    _busy = true;
    _run(jobs).whenComplete(() => _busy = false);
  }

  Future<void> _run(Map<int, List<ReserveReachJob>> jobs) async {
    final generation = _generation;
    try {
      final result = <int, List<List<LatLng>>>{};
      for (final MapEntry(key: reserve, value: list) in jobs.entries) {
        final reach = await solver(list);
        // Unloaded ground cuts glides short: wait for it rather than show too small an area
        if (!reach.hasUnknown && reach.rings.isNotEmpty) result[reserve] = reach.rings;
      }
      if (generation == _generation) rings.value = result;
    } catch (err, trace) {
      debugPrint("Reserve reach failed: $err\n$trace");
    }
  }
}

final reserveReachService = ReserveReachService();
