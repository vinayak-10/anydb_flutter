import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/element_model.dart';
import '../core/logger.dart';
import 'storage_service.dart';
import 'meta_service.dart';
import 'event_trigger_service.dart';
import 'sqlite_helper.dart';
import 'isolate_worker.dart';
import 'workbook_service.dart';

class ElementDb {
  String key = '';
  List<dynamic> dbHeader = [];
  List<dynamic> dbSchema = [];
  final StorageService storage = StorageService();
  List<ElementModel> elements = [];
  List<dynamic> fullSchema = [];
  dynamic intf;
  late Meta metaService;
  EventTriggerService? _triggerService;
  bool initialized = false;
  bool _startupEventsRan = false;
  bool _startupEventsInFlight = false;
  List<String> _lastFilter = const ["Active"];
  VoidCallback? onChanged;
  static void Function(int count)? onRecordMutated;

  Future<void> init(dynamic schemaJson, dynamic interface) async {
    if (schemaJson is! Map) {
      debugPrint(
        "ElementDb.init error: schemaJson is not a Map! It is ${schemaJson.runtimeType}",
      );
      return;
    }

    final Map<String, dynamic> sj = Map<String, dynamic>.from(schemaJson);
    debugPrint("ElementDb.init: starting for ${sj['name']}");
    fullSchema = <dynamic>[sj];
    key = sj['name']?.toString() ?? "";

    final rawHeader = sj['header'] ?? [];
    debugPrint("ElementDb.init: rawHeader type is ${rawHeader.runtimeType}");
    dbHeader = _prepareHeader(rawHeader);

    final rawSchema = sj['schema'] ?? [];
    debugPrint("ElementDb.init: rawSchema type is ${rawSchema.runtimeType}");
    dbSchema = _prepareSchema(rawSchema);

    intf = interface;

    final List<dynamic>? tsPath = sj['meta']?['ts'];
    metaService = Meta(dbKey: key, tsPath: tsPath);

    if (sj.containsKey('events')) {
      _triggerService = EventTriggerService(
        db: this,
        eventsSchema: sj['events'],
      );
    }

    final storageConfig = sj['storage'] ?? [];
    await storage.init(
      key,
      storageConfig is List ? storageConfig : [storageConfig],
    );

    initialized = true;
    _startupEventsRan = false;
    _startupEventsInFlight = false;
    debugPrint("ElementDb.init: finished for $key");
  }

  List<dynamic> _prepareHeader(dynamic h) {
    if (h is List) return List<dynamic>.from(h);
    if (h is Map) {
      return <dynamic>[
        <dynamic>[h['title']?.toString() ?? ''],
        <dynamic>[h['subtitle']?.toString() ?? ''],
      ];
    }
    return <dynamic>[];
  }

  List<dynamic> _prepareSchema(dynamic s) {
    if (s is List) return List<dynamic>.from(s);
    if (s is Map) return <dynamic>[s];
    return <dynamic>[];
  }

  List<Map<String, dynamic>> segregate(
    List<Map<String, dynamic>> records, {
    List<String> types = const ["Active"],
  }) {
    if (types.contains("All")) return records;

    return records.where((rec) {
      if (rec.isEmpty) return false;
      final val = rec.values.first;
      if (val is! Map) return false;

      final meta = val['__meta__'];
      final time = meta is Map ? meta['time'] : null;

      bool isArchived = time is Map && time.containsKey('a');
      bool isDeleted = time is Map && time.containsKey('d');
      bool isActive = !isArchived && !isDeleted;

      bool match = false;
      for (var type in types) {
        if (type == "Active" && isActive) match = true;
        if (type == "Archived" && isArchived) match = true;
        if (type == "Deleted" && isDeleted) match = true;
      }
      return match;
    }).toList();
  }

