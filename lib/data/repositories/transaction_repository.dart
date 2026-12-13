import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' hide Category;
import 'package:intl/intl.dart';

import '../../core/constants.dart';
import '../local/daos/transaction_dao.dart';
import '../local/database.dart';
import '../local/savings_balances.dart';
import '../models.dart';
import '../preferences/user_preferences.dart';
import '../remote/drive_sync_manager.dart';

enum RecurringUpdateScope { thisMonthOnly, thisAndFutureMonths }

enum RecurringDeleteScope { thisMonthOnly, thisAndFutureMonths, allMonths }

/// Mediates access to transactions, seamless recurring adjustments, per-month
/// deletion/override scopes, and automated Google Drive syncing.
/// Ported 1:1 from `TransactionRepository.kt`.
///
/// DESIGN: When a recurring transaction is created, concrete rows are inserted for the
/// current month + 24 future months. Each row has its own unique id and shares the same
/// `recurringSeriesId`. This makes per-month editing and deletion trivial.
class TransactionRepository {
  final TransactionDao _dao;
  final UserPreferences _preferences;
  final DriveSyncManager _syncManager;

  TransactionRepository(this._dao, this._preferences, this._syncManager);

  Stream<List<Transaction>> watchAllTransactions() =>
      _dao.watchAllTransactions();

  Stream<List<Transaction>> watchRecentTransactions({int limit = 10}) =>
      _dao.watchRecentTransactions(limit);

  Stream<List<Transaction>> watchTransactionsBetween(
    int startDate,
    int endDate,
  ) => _dao.watchTransactionsBetween(startDate, endDate);

  Future<List<Transaction>> getTransactionsBetweenSync(
    int startDate,
    int endDate,
  ) => _dao.getTransactionsBetweenSync(startDate, endDate);

  Stream<List<Transaction>> watchRecurringTransactions() =>
      _dao.watchRecurringTransactions();

  Stream<List<Transaction>> searchTransactions(String query) =>
      _dao.searchTransactions(query);

  /// Inserts a transaction. If marked as recurring, creates concrete rows for the next
  /// 24 months (each with its own id, sharing `recurringSeriesId`).
  Future<int> insertTransaction(TransactionsCompanion transaction) async {
    // Publish one database change only after every occurrence has been saved.
    final insertedId = await _dao.db.transaction(() async {
      await _validateGoalLink(transaction);
      final id = await _dao.insertTransaction(transaction);
      if (transaction.isRecurring.present && transaction.isRecurring.value) {
        await _dao.updateTransaction(
          TransactionsCompanion(
            id: Value(id),
            recurringSeriesId: Value(id),
            effectiveFromTimestamp: transaction.timestamp,
          ),
        );
        // Read SQLite's defaults instead of accessing absent companion values.
        final master = (await _dao.getTransactionById(id))!;
        await _dao.insertAll(_buildFutureRecurringEntries(master, id));
      }
      return id;
    });
    _pushToGoogleCloud();
    return insertedId;
  }

  /// Generates the next 24 months of concrete recurring rows from [origin], clamping the
  /// day-of-month for shorter months (e.g. Jan 31 -> Feb 28/29).
  List<TransactionsCompanion> _buildFutureRecurringEntries(
    Transaction origin,
    int seriesId,
  ) {
    final originDate = DateTime.fromMillisecondsSinceEpoch(origin.timestamp);
    final originalDay = originDate.day;

    final futureList = <TransactionsCompanion>[];
    for (var i = 1; i <= 24; i++) {
      // Compute a fresh target month/year each time to avoid cumulative drift.
      final targetMonthIndex = originDate.month - 1 + i; // 0-based
      final targetYear = originDate.year + targetMonthIndex ~/ 12;
      final targetMonth = targetMonthIndex % 12 + 1;
      final maxDays = DateTime(targetYear, targetMonth + 1, 0).day;
      final clampedDay = originalDay < maxDays ? originalDay : maxDays;
      final futureDate = DateTime(
        targetYear,
        targetMonth,
        clampedDay,
        originDate.hour,
        originDate.minute,
        originDate.second,
        originDate.millisecond,
      );
      final futureTimestamp = futureDate.millisecondsSinceEpoch;

      futureList.add(
        TransactionsCompanion.insert(
          title: origin.title,
          amount: origin.amount,
          type: origin.type,
          category: origin.category,
          timestamp: futureTimestamp,
          notes: Value(origin.notes),
          isRecurring: const Value(true),
          recurringInterval: Value(origin.recurringInterval),
          isRecurringActive: Value(origin.isRecurringActive),
          lastProcessedDate: futureTimestamp,
          recurringSeriesId: Value(seriesId),
          effectiveFromTimestamp: futureTimestamp,
          paymentMethod: Value(origin.paymentMethod),
          tripId: Value(origin.tripId),
          savingsGoalId: Value(origin.savingsGoalId),
        ),
      );
    }
    return futureList;
  }

