import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:xcnav/models/geo.dart';

void main() {
  Position fix() => Position(
        latitude: 37,
        longitude: -122,
        timestamp: DateTime(2026, 11, 7, 10),
        accuracy: 3,
        altitude: 500,
        altitudeAccuracy: 0,
        heading: 0,
        headingAccuracy: 0,
        speed: 12,
        speedAccuracy: 0,
      );

  test("logs GPS altitude, pressure and sources, and reads them back", () {
    final geo = Geo.fromPosition(
        fix(), null, BarometerEvent(950.1234, DateTime(2026, 11, 7)), BarometerEvent(1013.25, DateTime(2026, 11, 7)))
      ..pressure = 950.1234
      ..baroExternal = true
      ..gpsExternal = false;
    final json = geo.toJson();
    expect(json["altGps"], 500);
    expect(json["baro"], 950.123);
    expect(json["baroExt"], 1);
    expect(json["gpsExt"], 0);

    final back = Geo.fromJson(json);
    expect(back.altGps, 500);
    expect(back.pressure, 950.123);
    expect(back.baroExternal, true);
    expect(back.gpsExternal, false);
  });

  test("older logs without the new fields still load", () {
    final back = Geo.fromJson({"lat": 37, "lng": -122, "alt": 321.5, "time": 1, "hdg": 0, "spd": 0});
    expect(back.altGps, 321.5);
    expect(back.pressure, isNull);
    expect(back.baroExternal, isNull);
  });
}
