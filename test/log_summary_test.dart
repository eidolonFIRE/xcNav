import 'package:flutter_test/flutter_test.dart';
import 'package:xcnav/models/fuel_report.dart';
import 'package:xcnav/units.dart';
import 'package:xcnav/widgets/log_summary.dart';

void main() {
  test("altitude gained per fuel", () {
    // 600 m gained on 4 L
    final stat = FuelStat(4, const Duration(hours: 1), 0, 4, 0, 0, 0, 600);
    final expected = unitConverters[UnitType.distFine]!(600) / unitConverters[UnitType.fuel]!(4);
    expect(LogSummary.altPerFuel(stat), expected.round().toString());
    expect(LogSummary.altPerFuel(FuelStat(0, const Duration(hours: 1), 0, 0, 0, 0, 0, 600)), "?");
  });
}
