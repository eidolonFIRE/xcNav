// ignore_for_file: use_build_context_synchronously

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
// ignore: depend_on_referenced_packages
import 'package:provider/provider.dart';
import 'package:xcnav/check_permissions.dart';
import 'package:xcnav/datadog.dart';
import 'package:xcnav/endpoint.dart';

// providers
import 'package:xcnav/providers/my_telemetry.dart';
import 'package:xcnav/providers/chat_messages.dart';
import 'package:xcnav/providers/profile.dart';
import 'package:xcnav/settings_service.dart';

// Views
import 'package:xcnav/views/view_chat.dart';
import 'package:xcnav/views/view_elevation.dart';
import 'package:xcnav/views/view_map.dart';
import 'package:xcnav/views/view_waypoints.dart';
import 'package:xcnav/views/view_wind_table.dart';
import 'package:xcnav/providers/active_plan.dart';
import 'package:xcnav/services/acro_service.dart';
import 'package:xcnav/services/power_save_service.dart';

// widgets
import 'package:xcnav/widgets/top_instruments.dart';
import 'package:xcnav/widgets/main_menu.dart';

class MyHomePage extends StatefulWidget {
  const MyHomePage({super.key});

  @override
  State<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> {
  final viewMapKey = GlobalKey<ViewMapState>();

  final GlobalKey<ScaffoldState> scaffoldKey = GlobalKey(debugLabel: "MainScaffold");

  PageController viewController = PageController(initialPage: 0);
  int viewPageIndex = 1;
  final pageIndexNames = ["Menu", "Map", "Side", "Points", "Chat", "Wind"];

  late final ActivePlan plan = Provider.of<ActivePlan>(context, listen: false);

  late final powerSaveWatch =
      PowerSaveWatch(contextOf: () => mounted ? context : null, inFlight: () => myTelemetry.inFlight);

  @override
  void dispose() {
    settingsMgr.acroMode.listenable.removeListener(onAcroMode);
    plan.removeListener(onPlanChanged);
    myTelemetry.removeListener(onPlanChanged);
    powerSaveWatch.stop();
    super.dispose();
  }

  void onPlanChanged() => acroService.onPlanChanged(plan);

  /// The Wind page only exists in acro mode.
  void onAcroMode() {
    setState(() {
      if (!settingsMgr.acroMode.value && pageIndexNames[viewPageIndex] == "Wind") {
        viewPageIndex = 1;
        viewController.jumpToPage(0);
      }
    });
    updateRumView();
  }

  /// Report the selected tab as the RUM view for this route.
  void updateRumView() {
    final name = "/home/${pageIndexNames[viewPageIndex]}";
    if (name == homeViewName) return;
    homeViewName = name;
    final route = ModalRoute.of(context);
    if (route != null) rumObserver?.refreshView(route);
  }

  @override
  void initState() {
    super.initState();

    settingsMgr.acroMode.listenable.addListener(onAcroMode);
    plan.addListener(onPlanChanged);
    // The plan loads from storage without notifying, so also check as telemetry comes in
    myTelemetry.addListener(onPlanChanged);

    homeViewName = "/home/${pageIndexNames[viewPageIndex]}";

    myTelemetry.addListener(() {
      if (viewMapKey.currentState?.mapReady ?? false) {
        if (viewMapKey.currentState?.isDragging ?? false) {
          // Update skipped because user is dragging something on the map
        } else {
          viewMapKey.currentState?.refreshMapView();
        }
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((timeStamp) {
      // --- Check profile set
      final profile = Provider.of<Profile>(context, listen: false);
      if (profile.isLoaded && !profile.isValid) {
        Navigator.pushNamed(context, "/profileEditor");
      } else if (!profile.isLoaded) {
        // not loaded yet
        debugPrint("Profile not yet loaded...");
        profile.onLoad.then((_) {
          if (!profile.isValid) {
            if (context.mounted) {
              Navigator.pushNamed(context, "/profileEditor");
            }
          }
        });
      }

      // --- Check permissions
      checkPermissions(context).then((failed) {
        // After the permission dialogs, so it doesn't open on top of them
        if (mounted) powerSaveWatch.start();
        if (context.mounted) {
          if (failed == false && !myTelemetry.isInitialized) {
            // get initial location
            debugPrint("Getting initial location from GPS");
            GeolocatorPlatform.instance.getCurrentPosition().then((location) {
              debugPrint("initial location: $location");
              myTelemetry.updateGeo(location);
              myTelemetry.init();

              // Setup the backend
              selectEndpoint(LatLng(location.latitude, location.longitude));
            });
          }
        }
      });
    });
  }

  /// Top Bar in ground support mode
  Widget groundControlBar(BuildContext context) {
    return SizedBox(
      height: 60,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          Text("Ground Support",
              style: TextStyle(fontSize: 14, color: Colors.grey.shade400, fontStyle: FontStyle.italic)),
          Card(
              color: Colors.grey.shade700,
              child: Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text("Share Position"),
                    ValueListenableBuilder(
                        valueListenable: settingsMgr.groundModeTelem.listenable,
                        builder: (context, value, _) {
                          return Switch.adaptive(
                              value: value, onChanged: (value) => settingsMgr.groundModeTelem.value = value);
                        }),
                  ],
                ),
              ))
        ],
      ),
    );
  }

  ///////////////////////////////////////////////////////////////////////////////////////////////////////
  //
  //
  // Main Build
  //
  //
  ///////////////////////////////////////////////////////////////////////////////////////////////////////
  @override
  Widget build(BuildContext context) {
    debugPrint("Build /home");

    if (MediaQuery.of(context).size.aspectRatio <= 5 / 4 || MediaQuery.of(context).size.aspectRatio >= 4 / 5) {
      // Unlock Landscape for wide aspect ratio
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight
      ]);
    }

    if (pageIndexNames[viewPageIndex] == "Chat") {
      // Don't notify
      Provider.of<ChatMessages>(context, listen: false).markAllRead(false);
    }

    return PopScope(
        canPop: false,
        child: Scaffold(
          key: scaffoldKey,
          appBar: AppBar(
            automaticallyImplyLeading: false,
            leadingWidth: 35,
            toolbarHeight: topInstrumentsHeight,
            title: settingsMgr.groundMode.value ? groundControlBar(context) : TopInstruments(myTelemetry: myTelemetry),
            // actions: [IconButton(onPressed: () {}, icon: Icon(Icons.timer_outlined))],
          ),
          // --- Main Menu
          drawer: const MainMenu(),

          /// --- Main screen
          body: Column(
            children: [
              Expanded(
                child: PageView(
                  controller: viewController,
                  physics: const NeverScrollableScrollPhysics(),
                  children: [
                    ViewMap(key: viewMapKey),
                    const ViewElevation(),
                    const ViewWaypoints(),
                    const ViewChat(),
                    if (settingsMgr.acroMode.value) const ViewWindTable(),
                  ],
                ),
              ),
              BottomNavigationBar(
                type: BottomNavigationBarType.fixed,
                showUnselectedLabels: false,
                showSelectedLabels: false,
                unselectedItemColor: Colors.white54,
                selectedItemColor: Colors.white,
                iconSize: 35,
                currentIndex: viewPageIndex,
                selectedIconTheme: const IconThemeData(size: 40, shadows: [
                  Shadow(blurRadius: 40, color: Colors.black, offset: Offset(0, 5)),
                  Shadow(blurRadius: 60, color: Colors.black)
                ]),
                onTap: ((value) {
                  debugPrint("BottomNavigationBar.tap($value)");
                  if (value == 0) {
                    scaffoldKey.currentState?.openDrawer();
                    addTapAction("Main Menu");
                  } else {
                    setState(() {
                      viewPageIndex = value;
                      viewController.jumpToPage(value - 1);
                    });
                    updateRumView();
                  }
                  if (value != 4) {
                    FocusScopeNode currentFocus = FocusScope.of(context);

                    if (!currentFocus.hasPrimaryFocus) {
                      currentFocus.unfocus();
                    }
                  }
                }),
                items: [
                  const BottomNavigationBarItem(
                    label: "Menu",
                    icon: Icon(
                      Icons.more_vert,
                    ),
                  ),
                  const BottomNavigationBarItem(
                    label: "Map",
                    icon: Icon(
                      Icons.map,
                    ),
                  ),
                  const BottomNavigationBarItem(
                    label: "Side",
                    icon: Icon(
                      Icons.area_chart,
                    ),
                  ),
                  const BottomNavigationBarItem(
                    label: "Points",
                    icon: Icon(
                      Icons.pin_drop,
                    ),
                  ),
                  BottomNavigationBarItem(
                    label: "Chat",
                    icon: Stack(
                      children: [
                        const Icon(
                          Icons.chat,
                        ),
                        if (Provider.of<ChatMessages>(context).numUnread > 0)
                          Positioned(
                              bottom: 0,
                              right: 0,
                              child: Container(
                                  decoration: const BoxDecoration(
                                      color: Colors.red, borderRadius: BorderRadius.all(Radius.circular(10))),
                                  child: Padding(
                                    padding: const EdgeInsets.all(4.0),
                                    child: Text(
                                      "${Provider.of<ChatMessages>(context).numUnread}",
                                      style: const TextStyle(fontSize: 20),
                                    ),
                                  ))),
                      ],
                    ),
                  ),
                  if (settingsMgr.acroMode.value)
                    const BottomNavigationBarItem(
                      label: "Wind",
                      icon: Icon(
                        Icons.air,
                      ),
                    ),
                ],
              )
            ],
          ),
        ));
  }
}
