import 'dart:convert';

import 'package:clock/clock.dart';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xcnav/dialogs/airport_info.dart';
import 'package:xcnav/models/airport_info.dart';
import 'package:xcnav/services/openaip_service.dart';
import 'package:xcnav/settings_service.dart';

import 'airspace_test.dart' show openAipItem;
import 'openaip_fake.dart';
import 'test_localization.dart';

/// Shaped like an OpenAIP v2 core API `/api/airports` item.
Map<String, dynamic> openAipAirport({String name = "PALO ALTO", String? icao = "KPAO", int type = 0}) => {
      "_id": "apt1",
      "name": name,
      if (icao != null) "icaoCode": icao,
      "type": type,
      "geometry": {
        "type": "Point",
        "coordinates": [-122.115, 37.461]
      },
      "elevation": {"value": 2, "unit": 0, "referenceDatum": 1},
      "frequencies": [
        {"value": "121.300", "unit": 2, "type": 0, "name": "NORCAL APPROACH", "primary": false, "publicUse": true},
        {"value": "118.600", "unit": 2, "type": 14, "name": "PALO ALTO TOWER", "primary": true, "publicUse": true},
        {"value": "120.600", "unit": 2, "type": 15, "name": "ATIS", "primary": false, "publicUse": true},
      ],
    };

void main() {
  group("AirportInfo", () {
    test("parses OpenAIP item", () {
      final airport = AirportInfo.fromOpenAip(openAipAirport())!;
      expect(airport.name, "PALO ALTO");
      expect(airport.code, "KPAO");
      expect(airport.shortName, "KPAO");
      expect(airport.latlng, const LatLng(37.461, -122.115));
      expect(airport.elevation, 2);
      expect(airport.hasTower, isTrue);
      // local traffic first (primary tower before ATIS), approach last
      expect(airport.frequencies.map((e) => e.value), ["118.600", "120.600", "121.300"]);
      expect(airport.frequencies.first.typeName, "Tower");
    });

    test("falls back to name without a code", () {
      final airport = AirportInfo.fromOpenAip(openAipAirport(name: "GRASS STRIP", icao: null))!;
      expect(airport.code, isNull);
      expect(airport.shortName, "GRASS STRIP");
    });

    test("hides heliports and closed airports", () {
      expect(AirportInfo.fromOpenAip(openAipAirport(type: 2))!.isRelevant, isTrue);
      expect(AirportInfo.fromOpenAip(openAipAirport(type: 7))!.isRelevant, isFalse);
      expect(AirportInfo.fromOpenAip(openAipAirport(type: 4))!.isRelevant, isFalse);
      expect(AirportInfo.fromOpenAip(openAipAirport(type: 8))!.isRelevant, isFalse);
    });

    test("rejects bad geometry", () {
      expect(AirportInfo.fromOpenAip({...openAipAirport(), "geometry": null}), isNull);
    });

    test("json round trip", () {
      final airport = AirportInfo.fromOpenAip(openAipAirport())!;
      final copy = AirportInfo.fromJson(jsonDecode(jsonEncode(airport.toJson())));
      expect(copy.name, airport.name);
      expect(copy.code, airport.code);
      expect(copy.latlng, airport.latlng);
      expect(copy.elevation, airport.elevation);
      expect(copy.frequencies.map((e) => "${e.value} ${e.type} ${e.name} ${e.primary}"),
          airport.frequencies.map((e) => "${e.value} ${e.type} ${e.name} ${e.primary}"));
    });
  });

  group("OpenAipService fetches airports by id", () {
    test("from the v2 API, 100 at a time", () async {
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        requests.add(request);
        final ids = request.url.queryParametersAll["id"]!;
        return http.Response(
            jsonEncode({
              "page": 1,
              "limit": ids.length,
              "items": [for (final id in ids) openAipAirport(name: id)],
            }),
            200);
      });
      final service = OpenAipService(apiKey: "test-key", client: client);
      final ids = [for (int i = 0; i < 150; i++) "id$i"];
      final result = await service.fetchAirports(ids);

      expect(result!.map((e) => e.name), ids);
      expect(result.first.code, "KPAO");
      expect(requests.length, 2);
      expect(requests.first.url.host, "api.core.openaip.net");
      expect(requests.first.url.path, "/api/airports");
      expect(requests.first.url.queryParametersAll["id"], ids.take(100));
      expect(requests.first.url.queryParameters["limit"], "100");
      expect(requests.last.url.queryParametersAll["id"], ids.skip(100));
      expect(requests.first.headers["x-openaip-api-key"], "test-key");
    });

    test("no request for no ids", () async {
      int requests = 0;
      final service = OpenAipService(
          apiKey: "test-key",
          client: MockClient((_) async {
            requests++;
            return http.Response("{}", 200);
          }));
      expect(await service.fetchAirports([]), isEmpty);
      expect(requests, 0);
    });

    test("returns null on error", () async {
      final service = OpenAipService(apiKey: "test-key", client: MockClient((_) async => http.Response("nope", 401)));
      expect(await service.fetchAirports(["apt1"]), isNull);
    });
  });

  test("OpenAipService keeps data for 30 days", () async {
    final openAip = FakeOpenAip(airspaces: [openAipItem()], airports: [openAipAirport()]);
    final service = OpenAipService(apiKey: "test-key", client: openAip.client);
    const center = LatLng(37.5, -121.5);
    final start = DateTime(2026, 1, 1);

    await withClock(Clock.fixed(start), () => service.refresh(center));
    // airports (airspace comes from the tiles)
    expect(openAip.coreRequests.length, 1);

    await withClock(Clock.fixed(start.add(const Duration(days: 29))), () => service.refresh(center));
    expect(openAip.coreRequests.length, 1);

    await withClock(Clock.fixed(start.add(const Duration(days: 31))), () => service.refresh(center));
    expect(openAip.coreRequests.length, 2);
  });

  group("Airport dialog", () {
    setUpAll(() async {
      await initTestLocalization();
      settingsMgr = SettingsMgr(await SharedPreferences.getInstance());
    });

    testWidgets("shows name and frequencies, adds waypoint", (tester) async {
      final airport = AirportInfo.fromOpenAip(openAipAirport())!;
      int added = 0;
      await tester.pumpWidget(testLocalization(
          child: Builder(
              builder: (context) => MaterialApp(
                  locale: context.locale,
                  supportedLocales: context.supportedLocales,
                  localizationsDelegates: context.localizationDelegates,
                  home: Scaffold(
                      body: Builder(
                          builder: (context) => TextButton(
                              onPressed: () => showAirportInfoDialog(context, airport, onAddWaypoint: () => added++),
                              child: const Text("open"))))))));
      await tester.pumpAndSettle();
      await tester.tap(find.text("open"));
      await tester.pumpAndSettle();

      expect(find.textContaining("PALO ALTO  KPAO", findRichText: true), findsOneWidget);
      expect(find.text("118.600"), findsOneWidget);
      expect(find.text("Tower"), findsOneWidget);
      expect(find.text("PALO ALTO TOWER"), findsOneWidget);

      await tester.tap(find.byKey(const Key("airportInfo_addWaypoint")));
      await tester.pumpAndSettle();
      expect(added, 1);
      expect(find.text("118.600"), findsNothing);
    });
  });
}
