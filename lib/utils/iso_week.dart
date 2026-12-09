/// ISO-8601 week helpers shared by every screen that turns a roster name
/// like "Week 1 2027" into dates (and back).
///
/// Rules: weeks start on Monday, and week 1 is the week that contains
/// 4 January. Some years (e.g. 2026) therefore have a week 53, and the
/// first days of January can still belong to the previous year's last week.
///
/// All date maths here uses the DateTime(y, m, d + n) constructor instead of
/// adding Durations, so daylight-saving changes can never shift a date.
class IsoWeek {
  /// ISO week-numbering year (not always the calendar year of every day).
  final int year;
  final int week;

  const IsoWeek(this.year, this.week);

  static DateTime dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  static bool isSameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  /// Monday of ISO week 1 of [isoYear].
  static DateTime week1Monday(int isoYear) {
    final jan4 = DateTime(isoYear, 1, 4);
    return DateTime(isoYear, 1, 4 - (jan4.weekday - 1));
  }

  /// Monday of the given ISO week.
  static DateTime mondayOf(int isoYear, int week) {
    final w1 = week1Monday(isoYear);
    return DateTime(w1.year, w1.month, w1.day + (week - 1) * 7);
  }

  /// The ISO week that [date] falls in.
  static IsoWeek fromDate(DateTime date) {
    final d = dateOnly(date);
    // The Thursday of a week decides which year the week belongs to.
    final thursday = DateTime(d.year, d.month, d.day + (DateTime.thursday - d.weekday));
    final isoYear = thursday.year;
    final monday = DateTime(d.year, d.month, d.day - (d.weekday - 1));
    final w1 = week1Monday(isoYear);
    final days = DateTime.utc(monday.year, monday.month, monday.day)
        .difference(DateTime.utc(w1.year, w1.month, w1.day))
        .inDays;
    return IsoWeek(isoYear, days ~/ 7 + 1);
  }

  /// 52 or 53.
  static int weeksInYear(int isoYear) => fromDate(DateTime(isoYear, 12, 28)).week;

  static bool isValid(int isoYear, int week) =>
      week >= 1 && week <= weeksInYear(isoYear);

  /// For a week number with no year, pick the year whose week [week] is
  /// closest to [reference]. In December, "Week 1" means next January's week 1,
  /// not the one eleven months ago. Week 53 only exists every 5-6 years, so
  /// the search looks up to 7 years either way. Returns null if there is no
  /// such week (e.g. week 0 or 54).
  static IsoWeek? nearest(int week, DateTime reference) {
    if (week < 1 || week > 53) return null;
    final ref = dateOnly(reference);
    IsoWeek? best;
    int? bestDistance;
    for (var y = ref.year - 7; y <= ref.year + 7; y++) {
      if (!isValid(y, week)) continue;
      final m = mondayOf(y, week);
      final distance = DateTime.utc(m.year, m.month, m.day)
          .difference(DateTime.utc(ref.year, ref.month, ref.day))
          .inDays
          .abs();
      if (bestDistance == null || distance < bestDistance) {
        best = IsoWeek(y, week);
        bestDistance = distance;
      }
    }
    return best;
  }

  /// Turns a parsed name into a week: uses the year from the name when there
  /// is one, otherwise the occurrence nearest to [reference].
  static IsoWeek? resolve(ParsedWeekName parsed, DateTime reference) {
    if (parsed.year != null) {
      if (!isValid(parsed.year!, parsed.week)) return null;
      return IsoWeek(parsed.year!, parsed.week);
    }
    return nearest(parsed.week, reference);
  }

  /// The Monday a week roster covers. A year written in the name
  /// ("Week 1 2027") wins, because copied rosters can carry another week's
  /// stored dates; otherwise the stored date; otherwise the nearest week with
  /// that number to [reference]. Null if the name isn't a week name and
  /// there's no stored date.
  static DateTime? rosterMonday(String rosterName, DateTime? storedStart, DateTime reference) {
    final parsed = parseRosterName(rosterName);
    if (parsed != null && parsed.year != null) {
      final explicit = resolve(parsed, reference);
      if (explicit != null) return explicit.monday;
    }
    if (storedStart != null) return fromDate(storedStart).monday;
    if (parsed != null) return resolve(parsed, reference)?.monday;
    return null;
  }

  /// Finds "Week N" or "Week N YYYY" anywhere in a roster name.
  static ParsedWeekName? parseRosterName(String name) {
    final match = RegExp(r'Week\s+(\d+)(?:\s+(\d{4}))?', caseSensitive: false)
        .firstMatch(name);
    if (match == null) return null;
    final week = int.tryParse(match.group(1)!);
    if (week == null) return null;
    final year = match.group(2) != null ? int.tryParse(match.group(2)!) : null;
    return ParsedWeekName(week, year);
  }

  /// Sort key for roster lists: names with a year sort by (year, week);
  /// older names without a year keep their old place in front.
  static int sortKey(String name) {
    final parsed = parseRosterName(name);
    if (parsed == null) return 1 << 30;
    return (parsed.year ?? 0) * 100 + parsed.week;
  }

  DateTime get monday => mondayOf(year, week);

  DateTime get sunday {
    final m = monday;
    return DateTime(m.year, m.month, m.day + 6);
  }

  IsoWeek get next {
    final m = monday;
    return fromDate(DateTime(m.year, m.month, m.day + 7));
  }

  IsoWeek get previous {
    final m = monday;
    return fromDate(DateTime(m.year, m.month, m.day - 7));
  }

  /// The name new week rosters are saved under. Always includes the year so
  /// "Week 1" of 2027 can never be confused with "Week 1" of 2026.
  String get rosterName => 'Week $week $year';

  @override
  bool operator ==(Object other) =>
      other is IsoWeek && other.year == year && other.week == week;

  @override
  int get hashCode => Object.hash(year, week);

  @override
  String toString() => rosterName;
}

class ParsedWeekName {
  final int week;
  final int? year;
  const ParsedWeekName(this.week, this.year);
}
