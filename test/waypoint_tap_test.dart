import 'dart:ui';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:xcnav/models/waypoint.dart';
import 'package:xcnav/views/map/waypoint_tap.dart';

void main() {
  group("waypoint tap", () {
    const halfWidth = waypointPinWidth / 2;
    final reach = waypointTapRadiusMm * pixelsPerMm;

    MapCamera makeCamera({LatLng center = const LatLng(0, 0), double rotation = 0}) => MapCamera(
        crs: const Epsg3857(), center: center, zoom: 10, rotation: rotation, nonRotatedSize: const Size(400, 800));

    test("distance to the edge of a pin standing on its point", () {
      const point = Offset(100, 200);
      expect(distanceToPin(const Offset(100, 180), point), 0); // on the pin
      expect(distanceToPin(const Offset(100 + halfWidth - 1, 180), point), 0); // on the pin, near its side
      expect(distanceToPin(const Offset(100, 210), point), 10); // below the tip
      expect(distanceToPin(const Offset(100, 200 - waypointPinHeight - 5), point), 5); // above the top
      expect(distanceToPin(const Offset(100 + halfWidth + 30, 190), point), 30); // beside it
      expect(distanceToPin(const Offset(100 - halfWidth - 30, 190), point), 30); // other side
    });

    test("picks the nearest pin within reach", () {
      final a = Waypoint(name: "a", latlngs: [const LatLng(0, 0)]);
      final b = Waypoint(name: "b", latlngs: [const LatLng(0, 1)]);
      final path = Waypoint(name: "path", latlngs: [const LatLng(0, 0), const LatLng(0, 1)]);
      // 1 degree of longitude = 200 px across the screen
      Iterable<Offset> toScreen(LatLng p) => [Offset(p.longitude * 200, 300)];
      expect(waypointNearTap([path, a, b], const Offset(60, 290), toScreen, radius: 50), a.id);
      expect(waypointNearTap([path, a, b], const Offset(140, 290), toScreen, radius: 50), b.id);
      expect(waypointNearTap([path, a, b], const Offset(100, 400), toScreen, radius: 50), isNull);
      expect(reach, closeTo(50.4, 0.1));
    });

    test("pins fully outside the viewport are not picked", () {
      final wp = Waypoint(name: "a", latlngs: [const LatLng(0, 0)]);
      const viewport = Rect.fromLTWH(0, 0, 400, 800);
      Iterable<Offset> at(Offset point) => [point];
      // Pin spans y -58..-10: none of it shows
      expect(
          waypointNearTap([wp], const Offset(200, 20), (_) => at(const Offset(200, -10)),
              radius: 50, viewport: viewport),
          isNull);
      // Pin spans y -18..30: its foot shows
      expect(
          waypointNearTap([wp], const Offset(200, 60), (_) => at(const Offset(200, 30)),
              radius: 50, viewport: viewport),
          wp.id);
    });

    test("on a real map camera", () {
      final camera = makeCamera();
      final wp = Waypoint(name: "a", latlngs: [const LatLng(0, 0)]);
      final point = camera.latLngToScreenOffset(wp.latlng.first);
      expect(point.dx, closeTo(200, 0.01));
      expect(point.dy, closeTo(400, 0.01));
      expect(waypointNearMapTap([wp], point + Offset(halfWidth + reach - 1, -10), camera), wp.id);
      expect(waypointNearMapTap([wp], point + Offset(halfWidth + reach + 1, -10), camera), isNull);
    });

    test("on a rotated map the pin still stands up on screen", () {
      final camera = makeCamera(rotation: 90);
      final wp = Waypoint(name: "a", latlngs: [const LatLng(0.01, 0.01)]);
      final point = camera.latLngToScreenOffset(wp.latlng.first);
      final tap = point + const Offset(0, 20); // below the tip
      // The tap's screen offset round-trips through the map's own tap-to-LatLng
      final roundTrip = camera.latLngToScreenOffset(camera.offsetToCrs(tap));
      expect(roundTrip.dx, closeTo(tap.dx, 0.5));
      expect(roundTrip.dy, closeTo(tap.dy, 0.5));
      expect(waypointNearMapTap([wp], tap, camera), wp.id);
      expect(waypointNearMapTap([wp], point + Offset(0, reach + 1), camera), isNull);
    });

    test("works across the antimeridian", () {
      // Camera just west of the antimeridian's far side, waypoint just east of it
      final camera = makeCamera(center: const LatLng(0, -179.999));
      final wp = Waypoint(name: "a", latlngs: [const LatLng(0, 179.999)]);
      expect(waypointNearMapTap([wp], const Offset(200, 390), camera), wp.id);
    });
  });
}
