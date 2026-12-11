import 'package:flutter_test/flutter_test.dart';
import 'package:xcnav/services/power_save_service.dart';

void main() {
  group("battery saver warning", () {
    final t0 = DateTime(2026, 12, 10, 9);

    test("warns when on at the first check, not again while it stays on", () {
      final w = PowerSaveWarner();
      expect(w.update(true, t0), isTrue);
      expect(w.update(true, t0.add(const Duration(minutes: 1))), isFalse);
      expect(w.update(true, t0.add(const Duration(minutes: 30))), isFalse);
    });

    test("no warning while it's off", () {
      final w = PowerSaveWarner();
      expect(w.update(false, t0), isFalse);
      expect(w.update(false, t0, resumed: true), isFalse);
    });

    test("warns each time it turns on", () {
      final w = PowerSaveWarner();
      expect(w.update(false, t0), isFalse);
      expect(w.update(true, t0.add(const Duration(minutes: 1))), isTrue);
      expect(w.update(false, t0.add(const Duration(minutes: 2))), isFalse);
      expect(w.update(true, t0.add(const Duration(minutes: 3))), isTrue);
    });

    test("back in the app with it still on: warns again after 10 min, not before", () {
      final w = PowerSaveWarner();
      expect(w.update(true, t0), isTrue);
      expect(w.update(true, t0.add(const Duration(minutes: 5)), resumed: true), isFalse);
      expect(w.update(true, t0.add(const Duration(minutes: 11)), resumed: true), isTrue);
    });
  });
}
