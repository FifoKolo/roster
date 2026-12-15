import 'package:flutter/material.dart';
import 'employee_document.dart';

// Data models for the roster app.
//
// - Shift: represents one day's shift for an employee. Holds start/end TimeOfDay,
//   optional role/comment, holiday flag, and optional custom color.
//   Includes helpers:
//     - duration: hours between start and end (0 if holiday or missing times).
//     - formatted(): human readable "HH:MM - HH:MM" or "Holiday".
//     - toJson/fromJson: persistable representation.
//
// - Employee: represents one staff member and their weekly shifts map.
//   Includes:
//     - calculateHours(): recomputes total worked hours and derived holiday hours.
//     - toJson/fromJson: persist/load from SharedPreferences.

class Shift {
  final TimeOfDay? startTime;
  final TimeOfDay? endTime;
  final String? role;
  final String? comment; // NEW: optional comment
  final bool isHoliday;
  final Color? customColor; // <- optional custom cell color
  final double? customHolidayHours; // NEW: custom hours deducted for this holiday
  final bool? enablePaidBreak; // NEW: per-shift toggle for paid break (null = use global setting)
  final double? customBreakMinutes; // NEW: custom break time in minutes (overrides automatic calculation)

  Shift({
    this.startTime,
    this.endTime,
    this.role,
    this.comment, // NEW
    this.isHoliday = false,
    this.customColor, // <- new
    this.customHolidayHours, // NEW: defaults to null (uses 8 hours)
    this.enablePaidBreak, // NEW: null means use global setting
    this.customBreakMinutes, // NEW: custom break time
  });

  double get duration {
    if (isHoliday || startTime == null || endTime == null) return 0;
    // Fix: month/day must be >= 1
    final startMinutes = startTime!.hour * 60 + startTime!.minute;
    var endMinutes = endTime!.hour * 60 + endTime!.minute;
    // A shift that ends at or after midnight (e.g. 16:00 - 00:00 or
    // 18:00 - 02:00) finishes the next day; it used to count as negative hours.
    if (endMinutes < startMinutes) endMinutes += 24 * 60;
    return (endMinutes - startMinutes) / 60.0;
  }

  // Human readable formatting used by table/PDF
  String formatted() {
    if (isHoliday) return 'Holiday';
    if (startTime == null || endTime == null) return '-';
    final base = '${startTime!.format24Hour()} - ${endTime!.format24Hour()}';
    final r = (role ?? '').trim();
    final c = (comment ?? '').trim();
    if (r.isEmpty && c.isEmpty) return base;
    if (r.isNotEmpty && c.isNotEmpty) return '$base\n$r — $c';
    return '$base\n${r.isNotEmpty ? r : c}';
  }

  Map<String, dynamic> toJson() => {
        'startTime': startTime?.format24Hour(),
        'endTime': endTime?.format24Hour(),
        'role': role,
        'comment': comment, // NEW
        'isHoliday': isHoliday,
        'color': customColor?.toARGB32(), // ARGB int
        'customHolidayHours': customHolidayHours, // NEW
        'enablePaidBreak': enablePaidBreak, // NEW
        'customBreakMinutes': customBreakMinutes, // NEW
      };

  static Shift fromJson(Map<String, dynamic> json) => Shift(
        startTime: TimeOfDayExtension.from24Hour(json['startTime'] as String?),
        endTime: TimeOfDayExtension.from24Hour(json['endTime'] as String?),
        role: json['role'] as String?,
        comment: json['comment'] as String?, // NEW
        isHoliday: (json['isHoliday'] as bool?) ?? false,
        customColor: (json['color'] is int) ? Color(json['color'] as int) : null,
        customHolidayHours: (json['customHolidayHours'] as num?)?.toDouble(), // NEW
        enablePaidBreak: json['enablePaidBreak'] as bool?, // NEW
        customBreakMinutes: (json['customBreakMinutes'] as num?)?.toDouble(), // NEW
      );

  // Helper method to copy shift with new paid break setting
  Shift copyWith({
    TimeOfDay? startTime,
    TimeOfDay? endTime,
    String? role,
    String? comment,
    bool? isHoliday,
    Color? customColor,
    double? customHolidayHours,
    bool? enablePaidBreak,
    double? customBreakMinutes,
  }) {
    return Shift(
      startTime: startTime ?? this.startTime,
      endTime: endTime ?? this.endTime,
      role: role ?? this.role,
      comment: comment ?? this.comment,
      isHoliday: isHoliday ?? this.isHoliday,
      customColor: customColor ?? this.customColor,
      customHolidayHours: customHolidayHours ?? this.customHolidayHours,
      enablePaidBreak: enablePaidBreak ?? this.enablePaidBreak,
      customBreakMinutes: customBreakMinutes ?? this.customBreakMinutes,
    );
  }
}

