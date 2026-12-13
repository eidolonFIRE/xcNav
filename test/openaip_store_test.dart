// ObjectBox tests need the native library. On desktop, get it with ObjectBox's install script:
//   bash <(curl -s https://raw.githubusercontent.com/objectbox/objectbox-dart/main/install.sh)
// or put `objectbox.dll` / `libobjectbox.so` / `libobjectbox.dylib` (objectbox-c 4.3.1) into `lib/`.
// Without it, the ObjectBox group is skipped.

import 'dart:io';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/models/airport_info.dart';
import 'package:xcnav/models/airspace.dart';
import 'package:xcnav/services/openaip_service.dart';
import 'package:xcnav/services/openaip_store.dart';

import 'openaip_fake.dart';

const bayArea = LatLng(37.5, -122.0);
const reno = LatLng(39.5, -119.8);

Airspace square(String id, LatLng center, {double size = 0.1, String? name}) => Airspace(
        id: id,
        name: name ?? id,
        type: 4,
        icaoClass: 3,
        lower: const AltLimit(0, AltLimitUnit.feet, AltLimitDatum.gnd),
        upper: const AltLimit(2500, AltLimitUnit.feet, AltLimitDatum.msl),
        points: [
          LatLng(center.latitude - size, center.longitude - size),
          LatLng(center.latitude - size, center.longitude + size),
          LatLng(center.latitude + size, center.longitude + size),
          LatLng(center.latitude + size, center.longitude - size),
        ]);

AirportInfo airport(String id, LatLng latlng, {String name = "AIRPORT"}) => AirportInfo(
    id: id,
    name: name,
    code: id.toUpperCase(),
    type: 2,
    latlng: latlng,
    elevation: 12,
    private: true,
    frequencies: const [AirportFrequency(value: "122.800", type: 4, name: "CTAF", primary: true)]);

final everywhere = LatLngBoundsSimple.around(const LatLng(38, -121), 1000000);

