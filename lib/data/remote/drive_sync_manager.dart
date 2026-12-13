import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' hide Category;
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';

import '../../core/constants.dart';
import '../local/daos/category_dao.dart';
import '../local/daos/trip_dao.dart';
import '../local/daos/trip_expense_dao.dart';
import '../local/daos/transaction_dao.dart';
import '../local/database.dart';
import '../preferences/user_preferences.dart';

/// Result of a Drive sync/pull operation. Ported from `CloudSyncResult` in `DriveSyncManager.kt`.
sealed class CloudSyncResult {}

class CloudSyncSuccess extends CloudSyncResult {
  final int transactionCount;
  final int categoryCount;
  final bool isNewUser;

  CloudSyncSuccess({
    required this.transactionCount,
    required this.categoryCount,
    required this.isNewUser,
  });
}

class CloudSyncError extends CloudSyncResult {
  final String message;

  CloudSyncError(this.message);
}

/// Real Google Drive backup/restore of transactions, categories, trips, trip expenses, and
/// currency settings, scoped to the signed-in Google account's own Drive `appDataFolder` (a
/// private space only this app — and only that account — can see). Originally ported 1:1
/// from `DriveSyncManager.kt`, then extended at the user's request to also back up trips and
/// trip expenses — the original Kotlin app deliberately excluded those, but this app backs up
/// everything.
///
/// There is no Drive SDK for Dart, so this hand-rolls the same REST calls the original did
/// with `HttpURLConnection`: find/download/create/update a single JSON file. Sync is
/// last-write-wins in both directions — no merge/diff logic.
class DriveSyncManager {
  static const _backupFileName = 'expense_tracker_backup.json';
  static const _filesEndpoint = 'https://www.googleapis.com/drive/v3/files';
  static const _uploadEndpoint =
      'https://www.googleapis.com/upload/drive/v3/files';
  static const _maxTimestamp = 9223372036854775807;
  static const _requestTimeout = Duration(seconds: 20);

  final TransactionDao transactionDao;
  final CategoryDao categoryDao;
  final TripDao tripDao;
  final TripExpenseDao tripExpenseDao;
  final UserPreferences preferences;
  final Future<String?> Function(String userEmail) getAccessToken;
  final http.Client _client;

  DriveSyncManager({
    required this.transactionDao,
    required this.categoryDao,
    required this.tripDao,
    required this.tripExpenseDao,
    required this.preferences,
    required this.getAccessToken,
    http.Client? client,
  }) : _client = client ?? http.Client(),
       _autoSyncPaused = !preferences.isLoggedIn;

  String? lastPushError;
  Timer? _debounceTimer;
  bool _autoSyncPaused;
  Future<void> _operationQueue = Future<void>.value();

  // Uploads, restores, and account changes must not overlap.
  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _operationQueue.then((_) => operation());
    _operationQueue = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> pauseAutoSync({bool uploadPendingChanges = false}) async {
    final pending = _debounceTimer?.isActive ?? false;
    _autoSyncPaused = true;
    disposeDebounce();
    await _operationQueue;
    if (uploadPendingChanges && pending) {
      await pushUserData(preferences.userEmail);
    }
  }

  void resumeAutoSync() {
    _autoSyncPaused = !preferences.isLoggedIn;
  }

  Future<CloudSyncResult> pullUserData(String userEmail) =>
      _serialized(() => _pullUserData(userEmail.toLowerCase().trim()));