  int _getSortTime(ElementModel e) {
    final data = e.fetch();
    if (data.isEmpty) return 0;
    final val = data.values.first;
    if (val is! Map) return 0;

    // 1. Try __meta__.time.u
    final meta = val['__meta__'];
    if (meta is Map && meta['time'] is Map) {
      final time = meta['time'] as Map;
      if (time['u'] is num) return (time['u'] as num).toInt();
      if (time['c'] is num) return (time['c'] as num).toInt();
    }

    // 2. Try simple-account transaction dates
    int maxTxTime = 0;
    for (var comp in e.components) {
      if (comp.runtimeType.toString().contains('SimpleAccount') ||
          comp.getType() == 'simple-account') {
        try {
          final dynamic sa = comp;
          final txTime = sa.getLastTransactionTime() as int;
          if (txTime > maxTxTime) {
            maxTxTime = txTime;
          }
        } catch (_) {}
      }
    }
    if (maxTxTime > 0) return maxTxTime;

    // 3. Try Registered On/created/date fields
    for (var entry in val.entries) {
      final lowerKey = entry.key.toLowerCase();
      if (lowerKey.contains('register') ||
          lowerKey.contains('created') ||
          lowerKey.contains('date')) {
        final entryVal = entry.value;
        if (entryVal is int) {
          return entryVal;
        } else if (entryVal is String) {
          final parsed = int.tryParse(entryVal);
          if (parsed != null) return parsed;
          final parsedDate = DateTime.tryParse(entryVal);
          if (parsedDate != null) return parsedDate.millisecondsSinceEpoch;
        }
      }
    }

    return 0;
  }

  Future<int> initDb({
    bool forced = false,
    List<String> filter = const ["Active"],
  }) async {
    if (initialized && !forced && elements.isNotEmpty) {
      return elements.length;
    }

    _lastFilter = filter;
    elements = [];

    final allData = await storage.fetch(
      filter: filter.isNotEmpty ? filter.first : 'Active',
    );

    // 2. Segregate/Filter records (Ported from RN)
    final filteredData = segregate(allData, types: filter);

    final now = DateTime.now().millisecondsSinceEpoch;
    const purgeThreshold = 120 * 60 * 60 * 1000; // 120 hours (5 days) in ms
    final List<String> keysToPurge = [];

    for (var data in filteredData) {
      final key = data.keys.first;
      final rawVal = data.values.first;
      if (rawVal is! Map) continue;
      final val = Map<String, dynamic>.from(rawVal);

      // Auto-purge logic for truly deleted items
      final meta = val['__meta__'];
      if (meta is Map && meta['time'] is Map && meta['time']['d'] is num) {
        final deleteTime = (meta['time']['d'] as num).toInt();
        if (now - deleteTime > purgeThreshold) {
          keysToPurge.add(key);
          continue;
        }
      }

      final element = ElementModel.lazy(dbSchema, intf, {key: val});
      elements.add(element);
    }

    if (keysToPurge.isNotEmpty) {
      try {
        await storage.removeAll(keysToPurge);
        logger.log(
          "ElementDb[$key]: Auto-purged ${keysToPurge.length} expired deleted record(s).",
        );
      } catch (e) {
        logger.log("ElementDb[$key]: Auto-purge error: $e");
      }
    }

    // Stable Sorting descending (newest first)
    elements.sort((a, b) {
      try {
        return _getSortTime(b).compareTo(_getSortTime(a));
      } catch (_) {
        return 0;
      }
    });

    initialized = true;

    // 3. Trigger Database Start once per DB open in the background so startup
    // auto-archiving never blocks the initial list view render.
    if (!_startupEventsRan && !_startupEventsInFlight && _triggerService != null) {
      _runStartupEventsInBackground();
    }

    return elements.length;
  }

  Future<void> _runStartupEventsInBackground() async {
    if (_startupEventsRan || _startupEventsInFlight || _triggerService == null) {
      return;
    }
    _startupEventsRan = true;
    _startupEventsInFlight = true;
    final sw = Stopwatch()..start();
    try {
      final allRecordsData = await storage.fetch(
        filter: 'All',
        allRecords: true,
      );
      int activeCount = 0;
      int archivedCount = 0;
      int deletedCount = 0;
      for (final rec in allRecordsData) {
        if (rec.isEmpty || rec.values.first is! Map) continue;
        final val = rec.values.first as Map;
        final meta = val['__meta__'];
        final time = meta is Map ? meta['time'] : null;
        final isA = time is Map && time.containsKey('a');
        final isD = time is Map && time.containsKey('d');
        if (isA) archivedCount++;
        if (isD) deletedCount++;
        if (!isA && !isD) activeCount++;
      }
      logger.log(
        "ElementDb[$key]: onDbStart scanning ${allRecordsData.length} records "
        "(active=$activeCount archived=$archivedCount deleted=$deletedCount).",
      );
      final bool changed = await _triggerService!.trigger(
        'onDbStart',
        allRecordsData,
      );
      sw.stop();
      logger.log(
        "ElementDb[$key]: onDbStart finished in ${sw.elapsedMilliseconds}ms (changed=$changed).",
      );
      if (changed) {
        await initDb(forced: true, filter: _lastFilter);
        onChanged?.call();
      }
    } catch (e, st) {
      logger.log("ElementDb[$key]: onDbStart background error: $e");
      debugPrint("ElementDb.onDbStart background error: $e\n$st");
    } finally {
      _startupEventsInFlight = false;
    }
  }

