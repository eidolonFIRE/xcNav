import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:xcnav/datadog.dart';
import 'package:xcnav/models/airport_info.dart';
import 'package:xcnav/models/airspace.dart';
import 'package:xcnav/secrets.dart';
import 'package:xcnav/services/openaip_store.dart';
import 'package:xcnav/services/openaip_tiles.dart';
import 'package:xcnav/settings_service.dart';
import 'package:xcnav/util.dart';

/// Loads airspace and airports around the pilot and the map view from OpenAIP.
///
/// The core API (v2) no longer answers area queries, so airspace comes from the vector map tiles (see
/// `openaip_tiles.dart`). The tiles also say which airports are in the area, and the core API gives them whole by id.
///
/// Downloads are kept in an ObjectBox database ([OpenAipStore]) that grows as the pilot flies new areas, so the data
/// is available offline and between app uses.
///
/// https://docs.openaip.net/?urls.primaryName=Core%20API
class OpenAipService with ChangeNotifier {
  static const _apiUrl = "https://api.core.openaip.net/api";

  /// Database folder in the app documents directory
  static const _dbFolder = "openaip";

  /// Fetch radius around the pilot
  static const fetchRadius = 150000.0;

  /// Refetch once we're this far from the center of every fresh download
  static const refetchDistance = 75000.0;

  /// Downloads are refreshed after this long. (Old data is still used if the refresh fails.)
  static const maxAge = Duration(days: 30);

  /// Wait after a failed download. Doubles on each failure, up to [maxRetryInterval].
  static const retryInterval = Duration(minutes: 10);
  static const maxRetryInterval = Duration(hours: 2);
  static const _nextAttemptKey = "openaip.nextAttempt";

  /// The API rate limit (429) clears within seconds, so retry a request a few times before giving up.
  static const _rateLimitRetries = 3;

  /// Load cached items this far around the pilot into memory
  static const loadRadius = 150000.0;

  /// Reload from the database once we're this far from the last load center
  static const reloadDistance = 25000.0;

  /// Check for a fresh download around the pilot at most this often. ([refresh] is called on every map frame.)
  static const _pilotCheckInterval = Duration(seconds: 10);

  /// Items asked for in one core API request (by id). Keeps the URL under 3 KB.
  static const _idsPerRequest = 100;

  /// Download around the map view only when zoomed in this far (where airports show), so scrolling over a zoomed
  /// out map doesn't download the whole country.
  static const viewMinZoom = 8.0;

  final String apiKey;
  final http.Client? _client;

  /// Wait before retrying a rate limited (429) request
  final Duration rateLimitWait;

  /// Give up on a request after this long (a weak or missing connection), and try again later
  final Duration requestTimeout;

  /// Wait for the map to stop moving before loading or downloading around it
  final Duration viewSettle;

  /// At most one download for the map view this often, so scrolling around doesn't get us blocked by OpenAIP
  final Duration viewFetchInterval;

  /// Airports are shown on the map. When they're hidden, only airspace is downloaded.
  final bool Function() airportsShown;

  OpenAipStore? _store;

  /// Defaults to an in-memory store until [init] opens the database.
  OpenAipStore get store => _store ??= MemoryOpenAipStore();

  /// Relevant airspaces near the pilot, ready to draw
  List<Airspace> airspaces = [];

  /// Relevant airports near the pilot, ready to draw
  List<AirportInfo> airports = [];

  /// Where items were last loaded around the pilot
  LatLng? _pilotCenter;

  /// Where items were last loaded around the map view
  LatLng? _viewCenter;

  Timer? _viewTimer;
  DateTime? _lastViewFetch;
  DateTime? _lastPilotCheck;

  /// Bumped on each load, so an older one finishing late doesn't overwrite a newer one
  int _loadGeneration = 0;

  /// Saved data changed since the last load, so listeners need it even if the same items are in view
  bool _dataChanged = false;

  /// A download is running
  bool _busy = false;

  /// Don't download before this. (Persisted so app restarts don't hammer the API after a failure.)
  DateTime? _nextAttempt;
  Duration _retryDelay = retryInterval;

  /// From the `Retry-After` header of a 429 response
  Duration? _retryAfter;

  OpenAipService(
      {String? apiKey,
      http.Client? client,
      OpenAipStore? store,
      this.rateLimitWait = const Duration(seconds: 10),
      this.requestTimeout = const Duration(seconds: 20),
      this.viewSettle = const Duration(seconds: 2),
      this.viewFetchInterval = const Duration(minutes: 1),
      bool Function()? airportsShown})
      : apiKey = apiKey ?? aipClientToken,
        _client = client,
        _store = store,
        airportsShown = airportsShown ?? (() => true);

