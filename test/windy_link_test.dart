import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:xcnav/services/windy_link.dart';

void main() {
  group("windy link", () {
    test("point forecast on HRRR in the Basic view, with decimals on every number", () {
      expect(windyForecastUri(const LatLng(37.0776, -121.598)).toString(),
          "https://www.windy.com/37.078/-121.598/hrrrConus/table?hrrrConus,37.078,-121.598,10");
      expect(windyForecastUri(const LatLng(47, 8), model: "ecmwf", display: "meteogram").toString(),
          "https://www.windy.com/47.000/8.000/ecmwf/meteogram?ecmwf,47.000,8.000,10");
    });
  });
}
