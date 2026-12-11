import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:xcnav/models/waypoint.dart';
import 'package:xcnav/views/map/waypoint_tap.dart';

void main() {
  group("waypoint tap", () {
    test("distance to a pin standing on its point", () {
      const point = Offset(100, 200);
      expect(distanceToPin(const Offset(100, 180), point), 0); // on the pin
      expect(distanceToPin(const Offset(100, 210), point), 10); // below the tip
      expect(distanceToPin(const Offset(100, 200 - waypointPinHeight - 5), point), 5); // above the top
      expect(distanceToPin(const Offset(130, 190), point), 30); // beside it
    });

    test("picks the nearest pin within reach", () {
      final a = Waypoint(name: "a", latlngs: [const LatLng(0, 0)]);
      final b = Waypoint(name: "b", latlngs: [const LatLng(0, 1)]);
      final path = Waypoint(name: "path", latlngs: [const LatLng(0, 0), const LatLng(0, 1)]);
      // 1 degree of longitude = 100 px across the screen
      Offset toScreen(LatLng p) => Offset(p.longitude * 100, 300);
      expect(waypointNearTap([path, a, b], const Offset(30, 290), toScreen, radius: 50), a.id);
      expect(waypointNearTap([path, a, b], const Offset(70, 290), toScreen, radius: 50), b.id);
      expect(waypointNearTap([path, a, b], const Offset(50, 400), toScreen, radius: 50), isNull);
      expect(8 * pixelsPerMm, closeTo(50.4, 0.1));
    });
  });
}