  /// - [RecurringUpdateScope.thisMonthOnly]: updates only this specific month's row.
  /// - [RecurringUpdateScope.thisAndFutureMonths]: bulk SQL UPDATE on all rows in the series
  ///   from this month onward. No new rows are created — existing rows are updated in place.
  Future<void> updateRecurringTransaction(
    TransactionsCompanion transaction,
    RecurringUpdateScope scope,
  ) async {
    await _dao.db.transaction(() async {
      await _validateGoalLink(transaction);
      final existing = await _dao.getTransactionById(transaction.id.value);
      if (existing == null) throw StateError('Transaction no longer exists');
      final seriesId = existing.recurringSeriesId;

      if (seriesId == 0) {
        await _establishRecurringSeries(transaction);
      } else if (scope == RecurringUpdateScope.thisMonthOnly) {
        await _dao.updateTransaction(transaction);
      } else {
        // The scope starts at the original month, even when the user moves the date.
        final originalDate = DateTime.fromMillisecondsSinceEpoch(
          existing.timestamp,
        );
        final cutoff = DateTime(
          originalDate.year,
          originalDate.month,
        ).millisecondsSinceEpoch;
        final editedDate = DateTime.fromMillisecondsSinceEpoch(
          transaction.timestamp.value,
        );

        if (existing.timestamp == transaction.timestamp.value) {
          await _dao.updateSeriesFromTimestamp(
            seriesId: seriesId,
            fromTimestamp: cutoff,
            amount: transaction.amount.value,
            title: transaction.title.value,
            type: transaction.type.value,
            category: transaction.category.value,
            notes: transaction.notes.value,
            paymentMethod: transaction.paymentMethod.value,
            tripId: transaction.tripId.value,
            savingsGoalId: transaction.savingsGoalId,
          );
        } else {
          final rows = await _dao.getSeriesFromTimestamp(seriesId, cutoff);
          await _dao.updateAll(
            rows.map((row) {
              final rowDate = DateTime.fromMillisecondsSinceEpoch(
                row.timestamp,
              );
              final offset =
                  (rowDate.year - originalDate.year) * 12 +
                  rowDate.month -
                  originalDate.month;
              final month = DateTime(
                editedDate.year,
                editedDate.month + offset,
              );
              final maxDay = DateTime(month.year, month.month + 1, 0).day;
              final date = DateTime(
                month.year,
                month.month,
                editedDate.day.clamp(1, maxDay),
                editedDate.hour,
                editedDate.minute,
                editedDate.second,
                editedDate.millisecond,
              ).millisecondsSinceEpoch;
              return TransactionsCompanion(
                id: Value(row.id),
                title: transaction.title,
                amount: transaction.amount,
                type: transaction.type,
                category: transaction.category,
                notes: transaction.notes,
                paymentMethod: transaction.paymentMethod,
                tripId: transaction.tripId,
                savingsGoalId: transaction.savingsGoalId,
                timestamp: Value(date),
                effectiveFromTimestamp: Value(date),
                lastProcessedDate: Value(date),
              );
            }).toList(),
          );
        }
      }
      await ensureSavingsBalances(_dao.db);
    });
    _pushToGoogleCloud();
  }

