import 'package:flutter/foundation.dart';
import 'element_db.dart';
import '../core/logger.dart';
import '../core/value_extractor.dart';
import 'storage_service.dart';

abstract class EventPredicate {
  String getName();
  Future<dynamic> execute(
    Map<String, dynamic> record,
    List<dynamic> prevResults,
  );
}

class EventActionMatch extends EventPredicate {
  final Map<String, dynamic> schema;
  final List<dynamic> dbSchema;
  final ValueExtractor extractor = ValueExtractor();

  EventActionMatch(this.schema, this.dbSchema, dynamic repoIntf) {
    extractor.init(schema['parameter']['key'], dbSchema, repoIntf);
  }

  @override
  String getName() => "match";

  @override
  Future<dynamic> execute(
    Map<String, dynamic> record,
    List<dynamic> prevResults,
  ) async {
    final vals = extractor.extract(record);
    if (vals.isEmpty) return Future.error("No value extracted");

    final ts = _toTimestamp(vals[0]);
    if (ts <= 0) return Future.error("No valid timestamp");
    final predicate = schema['parameter']['predicate'] ?? {};
    final now = DateTime.now();

    if (predicate.containsKey('before')) {
      final before = predicate['before'];
      final target = now
          .subtract(
            Duration(
              days: (before['dd'] ?? 0),
              // Simplification for months/years
            ),
          )
          .subtract(
            Duration(
              days: (before['mm'] ?? 0) * 30 + (before['yy'] ?? 0) * 365,
            ),
          );

      if (ts < target.millisecondsSinceEpoch) return ts;
    }

    if (predicate.containsKey('after')) {
      final after = predicate['after'];
      final target = now
          .add(Duration(days: (after['dd'] ?? 0)))
          .add(
            Duration(days: (after['mm'] ?? 0) * 30 + (after['yy'] ?? 0) * 365),
          );

      if (ts > target.millisecondsSinceEpoch) return ts;
    }

    return Future.error("No match");
  }

  int _toTimestamp(dynamic val) {
    if (val is num) return val.toInt();
    if (val is String) {
      final trimmed = val.trim();
      return int.tryParse(trimmed) ??
          DateTime.tryParse(trimmed)?.millisecondsSinceEpoch ??
          0;
    }
    return 0;
  }
}

class EventActionMeta extends EventPredicate {
  final Map<String, dynamic> schema;
  final List<dynamic> dbSchema;
  final StorageService storage;
  final ValueExtractor? srcExtractor;
  late String what;

  EventActionMeta(this.schema, this.dbSchema, this.storage, dynamic repoIntf)
    : srcExtractor = schema['parameter']['src'] != null
          ? ValueExtractor()
          : null {
    if (srcExtractor != null) {
      srcExtractor!.init(schema['parameter']['src'], dbSchema, repoIntf);
    }
    switch (schema['parameter']['modify']) {
      case "time.create":
        what = "c";
        break;
      case "time.update":
        what = "u";
        break;
      case "time.archive":
        what = "a";
        break;
      case "time.delete":
        what = "d";
        break;
      default:
        what = "";
    }
  }

  @override
  String getName() => "meta";

  int? _parseTimestamp(dynamic val) {
    int ts = 0;
    if (val is num) {
      ts = val.toInt();
    } else if (val is String) {
      final trimmed = val.trim();
      ts =
          int.tryParse(trimmed) ??
          DateTime.tryParse(trimmed)?.millisecondsSinceEpoch ??
          0;
    }
    return ts > 0 ? ts : null;
  }

  bool lastWriteSucceeded = false;
  Map<String, Map<String, dynamic>>? pendingWrites;

