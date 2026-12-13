import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:fuzzywuzzy/fuzzywuzzy.dart';
import 'package:provider/provider.dart';

// --- Dialogs
import 'package:xcnav/dialogs/confirm_delete.dart';
import 'package:xcnav/dialogs/save_plan.dart';

// --- Providers
import 'package:xcnav/providers/active_plan.dart';
import 'package:xcnav/providers/client.dart';
import 'package:xcnav/providers/my_telemetry.dart';
import 'package:xcnav/providers/plans.dart';

// --- Widgets
import 'package:xcnav/widgets/waypoint_card.dart';
import 'package:xcnav/widgets/waypoint_marker.dart';

// --- Misc
import 'package:xcnav/dialogs/edit_waypoint.dart';

// --- Models
import 'package:xcnav/models/waypoint.dart';
import 'package:xcnav/services/windy_link.dart';

class ViewWaypoints extends StatefulWidget {
  const ViewWaypoints({super.key});

  @override
  State<ViewWaypoints> createState() => ViewWaypointsState();
}

class ViewWaypointsState extends State<ViewWaypoints> {
  final filterText = TextEditingController();
  final textFocusNode = FocusNode();
  String? filterIcon;
  Color? filterColor;
  bool filterDist = true;

  double compareColor(Color a, Color b) {
    return (a.b - b.b).abs() + (a.r - b.r).abs() + (a.g - b.g).abs();
  }

  int compareWaypoints(Waypoint a, Waypoint b) {
    // Weights for different factors of the fuzzy sort
    const iconWeight = 1000;
    const colorWeight = 2;
    const distWeight = 0.004;
    const textWeight = 60;
    const emphemeralWeight = 2000;

    int retval = 0;
    if (filterText.text.isNotEmpty) {
      retval += (weightedRatio(b.name.toLowerCase(), filterText.text) -
              weightedRatio(a.name.toLowerCase(), filterText.text)) *
          textWeight;
    }
    retval += a.ephemeral ? emphemeralWeight : 0;
    retval -= b.ephemeral ? emphemeralWeight : 0;
    if (filterIcon != null) {
      if (filterIcon == "PATH") {
        retval += b.isPath ? iconWeight : 0;
        retval -= a.isPath ? iconWeight : 0;
      } else {
        retval += ratio(a.name, filterText.text) +
            (b.icon == filterIcon ? iconWeight : 0) -
            (a.icon == filterIcon ? iconWeight : 0);
      }
    }
    if (filterColor != null) {
      retval +=
          ((compareColor(a.getColor(), filterColor!) - compareColor(b.getColor(), filterColor!)) * colorWeight).toInt();
    }
    final geo = myTelemetry.geo;
    if (filterDist && geo != null) {
      retval +=
          ((geo.getIntercept(a.latlngOriented).dist - geo.getIntercept(b.latlngOriented).dist) * distWeight).round();
    }
    return retval;
  }

  Future<String?>? showIconPicker(BuildContext context) {
    return showDialog<String?>(
        context: context,
        builder: (context) => Builder(builder: (context) {
              // --- Build icon selection buttons
              List<Widget> iconWidgets = [];

              for (final name in (iconOptions.keys.toList() + ["PATH"])) {
                iconWidgets.add(IconButton(
                  onPressed: () => {Navigator.pop(context, name)},
                  padding: const EdgeInsets.all(0),
                  iconSize: 50,
                  color: Colors.white,
                  icon: Padding(
                    padding: const EdgeInsets.all(4.0),
                    child: getWpIcon(name, 30, Colors.white),
                  ),
                ));
              }

              return AlertDialog(
                  content: SizedBox(
                width: MediaQuery.of(context).size.width - 100,
                height: MediaQuery.of(context).size.height / 3,
                child: Card(
                  margin: EdgeInsets.zero,
                  color: Theme.of(context).colorScheme.surface,
                  child: GridView.count(
                    crossAxisCount: 5,
                    shrinkWrap: true,
                    children: iconWidgets,
                  ),
                ),
              ));
            }));
  }