  Future<void> _establishRecurringSeries(
    TransactionsCompanion transaction,
  ) async {
    final seriesId = transaction.id.value;
    await _dao.updateTransaction(
      transaction.copyWith(
        recurringSeriesId: Value(seriesId),
        isRecurringActive: const Value(true),
        effectiveFromTimestamp: transaction.timestamp,
      ),
    );
    final master = (await _dao.getTransactionById(seriesId))!;
    await _dao.insertAll(_buildFutureRecurringEntries(master, seriesId));
  }

  Future<void> updateTransaction(TransactionsCompanion transaction) async {
    if (transaction.isRecurring.present && transaction.isRecurring.value) {
      await updateRecurringTransaction(
        transaction,
        RecurringUpdateScope.thisAndFutureMonths,
      );
    } else {
      await _changeWithSavings(() async {
        await _validateGoalLink(transaction);
        await _dao.updateTransaction(transaction);
      });
      _pushToGoogleCloud();
    }
  }

  /// - [RecurringDeleteScope.thisMonthOnly]: deletes only this specific month's entry.
  /// - [RecurringDeleteScope.thisAndFutureMonths]: deletes from this month onward.
  /// - [RecurringDeleteScope.allMonths]: deletes all entries in the entire series.
  Future<void> deleteTransaction(
    Transaction transaction, {
    RecurringDeleteScope scope = RecurringDeleteScope.thisMonthOnly,
  }) async {
    await _changeWithSavings(() async {
      if (!transaction.isRecurring ||
          scope == RecurringDeleteScope.thisMonthOnly) {
        await _dao.deleteTransactionById(transaction.id);
      } else {
        final seriesId = transaction.recurringSeriesId != 0
            ? transaction.recurringSeriesId
            : transaction.id;
        if (scope == RecurringDeleteScope.thisAndFutureMonths) {
          final txnDate = DateTime.fromMillisecondsSinceEpoch(
            transaction.timestamp,
          );
          final startOfMonth = DateTime(
            txnDate.year,
            txnDate.month,
            1,
          ).millisecondsSinceEpoch;
          await _dao.deleteSeriesFromTimestamp(seriesId, startOfMonth);
        } else {
          await _dao.deleteRecurringSeries(seriesId);
        }
      }
    });
    _pushToGoogleCloud();
  }

  Future<void> deleteTransactionById(int id) async {
    await _changeWithSavings(() => _dao.deleteTransactionById(id));
    _pushToGoogleCloud();
  }

  Future<void> deleteAllTransactions() async {
    await _changeWithSavings(_dao.deleteAllTransactions);
    _pushToGoogleCloud();
  }

  Future<void> updateRecurringActiveState(int id, bool isActive) async {
    final txn = await _dao.getTransactionById(id);
    final seriesId = (txn != null && txn.recurringSeriesId != 0)
        ? txn.recurringSeriesId
        : id;
    await _dao.updateRecurringActiveState(seriesId, isActive);
    _pushToGoogleCloud();
  }

  Future<void> setPaidStatus(int transactionId, bool isPaid) async {
    await _changeWithSavings(() => _dao.updateIsPaid(transactionId, isPaid));
    _pushToGoogleCloud();
  }

  void _pushToGoogleCloud() {
    final email = _preferences.userEmail;
    if (_preferences.isLoggedIn && email.trim().isNotEmpty) {
      debugPrint(
        'TransactionRepository: scheduling debounced auto-push for $email',
      );
      _syncManager.scheduleDebouncedPush(email);
    } else {
      debugPrint(
        'TransactionRepository: skipping auto-push, no signed-in email in preferences',
      );
    }
  }

  Future<void> _changeWithSavings(Future<void> Function() change) =>
      _dao.db.transaction(() async {
        await change();
        await ensureSavingsBalances(_dao.db);
      });