  @override
  Future<dynamic> execute(
    Map<String, dynamic> record,
    List<dynamic> prevResults,
  ) async {
    lastWriteSucceeded = false;
    if (what.isEmpty) return Future.error("Unsupported meta field");

    int value2Update;
    if (srcExtractor != null) {
      final vals = srcExtractor!.extract(record);
      final parsed = vals.isNotEmpty ? _parseTimestamp(vals[0]) : null;
      if (parsed == null) {
        // Do not fall back to DateTime.now(), and do not abort later
        // independent meta updates in the same action (e.g., time.update
        // after a missing Registered On).
        return null;
      }
      value2Update = parsed;
    } else {
      value2Update = DateTime.now().millisecondsSinceEpoch;
    }

    final key = record.keys.first;
    final rawValue = record.values.first;
    if (rawValue is! Map) return Future.error("Invalid record payload");
    final valueO = Map<String, dynamic>.from(rawValue);
    bool updated = false;

    final Map<String, dynamic> meta = valueO['__meta__'] is Map
        ? Map<String, dynamic>.from(valueO['__meta__'] as Map)
        : <String, dynamic>{"time": <String, dynamic>{"c": 0, "u": 0}, "flags": <dynamic>[]};
    final Map<String, dynamic> time = meta['time'] is Map
        ? Map<String, dynamic>.from(meta['time'] as Map)
        : <String, dynamic>{"c": 0, "u": 0};

    switch (what) {
      case "c":
        if (!time.containsKey("a") &&
            !time.containsKey("d") &&
            time["c"] != value2Update) {
          time["c"] = value2Update;
          updated = true;
        }
        break;
      case "u":
        if (!time.containsKey("a") &&
            !time.containsKey("d") &&
            time["u"] != value2Update) {
          time["u"] = value2Update;
          updated = true;
        }
        break;
      case "a":
        if (!time.containsKey("a") && !time.containsKey("d")) {
          time["a"] = value2Update;
          updated = true;
        }
        break;
      case "d":
        if (!time.containsKey("d")) {
          time["d"] = value2Update;
          updated = true;
        }
        break;
    }

    if (updated) {
      meta['time'] = time;
      valueO['__meta__'] = meta;
      if (pendingWrites != null) {
        pendingWrites![key] = valueO;
      } else {
        await storage.add(key, valueO);
      }
      record[key] = valueO;
      lastWriteSucceeded = true;
      return value2Update;
    }
    // Already up-to-date: do not abort subsequent predicates (e.g., time.update
    // after time.create in "Update Meta Create & Update time").
    return value2Update;
  }
}

class EventActionDelete extends EventPredicate {
  final StorageService storage;
  Set<String>? pendingDeletes;
  EventActionDelete(this.storage);

  @override
  String getName() => "delete";

  @override
  Future<dynamic> execute(
    Map<String, dynamic> record,
    List<dynamic> prevResults,
  ) async {
    final key = record.keys.first;
    if (pendingDeletes != null) {
      pendingDeletes!.add(key);
    } else {
      await storage.remove(key);
    }
    return key;
  }
}

class EventAction {
  final String name;
  final List<EventPredicate> predicates = [];

  EventAction(this.name);

  void init(
    Map<String, dynamic> schema,
    List<dynamic> dbSchema,
    StorageService storage,
    dynamic repoIntf,
  ) {
    final preds = schema['predicates'] as List<dynamic>? ?? [];
    for (var p in preds) {
      switch (p['type']) {
        case 'match':
          predicates.add(EventActionMatch(p, dbSchema, repoIntf));
          break;
        case 'meta':
          predicates.add(EventActionMeta(p, dbSchema, storage, repoIntf));
          break;
        case 'delete':
          predicates.add(EventActionDelete(storage));
          break;
        // Other types like export/generate can be added here
      }
    }
  }