class Employee {
  final String name;
  final Map<String, Shift> shifts;
  int sortIndex; // Maintains insertion order (0 = first, 1 = second, etc.)

  // NEW: Accumulated totals across all saved weeks (for management tracking)
  double accumulatedWorkedHours;  // total worked hours across all weeks
  double accumulatedTotalHours;   // total hours including breaks across all weeks

  // NEW: Accumulated holiday hours tracking
  double accumulatedHolidayHours; // total holiday hours available
  double accumulatedHolidayHoursUsed; // total holiday hours used across all weeks
  double accumulatedHolidayHoursEarned; // total holiday hours earned across all weeks (8% of worked hours)

  // NEW: per-employee color (used for name cell / default shift color)
  Color? employeeColor;

  // NEW: Week date tracking for this roster
  DateTime? rosterStartDate;  // Monday of the roster week
  DateTime? rosterEndDate;    // Sunday of the roster week

  // NEW: Admin/Profile information
  String? email;              // Employee email address
  String? contractType;       // Type of employment contract (Full-Time, Part-Time, etc.)
  String? contractPdfPath;    // Path or URL to contract PDF
  String? contractPdfName;    // Stored PDF filename
  String? contractPdfBase64;  // Stored PDF content (base64)
  double? customAccumulatedHours;  // Custom total accumulated hours (overrides auto calculation)
  double? customHolidayHours;      // Custom total holiday hours (overrides auto calculation)
  List<EmployeeDocument> documents; // NEW: Personal documents (training, medical, etc.)

  Employee({
    required this.name,
    Map<String, Shift>? shifts,
    this.sortIndex = 0, // Default to 0 if not provided
    this.accumulatedWorkedHours = 0.0,
    this.accumulatedTotalHours = 0.0,
    this.accumulatedHolidayHours = 0.0,
    this.accumulatedHolidayHoursUsed = 0.0,
    this.accumulatedHolidayHoursEarned = 0.0,
    this.employeeColor,
    this.rosterStartDate,
    this.rosterEndDate,
    this.email,
    this.contractType,
    this.contractPdfPath,
    this.contractPdfName,
    this.contractPdfBase64,
    this.customAccumulatedHours,
    this.customHolidayHours,
    List<EmployeeDocument>? documents,
  }) : shifts = shifts ?? {},
       documents = documents ?? [];

  /// Renumbers [sortIndex] to 0…n−1 **without changing list order** (fixes gaps
  /// after deletes). Callers that load from unordered sources should [sort] by
  /// [sortIndex] first, then call this.
  static bool compactSortIndices(List<Employee> employees) {
    if (employees.isEmpty) return false;
    var changed = false;
    for (var i = 0; i < employees.length; i++) {
      if (employees[i].sortIndex != i) changed = true;
      employees[i].sortIndex = i;
    }
    return changed;
  }

  /// Normalizes fullwidth digits (common when copying from Excel) for parsing.
  static String normalizeStaffNameForLeadingNumber(String rawName) {
    final trimmed =
        rawName.trimLeft().replaceFirst(RegExp(r'^\uFEFF+'), '').trim();
    if (trimmed.isEmpty) return trimmed;
    final buf = StringBuffer();
    for (final ch in trimmed.runes) {
      if (ch >= 0xFF10 && ch <= 0xFF19) {
        buf.writeCharCode(ch - 0xFF10 + 0x30);
      } else {
        buf.writeCharCode(ch);
      }
    }
    return buf.toString();
  }

  /// Canonical identity used for de-duplication (ignores leading numbering).
  static String canonicalStaffKey(String rawName) {
    final normalized = normalizeStaffNameForLeadingNumber(rawName);
    final stripped = normalized
        .replaceFirst(RegExp(r'^\d+\s*[.\uFF0E\)\u00B7]?\s*'), '')
        .trim()
        .toLowerCase();
    return stripped;
  }

  /// Removes legacy leading numbering from display names.
  static String stripLegacyStaffPrefix(String rawName) {
    final normalized = normalizeStaffNameForLeadingNumber(rawName);
    return normalized
        .replaceFirst(RegExp(r'^\d+\s*[.\uFF0E\)\u00B7]?\s*'), '')
        .trim();
  }

