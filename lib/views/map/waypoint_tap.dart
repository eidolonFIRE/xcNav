// A tap near a waypoint pin picks it, so it's easy with gloves even inside an airspace.
import 'dart:ui';

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:xcnav/models/waypoint.dart';

/// Logical pixels per millimeter of screen (Flutter's logical pixel is 1/160 inch).
const double pixelsPerMm = 160 / 25.4;

/// Height of a waypoint pin on the map, in logical pixels. The pin stands on its point.
const double waypointPinHeight = 60 * 0.8;

/// How far a [tap] is from a pin standing on [point], in screen pixels. Both are screen offsets.
double distanceToPin(Offset tap, Offset point, {double pinHeight = waypointPinHeight}) {
  final top = point.dy - pinHeight;
  final dy = tap.dy < top
      ? top - tap.dy
      : tap.dy > point.dy
          ? tap.dy - point.dy
          : 0.0;
  return Offset(tap.dx - point.dx, dy).distance;
}

/// The id of the single-point waypoint whose pin is nearest [tap], if one is within [radius] pixels.
String? waypointNearTap(Iterable<Waypoint> waypoints, Offset tap, Offset Function(LatLng) toScreen,
    {required double radius}) {
  String? best;
  double bestDist = radius;
  for (final wp in waypoints) {
    if (wp.latlng.length != 1) continue;
    final dist = distanceToPin(tap, toScreen(wp.latlng.first));
    if (dist <= bestDist) {
      best = wp.id;
      bestDist = dist;
    }
  }
  return best;
}

/// How close a tap must be to a waypoint pin to pick it, in millimeters of screen.
const double waypointTapRadiusMm = 8.0;

/// [waypointNearTap] on the map, with the radius from [radiusMm] millimeters.
String? waypointNearMapTap(Iterable<Waypoint> waypoints, LatLng tap, MapCamera camera,
        {double radiusMm = waypointTapRadiusMm}) =>
    radiusMm <= 0
        ? null
        : waypointNearTap(waypoints, camera.latLngToScreenOffset(tap), camera.latLngToScreenOffset,
            radius: radiusMm * pixelsPerMm);
