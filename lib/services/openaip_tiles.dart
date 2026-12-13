import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import 'package:xcnav/datadog.dart';
import 'package:xcnav/models/airport_info.dart';
import 'package:xcnav/models/airspace.dart';

// ============================================================================================
//
// OpenAIP data from its vector map tiles
//
// The core API dropped its area queries (`pos`/`dist`, `bbox`) in late Nov 2026: they answer with a Cloudflare 403,
// whatever the key (github.com/openAIP/openaip/issues/483). The vector tiles still work with the same key, and they
// carry airspace outlines with their floors and ceilings, and airports. Each airspace comes cut into one piece per
// tile, so the pieces are stitched back together here.
//
// Airports in the tiles have only their main frequency, so the service gets them whole from the core API by id.
// Airspace can't be looked up that way: imported airspace (e.g. the US, from the FAA) gets new ids on each import, and
// the tiles can lag behind.
//
// ============================================================================================

const _tileUrl = "https://api.tiles.openaip.net/api/data/openaip";

/// Zoom of the tiles we read. One unit of a tile is ~15 m here, finer than the core API's outlines after
/// simplifying (see `simplifyRing`). A 300 km wide area is about 36 tiles.
const int openAipTileZoom = 9;

/// Tiles downloaded at once
const int _parallelTiles = 4;

/// Simplify stitched outlines to this tolerance (degrees latitude, ~10m), same as the core API's.
const double _simplifyTolerance = 0.0001;

/// Piece ends on either side of a tile edge this close (tile units) are the same point of the outline.
const double _joinTolerance = 16;

// --------------------------------------------------------------------------------------------
// Mapbox vector tile decoding (just what OpenAIP's tiles use)
// --------------------------------------------------------------------------------------------

class VectorTileFeature {
  /// 1 point, 2 line, 3 polygon
  final int type;
  final Map<String, Object?> tags;

  /// Rings (polygons), lines, or single points, in tile units
  final List<List<Point<double>>> geometry;

  const VectorTileFeature(this.type, this.tags, this.geometry);
}

class VectorTileLayer {
  final String name;
  final int extent;
  final List<VectorTileFeature> features;

  const VectorTileLayer(this.name, this.extent, this.features);
}

class _Reader {
  final Uint8List bytes;
  int pos;
  final int end;

  _Reader(this.bytes, [this.pos = 0, int? end]) : end = end ?? bytes.length;

  bool get more => pos < end;

  int varint() {
    int result = 0, shift = 0;
    while (true) {
      final b = bytes[pos++];
      result |= (b & 0x7f) << shift;
      if (b < 0x80) return result;
      shift += 7;
    }
  }

  /// (field, wire type)
  (int, int) key() {
    final k = varint();
    return (k >> 3, k & 7);
  }

  _Reader sub() {
    final len = varint();
    final r = _Reader(bytes, pos, pos + len);
    pos += len;
    return r;
  }

  void skip(int wire) {
    switch (wire) {
      case 0:
        varint();
      case 1:
        pos += 8;
      case 2:
        pos += varint();
      case 5:
        pos += 4;
      default:
        throw FormatException("Unsupported protobuf wire type $wire");
    }
  }

  List<int> packed() {
    final r = sub();
    final out = <int>[];
    while (r.more) {
      out.add(r.varint());
    }
    return out;
  }
}

int _zigzag(int n) => (n >> 1) ^ -(n & 1);

Object? _readValue(_Reader r) {
  Object? value;
  while (r.more) {
    final (field, wire) = r.key();
    switch (field) {
      case 1:
        final s = r.sub();
        value = _utf8(s.bytes.sublist(s.pos, s.end));
      case 2:
        value = ByteData.sublistView(r.bytes, r.pos, r.pos + 4).getFloat32(0, Endian.little);
        r.pos += 4;
      case 3:
        value = ByteData.sublistView(r.bytes, r.pos, r.pos + 8).getFloat64(0, Endian.little);
        r.pos += 8;
      case 4:
      case 5:
        value = r.varint();
      case 6:
        value = _zigzag(r.varint());
      case 7:
        value = r.varint() != 0;
      default:
        r.skip(wire);
    }
  }
  return value;
}

