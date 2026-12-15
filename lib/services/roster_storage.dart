import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/employee_document.dart';
import '../models/employee_model.dart';
import '../utils/iso_week.dart';
import 'holiday_recalculation_service.dart';
import 'firestore_service.dart';

/// Represents a roster that has been moved to trash
class TrashItem {
  final String trashKey;
  final String originalName;
  final DateTime deletedAt;
  final String rosterData;
  final String? styleData;
  
  const TrashItem({
    required this.trashKey,
    required this.originalName,
    required this.deletedAt,
    required this.rosterData,
    this.styleData,
  });
  
  /// Get a display name for the trash item
  String get displayName {
    final daysSince = DateTime.now().difference(deletedAt).inDays;
    if (daysSince == 0) {
      return '$originalName (deleted today)';
    } else if (daysSince == 1) {
      return '$originalName (deleted yesterday)';
    } else {
      return '$originalName (deleted $daysSince days ago)';
    }
  }
  
  /// Format deletion date for display
  String get formattedDeleteDate {
    final now = DateTime.now();
    final difference = now.difference(deletedAt);
    
    if (difference.inDays == 0) {
      if (difference.inHours == 0) {
        return '${difference.inMinutes} minutes ago';
      }
      return '${difference.inHours} hours ago';
    } else if (difference.inDays == 1) {
      return 'Yesterday';
    } else if (difference.inDays < 7) {
      return '${difference.inDays} days ago';
    } else {
      return '${deletedAt.day}/${deletedAt.month}/${deletedAt.year}';
    }
  }
}

class RosterStorage {
  // Cloud + local hybrid
  static final FirestoreService _cloud = FirestoreService();
  static bool _useCloud = false;
  static String? _uid;

  /// Identifies whose rosters are being used on this device: the signed-in
  /// account, or this device's local (signed-out) rosters. Used to remember
  /// one-time data clean-ups per set of rosters.
  static String get dataOwnerKey => (_useCloud && _uid != null) ? 'cloud_$_uid' : 'local';

  // Local stream controllers (live updates in local mode)
  static final _namesCtrl = StreamController<List<String>>.broadcast();
  static final Map<String, StreamController<List<Employee>>> _rosterCtrls = {};
  static bool _namesSeeded = false;

  /// Recover roster names from stored roster_* keys if the name list was cleared.
  /// This is a safety net so existing rosters are rediscovered even if
  /// `roster_names` was wiped (e.g., cache reset or older builds).
  static Future<int> recoverRosterNamesIfMissing() async {
    final prefs = await SharedPreferences.getInstance();

    // Keys that start with "roster_" but aren't rosters. Older versions
    // treated "roster_names" (the list itself) as a roster called "names".
    const notRosters = {'roster_names', 'roster_staff_data_v1'};
    final phantomNames = notRosters.map((k) => k.substring('roster_'.length)).toSet();

    final saved = prefs.getStringList('roster_names') ?? <String>[];
    final keys = prefs.getKeys();
    final derived = keys
        .where((k) => k.startsWith('roster_') && !notRosters.contains(k))
        .where((k) => prefs.get(k) is String) // roster data is stored as text
        .map((k) => k.substring('roster_'.length))
        .where((n) => n.isNotEmpty)
        .toSet();

    // Merge saved + derived while preserving the existing order, dropping
    // phantom entries added by older versions.
    final merged = saved.where((n) => !phantomNames.contains(n)).toList();
    final removed = saved.length - merged.length;
    for (final name in derived) {
      if (!merged.contains(name)) {
        merged.add(name);
      }
    }
    final added = merged.length - (saved.length - removed);

    if (added > 0 || removed > 0) {
      await _saveLocalRosterNames(merged);
      if (added > 0) print('✅ Recovered $added roster(s) from stored data');
      if (removed > 0) print('🧹 Removed $removed phantom roster name(s)');
    }

    return added;
  }

  static void _seedNamesOnce() {
    if (_namesSeeded) return;
    _namesSeeded = true;
    recoverRosterNamesIfMissing().then((_) async {
      final names = await _loadLocalRosterNames();
      if (!_namesCtrl.isClosed) _namesCtrl.add(names);
    });
  }