  bool get _hasKey => apiKey.isNotEmpty && apiKey != "unset";

  /// Open the database. Falls back to an in-memory cache if it can't be opened.
  Future init() async {
    try {
      final next = (await SharedPreferences.getInstance()).getInt(_nextAttemptKey);
      if (next != null) _nextAttempt = DateTime.fromMillisecondsSinceEpoch(next);
    } catch (err, trace) {
      error("Couldn't load OpenAIP retry time", errorMessage: err.toString(), errorStackTrace: trace);
    }
    if (_store != null) return;
    try {
      _store = await ObjectBoxOpenAipStore.open("${(await getApplicationDocumentsDirectory()).path}/$_dbFolder");
      debugPrint("OpenAIP cache: ${store.airspaceCount} airspaces, ${store.airportCount} airports, "
          "${store.areaCount} areas.");
    } catch (err, trace) {
      error("Couldn't open OpenAIP database", errorMessage: err.toString(), errorStackTrace: trace);
      _store = MemoryOpenAipStore();
    }
  }

  /// Cheap to call often. Loads from the database when the pilot has moved, and downloads from OpenAIP when there's
  /// no fresh download near [center]. Never blocks the UI: database and network work run in the background.
  Future refresh(LatLng center) async {
    if (_busy) return;
    final moved = _pilotCenter == null || latlngCalc.distance(_pilotCenter!, center) > reloadDistance;
    final now = clock.now();
    if (!moved && _lastPilotCheck != null && now.difference(_lastPilotCheck!).abs() < _pilotCheckInterval) return;
    _lastPilotCheck = now;
    _busy = true;
    try {
      // Callers are often in build(), so don't notify listeners synchronously.
      await Future.microtask(() {});
      if (moved) {
        _pilotCenter = center;
        await _load();
      }
      if (_needsDownload(center)) await _downloadAround(center);
    } catch (err, trace) {
      error("OpenAIP refresh failed", errorMessage: err.toString(), errorStackTrace: trace);
    } finally {
      _busy = false;
    }
  }

  /// Cheap to call on every map move. Once the map has rested for [viewSettle], loads items around [center] from the
  /// database too, and when zoomed in to [viewMinZoom], downloads there if there's no fresh download nearby.
  void showView(LatLng center, double zoom) {
    _viewTimer?.cancel();
    _viewTimer = Timer(viewSettle, () => _refreshView(center, zoom));
  }

  /// The map is gone: drop any pending load or download for it. (What's loaded stays until the next load.)
  void hideView() {
    _viewTimer?.cancel();
    _viewTimer = null;
  }

  Future _refreshView(LatLng center, double zoom) async {
    try {
      if (_viewCenter == null || latlngCalc.distance(_viewCenter!, center) > reloadDistance) {
        _viewCenter = center;
        await _load();
      }
    } catch (err, trace) {
      error("OpenAIP map view load failed", errorMessage: err.toString(), errorStackTrace: trace);
      return;
    }
    if (zoom < viewMinZoom || !_needsDownload(center)) return;
    final wait =
        _lastViewFetch == null ? Duration.zero : _lastViewFetch!.add(viewFetchInterval).difference(clock.now());
    if (_busy || wait > Duration.zero) {
      // Try again later, unless the map moves on first
      _viewTimer?.cancel();
      _viewTimer = Timer(_busy ? viewSettle : wait, () => _refreshView(center, zoom));
      return;
    }
    _busy = true;
    _lastViewFetch = clock.now();
    try {
      await _downloadAround(center);
    } finally {
      _busy = false;
    }
  }

  /// There's a key, no fresh download near [center] (with airports, if they're shown), and we're not backing off
  bool _needsDownload(LatLng center) =>
      _hasKey &&
      store.areaNear(center, refetchDistance, clock.now().subtract(maxAge), withAirports: airportsShown()) == null &&
      (_nextAttempt == null || !clock.now().isBefore(_nextAttempt!));