  /// Leading staff index typed into the display name: `1. Ana`, `2) Bob`, `3 Maria`.
  static int? parseLeadingStaffNumber(String rawName) {
    var s = normalizeStaffNameForLeadingNumber(rawName);
    if (s.isEmpty) return null;
    final dotted = RegExp(r'^(\d+)\s*[.\uFF0E\)\u00B7]\s*').firstMatch(s);
    if (dotted != null) return int.tryParse(dotted.group(1)!);
    final spaced = RegExp(r'^(\d+)\s+(?=[A-Za-z\u00C0-\u024F])').firstMatch(s);
    if (spaced != null) return int.tryParse(spaced.group(1)!);
    return null;
  }

  /// Rows whose [name] starts with a leading staff number are reordered by that
  /// value; other rows keep their **row index** (e.g. `K. Kristina` stays put).
  static bool reorderLeadingNumberedNamesInPlace(List<Employee> employees) {
    if (employees.length < 2) return false;

    final keys = employees.map((e) => parseLeadingStaffNumber(e.name)).toList();
    if (!keys.any((k) => k != null)) return false;

    final numberedEntries = <({Employee emp, int key, int origIdx})>[];
    for (var i = 0; i < employees.length; i++) {
      final k = keys[i];
      if (k != null) {
        numberedEntries.add((emp: employees[i], key: k, origIdx: i));
      }
    }
    numberedEntries.sort((a, b) {
      final c = a.key.compareTo(b.key);
      if (c != 0) return c;
      return a.origIdx.compareTo(b.origIdx);
    });
    final numberedSorted = numberedEntries.map((e) => e.emp).toList();

    final namesBefore = employees.map((e) => e.name).toList();
    var n = 0;
    for (var i = 0; i < employees.length; i++) {
      if (keys[i] != null) {
        employees[i] = numberedSorted[n++];
      }
    }
    for (var i = 0; i < employees.length; i++) {
      if (namesBefore[i] != employees[i].name) return true;
    }
    return false;
  }

  /// `Week 12`, `Week 12 2026`, etc. — rosters that use `N. Name` staff lines.
  static bool isWeekStyleRosterName(String name) {
    return RegExp(r'^Week \d+(?:\s+\d{4})?$', caseSensitive: false)
        .hasMatch(name.trim());
  }

  /// Keeps persisted order stable by only compacting [sortIndex] gaps.
  ///
  /// Manual naming and positioning are user-controlled, so we intentionally do
  /// not auto-reorder by name prefix or auto-delete any entries here.
  static bool repairRosterRowOrder(
    List<Employee> employees, {
    String? rosterName,
  }) {
    if (employees.isEmpty) return false;
    final beforeCount = employees.length;
    var renamed = false;

    // One-time cleanup: strip old numbering prefixes from stored names.
    for (var i = 0; i < employees.length; i++) {
      final cleaned = stripLegacyStaffPrefix(employees[i].name);
      if (cleaned.isNotEmpty && cleaned != employees[i].name) {
        final e = employees[i];
        employees[i] = Employee(
          name: cleaned,
          sortIndex: e.sortIndex,
          shifts: Map<String, Shift>.from(e.shifts),
          accumulatedWorkedHours: e.accumulatedWorkedHours,
          accumulatedTotalHours: e.accumulatedTotalHours,
          accumulatedHolidayHours: e.accumulatedHolidayHours,
          accumulatedHolidayHoursUsed: e.accumulatedHolidayHoursUsed,
          accumulatedHolidayHoursEarned: e.accumulatedHolidayHoursEarned,
          employeeColor: e.employeeColor,
          rosterStartDate: e.rosterStartDate,
          rosterEndDate: e.rosterEndDate,
          email: e.email,
          contractType: e.contractType,
          contractPdfPath: e.contractPdfPath,
          contractPdfName: e.contractPdfName,
          contractPdfBase64: e.contractPdfBase64,
          customAccumulatedHours: e.customAccumulatedHours,
          customHolidayHours: e.customHolidayHours,
          documents: List<EmployeeDocument>.from(e.documents),
        );
        renamed = true;
      }
    }

    // Remove accidental duplicates (same staff with different numbering prefix).
    final seen = <String>{};
    employees.removeWhere((e) {
      final key = canonicalStaffKey(e.name);
      if (key.isEmpty) return false;
      if (seen.contains(key)) return true;
      seen.add(key);
      return false;
    });

    final changed = employees.length != beforeCount;

    final compacted = compactSortIndices(employees);
    return renamed || changed || compacted;
  }

