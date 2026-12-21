// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

import 'package:xcnav/datadog.dart';
import 'package:xcnav/models/tfr.dart';
import 'package:xcnav/state_geo.dart';
import 'package:xcnav/util.dart';

final _notamIdExpr = RegExp(r"(\d/[\d]{4})");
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

/// JSON list of every current TFR, used by the https://tfr.faa.gov/tfr3/ app.
/// (The old `/tfr2/list.jsp` page now redirects to that app.)
const tfrListUrl = "https://tfr.faa.gov/tfrapi/getTfrList";

/// XNOTAM detail of one TFR, ex: `6/2436` -> https://tfr.faa.gov/download/detail_6_2436.xml
/// (The old `/save_pages/detail_*.xml` path now answers 404.)
Uri tfrDetailUri(String notamId) =>
    Uri.parse("https://tfr.faa.gov/download/detail_${notamId.replaceAll("/", "_")}.xml");

/// One row of [tfrListUrl].
typedef TfrListEntry = ({String notamId, String? state});

/// Parse [tfrListUrl] into the NOTAM id and state code of each TFR.
List<TfrListEntry> parseTfrList(String body) {
  final List<TfrListEntry> entries = [];
  for (final each in jsonDecode(body) as List<dynamic>) {
    final notamId = _notamIdExpr.firstMatch(each["notam_id"] as String? ?? "")?.group(1);
    if (notamId == null) continue;
    entries.add((notamId: notamId, state: each["state"] as String?));
  }
  return entries;
}

/// tfr.faa.gov serves UTF-8 without a charset in the content type, and the detail XML starts with a BOM.
String decodeTfrResponse(List<int> bytes) => utf8.decode(bytes, allowMalformed: true).replaceFirst("\uFEFF", "");

/// Fetch and parse one TFR. Returns null if it can't be fetched or parsed.
Future<TFR?> _fetchTfr(String notamId) async {
  final uri = tfrDetailUri(notamId);
  try {
    final response = await http.get(uri);
    if (response.statusCode != 200) {
      error("Couldn't fetch TFR", attributes: {"notamUri": uri.toString(), "statusCode": response.statusCode});
      return null;
    }
    return TFR.fromXML(XmlDocument.parse(decodeTfrResponse(response.bodyBytes)));
  } catch (err, trace) {
    error("Couldn't parse TFR: ${uri.toString()}",
        errorMessage: err.toString(), errorStackTrace: trace, attributes: {"notamUri": uri.toString()});
    return null;
  }
}

/// List all TFRs available on https://tfr.faa.gov near [center].
Future<List<TFR?>?> _fetchTfrs(LatLng center) async {
  if (_lastFetched != null && (_lastFetched?.isAfter(clock.now().subtract(const Duration(minutes: 10))) ?? true)) {
    // Fetching too soon since last request.
    return null;
  }
  _lastFetched = clock.now();

  final List<TfrListEntry> entries;
  try {
    final listResponse = await http.get(Uri.parse(tfrListUrl));
    if (listResponse.statusCode != 200) {
      debugPrint("Couldn't get TFRs from online resource (${listResponse.statusCode}).");
      return null;
    }
    entries = parseTfrList(decodeTfrResponse(listResponse.bodyBytes));
  } catch (err, trace) {
    error("Couldn't fetch TFR list", errorMessage: err.toString(), errorStackTrace: trace);
    return null;
  }

  return await Future.wait(entries.map((entry) async {
    final stateCentroid = stateCentroids[entry.state];
    // Nation-wide TFRs (ex: Washington DC SFRA, state "USA") have no state, so they're filtered by shape after parsing.
    if (stateCentroid != null && latlngCalc.distance(center, stateCentroid) >= _maxDistance) return null;
    final tfr = await _fetchTfr(entry.notamId);
    if (tfr == null) return null;
    if (stateCentroid != null ||
        tfr.shapes.any((shape) => shape.any((p) => latlngCalc.distance(center, p) < _maxDistance))) {
      return tfr;
    }
    return null;
  }));
}