String _utf8(List<int> bytes) {
  try {
    return const Utf8Decoder().convert(bytes);
  } catch (_) {
    return String.fromCharCodes(bytes);
  }
}

List<List<Point<double>>> _decodeGeometry(List<int> cmds) {
  final out = <List<Point<double>>>[];
  List<Point<double>>? current;
  int x = 0, y = 0, i = 0;
  while (i < cmds.length) {
    final cmd = cmds[i] & 7;
    final count = cmds[i] >> 3;
    i++;
    if (cmd == 1 || cmd == 2) {
      for (int k = 0; k < count && i + 1 < cmds.length; k++) {
        x += _zigzag(cmds[i]);
        y += _zigzag(cmds[i + 1]);
        i += 2;
        if (cmd == 1) {
          if (current != null && current.isNotEmpty) out.add(current);
          current = [Point(x.toDouble(), y.toDouble())];
        } else {
          current?.add(Point(x.toDouble(), y.toDouble()));
        }
      }
    } else if (cmd == 7) {
      if (current != null && current.isNotEmpty) out.add(current);
      current = null;
    }
  }
  if (current != null && current.isNotEmpty) out.add(current);
  return out;
}

/// Decode a Mapbox vector tile (protobuf, not gzipped).
List<VectorTileLayer> decodeVectorTile(Uint8List bytes) {
  final layers = <VectorTileLayer>[];
  final tile = _Reader(bytes);
  while (tile.more) {
    final (field, wire) = tile.key();
    if (field != 3 || wire != 2) {
      tile.skip(wire);
      continue;
    }
    final layer = tile.sub();
    String name = "";
    int extent = 4096;
    final keys = <String>[];
    final values = <Object?>[];
    final rawFeatures = <(int, List<int>, List<int>)>[];
    while (layer.more) {
      final (f, w) = layer.key();
      switch (f) {
        case 1:
          final s = layer.sub();
          name = _utf8(s.bytes.sublist(s.pos, s.end));
        case 2:
          final feat = layer.sub();
          int type = 0;
          List<int> tags = [], geometry = [];
          while (feat.more) {
            final (ff, fw) = feat.key();
            switch (ff) {
              case 2:
                tags = feat.packed();
              case 3:
                type = feat.varint();
              case 4:
                geometry = feat.packed();
              default:
                feat.skip(fw);
            }
          }
          rawFeatures.add((type, tags, geometry));
        case 3:
          final s = layer.sub();
          keys.add(_utf8(s.bytes.sublist(s.pos, s.end)));
        case 4:
          values.add(_readValue(layer.sub()));
        case 5:
          extent = layer.varint();
        default:
          layer.skip(w);
      }
    }
    layers.add(VectorTileLayer(name, extent, [
      for (final (type, tags, geometry) in rawFeatures)
        VectorTileFeature(
            type,
            {
              for (int i = 0; i + 1 < tags.length; i += 2)
                if (tags[i] < keys.length && tags[i + 1] < values.length) keys[tags[i]]: values[tags[i + 1]]
            },
            _decodeGeometry(geometry))
    ]));
  }
  return layers;
}

// --------------------------------------------------------------------------------------------
// Tiles to OpenAIP items
// --------------------------------------------------------------------------------------------

/// One downloaded tile
typedef OpenAipTile = ({int x, int y, int z, Uint8List data});

