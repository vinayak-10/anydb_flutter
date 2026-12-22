import 'dart:ffi';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/open.dart';
import 'package:anydb_flutter/components/simple_account.dart';
import 'package:anydb_flutter/core/value_extractor.dart';
import 'package:anydb_flutter/models/element_model.dart';
import 'package:anydb_flutter/services/element_db.dart';
import 'package:anydb_flutter/services/event_trigger_service.dart';
import 'package:anydb_flutter/services/meta_service.dart';
import 'package:anydb_flutter/services/sqlite_helper_native.dart';
import 'package:anydb_flutter/services/storage_service.dart';

class _InMemoryStorageService extends StorageService {
  final Map<String, Map<String, dynamic>> records;
  final List<String> writtenKeys = [];
  int addAllCalls = 0;
  int removeAllCalls = 0;

  _InMemoryStorageService(this.records);

  @override
  Future<List<Map<String, dynamic>>> fetch({
    String filter = 'Active',
    bool allRecords = false,
  }) async {
    return records.entries.map((e) => {e.key: e.value}).toList();
  }

  @override
  Future<void> add(String key, Map<String, dynamic> val) async {
    writtenKeys.add(key);
    records[key] = val;
  }

  @override
  Future<void> addAll(Map<String, Map<String, dynamic>> items) async {
    addAllCalls++;
    records.addAll(items);
  }

  @override
  Future<void> remove(String key) async {
    records.remove(key);
  }

  @override
  Future<void> removeAll(List<String> keys) async {
    removeAllCalls++;
    for (final k in keys) {
      records.remove(k);
    }
  }
}

class _FakeElementDb extends ElementDb {
  final _InMemoryStorageService fakeStorage;
  _FakeElementDb(this.fakeStorage);

  @override
  StorageService get storage => fakeStorage;
}

Map<String, dynamic> _sampleAccountSchema() => {
  'type': 'simple-account',
  'name': 'Account',
  'version': '1.0.0',
  'schema': {
    'type': 'composite',
    'name': 'Entry',
    'version': '1.0.0',
    'elements': [
      {'type': 'dateTime', 'name': 'Date', 'id': 'Transaction-Date'},
      {'type': 'number', 'name': 'Charges', 'id': 'Debit'},
      {'type': 'number', 'name': 'Paid', 'id': 'Credit'},
    ],
  },
};

Map<String, dynamic> _sampleEventsSchema() => {
  'actions': [
    {
      'name': 'Update Meta Create & Update time',
      'predicates': [
        {
          'type': 'meta',
          'parameter': {
            'modify': 'time.create',
            'src': {
              'type': 'values',
              'value': [
                ['Registration', 'Registered On'],
              ],
            },
          },
        },
        {
          'type': 'meta',
          'parameter': {
            'modify': 'time.update',
            'src': {
              'type': 'function',
              'value': [
                {
                  'operation': 'invoke',
                  'on': 'Account',
                  'what': 'get-last-transaction-time',
                  'parameters': {'return': 'value'},
                },
              ],
            },
          },
        },
      ],
    },
    {
      'name': 'Archive non-visitor since 3 months',
      'predicates': [
        {
          'type': 'match',
          'parameter': {
            'type': 'date',
            'key': {
              'type': 'values',
              'value': [
                ['__meta__', 'time', 'u'],
              ],
            },
            'predicate': {
              'before': {'yy': 0, 'mm': 3, 'dd': 0},
            },
          },
        },
        {
          'type': 'meta',
          'parameter': {'modify': 'time.archive'},
        },
      ],
    },
  ],
  'onDbStart': [
    'Update Meta Create & Update time',
    'Archive non-visitor since 3 months',
  ],
};