  Future<void> markArchive(
    ElementModel element, {
    List<String> reloadFilter = const ["Active"],
  }) async {
    final data = element.fetch();
    final key = data.keys.first;
    final val = data.values.first as Map<String, dynamic>;

    val['__meta__'] ??= {};
    val['__meta__']['time'] ??= {};
    val['__meta__']['time']['a'] = DateTime.now().millisecondsSinceEpoch;

    await storage.add(key, val);
    await initDb(forced: true, filter: reloadFilter);
    ElementDb.onRecordMutated?.call(1);
    onChanged?.call();
  }

  Future<void> markDelete(
    ElementModel element, {
    List<String> reloadFilter = const ["Active"],
  }) async {
    final data = element.fetch();
    final key = data.keys.first;
    final val = data.values.first as Map<String, dynamic>;

    val['__meta__'] ??= {};
    val['__meta__']['time'] ??= {};
    val['__meta__']['time']['d'] = DateTime.now().millisecondsSinceEpoch;

    await storage.add(key, val);
    await initDb(forced: true, filter: reloadFilter);
    ElementDb.onRecordMutated?.call(1);
    onChanged?.call();
  }

  Future<void> restore(
    ElementModel element, {
    List<String> reloadFilter = const ["Active"],
  }) async {
    final data = element.fetch();
    final key = data.keys.first;
    final val = data.values.first as Map<String, dynamic>;

    if (val['__meta__'] != null && val['__meta__']['time'] != null) {
      val['__meta__']['time'].remove('a');
      val['__meta__']['time'].remove('d');
    }

    await storage.add(key, val);
    await initDb(forced: true, filter: reloadFilter);
    ElementDb.onRecordMutated?.call(1);
    onChanged?.call();
  }

  Map<String, dynamic> getStats() {
    return metaService.getStats();
  }

  DateTime? _getExpiryDate(Map<String, dynamic> val) {
    final expiryKeywords = [
      'renewal',
      'expiry',
      'expire',
      'expiration',
      'valid',
      'end',
    ];
    for (var entry in val.entries) {
      if (entry.key == '__meta__') continue;
      final lowerKey = entry.key.toLowerCase();
      final entryVal = entry.value;
      if (expiryKeywords.any((k) => lowerKey.contains(k))) {
        if (entryVal is num) {
          final ms = entryVal.toInt();
          if (ms > 0) return DateTime.fromMillisecondsSinceEpoch(ms);
        } else if (entryVal is String) {
          final trimmed = entryVal.trim();
          final parsed = int.tryParse(trimmed);
          if (parsed != null && parsed > 0) {
            return DateTime.fromMillisecondsSinceEpoch(parsed);
          }
          final dt = DateTime.tryParse(trimmed);
          if (dt != null) return dt;
        }
      }
      if (entryVal is Map) {
        final nested = _getExpiryDate(Map<String, dynamic>.from(entryVal));
        if (nested != null) return nested;
      }
    }
    return null;
  }

  String? _findValueRecursively(Map<String, dynamic> map, String targetKey) {
    for (var entry in map.entries) {
      if (entry.key.toLowerCase() == targetKey.toLowerCase()) {
        final val = entry.value?.toString().trim();
        if (val != null && val.isNotEmpty) {
          return val;
        }
      }
      if (entry.value is Map) {
        final res = _findValueRecursively(
          Map<String, dynamic>.from(entry.value as Map),
          targetKey,
        );
        if (res != null && res.isNotEmpty) {
          return res;
        }
      }
    }
    return null;
  }