  /// Download [fetchRadius] around [center] and save it. The caller holds [_busy].
  Future _downloadAround(LatLng center) async {
    try {
      final fetched = await fetchArea(LatLngBoundsSimple.around(center, fetchRadius), withAirports: airportsShown());
      if (fetched == null) {
        _backOff();
      } else {
        _retryDelay = retryInterval;
        _setNextAttempt(null);
        debugPrint("Fetched ${fetched.airspaces.length} airspaces, ${fetched.airports?.length} airports.");
        await store.putDownloadAsync(
            center: center,
            radius: fetchRadius,
            downloadedAt: clock.now(),
            // Store everything, so changes to what's relevant apply to cached data too.
            airspaces: fetched.airspaces,
            airports: fetched.airports);
        _dataChanged = true;
        await _load();
      }
    } catch (err, trace) {
      error("OpenAIP refresh failed", errorMessage: err.toString(), errorStackTrace: trace);
      _backOff();
    }
  }

  /// Wait longer after each failure, or as long as the server asks.
  void _backOff() {
    final retryAfter = _retryAfter;
    _retryAfter = null;
    final delay = retryAfter != null && retryAfter > _retryDelay ? retryAfter : _retryDelay;
    _retryDelay = _retryDelay * 2 > maxRetryInterval ? maxRetryInterval : _retryDelay * 2;
    debugPrint("OpenAIP: retry in ${delay.inMinutes} min");
    _setNextAttempt(clock.now().add(delay));
  }

  void _setNextAttempt(DateTime? time) {
    _nextAttempt = time;
    SharedPreferences.getInstance().then((prefs) {
      if (time == null) {
        prefs.remove(_nextAttemptKey);
      } else {
        prefs.setInt(_nextAttemptKey, time.millisecondsSinceEpoch);
      }
    }).catchError((err, trace) {
      error("Couldn't save OpenAIP retry time", errorMessage: err.toString(), errorStackTrace: trace);
    });
  }

  /// Download airspace and airports for an offline map area (and at least [fetchRadius] around its middle, so
  /// the saved area counts as a fresh download there). True when saved.
  Future<bool> downloadArea(LatLngBoundsSimple area) async {
    if (!_hasKey) return false;
    // Wait for a download around the pilot to finish, so the two don't write over each other
    while (_busy) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    _busy = true;
    try {
      final center = LatLng((area.north + area.south) / 2, (area.east + area.west) / 2);
      final around = LatLngBoundsSimple.around(center, fetchRadius);
      final bounds = LatLngBoundsSimple(max(area.north, around.north), min(area.south, around.south),
          max(area.east, around.east), min(area.west, around.west));
      final fetched = await fetchArea(bounds, withAirports: airportsShown());
      if (fetched == null) return false;
      debugPrint("Offline airspace: ${fetched.airspaces.length} airspaces, ${fetched.airports?.length} airports.");
      await store.putDownloadAsync(
          center: center,
          // Old items are only dropped inside this circle, so keep it inside what was downloaded
          radius: min(latlngCalc.distance(center, LatLng(bounds.north, center.longitude)),
              latlngCalc.distance(center, LatLng(center.latitude, bounds.east))),
          downloadedAt: clock.now(),
          airspaces: fetched.airspaces,
          airports: fetched.airports);
      _dataChanged = true;
      await _load();
      return true;
    } catch (err, trace) {
      error("OpenAIP area download failed", errorMessage: err.toString(), errorStackTrace: trace);
      return false;
    } finally {
      _busy = false;
    }
  }

  /// Pull cached items around the pilot and the map view from the database (in the background). Listeners are only
  /// told when something changed, since redrawing every airspace is costly.
  Future _load() async {
    final centers = [_pilotCenter, _viewCenter].whereType<LatLng>();
    if (centers.isEmpty) return;
    final generation = ++_loadGeneration;
    final items = await store.itemsInAsync([for (final c in centers) LatLngBoundsSimple.around(c, loadRadius)]);
    // A newer load is on its way
    if (generation != _loadGeneration) return;
    final newAirspaces = items.airspaces.where((e) => e.isRelevant).toList();
    final newAirports = items.airports.where((e) => e.isRelevant).toList();
    if (!_dataChanged && _sameIds(airspaces, newAirspaces) && _sameIds(airports, newAirports)) return;
    _dataChanged = false;
    airspaces = newAirspaces;
    airports = newAirports;
    notifyListeners();
  }

  static bool _sameIds(List<dynamic> a, List<dynamic> b) =>
      a.length == b.length && a.map((e) => e.id).toSet().containsAll(b.map((e) => e.id));

