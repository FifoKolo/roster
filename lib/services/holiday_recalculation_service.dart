import '../models/employee_model.dart';
import '../utils/iso_week.dart';
import 'holiday_ledger.dart';
import 'roster_storage.dart';

class HolidayRecalculationService {
  /// Rebuilds every week roster's starting totals (hours counted, holiday
  /// balance, earned, used) in date order, using the same rules as the
  /// "Next week" button (see HolidayLedger). Runs on app start and from the
  /// "Recalculate" button.
  ///
  /// - Unused holiday carries over into the new year; the yearly counters
  ///   restart at 0.
  /// - Custom overrides entered in an employee's profile are kept.
  /// - Each roster is re-read just before saving and only the starting totals
  ///   are written, so shifts edited while this runs are never overwritten.
  ///   Rosters whose totals are already right aren't saved at all.
  static Future<Map<String, dynamic>> recalculateAllWeeks() async {
    print('🔄 Starting holiday recalculation for all weeks...');

    try {
      // Recover roster list in case names were cleared but data still exists
      await RosterStorage.recoverRosterNamesIfMissing();

      final allRosters = await RosterStorage.watchRosterNames().first;
      final weekRosters = allRosters
          .where((name) => RegExp(r'^Week\s+\d+', caseSensitive: false).hasMatch(name))
          .toList();

      if (weekRosters.isEmpty) {
        return {
          'success': false,
          'message': 'No weekly rosters found to recalculate',
          'weeksProcessed': 0,
        };
      }

      // Load every week and work out its Monday, then process in date order.
      final loaded = <String, List<Employee>>{};
      final mondays = <String, DateTime>{};
      for (final name in weekRosters) {
        final employees = await RosterStorage.loadRoster(name);
        loaded[name] = employees;
        final stored = employees.isNotEmpty ? employees.first.rosterStartDate : null;
        final parsed = IsoWeek.parseRosterName(name);
        final monday = stored ??
            (parsed != null ? IsoWeek.resolve(parsed, DateTime.now())?.monday : null);
        if (monday != null) mondays[name] = IsoWeek.dateOnly(monday);
      }
      final ordered = weekRosters.where((n) => mondays.containsKey(n)).toList()
        ..sort((a, b) => mondays[a]!.compareTo(mondays[b]!));

      print('📋 Processing ${ordered.length} weekly rosters in date order');

      // Each employee's row from the latest week processed so far.
      final lastRow = <String, Employee>{};
      int weeksProcessed = 0;
      int weeksSaved = 0;
      int employeesUpdated = 0;

      for (final rosterName in ordered) {
        final employees = loaded[rosterName]!;
        if (employees.isEmpty) continue;
        final monday = mondays[rosterName]!;

        final starts = <String, HolidayStart>{};
        final dropAutoBase = <String>{};

        for (final employee in employees) {
          final key = Employee.canonicalStaffKey(employee.name);
          if (HolidayLedger.isAutomaticBaseCopy(employee)) {
            employee.customAccumulatedHours = null;
            dropAutoBase.add(key);
          }
          final previous = lastRow[key];
          final start = previous == null
              ? HolidayStart.zero
              : HolidayLedger.startOfNextWeek(previous, monday);
          // The in-memory copy also needs its dates for the next week's
          // year check.
          employee.rosterStartDate ??= monday;
          HolidayLedger.applyStart(employee, start);
          starts[key] = start;
          lastRow[key] = employee;
        }

        // Write only the starting totals onto a fresh copy of the roster.
        final fresh = await RosterStorage.loadRoster(rosterName);
        bool changed = false;
        for (final employee in fresh) {
          final key = Employee.canonicalStaffKey(employee.name);
          final start = starts[key];
          if (start == null) continue; // added since we loaded; leave it alone
          bool rowChanged = HolidayLedger.applyStart(employee, start);
          if (dropAutoBase.contains(key) && employee.customAccumulatedHours != null) {
            employee.customAccumulatedHours = null;
            rowChanged = true;
          }
          if (rowChanged) {
            employeesUpdated++;
            changed = true;
          }
        }
        if (changed) {
          await RosterStorage.saveRoster(rosterName, fresh);
          weeksSaved++;
          print('  ✅ $rosterName updated');
        }
        weeksProcessed++;
      }

      print('🎉 Recalculation complete: $weeksProcessed weeks checked, '
          '$weeksSaved saved, $employeesUpdated employee records updated');

      return {
        'success': true,
        'message': 'Successfully recalculated $weeksProcessed weeks',
        'weeksProcessed': weeksProcessed,
        'employeesUpdated': employeesUpdated,
      };
    } catch (e, stackTrace) {
      print('❌ Error during recalculation: $e');
      print('Stack trace: $stackTrace');
      return {
        'success': false,
        'message': 'Error: $e',
        'weeksProcessed': 0,
      };
    }
  }
}
