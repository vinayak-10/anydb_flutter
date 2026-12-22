import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:file_picker/file_picker.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path/path.dart' as p;
import '../core/formula_engine.dart';
import '../core/logger.dart';
import '../services/collection_service.dart';
import '../services/element_db.dart';
import '../services/aggregator_service.dart';
import '../services/invoker_service.dart';
import '../services/file_service.dart';
import '../services/io_helper.dart' as io;
import '../services/web_downloader.dart';
import '../services/google_drive_service.dart';
import '../components/google_drive_auth_button.dart';
import '../components/monthly_report_progress_button.dart';
import '../services/sqlite_helper.dart';
import '../services/isolate_worker.dart';
import '../models/element_model.dart';
import '../core/gen_interface.dart';
import '../components/list_header.dart';
import '../components/simple_account.dart';
import '../components/composite.dart';
import '../components/drawer_content.dart';
import '../components/overlapping_screen.dart';
import 'element_editor.dart';
import '../core/settings_provider.dart';
import '../utils/feedback_toast.dart';
import '../components/empty_state_view.dart';

class DbSearchState {
  final bool isSearching;
  final String searchQuery;
  final bool showLandingPage;

  DbSearchState({
    this.isSearching = false,
    this.searchQuery = '',
    this.showLandingPage = true,
  });

  DbSearchState copyWith({
    bool? isSearching,
    String? searchQuery,
    bool? showLandingPage,
  }) {
    return DbSearchState(
      isSearching: isSearching ?? this.isSearching,
      searchQuery: searchQuery ?? this.searchQuery,
      showLandingPage: showLandingPage ?? this.showLandingPage,
    );
  }
}

class DbSearchNotifier extends Notifier<DbSearchState> {
  @override
  DbSearchState build() => DbSearchState();

  void setSearching(bool val) {
    state = state.copyWith(isSearching: val);
  }

  void setSearchQuery(String query) {
    state = state.copyWith(searchQuery: query);
  }

  void setShowLandingPage(bool val) {
    state = state.copyWith(showLandingPage: val);
    // ⚡ RULE: If landing page becomes active, reset AppBar search state!
    if (val) {
      state = state.copyWith(isSearching: false, searchQuery: '');
    }
  }

  void closeSearch() {
    state = state.copyWith(isSearching: false, searchQuery: '');
  }

  void reset() {
    state = DbSearchState();
  }
}

// Global provider using standard Notifier
final dbSearchProvider = NotifierProvider<DbSearchNotifier, DbSearchState>(() {
  return DbSearchNotifier();
});

class ReportParams {
  final AggregatorReport report;
  final AggregatorService agg;
  final dynamic date;
  final String dbKey;
  final bool forceRebuild;

