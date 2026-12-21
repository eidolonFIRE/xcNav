import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/models/airspace.dart';
import 'package:xcnav/services/openaip_service.dart';
import 'package:xcnav/services/openaip_store.dart';
import 'package:xcnav/services/openaip_tiles.dart';

import 'airport_info_test.dart' show openAipAirport;
import 'airspace_test.dart' show openAipItem;
import 'openaip_fake.dart';

const _classC = <String, Object>{
  "source_id": "abc123",
  "name": "TEST CLASS C",
  "type": "ctr",
  "icao_class": "c",
  "lower_limit_value": 0,
  "lower_limit_unit": "FT",
  "lower_limit_reference_datum": "GND",
  "upper_limit_value": 4000,
  "upper_limit_unit": "FT",
  "upper_limit_reference_datum": "MSL",
};

/// A square from 3000 to 5000 (global units at tile 0..1 x 0..1 of [z]), as each tile would cut it with a buffer of 80.
List<OpenAipTile> _squareOverFourTiles({int z = openAipTileZoom, int baseX = 82, int baseY = 197}) {
  List<(int, int)> rect(int x0, int y0, int x1, int y1) => [(x0, y0), (x1, y0), (x1, y1), (x0, y1)];
  int clamp(int v) => v.clamp(-80, 4176);
  OpenAipTile tile(int dx, int dy) {
    final ox = dx * 4096, oy = dy * 4096;
    return (
      x: baseX + dx,
      y: baseY + dy,
      z: z,
      data: encodeTile({
        "airspaces": [
          (
            type: 3,
            tags: _classC,
            geometry: [rect(clamp(3000 - ox), clamp(3000 - oy), clamp(5000 - ox), clamp(5000 - oy))],
          )
        ],
        "airports": [
          // In tile (0,0), and again in the buffer of tile (1,0)
          if (dx == 0 && dy == 0)
            (
              type: 1,
              tags: <String, Object>{
                "source_id": "apt1",
                "name": "NAPA COUNTY",
                "name_label": "KAPC 11 m MSL\nNAPA COUNTY",
                "name_label_full": "KAPC 11 m MSL\nNAPA COUNTY\n118.700 MHz 1807 m",
                "type": "apt_mil_civil",
                "icao_code": "KAPC",
              },
              geometry: [
                [(4050, 100)]
              ],
            ),
          if (dx == 1 && dy == 0)
            (
              type: 1,
              tags: <String, Object>{"source_id": "apt1", "name": "NAPA COUNTY", "type": "apt_mil_civil"},
              geometry: [
                [(-46, 100)]
              ],
            ),
        ],
      }),
    );
  }

  return [tile(0, 0), tile(1, 0), tile(0, 1), tile(1, 1)];
}

LatLng _global(double gx, double gy, {int z = openAipTileZoom, int baseX = 82, int baseY = 197}) {
  final size = 4096 * pow(2, z).toDouble();
  final x = baseX * 4096 + gx, y = baseY * 4096 + gy;
  final n = pi * (1 - 2 * y / size);
  return LatLng(atan((exp(n) - exp(-n)) / 2) * 180 / pi, x / size * 360 - 180);
}

