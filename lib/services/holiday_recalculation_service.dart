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

  // One pass at a time. Requests made while a pass is running are merged
  // into a single follow-up pass.
  static Future<Map<String, dynamic>>? _running;
  static Completer<Map<String, dynamic>>? _followUp;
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
    // Saves still being written schedule their update when they finish.
    await RosterStorage.waitForSaves();
    // Keep going until nothing is scheduled or running (a save during a pass
    // can schedule another).
    while (_pendingUpdate != null || _running != null) {
      if (_pendingUpdate != null) {
        _pendingUpdate!.cancel();
        _pendingUpdate = null;
        await recalculateAllWeeks();
      } else {
        await (_followUp?.future ?? _running!);
      }
      await RosterStorage.waitForSaves();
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
  /// - Only the holiday totals of rosters that change are written; shifts and
  ///   other details are never touched, so edits saved meanwhile are kept.
  /// - If any week can't be read, nothing is written.
  static Future<Map<String, dynamic>> recalculateAllWeeks() {
    if (_running == null) return _startPass();
    // A pass is running: make sure exactly one more runs after it.
    _followUp ??= Completer<Map<String, dynamic>>();
    return _followUp!.future;
  }

  static Future<Map<String, dynamic>> _startPass() {
    final pass = _recalculateNow().whenComplete(() {
      _running = null;
      final next = _followUp;
      _followUp = null;
      if (next != null) next.complete(_startPass());
    });
    _running = pass;
    return pass;
  }

  static Future<Map<String, dynamic>> _recalculateNow() async {
    print('🔄 Starting holiday recalculation for all weeks...');

    try {
      // The pass belongs to whoever's rosters were open when it started; if
      // that changes (sign-out, another account) it stops writing.
      final owner = RosterStorage.dataOwnerKey;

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

      // Load every week (in parallel; a failed read stops the whole pass
      // before anything is written), work out its Monday, sort by date.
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

        final changed = <Employee>[];
        final overridesCleared = <String>{};
        final seenThisWeek = <String>{};

        for (final employee in employees) {
          final key = Employee.canonicalStaffKey(employee.name);
          // Older data can hold the same person twice (e.g. "1. Ana" and
          // "Ana"); count each person once per week.
          if (!seenThisWeek.add(key)) continue;
          bool rowChanged = false;

          if (runLegacyCleanup && HolidayLedger.clearLegacyAutomaticValues(employee)) {
            overridesCleared.add(employee.name);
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
            changed.add(employee);
          }
          lastRow[key] = employee;
          lastMonday[key] = monday;
        }

        if (changed.isNotEmpty) {
          await RosterStorage.saveHolidayTotals(rosterName, changed,
              overridesCleared: overridesCleared, expectedOwner: owner);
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