  /// Delete all cached OpenAIP data
  void clear() {
    store.clear();
    airspaces = [];
    airports = [];
    _pilotCenter = null;
    _viewCenter = null;
    _viewTimer?.cancel();
    _lastViewFetch = null;
    _lastPilotCheck = null;
    _loadGeneration++;
    _dataChanged = false;
    _retryDelay = retryInterval;
    _setNextAttempt(null);
    notifyListeners();
  }

  /// Airspaces containing [point]
  List<Airspace> airspacesAt(LatLng point) => airspaces.where((e) => e.containsPoint(point)).toList();

  /// Airspace and airports in [bounds]. Without [withAirports], airports is null (and the core API isn't used).
  /// Returns null on failure.
  Future<({List<Airspace> airspaces, List<AirportInfo>? airports})?> fetchArea(LatLngBoundsSimple bounds,
      {bool withAirports = true}) async {
    final client = _client ?? http.Client();
    try {
      final fromTiles = await fetchOpenAipTiles(bounds, apiKey: apiKey, client: client, timeout: requestTimeout);
      if (fromTiles == null) return null;
      if (!withAirports) return (airspaces: fromTiles.airspaces, airports: null);
      // The tiles only have an airport's main frequency, so get the airports whole. (Tower or not comes from these.)
      final fetchedAirports = await fetchAirports(fromTiles.airports.map((e) => e.id), client: client);
      if (fetchedAirports == null) return null;
      final byId = {for (final e in fetchedAirports) e.id: e};
      return (
        airspaces: fromTiles.airspaces,
        // Keep what the tiles have for any the core API didn't return
        airports: [for (final e in fromTiles.airports) byId[e.id] ?? e],
      );
    } finally {
      if (_client == null) client.close();
    }
  }

  /// Fetch airports by core API id. Returns null on failure.
  Future<List<AirportInfo>?> fetchAirports(Iterable<String> ids, {http.Client? client}) =>
      _fetchAll("airports", ids, AirportInfo.fromOpenAip, client: client);

  Future<List<T>?> _fetchAll<T extends Object>(
      String endpoint, Iterable<String> ids, T? Function(Map<String, dynamic>) parse,
      {http.Client? client}) async {
    final httpClient = client ?? _client ?? http.Client();
    try {
      final List<T> results = [];
      final all = ids.toList();
      for (int i = 0; i < all.length; i += _idsPerRequest) {
        final chunk = all.skip(i).take(_idsPerRequest).toList();
        final uri = Uri.parse("$_apiUrl/$endpoint").replace(queryParameters: {
          "id": chunk,
          "limit": chunk.length.toString(),
        });
        var response = await httpClient
            .get(uri, headers: {"x-openaip-api-key": apiKey, "Accept": "application/json"}).timeout(requestTimeout);
        for (int retry = 1;
            retry <= _rateLimitRetries && response.statusCode == 429 && response.headers["retry-after"] == null;
            retry++) {
          debugPrint("OpenAIP: rate limited ($endpoint), retry $retry");
          await Future.delayed(rateLimitWait * retry);
          response = await httpClient
              .get(uri, headers: {"x-openaip-api-key": apiKey, "Accept": "application/json"}).timeout(requestTimeout);
        }
        if (response.statusCode != 200) {
          if (response.statusCode == 429) {
            final seconds = int.tryParse(response.headers["retry-after"] ?? "");
            if (seconds != null) _retryAfter = Duration(seconds: seconds);
          }
          error("OpenAIP fetch failed", errorMessage: "HTTP ${response.statusCode} ($endpoint)", attributes: {
            "endpoint": endpoint,
            "statusCode": response.statusCode.toString(),
            "body": response.body.length > 300 ? response.body.substring(0, 300) : response.body,
          });
          return null;
        }
        // Responses can be several MB, so parse off the UI thread.
        results.addAll(await compute(_parseItems<T>, (body: response.body, parse: parse)));
      }
      return results;
    } catch (err, trace) {
      error("OpenAIP fetch failed",
          errorMessage: err.toString(), errorStackTrace: trace, attributes: {"endpoint": endpoint});
      return null;
    } finally {
      if (client == null && _client == null) httpClient.close();
    }
  }
}

List<T> _parseItems<T extends Object>(({String body, T? Function(Map<String, dynamic>) parse}) args) {
  final items = jsonDecode(args.body)["items"] as List? ?? [];
  return items.whereType<Map<String, dynamic>>().map(args.parse).nonNulls.toList();
}

final openAipService = OpenAipService(airportsShown: () => settingsMgr.showAirports.value);