  /// After signing in, uploads rosters that exist only on this device (made
  /// while using the app without an account).
  ///
  /// Rosters the account already has are left alone: this device also keeps
  /// a backup copy of every roster it has opened, and those copies can be
  /// weeks old. Uploading them used to overwrite newer shifts and holidays
  /// entered on other devices.
  static Future<void> syncLocalToCloud({bool overwriteCloud = false}) async {
    if (!_useCloud || _uid == null) {
      print('ℹ️ syncLocalToCloud skipped: not in cloud mode');
      return;
    }

    // Rebuild the roster name list from any stored roster_* keys so nothing is missed
    await recoverRosterNamesIfMissing();

    final Set<String> cloudNames;
    try {
      cloudNames = (await _cloud.watchRosterNames().first.timeout(const Duration(seconds: 20)))
          .map((n) => n.toLowerCase())
          .toSet();
    } catch (e) {
      // Without the account's list we can't tell what's new; upload nothing.
      print('⚠️ syncLocalToCloud skipped: could not load the account\'s rosters ($e)');
      return;
    }

    final names = await _loadLocalRosterNames();
    final toUpload = names
        .where((n) => overwriteCloud || !cloudNames.contains(n.toLowerCase()))
        .toList();
    print('🔄 Uploading ${toUpload.length} of ${names.length} local roster(s) to the account...');

    for (final rosterName in toUpload) {
      try {
        final employees = await _loadLocalRoster(rosterName);
        await _cloud.createRoster(rosterName);
        if (employees.isNotEmpty) {
          await _cloud.saveRoster(rosterName, employees);
        }
        print('✅ Uploaded "$rosterName" (${employees.length} employees)');
      } catch (e) {
        print('⚠️ Failed to upload "$rosterName": $e');
      }
    }
  }

  static void _seedRosterStreamOnce(String rosterName) {
    print('🔍 _seedRosterStreamOnce called for: $rosterName');
    final existing = _rosterCtrls[rosterName];
    if (existing != null && !existing.isClosed) {
      print('✅ Stream controller already exists and is open');
      // CRITICAL: Always re-emit the current data when a new listener connects
      print('🔍 Re-loading and emitting current data for new listener...');
      loadRoster(rosterName).then((employees) {
        print('✅ Re-loaded ${employees.length} employees, re-emitting to stream');
        if (!existing.isClosed) {
          existing.add(employees);
          print('✅ Re-emitted current data to existing stream');
        }
      }).catchError((error) {
        print('❌ Error re-loading roster for stream: $error');
      });
      return;
    }
    print('🔍 Creating new stream controller...');
    final ctrl = StreamController<List<Employee>>.broadcast();
    _rosterCtrls[rosterName] = ctrl;
    print('🔍 Loading roster data...');
    loadRoster(rosterName).then((employees) {
      print('✅ Loaded ${employees.length} employees, adding to stream');
      if (!ctrl.isClosed) {
        ctrl.add(employees);
        print('✅ Added employees to new stream');
      }
    }).catchError((error) {
      print('❌ Error loading roster for stream: $error');
    });
  }

  /// Call this after auth changes. No-op in local-only mode.
  static Future<void> configureCloud(String? uid, {String? email, String? displayName}) async {
    _uid = uid;
    _useCloud = uid != null && uid.isNotEmpty;
    _cloud.configure(uid);
    if (!_useCloud) {
      // Seed local streams when returning to local mode
      _seedNamesOnce();
    }
  }

  /// Stream roster names (cloud) or local live stream
  static Stream<List<String>> watchRosterNames() {
    if (_useCloud && _uid != null) {
      return _cloud.watchRosterNames().map((names) => _sortRosterNames(names)).handleError((_) {
        // Fallback to local stream on error
        _seedNamesOnce();
        return <String>[];
      });
    }

    _seedNamesOnce();
    // Start every listener with the current list, then follow updates. The
    // controller only sends updates, so a screen that started listening after
    // the first one (e.g. the roster list after a page reload) used to see
    // "No rosters yet" even though the rosters were saved.
    return _localNamesThenUpdates().map((names) => _sortRosterNames(names));
  }

  static Stream<List<String>> _localNamesThenUpdates() async* {
    yield await _loadLocalRosterNames();
    yield* _namesCtrl.stream;
  }

  static Future<List<String>> _loadLocalRosterNames() async {
    final prefs = await SharedPreferences.getInstance();
    final names = prefs.getStringList('roster_names') ?? <String>[];
    // Sort roster names by week number
    return _sortRosterNames(names);
  }

  /// Sort roster names chronologically: "Week 52 2026" before "Week 1 2027".
  /// Older names without a year ("Week 5") keep sorting by week number, ahead
  /// of the year-tagged ones.
  static List<String> _sortRosterNames(List<String> names) {
    final sorted = List<String>.from(names);
    sorted.sort((a, b) {
      final aKey = IsoWeek.sortKey(a);
      final bKey = IsoWeek.sortKey(b);
      if (aKey != bKey) return aKey.compareTo(bKey);
      return a.compareTo(b);
    });
    return sorted;
  }