  Future<CloudSyncResult> _pullUserData(String userEmail) async {
    try {
      final token = await _requireToken(userEmail);
      final fileId = await _findBackupFileId(token);
      if (fileId == null) {
        // Keep this account's offline records if it has no cloud backup yet.
        // A genuinely different account starts with its own clean database.
        final previousOwner = preferences.userEmail.toLowerCase().trim();
        if (previousOwner.isNotEmpty && previousOwner != userEmail) {
          await _replaceLocalData([], [], [], []);
          preferences.currencySymbol = AppConstants.defaultCurrencySymbol;
          preferences.currencyCode = AppConstants.defaultCurrencyCode;
        } else {
          await _seedDefaultCategoriesIfEmpty();
        }
        preferences.lastSyncTimestamp = 0;
        return CloudSyncSuccess(
          transactionCount: (await transactionDao.getAllTransactions()).length,
          categoryCount: await categoryDao.getCount(),
          isNewUser: true,
        );
      }

      final map = jsonDecode(
        await _downloadFile(token, fileId),
      ) as Map<String, dynamic>;
      final backupEmail = (map['userEmail'] as String?)?.toLowerCase().trim();
      if (backupEmail != null && backupEmail != userEmail) {
        throw const FormatException(
          'Backup belongs to a different Google account',
        );
      }

      // Fully decode every table and preference before touching the live database.
      final transactions = _rows(
        map,
        'transactions',
        required: true,
      ).map((row) => Transaction.fromJson(row).toCompanion(false)).toList();
      final categories = _rows(
        map,
        'categories',
        required: true,
      ).map((row) => Category.fromJson(row).toCompanion(false)).toList();
      final trips = _rows(
        map,
        'trips',
      ).map((row) => Trip.fromJson(row).toCompanion(false)).toList();
      final expenses = _rows(
        map,
        'tripExpenses',
      ).map((row) => TripExpense.fromJson(row).toCompanion(false)).toList();
      final backupVersion = map['backupVersion'] ?? 1;
      if (backupVersion != 1 && backupVersion != 2 && backupVersion != 3) {
        throw const FormatException('Unsupported backup version');
      }
      final hasSavings =
          backupVersion != 1 ||
          map.containsKey('savingsGoals') ||
          map.containsKey('savingsContributions');
      final goals = _rows(
        map,
        'savingsGoals',
        required: hasSavings,
      ).map(SavingsGoal.fromJson).toList();
      final contributions = _rows(
        map,
        'savingsContributions',
        required: hasSavings,
      ).map(SavingsContribution.fromJson).toList();
      _validateSavings(goals, contributions, transactions);
      final symbol = map['currencySymbol'] as String?;
      final code = map['currencyCode'] as String?;
      final currencies = AppConstants.availableCurrencies
          .where(
            (option) =>
                code != null ? option.code == code : option.symbol == symbol,
          )
          .toList();
      final currency = currencies.isEmpty
          ? AppConstants.availableCurrencies.first
          : currencies.first;

      await _replaceLocalData(
        transactions,
        categories,
        trips,
        expenses,
        goals: goals.map((goal) => goal.toCompanion(false)).toList(),
        contributions: contributions
            .map((entry) => entry.toCompanion(false))
            .toList(),
      );
      preferences.currencySymbol = currency.symbol;
      preferences.currencyCode = currency.code;
      preferences.lastSyncTimestamp = DateTime.now().millisecondsSinceEpoch;
      return CloudSyncSuccess(
        transactionCount: transactions.length,
        categoryCount: await categoryDao.getCount(),
        isNewUser: false,
      );
    } catch (error, stackTrace) {
      debugPrint('DriveSyncManager.pullUserData failed: $error\n$stackTrace');
      return CloudSyncError(error.toString());
    }
  }

  List<Map<String, dynamic>> _rows(
    Map<String, dynamic> map,
    String key, {
    bool required = false,
  }) {
    if (!required && !map.containsKey(key)) return const [];
    final rows = map[key];
    if (rows is! List) throw FormatException('Invalid backup table: $key');
    return rows.map((row) => Map<String, dynamic>.from(row as Map)).toList();
  }

  Future<void> _replaceLocalData(
    List<TransactionsCompanion> transactions,
    List<CategoriesCompanion> categories,
    List<TripsCompanion> trips,
    List<TripExpensesCompanion> expenses, {
    List<SavingsGoalsCompanion> goals = const [],
    List<SavingsContributionsCompanion> contributions = const [],
  }) {
    return transactionDao.db.transaction(() async {
      final db = transactionDao.db;
      await db.delete(db.savingsContributions).go();
      await db.delete(db.savingsGoals).go();
      await tripExpenseDao.deleteAllExpenses();
      await transactionDao.deleteAllTransactions();
      await tripDao.deleteAllTrips();
      await categoryDao.deleteAllCategories();
      await categoryDao.insertAll(categories);
      await _seedDefaultCategoriesIfEmpty();
      await tripDao.insertAll(trips);
      await transactionDao.insertAll(transactions);
      await tripExpenseDao.insertAll(expenses);
      await db.batch((batch) {
        batch.insertAll(db.savingsGoals, goals);
        batch.insertAll(db.savingsContributions, contributions);
      });
    });
  }

