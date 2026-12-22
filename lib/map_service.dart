import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:intl/intl.dart';
import 'package:flutter_map_tile_caching/flutter_map_tile_caching.dart';
import 'package:path_provider/path_provider.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:xcnav/datadog.dart';
import 'package:xcnav/dem_service.dart';
import 'package:xcnav/secrets.dart';
import 'package:xcnav/services/openaip_service.dart';

enum MapTileSrc {
  topo,
  sectional,
  satellite,
  // airspace,
  // airports,
}

bool mapServiceIsInit = false;

/// Shared client for map tile providers. Tile layers are cached and reused across map widgets, and FMTC closes
/// its auto-created client when any widget using the layer disposes. Passing our own client keeps it open.
final _tileHttpClient = IOClient(HttpClient()..userAgent = null);

TileProvider? _makeTileProvider(String instanceName) {
  debugPrint("------ make tile provider \"$instanceName\" ----");
  if (!mapServiceIsInit) return null;
  try {
    // Other stores (offline map downloads) are read-only fallbacks. Tiles are matched by URL, so there's no cross-talk.
    return FMTCTileProvider(
        stores: {instanceName: BrowseStoreStrategy.readUpdateCreate},
        otherStoresStrategy: BrowseStoreStrategy.read,
        httpClient: _tileHttpClient);
  } catch (e, trace) {
    error("FMTC: Error making tile provider",
        errorMessage: e.toString(), errorStackTrace: trace, attributes: {"layerName": instanceName});
    return null;
  }
}

final Map<MapTileSrc, TileLayer> _tileLayersCache = {};

bool _fetchingVfrVersion = false;
DateTime? _lastVfrVersionFetch;
String? _vfrVersion;

const _vfrVersionPrefsKey = "vfrEdition";

/// Current VFR sectional chart edition (eg. "2026-10-29"). Part of the sectional tile URL.
String? get vfrVersion => _vfrVersion;

/// Shallowest zoom level each tile source actually serves
int mapTileMinNativeZoom(MapTileSrc src) {
  switch (src) {
    case MapTileSrc.sectional:
      return 4;
    case MapTileSrc.satellite:
    case MapTileSrc.topo:
      return 0;
  }
}

/// Deepest zoom level each tile source actually serves
int mapTileMaxNativeZoom(MapTileSrc src) {
  switch (src) {
    case MapTileSrc.sectional:
      return 12;
    case MapTileSrc.satellite:
      return 19;
    case MapTileSrc.topo:
      return 16;
  }
}

String _getUrlTemplate(MapTileSrc src) {
  switch (src) {
    case MapTileSrc.sectional:
      return '$maptilesVfrUrl${_vfrVersion ?? "unknown"}/{z}/{x}/{y}.png';
    case MapTileSrc.satellite:
      return 'http://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}';
    case MapTileSrc.topo:
      return "https://tile.opentopomap.org/{z}/{x}/{y}.png";
  }
}