  double get totalWorkedHours {
    return shifts.values.fold(0, (sum, shift) => sum + shift.duration);
  }

  /// Unpaid break deducted from one shift. Every break figure (weekly paid
  /// hours, Mon-Sat / Sunday split, PDF columns) uses this one rule, so the
  /// parts always add up to the total.
  static double breakHoursForShift(
    Shift shift, {
    bool enableAutomaticBreaks = true,
    String breakBehavior = 'per_shift_toggle',
  }) {
    if (shift.isHoliday) return 0.0; // No breaks for holiday shifts

    // Always honor custom break minutes even when automatic breaks are off
    if (shift.customBreakMinutes != null) {
      return shift.customBreakMinutes! / 60.0;
    }

    // If automatic breaks are disabled globally, skip automatic logic
    if (!enableAutomaticBreaks) return 0.0;

    bool shouldCalculateBreak;
    switch (breakBehavior) {
      case 'always_on':
        shouldCalculateBreak = true;
        break;
      case 'always_off':
        shouldCalculateBreak = false;
        break;
      case 'per_shift_toggle':
      default:
        // Use per-shift setting, defaulting to true if not set
        shouldCalculateBreak = shift.enablePaidBreak ?? true;
        break;
    }
    if (!shouldCalculateBreak) return 0.0;

    // Automatic break: 4.5hrs = 15min, 6hrs = 30min
    final shiftHours = shift.duration;
    if (shiftHours >= 6.0) return 0.5;
    if (shiftHours >= 4.5) return 0.25;
    return 0.0;
  }

  // Calculate break time based on hours worked and global settings
  double calculateBreakHours(bool enableAutomaticBreaks, String breakBehavior) {
    return shifts.values.fold(
      0.0,
      (sum, shift) => sum +
          breakHoursForShift(shift,
              enableAutomaticBreaks: enableAutomaticBreaks, breakBehavior: breakBehavior),
    );
  }

  // Calculate break time based on hours worked
  // This getter now delegates to calculateBreakHours() to avoid double-counting
  // Uses default settings for backward compatibility
  double get breakHours {
    // Use calculateBreakHours with defaults: automatic breaks enabled, per-shift toggle behavior
    return calculateBreakHours(true, 'per_shift_toggle');
  }

  // Total scheduled hours (what appears on public schedule - no break deductions shown)
  double get totalScheduledHours {
    return totalWorkedHours; // Raw scheduled time for public viewing
  }

  // Total paid hours with global settings (scheduled hours MINUS unpaid breaks - for management/payroll)
  double calculateTotalPaidHours(bool enableAutomaticBreaks, String breakBehavior) {
    return totalWorkedHours - calculateBreakHours(enableAutomaticBreaks, breakBehavior);
  }

  // Total paid hours (scheduled hours MINUS unpaid breaks - for management/payroll)
  double get totalPaidHours {
    return totalWorkedHours - breakHours;
  }

  // Calculate total holiday hours used in this roster (8 hours per holiday by default, or custom)
  double get totalHolidayHoursUsed {
    double holidayHours = 0.0;
    for (final shift in shifts.values) {
      if (shift.isHoliday) {
        holidayHours += shift.customHolidayHours ?? 8.0; // Use custom hours or default 8
      }
    }
    return holidayHours;
  }

  // ---------------------------------------------------------------------
  // Holiday hours. These getters are the single source of truth: the roster
  // table, profile dialog, PDF, "next week" carry-forward and the automatic
  // recalculation all use them, so the numbers always agree.
  //
  // Stored on each week (values at the START of that week):
  //   accumulatedWorkedHours        hours counted so far this year
  //   accumulatedHolidayHours       holiday balance (includes hours carried
  //                                 over from last year)
  //   accumulatedHolidayHoursEarned holiday earned so far this year
  //   accumulatedHolidayHoursUsed   holiday taken so far this year
  // Profile overrides, entered on one week:
  //   customAccumulatedHours  corrects "hours so far this year"; the holiday
  //                           for the corrected hours (8% of the difference)
  //                           follows automatically
  //   customHolidayHours      a manual holiday adjustment (+ or -)
  // ---------------------------------------------------------------------

  static const double holidayAccrualRate = 0.08;

