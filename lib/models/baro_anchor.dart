import 'dart:math';
import 'dart:typed_data';

import 'package:xcnav/models/geo.dart';

/// Ties the barometer's reference (sea level) pressure to GPS altitude.
///
/// The barometer tracks altitude changes instantly, but its reference drifts with the weather, and its altitude scale
/// is off by a few percent when the air isn't a standard day. GPS altitude is right on average, but noisy, and can lag
/// several seconds behind in hard maneuvers. So the barometer gives the altitude and GPS corrects the reference:
/// - On the ground, the reference is the median of what the last [groundSamples] GPS fixes imply. One bad fix
///   can't set it, and walking or driving uphill doesn't skew it.
/// - In flight it follows GPS with a [timeConstant] of about 10 s (10% per 1 s fix). That keeps up with the barometer's
///   scale error through climbs and changing air masses.
/// - It doesn't follow at all while maneuvering (the caller decides, see [onFlight]), so a lagging GPS altitude in a
///   spiral or acro can't pull the barometer with it.
class BaroAnchor {
  final Duration timeConstant;

  /// How many ground fixes the median covers. GPS fixes come about once a second, so 60 is about a minute.
  final int groundSamples;

  /// Reference (ambient) pressure, hPa. Null until the first fix.
  double? ambient;

  int? _lastTime;

  /// Ring buffer of the implied ambient (hPa) of recent ground fixes
  final Float64List _ground;

  /// Scratch space to sort a copy of [_ground] for the median
  final Float64List _sorted;
  int _groundNext = 0;
  int _groundCount = 0;

  BaroAnchor({
    this.timeConstant = const Duration(milliseconds: 9500),
    this.groundSamples = 60,
  })  : _ground = Float64List(groundSamples),
        _sorted = Float64List(groundSamples);

  /// A GPS fix while on the ground.
  void onGround(int time, double gpsAlt, double pressure) {
    final implied = ambientFromAlt(gpsAlt, pressure);
    if (!implied.isFinite) return;
    _ground[_groundNext] = implied;
    _groundNext = (_groundNext + 1) % groundSamples;
    if (_groundCount < groundSamples) _groundCount++;
    final values = Float64List.sublistView(_sorted, 0, _groundCount)
      ..setRange(0, _groundCount, _ground)
      ..sort();
    ambient = values[_groundCount ~/ 2];
    _lastTime = time;
  }

  /// A GPS fix in flight. While [maneuvering], GPS altitude is least trustworthy, so the reference stays where it is.
  void onFlight(int time, double gpsAlt, double pressure, {required bool maneuvering}) {
    final implied = ambientFromAlt(gpsAlt, pressure);
    final last = _lastTime;
    _lastTime = time;
    _groundCount = 0;
    _groundNext = 0;
    final current = ambient;
    if (!implied.isFinite) return;
    if (current == null || last == null) {
      ambient = implied;
      return;
    }
    if (maneuvering) return;
    final dt = (time - last).clamp(0, 10000);
    final k = 1 - exp(-dt / timeConstant.inMilliseconds);
    ambient = current + (implied - current) * k;
  }
}