  void _validateSavings(
    List<SavingsGoal> goals,
    List<SavingsContribution> contributions,
    List<TransactionsCompanion> transactions,
  ) {
    final ids = <int>{};
    for (final goal in goals) {
      if (goal.id <= 0 ||
          !ids.add(goal.id) ||
          goal.name.trim().isEmpty ||
          goal.name.length > 100 ||
          goal.targetMinor <= 0 ||
          goal.targetMinor > 99999999999999) {
        throw const FormatException('Invalid savings goal in backup');
      }
    }
    final contributionIds = <int>{};
    final balances = <int, int>{};
    for (final entry in contributions) {
      if (entry.id <= 0 ||
          !contributionIds.add(entry.id) ||
          !ids.contains(entry.goalId) ||
          entry.amountMinor == 0 ||
          entry.amountMinor.abs() > 99999999999999 ||
          entry.note.length > 200) {
        throw const FormatException('Invalid savings contribution in backup');
      }
      balances.update(
        entry.goalId,
        (value) => value + entry.amountMinor,
        ifAbsent: () => entry.amountMinor,
      );
    }
    for (final transaction in transactions) {
      final goalId = transaction.savingsGoalId.value;
      if (goalId == null) continue;
      final amount = transaction.amount.value;
      if (!ids.contains(goalId) ||
          !amount.isFinite ||
          amount <= 0 ||
          amount > 999999999999.99 ||
          (amount * 100 - (amount * 100).round()).abs() > 0.001) {
        throw const FormatException('Invalid savings goal link in backup');
      }
      if (!transaction.isRecurring.value || transaction.isPaid.value) {
        balances.update(
          goalId,
          (balance) => balance + (amount * 100).round(),
          ifAbsent: () => (amount * 100).round(),
        );
      }
    }
    if (balances.values.any((balance) => balance < 0)) {
      throw const FormatException('Invalid savings balance in backup');
    }
  }

  void scheduleDebouncedPush(
    String userEmail, {
    Duration delay = const Duration(seconds: 3),
  }) {
    if (_autoSyncPaused ||
        !preferences.isLoggedIn ||
        userEmail.toLowerCase().trim() !=
            preferences.userEmail.toLowerCase().trim()) {
      return;
    }
    _debounceTimer?.cancel();
    _debounceTimer = Timer(delay, () {
      _debounceTimer = null;
      if (!_autoSyncPaused) unawaited(pushUserData(userEmail));
    });
  }

