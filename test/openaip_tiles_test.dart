import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/models/airspace.dart';
import 'package:xcnav/services/openaip_service.dart';
import 'package:xcnav/services/openaip_store.dart';
import 'package:xcnav/services/openaip_tiles.dart';

// --- A tiny Mapbox vector tile writer, enough for OpenAIP-like tiles

List<int> _varint(int v) {
  final out = <int>[];
  while (v >= 0x80) {
    out.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  out.add(v);
  return out;
}

List<int> _key(int field, int wire) => _varint((field << 3) | wire);
List<int> _bytes(int field, List<int> data) => [..._key(field, 2), ..._varint(data.length), ...data];
List<int> _packed(int field, List<int> values) => _bytes(field, values.expand(_varint).toList());
int _zz(int n) => n >= 0 ? n * 2 : -n * 2 - 1;

List<int> _value(Object v) => switch (v) {
      String s => _bytes(1, utf8.encode(s)),
      bool b => [..._key(7, 0), ..._varint(b ? 1 : 0)],
      int i => [..._key(4, 0), ..._varint(i)],
      _ => throw ArgumentError(v),
    };

/// Polygon rings or a point, in tile units
typedef _Feature = ({int type, Map<String, Object> tags, List<List<(int, int)>> geometry});

Uint8List _tile(Map<String, List<_Feature>> layers) {
  final out = <int>[];
  for (final MapEntry(key: name, value: features) in layers.entries) {
    final keys = <String>[], values = <Object>[];
    final feats = <int>[];
    for (final f in features) {
      final tags = <int>[];
      f.tags.forEach((k, v) {
        if (!keys.contains(k)) keys.add(k);
        if (!values.contains(v)) values.add(v);
        tags.addAll([keys.indexOf(k), values.indexOf(v)]);
      });
      final geom = <int>[];
      int cx = 0, cy = 0;
      for (final ring in f.geometry) {
        geom.add((1 & 7) | (1 << 3));
        geom.addAll([_zz(ring.first.$1 - cx), _zz(ring.first.$2 - cy)]);
        (cx, cy) = ring.first;
        if (ring.length > 1) {
          geom.add((2 & 7) | ((ring.length - 1) << 3));
          for (final p in ring.skip(1)) {
            geom.addAll([_zz(p.$1 - cx), _zz(p.$2 - cy)]);
            (cx, cy) = p;
          }
          geom.add((7 & 7) | (1 << 3));
        }
      }
      feats.addAll(_bytes(2, [..._packed(2, tags), ..._key(3, 0), ..._varint(f.type), ..._packed(4, geom)]));
    }
    out.addAll(_bytes(3, [
      ..._bytes(1, utf8.encode(name)),
      ...feats,
      for (final k in keys) ..._bytes(3, utf8.encode(k)),
      for (final v in values) ..._bytes(4, _value(v)),
      ..._key(5, 0),
      ..._varint(4096),
    ]));
  }
  return Uint8List.fromList(out);
}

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
      data: _tile({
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
    final layers = decodeVectorTile(_tile({
      "airspaces": [
        (type: 3, tags: _classC, geometry: [
          [(10, 20), (30, 20), (30, 40)]
        ])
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
        data: _tile({
          "airports": [
            (type: 1, tags: <String, Object>{
              "source_id": "x",
              "name": "LOFTY REDWOODS",
              "name_label": "53CL 401 m MSL\nLOFTY REDWOODS",
              "type": "af_civil"
            }, geometry: [
              [(100, 100)]
            ])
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
    final squareTiles = {for (final t in _squareOverFourTiles()) "${t.z}/${t.x}/${t.y}": t.data};
    http.Response tileServer(http.Request request) {
      if (request.url.host == "api.core.openaip.net") return http.Response("<html>403 Forbidden</html>", 403);
      final key = request.url.path.split("/").skip(4).join("/").replaceAll(".pbf", "");
      final data = squareTiles[key];
      return data == null ? http.Response("", 204) : http.Response.bytes(data, 200);
    }

    test("falls back to the map tiles when the core API is blocked", () async {
      final store = MemoryOpenAipStore();
      final service = OpenAipService(
          apiKey: "test-key", client: MockClient((r) async => tileServer(r)), store: store, rateLimitWait: Duration.zero);
      await service.refresh(_global(4000, 4000));
      expect(store.airspaceCount, 1);
      expect(store.airportCount, 1);
      expect(service.airspaces.single.name, "TEST CLASS C");
    });

    test("downloads airspace for an offline map area", () async {
      final store = MemoryOpenAipStore();
      final service = OpenAipService(
          apiKey: "test-key", client: MockClient((r) async => tileServer(r)), store: store, rateLimitWait: Duration.zero);
      final area = LatLngBoundsSimple.fromPoints([_global(3500, 3500), _global(4500, 4500)]);
      expect(await service.downloadArea(area), isTrue);
      expect(store.airspaceCount, 1);
      // Counts as a fresh download around the area
      expect(store.areaNear(_global(4000, 4000), 1000, DateTime(2000)), isNotNull);
    });

    test("nothing saved when a tile fails", () async {
      final store = MemoryOpenAipStore();
      final service = OpenAipService(
          apiKey: "test-key",
          client: MockClient((r) async => http.Response("busy", 500)),
          store: store,
          rateLimitWait: Duration.zero);
      expect(await service.downloadArea(LatLngBoundsSimple.around(_global(4000, 4000), 1000)), isFalse);
      expect(store.airspaceCount, 0);
    });
  });
}