void main() {
  test("decodes a vector tile", () {
    final layers = decodeVectorTile(encodeTile({
      "airspaces": [
        (
          type: 3,
          tags: _classC,
          geometry: [
            [(10, 20), (30, 20), (30, 40)]
          ]
        )
      ]
    }));
    expect(layers.single.name, "airspaces");
    expect(layers.single.extent, 4096);
    final f = layers.single.features.single;
    expect(f.type, 3);
    expect(f.tags["name"], "TEST CLASS C");
    expect(f.tags["lower_limit_value"], 0);
    expect(f.geometry.single.map((p) => (p.x, p.y)), [(10.0, 20.0), (30.0, 20.0), (30.0, 40.0)]);
  });

  test("an airspace cut over four tiles is stitched back into one outline", () {
    final result = parseOpenAipTiles(_squareOverFourTiles());
    final a = result.airspaces.single;
    expect(a.id, "abc123");
    expect(a.name, "TEST CLASS C");
    expect(a.type, 4);
    expect(a.icaoClass, 2);
    expect(a.label, "Class C");
    expect(a.lower.isGround, isTrue);
    expect(a.upper.toString(), "4000ft MSL");
    // The four corners, and nothing on the cuts along the tile edges (they'd be inside the square)
    for (final corner in [_global(3000, 3000), _global(5000, 3000), _global(5000, 5000), _global(3000, 5000)]) {
      expect(a.points.any((p) => const Distance().distance(p, corner) < 5), isTrue, reason: "$corner");
    }
    final inner = LatLngBoundsSimple.fromPoints([_global(3010, 3010), _global(4990, 4990)]);
    expect(a.points.where(inner.contains), isEmpty);
    expect(a.points.length, lessThanOrEqualTo(6));
    expect(a.containsPoint(_global(4000, 4000)), isTrue);
    expect(a.containsPoint(_global(2900, 4000)), isFalse);
  });

  test("airports: once each, with code, elevation and frequency", () {
    final apt = parseOpenAipTiles(_squareOverFourTiles()).airports.single;
    expect(apt.id, "apt1");
    expect(apt.code, "KAPC");
    expect(apt.elevation, 11);
    expect(apt.type, 9);
    expect(apt.frequencies.single.value, "118.700");
    expect(const Distance().distance(apt.latlng, _global(4050, 100)), lessThan(5));
  });

  test("identifier from the label when there's no ICAO code", () {
    final apt = parseOpenAipTiles([
      (
        x: 0,
        y: 0,
        z: 1,
        data: encodeTile({
          "airports": [
            (
              type: 1,
              tags: <String, Object>{
                "source_id": "x",
                "name": "LOFTY REDWOODS",
                "name_label": "53CL 401 m MSL\nLOFTY REDWOODS",
                "type": "af_civil"
              },
              geometry: [
                [(100, 100)]
              ]
            )
          ]
        })
      )
    ]).airports.single;
    expect(apt.code, "53CL");
    expect(apt.elevation, 401);
    expect(apt.type, 2);
  });

  test("tiles covering an area", () {
    final tiles = openAipTilesFor(LatLngBoundsSimple.around(const LatLng(37.6, -122.2), 150000));
    expect(tiles.length, inInclusiveRange(25, 49));
    expect(tiles, contains((82, 198)));
  });

  group("service", () {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    // Square from (37, -122) to (38, -121), and Palo Alto airport
    FakeOpenAip fake() => FakeOpenAip(airspaces: [openAipItem()], airports: [openAipAirport()]);

    test("airspace from the tiles, airports whole from the core API", () async {
      final openAip = fake();
      final store = MemoryOpenAipStore();
      final service =
          OpenAipService(apiKey: "test-key", client: openAip.client, store: store, rateLimitWait: Duration.zero);
      await service.refresh(const LatLng(37.5, -121.5));
      expect(store.airspaceCount, 1);
      expect(store.airportCount, 1);
      final airspace = service.airspaces.single;
      expect(airspace.name, "TEST CLASS C");
      final core = Airspace.fromOpenAip(openAipItem())!;
      expect(airspace.lower.toString(), core.lower.toString());
      expect(airspace.upper.toString(), core.upper.toString());
      expect(airspace.type, core.type);
      expect(airspace.icaoClass, core.icaoClass);
      expect(airspace.containsPoint(const LatLng(37.5, -121.5)), isTrue);
      expect(airspace.containsPoint(const LatLng(37.5, -120.9)), isFalse);
      // Everything the core API has, frequencies included
      expect(service.airports.single.hasTower, isTrue);
      expect(service.airports.single.frequencies.length, 3);

      expect(openAip.tileRequests, isNotEmpty);
      expect(openAip.tileRequests.first.headers["x-openaip-api-key"], "test-key");
      expect(openAip.coreRequests.single.url.path, "/api/airports");
      expect(openAip.coreRequests.single.url.queryParametersAll["id"], ["apt1"]);
    });

    test("an airport the core API doesn't return keeps what the tiles have", () async {
      final openAip = fake()..core = (_) => http.Response(jsonEncode({"page": 1, "items": []}), 200);
      final service = OpenAipService(
          apiKey: "test-key", client: openAip.client, store: MemoryOpenAipStore(), rateLimitWait: Duration.zero);
      await service.refresh(const LatLng(37.5, -121.5));
      expect(service.airports.single.name, "PALO ALTO");
      expect(service.airports.single.hasTower, isFalse);
    });

    test("no core API request for an empty area", () async {
      final openAip = FakeOpenAip();
      final service = OpenAipService(
          apiKey: "test-key", client: openAip.client, store: MemoryOpenAipStore(), rateLimitWait: Duration.zero);
      await service.refresh(const LatLng(10, 10));
      expect(openAip.coreRequests, isEmpty);
      expect(service.store.areaCount, 1);
    });

    test("downloads airspace for an offline map area", () async {
      final store = MemoryOpenAipStore();
      final service =
          OpenAipService(apiKey: "test-key", client: fake().client, store: store, rateLimitWait: Duration.zero);
      final area = LatLngBoundsSimple.fromPoints([const LatLng(37.4, -121.6), const LatLng(37.6, -121.4)]);
      expect(await service.downloadArea(area), isTrue);
      expect(store.airspaceCount, 1);
      // Counts as a fresh download around the area
      expect(store.areaNear(const LatLng(37.5, -121.5), 1000, DateTime(2000)), isNotNull);
    });

    test("offline area download waits for a download around the pilot", () async {
      final openAip = fake();
      final service = OpenAipService(
          apiKey: "test-key", client: openAip.client, store: MemoryOpenAipStore(), rateLimitWait: Duration.zero);
      final refresh = service.refresh(const LatLng(37.5, -121.5));
      final area = LatLngBoundsSimple.fromPoints([const LatLng(37.4, -121.6), const LatLng(37.6, -121.4)]);
      final download = service.downloadArea(area);
      await refresh;
      expect(openAip.coreRequests.length, 1);
      expect(await download, isTrue);
      expect(openAip.coreRequests.length, 2);
    });

    test("a request that never answers times out, and is tried again later", () async {
      final store = MemoryOpenAipStore();
      final service = OpenAipService(
          apiKey: "test-key",
          client: MockClient((_) => Completer<http.Response>().future),
          store: store,
          requestTimeout: const Duration(milliseconds: 50));
      await service.refresh(const LatLng(37.5, -121.5));
      expect(store.areaCount, 0);
      // Backing off, so the next refresh doesn't wait on the network
      final started = DateTime.now();
      await service.refresh(const LatLng(38.5, -121.5));
      expect(DateTime.now().difference(started), lessThan(const Duration(milliseconds: 50)));
    });

    test("loads don't tell listeners unless something changed", () async {
      final store = MemoryOpenAipStore();
      final service = OpenAipService(apiKey: "unset", store: store, viewSettle: Duration.zero);
      int notified = 0;
      service.addListener(() => notified++);
      await service.refresh(const LatLng(10, 10));
      // Nothing near, and nothing was loaded before
      expect(notified, 0);
      store.putDownload(
          center: const LatLng(37.5, -121.5),
          radius: 150000,
          downloadedAt: DateTime(2026, 1, 1),
          airspaces: [Airspace.fromOpenAip(openAipItem())!],
          airports: []);
      service.showView(const LatLng(37.5, -121.5), 9);
      for (int i = 0; i < 50 && service.airspaces.isEmpty; i++) {
        await Future.delayed(const Duration(milliseconds: 10));
      }
      expect(service.airspaces.length, 1);
      expect(notified, 1);
      // Same items from a bit further along
      service.showView(const LatLng(37.8, -121.5), 9);
      await Future.delayed(const Duration(milliseconds: 50));
      expect(notified, 1);
    });

    test("nothing saved when a tile fails", () async {
      final openAip = fake()..tiles = (_) => http.Response("busy", 500);
      final store = MemoryOpenAipStore();
      final service =
          OpenAipService(apiKey: "test-key", client: openAip.client, store: store, rateLimitWait: Duration.zero);
      expect(await service.downloadArea(LatLngBoundsSimple.around(const LatLng(37.5, -121.5), 1000)), isFalse);
      expect(store.airspaceCount, 0);
      expect(openAip.coreRequests, isEmpty);
    });

    test("nothing saved when the core API fails", () async {
      final openAip = fake()..core = (_) => http.Response("nope", 401);
      final store = MemoryOpenAipStore();
      final service =
          OpenAipService(apiKey: "test-key", client: openAip.client, store: store, rateLimitWait: Duration.zero);
      expect(await service.downloadArea(LatLngBoundsSimple.around(const LatLng(37.5, -121.5), 1000)), isFalse);
      expect(store.airspaceCount, 0);
      expect(store.areaCount, 0);
    });
  });

  group("map view", () {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    const bay = LatLng(37.5, -121.5);
    const pilot = LatLng(10, 10);
    const elsewhere = LatLng(20, 20);
    const zoomedIn = 9.0;

    OpenAipService service(FakeOpenAip openAip, {Duration fetchInterval = Duration.zero}) => OpenAipService(
        apiKey: "test-key",
        client: openAip.client,
        store: MemoryOpenAipStore(),
        rateLimitWait: Duration.zero,
        viewSettle: const Duration(milliseconds: 20),
        viewFetchInterval: fetchInterval);

    Future<void> eventually(bool Function() done) async {
      for (int i = 0; i < 200 && !done(); i++) {
        await Future.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue);
    }

    Future<void> settle() => Future.delayed(const Duration(milliseconds: 100));

    test("downloads where the map rests, and keeps what's around the pilot", () async {
      final openAip = FakeOpenAip(airspaces: [openAipItem()], airports: [openAipAirport()]);
      final aip = service(openAip);
      await aip.refresh(pilot);
      expect(aip.store.areaCount, 1);
      // Scrolling: only where it stops counts
      aip.showView(elsewhere, zoomedIn);
      aip.showView(bay, zoomedIn);
      await eventually(() => aip.airports.isNotEmpty);
      expect(aip.store.areaCount, 2);
      expect(aip.store.areaNear(elsewhere, 1000, DateTime(2000)), isNull);
      expect(aip.airspaces.length, 1);
      expect(aip.airports.single.hasTower, isTrue);
      // The pilot's area is still loaded, and refreshing there doesn't drop the view
      expect(aip.store.areaNear(pilot, 1000, DateTime(2000)), isNotNull);
      await aip.refresh(pilot);
      expect(aip.airports.length, 1);
    });

    test("no download when zoomed out, but cached items still load", () async {
      final openAip = FakeOpenAip(airspaces: [openAipItem()], airports: [openAipAirport()]);
      final aip = service(openAip);
      aip.showView(bay, OpenAipService.viewMinZoom - 1);
      await settle();
      expect(openAip.tileRequests, isEmpty);
      expect(aip.store.areaCount, 0);

      // Forget the view, so it's loaded fresh below
      aip.clear();
      expect(await aip.downloadArea(LatLngBoundsSimple.around(bay, 1000)), isTrue);
      aip.showView(bay, OpenAipService.viewMinZoom - 1);
      await eventually(() => aip.airports.isNotEmpty);
    });

    test("at most one download per interval", () async {
      final openAip = FakeOpenAip(airspaces: [openAipItem()], airports: [openAipAirport()]);
      final aip = service(openAip, fetchInterval: const Duration(milliseconds: 400));
      aip.showView(elsewhere, zoomedIn);
      await eventually(() => aip.store.areaCount == 1);
      aip.showView(bay, zoomedIn);
      await settle();
      expect(aip.store.areaCount, 1);
      // Goes once the interval is up
      await eventually(() => aip.store.areaCount == 2);
      expect(aip.airports, isNotEmpty);
    });

    test("no download where there's a fresh one", () async {
      final openAip = FakeOpenAip(airspaces: [openAipItem()], airports: [openAipAirport()]);
      final aip = service(openAip);
      await aip.refresh(bay);
      final tiles = openAip.tileRequests.length;
      aip.showView(const LatLng(37.6, -121.6), zoomedIn);
      await settle();
      expect(openAip.tileRequests.length, tiles);
      expect(aip.store.areaCount, 1);
    });
  });
}