  ReportParams({
    required this.report,
    required this.agg,
    required this.date,
    required this.dbKey,
    this.forceRebuild = false,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ReportParams &&
          runtimeType == other.runtimeType &&
          report.key == other.report.key &&
          agg.key == other.agg.key &&
          date == other.date &&
          dbKey == other.dbKey &&
          forceRebuild == other.forceRebuild;

  @override
  int get hashCode =>
      report.key.hashCode ^
      agg.key.hashCode ^
      date.hashCode ^
      dbKey.hashCode ^
      forceRebuild.hashCode;
}

final reportDataProvider = FutureProvider.family<Map<String, dynamic>, ReportParams>((
  ref,
  params,
) async {
  // Watch database mutations for all source databases this report extracts from
  final report = params.report;
  final Set<String> sourceDbKeys = {};
  if (report.extractor.isNotEmpty) {
    for (var extIntf in report.extractor) {
      final name = extIntf.extractor?.source['name'];
      if (name != null) {
        sourceDbKeys.add(name);
      }
    }
  }
  if (sourceDbKeys.isEmpty) {
    sourceDbKeys.add(params.dbKey);
  }
  for (final sourceKey in sourceDbKeys) {
    ref.watch(databaseUpdateProvider.select((m) => m[sourceKey]));
  }

  // Yield to event loop to allow route transition to paint the circular loader
  await Future.delayed(const Duration(milliseconds: 100));

  if (kIsWeb) {
    final result = await params.agg.generate(
      params.report,
      date: params.date,
      force: true,
    );
    await params.agg.generateReport(result);

    final List<Map<String, dynamic>> records = List<Map<String, dynamic>>.from(
      result['data'] as List? ?? [],
    );
    final List<List<dynamic>> aoa = [];
    if (records.isNotEmpty) {
      final List<String> columnNames = records[0].keys.toList();
      aoa.add(columnNames);
      for (var record in records) {
        aoa.add(columnNames.map((name) => record[name] ?? '').toList());
      }
    }

    return {'data': result, 'path': null, 'aoa': aoa};
  } else {
    // Generate Target File Path
    final DateTime targetDateRaw = params.date is DateTime
        ? params.date
        : (params.date is DateTimeRange
              ? (params.date as DateTimeRange).start
              : DateTime.now());
    final DateTime targetDate = DateTime(targetDateRaw.year, targetDateRaw.month, targetDateRaw.day);

    final ts = DateTime.now();
    final meta = params.agg.getFileName({
      "predicate": {"value": targetDate},
    }, timestamp: ts);

    final String fileName = meta['fileName'] ?? "Report.xlsx";
    final aggregatorDir = await FileService().getAggregatorPath(
      params.dbKey,
      external: true,
    );
    final String targetPath = "$aggregatorDir/$fileName";

    // Offload the entire pipeline (fetching, flattening, filtering, formula evaluation, Excel writing) to background Isolate
    final result = await IsolateWorker.instance
        .execute<Map<String, dynamic>>('runReportGenerationPipeline', {
          'dbName': params.dbKey,
          'reportKey': params.report.key,
          'date': targetDate.toIso8601String(),
          'targetPath': targetPath,
          'aggregatorJson': params.agg.schemaJson,
          'forceRebuild': params.forceRebuild,
        });

    return result;
  }
});

class CollectionView extends ConsumerStatefulWidget {
  final List<AppContent> contents;
  final String title;

  const CollectionView({
    super.key,
    required this.contents,
    required this.title,
  });

  @override
  ConsumerState<CollectionView> createState() => _CollectionViewState();
}

class _CollectionViewState extends ConsumerState<CollectionView>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  int _currentTabIndex = 0;
  bool _isExactMatch = true;
  final TextEditingController _searchController = TextEditingController();
  final List<GlobalKey<_DatabaseViewState>> _dbKeys = [];
  final Set<String> _selectedKeys = {};
  DateTime _selectedReportDate = DateTime.now();
  DateTimeRange? _selectedReportRange;

  @override
  void initState() {
    super.initState();
    for (var i = 0; i < widget.contents.length; i++) {
      _dbKeys.add(GlobalKey<_DatabaseViewState>());
    }
    _tabController = TabController(length: widget.contents.length, vsync: this);
    _tabController.addListener(() {
      if (!_tabController.indexIsChanging) {
        setState(() {
          _currentTabIndex = _tabController.index;
          _selectedKeys.clear();
        });
        ref
            .read(dbSearchProvider.notifier)
            .reset(); // Reset search state upon tab switches!
        _searchController.clear();
      }
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _handleBatchDelete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Batch Delete"),
        content: Text(
          "Are you sure you want to permanently delete ${_selectedKeys.length} records? This action cannot be undone.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text("CANCEL"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text("DELETE", style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      final currentContent = widget.contents[_currentTabIndex];
      if (currentContent.type == ContentType.database) {
        final db = currentContent.service as ElementDb;
        for (var key in _selectedKeys) {
          await db.removeRecord(key);
        }
        _selectedKeys.clear();
        _dbKeys[_currentTabIndex].currentState?.refresh();
        setState(() {});
      }
    }
  }

  Future<void> _handleDone(ElementDb db) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Finalize Day"),
        content: const Text(
          "This will export the database locally, backup to Google Drive, and generate your Daily and Monthly reports. Continue?",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text("CANCEL"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text("PROCEED"),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      final statusNotifier = ValueNotifier<String>(
        "Finalizing database records...",
      );
      // Completer that resolves once the loading dialog is painted on screen.
      final dialogReady = Completer<void>();

      // Show loading indicator
      if (mounted) {
        showDialog(
          context: context,
          barrierDismissible: false,
          builder: (context) => ValueListenableBuilder<String>(
            valueListenable: statusNotifier,
            builder: (context, status, child) {
              return Center(
                child: Card(
                  margin: const EdgeInsets.all(24),
                  child: Padding(
                    padding: const EdgeInsets.all(24.0),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 20),
                        Text(
                          status,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          "Please wait, this may take a few moments",
                          style: TextStyle(fontSize: 12, color: Colors.grey),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        );
        // Signal after the dialog's first paint so heavy processing never
        // races ahead of the UI render.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!dialogReady.isCompleted) dialogReady.complete();
        });
      } else {
        dialogReady.complete(); // not mounted – skip wait
      }
      // Wait for the dialog frame to be committed to the screen.
      await dialogReady.future;
      await Future.delayed(
        const Duration(milliseconds: 300),
      ); // Yield to allow browser to complete first paint of dialog

      try {
        // 1. Export database locally
        statusNotifier.value = "Saving database records locally...";
        await Future.delayed(
          const Duration(milliseconds: 150),
        ); // Yield to paint status text
        await _exportDb(db);

        // 2. Cloud Backup to Google Drive (Backgrounded for E1 non-blocking execution)
        try {
          final data = await db.exportDb();
          final jsonStr = jsonEncode(data);
          final googleDriveService = ref.read(googleDriveServiceProvider);

          if (googleDriveService.isLoggedIn) {
            final fileName = formatBackupFileName(db.key, DateTime.now());
            unawaited(
              googleDriveService
                  .uploadJson(
                    jsonStr,
                    fileName,
                    path: [
                      'xyz.maya',
                      'anydb',
                      'schema',
                      widget.title,
                      'database',
                      db.key,
                    ],
                  )
                  .then((_) {
                    ref
                        .read(googleDriveStateProvider.notifier)
                        .setLastUploadTime(DateTime.now());
                    if (mounted) {
                      FeedbackToast.success(
                        context,
                        "Cloud backup saved to Google Drive",
                      );
                    }
                  })
                  .catchError((cloudErr) {
                    debugPrint("Background cloud backup error: $cloudErr");
                    if (mounted) {
                      FeedbackToast.error(
                        context,
                        "Cloud backup failed: $cloudErr",
                      );
                    }
                  }),
            );
          }
        } catch (cloudErr) {
          debugPrint("Cloud backup payload preparation skip: $cloudErr");
        }

        // 3. Generate Reports
        statusNotifier.value = "Generating Daily and Monthly reports...";
        await Future.delayed(
          const Duration(milliseconds: 150),
        ); // Yield to paint status text
        final aggregatorContent = widget.contents.firstWhere(
          (c) => c.type == ContentType.aggregator,
        );
        final agg = aggregatorContent.service as AggregatorService;

        // Daily Report (Current Day)
        final dailyReport = agg.reports.firstWhere(
          (r) => r.key.toLowerCase().contains("daily"),
          orElse: () => agg.reports.first,
        );
        final today = DateTime.now();
        final dailyPath = await agg.generateWorkbook(
          dailyReport,
          date: DateTime(today.year, today.month, today.day),
          force: true,
        );

        // Monthly Report (Rebuild entire month batch with progress-aware inactivity watchdog)
        String monthlyPath = "";
        try {
          monthlyPath = await IsolateWorker.runWithInactivityTimeout(
            () => agg.generateMonthlyBatch(
              DateTime.now(),
              force: true,
            ),
          );
        } catch (monthlyErr) {
          debugPrint("Monthly batch generation skipped due to error/stall: $monthlyErr");
        }

        // E2: Automatic report upload to Google Drive in background
        try {
          final googleDriveService = ref.read(googleDriveServiceProvider);
          if (googleDriveService.isLoggedIn) {
            unawaited(
              Future.microtask(() async {
                final String nowStamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
                int uploadedReportsCount = 0;

                if (dailyPath.isNotEmpty) {
                  try {
                    final dailyFileName = '${dailyReport.key}_$nowStamp.xlsx';
                    await googleDriveService.uploadFile(
                      dailyPath,
                      dailyFileName,
                      path: ['xyz.maya', 'anydb', widget.title, 'Aggregators'],
                    );
                    uploadedReportsCount++;
                  } catch (e) {
                    debugPrint("Auto Daily report upload error: $e");
                  }
                }

                if (monthlyPath.isNotEmpty) {
                  try {
                    final monthlyFileName = 'Monthly_Batch_$nowStamp.xlsx';
                    await googleDriveService.uploadFile(
                      monthlyPath,
                      monthlyFileName,
                      path: ['xyz.maya', 'anydb', widget.title, 'Aggregators'],
                    );
                    uploadedReportsCount++;
                  } catch (e) {
                    debugPrint("Auto Monthly report upload error: $e");
                  }
                }

                if (uploadedReportsCount > 0) {
                  ref
                      .read(googleDriveStateProvider.notifier)
                      .setLastUploadTime(DateTime.now());
                  if (mounted) {
                    FeedbackToast.success(
                      context,
                      "$uploadedReportsCount reports automatically uploaded to Google Drive",
                    );
                  }
                }
              }),
            );
          }
        } catch (reportErr) {
          debugPrint("Auto report upload dispatch error: $reportErr");
        }

        await db.close();

        if (mounted) {
          Navigator.pop(context); // Close loading dialog

          final aggIdx = widget.contents.indexWhere(
            (c) => c.type == ContentType.aggregator,
          );
          if (aggIdx != -1) {
            _tabController.animateTo(aggIdx);
          }

          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => AggregatorReportView(
                report: dailyReport,
                agg: agg,
                selectedDate: DateTime.now(),
                schemaTitle: widget.title,
              ),
            ),
          );

          FeedbackToast.success(
            context,
            "Database finalized and reports generated!",
            actionLabel: "OPEN MONTHLY",
            onAction: () async {
              await agg.openReport(monthlyPath);
            },
            duration: const Duration(seconds: 7),
          );
        }
      } catch (e) {
        if (mounted) {
          Navigator.pop(context); // Close loading dialog
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text("Action Failed: $e"),
              backgroundColor: Colors.red,
            ),
          );
        }
      } finally {
        statusNotifier.dispose();
      }
    }
  }

  Future<void> _exportDb(ElementDb db) async {
    final data = await db.exportDb();
    final fileService = FileService();
    final fileName = formatBackupFileName(db.key, DateTime.now());

    if (kIsWeb) {
      downloadWebData(fileName, jsonEncode(data));
      if (mounted)
        FeedbackToast.success(
          context,
          "Export downloaded to default browser location.",
        );
    } else {
      final path = await fileService.getDatabasePath(
        widget.title,
        db.key,
        external: false,
      );
      await fileService.ensureDir(path);
      await fileService.writeJson(path, fileName, data);
      
      final relativePath = "xyz.maya/anydb/schema/${widget.title}/Database";
      await fileService.copyToPublicDocuments(
        p.join(path, fileName),
        fileName,
        relativePath: relativePath,
      );
      if (mounted) FeedbackToast.success(context, "Exported to $path and public Documents/$relativePath");
    }
  }

  Future<void> _importDb(ElementDb db) async {
    try {
      FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
        withData: true,
      );

      if (result != null) {
        final file = result.files.first;
        dynamic data;

        if (kIsWeb || file.path == null) {
          if (file.bytes != null) {
            final jsonStr = utf8.decode(file.bytes!);
            data = await compute(jsonDecode, jsonStr);
          }
        } else {
          final jsonStr = await io.readString(file.path!);
          data = await compute(jsonDecode, jsonStr);
        }

        if (data != null && data is List) {
          if (!mounted) return;

          final importMode = await showDialog<String>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text("Import Database"),
              content: const Text("Choose how you want to import the data:"),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, 'wipe'),
                  child: const Text(
                    "WIPE & LOAD",
                    style: TextStyle(color: Colors.red),
                  ),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context, 'merge'),
                  child: const Text(
                    "SMART MERGE",
                    style: TextStyle(color: Colors.blue),
                  ),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text("CANCEL"),
                ),
              ],
            ),
          );

          if (importMode == null) return;

          // Show loading dialog
          if (mounted) {
            showDialog(
              context: context,
              barrierDismissible: false,
              builder: (context) => Center(
                child: Card(
                  margin: const EdgeInsets.all(24),
                  child: Padding(
                    padding: const EdgeInsets.all(24.0),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 20),
                        Text(
                          importMode == 'wipe'
                              ? "Wiping and importing database..."
                              : "Merging and importing database...",
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          "Rebuilding local indexes and schema alignment",
                          style: TextStyle(fontSize: 12, color: Colors.grey),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }

          try {
            await db.importDb(data, wipeFirst: importMode == 'wipe');
            _dbKeys[_currentTabIndex].currentState?.refresh();

            if (mounted) {
              Navigator.pop(context); // Close loading dialog
              FeedbackToast.success(
                context,
                importMode == 'wipe'
                    ? "Database wiped and reloaded"
                    : "Database merged successfully",
              );
            }
          } catch (e) {
            if (mounted) {
              Navigator.pop(context); // Close loading dialog
              FeedbackToast.error(context, "Import Error: $e");
            }
          }
        } else {
          throw "Invalid file format. Expected a JSON list of records.";
        }
      }
    } catch (e) {
      if (mounted) {
        FeedbackToast.error(context, "Import Failed: $e");
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.contents.isEmpty) {
      return const Scaffold(
        body: Center(child: Text("No contents in this Schema")),
      );
    }

    final searchState = ref.watch(dbSearchProvider);
    final currentContent = widget.contents[_currentTabIndex];
    final bool isDatabaseLanding =
        currentContent.type == ContentType.database &&
        searchState.showLandingPage;
    final bool isKeyboardVisible = MediaQuery.of(context).viewInsets.bottom > 0;
    final bool isSearchActive =
        searchState.showLandingPage || searchState.isSearching;
    final bool hideCradleFab = isKeyboardVisible && isSearchActive;
    String title = currentContent.name;
    String subtitle = "";

    if (currentContent.type == ContentType.database) {
      final db = currentContent.service as ElementDb;
      if (db.dbHeader.isNotEmpty &&
          db.dbHeader[0] is List &&
          db.dbHeader[0].isNotEmpty) {
        title = db.dbHeader[0][0].toString();
      }
      if (db.dbHeader.length > 1 &&
          db.dbHeader[1] is List &&
          db.dbHeader[1].isNotEmpty) {
        subtitle = db.dbHeader[1][0].toString();
      }
    } else {
      final agg = currentContent.service as AggregatorService;
      if (agg.reports.isNotEmpty) {
        final firstReport = agg.reports.first;
        if (firstReport.header.isNotEmpty &&
            firstReport.header[0] is List &&
            firstReport.header[0].isNotEmpty) {
          title = firstReport.header[0][0].toString();
        }
        if (firstReport.header.length > 1 &&
            firstReport.header[1] is List &&
            firstReport.header[1].isNotEmpty) {
          subtitle = firstReport.header[1][0].toString();
        }
      }
    }

    return PopScope(
      canPop: false,
      onPopInvoked: (didPop) async {
        if (didPop) return;
        final confirm = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text("Exit Application"),
            content: const Text("Do you want to exit the application?"),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text("CANCEL"),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text("EXIT", style: TextStyle(color: Colors.red)),
              ),
            ],
          ),
        );
        if (confirm == true && context.mounted) {
          await SystemNavigator.pop();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.white,
        resizeToAvoidBottomInset: true,
        extendBody: true,
        appBar: _selectedKeys.isNotEmpty
            ? AppBar(
                backgroundColor: Colors.orange.shade50,
                elevation: 0,
                title: Text(
                  "Selected (${_selectedKeys.length})",
                  style: const TextStyle(color: Colors.black87),
                ),
                leading: IconButton(
                  icon: const Icon(Icons.close, color: Colors.black87),
                  onPressed: () => setState(() => _selectedKeys.clear()),
                ),
                actions: [
                  TextButton.icon(
                    icon: const Icon(Icons.delete, color: Colors.red),
                    label: const Text(
                      "DELETE",
                      style: TextStyle(
                        color: Colors.red,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    onPressed: () => _handleBatchDelete(),
                  ),
                ],
              )
            : AppBar(
                backgroundColor: Colors.white,
                elevation: 0,
                toolbarHeight: 72.0,
                centerTitle: false,
                leading: searchState.isSearching
                    ? IconButton(
                        icon: const Icon(
                          Icons.keyboard_backspace,
                          color: Color(0xFFE9967A),
                        ),
                        onPressed: () {
                          ref.read(dbSearchProvider.notifier).closeSearch();
                          _searchController.clear();
                        },
                      )
                    : null,
                title: searchState.isSearching
                    ? Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _searchController,
                              autofocus: true,
                              style: const TextStyle(fontSize: 22),
                              decoration: const InputDecoration(
                                hintText: 'Search...',
                                border: InputBorder.none,
                                contentPadding: EdgeInsets.symmetric(
                                  vertical: 10.0,
                                ),
                              ),
                              onChanged: (val) => ref
                                  .read(dbSearchProvider.notifier)
                                  .setSearchQuery(val),
                            ),
                          ),
                          GestureDetector(
                            onTap: () =>
                                setState(() => _isExactMatch = !_isExactMatch),
                            child: Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _isExactMatch
                                    ? const Color(0xFFE9967A)
                                    : Colors.grey.shade300,
                                border: Border.all(color: Colors.black12),
                              ),
                              child: Text(
                                "AB",
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                  decoration: TextDecoration.underline,
                                  decorationColor: _isExactMatch
                                      ? Colors.white
                                      : Colors.black54,
                                  decorationThickness: 2.0,
                                  color: _isExactMatch
                                      ? Colors.white
                                      : Colors.black54,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Expanded(
                            flex: 3,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16.0,
                                vertical: 6.0,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFE9967A),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: Colors.black12),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    title,
                                    style: const TextStyle(
                                      fontSize: 21,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.black87,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  if (subtitle.isNotEmpty)
                                    Text(
                                      subtitle,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        color: Colors.black54,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFFDAB9),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: Colors.black12),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (currentContent.type ==
                                        ContentType.database &&
                                    !isDatabaseLanding)
                                  IconButton(
                                    icon: const Icon(
                                      Icons.search,
                                      size: 26,
                                      color: Colors.brown,
                                    ),
                                    onPressed: () => ref
                                        .read(dbSearchProvider.notifier)
                                        .setSearching(true),
                                    constraints: const BoxConstraints(),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                                if (currentContent.type ==
                                    ContentType.database) ...[
                                  IconButton(
                                    icon: SvgPicture.string(
                                      '<svg viewBox="0 0 24 24"><path fill="currentColor" d="M14,12L10,8V11H2V13H10V16M20,18V6C20,4.89 19.1,4 18,4H6A2,2 0 0,0 4,6V9H6V6H18V18H6V15H4V18A2,2 0 0,0 6,20H18A2,2 0 0,0 20,18Z" /></svg>',
                                      width: 26,
                                      height: 26,
                                      colorFilter: const ColorFilter.mode(
                                        Colors.brown,
                                        BlendMode.srcIn,
                                      ),
                                    ),
                                    tooltip: "Import",
                                    onPressed: () {
                                      final db =
                                          currentContent.service as ElementDb;
                                      _importDb(db);
                                    },
                                    constraints: const BoxConstraints(),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                                  IconButton(
                                    icon: SvgPicture.string(
                                      '<svg viewBox="0 0 24 24"><path fill="currentColor" d="M23,12L19,8V11H10V13H19V16M1,18V6C1,4.89 1.9,4 3,4H15A2,2 0 0,1 17,6V9H15V6H3V18H15V15H17V18A2,2 0 0,1 15,20H3A2,2 0 0,1 1,18Z" /></svg>',
                                      width: 26,
                                      height: 26,
                                      colorFilter: const ColorFilter.mode(
                                        Colors.brown,
                                        BlendMode.srcIn,
                                      ),
                                    ),
                                    tooltip: "Export",
                                    onPressed: () {
                                      final db =
                                          currentContent.service as ElementDb;
                                      _exportDb(db);
                                    },
                                    constraints: const BoxConstraints(),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                                  MonthlyReportProgressButton(),
                                  GoogleDriveAuthButton(
                                    schemaName: widget.title,
                                    compact: true,
                                  ),
                                  IconButton(
                                    icon: const Icon(
                                      Icons.cancel_outlined,
                                      size: 26,
                                      color: Colors.brown,
                                    ),
                                    tooltip: "Done",
                                    onPressed: () {
                                      final db =
                                          currentContent.service as ElementDb;
                                      _handleDone(db);
                                    },
                                    constraints: const BoxConstraints(),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                                ],
                                if (currentContent.type ==
                                    ContentType.aggregator)
                                  IconButton(
                                    icon: const Icon(
                                      Icons.cancel_outlined,
                                      size: 26,
                                      color: Colors.brown,
                                    ),
                                    onPressed: () {
                                      final db =
                                          widget.contents[0].service
                                              as ElementDb;
                                      _handleDone(db);
                                    },
                                    tooltip: "Done",
                                    constraints: const BoxConstraints(),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                actions: (_selectedKeys.isEmpty && searchState.isSearching)
                    ? [
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            ref
                                .read(dbSearchProvider.notifier)
                                .setSearchQuery('');
                            _searchController.clear();
                          },
                        ),
                      ]
                    : null,
              ),
        drawer: DrawerContent(
          currentSchemaName: widget.title,
          onBackToHome: () {
            ref.read(dbSearchProvider.notifier).reset();
            _searchController.clear();
            int dbIdx = -1;
            for (int i = 0; i < widget.contents.length; i++) {
              if (widget.contents[i].type == ContentType.database) {
                dbIdx = i;
                break;
              }
            }
            if (dbIdx != -1) {
              _tabController.animateTo(dbIdx);
              _dbKeys[dbIdx].currentState?.resetToLanding();
            }
          },
        ),
        body: TabBarView(
          controller: _tabController,
          children: widget.contents.asMap().entries.map<Widget>((entry) {
            final idx = entry.key;
            final c = entry.value;
            if (c.type == ContentType.database) {
              return _DatabaseView(
                key: _dbKeys[idx],
                db: c.service as ElementDb,
                schemaTitle: widget.title,
                searchQuery: searchState.searchQuery,
                isExactMatch: _isExactMatch,
                selectedKeys: _selectedKeys,
                onToggleSelection: (key) {
                  setState(() {
                    if (_selectedKeys.contains(key)) {
                      _selectedKeys.remove(key);
                    } else {
                      _selectedKeys.add(key);
                    }
                  });
                },
                onSearchSubmitted: (query) {
                  ref.read(dbSearchProvider.notifier).setSearchQuery(query);
                  ref
                      .read(dbSearchProvider.notifier)
                      .setSearching(query.isNotEmpty);
                  _searchController.text = query;
                },
                onLandingPageChanged: () {
                  setState(() {});
                },
                onToggleExactMatch: () {
                  setState(() {
                    _isExactMatch = !_isExactMatch;
                  });
                },
              );
            } else {
              return _AggregatorView(
                agg: c.service as AggregatorService,
                schemaTitle: widget.title,
                selectedDate: _selectedReportDate,
                selectedRange: _selectedReportRange,
                onDateChanged: (date, range) {
                  setState(() {
                    _selectedReportDate = date;
                    _selectedReportRange = range;
                  });
                },
              );
            }
          }).toList(),
        ),
        floatingActionButtonLocation: FloatingActionButtonLocation.centerDocked,
        floatingActionButton: hideCradleFab
            ? null
            : FloatingActionButton(
                backgroundColor: const Color(0xFF6B1524),
                foregroundColor: Colors.white,
                elevation: 6,
                shape: const CircleBorder(
                  side: BorderSide(color: Color(0xFFE5C158), width: 1.5),
                ),
                onPressed: () {
                  if (_currentTabIndex == 0) {
                    // Patients Tab: Toggle search landing page vs. list view via notifier
                    final currentShowLanding = ref
                        .read(dbSearchProvider)
                        .showLandingPage;
                    ref
                        .read(dbSearchProvider.notifier)
                        .setShowLandingPage(!currentShowLanding);
                  } else {
                    // Reports Tab: Return to Database Home Landing Page
                    _tabController.animateTo(0);
                    ref
                        .read(dbSearchProvider.notifier)
                        .setShowLandingPage(true);
                    _searchController.clear();
                  }
                },
                child: Icon(
                  _currentTabIndex == 0
                      ? (isDatabaseLanding ? Icons.list : Icons.home)
                      : Icons.home,
                  size: 28,
                ),
              ),
        bottomNavigationBar: hideCradleFab
            ? null
            : Container(
                margin: EdgeInsets.only(
                  left: 16.0,
                  right: 16.0,
                  bottom: MediaQuery.of(context).padding.bottom > 0
                      ? 4.0
                      : 8.0,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFFFAF8F5), // Premium Alabaster Cream
                  borderRadius: BorderRadius.circular(24.0),
                  border: Border.all(
                    color: const Color(0xFFEEEEEE),
                    width: 1.0,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.04),
                      blurRadius: 16.0,
                      spreadRadius: 2.0,
                      offset: const Offset(0, -4), // Ambient upward glow
                    ),
                    BoxShadow(
                      color: Colors.black.withOpacity(0.02),
                      blurRadius: 4.0,
                      offset: const Offset(0, -1),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(24.0),
                  child: MediaQuery(
                    // Clamp text scaling inside the navigation bar to prevent font overflows
                    data: MediaQuery.of(
                      context,
                    ).copyWith(textScaler: const TextScaler.linear(1.0)),
                    child: SafeArea(
                      top: false,
                      bottom: true,
                      child: SizedBox(
                        height: 64.0,
                        child: Row(
                          children: [
                            Expanded(
                              child: InkWell(
                                onTap: () {
                                  if (_currentTabIndex != 0) {
                                    _tabController.animateTo(0);
                                  }
                                },
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    // Tab-Active Upper Indicator Pill
                                    AnimatedContainer(
                                      duration: const Duration(
                                        milliseconds: 200,
                                      ),
                                      height: 3.0,
                                      width: _currentTabIndex == 0 ? 36.0 : 0.0,
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF6B1524),
                                        borderRadius: BorderRadius.circular(
                                          1.5,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Icon(
                                      widget.contents[0].type ==
                                              ContentType.database
                                          ? Icons.storage
                                          : Icons.assessment,
                                      color: _currentTabIndex == 0
                                          ? const Color(0xFF6B1524)
                                          : Colors.grey.shade600,
                                      size: 24,
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      widget.contents[0].name,
                                      maxLines: 1,
                                      softWrap: false,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.bold,
                                        color: _currentTabIndex == 0
                                            ? const Color(0xFF6B1524)
                                            : Colors.grey.shade600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 64),
                            if (widget.contents.length > 1)
                              Expanded(
                                child: InkWell(
                                  onTap: () {
                                    if (_currentTabIndex != 1) {
                                      _tabController.animateTo(1);
                                    }
                                  },
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      // Tab-Active Upper Indicator Pill
                                      AnimatedContainer(
                                        duration: const Duration(
                                          milliseconds: 200,
                                        ),
                                        height: 3.0,
                                        width: _currentTabIndex == 1
                                            ? 36.0
                                            : 0.0,
                                        decoration: BoxDecoration(
                                          color: const Color(0xFF6B1524),
                                          borderRadius: BorderRadius.circular(
                                            1.5,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Icon(
                                        widget.contents[1].type ==
                                                ContentType.database
                                            ? Icons.storage
                                            : Icons.assessment,
                                        color: _currentTabIndex == 1
                                            ? const Color(0xFF6B1524)
                                            : Colors.grey.shade600,
                                        size: 24,
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        widget.contents[1].name,
                                        maxLines: 1,
                                        softWrap: false,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          color: _currentTabIndex == 1
                                              ? const Color(0xFF6B1524)
                                              : Colors.grey.shade600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

class _DatabaseView extends ConsumerStatefulWidget {
  final ElementDb db;
  final String schemaTitle;
  final String searchQuery;
  final bool isExactMatch;
  final Set<String> selectedKeys;
  final Function(String) onToggleSelection;
  final Function(String)? onSearchSubmitted;
  final VoidCallback? onLandingPageChanged;
  final VoidCallback? onToggleExactMatch;
  const _DatabaseView({
    super.key,
    required this.db,
    required this.schemaTitle,
    required this.searchQuery,
    required this.isExactMatch,
    required this.selectedKeys,
    required this.onToggleSelection,
    this.onSearchSubmitted,
    this.onLandingPageChanged,
    this.onToggleExactMatch,
  });

  @override
  ConsumerState<_DatabaseView> createState() => _DatabaseViewState();
}

class _DatabaseViewState extends ConsumerState<_DatabaseView>
    with AutomaticKeepAliveClientMixin<_DatabaseView> {
  @override
  bool get wantKeepAlive => true;

  String _currentFilter = 'Active';
  bool _initialized = false;
  bool _isInitializing = false;
  bool _pendingForcedReload = false;
  final ScrollController _listScrollController = ScrollController();
  final List<ElementModel> _drafts = [];
  ElementModel? _selectedElementForDetail;
  bool _isSpeedDialOpen = false;
  bool _isDbEmpty = false;
  bool _hasShownEmptyWarning = false;
  String? _activeBusinessKeyName;
  late TextEditingController _landingSearchController;
  List<ElementModel>? _searchResults;
  late FocusNode _landingFocusNode;
  late final GlobalKey _landingSearchKey;
  bool _isSearchViewActive = false;

  bool get showLandingPage => ref.read(dbSearchProvider).showLandingPage;

  @override
  void initState() {
    super.initState();
    _landingSearchKey = GlobalKey(
      debugLabel: 'landingSearchField_${widget.db.key}',
    );
    _landingFocusNode = FocusNode();
    _landingFocusNode.addListener(() {
      if (_landingFocusNode.hasFocus) {
        _isSearchViewActive = true;
      }
      if (mounted) setState(() {});
    });
    _landingSearchController = TextEditingController(text: widget.searchQuery);
    _landingSearchController.addListener(() {
      _triggerSearch(_landingSearchController.text);
    });
    _init();
    if (widget.searchQuery.isNotEmpty) {
      _triggerSearch(widget.searchQuery);
    }
  }

  @override
  void didUpdateWidget(_DatabaseView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isExactMatch != oldWidget.isExactMatch) {
      _triggerSearch(_landingSearchController.text);
    }
    if (widget.searchQuery != oldWidget.searchQuery) {
      _landingSearchController.text = widget.searchQuery;
      _triggerSearch(widget.searchQuery);
      if (widget.searchQuery.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            ref.read(dbSearchProvider.notifier).setShowLandingPage(false);
          }
        });
      }
    }
  }

  @override
  void dispose() {
    _listScrollController.dispose();
    _landingSearchController.dispose();
    _landingFocusNode.dispose();
    super.dispose();
  }

  Future<void> _triggerSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      if (mounted) {
        setState(() {
          _searchResults = null;
          _hasShownEmptyWarning = false;
        });
      }
      return;
    }

    final bool isEmpty = await widget.db.isEmpty();
    if (isEmpty) {
      if (mounted) {
        if (!_hasShownEmptyWarning) {
          FeedbackToast.error(
            context,
            "No database found! Please import your database from the top-right menu first.",
          );
          _hasShownEmptyWarning = true;
        }
        setState(() {
          _isDbEmpty = true;
          _searchResults = [];
        });
      }
      return;
    } else {
      if (mounted) {
        setState(() {
          _isDbEmpty = false;
          _hasShownEmptyWarning = false;
        });
      }
    }

    final bool showLanding =
        ref.read(dbSearchProvider).showLandingPage &&
        widget.searchQuery.isEmpty;
    final String activeFilter = showLanding ? 'Active' : _currentFilter;

    final results = await widget.db.searchAsync(
      trimmed,
      exact: widget.isExactMatch,
      filter: activeFilter,
    );
    if (mounted) {
      setState(() {
        _searchResults = results;
      });
    }
  }

  Future<void> _init({bool forced = false}) async {
    if (_isInitializing) {
      if (forced) _pendingForcedReload = true;
      return;
    }
    _isInitializing = true;

    try {
      await widget.db.initDb(forced: forced, filter: [_currentFilter]);

      // Retrieve business unique key name under db.key (fast indexed PK lookup).
      // Any legacy schemaTitle -> db.key migration runs unawaited below so it
      // never blocks the list view spinner.
      final String? businessKey = await SqliteHelper.getBusinessUniqueKey(
        widget.db.key,
      );
      _activeBusinessKeyName = businessKey;

      final bool empty = await widget.db.isEmpty();
      logger.log(
        "DatabaseView._init[$_currentFilter]: loaded=${widget.db.elements.length} empty=$empty",
      );
      if (mounted) {
        setState(() {
          _isDbEmpty = empty;
          _initialized = true;
          if (_selectedElementForDetail != null) {
            final matched = widget.db.elements.where(
              (e) => e.key == _selectedElementForDetail!.key,
            );
            if (matched.isNotEmpty) {
              _selectedElementForDetail = matched.first;
            } else {
              _selectedElementForDetail = null;
            }
          }
        });
      }

      if (businessKey == null || businessKey.isEmpty) {
        _migrateLegacyBusinessKeyIfNeeded();
      }
    } catch (e, st) {
      logger.log("DatabaseView._init[$_currentFilter] error: $e");
      debugPrint("DatabaseView._init error: $e\n$st");
      if (mounted && !_initialized) {
        setState(() {
          _initialized = true;
        });
      }
    } finally {
      _isInitializing = false;
      if (_pendingForcedReload && mounted) {
        _pendingForcedReload = false;
        _init(forced: true);
      }
    }
  }

  Future<void> _migrateLegacyBusinessKeyIfNeeded() async {
    try {
      final legacyKey = await SqliteHelper.getBusinessUniqueKey(
        widget.schemaTitle,
      );
      if (legacyKey != null && legacyKey.isNotEmpty) {
        _activeBusinessKeyName = legacyKey;
        await SqliteHelper.setBusinessUniqueKey(widget.db.key, legacyKey);
        await SqliteHelper.recomputeBusinessKeys(widget.db.key, legacyKey);
      }
    } catch (e) {
      debugPrint("DatabaseView legacy business key migration error: $e");
    }
  }

  void refresh() {
    _init(forced: true);
  }

  void resetToLanding() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(dbSearchProvider.notifier).setShowLandingPage(true);
      }
    });
    setState(() {
      _landingSearchController.clear();
      _currentFilter = 'Active';
      _initialized = false;
    });
    widget.onLandingPageChanged?.call();
    _init(forced: true);
  }

  void toggleLandingPage() {
    final currentVal = ref.read(dbSearchProvider).showLandingPage;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(dbSearchProvider.notifier).setShowLandingPage(!currentVal);
      }
    });
    setState(() {
      _initialized = false;
    });
    _init(forced: true);
  }

  Widget _buildSearchLandingPage() {
    final String currentQuery = _landingSearchController.text.trim();
    final bool showResults = currentQuery.isNotEmpty;

    // Real-time background-filtered database search matches across 100% of records
    final List<ElementModel> matchingRecords = _searchResults != null
        ? _searchResults!.take(8).toList()
        : [];

    final double screenWidth = MediaQuery.of(context).size.width;
    final double screenHeight = MediaQuery.of(context).size.height;

    // Adaptive logo sizing: 18% of the smaller dimension, clamped between 80px and 180px
    final double logoSize =
        (screenWidth < screenHeight ? screenWidth : screenHeight) * 0.18;
    final double clampedLogoSize = logoSize.clamp(80.0, 180.0);

    final settings = ref.watch(settingsProvider);
    final googleUser = ref.watch(googleUserProvider);

    Widget logoWidget;
    if (settings.useGoogleProfilePic &&
        googleUser != null &&
        googleUser.photoUrl != null) {
      logoWidget = ClipOval(
        child: Image.network(
          googleUser.photoUrl!,
          width: clampedLogoSize,
          height: clampedLogoSize,
          fit: BoxFit.cover,
          errorBuilder: (context, error, stackTrace) => SvgPicture.asset(
            'assets/anydb_logo_yantra_prism.svg',
            width: clampedLogoSize,
            height: clampedLogoSize,
            fit: BoxFit.contain,
          ),
        ),
      );
    } else if (settings.customSearchPicPath != null) {
      logoWidget = ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Image.file(
          File(settings.customSearchPicPath!),
          width: clampedLogoSize,
          height: clampedLogoSize,
          fit: BoxFit.cover,
          errorBuilder: (context, error, stackTrace) => SvgPicture.asset(
            'assets/anydb_logo_yantra_prism.svg',
            width: clampedLogoSize,
            height: clampedLogoSize,
            fit: BoxFit.contain,
          ),
        ),
      );
    } else {
      logoWidget = SvgPicture.asset(
        'assets/anydb_logo_yantra_prism.svg',
        width: clampedLogoSize,
        height: clampedLogoSize,
        fit: BoxFit.contain,
      );
    }

    // 1. Center brand logo when empty, or collapsed at top/sticky when typing (removed 'anydb' text per request)
    Widget logoAndText = Column(
      mainAxisSize: MainAxisSize.min,
      children: [logoWidget],
    );

    final bool showTopStuckLayout = showResults || _isSearchViewActive;

    // 2. Search Input pill row (Common)
    Widget searchBar = Container(
      key: _landingSearchKey,
      constraints: BoxConstraints(
        maxWidth: showTopStuckLayout ? double.infinity : 580.0,
      ),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(30.0),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 16.0,
            offset: const Offset(0, 4),
          ),
        ],
        border: Border.all(color: Colors.grey.shade200),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8.0),
      child: Row(
        children: [
          if (showTopStuckLayout) ...[
            IconButton(
              icon: const Icon(Icons.arrow_back, color: Color(0xFF6B1524)),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              onPressed: () {
                _landingSearchController.clear();
                _landingFocusNode.unfocus();
                setState(() {
                  _searchResults = null;
                  _isSearchViewActive = false;
                });
              },
            ),
          ] else ...[
            const SizedBox(width: 8.0),
            const Icon(Icons.search, color: Color(0xFF6B1524)),
          ],
          const SizedBox(width: 8.0),
          Expanded(
            child: TextField(
              controller: _landingSearchController,
              focusNode: _landingFocusNode,
              autofocus: false,
              style: const TextStyle(fontSize: 16.0),
              decoration: InputDecoration(
                hintText: widget.db.key.isNotEmpty
                    ? "Search ${widget.db.key.toLowerCase()}, unique keys..."
                    : "Search records, unique keys...",
                hintStyle: const TextStyle(color: Colors.grey, fontSize: 16.0),
                suffixIcon: showResults
                    ? IconButton(
                        icon: const Icon(Icons.clear, color: Colors.grey),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () {
                          _landingSearchController.clear();
                          final bool isKeyboardOff =
                              MediaQuery.of(context).viewInsets.bottom == 0;
                          if (isKeyboardOff) {
                            _landingFocusNode.unfocus();
                          }
                          setState(() {});
                        },
                      )
                    : null,
                border: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 8.0),
              ),
              onChanged: (val) {
                setState(() {});
              },
              onSubmitted: (val) {
                FocusScope.of(context).unfocus();
              },
            ),
          ),
          // Exact Match Toggle button
          GestureDetector(
            onTap: () {
              widget.onToggleExactMatch?.call();
              setState(() {});
            },
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: widget.isExactMatch
                    ? const Color(0xFFE9967A)
                    : Colors.grey.shade100,
                border: Border.all(color: Colors.black12),
              ),
              child: Text(
                "AB",
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  decoration: TextDecoration.underline,
                  decorationColor: widget.isExactMatch
                      ? Colors.white
                      : Colors.black54,
                  decorationThickness: 2.0,
                  color: widget.isExactMatch ? Colors.white : Colors.black54,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8.0),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4.0),
            child: ElevatedButton(
              onPressed: () {
                FocusScope.of(context).unfocus();
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF6B1524),
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20.0),
                  side: const BorderSide(color: Color(0xFFE5C158), width: 1.0),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20.0,
                  vertical: 8.0,
                ),
              ),
              child: const Text(
                "Search",
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.0),
              ),
            ),
          ),
          const SizedBox(width: 4.0),
        ],
      ),
    );

    // 4. Results List widget
    Widget resultsList = Container(
      width: double.infinity,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ...matchingRecords.map((element) {
            if (element.components.isEmpty ||
                element.components.first is! ListHeader) {
              return const SizedBox.shrink();
            }
            final header = element.components.first as ListHeader;
            header.setDbSchema(widget.db.dbSchema);

            final Map<String, dynamic> recordData = element.fetch();
            final metaData =
                (recordData.values.first as Map)['__meta__']?['time'] ?? {};
            final isArchived = metaData.containsKey('a');
            final isDeleted = metaData.containsKey('d');

            Color statusColor = Colors.black87;
            if (isDeleted) {
              statusColor = Colors.red;
            } else if (isArchived) {
              statusColor = Colors.blue;
            }

            final titleWidgets = header.displayHeader(
              context,
              headerType: 'title',
              allComponents: element.components,
            );
            final elementWidgets = header.displayHeader(
              context,
              headerType: 'elements',
              allComponents: element.components,
              onChanged: () async {
                final validation = element.validate();
                if (validation['valid'] == false) {
                  FeedbackToast.error(
                    context,
                    "Validation error: ${validation['constraint']}",
                  );
                  return;
                }
                await widget.db.addRecord(element);
                setState(() {});
              },
            );

            return Container(
              margin: const EdgeInsets.symmetric(vertical: 6),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.grey.shade200, width: 1.0),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.04),
                    blurRadius: 6,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => _openEditor(element),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16.0,
                    vertical: 13.0,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: DefaultTextStyle(
                              style: TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.w900,
                                color: statusColor,
                                letterSpacing: -0.2,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: titleWidgets
                                    .map(
                                      (group) =>
                                          Wrap(spacing: 20, children: group),
                                    )
                                    .toList(),
                              ),
                            ),
                          ),
                          PopupMenuButton<String>(
                            icon: const Icon(Icons.more_horiz, size: 32),
                            onSelected: (val) =>
                                _handleCardAction(val, element),
                            itemBuilder: (context) => [
                              if (isArchived || isDeleted)
                                const PopupMenuItem(
                                  value: 'restore',
                                  child: Text("Restore Record"),
                                ),
                              if (!isArchived)
                                const PopupMenuItem(
                                  value: 'archive',
                                  child: Text("Archive Record"),
                                ),
                              if (!isDeleted)
                                const PopupMenuItem(
                                  value: 'delete',
                                  child: Text("Mark for Delete"),
                                ),
                              if (isDeleted) ...[
                                const PopupMenuDivider(),
                                const PopupMenuItem(
                                  value: 'permanent',
                                  child: Text(
                                    "PURGE DATA",
                                    style: TextStyle(color: Colors.red),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),

                      if (elementWidgets.isNotEmpty)
                        DefaultTextStyle(
                          style: const TextStyle(
                            fontSize: 18,
                            color: Colors.black87,
                          ),
                          child: _buildGroupedSection(
                            context,
                            _getPrimarySectionTitle(header),
                            Wrap(spacing: 20, children: elementWidgets[0]),
                            color: Colors.white,
                            isOutlined: true,
                            headingColor: Colors.blueGrey.shade900,
                          ),
                        ),

                      const SizedBox(height: 10),

                      _buildGroupedSection(
                        context,
                        _getSecondarySectionTitle(header),
                        DefaultTextStyle(
                          style: const TextStyle(
                            fontSize: 18,
                            color: Colors.black87,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (elementWidgets.length > 1)
                                Wrap(spacing: 20, children: elementWidgets[1]),
                              if (elementWidgets.length > 2) ...[
                                const Divider(
                                  height: 24,
                                  color: Colors.black12,
                                ),
                                Wrap(spacing: 20, children: elementWidgets[2]),
                              ],
                            ],
                          ),
                        ),
                        color: Colors.white,
                        headingColor: Colors.blueGrey.shade900,
                      ),
                    ],
                  ),
                ),
              ),
            );
          }),
          if (matchingRecords.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(
                vertical: 32.0,
                horizontal: 8.0,
              ),
              child: _isDbEmpty
                  ? Container(
                      padding: const EdgeInsets.all(24.0),
                      decoration: BoxDecoration(
                        color: const Color(
                          0xFF6B1524,
                        ).withOpacity(0.04), // Subtle Velvet Crimson tint
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: const Color(0xFF6B1524).withOpacity(0.15),
                          width: 1.0,
                        ),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: const Color(0xFF6B1524).withOpacity(0.1),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.cloud_upload_outlined,
                              color: Color(0xFF6B1524),
                              size: 36,
                            ),
                          ),
                          const SizedBox(height: 16),
                          const Text(
                            "Database is Empty",
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFF6B1524),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            "You haven't imported a database backup yet. Please tap the top-right three dots menu and select 'Import' to restore your JSON or Excel files.",
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 14,
                              height: 1.4,
                              color: Colors.blueGrey.shade800,
                            ),
                          ),
                        ],
                      ),
                    )
                  : const Center(
                      child: Text(
                        "No matching records found.",
                        style: TextStyle(color: Colors.grey, fontSize: 16.0),
                      ),
                    ),
            ),
        ],
      ),
    );

    Widget pageBody;

    // Calculate dynamic spacing to mathematically center the logo vertically between the header bar and the search bar
    final double verticalSpacing = (screenHeight * 0.12).clamp(48.0, 140.0);
    final double bottomOffset = (screenHeight * 0.15).clamp(80.0, 180.0);

    final double topSpacerHeight = showTopStuckLayout ? 8.0 : verticalSpacing;
    final double middleSpacerHeight = showTopStuckLayout ? 0.0 : verticalSpacing;
    final double logoContainerHeight = showTopStuckLayout ? 0.0 : clampedLogoSize;
    final double bottomSpacerHeight = showTopStuckLayout ? 8.0 : 0.0;
    final double bottomOffsetHeight = showTopStuckLayout ? 0.0 : bottomOffset;

    pageBody = SafeArea(
      child: Container(
        color: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 4.0),
        child: Column(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeInOut,
              height: topSpacerHeight,
            ),
            AnimatedOpacity(
              opacity: showTopStuckLayout ? 0.0 : 1.0,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeInOut,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeInOut,
                height: logoContainerHeight,
                child: SingleChildScrollView(
                  physics: const NeverScrollableScrollPhysics(),
                  child: logoAndText,
                ),
              ),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeInOut,
              height: middleSpacerHeight,
            ),
            searchBar,
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeInOut,
              height: bottomSpacerHeight,
            ),
            Flexible(
              fit: FlexFit.loose,
              child: AnimatedOpacity(
                opacity: showTopStuckLayout ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeInOut,
                child: Visibility(
                  visible: showTopStuckLayout,
                  child: SingleChildScrollView(
                    child: Column(
                      children: [resultsList, const SizedBox(height: 80.0)],
                    ),
                  ),
                ),
              ),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeInOut,
              height: bottomOffsetHeight,
            ),
          ],
        ),
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () {
        _landingFocusNode.unfocus();
        FocusScope.of(context).unfocus();
        if (_landingSearchController.text.isEmpty) {
          setState(() {
            _isSearchViewActive = false;
          });
        }
      },
      child: pageBody,
    );
  }

  bool _isDraftEmpty(ElementModel draft) {
    final data = draft.fetch();
    if (data.isEmpty) return true;
    final val = data.values.first;
    if (val is! Map) return true;
    for (var entry in val.entries) {
      if (entry.key == '__meta__') continue;
      final entryVal = entry.value;
      if (entryVal is Map) {
        for (var sub in entryVal.entries) {
          final vStr = sub.value?.toString().trim() ?? '';
          if (vStr.isNotEmpty && vStr != '[]' && vStr != '0' && vStr != 'null') {
            return false;
          }
        }
      } else {
        final vStr = entryVal?.toString().trim() ?? '';
        if (vStr.isNotEmpty && vStr != '[]' && vStr != '0' && vStr != 'null') {
          return false;
        }
      }
    }
    return true;
  }

  void _resumeDraft(ElementModel draft) async {
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) =>
            ElementEditor(db: widget.db, element: draft, isNew: true),
      ),
    );
    if (saved == true || _isDraftEmpty(draft)) {
      setState(() {
        _drafts.removeWhere((d) => d == draft || d.key == draft.key);
      });
    }
    await _init(forced: true);
    if (mounted) setState(() {});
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

  String _getDraftLabel(ElementModel draft) {
    final draftData = draft.fetch();
    if (draftData.isNotEmpty) {
      final fields = draftData.values.first;
      if (fields is Map) {
        // 1. Search for active business key recursively
        if (_activeBusinessKeyName != null) {
          final val = _findValueRecursively(
            Map<String, dynamic>.from(fields),
            _activeBusinessKeyName!,
          );
          if (val != null && val.isNotEmpty) {
            return "$_activeBusinessKeyName: $val";
          }
        }

        // 2. Fallback: search common fields recursively if active key has no value yet
        for (var fallbackKey in [
          "name",
          "title",
          "description",
        ]) {
          final val = _findValueRecursively(
            Map<String, dynamic>.from(fields),
            fallbackKey,
          );
          if (val != null && val.isNotEmpty) {
            return val;
          }
        }
      }
    }

    return draft.key; // e.g. "Draft 1 (11:45:00)"
  }

  void _discardDraft(ElementModel draft) {
    final displayName = _getDraftLabel(draft);
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Discard Draft"),
        content: Text(
          "Are you sure you want to discard this draft ($displayName)? All edits will be permanently lost.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("CANCEL"),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              setState(() {
                _drafts.removeWhere((d) => d == draft || d.key == draft.key);
                if (_drafts.isEmpty) {
                  _isSpeedDialOpen = false;
                }
              });
            },
            child: const Text("DISCARD", style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  void onAdd() async {
    _landingFocusNode.unfocus();
    FocusScope.of(context).unfocus();

    final newElement = ElementModel();
    newElement.init(widget.db.dbSchema, widget.db.intf);

    // Create a readable default key with unique timestamp so drafts don't overwrite keys
    final now = DateTime.now();
    final timeStr =
        "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}";
    newElement.key =
        "Draft ${widget.db.elements.length + _drafts.length + 1} ($timeStr)";

    setState(() {
      _drafts.add(newElement);
    });

    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) =>
            ElementEditor(db: widget.db, element: newElement, isNew: true),
      ),
    );

    if (saved == true || _isDraftEmpty(newElement)) {
      setState(() {
        _drafts.removeWhere((d) => d == newElement || d.key == newElement.key);
      });
    }
    await _init(forced: true);
    if (mounted) setState(() {});
  }

  void _openEditor(ElementModel element) async {
    _landingFocusNode.unfocus();
    FocusScope.of(context).unfocus();

    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => ElementView(db: widget.db, element: element),
      ),
    );
    if (!mounted) return;
    _init(forced: true);
  }

  Future<void> _handleCardAction(String action, ElementModel element) async {
    if (action == 'archive') {
      await widget.db.markArchive(element, reloadFilter: [_currentFilter]);
      if (_selectedElementForDetail?.key == element.key) {
        _selectedElementForDetail = null;
      }
      if (mounted) {
        FeedbackToast.undoable(
          context,
          "Record archived successfully.",
          onUndo: () async {
            await widget.db.restore(element, reloadFilter: [_currentFilter]);
            _init(forced: true);
          },
        );
      }
    } else if (action == 'restore') {
      await widget.db.restore(element, reloadFilter: [_currentFilter]);
      if (_selectedElementForDetail?.key == element.key) {
        _selectedElementForDetail = null;
      }
      if (mounted) {
        FeedbackToast.success(context, "Record restored to Active.");
      }
    } else if (action == 'delete') {
      final confirmed = await _showConfirm(
        "Mark for Delete",
        "This will move the record to the 'Deleted' bin for 5 days before it is permanently purged.",
      );
      if (confirmed) {
        await widget.db.markDelete(element, reloadFilter: [_currentFilter]);
        if (_selectedElementForDetail?.key == element.key) {
          _selectedElementForDetail = null;
        }
        if (mounted) {
          FeedbackToast.undoable(
            context,
            "Record moved to trash bin.",
            onUndo: () async {
              await widget.db.restore(element, reloadFilter: [_currentFilter]);
              _init(forced: true);
            },
          );
        }
      }
    } else if (action == 'permanent') {
      final confirmed = await _showConfirm(
        "PERMANENT DELETE",
        "Are you sure? This action CANNOT be undone and the data will be lost forever.",
        isDestructive: true,
      );
      if (confirmed) {
        await widget.db.removeRecord(element.key);
        if (_selectedElementForDetail?.key == element.key) {
          _selectedElementForDetail = null;
        }
        if (mounted) {
          FeedbackToast.success(context, "Record permanently deleted.");
        }
      }
    }
    setState(() {});
  }

  Future<bool> _showConfirm(
    String title,
    String msg, {
    bool isDestructive = false,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          title,
          style: TextStyle(color: isDestructive ? Colors.red : Colors.black),
        ),
        content: Text(msg),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text("CANCEL"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              isDestructive ? "DELETE" : "PROCEED",
              style: TextStyle(color: isDestructive ? Colors.red : Colors.blue),
            ),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  Widget _buildEmptyState() {
    if (_searchResults != null) {
      return EmptyStateView.searchEmpty();
    }
    if (_currentFilter == 'Active') {
      return EmptyStateView.active(onCreateFirst: onAdd);
    }
    if (_currentFilter == 'Archived') {
      return EmptyStateView.archived();
    }
    if (_currentFilter == 'Deleted') {
      return EmptyStateView.deleted();
    }
    return const EmptyStateView(
      icon: Icons.assignment_outlined,
      title: "No Records Found",
      subtitle: "The database table is empty.",
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final searchState = ref.watch(dbSearchProvider);

    ref.listen<Map<String, int>>(databaseUpdateProvider, (previous, next) {
      final prevVal = previous?[widget.db.key] ?? 0;
      final nextVal = next[widget.db.key] ?? 0;
      if (nextVal != prevVal) {
        _init(forced: true);
        _triggerSearch(_landingSearchController.text);
      }
    });

    ref.listen<DbSearchState>(dbSearchProvider, (previous, next) {
      if (next.showLandingPage != previous?.showLandingPage) {
        if (!next.showLandingPage) {
          // Exited landing page: Reset search results to reveal full list!
          setState(() {
            _searchResults = null;
          });
          // Clear query so it doesn't percolate
          _landingSearchController.text = '';
          ref.read(dbSearchProvider.notifier).closeSearch();

          if (!_initialized) {
            _init(forced: true);
          }
        } else {
          // Entered landing page: ensure search query and results are cleared
          setState(() {
            _searchResults = null;
          });
          _landingSearchController.text = '';
        }
      }
      if (next.searchQuery != previous?.searchQuery) {
        _landingSearchController.text = next.searchQuery;
        _triggerSearch(next.searchQuery);
      }
    });

    final bool showLanding =
        searchState.showLandingPage && widget.searchQuery.isEmpty;
    if (showLanding) {
      final bool isKeyboardVisible =
          MediaQuery.of(context).viewInsets.bottom > 0;
      final bool isSearchFocused = _landingFocusNode.hasFocus;
      final bool hideFab = isKeyboardVisible || isSearchFocused;

      return Scaffold(
        backgroundColor: Colors.white,
        resizeToAvoidBottomInset:
            true, // Allows search bar to slide up and stay visible above the keyboard
        body: _buildSearchLandingPage(),
        floatingActionButton: (widget.selectedKeys.isEmpty && !hideFab)
            ? _buildSpeedDialFab()
            : null,
      );
    }

    if (!_initialized) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(
              "Loading Element Database...",
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w500,
                color: Colors.blueGrey.shade700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              "Reading records for $_currentFilter view",
              style: TextStyle(fontSize: 12, color: Colors.blueGrey.shade400),
            ),
          ],
        ),
      );
    }

    final filteredElements = _searchResults != null
        ? widget.db.applyFilterTo(_searchResults!, _currentFilter)
        : widget.db.applyFilter(_currentFilter);
    final settings = ref.watch(settingsProvider);
    final mediaWidth = MediaQuery.of(context).size.width;
    final useSplitView = settings.enableTabletSplitView && mediaWidth >= 800;

    if (useSplitView) {
      return Scaffold(
        backgroundColor: Colors.white,
        body: Stack(
          children: [
            Row(
              children: [
                // Left master pane (adaptive width: 35% clamped between 320px and 480px)
                SizedBox(
                  width: (MediaQuery.of(context).size.width * 0.35).clamp(
                    320.0,
                    480.0,
                  ),
                  child: Column(
                    children: [
                      if (!searchState.isSearching)
                        Container(
                          color: Colors.white,
                          padding: const EdgeInsets.only(top: 2.7, bottom: 3.0),
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8.0,
                            ),
                            child: Row(
                              children: [
                                ...['Active', 'Archived', 'Deleted', 'All']
                                    .map(
                                      (f) => Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 2.0,
                                        ),
                                        child: ChoiceChip(
                                          label: Text(
                                            f,
                                            style: const TextStyle(
                                              fontSize: 10,
                                            ),
                                          ),
                                          selected: _currentFilter == f,
                                          backgroundColor: Colors.white,
                                          selectedColor: const Color(
                                            0xFFE9967A,
                                          ).withOpacity(0.1),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 4.0,
                                          ),
                                          materialTapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                          shape: RoundedRectangleBorder(
                                            borderRadius: BorderRadius.circular(
                                              20,
                                            ),
                                            side: BorderSide(
                                              color: _currentFilter == f
                                                  ? const Color(0xFFE9967A)
                                                  : Colors.grey.shade200,
                                            ),
                                          ),
                                          onSelected: (selected) {
                                            if (selected &&
                                                _currentFilter != f) {
                                              setState(() {
                                                _currentFilter = f;
                                                _initialized = false;
                                                _selectedElementForDetail =
                                                    null;
                                              });
                                              _init(forced: true);
                                            }
                                          },
                                        ),
                                      ),
                                    )
                                    .toList(),
                              ],
                            ),
                          ),
                        ),

                      Expanded(
                        child: filteredElements.isEmpty
                            ? _buildEmptyState()
                            : ListView.separated(
                                padding: const EdgeInsets.only(bottom: 96.0),
                                controller: _listScrollController,
                                itemCount: filteredElements.length,
                                separatorBuilder: (context, index) =>
                                    const Divider(
                                      height: 1,
                                      color: Colors.black12,
                                    ),
                                itemBuilder: (context, index) {
                                  final element = filteredElements[index];
                                  final isSelectedInSplit =
                                      _selectedElementForDetail?.key ==
                                      element.key;
                                  final isSelectedForBatch = widget.selectedKeys
                                      .contains(element.key);

                                  final borderHighlightColor =
                                      isSelectedForBatch
                                      ? Colors.orange.shade300
                                      : (isSelectedInSplit
                                            ? const Color(0xFFE9967A)
                                            : Colors.grey.shade200);
                                  final borderHighlightWidth =
                                      (isSelectedForBatch || isSelectedInSplit)
                                      ? 2.0
                                      : 1.0;
                                  final cardBgColor = isSelectedInSplit
                                      ? const Color(
                                          0xFFE9967A,
                                        ).withOpacity(0.05)
                                      : Colors.white;

                                  if (element.components.isNotEmpty &&
                                      element.components.first is ListHeader) {
                                    final header =
                                        element.components.first as ListHeader;
                                    header.setDbSchema(widget.db.dbSchema);

                                    final Map<String, dynamic> recordData =
                                        element.fetch();
                                    final metaData =
                                        (recordData.values.first
                                            as Map)['__meta__']?['time'] ??
                                        {};
                                    final isArchived = metaData.containsKey(
                                      'a',
                                    );
                                    final isDeleted = metaData.containsKey('d');

                                    Color statusColor = Colors.black87;
                                    if (isDeleted) {
                                      statusColor = Colors.red;
                                    } else if (isArchived) {
                                      statusColor = Colors.blue;
                                    }

                                    final titleWidgets = header.displayHeader(
                                      context,
                                      headerType: 'title',
                                      allComponents: element.components,
                                    );
                                    final elementWidgets = header.displayHeader(
                                      context,
                                      headerType: 'elements',
                                      allComponents: element.components,
                                      onChanged: () async {
                                        final validation = element.validate();
                                        if (validation['valid'] == false) {
                                          FeedbackToast.error(
                                            context,
                                            "Validation error: ${validation['constraint']}",
                                          );
                                          return;
                                        }
                                        await widget.db.addRecord(element);
                                        setState(() {});
                                      },
                                    );

                                    return Container(
                                      margin: const EdgeInsets.symmetric(
                                        vertical: 6,
                                        horizontal: 12,
                                      ),
                                      decoration: BoxDecoration(
                                        color: cardBgColor,
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(
                                          color: borderHighlightColor,
                                          width: borderHighlightWidth,
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color:
                                                (isSelectedForBatch ||
                                                    isSelectedInSplit)
                                                ? const Color(
                                                    0xFFE9967A,
                                                  ).withOpacity(0.08)
                                                : Colors.black.withOpacity(
                                                    0.04,
                                                  ),
                                            blurRadius: 6,
                                            offset: const Offset(0, 3),
                                          ),
                                        ],
                                      ),
                                      child: InkWell(
                                        borderRadius: BorderRadius.circular(12),
                                        onTap: widget.selectedKeys.isNotEmpty
                                            ? () => widget.onToggleSelection(
                                                element.key,
                                              )
                                            : () => setState(() {
                                                _selectedElementForDetail =
                                                    element;
                                              }),
                                        onLongPress: () => widget
                                            .onToggleSelection(element.key),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 16.0,
                                            vertical: 13.0,
                                          ),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Expanded(
                                                    child: DefaultTextStyle(
                                                      style: TextStyle(
                                                        fontSize: 22,
                                                        fontWeight:
                                                            FontWeight.w900,
                                                        color: statusColor,
                                                        letterSpacing: -0.2,
                                                      ),
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .start,
                                                        children: titleWidgets
                                                            .map(
                                                              (group) => Wrap(
                                                                spacing: 20,
                                                                children: group,
                                                              ),
                                                            )
                                                            .toList(),
                                                      ),
                                                    ),
                                                  ),
                                                  PopupMenuButton<String>(
                                                    icon: const Icon(
                                                      Icons.more_horiz,
                                                      size: 32,
                                                    ),
                                                    onSelected: (val) =>
                                                        _handleCardAction(
                                                          val,
                                                          element,
                                                        ),
                                                    itemBuilder: (context) => [
                                                      if (isArchived ||
                                                          isDeleted)
                                                        const PopupMenuItem(
                                                          value: 'restore',
                                                          child: Text(
                                                            "Restore Record",
                                                          ),
                                                        ),
                                                      if (!isArchived)
                                                        const PopupMenuItem(
                                                          value: 'archive',
                                                          child: Text(
                                                            "Archive Record",
                                                          ),
                                                        ),
                                                      if (!isDeleted)
                                                        const PopupMenuItem(
                                                          value: 'delete',
                                                          child: Text(
                                                            "Mark for Delete",
                                                          ),
                                                        ),
                                                      if (isDeleted) ...[
                                                        const PopupMenuDivider(),
                                                        const PopupMenuItem(
                                                          value: 'permanent',
                                                          child: Text(
                                                            "PURGE DATA",
                                                            style: TextStyle(
                                                              color: Colors.red,
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    ],
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 10),

                                              if (elementWidgets.isNotEmpty)
                                                DefaultTextStyle(
                                                  style: const TextStyle(
                                                    fontSize: 18,
                                                    color: Colors.black87,
                                                  ),
                                                  child: _buildGroupedSection(
                                                    context,
                                                    _getPrimarySectionTitle(
                                                      header,
                                                    ),
                                                    Wrap(
                                                      spacing: 20,
                                                      children:
                                                          elementWidgets[0],
                                                    ),
                                                    color: Colors.white,
                                                    isOutlined: true,
                                                    headingColor: Colors
                                                        .blueGrey
                                                        .shade900,
                                                  ),
                                                ),

                                              const SizedBox(height: 10),

                                              _buildGroupedSection(
                                                context,
                                                _getSecondarySectionTitle(
                                                  header,
                                                ),
                                                DefaultTextStyle(
                                                  style: const TextStyle(
                                                    fontSize: 18,
                                                    color: Colors.black87,
                                                  ),
                                                  child: Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment
                                                            .start,
                                                    children: [
                                                      if (elementWidgets
                                                              .length >
                                                          1)
                                                        Wrap(
                                                          spacing: 20,
                                                          children:
                                                              elementWidgets[1],
                                                        ),
                                                      if (elementWidgets
                                                              .length >
                                                          2) ...[
                                                        const Divider(
                                                          height: 24,
                                                          color: Colors.black12,
                                                        ),
                                                        Wrap(
                                                          spacing: 20,
                                                          children:
                                                              elementWidgets[2],
                                                        ),
                                                      ],
                                                    ],
                                                  ),
                                                ),
                                                color: Colors.white,
                                                headingColor:
                                                    Colors.blueGrey.shade900,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    );
                                  }

                                  return Container(
                                    margin: const EdgeInsets.symmetric(
                                      vertical: 6,
                                      horizontal: 12,
                                    ),
                                    decoration: BoxDecoration(
                                      color: cardBgColor,
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(
                                        color: borderHighlightColor,
                                        width: borderHighlightWidth,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color:
                                              (isSelectedForBatch ||
                                                  isSelectedInSplit)
                                              ? const Color(
                                                  0xFFE9967A,
                                                ).withOpacity(0.08)
                                              : Colors.black.withOpacity(0.04),
                                          blurRadius: 6,
                                          offset: const Offset(0, 3),
                                        ),
                                      ],
                                    ),
                                    child: ListTile(
                                      contentPadding: EdgeInsets.symmetric(
                                        horizontal: MediaQuery.of(context).size.width * 0.03,
                                        vertical: MediaQuery.of(context).size.height * 0.006,
                                      ),
                                      leading: isSelectedForBatch
                                          ? Icon(
                                              Icons.check_circle,
                                              color: Colors.orange.shade700,
                                            )
                                          : null,
                                      title: Text(
                                        element.key,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 18,
                                        ),
                                      ),
                                      subtitle: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: element.getDisplays(
                                          onlyValue: true,
                                        ),
                                      ),
                                      onTap: widget.selectedKeys.isNotEmpty
                                          ? () => widget.onToggleSelection(
                                              element.key,
                                            )
                                          : () => setState(
                                              () => _selectedElementForDetail =
                                                  element,
                                            ),
                                      onLongPress: () =>
                                          widget.onToggleSelection(element.key),
                                    ),
                                  );
                                },
                              ),
                      ),
                    ],
                  ),
                ),
                const VerticalDivider(width: 1, color: Colors.black12),
                // Right detail pane
                Expanded(
                  child: _selectedElementForDetail == null
                      ? Container(
                          color: Colors.grey.shade50,
                          child: Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.layers,
                                  size: 80,
                                  color: const Color(
                                    0xFFE9967A,
                                  ).withOpacity(0.3),
                                ),
                                const SizedBox(height: 16),
                                const Text(
                                  "No Record Selected",
                                  style: TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.black54,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                const Text(
                                  "Select a record from the list to view or edit details.",
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: Colors.black38,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : ElementView(
                          db: widget.db,
                          element: _selectedElementForDetail!,
                          key: ValueKey(
                            "split_detail_${_selectedElementForDetail!.key}",
                          ),
                          onChanged: () => setState(() {}),
                          onBack: () {
                            setState(() {
                              _selectedElementForDetail = null;
                            });
                          },
                        ),
                ),
              ],
            ),
            const SizedBox.shrink(),
          ],
        ),
        floatingActionButton: widget.selectedKeys.isEmpty
            ? _buildSpeedDialFab()
            : null,
      );
    }

    // Default layout for viewports < 800px or when enableTabletSplitView setting is disabled
    return Scaffold(
      body: Stack(
        children: [
          Column(
            children: [
              if (!searchState.isSearching)
                Container(
                  color: Colors.white,
                  padding: const EdgeInsets.only(top: 2.7, bottom: 3.0),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.only(left: 16.0, right: 72.0),
                    child: Row(
                      children: [
                        ...['Active', 'Archived', 'Deleted', 'All']
                            .map(
                              (f) => Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4.0,
                                ),
                                child: ChoiceChip(
                                  label: Text(
                                    f,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                  selected: _currentFilter == f,
                                  backgroundColor: Colors.white,
                                  selectedColor: const Color(
                                    0xFFE9967A,
                                  ).withOpacity(0.1),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(20),
                                    side: BorderSide(
                                      color: _currentFilter == f
                                          ? const Color(0xFFE9967A)
                                          : Colors.grey.shade200,
                                    ),
                                  ),
                                  onSelected: (selected) {
                                    if (selected && _currentFilter != f) {
                                      setState(() {
                                        _currentFilter = f;
                                        _initialized = false;
                                      });
                                      _init(forced: true);
                                    }
                                  },
                                ),
                              ),
                            )
                            .toList(),
                      ],
                    ),
                  ),
                ),

              Expanded(
                child: filteredElements.isEmpty
                    ? _buildEmptyState()
                    : ListView.separated(
                        padding: const EdgeInsets.only(bottom: 96.0),
                        controller: _listScrollController,
                        itemCount: filteredElements.length,
                        separatorBuilder: (context, index) =>
                            const Divider(height: 1, color: Colors.black12),
                        itemBuilder: (context, index) {
                          final element = filteredElements[index];
                          if (element.components.isNotEmpty &&
                              element.components.first is ListHeader) {
                            final header =
                                element.components.first as ListHeader;
                            header.setDbSchema(widget.db.dbSchema);

                            final Map<String, dynamic> recordData = element
                                .fetch();
                            final metaData =
                                (recordData.values.first
                                    as Map)['__meta__']?['time'] ??
                                {};
                            final isArchived = metaData.containsKey('a');
                            final isDeleted = metaData.containsKey('d');

                            Color statusColor = Colors.black87;
                            if (isDeleted) {
                              statusColor = Colors.red;
                            } else if (isArchived) {
                              statusColor = Colors.blue;
                            }

                            final titleWidgets = header.displayHeader(
                              context,
                              headerType: 'title',
                              allComponents: element.components,
                            );
                            final elementWidgets = header.displayHeader(
                              context,
                              headerType: 'elements',
                              allComponents: element.components,
                              onChanged: () async {
                                final validation = element.validate();
                                if (validation['valid'] == false) {
                                  FeedbackToast.error(
                                    context,
                                    "Validation error: ${validation['constraint']}",
                                  );
                                  return;
                                }
                                await widget.db.addRecord(element);
                                setState(() {});
                              },
                            );

                            final isSelected = widget.selectedKeys.contains(
                              element.key,
                            );

                            return Container(
                              margin: const EdgeInsets.symmetric(
                                vertical: 6,
                                horizontal: 12,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: isSelected
                                      ? Colors.orange.shade300
                                      : Colors.grey.shade200,
                                  width: isSelected ? 2.0 : 1.0,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: isSelected
                                        ? Colors.orange.withOpacity(0.08)
                                        : Colors.black.withOpacity(0.04),
                                    blurRadius: 6,
                                    offset: const Offset(0, 3),
                                  ),
                                ],
                              ),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(12),
                                onTap: widget.selectedKeys.isNotEmpty
                                    ? () =>
                                          widget.onToggleSelection(element.key)
                                    : () => _openEditor(element),
                                onLongPress: () =>
                                    widget.onToggleSelection(element.key),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16.0,
                                    vertical: 13.0,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (isSelected)
                                            Padding(
                                              padding: const EdgeInsets.only(
                                                right: 12.0,
                                                top: 4.0,
                                              ),
                                              child: Icon(
                                                Icons.check_circle,
                                                color: Colors.orange.shade700,
                                                size: 28,
                                              ),
                                            ),
                                          Expanded(
                                            child: DefaultTextStyle(
                                              style: TextStyle(
                                                fontSize: 22,
                                                fontWeight: FontWeight.w900,
                                                color: statusColor,
                                                letterSpacing: -0.2,
                                              ),
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: titleWidgets
                                                    .map(
                                                      (group) => Wrap(
                                                        spacing: 20,
                                                        children: group,
                                                      ),
                                                    )
                                                    .toList(),
                                              ),
                                            ),
                                          ),
                                          PopupMenuButton<String>(
                                            icon: const Icon(
                                              Icons.more_horiz,
                                              size: 32,
                                            ),
                                            onSelected: (val) =>
                                                _handleCardAction(val, element),
                                            itemBuilder: (context) => [
                                              if (isArchived || isDeleted)
                                                const PopupMenuItem(
                                                  value: 'restore',
                                                  child: Text("Restore Record"),
                                                ),
                                              if (!isArchived)
                                                const PopupMenuItem(
                                                  value: 'archive',
                                                  child: Text("Archive Record"),
                                                ),
                                              if (!isDeleted)
                                                const PopupMenuItem(
                                                  value: 'delete',
                                                  child: Text(
                                                    "Mark for Delete",
                                                  ),
                                                ),
                                              if (isDeleted) ...[
                                                const PopupMenuDivider(),
                                                const PopupMenuItem(
                                                  value: 'permanent',
                                                  child: Text(
                                                    "PURGE DATA",
                                                    style: TextStyle(
                                                      color: Colors.red,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 10),

                                      if (elementWidgets.isNotEmpty)
                                        DefaultTextStyle(
                                          style: const TextStyle(
                                            fontSize: 18,
                                            color: Colors.black87,
                                          ),
                                          child: _buildGroupedSection(
                                            context,
                                            _getPrimarySectionTitle(header),
                                            Wrap(
                                              spacing: 20,
                                              children: elementWidgets[0],
                                            ),
                                            color: Colors.white,
                                            isOutlined: true,
                                            headingColor:
                                                Colors.blueGrey.shade900,
                                          ),
                                        ),

                                      const SizedBox(height: 10),

                                      _buildGroupedSection(
                                        context,
                                        _getSecondarySectionTitle(header),
                                        DefaultTextStyle(
                                          style: const TextStyle(
                                            fontSize: 18,
                                            color: Colors.black87,
                                          ),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              if (elementWidgets.length > 1)
                                                Wrap(
                                                  spacing: 20,
                                                  children: elementWidgets[1],
                                                ),
                                              if (elementWidgets.length >
                                                  2) ...[
                                                const Divider(
                                                  height: 24,
                                                  color: Colors.black12,
                                                ),
                                                Wrap(
                                                  spacing: 20,
                                                  children: elementWidgets[2],
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                        color: Colors.white,
                                        headingColor: Colors.blueGrey.shade900,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          }
                          final isSelected = widget.selectedKeys.contains(
                            element.key,
                          );
                          return Container(
                            margin: const EdgeInsets.symmetric(
                              vertical: 6,
                              horizontal: 12,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: isSelected
                                    ? Colors.orange.shade300
                                    : Colors.grey.shade200,
                                width: isSelected ? 2.0 : 1.0,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: isSelected
                                      ? Colors.orange.withOpacity(0.08)
                                      : Colors.black.withOpacity(0.04),
                                  blurRadius: 6,
                                  offset: const Offset(0, 3),
                                ),
                              ],
                            ),
                            child: ListTile(
                              contentPadding: EdgeInsets.symmetric(
                                horizontal: MediaQuery.of(context).size.width * 0.03,
                                vertical: MediaQuery.of(context).size.height * 0.006,
                              ),
                              leading: isSelected
                                  ? Icon(
                                      Icons.check_circle,
                                      color: Colors.orange.shade700,
                                    )
                                  : null,
                              title: Text(
                                element.key,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 18,
                                ),
                              ),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: element.getDisplays(onlyValue: true),
                              ),
                              onTap: widget.selectedKeys.isNotEmpty
                                  ? () => widget.onToggleSelection(element.key)
                                  : () => _openEditor(element),
                              onLongPress: () =>
                                  widget.onToggleSelection(element.key),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
          const SizedBox.shrink(),
        ],
      ),
      floatingActionButton: widget.selectedKeys.isEmpty
          ? _buildSpeedDialFab()
          : null,
    );
  }

  Widget _buildSpeedDialFab() {
    if (widget.selectedKeys.isNotEmpty) return const SizedBox.shrink();

    final double screenWidth = MediaQuery.of(context).size.width;
    final bool isTablet = screenWidth >= 800;

    // Icon sizing
    final double mainIconSize = isTablet ? 30.0 : 26.0;
    final double subIconSize = isTablet ? 26.0 : 22.0;
    final double deleteIconSize = isTablet ? 24.0 : 20.0;

    // Font / text sizing
    final double labelFontSize = isTablet ? 14.0 : 12.0;

    final double bottomSafeArea = MediaQuery.of(context).padding.bottom;
    final double dockHeight = 64.0;
    final double dockMargin = bottomSafeArea > 0 ? 4.0 : 8.0;
    final double bottomOffset = dockHeight + dockMargin;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomOffset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (_isSpeedDialOpen && _drafts.isNotEmpty) ...[
            // Start Fresh Button
            Padding(
              padding: const EdgeInsets.only(bottom: 12, right: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Card(
                    elevation: 4,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    color: Colors.white,
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: isTablet ? 14.0 : 10.0,
                        vertical: isTablet ? 8.0 : 6.0,
                      ),
                      child: Text(
                        "Start New Record",
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: const Color(0xFF00796B),
                          fontSize: labelFontSize,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FloatingActionButton(
                    mini: !isTablet,
                    heroTag: "fab_speed_dial_fresh",
                    backgroundColor: const Color(0xFFE0F2F1),
                    foregroundColor: const Color(0xFF00796B),
                    onPressed: () {
                      setState(() {
                        _isSpeedDialOpen = false;
                      });
                      onAdd();
                    },
                    child: Icon(Icons.add, size: subIconSize),
                  ),
                ],
              ),
            ),

            // List of Drafts
            ..._drafts.map((draft) {
              final displayName = _getDraftLabel(draft);
              return Padding(
                padding: const EdgeInsets.only(bottom: 12, right: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: Icon(
                        Icons.delete_outline,
                        color: Colors.red,
                        size: deleteIconSize,
                      ),
                      onPressed: () {
                        _discardDraft(draft);
                      },
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.white,
                        elevation: 2,
                        padding: isTablet
                            ? const EdgeInsets.all(12)
                            : const EdgeInsets.all(8),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Card(
                      elevation: 4,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                      color: Colors.white,
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: isTablet ? 14.0 : 10.0,
                          vertical: isTablet ? 8.0 : 6.0,
                        ),
                        child: Text(
                          displayName,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: labelFontSize,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FloatingActionButton(
                      mini: !isTablet,
                      heroTag: "fab_speed_dial_draft_${draft.hashCode}",
                      backgroundColor: Colors.white,
                      foregroundColor: const Color(0xFF00796B),
                      onPressed: () {
                        setState(() {
                          _isSpeedDialOpen = false;
                        });
                        _resumeDraft(draft);
                      },
                      child: Icon(Icons.description, size: subIconSize),
                    ),
                  ],
                ),
              );
            }),
          ],

          // Main FAB
          Badge(
            label: Text('${_drafts.length}'),
            isLabelVisible: !_isSpeedDialOpen && _drafts.isNotEmpty,
            backgroundColor: const Color(0xFF00796B),
            textColor: Colors.white,
            child: FloatingActionButton(
              heroTag: "fab_speed_dial_main",
              backgroundColor: const Color(0xFF6B1524),
              foregroundColor: Colors.white,
              elevation: 6,
              shape: const CircleBorder(
                side: BorderSide(color: Color(0xFFE5C158), width: 1.5),
              ),
              onPressed: () {
                if (_drafts.isEmpty) {
                  onAdd();
                } else {
                  setState(() {
                    _isSpeedDialOpen = !_isSpeedDialOpen;
                  });
                }
              },
              child: Icon(
                _isSpeedDialOpen ? Icons.close : Icons.add,
                size: mainIconSize,
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _getPrimarySectionTitle(ListHeader header) {
    final name = header.getName().trim();
    return name.isNotEmpty ? name.toUpperCase() : "RECORD DETAILS";
  }

  String _getSecondarySectionTitle(ListHeader header) {
    final titles = header.getElementSectionTitles();
    final secondaryTitles = titles.length > 1
        ? titles
            .sublist(1)
            .whereType<String>()
            .where((s) => s.trim().isNotEmpty)
            .map((s) => s.trim().toUpperCase())
            .toList()
        : <String>[];
    if (secondaryTitles.isNotEmpty) {
      return secondaryTitles.join(" & ");
    }
    return "ADDITIONAL DETAILS";
  }

  Widget _buildGroupedSection(
    BuildContext context,
    String label,
    Widget content, {
    required Color color,
    bool isOutlined = false,
    Color? headingColor,
  }) {
    return Container(
      width: double.maxFinite,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.grey.shade100, width: 1.0),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.04),
            blurRadius: 8,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w900,
                  color: headingColor ?? Colors.blueGrey,
                  letterSpacing: 1.8,
                ),
              ),
              const Spacer(),
              Icon(
                Icons.chevron_right,
                size: 14,
                color: headingColor ?? Colors.blueGrey,
              ),
            ],
          ),
          const Divider(height: 12, thickness: 0.8, color: Colors.black12),
          content,
        ],
      ),
    );
  }
}

class ElementView extends StatefulWidget {
  final ElementDb db;
  final ElementModel element;
  final VoidCallback? onChanged;
  final VoidCallback? onBack;
  const ElementView({
    super.key,
    required this.db,
    required this.element,
    this.onChanged,
    this.onBack,
  });

  @override
  State<ElementView> createState() => _ElementViewState();
}

class _ElementViewState extends State<ElementView> {
  @override
  Widget build(BuildContext context) {
    Widget titleWidget = Text("View ${widget.element.key}");

    // Try to get a better title from ListHeader if available
    if (widget.element.components.isNotEmpty &&
        widget.element.components.first is ListHeader) {
      final header = widget.element.components.first as ListHeader;
      final titleWidgets = header.displayHeader(
        context,
        headerType: 'title',
        allComponents: widget.element.components,
      );
      if (titleWidgets.isNotEmpty) {
        titleWidget = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: titleWidgets
              .map((group) => Wrap(spacing: 20, children: group))
              .toList(),
        );
      }
    }

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        title: titleWidget,
        leading: widget.onBack != null
            ? IconButton(
                icon: const Icon(Icons.arrow_back, color: Colors.black87),
                onPressed: widget.onBack,
                tooltip: "Close Pane",
              )
            : null,
        actions: [
          TextButton.icon(
            icon: const Icon(Icons.edit),
            label: const Text(
              "EDIT",
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) =>
                      ElementEditor(db: widget.db, element: widget.element),
                ),
              );
              setState(() {});
              widget.onChanged?.call();
            },
          ),
        ],
      ),
      body: ListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 0, vertical: 8),
        itemCount: widget.element.components.length,
        itemBuilder: (context, index) {
          final c = widget.element.components[index];
          if (c.getType() == 'list-header') return const SizedBox.shrink();

          return Card(
            margin: const EdgeInsets.only(bottom: 4),
            elevation: 0,
            color: Colors.white,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.zero,
              side: BorderSide(color: Colors.black12),
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: MediaQuery.of(context).size.width * 0.03,
                vertical: MediaQuery.of(context).size.height * 0.01,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    c.getName(),
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.blueGrey,
                      fontSize: 16,
                    ),
                  ),
                  const Divider(color: Colors.black12),
                  Padding(
                    padding: EdgeInsets.symmetric(
                      vertical: MediaQuery.of(context).size.height * 0.005,
                    ),
                    child: c.display(
                      onlyValue: false,
                      onChanged: () async {
                        final validation = widget.element.validate();
                        if (validation['valid'] == false) {
                          FeedbackToast.error(
                            context,
                            "Validation error: ${validation['constraint']}",
                          );
                          return;
                        }
                        await widget.db.addRecord(widget.element);
                        setState(() {});
                        widget.onChanged?.call();
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FloatingActionButton.extended(
                      heroTag: "edit_fab_${c.getName()}_$index",
                      extendedPadding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 8.0), // Shrinks the button size,
                      backgroundColor: const Color(0xFF6B1524),
                      icon: const Icon(Icons.edit_note, color: Colors.white, size: 18),
                      label: const Text(
                        "EDIT",
                        style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                      ),
                      onPressed: () => _editComponent(c),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _editComponent(GenInterface c) async {
    final cClone = c.clone();
    if (cClone == null) return;

    final result = await showDialog<bool>(
      context: context,
      builder: (context) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 20),
        child: OverlappingScreen(
          title: "Edit ${c.getName()}",
          onSave: () => Navigator.pop(context, true),
          onCancel: () => Navigator.pop(context, false),
          child: SizedBox(
            height: MediaQuery.of(context).size.height * 0.7,
            child: StatefulBuilder(
              builder: (context, setModalState) => cClone.editor(
                key: ValueKey("overlap_edit_${c.getName()}"),
                onChanged: (val) {},
                autoFocus: true,
                cbNotifyParent: (notifier, data, observers) {
                  if (cClone is SimpleAccount) {
                    setModalState(() {
                      cClone.updateObservers(
                        notifier,
                        data,
                        observers,
                        cClone.getComponentAtIndex(0) ?? cClone,
                      );
                    });
                  } else if (cClone is Composite) {
                    setModalState(() {
                      // Internal composite logic
                    });
                  }
                },
              ),
            ),
          ),
        ),
      ),
    );

    if (result == true) {
      c.populate(cClone.fetch());
      final validation = widget.element.validate();
      if (validation['valid'] == false) {
        FeedbackToast.error(
          context,
          "Validation error: ${validation['constraint']}",
        );
        return;
      }
      await widget.db.addRecord(widget.element);
      setState(() {});
      widget.onChanged?.call();
    }
  }
}

