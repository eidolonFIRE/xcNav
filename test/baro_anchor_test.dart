import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:xcnav/models/baro_anchor.dart';
import 'package:xcnav/models/geo.dart';

const double pressure = 950; // hPa, roughly 540 m on a standard day

/// Altitude the barometer shows at [p] with the anchor's reference
double baroAlt(BaroAnchor anchor, double p) => altFromBaro(p, anchor.ambient);

void main() {
  group("BaroAnchor on the ground", () {
    test("snaps to the GPS altitude", () {
      final anchor = BaroAnchor();
      anchor.onGround(0, 100, pressure);
      expect(baroAlt(anchor, pressure), closeTo(100, 0.01));
      anchor.onGround(1000, 120, pressure);
      expect(baroAlt(anchor, pressure), closeTo(120, 0.01));
    });
  });

  group("BaroAnchor in flight", () {
    BaroAnchor calibrated() {
      final anchor = BaroAnchor();
      for (int i = 0; i < 60; i++) {
        anchor.onGround(i * 1000, 100, pressure);
      }
      return anchor;
    }

    test("follows GPS with about a 10 s time constant (10% per 1 s fix)", () {
      final anchor = calibrated();
      anchor.onFlight(60000, 200, pressure, maneuvering: false);
      expect(baroAlt(anchor, pressure), closeTo(110, 0.5));
      for (int i = 61; i < 90; i++) {
        anchor.onFlight(i * 1000, 200, pressure, maneuvering: false);
      }
      expect(baroAlt(anchor, pressure), greaterThan(190));
    });

    test("keeps up with a barometer scale error through a climb", () {
      final anchor = calibrated();
      final rng = Random(1);
      // Climb 5 m/s for 10 min; the barometer reads 3% short of GPS (warm air), GPS has a few meters of noise
      double worst = 0;
      for (int i = 1; i <= 600; i++) {
        final gps = 100.0 + 5 * i;
        final baroTrueAlt = 100.0 + 5 * i * 0.97;
        final p = ambientToPressure(baroTrueAlt);
        anchor.onFlight(60000 + i * 1000, gps + (rng.nextDouble() - 0.5) * 6, p, maneuvering: false);
        if (i > 60) worst = max(worst, (baroAlt(anchor, p) - gps).abs());
      }
      expect(worst, lessThan(8));
    });

    test("doesn't follow GPS while maneuvering", () {
      final anchor = calibrated();
      for (int i = 60; i < 100; i++) {
        anchor.onFlight(i * 1000, 400, pressure, maneuvering: true);
      }
      expect(baroAlt(anchor, pressure), closeTo(100, 0.01));
    });

    test("first fix in the air sets it even while maneuvering", () {
      final anchor = BaroAnchor();
      anchor.onFlight(0, 800, pressure, maneuvering: true);
      expect(baroAlt(anchor, pressure), closeTo(800, 0.01));
    });
  });
}

/// Pressure (hPa) at [alt] meters with a standard-day reference
double ambientToPressure(double alt) => 1013.25 * pow(1 - alt * meters2FeetLocal / 145366.45, 1 / 0.190284);

const double meters2FeetLocal = 3.28084;