  void _editWaypoint(Waypoint waypoint) {
    editWaypoint(context, waypoint)?.then((newWaypoint) {
      if (newWaypoint != null && mounted) {
        Provider.of<ActivePlan>(context, listen: false).updateWaypoint(newWaypoint);
      }
    });
  }

  void _saveToCollection(Waypoint waypoint) {
    final plans = Provider.of<Plans>(context, listen: false);
    showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
              title: Text(plans.loadedPlans.isEmpty
                  ? "Oops, make a collection in Waypoints menu first!"
                  : "Save waypoint into:"),
              children: plans.loadedPlans.keys
                  .map((name) => SimpleDialogOption(onPressed: () => Navigator.pop(context, name), child: Text(name)))
                  .toList(),
            )).then((value) {
      if (value != null) {
        plans.loadedPlans[value]?.waypoints[waypoint.id] = Waypoint.from(waypoint);
      }
    });
  }

  void _deleteWaypoint(Waypoint waypoint) {
    confirmDelete(context, "dialog.confirm.delete_waypoint".tr(args: [waypoint.name])).then((confirmed) {
      if (confirmed && mounted) {
        Provider.of<ActivePlan>(context, listen: false).removeWaypoint(waypoint.id);
      }
    });
  }

  /// The "⋮" menu at the end of each waypoint in the list.
  Widget waypointMenu(BuildContext context, Waypoint waypoint, {required bool isSelected}) {
    return PopupMenuButton<_WaypointAction>(
      icon: Icon(Icons.more_vert, color: isSelected ? Colors.black : Colors.white),
      onSelected: (action) {
        switch (action) {
          case _WaypointAction.edit:
            _editWaypoint(waypoint);
          case _WaypointAction.saveToCollection:
            _saveToCollection(waypoint);
          case _WaypointAction.windy:
            openWindyForecast(waypoint);
          case _WaypointAction.delete:
            _deleteWaypoint(waypoint);
        }
      },
      itemBuilder: (context) => [
        PopupMenuItem(
          value: _WaypointAction.edit,
          child: ListTile(leading: const Icon(Icons.edit), title: Text("btn.Edit".tr())),
        ),
        PopupMenuItem(
          value: _WaypointAction.saveToCollection,
          child: ListTile(leading: const Icon(Icons.playlist_add), title: Text("btn.save_to_collection".tr())),
        ),
        PopupMenuItem(
          value: _WaypointAction.windy,
          child: ListTile(leading: const Icon(Icons.air), title: Text("btn.windy_forecast".tr())),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: _WaypointAction.delete,
          child: ListTile(
              leading: const Icon(Icons.delete, color: Colors.red),
              title: Text("btn.Delete".tr(), style: const TextStyle(color: Colors.red))),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<ActivePlan>(builder: (context, activePlan, child) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Waypoint menu buttons
          SizedBox(
            height: 70,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // --- Filter Color
                DropdownButtonHideUnderline(
                  child: DropdownButton<Color?>(
                      value: filterColor,
                      items: [
                        const DropdownMenuItem<Color?>(
                            value: null,
                            child: Padding(
                              padding: EdgeInsets.only(left: 15),
                              child: Icon(Icons.palette),
                            )),
                        ...colorOptions.values.map((e) => DropdownMenuItem<Color?>(
                            value: e,
                            child: Card(
                              color: e,
                              child: const SizedBox(width: 40, height: 30),
                            )))
                      ],
                      onChanged: ((value) {
                        setState(() {
                          filterColor = value;
                        });
                      })),
                ),

                // --- Filter Icon
                IconButton(
                    onPressed: () {
                      showIconPicker(context)?.then((value) {
                        setState(() {
                          filterIcon = value;
                        });
                      });
                    },
                    icon: getWpIcon(filterIcon, 25, Colors.white)),

                // --- Filter Text
                Expanded(
                  child: Container(
                    constraints: const BoxConstraints(maxHeight: 40),
                    child: TextField(
                      autofocus: false,
                      focusNode: textFocusNode,
                      style: const TextStyle(fontSize: 20),
                      controller: filterText,
                      decoration: InputDecoration(
                          contentPadding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(20)),
                          hintText: "Search".tr()),
                      onChanged: (value) {
                        setState(() {
                          // (this will make the waypoint list re-sort)
                          // debugPrint("FilterText ${filterText.text}");
                        });
                      },
                    ),
                  ),
                ),

                // --- Clear Search
                IconButton(
                    onPressed: () {
                      setState(() {
                        filterText.clear();
                        filterIcon = null;
                        filterColor = null;
                        textFocusNode.unfocus();
                      });
                    },
                    icon: const Icon(
                      Icons.cancel,
                      color: Colors.red,
                    )),

                // --- Divider
                const SizedBox(
                  height: 40,
                  child: VerticalDivider(
                    color: Colors.grey,
                    thickness: 1,
                    width: 10,
                  ),
                ),

                // --- Menu
                PopupMenuButton<String>(
                    key: const Key("viewWaypoints_moreOptions"),
                    onSelected: (value) {
                      switch (value) {
                        case "library":
                          Navigator.pushNamed(context, "/plans");
                          break;
                        case "save":
                          savePlan(context);
                          break;
                        case "clear":
                          showDialog(
                              context: context,
                              builder: (BuildContext ctx) {
                                return AlertDialog(
                                  title: Text("dialog.confirm.sure".tr()),
                                  content: Text("dialog.warn.clear_all_waypoints_in_group".tr()),
                                  actions: [
                                    TextButton.icon(
                                        onPressed: () {
                                          Navigator.of(context).pop(true);
                                        },
                                        icon: const Icon(
                                          Icons.delete_forever,
                                          color: Colors.red,
                                        ),
                                        label: const Text('Clear')),
                                    TextButton(
                                        onPressed: () {
                                          // Close the dialog
                                          Navigator.of(context).pop(false);
                                        },
                                        child: const Text('Cancel'))
                                  ],
                                );
                              }).then((value) {
                            if (value) {
                              activePlan.clearAllWayponits();
                              if (context.mounted) {
                                Provider.of<Client>(context, listen: false).pushWaypoints();
                              }
                            }
                          });
                          break;
                      }
                    },
                    itemBuilder: (context) => <PopupMenuEntry<String>>[
                          PopupMenuItem(
                              value: "library",
                              child: ListTile(leading: Icon(Icons.bookmarks), title: Text("Library".tr()))),
                          PopupMenuItem(
                            value: "save",
                            child: ListTile(
                              leading: Icon(
                                Icons.save_as,
                                color: Colors.green,
                              ),
                              title: Text("btn.Save".tr()),
                            ),
                          ),
                          PopupMenuItem(
                            value: "clear",
                            child: ListTile(
                              leading: Icon(
                                Icons.delete_forever,
                                color: Colors.red,
                              ),
                              title: Text("btn.Clear".tr()),
                            ),
                          ),
                        ]),
              ],
            ),
          ),

          // --- Waypoint list
          if (activePlan.waypoints.isNotEmpty)
            Expanded(
              child: Builder(builder: (context) {
                final items = activePlan.waypoints.values.toList();
                items.sort(compareWaypoints);
                return ListView.builder(
                  // primary: true,
                  itemCount: items.length,
                  itemBuilder: (context, i) => WaypointCard(
                    key: ValueKey(items[i]),
                    waypoint: items[i],
                    index: i,
                    refLatlng: myTelemetry.geo?.latlng,
                    onSelect: () {
                      debugPrint("Selected ${items[i].id} (prev: ${activePlan.selectedWp}");
                      if (activePlan.selectedWp == items[i].id) {
                        // Deselect
                        activePlan.selectedWp = null;
                      } else {
                        activePlan.selectedWp = items[i].id;
                      }
                    },
                    isSelected: items[i].id == activePlan.selectedWp,
                    trailing: waypointMenu(context, items[i], isSelected: items[i].id == activePlan.selectedWp),
                  ),
                );
              }),
            ),
          // This shows when flight plan is empty
          if (activePlan.waypoints.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 50, bottom: 50),
              child: Text(
                "no_waypoints_yet_long_press_to_add".tr(),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: Colors.grey.shade400, fontStyle: FontStyle.italic),
              ),
            ),
        ],
      );
    });
  }
}

enum _WaypointAction { edit, saveToCollection, windy, delete }
