import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:xcnav/models/geo.dart';

void main() {
  test("heading from the GPS is wrapped to -pi..pi", () {
    final fix = Position(
      latitude: 37,
      longitude: -122,
      timestamp: DateTime(2026, 11, 7, 10),
      accuracy: 3,
      altitude: 500,
      altitudeAccuracy: 0,
      heading: 342,
      headingAccuracy: 0,
      speed: 12,
      speedAccuracy: 0,
    );
    final geo = Geo.fromPosition(fix, null, null, null);
    expect(geo.hdg, closeTo(-18 * pi / 180, 0.001));
    expect(wrapPi(5.97), closeTo(5.97 - 2 * pi, 1e-9));
    expect(wrapPi(-3.5), closeTo(-3.5 + 2 * pi, 1e-9));
  });
}