/// Tile names to the core API's enum values (what `Airspace` and `AirportInfo` use)
const _airspaceTypes = {
  "other": 0,
  "restricted": 1,
  "danger": 2,
  "prohibited": 3,
  "ctr": 4,
  "tmz": 5,
  "rmz": 6,
  "tma": 7,
  "tra": 8,
  "tsa": 9,
  "fir": 10,
  "uir": 11,
  "adiz": 12,
  "atz": 13,
  "matz": 14,
  "airway": 15,
  "mtr": 16,
  "alert": 17,
  "alert_area": 17,
  "warning": 18,
  "warning_area": 18,
  "protected": 19,
  "protected_area": 19,
  "htz": 20,
  "gliding_sector": 21,
  "trp": 22,
  "transponder_setting": 22,
  "tiz": 23,
  "tia": 24,
  "mta": 25,
  "cta": 26,
  "acc_sector": 27,
  "aerial_sporting_recreational": 28,
  "overflight_restriction": 29,
  "low_overflight_restriction": 29,
  "mrt": 30,
  "tsa_tra_feeding_route": 31,
  "vfr_sector": 32,
  "fis_sector": 33,
  "lta": 34,
  "lower_traffic_area": 34,
  "uta": 35,
  "upper_traffic_area": 35,
  "mctr": 36,
};

const _icaoClasses = {"a": 0, "b": 1, "c": 2, "d": 3, "e": 4, "f": 5, "g": 6};

const _airportTypes = {
  "apt": 0,
  "gliding": 1,
  "af_civil": 2,
  "intl_apt": 3,
  "heli_mil": 4,
  "ad_mil": 5,
  "light_aircraft": 6,
  "heli_civil": 7,
  "ad_closed": 8,
  "apt_mil_civil": 9,
  "af_water": 10,
  "landing_strip": 11,
  "agri_strip": 12,
  "agricultural": 12,
  "altiport": 13,
};

AltLimit? _limit(Map<String, Object?> tags, String prefix) {
  final value = tags["${prefix}_value"];
  if (value is! num) return null;
  final unit = switch ((tags["${prefix}_unit"] as String?)?.toUpperCase()) {
    "M" => AltLimitUnit.meter,
    "FL" => AltLimitUnit.flightLevel,
    _ => AltLimitUnit.feet,
  };
  final datum = switch ((tags["${prefix}_reference_datum"] as String?)?.toUpperCase()) {
    "GND" => AltLimitDatum.gnd,
    "STD" => AltLimitDatum.std,
    _ => AltLimitDatum.msl,
  };
  return AltLimit(value.round(), unit, datum);
}

/// Global tile units at [z] to LatLng (web mercator)
LatLng _toLatLng(double gx, double gy, int extent, int z) {
  final size = extent * pow(2, z).toDouble();
  final lng = gx / size * 360 - 180;
  final n = pi * (1 - 2 * gy / size);
  final lat = atan((exp(n) - exp(-n)) / 2) * 180 / pi;
  return LatLng(lat, lng);
}

/// Tiles at [z] covering the box
List<(int, int)> openAipTilesFor(LatLngBoundsSimple bounds, {int z = openAipTileZoom}) {
  final n = pow(2, z).toInt();
  int tx(double lng) => ((lng + 180) / 360 * n).floor().clamp(0, n - 1);
  int ty(double lat) {
    final r = lat.clamp(-85.0, 85.0) * pi / 180;
    return ((1 - log(tan(r) + 1 / cos(r)) / pi) / 2 * n).floor().clamp(0, n - 1);
  }

  return [
    for (int x = tx(bounds.west); x <= tx(bounds.east); x++)
      for (int y = ty(bounds.north); y <= ty(bounds.south); y++) (x, y)
  ];
}

double _signedArea(List<Point<double>> ring) {
  double a = 0;
  for (int i = 0; i < ring.length; i++) {
    final p = ring[i], q = ring[(i + 1) % ring.length];
    a += p.x * q.y - q.x * p.y;
  }
  return a / 2;
}