void main() {
  group('SimpleAccount invokeValue & populate isolation', () {
    test('returns max timestamp across out-of-order transactions and resets on empty', () {
      final account = SimpleAccount();
      account.init(_sampleAccountSchema(), null);

      final older = DateTime(2025, 1, 10).millisecondsSinceEpoch;
      final newer = DateTime(2025, 6, 15).millisecondsSinceEpoch;

      account.populate({
        'Account': {
          '1.0.0': [
            {'Date': older, 'Charges': 50, 'Paid': 50},
            {'Date': newer, 'Charges': 50, 'Paid': 50},
          ],
        },
      });

      expect(
        account.invokeValue(
          method: 'get-last-transaction-time',
          parameters: {'return': 'value'},
        ),
        newer,
      );

      // Re-populating with a record lacking Account must NOT leak prior transactions
      account.populate({'Profile': {'Display Name': 'New Patient'}});
      expect(
        account.invokeValue(
          method: 'get-last-transaction-time',
          parameters: {'return': 'value'},
        ),
        isNull,
      );
    });

    test('ValueExtractor uses invokeValue for function extraction', () {
      final txTime = DateTime(2025, 3, 1).millisecondsSinceEpoch;
      final extractor = ValueExtractor();
      extractor.init(
        {
          'type': 'function',
          'value': [
            {
              'operation': 'invoke',
              'on': 'Account',
              'what': 'get-last-transaction-time',
              'parameters': {'return': 'value'},
            },
          ],
        },
        [_sampleAccountSchema()],
        null,
      );

      final res1 = extractor.extract({
        'p1': {
          'Account': {
            '1.0.0': [
              {'Date': txTime},
            ],
          },
        },
      });
      expect(res1, [txTime]);

      final res2 = extractor.extract({
        'p2': {'Profile': {'Display Name': 'Empty'}},
      });
      expect(res2, isEmpty);
    });

    test('invokeValueFromRaw reads max timestamp without inflating componentsArray', () {
      final account = SimpleAccount();
      account.init(_sampleAccountSchema(), null);
      final older = DateTime(2025, 2, 1).millisecondsSinceEpoch;
      final newer = DateTime(2025, 8, 20).millisecondsSinceEpoch;

      final ts = account.invokeValueFromRaw(
        recordMap: {
          'Account': {
            '1.0.0': [
              {'Date': older},
              {'Date': newer},
            ],
          },
        },
        method: 'get-last-transaction-time',
        parameters: {'return': 'value'},
      );
      expect(ts, newer);
      expect(account.componentsArray, isEmpty);

      final missing = account.invokeValueFromRaw(
        recordMap: {'Profile': {'Display Name': 'No Account'}},
        method: 'get-last-transaction-time',
        parameters: {'return': 'value'},
      );
      expect(missing, isNull);
    });
  });

  group('EventTriggerService auto-archive', () {
    test('repairs time.u and archives old non-visitors while skipping recent/empty/deleted', () async {
      final now = DateTime.now();
      final oldTx = now.subtract(const Duration(days: 120)).millisecondsSinceEpoch;
      final recentTx = now.subtract(const Duration(days: 10)).millisecondsSinceEpoch;
      final regDate = now.subtract(const Duration(days: 200)).millisecondsSinceEpoch;

      final fakeStorage = _InMemoryStorageService({
        'old_visitor': {
          'Registration': {'Registered On': regDate},
          'Account': {
            '1.0.0': [
              {'Date': oldTx},
            ],
          },
          // Simulate prior bug where time.u was overwritten to NOW
          '__meta__': {
            'time': {'c': regDate, 'u': now.millisecondsSinceEpoch},
          },
        },
        'recent_visitor': {
          'Registration': {'Registered On': regDate},
          'Account': {
            '1.0.0': [
              {'Date': recentTx},
            ],
          },
          '__meta__': {
            'time': {'c': regDate, 'u': now.millisecondsSinceEpoch},
          },
        },
        'no_tx_new': {
          'Registration': {'Registered On': now.millisecondsSinceEpoch},
          '__meta__': {
            'time': {
              'c': now.millisecondsSinceEpoch,
              'u': now.millisecondsSinceEpoch,
            },
          },
        },
        'missing_meta_time': {
          'Registration': {'Registered On': now.millisecondsSinceEpoch},
          '__meta__': {
            'time': {'c': 0, 'u': 0},
          },
        },
        'deleted_old': {
          'Registration': {'Registered On': regDate},
          'Account': {
            '1.0.0': [
              {'Date': oldTx},
            ],
          },
          '__meta__': {
            'time': {
              'c': regDate,
              'u': oldTx,
              'd': now.subtract(const Duration(days: 1)).millisecondsSinceEpoch,
            },
          },
        },
      });

      final db = _FakeElementDb(fakeStorage);
      db.dbSchema = [_sampleAccountSchema()];
      final service = EventTriggerService(
        db: db,
        eventsSchema: _sampleEventsSchema(),
      );

      final records = await fakeStorage.fetch(filter: 'All', allRecords: true);
      final changed = await service.trigger('onDbStart', records);
      expect(changed, isTrue);
      // All updates must be flushed in a single batch call (0 per-record add calls)
      expect(fakeStorage.addAllCalls, 1);
      expect(fakeStorage.writtenKeys, isEmpty);

      // old_visitor: time.u repaired to oldTx AND archived
      final oldMeta = fakeStorage.records['old_visitor']!['__meta__']['time'];
      expect(oldMeta['u'], oldTx);
      expect(oldMeta.containsKey('a'), isTrue);

      // recent_visitor: time.u repaired to recentTx AND NOT archived
      final recentMeta =
          fakeStorage.records['recent_visitor']!['__meta__']['time'];
      expect(recentMeta['u'], recentTx);
      expect(recentMeta.containsKey('a'), isFalse);

      // no_tx_new: time.u untouched AND NOT archived (no leak from old_visitor)
      final newMeta = fakeStorage.records['no_tx_new']!['__meta__']['time'];
      expect(newMeta['u'], isNot(oldTx));
      expect(newMeta.containsKey('a'), isFalse);

      // missing_meta_time: time.u == 0 does NOT falsely trigger archive
      final missingMeta =
          fakeStorage.records['missing_meta_time']!['__meta__']['time'];
      expect(missingMeta.containsKey('a'), isFalse);

      // deleted_old: NOT double-tagged with 'a'
      final deletedMeta =
          fakeStorage.records['deleted_old']!['__meta__']['time'];
      expect(deletedMeta.containsKey('a'), isFalse);
      expect(deletedMeta.containsKey('d'), isTrue);

      // Second pass must be a no-op (returns false, 0 writes)
      fakeStorage.addAllCalls = 0;
      final refreshed = await fakeStorage.fetch(filter: 'All', allRecords: true);
      final changedAgain = await service.trigger('onDbStart', refreshed);
      expect(changedAgain, isFalse);
      expect(fakeStorage.addAllCalls, 0);
      expect(fakeStorage.writtenKeys, isEmpty);
    });
  });

  group('SqliteHelper recomputeBusinessKeysRaw', () {
    late Directory tempDir;

    setUpAll(() {
      if (Platform.isLinux &&
          File('/usr/lib/x86_64-linux-gnu/libsqlite3.so.0').existsSync()) {
        open.overrideFor(
          OperatingSystem.linux,
          () => DynamicLibrary.open('/usr/lib/x86_64-linux-gnu/libsqlite3.so.0'),
        );
      }
      tempDir = Directory.systemTemp.createTempSync('anydb_archive_test_');
      SqliteHelper.databasePathOverride = tempDir.path;
    });

    tearDownAll(() {
      SqliteHelper.databasePathOverride = null;
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('backfills legacy fallback business_key_value rows to nested Card Number', () async {
      const dbName = 'PatientsTest';
      await SqliteHelper.initTable(dbName);

      // Insert row before business unique key is configured (falls back to id)
      await SqliteHelper.updateRaw(dbName, 'rec-1', {
        'Registration': {
          'Card Number': '101/26/001',
          'Renewal': DateTime.now()
              .add(const Duration(days: 10))
              .millisecondsSinceEpoch,
        },
        'Profile': {'Display Name': 'Alice'},
      });

      expect(
        await SqliteHelper.getActiveByBusinessKey(dbName, '101/26/001'),
        isNull,
      );

      await SqliteHelper.setBusinessUniqueKeyRaw(dbName, 'Card Number');
      final updated = await SqliteHelper.recomputeBusinessKeysRaw(
        dbName,
        'Card Number',
      );
      expect(updated, 1);

      final found = await SqliteHelper.getActiveByBusinessKey(
        dbName,
        '101/26/001',
      );
      expect(found, isNotNull);
      expect(found!.keys.first, 'rec-1');

      // Second run should update 0 rows
      final second = await SqliteHelper.recomputeBusinessKeysRaw(
        dbName,
        'Card Number',
      );
      expect(second, 0);
    });

    test('initDb batches expired deleted purge and handles malformed meta time safely', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final expiredDelete = now - (130 * 60 * 60 * 1000);
      final recentDelete = now - (10 * 60 * 60 * 1000);

      final fakeStorage = _InMemoryStorageService({
        'expired_del': {
          'Profile': {'Display Name': 'Old Trash'},
          '__meta__': {
            'time': {'c': expiredDelete, 'u': expiredDelete, 'd': expiredDelete},
          },
        },
        'recent_del': {
          'Profile': {'Display Name': 'Recent Trash'},
          '__meta__': {
            'time': {'c': recentDelete, 'u': recentDelete, 'd': recentDelete},
          },
        },
        'bad_time_type': {
          'Profile': {'Display Name': 'Malformed'},
          '__meta__': {
            'time': 'not-a-map',
          },
        },
        'bad_d_type': {
          'Profile': {'Display Name': 'Bad D'},
          '__meta__': {
            'time': {'c': now, 'u': now, 'd': 'not-an-int'},
          },
        },
      });

      final db = _FakeElementDb(fakeStorage);
      db.dbSchema = [
        {
          'type': 'composite',
          'name': 'Profile',
          'elements': [
            {'type': 'text', 'name': 'Display Name'},
          ],
        },
      ];

      await db.initDb(forced: true, filter: ['Deleted']);
      expect(fakeStorage.removeAllCalls, 1);
      expect(fakeStorage.records.containsKey('expired_del'), isFalse);
      expect(fakeStorage.records.containsKey('recent_del'), isTrue);
      expect(db.elements.map((e) => e.key).toSet(), {'recent_del', 'bad_d_type'});

      // applyFilter on All must handle malformed meta['time'] cleanly
      await db.initDb(forced: true, filter: ['All']);
      expect(db.applyFilter('Active').map((e) => e.key).toList(), ['bad_time_type']);
      expect(db.applyFilter('Deleted').map((e) => e.key).toSet(), {'recent_del', 'bad_d_type'});
    });

    test('markArchive and restore preserve requested reloadFilter', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final fakeStorage = _InMemoryStorageService({
        'a1': {
          'Profile': {'Display Name': 'Active One'},
          '__meta__': {
            'time': {'c': now, 'u': now},
          },
        },
        'b1': {
          'Profile': {'Display Name': 'Already Archived'},
          '__meta__': {
            'time': {'c': now, 'u': now, 'a': now},
          },
        },
      });
      final db = _FakeElementDb(fakeStorage);
      db.dbSchema = [
        {
          'type': 'composite',
          'name': 'Profile',
          'elements': [
            {'type': 'text', 'name': 'Display Name'},
          ],
        },
      ];
      await db.initDb(forced: true, filter: ['All']);
      expect(db.elements.length, 2);

      final activeEl = db.elements.firstWhere((e) => e.key == 'a1');
      await db.markArchive(activeEl, reloadFilter: ['All']);
      expect(db.elements.length, 2); // Stayed on All tab!
      expect(
        fakeStorage.records['a1']!['__meta__']['time'].containsKey('a'),
        isTrue,
      );

      final archivedEl = db.elements.firstWhere((e) => e.key == 'a1');
      await db.restore(archivedEl, reloadFilter: ['Archived']);
      expect(db.elements.map((e) => e.key).toList(), ['b1']);
    });

    test('addRecord auto-archives nested expiring duplicate and blocks non-expiring duplicate', () async {
      const dbName = 'PatientsDupTest';
      final fakeStorage = _InMemoryStorageService({});
      await SqliteHelper.initTable(dbName);
      await SqliteHelper.setBusinessUniqueKeyRaw(dbName, 'Card Number');

      final schema = [
        {
          'type': 'composite',
          'name': 'Registration',
          'elements': [
            {'type': 'number', 'name': 'Card Number'},
            {'type': 'reminder', 'name': 'Renewal'},
          ],
        },
      ];

      // Seed expiring active record (expires in 10 days)
      final expiringRecord = {
        'Registration': {
          'Card Number': '500',
          'Renewal': DateTime.now()
              .add(const Duration(days: 10))
              .millisecondsSinceEpoch,
        },
      };
      await SqliteHelper.updateRaw(dbName, 'old-expiring', expiringRecord, 'Card Number');
      fakeStorage.records['old-expiring'] = expiringRecord;

      final db = _FakeElementDb(fakeStorage);
      db.key = dbName;
      db.dbSchema = schema;
      db.metaService = Meta(dbKey: dbName);

      // Mirror real addRecord persistence back into SQLite for the second check
      final newExpiringEl = ElementModel.lazy(schema, null, {
        'new-rec-1': {
          'Registration': {
            'Card Number': '500',
            'Renewal': DateTime.now()
                .add(const Duration(days: 60))
                .millisecondsSinceEpoch,
          },
        },
      });
      await db.addRecord(newExpiringEl);

      expect(
        fakeStorage.records['old-expiring']!['__meta__']['time'].containsKey('a'),
        isTrue,
      );

      // Persist both into SQLite and try adding another duplicate while new-rec-1 has 60 days left
      await SqliteHelper.updateRaw(
        dbName,
        'old-expiring',
        fakeStorage.records['old-expiring'],
        'Card Number',
      );
      await SqliteHelper.updateRaw(
        dbName,
        'new-rec-1',
        fakeStorage.records['new-rec-1'],
        'Card Number',
      );

      final blockedEl = ElementModel.lazy(schema, null, {
        'new-rec-2': {
          'Registration': {
            'Card Number': '500',
            'Renewal': DateTime.now()
                .add(const Duration(days: 60))
                .millisecondsSinceEpoch,
          },
        },
      });
      expect(
        () => db.addRecord(blockedEl),
        throwsA(isA<Exception>()),
      );
    });
  });
}