TileLayer _buildMapTileLayer(MapTileSrc tileSrc) {
  final tileName = tileSrc.toString().split(".").last;
  switch (tileSrc) {
    case MapTileSrc.sectional:
      return TileLayer(
        urlTemplate: _getUrlTemplate(tileSrc),
        tileProvider: _makeTileProvider(tileName),
        minNativeZoom: mapTileMinNativeZoom(tileSrc),
        maxNativeZoom: mapTileMaxNativeZoom(tileSrc),
        panBuffer: 0,
        evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
        errorTileCallback: (tile, error, stackTrace) {
          fetchVFRversion();
          debugPrint("$tileName: error: ${tile.imageInfo?.debugLabel ?? "?"}, $error, $stackTrace");
        },
      );
    case MapTileSrc.satellite:
      return TileLayer(
        urlTemplate: _getUrlTemplate(tileSrc),
        tileProvider: _makeTileProvider(tileName),
        maxNativeZoom: mapTileMaxNativeZoom(tileSrc),
        minZoom: 2,
        panBuffer: 0,
        evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
        errorTileCallback: (tile, error, stackTrace) {
          debugPrint("$tileName: error: $tile, $error, $stackTrace");
        },
      );
    // https://docs.openaip.net/?urls.primaryName=Tiles%20API
    // case MapTileSrc.airspace:
    //   return TileLayer(
    //     urlTemplate: 'https://api.tiles.openaip.net/api/data/airspaces/{z}/{x}/{y}.png?apiKey={apiKey}',
    //     tileProvider: _makeTileProvider(tileName),
    //     backgroundColor: Colors.transparent,
    //     // maxZoom: 11,
    //     maxNativeZoom: 11,
    //     minZoom: 7,
    //     additionalOptions: const {"apiKey": aipClientToken},
    //     evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
    //     errorTileCallback: (tile, error, stackTrace) {
    //       debugPrint("$tileName: error: $tile, $error, $stackTrace");
    //     },
    //   );
    // case MapTileSrc.airports:
    //   return TileLayer(
    //     urlTemplate: 'https://api.tiles.openaip.net/api/data/airports/{z}/{x}/{y}.png?apiKey={apiKey}',
    //     tileProvider: _makeTileProvider(tileName),
    //     backgroundColor: Colors.transparent,
    //     maxZoom: 11,
    //     minZoom: 9,
    //     additionalOptions: const {"apiKey": aipClientToken},
    //     evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
    //     errorTileCallback: (tile, error, stackTrace) {
    //       debugPrint("$tileName: error: $tile, $error, $stackTrace");
    //     },
    //   );
    case MapTileSrc.topo:
      return TileLayer(
        urlTemplate: _getUrlTemplate(tileSrc),
        // urlTemplate: "https://tile.tracestrack.com/topo__/{z}/{x}/{y}.png?key={apiKey}",
        // fallbackUrl: 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Topo_Map/MapServer/tile/{z}/{y}/{x}',
        // urlTemplate: "https://s3.amazonaws.com/elevation-tiles-prod/terrarium/{z}/{x}/{y}.png", // Use this line to test seeing the elevation map
        tileProvider: _makeTileProvider(tileName),
        maxNativeZoom: mapTileMaxNativeZoom(tileSrc),
        panBuffer: 0,
        // minZoom: 2,
        // additionalOptions: const {"apiKey": "d9344714a8fbf28773ce4c955ea8adfb"},
        evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
        errorTileCallback: (tile, error, stackTrace) {
          debugPrint("$tileName: error: $tile, $error, $stackTrace");
        },
      );
  }
}

/// Bare tile layer for bulk downloading / counting tiles. Must match the URL scheme of [getMapTileLayer].
TileLayer mapTileDownloadLayer(MapTileSrc tileSrc) => TileLayer(urlTemplate: _getUrlTemplate(tileSrc));

TileLayer _getCachedTileLayer(MapTileSrc tileSrc) {
  if (_tileLayersCache.containsKey(tileSrc)) {
    return _tileLayersCache[tileSrc]!;
  } else {
    final newTileLayer = _buildMapTileLayer(tileSrc);
    _tileLayersCache[tileSrc] = newTileLayer;
    return newTileLayer;
  }
}

/// Map layer(s) to render for a tile source.
/// Sectional tiles are transparent outside chart coverage, so topo is drawn underneath.
Widget getMapTileLayer(MapTileSrc tileSrc) {
  if (tileSrc == MapTileSrc.sectional) {
    return Stack(
      fit: StackFit.expand,
      children: [_getCachedTileLayer(MapTileSrc.topo), _getCachedTileLayer(MapTileSrc.sectional)],
    );
  }
  return _getCachedTileLayer(tileSrc);
}

