import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/models/vario_smoother.dart';
import 'package:xcnav/providers/my_telemetry.dart';
import 'package:xcnav/settings_service.dart';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // MyTelemetry starts the IMU on takeoff; stub the sensors plugin.
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in [
      "dev.fluttercommunity.plus/sensors/method",
      "dev.fluttercommunity.plus/sensors/accelerometer",
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(channel), (_) async => null);
    }
    SharedPreferences.setMockInitialValues({
      "profile.name": "Mr Test",
      "profile.id": "1234",
      "profile.secretID": "1234abcd",
    });
    settingsMgr = SettingsMgr(await SharedPreferences.getInstance());
    settingsMgr.forceGpsAltitude.value = true;
  });

  test("smokes", () {
    final telemetry = MyTelemetry();
    final position = Position(
      longitude: 0,
      latitude: 0,
      timestamp: DateTime.now(),
      accuracy: 1,
      altitude: 1000,
      altitudeAccuracy: 1,
      headingAccuracy: 1,
      heading: 0,
      speed: 0,
      speedAccuracy: 0,
    );
    telemetry.updateGeo(position);
  });

  test("gps fix strength", () {
    final now = DateTime(2026, 1, 1, 12);
    withClock(Clock.fixed(now), () {
      expect(GpsFixQuality(accuracy: 4, time: now).strength, GpsStrength.good);
      expect(GpsFixQuality(accuracy: 20, time: now).strength, GpsStrength.fair);
      expect(GpsFixQuality(accuracy: 80, time: now).strength, GpsStrength.poor);
      expect(GpsFixQuality(accuracy: 4, time: now.subtract(const Duration(seconds: 11))).strength, GpsStrength.none);
    });
  });

  test("updateGeo records gps fix", () {
    final telemetry = MyTelemetry();
    expect(telemetry.gpsFix.value, isNull);
    telemetry.updateGeo(Position(
      longitude: 0,
      latitude: 0,
      timestamp: DateTime.now(),
      accuracy: 7,
      altitude: 1000,
      altitudeAccuracy: 1,
      headingAccuracy: 1,
      heading: 0,
      speed: 0,
      speedAccuracy: 0,
    ));
    expect(telemetry.gpsFix.value?.accuracy, 7);
    expect(telemetry.gpsFix.value?.strength, GpsStrength.good);
  });

  test("IMU only runs in flight", () {
    final telemetry = MyTelemetry();
    expect(telemetry.listenIMU, isNull);
    telemetry.updateGeo(Position(
      longitude: 0,
      latitude: 0,
      timestamp: DateTime.now(),
      accuracy: 1,
      altitude: 1000,
      altitudeAccuracy: 1,
      headingAccuracy: 1,
      heading: 0,
      speed: 0,
      speedAccuracy: 0,
    ));
    expect(telemetry.listenIMU, isNull);

    telemetry.startFlight();
    expect(telemetry.listenIMU, isNotNull);

    telemetry.stopFlight(bypassRecording: true);
    expect(telemetry.listenIMU, isNull);
  });

  test("external vario is used in place of pressure", () {
    final start = DateTime(2026, 11, 7, 10);
    final telemetry = MyTelemetry();
    settingsMgr.forceGpsAltitude.value = false;
    addTearDown(() => settingsMgr.forceGpsAltitude.value = true);
    settingsMgr.varioSmoothing.value = VarioSmoothing.fast;
    addTearDown(() => settingsMgr.varioSmoothing.value = VarioSmoothing.medium);

    void at(int ms, double vario) => withClock(Clock.fixed(start.add(Duration(milliseconds: ms))),
        () => telemetry.handleExternalBaro(1013.25, vario: vario));

    at(0, 1.5);
    withClock(Clock.fixed(start), () => expect(telemetry.externalBaroActive, true));
    at(500, 1.5);
    expect(telemetry.varioSmooth.value, 1.5);
    at(2000, -0.4);
    expect(telemetry.varioSmooth.value, -0.4);
  });

  test("vario is smoothed over the chosen window, whatever the sample rate", () {
    final start = DateTime(2026, 11, 7, 10);
    final telemetry = MyTelemetry();
    settingsMgr.forceGpsAltitude.value = false;
    addTearDown(() => settingsMgr.forceGpsAltitude.value = true);
    settingsMgr.varioSmoothing.value = VarioSmoothing.medium;

    void at(int ms, double vario) => withClock(Clock.fixed(start.add(Duration(milliseconds: ms))),
        () => telemetry.handleExternalBaro(1013.25, vario: vario));

    at(0, 0);
    // 10 hz: 3 s of 0 m/s then 1 s of 4 m/s, over the 4 s window
    for (int t = 100; t <= 3000; t += 100) {
      at(t, 0);
    }
    for (int t = 3100; t <= 4000; t += 100) {
      at(t, 4);
    }
    expect(telemetry.varioSmooth.value, closeTo(1.0, 1e-9));

    settingsMgr.varioSmoothing.value = VarioSmoothing.fast;
    addTearDown(() => settingsMgr.varioSmoothing.value = VarioSmoothing.medium);
    at(4100, 4);
    expect(telemetry.varioSmooth.value, closeTo(4.0, 1e-9));
  });

  test("speed and heading aren't derived across a GPS source switch", () {
    final telemetry = MyTelemetry();
    final t0 = DateTime(2026, 11, 7, 10);
    Position fix(double lat, DateTime time, {double speed = 12, double heading = 90}) => Position(
          longitude: -122,
          latitude: lat,
          timestamp: time,
          accuracy: 3,
          altitude: 500,
          altitudeAccuracy: 1,
          headingAccuracy: 1,
          heading: heading,
          speed: speed,
          speedAccuracy: 0,
        );
    telemetry.updateGeo(fix(37, t0));
    telemetry.updateGeo(fix(37.0001, t0.add(const Duration(seconds: 1))));
    expect(telemetry.geo!.spd, closeTo(11.1, 0.2));

    // External fix a few meters off the phone's track: reported speed and heading are used, not derived from the step
    telemetry.updateGeo(fix(37.00025, t0.add(const Duration(seconds: 2)), speed: 12.5, heading: 90), external: true);
    expect(telemetry.geo!.spd, 12.5);
    expect(telemetry.geo!.hdg, closeTo(90 * 3.14159265 / 180, 0.001));
  });

  test("switch to a 10 Hz external GPS re-stamped before the phone's last fix", () {
    final telemetry = MyTelemetry();
    final t0 = DateTime(2026, 11, 7, 10);
    // 12 m/s north, [offset] meters ahead of the phone's track
    Position fix(double secs, {double offset = 0}) => Position(
          longitude: -122,
          latitude: 37 + (12 * secs + offset) / 111195,
          timestamp: t0.add(Duration(milliseconds: (secs * 1000).round())),
          accuracy: 3,
          altitude: 500,
          altitudeAccuracy: 1,
          headingAccuracy: 1,
          heading: 0,
          speed: 12,
          speedAccuracy: 0,
        );
    for (final secs in [0.0, 3.0, 6.0]) {
      expect(telemetry.updateGeo(fix(secs)), true);
    }

    // External fixes arrive from 6.3 s, stamped 0.9 s earlier. Those older than the phone's last fix are dropped, the
    // first after it is taken right away.
    final accepted = [
      for (int i = 0; i < 10; i++) telemetry.updateGeo(fix(5.4 + i * 0.1, offset: 4), external: true),
    ];
    expect(accepted, [false, false, false, false, false, false, false, true, true, true]);
    final times = telemetry.recordGeo.map((e) => e.time).toList();
    for (int i = 1; i < times.length; i++) {
      expect(times[i], greaterThan(times[i - 1]));
    }
  });

  test("barometer anchor pauses at 1.5 g until 10 s below it", () {
    final now = DateTime(2026, 11, 7, 10);
    final telemetry = MyTelemetry();
    withClock(Clock.fixed(now), () {
      telemetry.addGForce(now.subtract(const Duration(seconds: 20)).millisecondsSinceEpoch, 1.1);
      expect(telemetry.anchorPaused, false);
      telemetry.addGForce(now.subtract(const Duration(seconds: 9)).millisecondsSinceEpoch, 1.6);
      telemetry.addGForce(now.subtract(const Duration(seconds: 2)).millisecondsSinceEpoch, 1.0);
      expect(telemetry.anchorPaused, true);
    });
    withClock(Clock.fixed(now.add(const Duration(seconds: 2))), () {
      expect(telemetry.anchorPaused, false);
    });
  });
}
