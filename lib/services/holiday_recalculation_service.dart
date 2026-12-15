import 'package:shared_preferences/shared_preferences.dart';
import '../models/employee_model.dart';
import '../utils/iso_week.dart';
import 'holiday_ledger.dart';
import 'roster_storage.dart';

class HolidayRecalculationService {
  /// Remembers (per account / local rosters) that the one-time clean-up of
  /// values written automatically by older versions has been done.
  static String get _legacyCleanupKey =>
      'holidayLedgerLegacyCleanup_v1_${RosterStorage.dataOwnerKey}';

  /// Rebuilds every week roster's starting totals (hours counted, holiday
  /// balance, earned, used) in date order, using the same rules as the
  /// "Next week" button (see HolidayLedger). Runs on app start and from the
  /// "Recalculate" button.
  ///
  /// - Unused holiday carries over into the new year; the yearly counters
  ///   restart at 0.
  /// - Custom overrides entered in an employee's profile are kept.
  /// - Each roster is read right before it's processed and only the starting
  ///   totals are written, so shifts edited while this runs aren't lost.
  ///   Rosters whose totals are already right aren't saved at all.
  static Future<Map<String, dynamic>> recalculateAllWeeks() async {
    print('🔄 Starting holiday recalculation for all weeks...');

    try {
      // Recover roster list in case names were cleared but data still exists
      await RosterStorage.recoverRosterNamesIfMissing();

      // Signed in: the account's own list only. If it can't be loaded, stop
      // without writing anything rather than work from an out-of-date copy.
      final allRosters = await RosterStorage.getRosterNamesForRewrite();
      if (allRosters == null) {
        return {
          'success': false,
          'message': 'Could not load the roster list - nothing was changed',
          'weeksProcessed': 0,
        };
      }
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

      // Work out each week's Monday, then process in date order.
      final now = DateTime.now();
      final mondays = <String, DateTime>{};
      for (final name in weekRosters) {
        final employees = await RosterStorage.loadRoster(name);
        final stored = employees.isNotEmpty ? employees.first.rosterStartDate : null;
        final monday = IsoWeek.rosterMonday(name, stored, now);
        if (monday != null) mondays[name] = monday;
      }
      final ordered = mondays.keys.toList()
        ..sort((a, b) => mondays[a]!.compareTo(mondays[b]!));

      // One-time clean-up of values written automatically by older versions.
      final prefs = await SharedPreferences.getInstance();
      final cleanupKey = _legacyCleanupKey;
      final runLegacyCleanup = !(prefs.getBool(cleanupKey) ?? false);

      print('📋 Processing ${ordered.length} weekly rosters in date order');

      // Each employee's row (and its Monday) from the latest week processed.
      final lastRow = <String, Employee>{};
      final lastMonday = <String, DateTime>{};
      int weeksProcessed = 0;
      int weeksSaved = 0;
      int employeesUpdated = 0;

      for (final rosterName in ordered) {
        final monday = mondays[rosterName]!;
        final employees = await RosterStorage.loadRoster(rosterName);
        if (employees.isEmpty) continue;

        bool changed = false;
        for (final employee in employees) {
          final key = Employee.canonicalStaffKey(employee.name);
          bool rowChanged = false;

          if (runLegacyCleanup && HolidayLedger.clearLegacyAutomaticValues(employee)) {
            rowChanged = true;
          }

          final previous = lastRow[key];
          final start = previous == null
              ? HolidayStart.zero
              : HolidayLedger.startOfNextWeek(previous, monday,
                  previousMonday: lastMonday[key]);
          if (HolidayLedger.applyStart(employee, start)) rowChanged = true;

          if (rowChanged) {
            employeesUpdated++;
            changed = true;
          }
          lastRow[key] = employee;
          lastMonday[key] = monday;
        }

        if (changed) {
          await RosterStorage.saveRoster(rosterName, employees);
          weeksSaved++;
          print('  ✅ $rosterName updated');
        }
        weeksProcessed++;
      }

      if (runLegacyCleanup) {
        await prefs.setBool(cleanupKey, true);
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