/// Sutherland-Hodgman: [ring] cut to the box. Edges along the box sides come out exactly on them.
List<Point<double>> _clipToBox(List<Point<double>> ring, double x0, double y0, double x1, double y1) {
  List<Point<double>> clip(List<Point<double>> input, bool Function(Point<double>) inside,
      Point<double> Function(Point<double>, Point<double>) cross) {
    if (input.isEmpty) return input;
    final out = <Point<double>>[];
    for (int i = 0; i < input.length; i++) {
      final cur = input[i], prev = input[(i + input.length - 1) % input.length];
      if (inside(cur)) {
        if (!inside(prev)) out.add(cross(prev, cur));
        out.add(cur);
      } else if (inside(prev)) {
        out.add(cross(prev, cur));
      }
    }
    return out;
  }

  Point<double> atX(Point<double> a, Point<double> b, double x) =>
      Point(x, a.y + (b.y - a.y) * (x - a.x) / (b.x - a.x));
  Point<double> atY(Point<double> a, Point<double> b, double y) =>
      Point(a.x + (b.x - a.x) * (y - a.y) / (b.y - a.y), y);

  var r = clip(ring, (p) => p.x >= x0, (a, b) => atX(a, b, x0));
  r = clip(r, (p) => p.x <= x1, (a, b) => atX(a, b, x1));
  r = clip(r, (p) => p.y >= y0, (a, b) => atY(a, b, y0));
  r = clip(r, (p) => p.y <= y1, (a, b) => atY(a, b, y1));
  return r;
}

/// Outline pieces of one airspace from one tile, in global tile units.
///
/// [closed] rings lie wholly inside the tile. [chains] run from one tile edge to another: the rest of the outline is
/// in the neighboring tiles. Stretches along the tile's own edges are the cut, not the outline, so they're dropped.
({List<List<Point<double>>> closed, List<List<Point<double>>> chains}) _piecesOf(
    List<Point<double>> ring, double x0, double y0, double x1, double y1) {
  final clipped = _clipToBox(ring, x0, y0, x1, y1);
  final closed = <List<Point<double>>>[], chains = <List<Point<double>>>[];
  final n = clipped.length;
  if (n < 3) return (closed: closed, chains: chains);
  bool onCut(Point<double> a, Point<double> b) =>
      (a.x == x0 && b.x == x0) || (a.x == x1 && b.x == x1) || (a.y == y0 && b.y == y0) || (a.y == y1 && b.y == y1);
  final cut = [for (int i = 0; i < n; i++) onCut(clipped[i], clipped[(i + 1) % n])];
  final firstCut = cut.indexOf(true);
  if (firstCut < 0) return (closed: [clipped], chains: chains);
  // Walk from just past a cut edge, collecting runs of outline edges
  List<Point<double>>? run;
  for (int k = 1; k <= n; k++) {
    final i = (firstCut + k) % n;
    if (cut[i]) {
      if (run != null && run.length >= 2) chains.add(run);
      run = null;
    } else {
      run ??= [clipped[i]];
      run.add(clipped[(i + 1) % n]);
    }
  }
  if (run != null && run.length >= 2) chains.add(run);
  return (closed: closed, chains: chains);
}

/// Join chains end to start into closed rings. Ends with no partner nearby (the edge of the downloaded tiles) close
/// onto the nearest free start.
List<List<Point<double>>> _joinChains(List<List<Point<double>>> chains) {
  final n = chains.length;
  final next = List<int?>.filled(n, null);
  final taken = List<bool>.filled(n, false);
  final pairs = <(double, int, int)>[];
  for (int a = 0; a < n; a++) {
    for (int b = 0; b < n; b++) {
      final d = chains[a].last.distanceTo(chains[b].first);
      if (d <= _joinTolerance) pairs.add((d, a, b));
    }
  }
  pairs.sort((p, q) => p.$1.compareTo(q.$1));
  for (final (_, a, b) in pairs) {
    if (next[a] == null && !taken[b]) {
      next[a] = b;
      taken[b] = true;
    }
  }
  for (int a = 0; a < n; a++) {
    if (next[a] != null) continue;
    int? best;
    double bestD = double.infinity;
    for (int b = 0; b < n; b++) {
      if (taken[b]) continue;
      final d = chains[a].last.distanceTo(chains[b].first);
      if (d < bestD) {
        bestD = d;
        best = b;
      }
    }
    if (best != null) {
      next[a] = best;
      taken[best] = true;
    }
  }

  final rings = <List<Point<double>>>[];
  final used = List<bool>.filled(n, false);
  for (int start = 0; start < n; start++) {
    if (used[start]) continue;
    final ring = <Point<double>>[];
    int? c = start;
    while (c != null && !used[c]) {
      used[c] = true;
      final pts = chains[c];
      // The joint is the same point on both sides
      ring.addAll(ring.isNotEmpty && ring.last.distanceTo(pts.first) <= _joinTolerance ? pts.skip(1) : pts);
      c = next[c];
    }
    if (ring.length >= 3) rings.add(ring);
  }
  return rings;
}

