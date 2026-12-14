// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:xcnav/datadog.dart';
import 'package:xcnav/models/tfr.dart';
import 'package:xcnav/util.dart';

final dateFormat = DateFormat("mm/dd/yyyy");
const _maxDistance = 600 * 1609.344;

List<TFR>? _loadedTFRs;
DateTime? _loadedTFRsTime;
DateTime? _lastFetched;

/// Get TFRs, if not already loaded, fetch from online resource.
Future<List<TFR>?> getTFRs(LatLng center) async {
  if (_loadedTFRsTime == null || _loadedTFRsTime!.isBefore(clock.now().subtract(const Duration(hours: 2)))) {
    // check cache
    final cached = await getCachedTFRs();

    if (cached != null && _loadedTFRs == null) {
      _loadedTFRs = cached;
      debugPrint("Loaded ${_loadedTFRs?.length} TFRs from cache.");
      _loadedTFRsTime = clock.now();
    } else {
      // try fetch
      final fetched = (await _fetchTfrs(center))?.nonNulls.toList();
      if (fetched != null) {
        _loadedTFRs = fetched;
        debugPrint("Fetched ${_loadedTFRs?.length} TFRs.");
        _loadedTFRsTime = clock.now();
        saveTFRsCache(fetched);
      }
    }
  }
  return _loadedTFRs;
}

/// Best effort to return currently loaded TFRs synchronously.
List<TFR>? getLoadedTFRs() {
  return _loadedTFRs;
}

Future<List<TFR>?> getCachedTFRs() async {
  final prefs = await SharedPreferences.getInstance();
  if (DateTime.fromMillisecondsSinceEpoch(prefs.getInt("tfr_cache.time") ?? clock.now().millisecondsSinceEpoch)
      .isBefore(clock.now().subtract(const Duration(hours: 10)))) {
    try {
      final data = prefs.getStringList("tfr_cache.data");
      if (data != null) {
        List<TFR> tfrs = [];
        for (final each in data) {
          final parsed = jsonDecode(each);
          tfrs.add(TFR.fromJson(parsed));
        }
        return tfrs;
      } else {
        // no data
        return null;
      }
    } catch (err, trace) {
      error("Couldn't load TFR cache", errorMessage: err.toString(), errorStackTrace: trace);
      return null;
    }
  } else {
    // data no longer valid
    return null;
  }
}

void saveTFRsCache(List<TFR>? data) async {
  if (data != null && data.isNotEmpty) {
    final prefs = await SharedPreferences.getInstance();
    prefs.setInt("tfr_cache.time", clock.now().millisecondsSinceEpoch);
    prefs.setStringList("tfr_cache.data", data.map((e) => jsonEncode(e.toJson())).toList());
  }
}

/// Helper to DateFormat
extension DateFormatTryParse on DateFormat {
  DateTime? tryParse(String inputString, [bool utc = false]) {
    try {
      return parse(inputString, utc);
    } on FormatException {
      return null;
    }
  }
}

/// Every current FAA TFR, one file, rebuilt hourly from tfr.faa.gov with each area's polygon
/// (circles already drawn out), floor/ceiling and effective/expiry times in UTC.
/// https://github.com/Mattbusel/faa-tfr-geojson
///
/// The FAA's own list page (`/tfr2/list.jsp`) now redirects to the tfr3 single-page app and
/// `/save_pages/detail_*.xml` answers 404, so scraping them returns no TFRs.
const tfrFeedUrl = "https://github.com/Mattbusel/faa-tfr-geojson/releases/latest/download/tfr.json";

/// Parse the `tfr.json` feed into one [TFR] per area that has a shape, keeping those
/// with any point within [maxDistance] meters of [center].
List<TFR> parseTfrFeed(String body, LatLng center, {double maxDistance = _maxDistance}) {
  final List<TFR> tfrs = [];
  final feed = jsonDecode(body) as Map<String, dynamic>;
  for (final tfr in (feed["tfrs"] as List<dynamic>? ?? [])) {
    for (final area in ((tfr as Map<String, dynamic>)["areas"] as List<dynamic>? ?? [])) {
      try {
        final parsed = TFR.fromFeed(tfr, area as Map<String, dynamic>);
        if (parsed.shapes.any((shape) => shape.any((p) => latlngCalc.distance(center, p) < maxDistance))) {
          tfrs.add(parsed);
        }
      } catch (err, trace) {
        error("Couldn't parse TFR",
            errorMessage: err.toString(), errorStackTrace: trace, attributes: {"notamId": tfr["notam_id"]});
      }
    }
  }
  return tfrs;
}

/// Fetch current TFRs near [center].
Future<List<TFR?>?> _fetchTfrs(LatLng center) async {
  if (_lastFetched != null && (_lastFetched?.isAfter(clock.now().subtract(const Duration(minutes: 10))) ?? true)) {
    // Fetching too soon since last request.
    return null;
  }
  _lastFetched = clock.now();

  try {
    final response = await http.get(Uri.parse(tfrFeedUrl));
    if (response.statusCode != 200) {
      debugPrint("Couldn't get TFRs from online resource (${response.statusCode}).");
      return null;
    }
    return parseTfrFeed(response.body, center);
  } catch (err, trace) {
    error("Couldn't fetch TFRs", errorMessage: err.toString(), errorStackTrace: trace);
    return null;
  }
}
