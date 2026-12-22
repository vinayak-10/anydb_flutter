# Session Context — 2026-12-22 (Part 2): CI Toolchain Upgrades, Oct 3 List-View Revert & Save Button

## Overview
After the initial chips/archive commits (`94b949d`, `632309a`), this session resolved GitHub Actions Android and Windows build failures on Flutter `3.50.4` / MSVC `14.52`, reverted list-view and auto-archive behavior back to the Oct 3 (`132ab74`) stable baseline while preserving the manual archive filter fix and small-view clamp guard, and darkened/bolded the New/Edit Entry `SAVE` button.

---

## 1. CI / Build Toolchain Fixes
* **`6207540`** — Upgraded Gradle `8.14` → `9.5.0` (`android/gradle/wrapper/gradle-wrapper.properties`), AGP `8.11.1` → `9.3.1`, Kotlin `2.2.20` → `2.4.20`, Google Services `4.4.2` → `4.6.0` (`android/settings.gradle.kts`), added `android.builtInKotlin=false` (`android/gradle.properties`), and pinned `flutter-version: '3.50.4'` in `.github/workflows/build_android.yml`.
* **`7f38381`** — Migrated `kotlinOptions { jvmTarget = "17" }` to top-level `kotlin { compilerOptions { jvmTarget.set(JvmTarget.JVM_17) } }` in `android/app/build.gradle.kts`; removed `android.newDsl=false` so AGP 9 uses `ApplicationExtension`.
* **`5b52ed9`** — Added `add_compile_definitions(_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS)` in `windows/CMakeLists.txt` to fix MSVC 14.52 `STL1011` inside `permission_handler_windows`.
* **`48edfe7`** — Bumped `file_picker: ^8.1.7` → `^10.3.10` (`pubspec.yaml` / `pubspec.lock`) so `:file_picker` uses `flutter.compileSdkVersion` (API 36+) without `11.0.0`'s breaking API changes.
* **`618ec72`** — Upgraded CI JDK from `17` → `21` in `.github/workflows/build_android.yml` to fix AGP 9.3.1 `lintVitalAnalyzeRelease` `NoSuchMethodError: List.removeLast()`.

---

## 2. List-View Revert to Oct 3 (`132ab74`) & Save Button (`b088859`)
* **Context:** After `632309a` / `5adefef` fixed `onDbStart`, the live list view showed an unblocked spinner followed by only 1 entry on the `Active` tab (records with last visit `> 90` days ago were auto-archived into `Archived`). User requested restoring exact Oct 3 (`132ab74`) list-view/auto-archive behavior while keeping the manual archive filter fix and Velvet Crimson `SAVE` button.
* **Reverted verbatim to `132ab74`:**
  * `lib/services/event_trigger_service.dart`, `lib/services/storage_service.dart`
  * `lib/services/sqlite_helper_native.dart`, `lib/services/sqlite_helper_web.dart`
  * `lib/components/drawer_content.dart`, `lib/components/simple_account.dart`
  * `lib/core/gen_interface.dart`, `lib/core/value_extractor.dart`
* **Kept on top of `132ab74`:**
  * `lib/services/element_db.dart` — optional `reloadFilter` on `markArchive()`, `markDelete()`, `restore()` (all other methods match `132ab74`).
  * `lib/screens/collection_view.dart` — `reloadFilter: [_currentFilter]` in `_handleCardAction()` and its two `onUndo` callbacks (all other methods match `132ab74`).
  * `lib/services/isolate_worker.dart` — exact `132ab74` (removed `dbRecomputeBusinessKeys`), keeping `Archived`/`Deleted` filtering & sorting before `limit` plus the `<= 100` clamp guard on both branches to avoid `ArgumentError` on views with `< 100` rows.
  * `test/archive_logic_test.dart` — trimmed to cover the kept `reloadFilter` behavior.
* **Top-right `SAVE` button (`lib/screens/element_editor.dart`):** Styled icon & `"SAVE"` label with brand Velvet Crimson `Color(0xFF6B1524)` and `FontWeight.w800`.
* **Kept intact:** `94b949d` (`FilterChip` restoration & row alignment), all CI/Gradle/Windows fixes above, all hard-locked reporting engine files, and `record_timestamps` schema.

---

## 3. Verification & Note on Live Data
* `flutter analyze` across all 13 changed files: 0 errors, 0 new warnings.
* `flutter test test/archive_logic_test.dart test/element_db_test.dart`: **3/3 passed**.
* **Live data note:** Code revert stops future auto-archiving only; any records already written with `is_active = 0` (`__meta__.time.a`) by the previous run remain intact in the `Archived` tab and can be restored there.
