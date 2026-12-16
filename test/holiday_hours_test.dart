// Tests for holiday-hour calculations, run against the app's real code.
//
// Scenario used throughout: one employee, "Ana", Mon-Fri 09:00-16:00
// (7 hours scheduled, 30 min unpaid break = 6.5 paid hours a day,
// 32.5 a week), from Week 1 2026 to Week 3 2027, with:
//   - Week 30 2026: on annual leave all week (5 x 8 hours)
//   - Week 52 2026: Mon 16:00-00:00 (closing shift), Sun 10:00-15:00 with the
//     break switched off
//
// Expected figures were worked out by hand / independently:
//   holiday earned = 8% of paid hours worked (holiday days don't earn)
//   unused holiday carries into 2027; yearly counters restart at Week 1 2027.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:roster/models/employee_model.dart';
import 'package:roster/models/salary_model.dart';
import 'package:roster/services/holiday_ledger.dart';
import 'package:roster/services/holiday_recalculation_service.dart';
import 'package:roster/services/irish_bank_holidays.dart';
import 'package:roster/services/roster_storage.dart';
import 'package:roster/services/salary_service.dart';
import 'package:roster/utils/iso_week.dart';

const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri'];

Shift _shift(int sh, int sm, int eh, int em, {bool? paidBreak}) => Shift(
      startTime: TimeOfDay(hour: sh, minute: sm),
      endTime: TimeOfDay(hour: eh, minute: em),
      enablePaidBreak: paidBreak,
    );

Map<String, Shift> _shiftsFor(IsoWeek w) {
  if (w == const IsoWeek(2026, 30)) {
    return {for (final d in _days) d: Shift(isHoliday: true)};
  }
  if (w == const IsoWeek(2026, 52)) {
    return {
      'Mon': _shift(16, 0, 0, 0),
      'Sun': _shift(10, 0, 15, 0, paidBreak: false),
    };
  }
  return {for (final d in _days) d: _shift(9, 0, 16, 0)};
}

List<IsoWeek> _weeks() => [
      for (var w = 1; w <= 53; w++) IsoWeek(2026, w),
      for (var w = 1; w <= 3; w++) IsoWeek(2027, w),
    ];

Employee _ana(IsoWeek w) => Employee(
      name: 'Ana',
      shifts: _shiftsFor(w),
      rosterStartDate: w.monday,
      rosterEndDate: w.sunday,
    );

/// Builds the weeks the way the "Next week" button does.
Map<IsoWeek, Employee> _buildWithNextButton() {
  final result = <IsoWeek, Employee>{};
  Employee? previous;
  IsoWeek? previousWeek;
  for (final w in _weeks()) {
    final e = _ana(w);
    if (previous != null) {
      HolidayLedger.applyStart(
        e,
        HolidayLedger.startOfNextWeek(previous, w.monday,
            previousMonday: previousWeek!.monday),
      );
    }
    result[w] = e;
    previous = e;
    previousWeek = w;
  }
  return result;
}

void _expectClose(double actual, double expected, String what) {
  expect(actual, closeTo(expected, 0.001), reason: what);
}

Future<void> _saveAllWeeks({double garbage = 0}) async {
  for (final w in _weeks()) {
    final e = _ana(w);
    // Wrong starting totals, so the recalculation has to fix them.
    e.accumulatedWorkedHours = garbage;
    e.accumulatedHolidayHours = garbage;
    await RosterStorage.createRoster(w.rosterName, [e]);
  }
}

Future<Employee> _load(IsoWeek w) async =>
    (await RosterStorage.loadRoster(w.rosterName)).single;