  /// Whether days on annual leave earn holiday like worked hours do.
  /// Off: only shifts actually worked earn holiday (the business's choice).
  /// Note: section 22(2) of the Organisation of Working Time Act 1997 treats
  /// time off for annual leave or a public holiday as time worked; set this
  /// to true to follow that.
  static const bool leaveCountsAsWorked = false;

  /// Hours that earn holiday this week: paid hours worked (plus annual leave
  /// taken, if [leaveCountsAsWorked] is on).
  double get hoursCountedForHoliday =>
      totalPaidHours + (leaveCountsAsWorked ? totalHolidayHoursUsed : 0.0);

  /// Holiday hours earned this week (8% of the hours above).
  double get holidayHoursEarnedThisWeek => hoursCountedForHoliday * holidayAccrualRate;

  /// Holiday that comes with a "custom base hours" correction: 8% of the
  /// hours added (or removed) by it. Clearing the correction removes it too.
  double get baseCorrectionHolidayHours => customAccumulatedHours == null
      ? 0.0
      : (customAccumulatedHours! - accumulatedWorkedHours) * holidayAccrualRate;

  /// Holiday available this week before any is taken.
  double get availableHolidayHours =>
      accumulatedHolidayHours +
      (customHolidayHours ?? 0.0) +
      baseCorrectionHolidayHours +
      holidayHoursEarnedThisWeek;

  /// Holiday balance at the end of this week. Can go below zero if someone
  /// took more leave than they had earned (shown in red).
  double get remainingAccumulatedHolidayHours => availableHolidayHours - totalHolidayHoursUsed;

  /// Hours counted so far this year, including this week.
  double get accumulatedHoursToDate =>
      (customAccumulatedHours ?? accumulatedWorkedHours) + hoursCountedForHoliday;

  /// Holiday earned so far this year, including this week (always 8% of the
  /// hours counted so far this year).
  double get holidayEarnedToDate => accumulatedHoursToDate * holidayAccrualRate;

  /// Holiday taken so far this year, including this week.
  double get holidayUsedToDate => accumulatedHolidayHoursUsed + totalHolidayHoursUsed;

  static const List<String> _mondayToSaturday = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

  double get totalMondayToSaturdayPaidHours =>
      mondayToSaturdayWorkedHours - mondayToSaturdayBreakHours;

  double get totalSundayPaidHours => sundayWorkedHours - sundayBreakHours;

  // For backward compatibility - now returns paid hours (after break deductions)
  double get totalHours {
    return totalPaidHours;
  }

  // Keep old method names for compatibility but redirect to new logic
  double get totalMondayToSaturdayHours {
    return totalMondayToSaturdayPaidHours;
  }

  double get totalSundayHours {
    return totalSundayPaidHours;
  }

  // Additional getters for detailed breakdown
  double get mondayToSaturdayWorkedHours {
    return shifts.entries
        .where((entry) => _mondayToSaturday.contains(entry.key))
        .fold(0.0, (sum, entry) => sum + entry.value.duration);
  }

  double get mondayToSaturdayBreakHours {
    return shifts.entries
        .where((entry) => _mondayToSaturday.contains(entry.key))
        .fold(0.0, (sum, entry) => sum + breakHoursForShift(entry.value));
  }

  double get sundayWorkedHours {
    final sundayShift = shifts['Sun']; // Use 'Sun' not 'Sunday'
    return sundayShift?.duration ?? 0.0;
  }

  double get sundayBreakHours {
    final sundayShift = shifts['Sun']; // Use 'Sun' not 'Sunday'
    return sundayShift == null ? 0.0 : breakHoursForShift(sundayShift);
  }

  // Alias for PDF compatibility
  double get totalWorkedThisRoster => totalWorkedHours;

  // For API compatibility with callers; getters compute on demand.
  void calculateHours() {
    // no-op
  }

  Map<String, dynamic> toJson() {
    final json = {
      'name': name,
      'sortIndex': sortIndex,
      'shifts': shifts.map((day, shift) => MapEntry(day, shift.toJson())),
      'accumulatedWorkedHours': accumulatedWorkedHours,
      'accumulatedTotalHours': accumulatedTotalHours,
      'accumulatedHolidayHours': accumulatedHolidayHours,
      'accumulatedHolidayHoursUsed': accumulatedHolidayHoursUsed,
      'accumulatedHolidayHoursEarned': accumulatedHolidayHoursEarned,
      'employeeColor': employeeColor?.toARGB32(), // <- persist ARGB
      'rosterStartDate': rosterStartDate?.millisecondsSinceEpoch,
      'rosterEndDate': rosterEndDate?.millisecondsSinceEpoch,
      'email': email,
      'contractType': contractType,
      'contractPdfPath': contractPdfPath,
      'contractPdfName': contractPdfName,
      'contractPdfBase64': contractPdfBase64,
      'customAccumulatedHours': customAccumulatedHours,
      'customHolidayHours': customHolidayHours,
      'documents': documents.map((doc) => doc.toJson()).toList(),
    };
    print('🔍 Employee.toJson for $name: ${shifts.length} shifts, ${documents.length} documents');
    return json;
  }