void storeTests(String name, Future<OpenAipStore> Function() makeStore) {
  group(name, () {
    late OpenAipStore store;
    final t0 = DateTime(2026, 1, 1);

    setUp(() async => store = await makeStore());
    tearDown(() => store.close());

    test("round trips airspaces and airports", () {
      store.putDownload(
          center: bayArea,
          radius: 150000,
          downloadedAt: t0,
          airspaces: [square("a1", bayArea, name: "PALO ALTO CLASS D")],
          airports: [airport("kpao", bayArea, name: "PALO ALTO")]);

      final a = store.airspacesIn(everywhere).single;
      expect(a.id, "a1");
      expect(a.name, "PALO ALTO CLASS D");
      expect(a.type, 4);
      expect(a.icaoClass, 3);
      expect(a.lower.toString(), "GND");
      expect(a.upper.toString(), "2500ft MSL");
      expect(a.points, square("a1", bayArea).points);

      final p = store.airportsIn(everywhere).single;
      expect(p.code, "KPAO");
      expect(p.name, "PALO ALTO");
      expect(p.latlng, bayArea);
      expect(p.elevation, 12);
      expect(p.private, isTrue);
      expect(p.frequencies.single.value, "122.800");
      expect(p.frequencies.single.typeName, "CTAF");
    });

    test("queries by area", () {
      store.putDownload(
          center: bayArea,
          radius: 150000,
          downloadedAt: t0,
          airspaces: [square("bay", bayArea), square("reno", reno)],
          airports: [airport("bay", bayArea), airport("reno", reno)]);

      final nearBay = LatLngBoundsSimple.around(bayArea, 50000);
      expect(store.airspacesIn(nearBay).map((e) => e.id), ["bay"]);
      expect(store.airportsIn(nearBay).map((e) => e.id), ["bay"]);
      // overlapping, but not containing
      expect(store.airspacesIn(LatLngBoundsSimple(37.65, 37.55, -121.95, -122.05)).map((e) => e.id), ["bay"]);
    });

    test("finds recent areas near a point", () {
      store.putDownload(center: bayArea, radius: 150000, downloadedAt: t0, airspaces: [], airports: []);

      expect(store.areaNear(bayArea, 75000, t0), isNotNull);
      expect(store.areaNear(const LatLng(37.6, -122.1), 75000, t0), isNotNull);
      expect(store.areaNear(reno, 75000, t0), isNull);
      expect(store.areaNear(bayArea, 75000, t0.add(const Duration(days: 1))), isNull);
    });

    test("grows with new areas", () {
      store.putDownload(
          center: bayArea,
          radius: 150000,
          downloadedAt: t0,
          airspaces: [square("bay", bayArea)],
          airports: [airport("bay", bayArea)]);
      store.putDownload(
          center: reno,
          radius: 150000,
          downloadedAt: t0.add(const Duration(days: 1)),
          airspaces: [square("reno", reno)],
          airports: [airport("reno", reno)]);

      expect(store.areaCount, 2);
      expect(store.airspacesIn(everywhere).map((e) => e.id).toSet(), {"bay", "reno"});
      expect(store.airportsIn(everywhere).map((e) => e.id).toSet(), {"bay", "reno"});
      expect(store.areaNear(bayArea, 75000, t0), isNotNull);
      expect(store.areaNear(reno, 75000, t0), isNotNull);
    });

    test("re-download replaces, removes deleted items, and keeps items outside", () {
      store.putDownload(
          center: bayArea,
          radius: 150000,
          downloadedAt: t0,
          airspaces: [square("keep", bayArea, name: "OLD NAME"), square("deleted", bayArea), square("reno", reno)],
          airports: [airport("keep", bayArea), airport("deleted", bayArea), airport("reno", reno)]);

      store.putDownload(
          center: bayArea,
          radius: 150000,
          downloadedAt: t0.add(const Duration(days: 31)),
          airspaces: [square("keep", bayArea, name: "NEW NAME")],
          airports: [airport("keep", bayArea)]);

      expect(store.airspaceCount, 2);
      expect(store.airspacesIn(everywhere).map((e) => e.id).toSet(), {"keep", "reno"});
      expect(store.airspacesIn(everywhere).firstWhere((e) => e.id == "keep").name, "NEW NAME");
      expect(store.airportsIn(everywhere).map((e) => e.id).toSet(), {"keep", "reno"});
      // the old area record is covered by the new one
      expect(store.areaCount, 1);
    });

    test("an airspace-only download keeps cached airports, and doesn't count for airports", () {
      store.putDownload(
          center: bayArea,
          radius: 150000,
          downloadedAt: t0,
          airspaces: [square("old", bayArea)],
          airports: [airport("bay", bayArea)]);
      final t1 = t0.add(const Duration(days: 1));
      store.putDownload(
          center: bayArea, radius: 200000, downloadedAt: t1, airspaces: [square("new", bayArea)], airports: null);

      expect(store.airspacesIn(everywhere).map((e) => e.id).toSet(), {"new"});
      expect(store.airportsIn(everywhere).single.id, "bay");
      expect(store.areaNear(bayArea, 1000, t1)!.noAirports, isTrue);
      // The older download with airports is kept for when they're shown
      expect(store.areaNear(bayArea, 1000, t0, withAirports: true)!.downloadedAt, t0.millisecondsSinceEpoch);
      expect(store.areaNear(bayArea, 1000, t1, withAirports: true), isNull);
      expect(store.areaCount, 2);

      // A download with airports replaces both
      store.putDownload(
          center: bayArea, radius: 250000, downloadedAt: t1, airspaces: [], airports: [airport("bay", bayArea)]);
      expect(store.areaCount, 1);
    });

    test("async write and read (off the UI thread)", () async {
      await store.putDownloadAsync(
          center: bayArea,
          radius: 150000,
          downloadedAt: t0,
          airspaces: [square("bay", bayArea), square("reno", reno)],
          airports: [airport("bay", bayArea), airport("reno", reno)]);
      expect(store.airspaceCount, 2);
      expect(store.areaNear(bayArea, 1000, t0), isNotNull);

      final items = await store
          .itemsInAsync([LatLngBoundsSimple.around(bayArea, 50000), LatLngBoundsSimple.around(bayArea, 60000)]);
      expect(items.airspaces.single.id, "bay");
      expect(items.airspaces.single.points.length, 4);
      expect(items.airports.single.frequencies.single.name, "CTAF");

      final both =
          await store.itemsInAsync([LatLngBoundsSimple.around(bayArea, 50000), LatLngBoundsSimple.around(reno, 50000)]);
      expect(both.airspaces.map((e) => e.id).toSet(), {"bay", "reno"});
      expect(both.airports.length, 2);
    });

    test("clear", () {
      store.putDownload(
          center: bayArea,
          radius: 150000,
          downloadedAt: t0,
          airspaces: [square("bay", bayArea)],
          airports: [airport("bay", bayArea)]);
      store.clear();
      expect(store.airspaceCount, 0);
      expect(store.airportCount, 0);
      expect(store.areaCount, 0);
    });
  });
}

