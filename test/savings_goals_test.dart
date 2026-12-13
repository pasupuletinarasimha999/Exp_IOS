import 'dart:io';

import 'package:drift/native.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:expense_tracker/data/repositories/savings_repository.dart';
import 'package:expense_tracker/features/savings/savings_providers.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_context.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('savings amounts parse exactly, with invalid amounts rejected', () {
    expect(parseSavingsAmount('0.10'), 10);
    expect(parseSavingsAmount('1,234.56'), 123456);
    expect(parseSavingsAmount('12.5'), 1250);
    for (final value in [
      '0',
      '-5',
      'NaN',
      'Infinity',
      '0.001',
      '',
      '1000000000000',
      '1e6',
    ]) {
      expect(parseSavingsAmount(value), isNull, reason: value);
    }
  });

  test(
    'deposits and withdrawals are exact and do not create transactions',
    () async {
      final context = await TestContext.create();
      addTearDown(context.close);
      final id = await context.savings.saveGoal(
        name: ' Laptop ',
        targetMinor: 10000,
      );
      await context.savings.addContribution(goalId: id, amountMinor: 10);
      await context.savings.addContribution(goalId: id, amountMinor: 20);
      await context.savings.addContribution(
        goalId: id,
        amountMinor: -5,
        note: 'Correction',
      );
      final goals = await context.savings.watchGoals().first;
      expect(goals.single.goal.name, 'Laptop');
      expect(goals.single.savedMinor, 25);
      expect(await context.transactions.getAllTransactions(), isEmpty);
      expect(await context.savings.watchContributions(id).first, hasLength(3));
    },
  );

  test(
    'overdraw, missing goals and invalid input cannot write history',
    () async {
      final context = await TestContext.create();
      addTearDown(context.close);
      final id = await context.savings.saveGoal(
        name: 'Laptop',
        targetMinor: 10000,
      );
      await context.savings.addContribution(goalId: id, amountMinor: 1000);
      await expectLater(
        context.savings.addContribution(goalId: id, amountMinor: -1001),
        throwsStateError,
      );
      await expectLater(
        context.savings.addContribution(goalId: 999, amountMinor: 100),
        throwsStateError,
      );
      await expectLater(
        context.savings.addContribution(goalId: id, amountMinor: 0),
        throwsArgumentError,
      );
      await expectLater(
        context.savings.saveGoal(name: ' ', targetMinor: 100),
        throwsArgumentError,
      );
      await expectLater(
        context.savings.saveGoal(name: 'Bad goal', targetMinor: -1),
        throwsArgumentError,
      );
      expect(await context.savings.balanceMinor(id), 1000);
      expect(await context.savings.watchContributions(id).first, hasLength(1));
    },
  );

  test(
    'editing a target preserves deposits and deleting removes its history only',
    () async {
      final context = await TestContext.create();
      addTearDown(context.close);
      final first = await context.savings.saveGoal(
        name: 'Laptop',
        targetMinor: 10000,
      );
      final second = await context.savings.saveGoal(
        name: 'Emergency fund',
        targetMinor: 20000,
      );
      await context.savings.addContribution(goalId: first, amountMinor: 5000);
      await context.savings.addContribution(goalId: second, amountMinor: 1500);
      await context.savings.saveGoal(
        id: first,
        name: 'New laptop',
        targetMinor: 5000,
      );
      final goals = await context.savings.watchGoals().first;
      expect(
        goals.firstWhere((goal) => goal.goal.id == first).isComplete,
        isTrue,
      );
      await context.savings.deleteGoal(first);
      expect(await context.savings.watchContributions(first).first, isEmpty);
      expect(
        (await context.savings.watchGoals().first).single.savedMinor,
        1500,
      );
    },
  );

  test(
    'monthly target handles deadlines and completion without division by zero',
    () {
      GoalProgress progress(DateTime? deadline, {int saved = 0}) =>
          GoalProgress(
            SavingsGoal(
              id: 1,
              name: 'Laptop',
              targetMinor: 10000,
              targetDate: deadline?.millisecondsSinceEpoch,
              createdAt: 0,
            ),
            saved,
          );
      final now = DateTime(2026, 11, 14);
      expect(
        progress(DateTime(2026, 12, 31)).monthlyContributionMinor(now),
        5000,
      );
      expect(
        progress(DateTime(2026, 11, 14)).monthlyContributionMinor(now),
        10000,
      );
      expect(
        progress(DateTime(2026, 11, 13)).monthlyContributionMinor(now),
        isNull,
      );
      expect(progress(null).monthlyContributionMinor(now), isNull);
      expect(progress(DateTime(2026, 12, 31), saved: 11000).fraction, 1);
      expect(
        progress(
          DateTime(2026, 12, 31),
          saved: 11000,
        ).monthlyContributionMinor(now),
        isNull,
      );
    },
  );

  test('version 2 upgrade preserves existing rows and new savings survive reopening', () async {
    final directory = await Directory.systemTemp.createTemp(
      'expense_savings_migration_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/migration.sqlite');
    var db = AppDatabase.forTesting(NativeDatabase(file));
    final categories = await db.select(db.categories).get();
    await db
        .into(db.transactions)
        .insert(
          TransactionsCompanion.insert(
            title: 'Existing expense',
            amount: 42.5,
            type: 'EXPENSE',
            category: 'Food',
            timestamp: 123,
            lastProcessedDate: 123,
            effectiveFromTimestamp: 123,
          ),
        );
    await db
        .into(db.trips)
        .insert(
          TripsCompanion.insert(
            name: 'Existing trip',
            startDate: 123,
            endDate: 456,
          ),
        );
    final transactions = await db.select(db.transactions).get();
    final trips = await db.select(db.trips).get();
    await db.customStatement('DROP TABLE savings_contributions');
    await db.customStatement('DROP TABLE savings_goals');
    await db.customStatement('DROP INDEX idx_txn_savings_goal');
    await db.customStatement(
      'ALTER TABLE transactions DROP COLUMN savings_goal_id',
    );
    await db.customStatement('PRAGMA user_version = 2');
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(file));
    expect(await db.select(db.savingsGoals).get(), isEmpty);
    expect(await db.select(db.categories).get(), categories);
    expect(await db.select(db.transactions).get(), transactions);
    expect(await db.select(db.trips).get(), trips);
    final goalId = await db
        .into(db.savingsGoals)
        .insert(
          SavingsGoalsCompanion.insert(
            name: 'Persistent goal',
            targetMinor: 10000,
            createdAt: 123,
          ),
        );
    await db
        .into(db.savingsContributions)
        .insert(
          SavingsContributionsCompanion.insert(
            goalId: goalId,
            amountMinor: 1234,
            timestamp: 123,
          ),
        );
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      (await db.select(db.savingsGoals).get()).single.name,
      'Persistent goal',
    );
    expect(
      (await db.select(db.savingsContributions).get()).single.amountMinor,
      1234,
    );
  });
}