  Future<void> _validateGoalLink(TransactionsCompanion transaction) async {
    final existing = transaction.id.present
        ? await _dao.getTransactionById(transaction.id.value)
        : null;
    final goalId = transaction.savingsGoalId.present
        ? transaction.savingsGoalId.value
        : existing?.savingsGoalId;
    if (goalId == null) return;
    final goal = await (_dao.db.select(
      _dao.db.savingsGoals,
    )..where((row) => row.id.equals(goalId))).getSingleOrNull();
    if (goal == null) {
      throw StateError(
        'The selected savings goal no longer exists. Please choose another goal.',
      );
    }
    final amount = transaction.amount.present
        ? transaction.amount.value
        : existing?.amount;
    if (amount == null ||
        !amount.isFinite ||
        amount <= 0 ||
        amount > 999999999999.99 ||
        (amount * 100 - (amount * 100).round()).abs() > 0.001) {
      throw ArgumentError(
        'Goal savings need a positive amount with up to 2 decimals.',
      );
    }
  }

  Future<int> processRecurringTransactions() async {
    _preferences.lastRecurringSync = DateTime.now().millisecondsSinceEpoch;
    return 0;
  }

  Stream<MonthlySummary> watchMonthlySummary(int startDate, int endDate) {
    return watchTransactionsBetween(startDate, endDate).map((transactions) {
      var income = 0.0, expense = 0.0;
      for (final txn in transactions) {
        if (txn.type == TransactionType.income.storageName) {
          income += txn.amount;
        } else {
          expense += txn.amount;
        }
      }
      return MonthlySummary(
        totalIncome: income,
        totalExpense: expense,
        balance: income - expense,
      );
    });
  }

  Stream<List<CategorySummary>> watchCategoryBreakdown(
    int startDate,
    int endDate,
  ) {
    return watchTransactionsBetween(startDate, endDate).map(
      (transactions) => _breakdownByCategory(
        transactions
            .where((t) => t.type == TransactionType.expense.storageName)
            .toList(),
      ),
    );
  }

  /// Sum of every transaction tagged to a trip's savings goal, across all months — past,
  /// current, and future allocations you've explicitly tagged all count toward the goal.
  Stream<double> watchSavingsForTrip(int tripId) =>
      _dao.watchTotalTaggedToTrip(tripId);

  Stream<List<CategorySummary>> watchPaymentMethodBreakdown(
    int startDate,
    int endDate,
  ) {
    return watchTransactionsBetween(startDate, endDate).map((transactions) {
      final expenseTxns = transactions
          .where((t) => t.type == TransactionType.expense.storageName)
          .toList();
      final totalExpense = expenseTxns.fold<double>(
        0,
        (sum, t) => sum + t.amount,
      );
      if (totalExpense <= 0) return <CategorySummary>[];

      final grouped = <String, List<Transaction>>{};
      for (final t in expenseTxns) {
        grouped.putIfAbsent(t.paymentMethod, () => []).add(t);
      }

      final result = grouped.entries.map((entry) {
        final amount = entry.value.fold<double>(0, (sum, t) => sum + t.amount);
        return CategorySummary(
          categoryName: entry.key,
          totalAmount: amount,
          percentage: (amount / totalExpense) * 100,
          colorHex: PaymentMethod.colorFor(entry.key),
          transactionCount: entry.value.length,
        );
      }).toList();
      result.sort((a, b) => b.totalAmount.compareTo(a.totalAmount));
      return result;
    });
  }

  /// Category breakdown restricted to a single payment method's expenses — the "drill-down" view.
  Future<List<CategorySummary>> getCategoryBreakdownForPaymentMethod(
    int startDate,
    int endDate,
    String paymentMethod,
  ) async {
    final transactions = await getTransactionsBetweenSync(startDate, endDate);
    final expenseTxns = transactions
        .where(
          (t) =>
              t.type == TransactionType.expense.storageName &&
              t.paymentMethod == paymentMethod,
        )
        .toList();
    return _breakdownByCategory(expenseTxns);
  }