  /// Finds the saved roster for an ISO week, or null if there is none.
  ///
  /// Checks the year-tagged name first ("Week 1 2027"). An older name without
  /// a year ("Week 1") only counts if its stored dates really are that week,
  /// so last January's "Week 1" is never opened in place of next January's.
  static Future<String?> findRosterForWeek(IsoWeek target, {List<String>? names}) async {
    final rosterNames = names ?? await getRosterNamesOnce();
    final lowerNames = {for (final n in rosterNames) n.toLowerCase(): n};

    final exact = lowerNames[target.rosterName.toLowerCase()];
    if (exact != null) return exact;

    final legacy = lowerNames['week ${target.week}'];
    if (legacy != null) {
      final employees = await loadRoster(legacy);
      final start = employees.isNotEmpty ? employees.first.rosterStartDate : null;
      if (start != null && IsoWeek.fromDate(start) == target) return legacy;
    }
    return null;
  }

  /// Roster names for jobs that rewrite every roster (the holiday
  /// recalculation). When signed in, only the account's own list will do: a
  /// slow or failed lookup returns null instead of falling back to this
  /// device's local copy, which may be out of date. Signed out: local list.
  static Future<List<String>?> getRosterNamesForRewrite({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (_useCloud && _uid != null) {
      try {
        final names = await _cloud.watchRosterNames().first.timeout(timeout);
        return List<String>.from(names);
      } catch (e) {
        print('⚠️ Could not load the account\'s roster list: $e');
        return null;
      }
    }
    _seedNamesOnce();
    return List<String>.from(await _loadLocalRosterNames());
  }

  /// Get roster names once with cloud + local fallback. Avoids hanging on a
  /// cloud stream that never emits by timing out and returning local names.
  static Future<List<String>> getRosterNamesOnce({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    // Try cloud stream first when signed in
    if (_useCloud && _uid != null) {
      try {
        final names = await _cloud.watchRosterNames().first.timeout(timeout);
        if (names.isNotEmpty) return List<String>.from(names);
      } catch (e) {
        print('⚠️ getRosterNamesOnce cloud timed out/fell back: $e');
      }
    }

    // Fallback to local storage
    _seedNamesOnce();
    final names = await _loadLocalRosterNames();
    return List<String>.from(names);
  }

  static Future<void> _saveLocalRosterNames(List<String> names) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('roster_names', names);
    if (!_namesCtrl.isClosed) _namesCtrl.add(List<String>.from(names));
  }

  /// Create roster (cloud or local)
  static Future<void> createRoster(String rosterName, List<Employee> initialEmployees) async {
    // Cloud first
    if (_useCloud && _uid != null) {
      try {
        await _cloud.createRoster(rosterName);
        if (initialEmployees.isNotEmpty) {
          await _cloud.saveRoster(rosterName, initialEmployees);
        }
      } catch (e) {
        print('⚠️ Cloud createRoster failed, falling back to local: $e');
      }
    }

    // Always keep local backup
    final names = await _loadLocalRosterNames();
    if (!names.contains(rosterName)) {
      names.add(rosterName);
      await _saveLocalRosterNames(names);
    }
    await _saveLocalRoster(rosterName, initialEmployees);
    if (!_namesCtrl.isClosed) _namesCtrl.add(names);
  }

  static Future<void> deleteRoster(String rosterName) async {
    // Move to trash instead of permanent deletion
    await moveRosterToTrash(rosterName);
  }

  /// Move a roster to trash (soft delete)
  static Future<void> moveRosterToTrash(String rosterName) async {
    // Ensure cloud copy is removed so the roster list updates for signed-in users
    if (_useCloud && _uid != null) {
      await _cloud.moveRosterToTrash(rosterName);
    }

    final prefs = await SharedPreferences.getInstance();
    
    // Get roster data before moving to trash
    final rosterData = prefs.getString('roster_$rosterName');
    final styleData = prefs.getString('style_$rosterName');
    
    if (rosterData != null) {
      // Store in trash with timestamp
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final trashKey = 'trash_${timestamp}_$rosterName';
      
      final trashItem = {
        'originalName': rosterName,
        'deletedAt': timestamp,
        'rosterData': rosterData,
        'styleData': styleData,
      };
      
      await prefs.setString(trashKey, jsonEncode(trashItem));
      
      // Add to trash names list
      final trashNames = await _loadTrashRosterNames();
      trashNames.add(trashKey);
      await _saveTrashRosterNames(trashNames);
    }
    
    // Remove from active rosters
    await prefs.remove('roster_$rosterName');
    await prefs.remove('style_$rosterName');
    final names = await _loadLocalRosterNames();
    names.remove(rosterName);
    await _saveLocalRosterNames(names);

    final ctrl = _rosterCtrls[rosterName];
    ctrl?.add(const <Employee>[]);
  }

  /// Permanently delete a roster (bypass trash)
  static Future<void> permanentlyDeleteRoster(String rosterName) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('roster_$rosterName');
    await prefs.remove('style_$rosterName');
    final names = await _loadLocalRosterNames();
    names.remove(rosterName);
    await _saveLocalRosterNames(names);

    final ctrl = _rosterCtrls[rosterName];
    ctrl?.add(const <Employee>[]);
  }