class AggregatorReportView extends ConsumerStatefulWidget {
  final AggregatorReport report;
  final AggregatorService agg;
  final DateTime selectedDate;
  final DateTimeRange? selectedRange;
  final String schemaTitle;
  final bool forceRebuild;

  const AggregatorReportView({
    super.key,
    required this.report,
    required this.agg,
    required this.selectedDate,
    required this.schemaTitle,
    this.selectedRange,
    this.forceRebuild = false,
  });

  @override
  ConsumerState<AggregatorReportView> createState() =>
      _AggregatorReportViewState();
}

class _AggregatorReportViewState extends ConsumerState<AggregatorReportView> {
  bool _isSearching = false;
  bool _isAppBarCollapsed = false;
  bool _isHeaderCollapsed = false;
  final ScrollController _verticalScrollController = ScrollController();
  final ScrollController _horizontalScrollController = ScrollController();
  String _reportSearchQuery = '';
  final TextEditingController _reportSearchController = TextEditingController();

  @override
  void dispose() {
    _verticalScrollController.dispose();
    _horizontalScrollController.dispose();
    _reportSearchController.dispose();
    super.dispose();
  }

  void _share(String filePath) async {
    try {
      if (filePath.isEmpty) {
        if (mounted)
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("Failed to generate report file")),
          );
        return;
      }