  List<CategorySummary> _breakdownByCategory(List<Transaction> expenseTxns) {
    final totalExpense = expenseTxns.fold<double>(
      0,
      (sum, t) => sum + t.amount,
    );
    if (totalExpense <= 0) return [];

    final grouped = <String, List<Transaction>>{};
    for (final t in expenseTxns) {
      grouped.putIfAbsent(t.category, () => []).add(t);
    }

    final result = grouped.entries.map((entry) {
      final amount = entry.value.fold<double>(0, (sum, t) => sum + t.amount);
      final categoryObj = findDefaultCategoryByName(entry.key);
      return CategorySummary(
        categoryName: entry.key,
        totalAmount: amount,
        percentage: (amount / totalExpense) * 100,
        colorHex: categoryObj.colorHex,
        transactionCount: entry.value.length,
      );
    }).toList();
    result.sort((a, b) => b.totalAmount.compareTo(a.totalAmount));
    return result;
  }

  /// Fiscal year runs April 1 through March 31 and updates with the database.
  Stream<FiscalYearSummary> watchFiscalYearSummary(int startYear) {
    final startMillis = DateTime(startYear, 4, 1).millisecondsSinceEpoch;
    final endMillis = DateTime(
      startYear + 1,
      4,
      1,
    ).subtract(const Duration(milliseconds: 1)).millisecondsSinceEpoch;
    return watchTransactionsBetween(startMillis, endMillis).map((txns) {
      var income = 0.0;
      var expense = 0.0;
      for (final txn in txns) {
        if (txn.type == TransactionType.income.storageName) {
          income += txn.amount;
        } else {
          expense += txn.amount;
        }
      }
      final savings = income - expense;
      return FiscalYearSummary(
        fiscalYearLabel: 'FY $startYear–${startYear + 1}',
        totalIncome: income,
        totalExpense: expense,
        netSavings: savings,
        savingsRatePercentage: income > 0
            ? ((savings / income) * 100).clamp(0.0, 100.0)
            : 0.0,
        startTimestamp: startMillis,
        endTimestamp: endMillis,
      );
    });
  }

  Future<FiscalYearSummary> getFiscalYearSummary(int startYear) =>
      watchFiscalYearSummary(startYear).first;

  Stream<List<MonthlyTrend>> watchMonthlyTrends({
    int monthsBack = 6,
    DateTime? end,
  }) {
    final endDate = end ?? DateTime.now();
    if (monthsBack < 1) return Stream.value(const []);
    final firstMonth = DateTime(endDate.year, endDate.month - monthsBack + 1);
    final rangeEnd = DateTime(
      endDate.year,
      endDate.month + 1,
    ).subtract(const Duration(milliseconds: 1));
    final monthFormat = DateFormat('MMM');
    return watchTransactionsBetween(
      firstMonth.millisecondsSinceEpoch,
      rangeEnd.millisecondsSinceEpoch,
    ).map((txns) {
      final incomes = <int, double>{};
      final expenses = <int, double>{};
      for (final txn in txns) {
        final date = DateTime.fromMillisecondsSinceEpoch(txn.timestamp);
        final key = date.year * 12 + date.month;
        final totals = txn.type == TransactionType.income.storageName
            ? incomes
            : expenses;
        totals[key] = (totals[key] ?? 0) + txn.amount;
      }
      return List.generate(monthsBack, (index) {
        final month = DateTime(firstMonth.year, firstMonth.month + index);
        final key = month.year * 12 + month.month;
        return MonthlyTrend(
          monthLabel: monthFormat.format(month),
          totalIncome: incomes[key] ?? 0,
          totalExpense: expenses[key] ?? 0,
          timestamp: month.millisecondsSinceEpoch,
        );
      });
    });
  }

  Future<List<MonthlyTrend>> getMonthlyTrends({
    int monthsBack = 6,
    DateTime? end,
  }) => watchMonthlyTrends(monthsBack: monthsBack, end: end).first;
}
