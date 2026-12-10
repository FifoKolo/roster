import '../models/employee_model.dart';
import '../utils/iso_week.dart';

/// Starting values for one employee at the beginning of a week.
class HolidayStart {
  final double worked;
  final double holidayBalance;
  final double holidayEarned;
  final double holidayUsed;

  const HolidayStart({
    required this.worked,
    required this.holidayBalance,
    required this.holidayEarned,
    required this.holidayUsed,
  });

  static const zero = HolidayStart(
    worked: 0.0,
    holidayBalance: 0.0,
    holidayEarned: 0.0,
    holidayUsed: 0.0,
  );
}

/// How one week's figures roll into the next.
///
/// Used both when "Next week" creates a roster and by the automatic
/// recalculation, so both always produce the same numbers.
///
/// - Year boundary: the ISO week-year, the same year shown in roster names.
///   "Week 53 2026" belongs to 2026; "Week 1 2027" starts 2027.
/// - At a new year the yearly counters (hours counted, holiday earned,
///   holiday used) restart at 0, and the unused holiday balance carries over.
class HolidayLedger {
  static int yearOf(DateTime monday) => IsoWeek.fromDate(monday).year;

  /// The starting values for the week beginning [nextMonday], following on
  /// from [previous] (that employee's row in an earlier week).
  ///
  /// [previousMonday] is the Monday of [previous]'s week when the caller
  /// knows it (it takes priority over [previous]'s stored date).
  static HolidayStart startOfNextWeek(
    Employee previous,
    DateTime nextMonday, {
    DateTime? previousMonday,
  }) {
    final balance = previous.remainingAccumulatedHolidayHours;
    final prevStart = previousMonday ?? previous.rosterStartDate;
    final isNewYear = prevStart != null && yearOf(prevStart) != yearOf(nextMonday);

    if (isNewYear) {
      return HolidayStart(
        worked: 0.0,
        holidayBalance: balance, // unused holiday carries over
        holidayEarned: 0.0,
        holidayUsed: 0.0,
      );
    }
    return HolidayStart(
      worked: previous.accumulatedHoursToDate,
      holidayBalance: balance,
      holidayEarned: previous.holidayEarnedToDate,
      holidayUsed: previous.holidayUsedToDate,
    );
  }

  /// Writes [start] into [employee]'s stored starting values.
  /// Returns true if anything changed.
  static bool applyStart(Employee employee, HolidayStart start) {
    bool differs(double a, double b) => (a - b).abs() > 0.005;
    final changed = differs(employee.accumulatedWorkedHours, start.worked) ||
        differs(employee.accumulatedTotalHours, start.worked) ||
        differs(employee.accumulatedHolidayHours, start.holidayBalance) ||
        differs(employee.accumulatedHolidayHoursEarned, start.holidayEarned) ||
        differs(employee.accumulatedHolidayHoursUsed, start.holidayUsed);

    employee.accumulatedWorkedHours = start.worked;
    employee.accumulatedTotalHours = start.worked;
    employee.accumulatedHolidayHours = start.holidayBalance;
    employee.accumulatedHolidayHoursEarned = start.holidayEarned;
    employee.accumulatedHolidayHoursUsed = start.holidayUsed;
    return changed;
  }

  /// One-time clean-up of values written automatically by older versions.
  /// Only used once per set of rosters (see HolidayRecalculationService), so
  /// a genuine override is never removed later just because numbers match.
  /// Returns true if anything changed.
  ///
  /// - Older versions copied the week's own starting figure into "custom base
  ///   hours" on every new week. A copy equal to the starting figure has no
  ///   effect today, but would freeze the totals if earlier weeks change.
  /// - Older profile edits also stored 8% of a custom base as a separate
  ///   holiday adjustment. The holiday for a base correction is now worked
  ///   out automatically, so keeping that adjustment would count it twice.
  static bool clearLegacyAutomaticValues(Employee employee) {
    bool changed = false;
    final base = employee.customAccumulatedHours;
    final holiday = employee.customHolidayHours;
    if (base != null &&
        holiday != null &&
        (holiday - base * Employee.holidayAccrualRate).abs() <= 0.01) {
      employee.customHolidayHours = null;
      changed = true;
    }
    if (base != null && (base - employee.accumulatedWorkedHours).abs() <= 0.01) {
      employee.customAccumulatedHours = null;
      changed = true;
    }
    return changed;
  }
}