  Future<void> addRecord(ElementModel element) async {
    final data = element.fetch();
    final recordKey = data.keys.first;
    final recordVal = data.values.first;
    final Map<String, dynamic> recordValData = recordVal is Map
        ? Map<String, dynamic>.from(recordVal)
        : {};

    // 1. Retrieve the configured Business Unique Key
    final businessKeyName = await SqliteHelper.getBusinessUniqueKey(key);
    if (businessKeyName != null && businessKeyName.isNotEmpty) {
      // 2. Extract the value of the unique field from this incoming record recursively
      final businessKeyValue = _findValueRecursively(
        recordValData,
        businessKeyName,
      );

      if (businessKeyValue != null && businessKeyValue.isNotEmpty) {
        // 3. Search for any existing ACTIVE duplicate record in SQLite
        final activeRecord = await SqliteHelper.getActiveByBusinessKey(
          key,
          businessKeyValue,
        );
        if (activeRecord != null) {
          final activeKey = activeRecord.keys.first;

          // Only perform validation if it's a completely different record (different physical key)
          if (activeKey != recordKey) {
            final rawActiveVal = activeRecord.values.first;
            final Map<String, dynamic> activeVal = rawActiveVal is Map
                ? Map<String, dynamic>.from(rawActiveVal)
                : <String, dynamic>{};
            final expiryDate = _getExpiryDate(activeVal);

            bool isExpiring = false;
            if (expiryDate != null) {
              final daysRemaining = expiryDate
                  .difference(DateTime.now())
                  .inDays;
              if (daysRemaining <= 30) {
                isExpiring = true;
              }
            }

            if (isExpiring) {
              // Expiring <= 30 days: Auto-archive the old active duplicate record
              final Map<String, dynamic> activeMeta =
                  activeVal['__meta__'] is Map
                  ? Map<String, dynamic>.from(activeVal['__meta__'] as Map)
                  : <String, dynamic>{};
              final Map<String, dynamic> activeTime = activeMeta['time'] is Map
                  ? Map<String, dynamic>.from(activeMeta['time'] as Map)
                  : <String, dynamic>{};
              activeTime['a'] = DateTime.now().millisecondsSinceEpoch;
              activeMeta['time'] = activeTime;
              activeVal['__meta__'] = activeMeta;

              // Update old active record to archived
              await storage.add(activeKey, activeVal);
            } else {
              // Not expiring > 30 days (or no expiry date found): Block and notify user
              throw Exception(
                "Duplicate active record '$businessKeyValue' exists with more than 30 days remaining.",
              );
            }
          }
        }
      }
    }

    // Save the new record as active.
    // Inject wall-clock timestamps into __meta__.time so that
    // SqliteHelper._getLatestDateStatic() always resolves a real epoch ms value.
    // Without this, record_timestamps.timestamp is written as 0, causing the
    // report cache check (fileModifiedMs >= latestDbTs) to always pass and serve
    // a stale cached Excel file that omits the just-added record.
    // This mirrors the same pattern used by markArchive, markDelete, and restore.
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final Map<String, dynamic> metaMap = recordValData['__meta__'] is Map
        ? Map<String, dynamic>.from(recordValData['__meta__'] as Map)
        : <String, dynamic>{};
    final Map<String, dynamic> timeMap = metaMap['time'] is Map
        ? Map<String, dynamic>.from(metaMap['time'] as Map)
        : <String, dynamic>{};
    if (!timeMap.containsKey('c')) timeMap['c'] = nowMs; // creation — set once
    timeMap['u'] = nowMs; // modification — always update
    metaMap['time'] = timeMap;
    recordValData['__meta__'] = metaMap;
    await storage.add(recordKey, recordValData);

    // Check if record already exists in local list to prevent duplicates
    int existingIdx = elements.indexWhere((e) => e.key == recordKey);
    if (existingIdx != -1) {
      elements[existingIdx] = element;
      metaService.update(data);
    } else {
      elements.add(element);
      metaService.add(data);
    }

    // Force-reload the local list to perfectly reflect auto-archiving state
    await initDb(forced: true);
    ElementDb.onRecordMutated?.call(1);
    onChanged?.call();
  }