void main() {
  storeTests("MemoryOpenAipStore", () async => MemoryOpenAipStore());

  // --- ObjectBox
  final tempDirs = <Directory>[];
  Future<ObjectBoxOpenAipStore> openTemp() async {
    final dir = Directory.systemTemp.createTempSync("openaip_test");
    tempDirs.add(dir);
    return ObjectBoxOpenAipStore.open(dir.path);
  }

  tearDownAll(() {
    for (final dir in tempDirs) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  group("ObjectBox", () {
    storeTests("ObjectBoxOpenAipStore", openTemp);

    test("persists between sessions", () async {
      final first = await openTemp();
      final dir = tempDirs.last;
      first.putDownload(
          center: bayArea,
          radius: 150000,
          downloadedAt: DateTime(2026, 1, 1),
          airspaces: [square("bay", bayArea)],
          airports: [airport("bay", bayArea)]);
      first.close();

      final second = await ObjectBoxOpenAipStore.open(dir.path);
      expect(second.airspacesIn(everywhere).single.id, "bay");
      expect(second.airportsIn(everywhere).single.id, "bay");
      expect(second.areaNear(bayArea, 75000, DateTime(2026, 1, 1)), isNotNull);
      second.close();
    });
  }, skip: !_objectBoxLibPresent() ? "ObjectBox native library not installed" : null);

  // --- Service using the store
  group("OpenAipService", () {
    // One airspace and one airport in each area
    late FakeOpenAip openAip;
    late http.Client client;
    int requests() => openAip.coreRequests.length;
    FakeOpenAip fake() => FakeOpenAip(
        airspaces: [_aipAirspace("as_bay", bayArea), _aipAirspace("as_reno", reno)],
        airports: [_aipAirport("ap_bay", bayArea), _aipAirport("ap_reno", reno)]);
    setUp(() {
      openAip = fake();
      client = openAip.client;
      SharedPreferences.setMockInitialValues({});
    });

    test("uses cached data without a network", () async {
      final store = MemoryOpenAipStore()
        ..putDownload(
            center: bayArea,
            radius: 150000,
            downloadedAt: DateTime(2026, 1, 1),
            airspaces: [square("bay", bayArea)],
            airports: [airport("bay", bayArea)]);
      final service = OpenAipService(apiKey: "unset", client: client, store: store);
      await withClock(Clock.fixed(DateTime(2027, 1, 1)), () => service.refresh(bayArea));
      expect(requests(), 0);
      expect(service.airspaces.single.id, "bay");
      expect(service.airports.single.id, "bay");
    });

    test("stores everything, shows only relevant", () async {
      final classE1200 = Airspace(
          id: "e1200",
          name: "CLASS E",
          type: 26,
          icaoClass: 4,
          lower: const AltLimit(1200, AltLimitUnit.feet, AltLimitDatum.gnd),
          upper: const AltLimit(180, AltLimitUnit.flightLevel, AltLimitDatum.std),
          points: square("e1200", bayArea).points);
      final store = MemoryOpenAipStore()
        ..putDownload(
            center: bayArea,
            radius: 150000,
            downloadedAt: DateTime(2026, 1, 1),
            airspaces: [square("bay", bayArea), classE1200],
            airports: []);
      final service = OpenAipService(apiKey: "unset", client: client, store: store);
      await service.refresh(bayArea);
      expect(store.airspaceCount, 2);
      expect(service.airspaces.map((e) => e.id), ["bay"]);
    });

    test("keeps earlier areas when flying somewhere new", () async {
      final store = MemoryOpenAipStore();
      final service = OpenAipService(apiKey: "test-key", client: client, store: store);
      final t0 = DateTime(2026, 1, 1);

      await withClock(Clock.fixed(t0), () => service.refresh(bayArea));
      // airports (airspace comes from the tiles)
      expect(requests(), 1);
      expect(service.airspaces.length, 1);

      await withClock(Clock.fixed(t0.add(const Duration(hours: 1))), () => service.refresh(reno));
      expect(requests(), 2);
      expect(service.airspaces.length, 1);
      expect(store.areaCount, 2);
      expect(store.airspaceCount, 2);

      // Back in the bay area: no download, data comes from the store.
      await withClock(Clock.fixed(t0.add(const Duration(days: 29))), () => service.refresh(bayArea));
      expect(requests(), 2);
      expect(
          service.airspaces.single.points.map((e) => e.latitude).reduce(min), closeTo(bayArea.latitude - 0.1, 0.001));

      // Stale after 30 days
      await withClock(Clock.fixed(t0.add(const Duration(days: 31))), () => service.refresh(bayArea));
      expect(requests(), 3);
    });

    test("backs off when rate limited, and remembers it after a restart", () async {
      openAip.core = (_) => http.Response("Too Many Requests", 429);
      int limited() => openAip.coreRequests.length;
      final rateLimited = openAip.client;
      final t0 = DateTime(2026, 1, 1);
      final service = OpenAipService(
          apiKey: "test-key", client: rateLimited, store: MemoryOpenAipStore(), rateLimitWait: Duration.zero);

      await withClock(Clock.fixed(t0), () => service.refresh(bayArea));
      // retries, then gives up
      expect(limited(), 4);
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 9))), () => service.refresh(bayArea));
      expect(limited(), 4);
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 11))), () => service.refresh(bayArea));
      expect(limited(), 8);
      // doubled: next try 20 minutes after the second failure
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 30))), () => service.refresh(bayArea));
      expect(limited(), 8);
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 32))), () => service.refresh(bayArea));
      expect(limited(), 12);

      // A fresh service (app restart) still waits
      await Future.delayed(Duration.zero);
      final restarted = OpenAipService(
          apiKey: "test-key", client: rateLimited, store: MemoryOpenAipStore(), rateLimitWait: Duration.zero);
      await restarted.init();
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 40))), () => restarted.refresh(bayArea));
      expect(limited(), 12);
    });

    test("retries a short rate limit", () async {
      openAip.core = (_) => openAip.coreRequests.length == 1 ? http.Response("Too Many Requests", 429) : null;
      final service = OpenAipService(
          apiKey: "test-key", client: openAip.client, store: MemoryOpenAipStore(), rateLimitWait: Duration.zero);
      await withClock(Clock.fixed(DateTime(2026, 1, 1)), () => service.refresh(bayArea));
      expect(requests(), 2);
      expect(service.airspaces, isNotEmpty);
      expect(service.airports, isNotEmpty);
    });

    test("honors Retry-After", () async {
      openAip.core = (_) => http.Response("Too Many Requests", 429, headers: {"retry-after": "3600"});
      int limited() => openAip.coreRequests.length;
      final rateLimited = openAip.client;
      final t0 = DateTime(2026, 1, 1);
      final service = OpenAipService(
          apiKey: "test-key", client: rateLimited, store: MemoryOpenAipStore(), rateLimitWait: Duration.zero);
      await withClock(Clock.fixed(t0), () => service.refresh(bayArea));
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 30))), () => service.refresh(bayArea));
      expect(limited(), 1);
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 61))), () => service.refresh(bayArea));
      expect(limited(), 2);
    });

    test("only airspace while airports are hidden, then airports once shown", () async {
      bool shown = false;
      final store = MemoryOpenAipStore();
      final service = OpenAipService(apiKey: "test-key", client: client, store: store, airportsShown: () => shown);
      await withClock(Clock.fixed(DateTime(2026, 1, 1)), () => service.refresh(bayArea));
      expect(requests(), 0);
      expect(openAip.tileRequests, isNotEmpty);
      expect(service.airspaces.single.id, "as_bay");
      expect(store.airportCount, 0);
      // Still fresh, while hidden
      await withClock(Clock.fixed(DateTime(2026, 1, 2)), () => service.refresh(bayArea));
      expect(store.areaCount, 1);

      shown = true;
      await withClock(Clock.fixed(DateTime(2026, 1, 3)), () => service.refresh(bayArea));
      expect(requests(), 1);
      expect(service.airports.single.id, "ap_bay");
      expect(store.areaCount, 1);
    });

    test("offline area download skips airports while they're hidden", () async {
      final service =
          OpenAipService(apiKey: "test-key", client: client, store: MemoryOpenAipStore(), airportsShown: () => false);
      expect(await service.downloadArea(LatLngBoundsSimple.around(bayArea, 1000)), isTrue);
      expect(requests(), 0);
      expect(service.store.airspaceCount, 1);
      expect(service.store.airportCount, 0);
    });

    test("clear", () async {
      final service = OpenAipService(apiKey: "test-key", client: client, store: MemoryOpenAipStore());
      await withClock(Clock.fixed(DateTime(2026, 1, 1)), () => service.refresh(bayArea));
      service.clear();
      expect(service.airspaces, isEmpty);
      expect(service.store.airspaceCount, 0);
    });
  });
}

bool _objectBoxLibPresent() {
  final name = Platform.isWindows
      ? "objectbox.dll"
      : Platform.isMacOS
          ? "libobjectbox.dylib"
          : "libobjectbox.so";
  return File("lib/$name").existsSync() || (Platform.isMacOS && File("/usr/local/lib/$name").existsSync());
}

Map<String, dynamic> _aipAirspace(String id, LatLng center) {
  final s = square(id, center);
  return {
    "_id": id,
    "name": id,
    "type": 4,
    "icaoClass": 3,
    "geometry": {
      "type": "Polygon",
      "coordinates": [
        [...s.points, s.points.first].map((e) => [e.longitude, e.latitude]).toList()
      ]
    },
    "lowerLimit": {"value": 0, "unit": 1, "referenceDatum": 0},
    "upperLimit": {"value": 2500, "unit": 1, "referenceDatum": 1},
  };
}

Map<String, dynamic> _aipAirport(String id, LatLng latlng) => {
      "_id": id,
      "name": id,
      "type": 2,
      "geometry": {
        "type": "Point",
        "coordinates": [latlng.longitude, latlng.latitude]
      },
    };
