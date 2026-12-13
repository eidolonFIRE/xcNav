import 'dart:async';
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
import 'package:clock/clock.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// Decides when to warn that the phone's battery saver is on.
///
/// Warns when it's on at the first check, when it turns on, and when the app comes back to the front with it still
/// on (at most once every [repeatAfter], so switching apps doesn't nag).
class PowerSaveWarner {
  PowerSaveWarner({this.repeatAfter = const Duration(minutes: 10)});

  final Duration repeatAfter;
  bool? _wasOn;
  DateTime? _lastWarned;

  /// Feed the latest reading. Returns true when the pilot should be warned now.
  bool update(bool on, DateTime now, {bool resumed = false}) {
    final turnedOn = on && _wasOn != true;
    _wasOn = on;
    if (!on) return false;
    final due = _lastWarned == null || now.difference(_lastWarned!) >= repeatAfter;
    if (turnedOn || (resumed && due)) {
      _lastWarned = now;
      return true;
    }
    return false;
  }
}

/// iOS calls it Low Power Mode; Android calls it battery saver.
String get _platform => Platform.isIOS ? "ios" : "android";
String get powerSaveTitle => "power_save.title_$_platform".tr();
String get powerSaveMessage => "power_save.message_$_platform".tr();
String get powerSaveSnackbar => "power_save.snackbar_$_platform".tr();

/// Watches the phone's battery saver (Android power saving, iOS Low Power Mode) and warns the pilot.
///
/// On the ground it shows a dialog. In flight it shows a snackbar instead, so nothing covers the map.
class PowerSaveWatch with WidgetsBindingObserver {
  PowerSaveWatch({
    required this.contextOf,
    required this.inFlight,
    Future<bool> Function()? isOn,
    this.interval = const Duration(minutes: 1),
  }) : _isOn = isOn ?? (() => Battery().isInBatterySaveMode);

  final BuildContext? Function() contextOf;
  final bool Function() inFlight;
  final Future<bool> Function() _isOn;
  final Duration interval;
  final warner = PowerSaveWarner();

  Timer? _timer;
  bool _dialogOpen = false;

  void start() {
    if (_timer != null) return;
    WidgetsBinding.instance.addObserver(this);
    check();
    _timer = Timer.periodic(interval, (_) => check());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) check(resumed: true);
  }

  Future<void> check({bool resumed = false}) async {
    bool on;
    try {
      on = await _isOn();
    } catch (e) {
      // Not available on this phone
      return;
    }
    if (!warner.update(on, clock.now(), resumed: resumed)) return;
    final context = contextOf();
    if (context == null || !context.mounted) return;

    if (inFlight()) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(powerSaveSnackbar),
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 10),
      ));
    } else if (!_dialogOpen) {
      _dialogOpen = true;
      await showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: Row(children: [
            const Icon(Icons.battery_alert, color: Colors.red),
            const SizedBox(width: 8),
            Flexible(child: Text(powerSaveTitle)),
          ]),
          content: Text(powerSaveMessage),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text("btn.Ok".tr()))],
        ),
      );
      _dialogOpen = false;
    }
  }
}