  /// Get list of deleted rosters
  static Future<List<TrashItem>> getDeletedRosters() async {
    final trashNames = await _loadTrashRosterNames();
    final prefs = await SharedPreferences.getInstance();
    final trashItems = <TrashItem>[];
    
    for (final trashKey in trashNames) {
      final trashDataJson = prefs.getString(trashKey);
      if (trashDataJson != null) {
        try {
          final trashData = jsonDecode(trashDataJson) as Map<String, dynamic>;
          trashItems.add(TrashItem(
            trashKey: trashKey,
            originalName: trashData['originalName'] as String,
            deletedAt: DateTime.fromMillisecondsSinceEpoch(trashData['deletedAt'] as int),
            rosterData: trashData['rosterData'] as String,
            styleData: trashData['styleData'] as String?,
          ));
        } catch (e) {
          print('Error loading trash item $trashKey: $e');
        }
      }
    }
    
    // Sort by deletion date (newest first)
    trashItems.sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    return trashItems;
  }

  /// Restore a roster from trash
  static Future<void> restoreRoster(TrashItem trashItem, {String? newName}) async {
    final prefs = await SharedPreferences.getInstance();
    final restoreName = newName ?? trashItem.originalName;
    
    // Check if name already exists
    final existingNames = await _loadLocalRosterNames();
    if (existingNames.contains(restoreName)) {
      throw Exception('A roster with the name "$restoreName" already exists');
    }
    
    // Restore roster data
    await prefs.setString('roster_$restoreName', trashItem.rosterData);
    if (trashItem.styleData != null) {
      await prefs.setString('style_$restoreName', trashItem.styleData!);
    }
    
    // Add to active roster names
    existingNames.add(restoreName);
    await _saveLocalRosterNames(existingNames);
    
    // Remove from trash
    await prefs.remove(trashItem.trashKey);
    final trashNames = await _loadTrashRosterNames();
    trashNames.remove(trashItem.trashKey);
    await _saveTrashRosterNames(trashNames);
  }

