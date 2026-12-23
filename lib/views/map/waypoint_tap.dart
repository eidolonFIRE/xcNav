// A tap near a waypoint pin picks it, so it's easy with gloves even inside an airspace.
import 'dart:math';
import 'dart:ui';

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:xcnav/models/waypoint.dart';

/// Nominal logical pixels per millimeter of screen. Flutter's logical pixel is nominally 1/160 inch,
/// but real screens differ by a fair bit, so treat millimeters here as approximate.
const double pixelsPerMm = 160 / 25.4;

/// Height of a waypoint pin on the map, in logical pixels. The pin stands on its point.
const double waypointPinHeight = 60 * 0.8;

/// Width of a waypoint pin on the map, in logical pixels.
const double waypointPinWidth = 40 * 0.8;

/// How close a tap must be to a waypoint pin to pick it, in nominal millimeters of screen.
const double waypointTapRadiusMm = 8.0;

/// How far a [tap] is from the edge of a pin standing on [point], in screen pixels. Both are screen offsets.
double distanceToPin(Offset tap, Offset point,
    {double pinHeight = waypointPinHeight, double pinWidth = waypointPinWidth}) {
  final top = point.dy - pinHeight;
  final dy = tap.dy < top
      ? top - tap.dy
      : tap.dy > point.dy
          ? tap.dy - point.dy
          : 0.0;
  final dx = max(0.0, (tap.dx - point.dx).abs() - pinWidth / 2);
  return Offset(dx, dy).distance;
}

/// Whether any of a pin standing on [point] is inside [viewport].
bool pinVisible(Offset point, Rect viewport) => viewport.overlaps(Rect.fromLTRB(
    point.dx - waypointPinWidth / 2, point.dy - waypointPinHeight, point.dx + waypointPinWidth / 2, point.dy));

/// The id of the single-point waypoint whose pin is nearest [tap], if one is within [radius] pixels.
///
/// [toScreen] gives each candidate screen position of a point (one per world copy).
/// Only pins with some part inside [viewport] count, when given.
String? waypointNearTap(Iterable<Waypoint> waypoints, Offset tap, Iterable<Offset> Function(LatLng) toScreen,
    {required double radius, Rect? viewport}) {
  String? best;
  double bestDist = radius;
  for (final wp in waypoints) {
    if (wp.latlng.length != 1) continue;
    for (final point in toScreen(wp.latlng.first)) {
      if (viewport != null && !pinVisible(point, viewport)) continue;
      final dist = distanceToPin(tap, point);
      if (dist <= bestDist) {
        best = wp.id;
        bestDist = dist;
      }
    }
  }
  return best;
}

/// [waypointNearTap] on the map. [tap] is the tap's offset within the map widget.
///
/// Each waypoint is also checked one world west and east, so it works across the antimeridian.
String? waypointNearMapTap(Iterable<Waypoint> waypoints, Offset tap, MapCamera camera) {
  final worldShift =
      camera.latLngToScreenOffset(const LatLng(0, 180)) - camera.latLngToScreenOffset(const LatLng(0, -180));
  Iterable<Offset> toScreen(LatLng latlng) {
    final point = camera.latLngToScreenOffset(latlng);
    return [point, point - worldShift, point + worldShift];
  }

  return waypointNearTap(waypoints, tap, toScreen,
      radius: waypointTapRadiusMm * pixelsPerMm, viewport: Offset.zero & camera.nonRotatedSize);
}
