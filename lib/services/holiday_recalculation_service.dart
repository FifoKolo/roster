import 'dart:async';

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

  // Runs happen one at a time, in order.
  static Future<Map<String, dynamic>> _queue = Future.value(<String, dynamic>{});
  static Timer? _pendingUpdate;
  static const Duration _updateDelay = Duration(milliseconds: 1200);

  /// Called after a week roster is saved: brings every week's holiday totals
  /// up to date shortly afterwards. A burst of edits causes one update.
  static void scheduleUpdate() {
    _pendingUpdate?.cancel();
    _pendingUpdate = Timer(_updateDelay, () {
      _pendingUpdate = null;
      recalculateAllWeeks();
    });
  }

  /// Finishes any scheduled or running update. Called before a roster is
  /// opened, so it always shows totals that include the latest changes.
  static Future<void> flushPendingUpdates() async {
    if (_pendingUpdate != null) {
      _pendingUpdate!.cancel();
      _pendingUpdate = null;
      await recalculateAllWeeks();
    } else {
      await _queue;
    }
  }

  /// Rebuilds every week roster's starting totals (hours counted, holiday
  /// balance, earned, used) in date order, using the same rules as the
  /// "Next week" button (see HolidayLedger). Runs on app start, after edits
  /// (see [scheduleUpdate]) and from the "Recalculate" button.
  ///
  /// - Unused holiday carries over into the new year; the yearly counters
  ///   restart at 0.
  /// - Custom overrides entered in an employee's profile are kept.
  /// - Only rosters whose totals change are saved; they're re-read just
  ///   before saving and only the starting totals are written, so shifts
  ///   edited meanwhile aren't lost.
  static Future<Map<String, dynamic>> recalculateAllWeeks() {
    final run = _queue.then((_) => _recalculateNow());
    _queue = run.catchError((Object _) => <String, dynamic>{});
    return run;
  }

  static Future<Map<String, dynamic>> _recalculateNow() async {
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

      // Load every week (in parallel), work out its Monday, sort by date.
      final now = DateTime.now();
      final loadedList = await Future.wait(weekRosters.map(RosterStorage.loadRosterForRewrite));
      final loaded = <String, List<Employee>>{};
      final mondays = <String, DateTime>{};
      for (var i = 0; i < weekRosters.length; i++) {
        final name = weekRosters[i];
        final employees = loadedList[i];
        loaded[name] = employees;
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

      // Each employee's row (and its Monday) from the latest week processed.
      final lastRow = <String, Employee>{};
      final lastMonday = <String, DateTime>{};
      int weeksProcessed = 0;
      int weeksSaved = 0;
      int employeesUpdated = 0;

      for (final rosterName in ordered) {
        final monday = mondays[rosterName]!;
        final employees = loaded[rosterName]!;
        if (employees.isEmpty) continue;

        final starts = <String, HolidayStart>{};
        final cleaned = <String>{};
        bool needsSave = false;

        for (final employee in employees) {
          final key = Employee.canonicalStaffKey(employee.name);
          bool rowChanged = false;

          if (runLegacyCleanup && HolidayLedger.clearLegacyAutomaticValues(employee)) {
            cleaned.add(key);
            rowChanged = true;
          }

          final previous = lastRow[key];
          final start = previous == null
              ? HolidayStart.zero
              : HolidayLedger.startOfNextWeek(previous, monday,
                  previousMonday: lastMonday[key]);
          if (HolidayLedger.applyStart(employee, start)) rowChanged = true;
          starts[key] = start;

          if (rowChanged) {
            employeesUpdated++;
            needsSave = true;
          }
          lastRow[key] = employee;
          lastMonday[key] = monday;
        }

        if (needsSave) {
          // Write only the starting totals onto a fresh copy of the roster.
          final fresh = await RosterStorage.loadRosterForRewrite(rosterName);
          if (fresh.isEmpty) {
            // Couldn't read it now: never save an empty roster over it.
            print('  ⚠️ $rosterName could not be re-read; left unchanged');
            weeksProcessed++;
            continue;
          }
          for (final employee in fresh) {
            final key = Employee.canonicalStaffKey(employee.name);
            final start = starts[key];
            if (start == null) continue; // added since we loaded; next run handles it
            if (cleaned.contains(key)) HolidayLedger.clearLegacyAutomaticValues(employee);
            HolidayLedger.applyStart(employee, start);
            // Carry forward from the fresh row (it includes any edits since).
            lastRow[key] = employee;
          }
          await RosterStorage.saveRoster(rosterName, fresh, updateFollowingWeeks: false);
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