  Future<void> removeRecord(String recordKey) async {
    await storage.remove(recordKey);
    elements.removeWhere((e) => e.key == recordKey);
    metaService.delete(recordKey);
    ElementDb.onRecordMutated?.call(1);
    onChanged?.call();
  }

  Future<void> clear() async {
    await storage.clear();
    elements.clear();
    metaService = Meta(dbKey: key, tsPath: metaService.tsPath);
    onChanged?.call();
  }

  Future<void> importDb(List<dynamic> data, {bool wipeFirst = false}) async {
    if (wipeFirst) {
      await clear();
    }
    await storage.importData(data);
    await initDb(forced: true);
    ElementDb.onRecordMutated?.call(data.length);
    onChanged?.call();
  }

  Future<List<dynamic>> exportDb() async {
    return await storage.exportData();
  }

  bool _matchesFilterType(ElementModel e, String filterType) {
    final data = e.fetch();
    if (data.isEmpty) return false;
    final val = data.values.first;
    if (val is! Map) return false;
    final meta = val['__meta__'];
    final time = meta is Map ? meta['time'] : null;

    if (filterType == 'Active') {
      if (time is! Map) return true;
      return !time.containsKey('a') && !time.containsKey('d');
    }

    if (filterType == 'Archived') {
      if (time is! Map) return false;
      return time.containsKey('a');
    }

    if (filterType == 'Deleted') {
      if (time is! Map) return false;
      return time.containsKey('d');
    }

    return true;
  }

  List<ElementModel> applyFilter(String filterType) {
    if (filterType == 'All') return elements;
    return elements.where((e) => _matchesFilterType(e, filterType)).toList();
  }

  List<String> getSearchableFields(List<dynamic> schema) {
    List<String> fields = [];
    for (var f in schema) {
      if (f is Map) {
        if (f['searchable'] == true) {
          fields.add(f['name']?.toString() ?? '');
        }
        final subSchema = f['schema'] ?? f['elements'];
        if (subSchema is List) {
          fields.addAll(getSearchableFields(subSchema));
        }
      }
    }
    return fields.where((name) => name.isNotEmpty).toList();
  }

  List<ElementModel> search(
    String query, {
    bool exact = false,
    String filter = 'Active',
  }) {
    if (query.isEmpty) return elements;
    final filtered = applyFilter(filter);
    return filtered.where((e) => e.match(query, exact: exact)[0]).toList();
  }

  Future<List<ElementModel>> searchAsync(
    String query, {
    bool exact = false,
    String filter = 'Active',
  }) async {
    if (query.isEmpty) return elements;
    try {
      final searchableFields = getSearchableFields(dbSchema);
      final List<dynamic> rawResults = await IsolateWorker.instance
          .execute<List<dynamic>>('dbSearch', {
            'dbName': key,
            'query': query,
            'searchableFields': searchableFields,
            'exact': exact,
            'filter': filter,
          });

      final mappedResults = rawResults
          .map((item) => Map<String, dynamic>.from(item as Map))
          .toList();
      return mappedResults
          .map((data) => ElementModel.lazy(dbSchema, intf, data))
          .toList();
    } catch (e) {
      debugPrint(
        "ElementDb.searchAsync error, falling back to local sync search: $e",
      );
      return search(query, exact: exact, filter: filter);
    }
  }

  List<ElementModel> applyFilterTo(List<ElementModel> list, String filterType) {
    if (filterType == 'All') return list;
    return list.where((e) => _matchesFilterType(e, filterType)).toList();
  }

  Future<bool> isEmpty() async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getKeys().where((k) => k.startsWith('$key:')).isEmpty;
    }
    return await SqliteHelper.isTableEmpty(key);
  }

  Future<void> close() async {
    _startupEventsRan = false;
    _startupEventsInFlight = false;
    await _triggerService?.trigger('onDbStop');
  }
}

class DatabaseUpdateNotifier extends Notifier<Map<String, int>> {
  @override
  Map<String, int> build() => {};

  void increment(String dbKey) {
    WorkbookService().clearCache();
    IsolateWorker.instance.execute('dbClearCache', {'dbName': dbKey});
    state = {...state, dbKey: (state[dbKey] ?? 0) + 1};
  }
}

final databaseUpdateProvider =
    NotifierProvider<DatabaseUpdateNotifier, Map<String, int>>(
      DatabaseUpdateNotifier.new,
    );
