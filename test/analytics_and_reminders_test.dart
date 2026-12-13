import 'dart:async';

import 'package:drift/drift.dart';
import 'package:expense_tracker/app_providers.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:expense_tracker/features/analytics/analytics_providers.dart';
import 'package:expense_tracker/services/notifications/notification_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import 'support/test_context.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'monthly trends and fiscal totals update after insert, edit, and delete',
    () async {
      final context = await TestContext.create();
      final container = ProviderContainer(
        overrides: [
          userPreferencesProvider.overrideWithValue(context.preferences),
          transactionRepositoryProvider.overrideWithValue(context.repository),
          selectedMonthProvider.overrideWith((ref) => DateTime(2026, 11)),
          fiscalYearStartYearProvider.overrideWith((ref) => 2026),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await context.close();
      });
      var target = 125.0;
      var trendChanged = Completer<void>();
      var fiscalChanged = Completer<void>();
      final trendsSubscription = container.listen(monthlyTrendsProvider, (
        _,
        next,
      ) {
        if (next.valueOrNull?.last.totalExpense == target &&
            !trendChanged.isCompleted) {
          trendChanged.complete();
        }
      });
      final fiscalSubscription = container.listen(fiscalYearSummaryProvider, (
        _,
        next,
      ) {
        if (next.valueOrNull?.totalExpense == target &&
            !fiscalChanged.isCompleted) {
          fiscalChanged.complete();
        }
      });
      addTearDown(trendsSubscription.close);
      addTearDown(fiscalSubscription.close);
      expect(
        (await container.read(monthlyTrendsProvider.future)).last.totalExpense,
        0,
      );
      expect(
        (await container.read(fiscalYearSummaryProvider.future)).totalExpense,
        0,
      );

      final timestamp = DateTime(2026, 11, 14).millisecondsSinceEpoch;
      final id = await context.repository.insertTransaction(
        TransactionsCompanion.insert(
          title: 'Groceries',
          amount: 125,
          type: 'EXPENSE',
          category: 'Food & Dining',
          timestamp: timestamp,
          lastProcessedDate: timestamp,
          effectiveFromTimestamp: timestamp,
        ),
      );
      await Future.wait([trendChanged.future, fiscalChanged.future])
          .timeout(const Duration(seconds: 5));

      target = 250;
      trendChanged = Completer<void>();
      fiscalChanged = Completer<void>();
      await context.repository.updateTransaction(
        TransactionsCompanion(id: Value(id), amount: const Value(250)),
      );
      await Future.wait([trendChanged.future, fiscalChanged.future])
          .timeout(const Duration(seconds: 5));

      target = 0;
      trendChanged = Completer<void>();
      fiscalChanged = Completer<void>();
      await context.repository.deleteTransactionById(id);
      await Future.wait([trendChanged.future, fiscalChanged.future])
          .timeout(const Duration(seconds: 5));
    },
  );

  test('reminder uses device-local 9 AM even when tz.local is UTC', () {
    tz_data.initializeTimeZones();
    tz.setLocalLocation(tz.UTC);
    final date = DateTime(2026, 11, 15);
    final reminder = NotificationService.tripReminderFireTime(
      date.millisecondsSinceEpoch,
      now: DateTime(2026, 11, 14, 8),
    );
    expect(
      reminder.millisecondsSinceEpoch,
      DateTime(2026, 11, 15, 9).millisecondsSinceEpoch,
    );
    expect(reminder.location, tz.UTC);
  });

  test('past-due reminder is scheduled one minute from now', () {
    final now = DateTime(2026, 11, 15, 10, 30);
    final reminder = NotificationService.tripReminderFireTime(
      DateTime(2026, 11, 15).millisecondsSinceEpoch,
      now: now,
    );
    expect(
      reminder.millisecondsSinceEpoch,
      now.add(const Duration(minutes: 1)).millisecondsSinceEpoch,
    );
  });

  test('editing an older trip expense returns its own reminder ID', () async {
    final context = await TestContext.create();
    addTearDown(context.close);
    final timestamp = DateTime(2026, 11, 15).millisecondsSinceEpoch;
    final firstId = await context.expenses.insertExpense(
      TripExpensesCompanion.insert(
        tripId: 1,
        category: 'Hotel',
        title: 'First hotel',
        amount: 100,
        date: timestamp,
      ),
    );
    final secondId = await context.expenses.insertExpense(
      TripExpensesCompanion.insert(
        tripId: 1,
        category: 'Hotel',
        title: 'Second hotel',
        amount: 200,
        date: timestamp,
      ),
    );
    expect(firstId, isNot(secondId));
    final savedId = await context.expenses.insertExpense(
      TripExpensesCompanion.insert(
        id: Value(firstId),
        tripId: 1,
        category: 'Hotel',
        title: 'First hotel updated',
        amount: 150,
        date: timestamp,
      ),
    );
    expect(savedId, firstId);
    expect((await context.expenses.getAllExpensesSync()).first.amount, 150);
  });
}
