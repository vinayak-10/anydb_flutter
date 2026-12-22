# Session Context — 2026-12-22: Multi-Select Chips Restoration & Archive Fixes

## Overview
This session restored `FilterChip` rendering for single-choice `multi-select` fields (with compact alignment in shared rows) and fixed all three archiving defects reported from the live app: event-based auto-archiving (`onDbStart`), manual archive view quirks, and duplicate-entry auto-archiving.

---

## 1. Multi-Select Chips Restoration (`94b949d`)
* **Root Cause:** Commit `c5f68b6` converted every `multi-select` with `limit == 1` (`Prefix`, `Sex`, `Therapist`, `Mode`) into a `DropdownButtonFormField`.
* **Fix:**
  * `lib/components/multi_select.dart`: Removed the `DropdownButtonFormField` branch (and unused Riverpod/settings imports) so all `multi-select` fields render as `FilterChip`s. Added `LayoutBuilder` compact mode (`maxWidth < 260`) with `showCheckmark: false` + blue border/bold label on selection so chips stay compact without jumping lines on tap.
  * `lib/components/composite.dart`: Used `CrossAxisAlignment.end` on multi-field rows containing a `multi-select`, and gave `MultiSelect` (`allowed.length >= 3`) `flex: 2` when paired with a short `TextNumber` (`maxsize <= 3`).

---

## 2. Archiving Fixes (`632309a`)

### A. Event-Based Auto-Archive (`onDbStart`)
* **Root Causes:**
  1. `SimpleAccount.invoke()` returned `Widget?` and did not implement `'get-last-transaction-time'`. `EventActionMeta.execute()` fell back to `DateTime.now()`, overwriting `__meta__.time.u` to `now` right before `"Archive non-visitor since 3 months"` checked `time.u < now - 90 days`.
  2. `SimpleAccount.populate()` did not clear `values`/`componentsArray` when reused across records lacking `Account`.
  3. `EventActionMeta` threw `"Not updated"` when `time.c` already matched, aborting predicate 2 (`time.update`) inside `"Update Meta Create & Update time"`.
  4. `onDbStart` ran twice (unawaited in `init()` and awaited in `initDb()`) and only received the top ~30% most recent records, excluding the oldest inactive records due for archiving.
  5. `EventActionMatch` did not reject `ts <= 0`.
* **Fix:**
  * Added `dynamic invokeValue(...)` on `GenInterface` (`lib/core/gen_interface.dart`), implemented `'get-last-transaction-time'` and `'get-dues'` on `SimpleAccount` (`lib/components/simple_account.dart`, scanning max timestamp across all transactions + resetting state in `populate()`), and switched `ValueExtractor._functionFn()` (`lib/core/value_extractor.dart`) to `invokeValue`.
  * Hardened `EventActionMatch` and `EventActionMeta` (`lib/services/event_trigger_service.dart`): reject `ts <= 0`, skip instead of defaulting to `now` on missing `src`, do not abort subsequent `meta` predicates when already up to date or `src` is missing, guard `time.a` against already-deleted records, deep-copy `__meta__`/`time`, keep in-memory `targetRecords` updated, and set `stats["updated"]` only on actual writes (`lastWriteSucceeded`) or deletes.
  * Guarded `onDbStart` with `_startupEventsRan` in `ElementDb` (`lib/services/element_db.dart`), removed unawaited call from `init()`, and ran it once per DB open over `storage.fetch(filter: 'All', allRecords: true)` before loading the UI list.
  * Bundled schema JSONs left untouched (`"Archive 1 Year Old Registrations"` remains omitted from `onDbStart`).

### B. Manual Archive View Quirks
* Added optional `reloadFilter` to `ElementDb.markArchive()`, `markDelete()`, and `restore()`, passing `[_currentFilter]` from `_handleCardAction()` (`lib/screens/collection_view.dart`) including undo callbacks.
* In `IsolateWorker` `dbGetAll` (`lib/services/isolate_worker.dart`), filtered `Archived` / `Deleted` via `_recordMatchesFilter` and sorted by `time.a` / `time.d` *before* applying `limit` (also fixing `.clamp(100, matchedCount)` for `matchedCount <= 100`).

### C. Duplicate-Entry Auto-Archive
* Standardized `schema_configurations.business_unique_key` on `db.key` in `lib/components/drawer_content.dart` and `lib/screens/collection_view.dart` with legacy fallback/migration from `schemaName`.
* Added `SqliteHelper.recomputeBusinessKeys` / `recomputeBusinessKeysRaw` (`lib/services/sqlite_helper_native.dart`, web stub in `lib/services/sqlite_helper_web.dart`, isolate task `dbRecomputeBusinessKeys` in `lib/services/isolate_worker.dart`) and invoked it on Drawer key change and legacy migration.
* Made `ElementDb._getExpiryDate()` recursive (skipping `__meta__`, ignoring `<= 0`), deep-copied `__meta__`/`time` on duplicate auto-archive, and fixed a runtime `Map<String, dynamic>` vs `Map<String, Object>` cast error in `ElementDb.addRecord()`.

---

## 3. Verification
* `flutter analyze` across all modified files: 0 errors, 0 new warnings.
* Unit tests: `flutter test test/archive_logic_test.dart test/element_db_test.dart` — **8/8 passed**.
* Hard-locked reporting engine files: untouched.