  Future<Map<String, dynamic>> executeAll(
    List<Map<String, dynamic>>? records, {
    Map<String, Map<String, dynamic>>? pendingWrites,
    Set<String>? pendingDeletes,
  }) async {
    Map<String, dynamic> stats = {"success": 0, "failure": 0, "updated": false};
    if (records == null) return stats;

    for (var record in records) {
      List<dynamic> results = [];
      bool sequenceSuccess = true;

      for (var pred in predicates) {
        try {
          if (pred is EventActionMeta) {
            pred.pendingWrites = pendingWrites;
          } else if (pred is EventActionDelete) {
            pred.pendingDeletes = pendingDeletes;
          }
          final res = await pred.execute(record, results);
          results.add(res);
          if (pred is EventActionMeta && pred.lastWriteSucceeded) {
            stats["updated"] = true;
          } else if (pred is EventActionDelete) {
            // Ensure a deleted record is never re-inserted by a pending write flush
            final deletedKey = record.keys.isNotEmpty ? record.keys.first : null;
            if (deletedKey != null) pendingWrites?.remove(deletedKey);
            stats["updated"] = true;
          }
        } catch (e) {
          sequenceSuccess = false;
          break;
        } finally {
          if (pred is EventActionMeta) {
            pred.pendingWrites = null;
          } else if (pred is EventActionDelete) {
            pred.pendingDeletes = null;
          }
        }
      }

      if (sequenceSuccess) {
        stats["success"]++;
      } else {
        stats["failure"]++;
      }
    }
    return stats;
  }
}

class EventTriggerService {
  final ElementDb db;
  final Map<String, dynamic> eventsSchema;
  final List<EventAction> _actions = [];
  final Map<String, List<EventAction>> _triggers = {};

  EventTriggerService({required this.db, required this.eventsSchema}) {
    _init();
  }

  void _init() {
    final actionSchemas = eventsSchema['actions'] as List<dynamic>? ?? [];
    final dbSchema = db.dbSchema;

    for (var schema in actionSchemas) {
      final action = EventAction(schema['name']);
      action.init(schema, dbSchema, db.storage, db.intf);
      _actions.add(action);
    }

    _triggers['onDbStart'] = _getActions(eventsSchema['onDbStart']);
    _triggers['onDbStop'] = _getActions(eventsSchema['onDbStop']);
    _triggers['onDbEntryAdd'] = _getActions(eventsSchema['onDbEntryAdd']);
    _triggers['onDbEntryUpdate'] = _getActions(eventsSchema['onDbEntryUpdate']);
    _triggers['onDbEntryDelete'] = _getActions(eventsSchema['onDbEntryDelete']);
  }

  List<EventAction> _getActions(dynamic names) {
    if (names is! List) return [];
    List<EventAction> result = [];
    for (var name in names) {
      try {
        result.add(_actions.firstWhere((a) => a.name == name));
      } catch (e) {
        debugPrint("EventTrigger: Action '$name' not found.");
      }
    }
    return result;
  }

  Future<bool> trigger(
    String eventName, [
    List<Map<String, dynamic>>? records,
  ]) async {
    final actions = _triggers[eventName];
    if (actions == null || actions.isEmpty) return false;

    final targetRecords = records ?? await db.storage.fetch();
    final pendingWrites = <String, Map<String, dynamic>>{};
    final pendingDeletes = <String>{};
    bool anyUpdated = false;

    for (var action in actions) {
      final result = await action.executeAll(
        targetRecords,
        pendingWrites: pendingWrites,
        pendingDeletes: pendingDeletes,
      );
      if (result['updated'] == true) {
        anyUpdated = true;
        debugPrint("EventTrigger: Action ${action.name} updated records.");
      }
    }

    if (pendingDeletes.isNotEmpty) {
      for (final deletedKey in pendingDeletes) {
        pendingWrites.remove(deletedKey);
      }
      await db.storage.removeAll(pendingDeletes.toList());
      logger.log(
        "EventTrigger[$eventName]: Purged ${pendingDeletes.length} record(s) in a single batch.",
      );
    }

    if (pendingWrites.isNotEmpty) {
      await db.storage.addAll(pendingWrites);
      logger.log(
        "EventTrigger[$eventName]: Flushed ${pendingWrites.length} record update(s) in a single batch.",
      );
    }

    return anyUpdated || pendingWrites.isNotEmpty || pendingDeletes.isNotEmpty;
  }
}