  static Employee fromJson(Map<String, dynamic> json) {
    final name = (json['name'] ?? '') as String;
    print('🔧 Employee.fromJson for $name starting...');
    
    final customAccum = (json['customAccumulatedHours'] as num?)?.toDouble();
    final customHoliday = (json['customHolidayHours'] as num?)?.toDouble();
    if (customAccum != null || customHoliday != null) {
      print('   ✅ Loaded custom values: accum=$customAccum, holiday=$customHoliday');
    }
    
    final shifts = (() {
      final raw = json['shifts'];
      print('🔧 Employee.fromJson $name: raw shifts type: ${raw.runtimeType}');
      if (raw is Map) {
        final shiftCount = raw.length;
        print('🔧 Employee.fromJson $name: processing $shiftCount shifts');
        return raw.map<String, Shift>((day, shiftJson) {
          return MapEntry(
            day.toString(),
            Shift.fromJson(Map<String, dynamic>.from(shiftJson as Map)),
          );
        });
      }
      print('🔧 Employee.fromJson $name: returning empty shifts map');
      return <String, Shift>{};
    })();
    
    
    // Parse documents list
    final documentsList = <EmployeeDocument>[];
    if (json['documents'] is List) {
      for (final docJson in json['documents'] as List) {
        try {
          documentsList.add(EmployeeDocument.fromJson(Map<String, dynamic>.from(docJson as Map)));
        } catch (e) {
          print('⚠️ Failed to parse document for $name: $e');
        }
      }
    }
    
    return Employee(
    name: name,
    sortIndex: (json['sortIndex'] as int?) ?? 0,
    shifts: shifts,
    accumulatedWorkedHours: _toDouble(json['accumulatedWorkedHours']),
    accumulatedTotalHours: _toDouble(json['accumulatedTotalHours']),
    accumulatedHolidayHours: _toDouble(json['accumulatedHolidayHours']),
    accumulatedHolidayHoursUsed: _toDouble(json['accumulatedHolidayHoursUsed']),
    accumulatedHolidayHoursEarned: _toDouble(json['accumulatedHolidayHoursEarned']),
    employeeColor: (json['employeeColor'] is int) ? Color(json['employeeColor'] as int) : null,
    rosterStartDate: json['rosterStartDate'] != null ? DateTime.fromMillisecondsSinceEpoch(json['rosterStartDate'] as int) : null,
    rosterEndDate: json['rosterEndDate'] != null ? DateTime.fromMillisecondsSinceEpoch(json['rosterEndDate'] as int) : null,
    email: json['email'] as String?,
    contractType: json['contractType'] as String?,
    contractPdfPath: json['contractPdfPath'] as String?,
      contractPdfName: json['contractPdfName'] as String?,
      contractPdfBase64: json['contractPdfBase64'] as String?,
    customAccumulatedHours: (json['customAccumulatedHours'] as num?)?.toDouble(),
    customHolidayHours: (json['customHolidayHours'] as num?)?.toDouble(),
    documents: documentsList,
  );
  }
}

// Safe numeric parsing
double _toDouble(Object? v) {
  if (v == null) return 0.0;
  if (v is num) return v.toDouble();
  return double.tryParse(v.toString()) ?? 0.0;
}

extension TimeOfDayExtension on TimeOfDay {
  // Converts TimeOfDay to a 24-hour formatted string (e.g., "14:30").
  String format24Hour() {
    final hour = this.hour.toString().padLeft(2, '0');
    final minute = this.minute.toString().padLeft(2, '0');
    return '$hour:$minute';
  }

  // Parses a 24-hour formatted string (nullable-safe).
  static TimeOfDay? from24Hour(String? time) {
    if (time == null) return null;
    final reg = RegExp(r'^\d{2}:\d{2}$');
    if (!reg.hasMatch(time)) return null;
    final parts = time.split(':');
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    return TimeOfDay(hour: h, minute: m);
  }
}