final Map<MapTileSrc, Image> mapTileThumbnails = {
  MapTileSrc.topo: Image.asset(
    "assets/images/topo.png",
    filterQuality: FilterQuality.high,
    fit: BoxFit.cover,
  ),
  MapTileSrc.sectional: Image.asset(
    "assets/images/sectional.png",
    filterQuality: FilterQuality.high,
    fit: BoxFit.cover,
  ),
  MapTileSrc.satellite: Image.asset(
    "assets/images/satellite.png",
    filterQuality: FilterQuality.high,
    fit: BoxFit.cover,
  ),
  // MapTileSrc.airspace: Image.asset(
  //   "assets/images/sectional.png",
  //   filterQuality: FilterQuality.high,
  //   fit: BoxFit.cover,
  // ),
  // MapTileSrc.airports: Image.asset(
  //   "assets/images/sectional.png",
  //   filterQuality: FilterQuality.high,
  //   fit: BoxFit.cover,
  // )
};

/// Fetch the current sectional edition from the tile server's `current.json`.
/// Throttled since tile errors also trigger this.
Future fetchVFRversion() async {
  if (_fetchingVfrVersion) return;
  if (_lastVfrVersionFetch != null && clock.now().difference(_lastVfrVersionFetch!) < const Duration(minutes: 1)) {
    return;
  }
  _fetchingVfrVersion = true;
  _lastVfrVersionFetch = clock.now();
  try {
    final resp = await http.get(Uri.parse("${maptilesVfrUrl}current.json")).timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) {
      error("Failed to fetch VFR map version", errorMessage: "HTTP ${resp.statusCode}");
      return;
    }
    final edition = jsonDecode(resp.body)["edition"];
    if (edition is String && edition.isNotEmpty) {
      debugPrint("Fetched VFR map version: $edition");
      if (edition != _vfrVersion) {
        _vfrVersion = edition;
        // Rebuild the layer with the new URL next time it's requested
        _tileLayersCache.remove(MapTileSrc.sectional);
      }
      (await SharedPreferences.getInstance()).setString(_vfrVersionPrefsKey, edition);
    }
  } catch (e, trace) {
    error("Failed to fetch VFR map version", errorMessage: e.toString(), errorStackTrace: trace);
  } finally {
    _fetchingVfrVersion = false;
  }
}

Future initVFRversion() async {
  final prefs = await SharedPreferences.getInstance();
  final cached = prefs.getString(_vfrVersionPrefsKey);
  if (cached != null) {
    _vfrVersion = cached;
    debugPrint("Loaded VFR map version: $_vfrVersion");
    // Check for a newer edition in the background
    fetchVFRversion();
  } else {
    await fetchVFRversion();
  }
}

Future initMapCache() async {
  await initVFRversion();

  await FMTCObjectBoxBackend().initialise(rootDirectory: (await getApplicationDocumentsDirectory()).path);

  for (final tileSrc in mapTileThumbnails.keys) {
    final tileName = tileSrc.toString().split(".").last;
    final store = FMTCStore(tileName);
    await store.manage.create();
    await store.metadata.set(key: 'sourceURL', value: _getUrlTemplate(tileSrc));
    // Do a regular purge of old tiles
    store.manage.removeTilesOlderThan(expiry: clock.now().subtract(const Duration(days: 16)));
  }

  await initDemCache();

  mapServiceIsInit = true;
}

String asReadableSize(double value) {
  if (value <= 0) return '0 B';
  final List<String> units = ['B', 'kB', 'MB', 'GB', 'TB'];
  final int digitGroups = (log(value) / log(1024)).round();
  return '${NumberFormat('#,##0.#').format(value / pow(1024, digitGroups))} ${units[digitGroups]}';
}

Future<String> getMapTileCacheSize() async {
  final sum = await FMTCRoot.stats.realSize * 1000;
  return asReadableSize(sum);
}

void emptyMapTileCache() {
  // Empty elevation map cache
  const demStore = FMTCStore("dem");
  debugPrint("Clear Map Cache: dem");
  demStore.manage.reset();

  // Empty standard map caches
  for (final tileSrc in mapTileThumbnails.keys) {
    final tileName = tileSrc.toString().split(".").last;
    final store = FMTCStore(tileName);
    debugPrint("Clear Map Cache: $tileName");
    store.manage.reset();
  }

  // Empty airspace / airports
  debugPrint("Clear Map Cache: OpenAIP");
  openAipService.clear();
}