/// Airspaces and airports from OpenAIP vector tiles. Runs in the background.
({List<Airspace> airspaces, List<AirportInfo> airports}) parseOpenAipTiles(List<OpenAipTile> tiles) {
  final airports = <String, AirportInfo>{};
  final tagsOf = <String, Map<String, Object?>>{};
  final closedOf = <String, List<List<Point<double>>>>{};
  final chainsOf = <String, List<List<Point<double>>>>{};
  final extentOf = <String, (int, int)>{};

  for (final tile in tiles) {
    final layers = decodeVectorTile(tile.data);
    for (final layer in layers) {
      final e = layer.extent.toDouble();
      final ox = tile.x * e, oy = tile.y * e;
      if (layer.name == "airports") {
        for (final f in layer.features) {
          final id = f.tags["source_id"]?.toString();
          if (id == null || airports.containsKey(id) || f.geometry.isEmpty || f.geometry.first.isEmpty) continue;
          final p = f.geometry.first.first;
          // Points in the buffer belong to the neighboring tile
          if (p.x < 0 || p.y < 0 || p.x >= e || p.y >= e) continue;
          final airport = _airportOf(id, f.tags, _toLatLng(ox + p.x, oy + p.y, layer.extent, tile.z));
          if (airport != null) airports[id] = airport;
        }
      } else if (layer.name == "airspaces") {
        for (final f in layer.features) {
          final id = f.tags["source_id"]?.toString();
          if (id == null || f.type != 3 || f.geometry.isEmpty) continue;
          tagsOf.putIfAbsent(id, () => f.tags);
          extentOf.putIfAbsent(id, () => (layer.extent, tile.z));
          // Outer rings wind the same way as the first; the others are holes, which we don't draw
          final outerSign = _signedArea(f.geometry.first).sign;
          for (final ring in f.geometry) {
            if (ring.length < 3 || _signedArea(ring).sign != outerSign) continue;
            final global = [for (final p in ring) Point(ox + p.x, oy + p.y)];
            final pieces = _piecesOf(global, ox, oy, ox + e, oy + e);
            closedOf.putIfAbsent(id, () => []).addAll(pieces.closed);
            chainsOf.putIfAbsent(id, () => []).addAll(pieces.chains);
          }
        }
      }
    }
  }

  final airspaces = <Airspace>[];
  for (final MapEntry(key: id, value: tags) in tagsOf.entries) {
    final lower = _limit(tags, "lower_limit"), upper = _limit(tags, "upper_limit");
    if (lower == null || upper == null) continue;
    final (extent, z) = extentOf[id]!;
    final rings = [...?closedOf[id], ..._joinChains(chainsOf[id] ?? [])];
    for (int i = 0; i < rings.length; i++) {
      final points = [for (final p in rings[i]) _toLatLng(p.x, p.y, extent, z)];
      if (points.length > 1 && points.first == points.last) points.removeLast();
      if (points.length < 3) continue;
      final simplified = simplifyRing(points, _simplifyTolerance);
      airspaces.add(Airspace(
          // The core API's id (when the tiles were made), so the same airspace from another download replaces this one
          id: i == 0 ? id : "${id}_$i",
          name: tags["name"]?.toString() ?? "",
          type: _airspaceTypes[tags["type"]?.toString().toLowerCase()] ?? 0,
          icaoClass: _icaoClasses[tags["icao_class"]?.toString().toLowerCase()] ?? 8,
          lower: lower,
          upper: upper,
          points: simplified.length >= 3 ? simplified : points));
    }
  }
  return (airspaces: airspaces, airports: airports.values.toList());
}