  /// Permanently delete a roster from trash
  static Future<void> permanentlyDeleteFromTrash(TrashItem trashItem) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(trashItem.trashKey);
    final trashNames = await _loadTrashRosterNames();
    trashNames.remove(trashItem.trashKey);
    await _saveTrashRosterNames(trashNames);
  }

  /// Empty trash (permanently delete all trashed rosters)
  static Future<void> emptyTrash() async {
    final trashNames = await _loadTrashRosterNames();
    final prefs = await SharedPreferences.getInstance();
    
    for (final trashKey in trashNames) {
      await prefs.remove(trashKey);
    }
    
    await _saveTrashRosterNames([]);
  }

  static Future<List<String>> _loadTrashRosterNames() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList('trash_roster_names') ?? <String>[];
  }

  static Future<void> _saveTrashRosterNames(List<String> names) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('trash_roster_names', names);
  }

  /// Copy an existing roster to create a new one with the same employees and shifts
  static Future<void> copyRoster(String sourceRosterName, String newRosterName) async {
    print('🔍 copyRoster: Copying $sourceRosterName to $newRosterName');
    
    // Load the source roster data
    final sourceEmployees = await loadRoster(sourceRosterName);
    print('✅ Loaded ${sourceEmployees.length} employees from source roster');
    
    // Create deep copies of employees with same shifts but preserve accumulated hours
    final copiedEmployees = sourceEmployees.map((emp) => Employee(
      name: emp.name,
      sortIndex: emp.sortIndex,
      shifts: Map<String, Shift>.from(emp.shifts), // Deep copy shifts
      employeeColor: emp.employeeColor,
      accumulatedWorkedHours: emp.accumulatedWorkedHours,
      accumulatedTotalHours: emp.accumulatedTotalHours,
      accumulatedHolidayHours: emp.accumulatedHolidayHours,
      accumulatedHolidayHoursUsed: emp.accumulatedHolidayHoursUsed,
      accumulatedHolidayHoursEarned: emp.accumulatedHolidayHoursEarned,
      customAccumulatedHours: emp.customAccumulatedHours,
      customHolidayHours: emp.customHolidayHours,
      rosterStartDate: emp.rosterStartDate,
      rosterEndDate: emp.rosterEndDate,
      email: emp.email,
      contractType: emp.contractType,
      contractPdfPath: emp.contractPdfPath,
      contractPdfName: emp.contractPdfName,
      contractPdfBase64: emp.contractPdfBase64,
      documents: List<EmployeeDocument>.from(emp.documents),
    )).toList();
    
    print('✅ Created ${copiedEmployees.length} copied employees');
    
    // Create the new roster
    await createRoster(newRosterName, copiedEmployees);
    
    // Copy style settings if they exist
    try {
      final sourceStyle = await loadStyle(sourceRosterName);
      if (sourceStyle != null) {
        await saveStyle(newRosterName, sourceStyle);
        print('✅ Copied style settings');
      }
    } catch (e) {
      print('⚠️ Could not copy style settings: $e');
    }
    
    print('✅ Successfully copied roster $sourceRosterName to $newRosterName');
  }

  /// Stream roster employees for live multi-device sync
  static Stream<List<Employee>> watchRoster(String rosterName) {
    print('🔍 watchRoster called for: $rosterName');
    if (_useCloud && _uid != null) {
      return _cloud.watchRoster(rosterName).handleError((error) {
        print('⚠️ Cloud watchRoster error, falling back to local: $error');
        _seedRosterStreamOnce(rosterName);
        return <Employee>[];
      });
    }

    _seedRosterStreamOnce(rosterName);
    return _rosterCtrls[rosterName]!.stream;
  }

  /// Load roster (cloud-aware; used by copy-from-previous flow)
  static Future<List<Employee>> loadRoster(String rosterName) async {
    if (_useCloud && _uid != null) {
      try {
        final cloud = await _cloud.loadRoster(rosterName);
        if (cloud.isNotEmpty) {
          cloud.sort((a, b) => a.sortIndex.compareTo(b.sortIndex));
          if (Employee.repairRosterRowOrder(cloud, rosterName: rosterName)) {
            // Row order only; holiday totals don't change.
            unawaited(saveRoster(rosterName, cloud, updateFollowingWeeks: false));
          }
          return cloud;
        }
      } catch (e) {
        print('⚠️ Cloud loadRoster failed, using local: $e');
      }
    }
    return _loadLocalRoster(rosterName);
  }

  /// Loads a roster for the holiday recalculation, which writes results
  /// back. Signed in, only the account's copy is used, and a failed read
  /// throws: it's never replaced by this device's backup copy (which may be
  /// out of date) or mistaken for an empty roster.
  static Future<List<Employee>> loadRosterForRewrite(String rosterName) async {
    if (_useCloud && _uid != null) {
      return _cloud.loadRosterStrict(rosterName);
    }
    return _loadLocalRoster(rosterName);
  }

  /// Writes only the holiday starting totals of [changed] employees (and
  /// their profile overrides, for names in [overridesCleared]) into a roster.
  /// Shifts and other details aren't touched, so edits saved meanwhile -
  /// on this device or another - are kept.
  ///
  /// [expectedOwner] (a [dataOwnerKey] value) guards against writing one
  /// account's totals into another's rosters after a sign-out or account
  /// switch: if it no longer matches, this throws and writes nothing.
  static Future<void> saveHolidayTotals(
    String rosterName,
    List<Employee> changed, {
    Set<String> overridesCleared = const {},
    String? expectedOwner,
  }) async {
    if (expectedOwner != null && expectedOwner != dataOwnerKey) {
      throw StateError('Signed-in account changed; holiday update stopped');
    }
    if (changed.isEmpty) return;
    Map<String, dynamic> fieldsOf(Employee e) => {
          'accumulatedWorkedHours': e.accumulatedWorkedHours,
          'accumulatedTotalHours': e.accumulatedTotalHours,
          'accumulatedHolidayHours': e.accumulatedHolidayHours,
          'accumulatedHolidayHoursUsed': e.accumulatedHolidayHoursUsed,
          'accumulatedHolidayHoursEarned': e.accumulatedHolidayHoursEarned,
          if (overridesCleared.contains(e.name)) ...{
            'customAccumulatedHours': e.customAccumulatedHours,
            'customHolidayHours': e.customHolidayHours,
          },
        };

    if (_useCloud && _uid != null) {
      await _cloud.updateEmployeeFields(
        rosterName,
        {for (final e in changed) e.name: fieldsOf(e)},
      );
      return;
    }

    // Signed out: merge into a fresh copy of the local roster.
    final byName = {for (final e in changed) e.name: e};
    final fresh = await _loadLocalRoster(rosterName);
    if (fresh.isEmpty) return; // deleted meanwhile: don't bring it back
    for (final f in fresh) {
      final src = byName[f.name];
      if (src == null) continue;
      f.accumulatedWorkedHours = src.accumulatedWorkedHours;
      f.accumulatedTotalHours = src.accumulatedTotalHours;
      f.accumulatedHolidayHours = src.accumulatedHolidayHours;
      f.accumulatedHolidayHoursUsed = src.accumulatedHolidayHoursUsed;
      f.accumulatedHolidayHoursEarned = src.accumulatedHolidayHoursEarned;
      if (overridesCleared.contains(f.name)) {
        f.customAccumulatedHours = src.customAccumulatedHours;
        f.customHolidayHours = src.customHolidayHours;
      }
    }
    await saveRoster(rosterName, fresh, updateFollowingWeeks: false);
  }

  /// Saves a roster (cloud or local). Saving a week roster also brings the holiday totals of
  /// the weeks after it up to date in the background, so e.g. leave booked in
  /// Week 53 shows up in Week 1 straight away. The holiday recalculation
  /// passes [updateFollowingWeeks] false for its own saves.
  static Future<void> saveRoster(
    String rosterName,
    List<Employee> employees, {
    bool updateFollowingWeeks = true,
  }) async {
    final save = _saveRosterNow(rosterName, employees,
        updateFollowingWeeks: updateFollowingWeeks);
    _savesInFlight.add(save);
    try {
      await save;
    } finally {
      _savesInFlight.remove(save);
    }
  }

  static final Set<Future<void>> _savesInFlight = {};

  /// Waits for roster saves that are still being written (some screens
  /// don't wait for their saves), e.g. before opening another week.
  static Future<void> waitForSaves() async {
    while (_savesInFlight.isNotEmpty) {
      try {
        await Future.wait(_savesInFlight.toList());
      } catch (_) {
        // A failed save is reported where it was started.
      }
    }
  }

  static Future<void> _saveRosterNow(
    String rosterName,
    List<Employee> employees, {
    required bool updateFollowingWeeks,
  }) async {
    print('🔍 saveRoster called for: $rosterName with ${employees.length} employees');
    for (final emp in employees) {
      print('  - Employee: ${emp.name} with ${emp.shifts.length} shifts');
    }
    
    if (_useCloud && _uid != null) {
      try {
        await _cloud.saveRoster(rosterName, employees);
      } catch (e) {
        print('⚠️ Cloud saveRoster failed, falling back to local: $e');
      }
    }

    // Always keep local backup
    await _saveLocalRoster(rosterName, employees);
    
    // Only update the stream if controller exists and is not closed
    final ctrl = _rosterCtrls[rosterName];
    if (ctrl != null && !ctrl.isClosed) {
      print('🔍 Updating stream controller with ${employees.length} employees');
      // Create a deep copy to prevent reference issues and maintain sortIndex
      final employeesCopy = employees.asMap().entries.map((entry) {
        final index = entry.key;
        final e = entry.value;
        return Employee(
          name: e.name,
          sortIndex: e.sortIndex > 0 ? e.sortIndex : index, // Use existing or assign from position
          shifts: Map<String, Shift>.from(e.shifts),
          accumulatedWorkedHours: e.accumulatedWorkedHours,
          accumulatedTotalHours: e.accumulatedTotalHours,
          accumulatedHolidayHours: e.accumulatedHolidayHours,
          accumulatedHolidayHoursUsed: e.accumulatedHolidayHoursUsed,
          accumulatedHolidayHoursEarned: e.accumulatedHolidayHoursEarned,
          employeeColor: e.employeeColor,
          rosterStartDate: e.rosterStartDate,
          rosterEndDate: e.rosterEndDate,
          customAccumulatedHours: e.customAccumulatedHours,
          customHolidayHours: e.customHolidayHours,
          email: e.email,
          contractType: e.contractType,
          contractPdfPath: e.contractPdfPath,
          contractPdfName: e.contractPdfName,
          contractPdfBase64: e.contractPdfBase64,
          documents: List<EmployeeDocument>.from(e.documents),
        );
      }).toList();
      
      ctrl.add(employeesCopy);
      print('✅ Stream updated successfully');
    } else {
      print('⚠️ No stream controller available for $rosterName');
    }

    // Saved: now bring the following weeks' holiday totals up to date.
    if (updateFollowingWeeks &&
        RegExp(r'^Week\s+\d+', caseSensitive: false).hasMatch(rosterName)) {
      HolidayRecalculationService.scheduleUpdate();
    }
  }

  // ---- Local helpers ----

  static Future<List<Employee>> _loadLocalRoster(String rosterName) async {
    print('🔍 _loadLocalRoster called for: $rosterName');
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('roster_$rosterName');
    
    if (raw == null || raw.isEmpty) {
      print('❌ No data found for roster: $rosterName');
      return <Employee>[];
    }
    
    print('🔍 Raw data length: ${raw.length} characters');
    print('🔍 Raw data preview: ${raw.substring(0, raw.length > 200 ? 200 : raw.length)}...');
    
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final employees = decoded
            .map((e) => Employee.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList();
        
        if (Employee.repairRosterRowOrder(employees, rosterName: rosterName)) {
          unawaited(saveRoster(rosterName, employees));
        }

        print('✅ Successfully loaded ${employees.length} employees');
        for (final emp in employees) {
          print('  - Employee: ${emp.name} (sortIndex=${emp.sortIndex}) with ${emp.shifts.length} shifts');
          for (final entry in emp.shifts.entries) {
            print('    - ${entry.key}: ${entry.value.formatted()}');
          }
        }
        
        return employees;
      } else {
        print('❌ Decoded data is not a List: $decoded');
        return <Employee>[];
      }
    } catch (e, stackTrace) {
      print('❌ Error parsing roster data: $e');
      print('❌ Stack trace: $stackTrace');
      return <Employee>[];
    }
  }

  static Future<void> _saveLocalRoster(String rosterName, List<Employee> employees) async {
    print('🔍 _saveLocalRoster called for: $rosterName with ${employees.length} employees');
    
    for (final emp in employees) {
      print('  - Saving Employee: ${emp.name} with ${emp.shifts.length} shifts');
      for (final entry in emp.shifts.entries) {
        print('    - ${entry.key}: ${entry.value.formatted()}');
      }
    }
    
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode(employees.map((e) => e.toJson()).toList());
    
    print('🔍 Encoded data length: ${encoded.length} characters');
    print('🔍 Encoded data preview: ${encoded.substring(0, encoded.length > 200 ? 200 : encoded.length)}...');
    
    await prefs.setString('roster_$rosterName', encoded);
    print('✅ Data saved to SharedPreferences for roster: $rosterName');
    
    // Verify the save by reading it back
    final verification = prefs.getString('roster_$rosterName');
    if (verification != null && verification == encoded) {
      print('✅ Save verification successful');
    } else {
      print('❌ Save verification failed!');
    }

    // Do NOT update stream here - let saveRoster() handle it to avoid double updates
    print('✅ _saveLocalRoster completed successfully');
  }

  // ---- Appearance (colors) per roster — cloud-aware ----

  static Future<Map<String, dynamic>?> loadStyle(String rosterName) async {
    // FORCE LOCAL MODE - skip Firebase entirely for performance
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('style_$rosterName');
    if (raw == null) return null;
    try {
      final map = jsonDecode(raw);
      if (map is Map) return Map<String, dynamic>.from(map);
    } catch (_) {}
    return null;
    
    // Disabled Firebase code:
    // if (_useCloud && _uid != null) {
    //   try {
    //     final snap = await _rosterDoc(rosterName).get();
    //     final data = snap.data();
    //     final style = data?['style'];
    //     if (style is Map) {
    //       return Map<String, dynamic>.from(style);
    //     }
    //   } catch (_) {}
    //   return null;
    // }
  }

  static Future<void> saveStyle(String rosterName, Map<String, dynamic> style) async {
    // FORCE LOCAL MODE - skip Firebase entirely for performance
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('style_$rosterName', jsonEncode(style));
    
    // Disabled Firebase code:
    // if (_useCloud && _uid != null) {
    //   try {
    //     await _rosterDoc(rosterName).set({'style': style}, SetOptions(merge: true));
    //     return;
    //   } catch (_) {
    //     // Fall through to local
    //   }
    // }
  }

  // ---- Compute total hours for a roster (cloud-aware) ----

  static Future<double> getTotalHours(String rosterName) async {
    // FORCE LOCAL MODE - skip Firebase entirely for performance
    final emps = await _loadLocalRoster(rosterName);
    double total = 0.0;
    for (final e in emps) {
      total += e.totalHours;
    }
    return total;
    
    // Disabled Firebase code:
    // List<Employee> emps;
    // if (_useCloud && _uid != null) {
    //   try {
    //     final snap = await _rosterDoc(rosterName).get();
    //     final data = snap.data();
    //     final list = (data?['employees'] as List?) ?? const [];
    //     emps = list
    //         .map((e) => Employee.fromJson(Map<String, dynamic>.from(e as Map)))
    //         .toList();
    //   } catch (_) {
    //     emps = await _loadLocalRoster(rosterName);
    //   }
    // } else {
    //   emps = await _loadLocalRoster(rosterName);
    // }
  }

  /// After an override is entered for an employee on one week, clears that
  /// employee's old overrides on every LATER week so their totals follow on
  /// from the new value. (Copying the same value onto every later week would
  /// freeze their totals, or add the holiday adjustment again each week.)
  /// The holiday recalculation then rebuilds the later weeks.
  ///
  /// [customAccumulatedHours] / [customHolidayHours]: pass the value that was
  /// just set (non-null) to clear that kind of override on later weeks.
  /// Returns the count of rosters updated.
  static Future<int> applyCustomValuesForward({
    required String employeeName,
    required double? customAccumulatedHours,
    required double? customHolidayHours,
    DateTime? fromDate,
  }) async {
    print('🔍 applyCustomValuesForward: $employeeName after $fromDate');

    try {
      final rosterNames = await getRosterNamesOnce();
      final reference = IsoWeek.dateOnly(fromDate ?? DateTime.now());
      final key = Employee.canonicalStaffKey(employeeName);
      int updatedCount = 0;

      for (final rosterName in rosterNames) {
        if (IsoWeek.parseRosterName(rosterName) == null) continue; // week rosters only

        final employees = await loadRoster(rosterName);
        if (employees.isEmpty) continue;
        final monday = IsoWeek.rosterMonday(
            rosterName, employees.first.rosterStartDate, DateTime.now());
        if (monday == null || !monday.isAfter(reference)) continue;

        bool updated = false;
        for (final emp in employees) {
          if (Employee.canonicalStaffKey(emp.name) != key) continue;
          if (customAccumulatedHours != null && emp.customAccumulatedHours != null) {
            emp.customAccumulatedHours = null;
            updated = true;
          }
          if (customHolidayHours != null && emp.customHolidayHours != null) {
            emp.customHolidayHours = null;
            updated = true;
          }
        }

        if (updated) {
          await saveRoster(rosterName, employees);
          updatedCount++;
          print('✅ Cleared old overrides in $rosterName');
        }
      }

      print('🎉 applyCustomValuesForward: updated $updatedCount rosters');
      return updatedCount;
    } catch (e) {
      print('❌ Error in applyCustomValuesForward: $e');
      return 0;
    }
  }

  /// One-time helper: upload all local rosters to cloud for the signed-in user.
  /// Returns a summary with counts of rosters uploaded and any errors.
  static Future<Map<String, dynamic>> pushAllLocalRostersToCloud({bool overwrite = false}) async {
    if (!_useCloud || _uid == null) {
      throw Exception('Not signed in; cannot push rosters to cloud.');
    }

    final summary = {
      'uploaded': 0,
      'skipped': 0,
      'errors': <String, String>{},
    };

    final names = await _loadLocalRosterNames();
    for (final name in names) {
      try {
        final employees = await _loadLocalRoster(name);
        // Skip empty rosters unless overwriting explicitly
        if (employees.isEmpty && !overwrite) {
          summary['skipped'] = (summary['skipped'] as int) + 1;
          continue;
        }

        if (overwrite) {
          // Ensure roster exists in cloud; create if missing
          await _cloud.createRoster(name);
        } else {
          // Create if missing, ignore if exists
          try {
            await _cloud.createRoster(name);
          } catch (_) {
            // likely exists; proceed to save
          }
        }

        if (employees.isNotEmpty) {
          await _cloud.saveRoster(name, employees);
        }

        // Push style if present
        try {
          final style = await loadStyle(name);
          if (style != null && style.isNotEmpty) {
            await saveStyle(name, style);
          }
        } catch (_) {}

        summary['uploaded'] = (summary['uploaded'] as int) + 1;
      } catch (e) {
        (summary['errors'] as Map<String, String>)[name] = e.toString();
      }
    }

    return summary;
  }
}
