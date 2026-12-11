import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:xcnav/models/waypoint.dart';

/// Windy's forecast for a point: the map centred there with the point's forecast open, on the HRRR model by default
/// (3 km, hourly updates; it only covers North America).
///
/// Windy's web app reads the forecast pane from the path: `/lat/lon/model/display`, where display is one of table
/// (Windy's "Basic" view), meteogram, airgram, waves, wind or airq. The query sets the map: model, centre and zoom.
/// Windy wants a decimal part on every number, so they're always written with 3 decimals.
Uri windyForecastUri(LatLng point, {int zoom = 10, String model = "hrrrConus", String display = "table"}) {
  final lat = point.latitude.toStringAsFixed(3);
  final lng = point.longitude.toStringAsFixed(3);
  return Uri.parse("https://www.windy.com/$lat/$lng/$model/$display?$model,$lat,$lng,$zoom");
}

/// Opens Windy's forecast for a waypoint (a path uses its first point), in the Windy app if it's installed.
Future<bool> openWindyForecast(Waypoint waypoint) =>
    launchUrl(windyForecastUri(waypoint.latlng.first), mode: LaunchMode.externalApplication);