final _elevationRe = RegExp(r"(-?\d+(?:\.\d+)?) m MSL");
final _frequencyRe = RegExp(r"(\d{3}\.\d{2,3}) MHz");

AirportInfo? _airportOf(String id, Map<String, Object?> tags, LatLng latlng) {
  final label = tags["name_label"]?.toString() ?? "";
  final full = tags["name_label_full"]?.toString() ?? label;
  final elevation = _elevationRe.firstMatch(label)?.group(1);
  // First word of the label is the identifier when there's no ICAO / IATA code ("53CL 401 m MSL")
  final firstLine = label.split("\n").first;
  final ident = _elevationRe.hasMatch(firstLine) ? firstLine.split(" ").first : null;
  final code = [tags["icao_code"], tags["iata_code"], ident]
      .whereType<String>()
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .firstOrNull;
  final frequency = _frequencyRe.firstMatch(full)?.group(1);
  return AirportInfo(
      id: id,
      name: tags["name"]?.toString() ?? "",
      code: code,
      type: _airportTypes[tags["type"]?.toString().toLowerCase()] ?? 0,
      latlng: latlng,
      elevation: elevation == null ? null : double.tryParse(elevation),
      // The tiles only give the main frequency, without its type
      frequencies: [if (frequency != null) AirportFrequency(value: frequency, type: 16, primary: true)]);
}

// --------------------------------------------------------------------------------------------
// Download
// --------------------------------------------------------------------------------------------

/// Download the tiles covering [bounds] and read them. Null if any tile fails (or takes longer than [timeout]), so a
/// partial area is never saved.
Future<({List<Airspace> airspaces, List<AirportInfo> airports})?> fetchOpenAipTiles(LatLngBoundsSimple bounds,
    {required String apiKey, http.Client? client, Duration timeout = const Duration(seconds: 20)}) async {
  final httpClient = client ?? http.Client();
  try {
    final coords = openAipTilesFor(bounds);
    final tiles = <OpenAipTile>[];
    for (int i = 0; i < coords.length; i += _parallelTiles) {
      final batch = coords.skip(i).take(_parallelTiles);
      final results = await Future.wait(batch.map((c) async {
        final (x, y) = c;
        final response = await httpClient
            .get(Uri.parse("$_tileUrl/$openAipTileZoom/$x/$y.pbf"), headers: {"x-openaip-api-key": apiKey})
            .timeout(timeout);
        if (response.statusCode == 204 || response.statusCode == 404) {
          return (x: x, y: y, z: openAipTileZoom, data: Uint8List(0));
        }
        if (response.statusCode != 200) return response.statusCode;
        return (x: x, y: y, z: openAipTileZoom, data: response.bodyBytes);
      }));
      final failed = results.whereType<int>();
      if (failed.isNotEmpty) {
        error("OpenAIP tiles failed",
            errorMessage: "HTTP ${failed.first}", attributes: {"statusCode": failed.first.toString()});
        return null;
      }
      tiles.addAll(results.whereType<OpenAipTile>());
    }
    debugPrint("OpenAIP: read ${tiles.length} tiles");
    return await compute(parseOpenAipTiles, tiles);
  } catch (err, trace) {
    error("OpenAIP tiles failed", errorMessage: err.toString(), errorStackTrace: trace);
    return null;
  } finally {
    if (client == null) httpClient.close();
  }
}
