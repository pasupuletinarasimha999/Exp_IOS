import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:expense_tracker/data/repositories/transaction_repository.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_context.dart';

TransactionsCompanion entry(
  int? goalId, {
  double amount = 100,
  bool recurring = false,
  DateTime? date,
  String type = 'EXPENSE',
}) {
  final timestamp = (date ?? DateTime.now()).millisecondsSinceEpoch;
  return TransactionsCompanion.insert(
    title: 'Saving for laptop',
    amount: amount,
    type: type,
    category: 'Savings',
    timestamp: timestamp,
    lastProcessedDate: timestamp,
    effectiveFromTimestamp: timestamp,
    savingsGoalId: Value(goalId),
    isRecurring: Value(recurring),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestContext context;
  setUp(() async => context = await TestContext.create());
  tearDown(() async => context.close());

  test('linked income and expense add to goal alongside manual savings exactly once', () async {
    final goal = await context.savings.saveGoal(
      name: 'Laptop',
      targetMinor: 100000,
    );
    final id = await context.repository.insertTransaction(
      entry(goal, amount: 100.25),
    );
    await context.repository.insertTransaction(
      entry(goal, amount: 50.10, type: 'INCOME'),
    );
    await context.repository.insertTransaction(entry(null, amount: 200));
    await context.savings.addContribution(goalId: goal, amountMinor: 500);
    expect(await context.savings.balanceMinor(goal), 15535);
    final history = await context.savings.watchHistory(goal).first;
    expect(history, hasLength(3));
    expect(history.where((item) => item.transactionId == id), hasLength(1));
    expect(await context.savings.watchContributions(goal).first, hasLength(1));
    expect(await context.transactions.getAllTransactions(), hasLength(3));
  });

  test(
    'amount edits, moving goals, unlinking and deletion recalculate savings',
    () async {
      final first = await context.savings.saveGoal(
        name: 'Laptop',
        targetMinor: 100000,
      );
      final second = await context.savings.saveGoal(
        name: 'Emergency fund',
        targetMinor: 200000,
      );
      final id = await context.repository.insertTransaction(entry(first));
      await context.repository.updateTransaction(
        TransactionsCompanion(id: Value(id), amount: const Value(150)),
      );
      expect(await context.savings.balanceMinor(first), 15000);
      await context.repository.updateTransaction(
        TransactionsCompanion(id: Value(id), savingsGoalId: Value(second)),
      );
      expect(await context.savings.balanceMinor(first), 0);
      expect(await context.savings.balanceMinor(second), 15000);
      expect(await context.savings.watchHistory(first).first, isEmpty);
      await context.repository.updateTransaction(
        TransactionsCompanion(id: Value(id), savingsGoalId: const Value(null)),
      );
      expect(await context.savings.balanceMinor(second), 0);
      await context.repository.updateTransaction(
        TransactionsCompanion(id: Value(id), savingsGoalId: Value(first)),
      );
      await context.repository.deleteTransactionById(id);
      expect(await context.savings.balanceMinor(first), 0);
      expect(await context.savings.watchHistory(first).first, isEmpty);
    },
  );

  test(
    'goal stream reacts to transaction inserts, edits and deletes',
    () async {
      final goal = await context.savings.saveGoal(
        name: 'Laptop',
        targetMinor: 100000,
      );
      var target = 0;
      var changed = Completer<void>();
      final subscription = context.savings.watchGoals().listen((goals) {
        if (goals.single.savedMinor == target && !changed.isCompleted) {
          changed.complete();
        }
      });
      addTearDown(subscription.cancel);
      await changed.future.timeout(const Duration(seconds: 5));
      target = 10000;
      changed = Completer<void>();
      final id = await context.repository.insertTransaction(entry(goal));
      await changed.future.timeout(const Duration(seconds: 5));
      target = 25000;
      changed = Completer<void>();
      await context.repository.updateTransaction(
        TransactionsCompanion(id: Value(id), amount: const Value(250)),
      );
      await changed.future.timeout(const Duration(seconds: 5));
      target = 0;
      changed = Completer<void>();
      await context.repository.deleteTransactionById(id);
      await changed.future.timeout(const Duration(seconds: 5));
    },
  );

  test('unpaid recurring plans do not count but explicitly saved and paid allocations do', () async {
    final goal = await context.savings.saveGoal(
      name: 'Laptop',
      targetMinor: 100000,
    );
    final id = await context.repository.insertTransaction(
      entry(goal, recurring: true),
    );
    final rows = await context.transactions.getAllTransactions();
    expect(rows, hasLength(25));
    expect(rows.every((row) => row.savingsGoalId == goal), isTrue);
    expect(await context.savings.balanceMinor(goal), 0);
    await context.repository.setPaidStatus(id, true);
    expect(await context.savings.balanceMinor(goal), 10000);
    final future = rows.firstWhere((row) => row.id != id);
    await context.repository.setPaidStatus(future.id, true);
    expect(await context.savings.balanceMinor(goal), 20000);
    await context.repository.insertTransaction(
      entry(goal, date: DateTime.now().add(const Duration(days: 2))),
    );
    expect(await context.savings.balanceMinor(goal), 30000);
    await context.repository.setPaidStatus(id, false);
    expect(await context.savings.balanceMinor(goal), 20000);
  });

  test('future-dated one-time savings immediately reduce the amount left on the goal', () async {
    final goal = await context.savings.saveGoal(
      name: 'Chair',
      targetMinor: 1500000,
    );
    final id = await context.repository.insertTransaction(
      entry(
        goal,
        amount: 12000,
        date: DateTime.now().add(const Duration(days: 60)),
      ),
    );
    final progress = (await context.savings.watchGoals().first).single;
    expect(progress.savedMinor, 1200000);
    expect(progress.remainingMinor, 300000);
    expect(progress.fraction, 0.8);
    expect(progress.goal.targetMinor, 1500000);
    final history = await context.savings.watchHistory(goal).first;
    expect(history.single.transactionId, id);
    expect(history.single.amountMinor, 1200000);
  });

  test(
    'recurring edit scopes propagate or retain goal links correctly',
    () async {
      final first = await context.savings.saveGoal(
        name: 'Laptop',
        targetMinor: 100000,
      );
      final second = await context.savings.saveGoal(
        name: 'Emergency fund',
        targetMinor: 100000,
      );
      final id = await context.repository.insertTransaction(
        entry(first, recurring: true),
      );
      var transaction = (await context.transactions.getTransactionById(id))!;
      await context.repository.updateRecurringTransaction(
        transaction.toCompanion(false).copyWith(savingsGoalId: Value(second)),
        RecurringUpdateScope.thisMonthOnly,
      );
      var rows = await context.transactions.getAllTransactions();
      expect(rows.where((row) => row.savingsGoalId == second), hasLength(1));
      transaction = (await context.transactions.getTransactionById(id))!;
      await context.repository.updateRecurringTransaction(
        transaction
            .toCompanion(false)
            .copyWith(savingsGoalId: const Value(null)),
        RecurringUpdateScope.thisAndFutureMonths,
      );
      rows = await context.transactions.getAllTransactions();
      expect(rows.every((row) => row.savingsGoalId == null), isTrue);
    },
  );

  test('withdrawals use linked money and unfunded edits or deletes roll back atomically', () async {
    final goal = await context.savings.saveGoal(
      name: 'Laptop',
      targetMinor: 100000,
    );
    final id = await context.repository.insertTransaction(entry(goal));
    await context.savings.addContribution(goalId: goal, amountMinor: -5000);
    expect(await context.savings.balanceMinor(goal), 5000);
    await expectLater(
      context.repository.deleteTransactionById(id),
      throwsStateError,
    );
    await expectLater(
      context.repository.updateTransaction(
        TransactionsCompanion(id: Value(id), amount: const Value(10)),
      ),
      throwsStateError,
    );
    await expectLater(
      context.repository.deleteAllTransactions(),
      throwsStateError,
    );
    expect((await context.transactions.getTransactionById(id))!.amount, 100);
    expect(await context.savings.balanceMinor(goal), 5000);
  });

  test(
    'deleting a goal detaches links while preserving the original transactions',
    () async {
      final goal = await context.savings.saveGoal(
        name: 'Laptop',
        targetMinor: 100000,
      );
      final id = await context.repository.insertTransaction(entry(goal));
      await context.savings.deleteGoal(goal);
      final transaction = (await context.transactions.getTransactionById(id))!;
      expect(transaction.savingsGoalId, isNull);
      expect(transaction.amount, 100);
      expect(await context.savings.watchGoals().first, isEmpty);
    },
  );

  test(
    'missing goals and invalid linked amounts reject the entire transaction',
    () async {
      final goal = await context.savings.saveGoal(
        name: 'Laptop',
        targetMinor: 100000,
      );
      await expectLater(
        context.repository.insertTransaction(entry(999)),
        throwsStateError,
      );
      await expectLater(
        context.repository.insertTransaction(entry(goal, amount: 1.001)),
        throwsArgumentError,
      );
      expect(await context.transactions.getAllTransactions(), isEmpty);
    },
  );

  test(
    'schema 3 upgrade preserves goals, deposits and transactions with no link',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'goal_links_migration_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/migration.sqlite');
      var db = AppDatabase.forTesting(NativeDatabase(file));
      final goalId = await db
          .into(db.savingsGoals)
          .insert(
            SavingsGoalsCompanion.insert(
              name: 'Existing goal',
              targetMinor: 100000,
              createdAt: 1,
            ),
          );
      await db
          .into(db.savingsContributions)
          .insert(
            SavingsContributionsCompanion.insert(
              goalId: goalId,
              amountMinor: 12345,
              timestamp: 1,
            ),
          );
      await db.into(db.transactions).insert(entry(null));
      await db.customStatement('DROP INDEX idx_txn_savings_goal');
      await db.customStatement(
        'ALTER TABLE transactions DROP COLUMN savings_goal_id',
      );
      await db.customStatement('PRAGMA user_version = 3');
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(db.close);
      expect(
        (await db.select(db.transactions).get()).single.savingsGoalId,
        isNull,
      );
      expect(
        (await db.select(db.savingsGoals).get()).single.name,
        'Existing goal',
      );
      expect(
        (await db.select(db.savingsContributions).get()).single.amountMinor,
        12345,
      );
    },
  );
}
