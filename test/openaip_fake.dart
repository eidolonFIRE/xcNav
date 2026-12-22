import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:xcnav/models/airspace.dart';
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
typedef TileFeature = ({int type, Map<String, Object> tags, List<List<(int, int)>> geometry});

/// Encode a vector tile with these layers
Uint8List encodeTile(Map<String, List<TileFeature>> layers) {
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

// --- Core API items as tile features

const _typeNames = {0: "other", 1: "restricted", 2: "danger", 3: "prohibited", 4: "ctr", 7: "tma", 10: "fir", 26: "cta"};

Map<String, Object> _limitTags(String prefix, Map<String, dynamic> limit) => {
      "${prefix}_value": (limit["value"] as num).round(),
      "${prefix}_unit": switch (limit["unit"]) { 0 => "M", 6 => "FL", _ => "FT" },
      "${prefix}_reference_datum": switch (limit["referenceDatum"]) { 0 => "GND", 2 => "STD", _ => "MSL" },
    };

/// Global tile units at [openAipTileZoom]
(double, double) _global(LatLng p) {
  final size = 4096 * pow(2, openAipTileZoom).toDouble();
  final r = p.latitude * pi / 180;
  return ((p.longitude + 180) / 360 * size, (1 - log(tan(r) + 1 / cos(r)) / pi) / 2 * size);
}

/// [item]'s outline in tile ([x], [y]), cut off at the tile's buffer like OpenAIP's tiles. (Exact for outlines with
/// north-south and east-west sides only.)
List<(int, int)> _ringIn(Map<String, dynamic> item, int x, int y) => [
      for (final c in item["geometry"]["coordinates"][0] as List)
        if (_global(LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble())) case (final gx, final gy))
          ((gx - x * 4096).round().clamp(-80, 4176), (gy - y * 4096).round().clamp(-80, 4176))
    ];

// --- A fake OpenAIP: vector tiles that list the items, and the core API that serves them by id

class FakeOpenAip {
  /// Core API items, as `/api/airspaces` and `/api/airports` give them
  final List<Map<String, dynamic>> airspaces;
  final List<Map<String, dynamic>> airports;

  /// Answer core API requests differently (return null to answer normally)
  http.Response? Function(http.Request request)? core;

  /// Answer tile requests differently (return null to answer normally)
  http.Response? Function(http.Request request)? tiles;

  final coreRequests = <http.Request>[];
  final tileRequests = <http.Request>[];

  FakeOpenAip({List<Map<String, dynamic>>? airspaces, List<Map<String, dynamic>>? airports, this.core, this.tiles})
      : airspaces = airspaces ?? [],
        airports = airports ?? [];

  late final MockClient client = MockClient((request) async => handle(request));

  static List<LatLng> _points(Map<String, dynamic> item) {
    final geometry = item["geometry"];
    final coords = geometry["type"] == "Point" ? [geometry["coordinates"]] : geometry["coordinates"][0] as List;
    return [for (final c in coords) LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble())];
  }

  /// Tiles that show [item]
  static Set<(int, int)> tilesOf(Map<String, dynamic> item) =>
      openAipTilesFor(LatLngBoundsSimple.fromPoints(_points(item))).toSet();

  http.Response handle(http.Request request) {
    if (request.url.host == "api.tiles.openaip.net") {
      tileRequests.add(request);
      final custom = tiles?.call(request);
      if (custom != null) return custom;
      final parts = request.url.pathSegments;
      final x = int.parse(parts[parts.length - 2]), y = int.parse(parts.last.replaceAll(".pbf", ""));
      final asp = <TileFeature>[
        for (final item in airspaces)
          if (tilesOf(item).contains((x, y)))
            (
              type: 3,
              tags: <String, Object>{
                "source_id": item["_id"],
                "name": item["name"],
                "type": _typeNames[item["type"]] ?? "other",
                if (item["icaoClass"] case int c when c < 7) "icao_class": "abcdefg"[c],
                ..._limitTags("lower_limit", item["lowerLimit"]),
                ..._limitTags("upper_limit", item["upperLimit"]),
              },
              geometry: [_ringIn(item, x, y)],
            )
      ];
      final apt = <TileFeature>[
        for (final item in airports)
          if (tilesOf(item).contains((x, y)))
            if (_global(FakeOpenAip._points(item).single) case (final gx, final gy))
              (
                type: 1,
                tags: <String, Object>{"source_id": item["_id"], "name": item["name"]},
                geometry: [
                  [((gx - x * 4096).round(), (gy - y * 4096).round())]
                ],
              )
      ];
      if (asp.isEmpty && apt.isEmpty) return http.Response("", 204);
      return http.Response.bytes(encodeTile({"airspaces": asp, "airports": apt}), 200);
    }

    coreRequests.add(request);
    final custom = core?.call(request);
    if (custom != null) return custom;
    final ids = request.url.queryParametersAll["id"] ?? [];
    final items = request.url.path.endsWith("airspaces") ? airspaces : airports;
    // The core API no longer answers area queries
    if (request.url.queryParameters.containsKey("pos") || request.url.queryParameters.containsKey("bbox")) {
      return http.Response("<html>403 Forbidden</html>", 403);
    }
    final found = items.where((e) => ids.contains(e["_id"])).toList();
    return http.Response(jsonEncode({"page": 1, "limit": ids.length, "totalCount": found.length, "items": found}), 200);
  }
}