      if (!mounted) return;

      showModalBottomSheet(
        context: context,
        builder: (context) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(16.0),
                child: Text(
                  "Share Report",
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16.0,
                  vertical: 8.0,
                ),
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.blue.shade700,
                    foregroundColor: Colors.white,
                    minimumSize: const Size.fromHeight(50),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: () async {
                    Navigator.pop(context);
                    await InvokerService.open(filePath);
                  },
                  icon: const Icon(Icons.open_in_new),
                  label: const Text(
                    "OPEN",
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                  ),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.download, color: Colors.blue),
                title: const Text("Save to Device (Internal Storage)"),
                onTap: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  Navigator.pop(context);
                  if (kIsWeb) {
                    await InvokerService.open(filePath);
                    return;
                  }
                  if (!kIsWeb && Platform.isAndroid) {
                    try {
                      final fileName = filePath.split('/').last.split('\\').last;
                      final relativePath = "xyz.maya/anydb/schema/${widget.schemaTitle}/Aggregators/Daily_and_Monthly_Reports";
                      await FileService().copyToPublicDocuments(
                        filePath,
                        fileName,
                        relativePath: relativePath,
                      );
                      messenger.showSnackBar(
                        SnackBar(content: Text("File saved to Documents/$relativePath/$fileName")),
                      );
                    } catch (e) {
                      messenger.showSnackBar(
                        SnackBar(content: Text("Save Error: $e")),
                      );
                    }
                    return;
                  }
                  try {
                    final fileName = filePath.split('/').last.split('\\').last;
                    final String? outputFile = await FilePicker.platform.saveFile(
                      dialogTitle: 'Select where to save the report:',
                      fileName: fileName,
                      type: FileType.any,
                    );
                    if (outputFile != null) {
                      final bytes = await io.readBytes(filePath);
                      if (bytes != null) {
                        await io.writeBytes(outputFile, Uint8List.fromList(bytes));
                        messenger.showSnackBar(
                          SnackBar(content: Text("File saved to: $outputFile")),
                        );
                      } else {
                        messenger.showSnackBar(
                          const SnackBar(content: Text("Failed to read report source file")),
                        );
                      }
                    }
                  } catch (e) {
                    messenger.showSnackBar(
                      SnackBar(content: Text("Save Error: $e")),
                    );
                  }
                },
              ),
              ListTile(
                leading: const Icon(Icons.share, color: Colors.green),
                title: const Text("Share via..."),
                onTap: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  Navigator.pop(context);
                  try {
                    // ignore: deprecated_member_use
                    await Share.shareXFiles([
                      XFile(filePath),
                    ], text: 'Report: ${widget.report.key}');
                  } catch (e) {
                    messenger.showSnackBar(
                      SnackBar(content: Text("Share Error: $e")),
                    );
                  }
                },
              ),
              ListTile(
                leading: const Icon(Icons.email, color: Colors.redAccent),
                title: const Text("Send via Email"),
                onTap: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  Navigator.pop(context);
                  try {
                    // ignore: deprecated_member_use
                    await Share.shareXFiles([
                      XFile(filePath),
                    ], subject: 'AnyDb Report: ${widget.report.key}');
                  } catch (e) {
                    messenger.showSnackBar(
                      SnackBar(content: Text("Email Error: $e")),
                    );
                  }
                },
              ),
              ListTile(
                leading: const Icon(Icons.cloud_upload, color: Colors.blue),
                title: const Text("Upload to Google Drive"),
                onTap: () async {
                  Navigator.pop(context);
                  final googleDriveService = ref.read(
                    googleDriveServiceProvider,
                  );

                  try {
                    await googleDriveService.uploadFile(
                      filePath,
                      '${widget.report.key}_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.xlsx',
                      path: [
                        'xyz.maya',
                        'anydb',
                        widget.schemaTitle,
                        'Aggregators',
                      ],
                    );
                    FeedbackToast.success(
                      context,
                      "Uploaded to Google Drive successfully",
                    );
                  } catch (e) {
                    FeedbackToast.error(context, "Upload failed: $e");
                  }
                },
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        FeedbackToast.error(context, "Share Error: $e");
      }
    }
  }

  Widget _buildTable(List<dynamic> aoa) {
    if (aoa.isEmpty) return const SizedBox.shrink();

    final headers = aoa[0] as List<dynamic>;
    final dataRows = aoa.skip(1).toList();

    final filteredDataRows = dataRows.where((row) {
      if (_reportSearchQuery.isEmpty) return true;
      final query = _reportSearchQuery.toLowerCase();
      return row.any(
        (cell) => _formatValue(cell).toLowerCase().contains(query),
      );
    }).toList();

    final double screenWidth = MediaQuery.of(context).size.width;

    final List<double> columnBaseWidths = [];
    double rawTotalWidth = 0.0;

    for (int i = 0; i < headers.length; i++) {
      final colName = headers[i].toString().toLowerCase();
      double width = 120.0;
      if (colName == 's.no' ||
          colName == 'sex' ||
          colName == 'age' ||
          colName == 'sl' ||
          colName == 's.no.') {
        width = 65.0;
      } else if (colName.contains('date') ||
          colName.contains('amount') ||
          colName.contains('paid') ||
          colName.contains('charge') ||
          colName.contains('fee') ||
          colName.contains('amt') ||
          colName.contains('code') ||
          colName.contains('id')) {
        width = 110.0;
      } else if (colName.contains('name') ||
          colName.contains('desc') ||
          colName.contains('detail') ||
          colName.contains('address') ||
          colName.contains('note') ||
          colName.contains('diagnosis') ||
          colName.contains('remark') ||
          colName.contains('reason')) {
        width = 180.0;
      }
      columnBaseWidths.add(width);
      rawTotalWidth += width;
    }

    final Map<int, TableColumnWidth> columnWidths = {};
    double finalTableWidth;

    if (rawTotalWidth < screenWidth) {
      final double scale = screenWidth / rawTotalWidth;
      for (int i = 0; i < headers.length; i++) {
        columnWidths[i] = FixedColumnWidth(columnBaseWidths[i] * scale);
      }
      finalTableWidth = screenWidth;
    } else {
      for (int i = 0; i < headers.length; i++) {
        columnWidths[i] = FixedColumnWidth(columnBaseWidths[i]);
      }
      finalTableWidth = rawTotalWidth;
    }

    final TableBorder borderStyle = TableBorder(
      horizontalInside: BorderSide(color: Colors.grey.shade100, width: 1),
      verticalInside: BorderSide.none,
      top: BorderSide.none,
      bottom: BorderSide.none,
      left: BorderSide.none,
      right: BorderSide.none,
    );

    // Helper widget to build the actual table elements
    Widget tableContent = Column(
      children: [
        // Pinned Header Section
        Container(
          color: Colors.blueGrey.shade50,
          child: Table(
            columnWidths: columnWidths,
            border: TableBorder(
              bottom: BorderSide(color: Colors.grey.shade300, width: 1.5),
            ),
            children: [
              TableRow(
                children: headers.map<Widget>((c) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6.0,
                      vertical: 12.0,
                    ),
                    child: Text(
                      c.toString(),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                        color: Colors.black87,
                      ),
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
        ),
        // Scrollable Body Section
        Expanded(
          child: Scrollbar(
            controller: _verticalScrollController,
            thumbVisibility: true,
            child: SingleChildScrollView(
              controller: _verticalScrollController,
              scrollDirection: Axis.vertical,
              child: Table(
                columnWidths: columnWidths,
                border: borderStyle,
                children: filteredDataRows.map<TableRow>((r) {
                  return TableRow(
                    children: (r as List).map<Widget>((c) {
                      String displayVal = _formatValue(c);
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6.0,
                          vertical: 10.0,
                        ),
                        child: Text(
                          displayVal,
                          style: const TextStyle(fontSize: 16),
                          softWrap: true,
                          overflow: TextOverflow.ellipsis,
                          maxLines: 2,
                        ),
                      );
                    }).toList(),
                  );
                }).toList(),
              ),
            ),
          ),
        ),
      ],
    );

    if (finalTableWidth > screenWidth) {
      return Scrollbar(
        controller: _horizontalScrollController,
        thumbVisibility: true,
        child: SingleChildScrollView(
          controller: _horizontalScrollController,
          scrollDirection: Axis.horizontal,
          child: SizedBox(width: finalTableWidth, child: tableContent),
        ),
      );
    } else {
      return SizedBox(width: screenWidth, child: tableContent);
    }
  }

  String _formatValue(dynamic c) {
    if (c == null) return "";
    if (c is List) {
      if (c.isEmpty) return "";
      return _formatValue(c.first);
    }
    if (c is DateTime) return DateFormat('dd/MM/yy').format(c);
    if (c is int && c > 1000000000000) {
      return DateFormat(
        'dd/MM/yy',
      ).format(DateTime.fromMillisecondsSinceEpoch(c));
    }
    if (c is num) {
      if (c % 1 == 0) return c.toInt().toString();
      return c.toStringAsFixed(2);
    }
    final s = c.toString();
    final n = double.tryParse(s.replaceAll(',', ''));
    if (n != null) {
      if (n % 1 == 0) return n.toInt().toString();
      return n.toStringAsFixed(2);
    }
    return s;
  }

  Widget _buildSummaryFooter(List<dynamic> aoa) {
    final summarySchema = widget.report.summary;
    if (summarySchema.isEmpty || aoa.length < 2) return const SizedBox.shrink();

    // 1. Build a mapping of summary titles to their custom ribbonOrder from the raw schema
    final rawSummaryList = widget.report.reportSchema['summary'] as List<dynamic>? ?? [];
    final Map<String, int> ribbonOrderMap = {};
    for (var s in rawSummaryList) {
      if (s is Map && s.containsKey('title')) {
        final title = s['title'].toString();
        final order = s['ribbonOrder'] ?? s['ribbonIndex'];
        if (order is int) {
          ribbonOrderMap[title] = order;
        } else if (order is String) {
          ribbonOrderMap[title] = int.tryParse(order) ?? 999;
        }
      }
    }

    // 2. Sort the entries list by ribbonOrder, falling back to original order
    final sortedEntries = summarySchema.entries.toList()
      ..sort((a, b) {
        final orderA = ribbonOrderMap[a.key] ?? 999;
        final orderB = ribbonOrderMap[b.key] ?? 999;
        return orderA.compareTo(orderB);
      });

    final headers = aoa[0] as List<dynamic>;
    final List<Map<String, dynamic>> dataRows = [];
    for (int i = 1; i < aoa.length; i++) {
      final row = aoa[i] as List<dynamic>;
      final Map<String, dynamic> mapped = {};
      for (int h = 0; h < headers.length; h++) {
        mapped[headers[h].toString()] = row[h];
      }
      dataRows.add(mapped);
    }

    final children = sortedEntries.map((e) {
      final result = FormulaEngine.evaluate(
        e.value.toString(),
        dataRows,
        headers,
      );

      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SelectableText(
              e.key.toUpperCase(),
              style: TextStyle(
                color: Colors.indigo.shade900,
                fontSize: 11,
                fontWeight: FontWeight.bold,
                letterSpacing: 1.1,
              ),
            ),
            const SizedBox(height: 4),
            SelectableText(
              _formatValue(result),
              style: TextStyle(
                color: Colors.indigo.shade700,
                fontSize: 18,
                fontWeight: FontWeight.w900,
              ),
            ),
          ],
        ),
      );
    }).toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        final double maxWidth = constraints.maxWidth;
        // Conservative average item width (including horizontal padding)
        const double avgItemWidth = 140.0;
        final double singleRowWidth = children.length * avgItemWidth;
        final double twoRowWidth = ((children.length + 1) ~/ 2) * avgItemWidth;

        if (singleRowWidth <= maxWidth) {
          // Case A: Everything fits in a single row without scrolling (with fallback scroll if items are extra wide)
          return Container(
            padding: const EdgeInsets.symmetric(vertical: 12),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border(
                top: BorderSide(color: Colors.indigo.shade200, width: 1),
              ),
            ),
            child: SafeArea(
              bottom: true,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: maxWidth - 16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: children,
                  ),
                ),
              ),
            ),
          );
        } else if (twoRowWidth <= maxWidth) {
          // Case B: Fits in two rows without scrolling, space evenly to fit (with fallback scroll)
          final List<Widget> columns = [];
          for (int i = 0; i < children.length; i += 2) {
            final top = children[i];
            final bottom = (i + 1 < children.length) ? children[i + 1] : null;

            columns.add(
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  top,
                  if (bottom != null) ...[
                    const SizedBox(height: 12),
                    bottom,
                  ],
                ],
              ),
            );
          }

          return Container(
            padding: const EdgeInsets.symmetric(vertical: 12),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border(
                top: BorderSide(color: Colors.indigo.shade200, width: 1),
              ),
            ),
            child: SafeArea(
              bottom: true,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: maxWidth - 16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: columns,
                  ),
                ),
              ),
            ),
          );
        } else {
          // Case C: Exceeds space even in two rows, make scrollable
          final List<Widget> columns = [];
          for (int i = 0; i < children.length; i += 2) {
            final top = children[i];
            final bottom = (i + 1 < children.length) ? children[i + 1] : null;

            columns.add(
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  top,
                  if (bottom != null) ...[
                    const SizedBox(height: 12),
                    bottom,
                  ],
                ],
              ),
            );
          }

          return Container(
            padding: const EdgeInsets.symmetric(vertical: 12),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border(
                top: BorderSide(color: Colors.indigo.shade200, width: 1),
              ),
            ),
            child: SafeArea(
              bottom: true,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.start,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: columns,
                ),
              ),
            ),
          );
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final params = ReportParams(
      report: widget.report,
      agg: widget.agg,
      date: widget.selectedRange ?? widget.selectedDate,
      dbKey: widget.schemaTitle,
      forceRebuild: widget.forceRebuild,
    );
    final reportAsync = ref.watch(reportDataProvider(params));

    return reportAsync.when(
      loading: () => Scaffold(
        backgroundColor: Colors.white,
        appBar: AppBar(
          backgroundColor: Colors.white,
          elevation: 0,
          title: Text("Report: ${widget.report.key}"),
        ),
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(
                "Generating Excel Report...",
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                  color: Colors.blueGrey.shade700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                "Applying formula engine and templates",
                style: TextStyle(fontSize: 12, color: Colors.blueGrey.shade400),
              ),
            ],
          ),
        ),
      ),
      error: (err, stack) => Scaffold(
        backgroundColor: Colors.white,
        appBar: AppBar(
          backgroundColor: Colors.white,
          elevation: 0,
          title: Text("Report: ${widget.report.key}"),
        ),
        body: Center(
          child: SelectableText(
            "Error: $err",
            style: const TextStyle(color: Colors.red),
          ),
        ),
      ),
      data: (reportData) {
        final String? path = reportData['path'];
        final List<dynamic> aoa = reportData['aoa'] as List? ?? [];

        final hasData = aoa.isNotEmpty;

        return Scaffold(
          backgroundColor: Colors.white,
          appBar: _isAppBarCollapsed
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(32),
                  child: SafeArea(
                    child: Container(
                      height: 32,
                      color: Colors.grey.shade50,
                      alignment: Alignment.center,
                      child: InkWell(
                        onTap: () {
                          setState(() {
                            _isAppBarCollapsed = false;
                          });
                        },
                        child: const Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              "Expand Header Actions",
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.blue,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            SizedBox(width: 4),
                            Icon(
                              Icons.expand_more,
                              color: Colors.blue,
                              size: 16,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                )
              : AppBar(
                  backgroundColor: Colors.white,
                  elevation: 0,
                  leading: _isSearching
                      ? IconButton(
                          icon: const Icon(
                            Icons.keyboard_backspace,
                            color: Colors.blue,
                          ),
                          onPressed: () {
                            setState(() {
                              _isSearching = false;
                              _reportSearchQuery = '';
                              _reportSearchController.clear();
                            });
                          },
                        )
                      : null,
                  title: _isSearching
                      ? TextField(
                          controller: _reportSearchController,
                          autofocus: true,
                          style: const TextStyle(fontSize: 18),
                          decoration: const InputDecoration(
                            hintText: "Search in report...",
                            border: InputBorder.none,
                          ),
                          onChanged: (val) {
                            setState(() {
                              _reportSearchQuery = val;
                            });
                          },
                        )
                      : Text("Report: ${widget.report.key}"),
                  actions: _isSearching
                      ? [
                          if (_reportSearchQuery.isNotEmpty)
                            IconButton(
                              icon: const Icon(Icons.clear),
                              onPressed: () {
                                setState(() {
                                  _reportSearchQuery = '';
                                  _reportSearchController.clear();
                                });
                              },
                            ),
                        ]
                      : [
                          IconButton(
                            icon: const Icon(Icons.search, color: Colors.blue),
                            onPressed: () {
                              setState(() {
                                _isSearching = true;
                              });
                            },
                            tooltip: "Search in report",
                          ),
                          IconButton(
                            icon: const Icon(Icons.refresh, color: Colors.blue),
                            onPressed: () {
                              ref.invalidate(reportDataProvider(params));
                            },
                            tooltip: "Recalculate from Database",
                          ),
                          if (hasData)
                            TextButton.icon(
                              icon: const Icon(
                                Icons.open_in_new,
                                color: Colors.blue,
                              ),
                              label: const Text(
                                "OPEN",
                                style: TextStyle(
                                  color: Colors.blue,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              onPressed: () async {
                                await widget.agg.openReport(path);
                              },
                            ),
                          IconButton(
                            icon: const Icon(Icons.share),
                            onPressed: !hasData
                                ? null
                                : () => _share(path ?? ''),
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.expand_less,
                              color: Colors.blue,
                            ),
                            onPressed: () {
                              setState(() {
                                _isAppBarCollapsed = true;
                              });
                            },
                            tooltip: "Collapse Header Actions",
                          ),
                        ],
                ),
          bottomNavigationBar: _buildSummaryFooter(aoa),
          body: Column(
            children: [
              _isHeaderCollapsed
                  ? InkWell(
                      onTap: () {
                        setState(() {
                          _isHeaderCollapsed = false;
                        });
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        color: Colors.grey.shade50,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              widget.report.key.toLowerCase().contains('monthly')
                                  ? "Month: ${DateFormat('MMMM yyyy').format(widget.selectedDate)}"
                                  : "Date: ${DateFormat.yMd().format(widget.selectedDate)}${widget.selectedRange != null ? ' (Range: ${DateFormat.yMd().format(widget.selectedRange!.start)} - ${DateFormat.yMd().format(widget.selectedRange!.end)})' : ''}",
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.grey.shade700,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            const Row(
                              children: [
                                Text(
                                  "Expand Date Filter",
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.blue,
                                  ),
                                ),
                                SizedBox(width: 4),
                                Icon(
                                  Icons.expand_more,
                                  size: 16,
                                  color: Colors.blue,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    )
                  : Container(
                      padding: const EdgeInsets.all(12),
                      color: Colors.white,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                widget.report.key.toLowerCase().contains('monthly')
                                    ? "Month: ${DateFormat('MMMM yyyy').format(widget.selectedDate)}"
                                    : "Date: ${DateFormat.yMMMMd().format(widget.selectedDate)}",
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              if (widget.selectedRange != null)
                                Text(
                                  "Range: ${DateFormat.yMd().format(widget.selectedRange!.start)} - ${DateFormat.yMd().format(widget.selectedRange!.end)}",
                                  style: const TextStyle(fontSize: 12),
                                ),
                            ],
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.expand_less,
                              color: Colors.blue,
                            ),
                            onPressed: () {
                              setState(() {
                                _isHeaderCollapsed = true;
                              });
                            },
                            tooltip: "Collapse Date Filter",
                          ),
                        ],
                      ),
                    ),
              if (hasData)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12.0,
                    vertical: 8.0,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_reportSearchQuery.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4.0, left: 4.0),
                          child: Builder(
                            builder: (context) {
                              final dataRows = aoa.skip(1).toList();
                              final filteredCount = dataRows.where((row) {
                                final query = _reportSearchQuery.toLowerCase();
                                return row.any(
                                  (cell) => _formatValue(
                                    cell,
                                  ).toLowerCase().contains(query),
                                );
                              }).length;
                              return Text(
                                "Filtered: $filteredCount of ${dataRows.length} entries",
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.grey.shade600,
                                  fontStyle: FontStyle.italic,
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              const Divider(height: 1, color: Colors.black12),
              Expanded(
                child: !hasData
                    ? const Center(
                        child: Text(
                          "No records found for selected criteria",
                          style: TextStyle(color: Colors.grey),
                        ),
                      )
                    : _buildTable(aoa),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _AggregatorView extends ConsumerStatefulWidget {
  final AggregatorService agg;
  final String schemaTitle;
  final DateTime selectedDate;
  final DateTimeRange? selectedRange;
  final Function(DateTime, DateTimeRange?) onDateChanged;

  const _AggregatorView({
    required this.agg,
    required this.schemaTitle,
    required this.selectedDate,
    required this.selectedRange,
    required this.onDateChanged,
  });

  @override
  ConsumerState<_AggregatorView> createState() => _AggregatorViewState();
}

class _AggregatorViewState extends ConsumerState<_AggregatorView> {
  bool _consolidateAllDays = false;
  bool _forceRebuild = false;

  Future<void> _runMonthlyBatch(AggregatorReport monthlyReport) async {
    final jobId = "monthly_${DateTime.now().millisecondsSinceEpoch}";
    // Capture the notifier, navigator, and messenger before any async gap — safe
    // to call post-unmount because Riverpod Notifiers, NavigatorState (MaterialApp),
    // and ScaffoldMessengerState (root Scaffold) outlive any specific widget lifecycle.
    final taskNotifier = ref.read(monthlyReportTaskProvider.notifier);
    final navigatorState = Navigator.of(context);
    final messengerState = ScaffoldMessenger.of(context);

    taskNotifier.start(
      jobId,
      widget.schemaTitle,
      widget.selectedDate,
    );

    FeedbackToast.info(
      context,
      "Monthly report background generation started",
    );

    try {
      await IsolateWorker.runWithInactivityTimeout(
        () => widget.agg.generateMonthlyBatch(
          widget.selectedDate,
          force: true,
        ),
      );

      if (!taskNotifier.state.isGenerating) {
        // Cancelled by user via AppBar ✕ button
        return;
      }

      navigatorState.push(
        MaterialPageRoute(
          builder: (context) => AggregatorReportView(
            report: monthlyReport,
            agg: widget.agg,
            selectedDate: widget.selectedDate,
            selectedRange: widget.selectedRange,
            schemaTitle: widget.schemaTitle,
            forceRebuild: true,
          ),
        ),
      );

      FeedbackToast.successWithMessenger(
        messengerState,
        "Monthly Report & All Daily Sheets generated successfully!",
      );
    } catch (e) {
      FeedbackToast.errorWithMessenger(
        messengerState,
        "Batch Generation Failed: $e",
      );
    } finally {
      // Always stop the spinner — safe because taskNotifier was captured before
      // any async suspension point, so it does not require a live BuildContext.
      taskNotifier.stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final dailyReport = widget.agg.reports.firstWhere(
      (r) => r.key.toLowerCase().contains("daily"),
      orElse: () => widget.agg.reports.first,
    );
    final monthlyReport = widget.agg.reports.firstWhere(
      (r) => r.key.toLowerCase().contains("monthly"),
      orElse: () => widget.agg.reports.last,
    );

    return Scaffold(
      backgroundColor: Colors.white,
      body: Column(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(16.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    "Select Parameters",
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                  ),
                  const SizedBox(height: 16),
                  Card(
                    elevation: 0,
                    color: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: const BorderSide(color: Colors.black12),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(8.0),
                      child: Column(
                        children: [
                          ListTile(
                            leading: const Icon(Icons.calendar_today),
                            title: const Text("Report Date"),
                            subtitle: Text(
                              DateFormat.yMMMMd().format(widget.selectedDate),
                            ),
                            trailing: const Icon(Icons.edit),
                            onTap: () async {
                              final picked = await showDatePicker(
                                context: context,
                                initialDate: widget.selectedDate,
                                firstDate: DateTime(2000),
                                lastDate: DateTime(2100),
                              );
                              if (picked != null)
                                widget.onDateChanged(picked, null);
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      // Left Button: Generate Daily
                      ElevatedButton.icon(
                        icon: const Icon(Icons.today, size: 18),
                        label: const Text(
                          "GENERATE DAILY",
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF6B1524),
                          foregroundColor: Colors.white,
                          side: const BorderSide(
                            color: Color(0xFFE5C158),
                            width: 1.5,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 14,
                          ),
                        ),
                        onPressed: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => AggregatorReportView(
                                report: dailyReport,
                                agg: widget.agg,
                                selectedDate: widget.selectedDate,
                                selectedRange: widget.selectedRange,
                                schemaTitle: widget.schemaTitle,
                                forceRebuild: _forceRebuild,
                              ),
                            ),
                          );
                        },
                      ),
                      // Right side: Generate Monthly + Checkbox
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          ElevatedButton.icon(
                            icon: const Icon(Icons.calendar_month, size: 18),
                            label: const Text(
                              "GENERATE MONTHLY",
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                              ),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF6B1524),
                              foregroundColor: Colors.white,
                              side: const BorderSide(
                                color: Color(0xFFE5C158),
                                width: 1.5,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 14,
                              ),
                            ),
                            onPressed: () async {
                              if (_consolidateAllDays) {
                                await _runMonthlyBatch(monthlyReport);
                              } else {
                                if (!context.mounted) return;
                                Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (context) => AggregatorReportView(
                                      report: monthlyReport,
                                      agg: widget.agg,
                                      selectedDate: widget.selectedDate,
                                      selectedRange: widget.selectedRange,
                                      schemaTitle: widget.schemaTitle,
                                      forceRebuild: _forceRebuild,
                                    ),
                                  ),
                                );
                              }
                            },
                          ),
                          const SizedBox(height: 4),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Checkbox(
                                value: _consolidateAllDays,
                                activeColor: const Color(0xFF6B1524),
                                onChanged: (val) {
                                  setState(() {
                                    _consolidateAllDays = val ?? false;
                                  });
                                },
                              ),
                              const Text(
                                "Consolidate all daily reports",
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.black54,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // ── Force Rebuild row (shared by daily & monthly) ──
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Checkbox(
                        value: _forceRebuild,
                        activeColor: const Color(0xFF6B1524),
                        onChanged: (val) {
                          setState(() {
                            _forceRebuild = val ?? false;
                          });
                        },
                      ),
                      const Text(
                        "Force rebuild (ignore cache)",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.black54,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RichHeader extends StatefulWidget {
  final String title;
  final String subtitle;
  final VoidCallback onAdd;
  final VoidCallback onSearch;
  final VoidCallback onExport;
  final VoidCallback onImport;

  const _RichHeader({
    required this.title,
    required this.subtitle,
    required this.onAdd,
    required this.onSearch,
    required this.onExport,
    required this.onImport,
  });

  @override
  State<_RichHeader> createState() => _RichHeaderState();
}

class _RichHeaderState extends State<_RichHeader> {
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(8.0),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                flex: 2,
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(
                      0xFFFF8A80,
                    ), // Opaque deepOrangeAccent.shade100
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.black12),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16.0,
                      vertical: 12.0,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.title,
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                            color: Colors.black87,
                          ),
                        ),
                        Text(
                          widget.subtitle,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.black54,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Container(
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF3E0), // Opaque orange.shade50
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.black12),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4.0),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.add_circle_outline, size: 24),
                        onPressed: widget.onAdd,
                        tooltip: "Add Record",
                      ),
                      IconButton(
                        icon: const Icon(Icons.search, size: 24),
                        onPressed: widget.onSearch,
                        tooltip: "Search",
                      ),
                      IconButton(
                        icon: const Icon(Icons.download_outlined, size: 24),
                        onPressed: widget.onExport,
                        tooltip: "Export",
                      ),
                      IconButton(
                        icon: const Icon(Icons.upload_outlined, size: 24),
                        onPressed: widget.onImport,
                        tooltip: "Import",
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
