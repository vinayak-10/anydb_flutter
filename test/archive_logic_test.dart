import 'package:flutter_test/flutter_test.dart';
import 'package:anydb_flutter/services/element_db.dart';
import 'package:anydb_flutter/services/storage_service.dart';

class _InMemoryStorageService extends StorageService {
  final Map<String, Map<String, dynamic>> records;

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
    records[key] = val;
  }

  @override
  Future<void> remove(String key) async {
    records.remove(key);
  }
}

class _FakeElementDb extends ElementDb {
  final _InMemoryStorageService fakeStorage;
  _FakeElementDb(this.fakeStorage);

  @override
  StorageService get storage => fakeStorage;
}

void main() {
  test('markArchive, markDelete, and restore preserve requested reloadFilter', () async {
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

    // Archive from All tab keeps All tab loaded
    final activeEl = db.elements.firstWhere((e) => e.key == 'a1');
    await db.markArchive(activeEl, reloadFilter: ['All']);
    expect(db.elements.length, 2);
    expect(
      fakeStorage.records['a1']!['__meta__']['time'].containsKey('a'),
      isTrue,
    );

    // Restore from Archived tab keeps Archived tab loaded
    final archivedEl = db.elements.firstWhere((e) => e.key == 'a1');
    await db.restore(archivedEl, reloadFilter: ['Archived']);
    expect(db.elements.map((e) => e.key).toList(), ['b1']);

    // Delete from All tab keeps All tab loaded
    await db.initDb(forced: true, filter: ['All']);
    final toDelete = db.elements.firstWhere((e) => e.key == 'a1');
    await db.markDelete(toDelete, reloadFilter: ['All']);
    expect(db.elements.length, 2);
    expect(
      fakeStorage.records['a1']!['__meta__']['time'].containsKey('d'),
      isTrue,
    );
  });
}