  void disposeDebounce() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
  }

  void dispose() {
    _autoSyncPaused = true;
    disposeDebounce();
    _client.close();
  }

  Future<bool> pushUserData(String userEmail) =>
      _serialized(() => _pushUserData(userEmail.toLowerCase().trim()));

  Future<bool> _pushUserData(String userEmail) async {
    try {
      if (!preferences.isLoggedIn ||
          userEmail.isEmpty ||
          preferences.userEmail.toLowerCase().trim() != userEmail) {
        throw StateError(
          'Sign in to this Google account before backing up its data',
        );
      }
      final token = await _requireToken(userEmail);
      final backupTimestamp = DateTime.now().millisecondsSinceEpoch;
      final payload = await transactionDao.db.transaction(
        () async => {
          'backupVersion': 3,
          'userEmail': userEmail,
          'backupTimestamp': backupTimestamp,
          'currencySymbol': preferences.currencySymbol,
          'currencyCode': preferences.currencyCode,
          'transactions': (await transactionDao.getAllTransactions())
              .map((t) => t.toJson())
              .toList(),
          'categories': (await categoryDao.getAllCategoriesSync())
              .map((c) => c.toJson())
              .toList(),
          'trips': (await tripDao.getAllTripsSync())
              .map((t) => t.toJson())
              .toList(),
          'tripExpenses': (await tripExpenseDao.getAllExpensesSync())
              .map((e) => e.toJson())
              .toList(),
          'savingsGoals':
              (await transactionDao.db
                      .select(transactionDao.db.savingsGoals)
                      .get())
                  .map((goal) => goal.toJson())
                  .toList(),
          'savingsContributions':
              (await transactionDao.db
                      .select(transactionDao.db.savingsContributions)
                      .get())
                  .map((entry) => entry.toJson())
                  .toList(),
        },
      );
      final json = jsonEncode(payload);
      final fileId = await _findBackupFileId(token);
      if (fileId == null) {
        await _createFile(token, json);
      } else {
        await _updateFile(token, fileId, json);
      }
      preferences.lastSyncTimestamp = backupTimestamp;
      lastPushError = null;
      return true;
    } catch (error, stackTrace) {
      lastPushError = error.toString();
      debugPrint('DriveSyncManager.pushUserData failed: $error\n$stackTrace');
      return false;
    }
  }

  Future<CloudSyncResult> syncNow(String userEmail) async {
    if (await pushUserData(userEmail)) {
      return CloudSyncSuccess(
        transactionCount: (await transactionDao.getTransactionsBetweenSync(
          0,
          _maxTimestamp,
        )).length,
        categoryCount: await categoryDao.getCount(),
        isNewUser: false,
      );
    }
    return CloudSyncError(lastPushError ?? 'Could not sync with Google Drive');
  }

  Future<void> _seedDefaultCategoriesIfEmpty() async {
    if (await categoryDao.getCount() != 0) return;
    await categoryDao.insertAll(
      DefaultCategories.all
          .map(
            (c) => CategoriesCompanion.insert(
              name: c.name,
              iconName: Value(c.iconName),
              colorHex: Value(c.colorHex),
              type: Value(c.type.storageName),
            ),
          )
          .toList(),
    );
  }

  String getLastSyncTimeFormatted() {
    final timestamp = preferences.lastSyncTimestamp;
    if (timestamp <= 0) return 'Never';
    return DateFormat("MMM dd, yyyy 'at' hh:mm a")
        .format(DateTime.fromMillisecondsSinceEpoch(timestamp));
  }

  Future<String> _requireToken(String userEmail) async {
    final token = await getAccessToken(userEmail);
    if (token == null || token.isEmpty) {
      throw Exception(
        'Not signed in to Google — please sign in again to grant Drive access.',
      );
    }
    return token;
  }

  Future<String?> _findBackupFileId(String token) async {
    final query = Uri.encodeQueryComponent(
      "name='$_backupFileName' and trashed=false",
    );
    final url = Uri.parse(
      '$_filesEndpoint?spaces=appDataFolder&q=$query&fields=files(id)',
    );
    final response = await _client
        .get(url, headers: {'Authorization': 'Bearer $token'})
        .timeout(_requestTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Drive backup lookup failed: HTTP ${response.statusCode}',
      );
    }
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    final files = body['files'];
    if (files is! List) {
      throw const FormatException('Invalid Drive file listing');
    }
    if (files.isEmpty) return null;
    final id = (files.first as Map<String, dynamic>)['id'];
    if (id is! String || id.isEmpty) {
      throw const FormatException('Invalid Drive backup ID');
    }
    return id;
  }

  Future<String> _downloadFile(String token, String fileId) async {
    final url = Uri.parse('$_filesEndpoint/$fileId?alt=media');
    final response = await _client
        .get(url, headers: {'Authorization': 'Bearer $token'})
        .timeout(_requestTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Drive download failed: HTTP ${response.statusCode} ${response.body}',
      );
    }
    return response.body;
  }

  Future<String> _createFile(String token, String jsonContent) async {
    final boundary =
        'expense_tracker_boundary_${DateTime.now().millisecondsSinceEpoch}';
    final metadata = jsonEncode({
      'name': _backupFileName,
      'parents': ['appDataFolder'],
    });

    final body = StringBuffer()
      ..write('--$boundary\r\n')
      ..write('Content-Type: application/json; charset=UTF-8\r\n\r\n')
      ..write(metadata)
      ..write('\r\n--$boundary\r\n')
      ..write('Content-Type: application/json\r\n\r\n')
      ..write(jsonContent)
      ..write('\r\n--$boundary--');

    final url = Uri.parse('$_uploadEndpoint?uploadType=multipart&fields=id');
    final response = await _client
        .post(
          url,
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'multipart/related; boundary=$boundary',
          },
          body: utf8.encode(body.toString()),
        )
        .timeout(_requestTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Drive create failed: HTTP ${response.statusCode} ${response.body}',
      );
    }
    return (jsonDecode(response.body) as Map<String, dynamic>)['id'] as String;
  }

  Future<void> _updateFile(
    String token,
    String fileId,
    String jsonContent,
  ) async {
    // Plain http POST rejects an actual PATCH verb reliably on some setups, so use the
    // override header Drive's API documents for this case — matches the original's approach.
    final url = Uri.parse('$_uploadEndpoint/$fileId?uploadType=media');
    final response = await _client
        .post(
          url,
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
            'X-HTTP-Method-Override': 'PATCH',
          },
          body: utf8.encode(jsonContent),
        )
        .timeout(_requestTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Drive update failed: HTTP ${response.statusCode} ${response.body}',
      );
    }
  }
}