Future<Map<String, dynamic>> _recalculate() async {
  final result = await HolidayRecalculationService.recalculateAllWeeks()
      .timeout(const Duration(seconds: 20));
  expect(result['success'], true, reason: '${result['message']}');
  return result;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Saving a week schedules a background update; finish it before the next
  // test resets storage, so tests can't affect each other.
  setUp(() async {
    await HolidayRecalculationService.flushPendingUpdates();
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() async {
    await HolidayRecalculationService.flushPendingUpdates();
  });

  group('Hours for one week', () {
    test('a 09:00-16:00 shift is 7 hours with a 30 minute unpaid break', () {
      final e = _ana(const IsoWeek(2026, 10));
      _expectClose(e.totalWorkedHours, 35, 'scheduled');
      _expectClose(e.totalPaidHours, 32.5, 'paid');
      _expectClose(e.holidayHoursEarnedThisWeek, 2.6, 'earned');
    });

    test('a shift ending at midnight counts 8 hours, not -16', () {
      _expectClose(_shift(16, 0, 0, 0).duration, 8, '16:00-00:00');
      _expectClose(_shift(18, 0, 2, 0).duration, 8, '18:00-02:00');
    });

    test('Mon-Sat paid + Sunday paid always equals total paid', () {
      final e = _ana(const IsoWeek(2026, 52));
      _expectClose(e.totalPaidHours, 12.5, 'Week 52 paid (7.5 + 5)');
      _expectClose(e.totalMondayToSaturdayPaidHours + e.totalSundayPaidHours,
          e.totalPaidHours, 'split adds up');
    });

    test('annual leave: 8 hours a day by default, and it earns nothing', () {
      final e = _ana(const IsoWeek(2026, 30));
      _expectClose(e.totalHolidayHoursUsed, 40, 'leave taken');
      _expectClose(e.totalPaidHours, 0, 'no shifts worked');
      _expectClose(e.holidayHoursEarnedThisWeek, 0, 'holiday days earn no holiday');
      _expectClose(e.remainingAccumulatedHolidayHours, -40, 'balance goes down by the full 40');
    });

    test('custom holiday hours saved as a whole number still load', () {
      final s = Shift.fromJson({'isHoliday': true, 'customHolidayHours': 6});
      _expectClose(s.customHolidayHours!, 6, 'loaded');
    });
  });

  group('"Next week" button across 2026 into 2027', () {
    final weeks = _buildWithNextButton();

    test('Week 1 2026 starts from zero', () {
      final e = weeks[const IsoWeek(2026, 1)]!;
      _expectClose(e.accumulatedHoursToDate, 32.5, 'hours this year');
      _expectClose(e.remainingAccumulatedHolidayHours, 2.6, 'remaining');
    });

    test('Week 30 2026 (on leave)', () {
      final e = weeks[const IsoWeek(2026, 30)]!;
      _expectClose(e.accumulatedHoursToDate, 942.5, 'hours this year');
      _expectClose(e.holidayEarnedToDate, 75.4, 'earned this year');
      _expectClose(e.holidayUsedToDate, 40, 'used this year');
      _expectClose(e.remainingAccumulatedHolidayHours, 35.4, 'remaining (75.4 - 40)');
    });

    test('Week 53 2026 (last week of 2026)', () {
      final e = weeks[const IsoWeek(2026, 53)]!;
      _expectClose(e.accumulatedHoursToDate, 1670, 'hours this year');
      _expectClose(e.holidayEarnedToDate, 133.6, 'earned this year');
      _expectClose(e.holidayUsedToDate, 40, 'used this year');
      _expectClose(e.remainingAccumulatedHolidayHours, 93.6, 'remaining');
    });

    test('Week 1 2027: yearly totals restart, unused holiday carries over', () {
      final e = weeks[const IsoWeek(2027, 1)]!;
      _expectClose(e.accumulatedWorkedHours, 0, 'hours before this week (new year)');
      _expectClose(e.accumulatedHolidayHours, 93.6, 'balance carried over');
      _expectClose(e.accumulatedHoursToDate, 32.5, 'hours this year');
      _expectClose(e.holidayEarnedToDate, 2.6, 'earned this year');
      _expectClose(e.holidayUsedToDate, 0, 'used this year');
      _expectClose(e.remainingAccumulatedHolidayHours, 96.2, 'remaining');
    });

    test('earned this year is always 8% of hours this year', () {
      for (final e in weeks.values) {
        _expectClose(e.holidayEarnedToDate, e.accumulatedHoursToDate * 0.08,
            '${e.rosterStartDate}');
      }
    });
  });

  group('Automatic recalculation (runs when the app opens)', () {
    test('gives exactly the same numbers as the "Next week" button', () async {
      await _saveAllWeeks(garbage: 555);
      final result = await _recalculate();
      expect(result['success'], true, reason: '${result['message']}');

      final expected = _buildWithNextButton();
      for (final w in _weeks()) {
        final got = await _load(w);
        final want = expected[w]!;
        _expectClose(got.accumulatedWorkedHours, want.accumulatedWorkedHours, '$w hours before');
        _expectClose(got.accumulatedHolidayHours, want.accumulatedHolidayHours, '$w balance at start');
        _expectClose(got.accumulatedHolidayHoursEarned, want.accumulatedHolidayHoursEarned, '$w earned before');
        _expectClose(got.accumulatedHolidayHoursUsed, want.accumulatedHolidayHoursUsed, '$w used before');
        _expectClose(got.remainingAccumulatedHolidayHours, want.remainingAccumulatedHolidayHours, '$w remaining');
      }
    });

    test('running it again changes nothing (and doesn\'t get stuck)', () async {
      await _saveAllWeeks(garbage: 555);
      await _recalculate();
      final before = (await _load(const IsoWeek(2027, 2))).remainingAccumulatedHolidayHours;
      final second = await _recalculate();
      expect(second['success'], true);
      expect(second['employeesUpdated'], 0);
      _expectClose((await _load(const IsoWeek(2027, 2))).remainingAccumulatedHolidayHours,
          before, 'unchanged');
    });

    test('a profile correction is kept and its holiday follows it', () async {
      await _saveAllWeeks();
      await _recalculate();
      final baseline = (await _load(const IsoWeek(2027, 3))).remainingAccumulatedHolidayHours;

      // "Custom Base Hours" on Week 12 2026: +100 hours
      final w12 = await _load(const IsoWeek(2026, 12));
      w12.customAccumulatedHours = w12.accumulatedWorkedHours + 100;
      await RosterStorage.saveRoster(const IsoWeek(2026, 12).rosterName, [w12]);
      await _recalculate();
      await _recalculate();
      expect((await _load(const IsoWeek(2026, 12))).customAccumulatedHours, isNotNull,
          reason: 'override kept');
      _expectClose((await _load(const IsoWeek(2027, 3))).remainingAccumulatedHolidayHours,
          baseline + 8, '+8 holiday (8% of 100)');

      // Remove it again: the 8 hours go away too.
      final again = await _load(const IsoWeek(2026, 12));
      again.customAccumulatedHours = null;
      await RosterStorage.saveRoster(const IsoWeek(2026, 12).rosterName, [again]);
      await _recalculate();
      _expectClose((await _load(const IsoWeek(2027, 3))).remainingAccumulatedHolidayHours,
          baseline, 'back to normal');
    });

    test('a manual holiday adjustment (+ or -) carries forward once', () async {
      await _saveAllWeeks();
      await _recalculate();
      final baseline = (await _load(const IsoWeek(2027, 3))).remainingAccumulatedHolidayHours;

      final w40 = await _load(const IsoWeek(2026, 40));
      w40.customHolidayHours = -5;
      await RosterStorage.saveRoster(const IsoWeek(2026, 40).rosterName, [w40]);
      await _recalculate();
      _expectClose((await _load(const IsoWeek(2027, 3))).remainingAccumulatedHolidayHours,
          baseline - 5, 'minus 5, counted once');
    });

    test('one-time clean-up of values older versions wrote automatically', () async {
      await _saveAllWeeks();
      // Old "Next week": copied the starting figure into custom base hours.
      final w20 = _ana(const IsoWeek(2026, 20))
        ..accumulatedWorkedHours = 617.5
        ..customAccumulatedHours = 617.5;
      await RosterStorage.saveRoster(const IsoWeek(2026, 20).rosterName, [w20]);
      // Old profile edit: custom base + automatic 8% holiday next to it.
      final w5 = _ana(const IsoWeek(2026, 5))
        ..customAccumulatedHours = 1000
        ..customHolidayHours = 80;
      await RosterStorage.saveRoster(const IsoWeek(2026, 5).rosterName, [w5]);

      await _recalculate();
      expect((await _load(const IsoWeek(2026, 20))).customAccumulatedHours, isNull,
          reason: 'automatic copy removed');
      final cleanedW5 = await _load(const IsoWeek(2026, 5));
      expect(cleanedW5.customHolidayHours, isNull, reason: 'automatic 8% removed');
      expect(cleanedW5.customAccumulatedHours, 1000, reason: 'real correction kept');

      // Later, an override that happens to equal the starting figure is NOT
      // removed: the clean-up only runs once.
      final w30 = await _load(const IsoWeek(2026, 30));
      w30.customAccumulatedHours = w30.accumulatedWorkedHours;
      await RosterStorage.saveRoster(const IsoWeek(2026, 30).rosterName, [w30]);
      await _recalculate();
      expect((await _load(const IsoWeek(2026, 30))).customAccumulatedHours, isNotNull);
    });
  });

  group('A holiday day adds no hours', () {
    test('4 days worked + 1 holiday day: hours this year only count the 4 days', () {
      final w = const IsoWeek(2026, 40);
      final e = _ana(w)..shifts['Fri'] = Shift(isHoliday: true);
      _expectClose(e.totalPaidHours, 26, '4 x 6.5 paid hours');
      _expectClose(e.accumulatedHoursToDate, 26, 'holiday day adds 0 hours (not 8)');
      _expectClose(e.holidayHoursEarnedThisWeek, 2.08, '8% of 26');
      _expectClose(e.remainingAccumulatedHolidayHours, 2.08 - 8, 'the 8 hours are taken off');
    });
  });

  group('Pay', () {
    Map<String, DateTime> datesOf(IsoWeek w) => {
          for (var i = 0; i < 7; i++)
            ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][i]:
                DateTime(w.monday.year, w.monday.month, w.monday.day + i),
        };

    Future<void> profile() => SalaryService.saveSalaryProfile(SalaryProfile(
          employeeId: 'Ana',
          baseSalaryPerHour: 13,
          sundayBonusPercentage: 25,
          christmasBonusPercentage: 100,
        ));

    test('Sunday worked: Sunday bonus on the shift', () async {
      await profile();
      const w = IsoWeek(2026, 10);
      final e = Employee(name: 'Ana', shifts: {'Sun': _shift(10, 0, 17, 0)});
      final pay = await SalaryService.calculateEarningsFromEmployee(e, datesOf(w));
      _expectClose(pay['sundayBonus']!, 22.75, '25% of 7 hours at 13');
      _expectClose(pay['holidayPay']!, 0, 'no holiday');
    });

    test('Sunday as a holiday day: holiday pay, no Sunday bonus', () async {
      await profile();
      const w = IsoWeek(2026, 10);
      final e = Employee(name: 'Ana', shifts: {'Sun': Shift(isHoliday: true)});
      final pay = await SalaryService.calculateEarningsFromEmployee(e, datesOf(w));
      _expectClose(pay['sundayBonus']!, 0, 'no bonus for a day off');
      _expectClose(pay['holidayPay']!, 104, '8 hours at 13');
      _expectClose(pay['totalEarnings']!, 104, 'paid for the holiday');
    });

    test('Christmas Day as a holiday day: no Christmas bonus', () async {
      await profile();
      const w = IsoWeek(2026, 52); // Fri 25 Dec 2026
      final e = Employee(name: 'Ana', shifts: {'Fri': Shift(isHoliday: true)});
      final pay = await SalaryService.calculateEarningsFromEmployee(e, datesOf(w));
      _expectClose(pay['christmasBonus']!, 0, 'no bonus for a day off');
      _expectClose(pay['holidayPay']!, 104, '8 hours at 13');
    });
  });

  group('Later weeks update straight away', () {
    test('leave booked in Week 53 shows in Week 1 2027 without reopening', () async {
      await _saveAllWeeks();
      await _recalculate();
      final before = await _load(const IsoWeek(2027, 1));
      _expectClose(before.accumulatedHolidayHours, 93.6, 'Week 1 2027 balance before');

      // Book Mon 28 - Wed 30 Dec as holiday in Week 53 (3 x 8 hours) and save,
      // the way the roster screen does.
      final w53 = await _load(const IsoWeek(2026, 53));
      for (final d in ['Mon', 'Tue', 'Wed']) {
        w53.shifts[d] = Shift(isHoliday: true);
      }
      await RosterStorage.saveRoster(const IsoWeek(2026, 53).rosterName, [w53]);

      // Opening Week 1 2027 waits for the update first.
      await HolidayRecalculationService.flushPendingUpdates();
      final after = await _load(const IsoWeek(2027, 1));
      // 3 days fewer worked (-3 x 6.5 x 8% = -1.56) and 24 hours taken.
      _expectClose(after.accumulatedHolidayHours, 93.6 - 1.56 - 24, 'Week 1 2027 balance after');
    });
  });

  group('Roster list without an account', () {
    test('a screen that starts listening later still gets the list', () async {
      await RosterStorage.createRoster('Week 1 2027', [_ana(const IsoWeek(2027, 1))]);
      await RosterStorage.watchRosterNames().first.timeout(const Duration(seconds: 5));
      // A second listener (e.g. the list after a reload) must not wait forever.
      final names = await RosterStorage.watchRosterNames().first
          .timeout(const Duration(seconds: 5));
      expect(names, contains('Week 1 2027'));
    });

    test('recovering the list never adds a phantom "names" roster', () async {
      SharedPreferences.setMockInitialValues({
        'roster_names': ['Week 1 2027', 'names'],
        'roster_Week 1 2027': '[]',
        'roster_Week 2 2027': '[]',
      });
      await RosterStorage.recoverRosterNamesIfMissing();
      final names = await RosterStorage.getRosterNamesOnce();
      expect(names, containsAll(['Week 1 2027', 'Week 2 2027']));
      expect(names, isNot(contains('names')));
    });
  });

  group('Weeks and bank holidays', () {
    test('Week 52 2026 -> Week 53 2026 -> Week 1 2027', () {
      expect(const IsoWeek(2026, 52).next, const IsoWeek(2026, 53));
      expect(const IsoWeek(2026, 53).next, const IsoWeek(2027, 1));
      expect(const IsoWeek(2027, 1).monday, DateTime(2027, 1, 4));
      expect(const IsoWeek(2026, 1).monday, DateTime(2025, 12, 29));
    });

    test('an old "Week 1" from January 2026 is not used for Week 1 2027', () async {
      await RosterStorage.createRoster('Week 1', [_ana(const IsoWeek(2026, 1))]);
      expect(await RosterStorage.findRosterForWeek(const IsoWeek(2027, 1)), isNull);
      expect(await RosterStorage.findRosterForWeek(const IsoWeek(2026, 1)), 'Week 1');
    });

    test('St Stephen\'s Day and Christmas are on their real dates', () {
      expect(IrishBankHolidays.getBankHoliday(DateTime(2026, 12, 26))?.name,
          contains('Stephen'));
      expect(IrishBankHolidays.getBankHoliday(DateTime(2026, 12, 28)), isNull);
      expect(IrishBankHolidays.getBankHoliday(DateTime(2027, 12, 25))?.name,
          contains('Christmas'));
    });
  });
}
