import 'dart:math' as math;

import 'package:drift/drift.dart';

import '../local/database.dart';
import '../local/savings_balances.dart';
import '../preferences/user_preferences.dart';
import '../remote/drive_sync_manager.dart';

class GoalProgress {
  final SavingsGoal goal;
  final int savedMinor;

  const GoalProgress(this.goal, this.savedMinor);

  int get remainingMinor => math.max(0, goal.targetMinor - savedMinor);
  bool get isComplete => savedMinor >= goal.targetMinor;
  double get fraction => (savedMinor / goal.targetMinor).clamp(0.0, 1.0);

  int? monthlyContributionMinor(DateTime now) {
    if (goal.targetDate == null || isComplete) return null;
    final deadline = DateTime.fromMillisecondsSinceEpoch(goal.targetDate!);
    final today = DateTime(now.year, now.month, now.day);
    if (deadline.isBefore(today)) return null;
    final months = math.max(
      1,
      (deadline.year - now.year) * 12 + deadline.month - now.month + 1,
    );
    return (remainingMinor / months).ceil();
  }
}

class SavingsRepository {
  final AppDatabase db;
  final UserPreferences preferences;
  final DriveSyncManager sync;

  SavingsRepository(this.db, this.preferences, this.sync);

  Stream<List<GoalProgress>> watchGoals() {
    return db
        .customSelect(
          '$goalBalancesSql ORDER BY g.created_at DESC, g.id DESC',
          readsFrom: {
            db.savingsGoals,
            db.savingsContributions,
            db.transactions,
          },
        )
        .watch()
        .map(
          (rows) => rows
              .map(
                (row) => GoalProgress(
                  SavingsGoal(
                    id: row.read<int>('id'),
                    name: row.read<String>('name'),
                    targetMinor: row.read<int>('target_minor'),
                    targetDate: row.readNullable<int>('target_date'),
                    createdAt: row.read<int>('created_at'),
                  ),
                  row.read<int>('saved_minor'),
                ),
              )
              .toList(),
        );
  }

  Stream<List<GoalHistoryEntry>> watchHistory(int goalId) {
    return db
        .customSelect(
          '''
      SELECT id, NULL AS transaction_id, amount_minor, note, timestamp
        FROM savings_contributions WHERE goal_id = ?
      UNION ALL
      SELECT id, id AS transaction_id, CAST(ROUND(amount * 100) AS INTEGER) AS amount_minor,
        title AS note, timestamp FROM transactions
        WHERE savings_goal_id = ? AND amount > 0
        AND (is_recurring = 0 OR is_paid = 1)
      ORDER BY timestamp DESC, id DESC
    ''',
          variables: [Variable.withInt(goalId), Variable.withInt(goalId)],
          readsFrom: {db.savingsContributions, db.transactions},
        )
        .watch()
        .map(
          (rows) => rows
              .map(
                (row) => GoalHistoryEntry(
                  amountMinor: row.read<int>('amount_minor'),
                  note: row.read<String>('note'),
                  timestamp: row.read<int>('timestamp'),
                  transactionId: row.readNullable<int>('transaction_id'),
                ),
              )
              .toList(),
        );
  }

  Stream<List<SavingsContribution>> watchContributions(int goalId) {
    return (db.select(db.savingsContributions)
          ..where((row) => row.goalId.equals(goalId))
          ..orderBy([
            (row) => OrderingTerm.desc(row.timestamp),
            (row) => OrderingTerm.desc(row.id),
          ]))
        .watch();
  }

  Future<int> saveGoal({
    int? id,
    required String name,
    required int targetMinor,
    DateTime? targetDate,
  }) async {
    name = name.trim();
    if (name.isEmpty || name.length > 100) {
      throw ArgumentError('Enter a goal name of 1 to 100 characters.');
    }
    if (targetMinor <= 0 || targetMinor > 99999999999999) {
      throw ArgumentError('Enter a valid target amount.');
    }
    final date = targetDate == null
        ? null
        : DateTime(
            targetDate.year,
            targetDate.month,
            targetDate.day,
          ).millisecondsSinceEpoch;
    final result = await db.transaction(() async {
      if (id == null) {
        return db
            .into(db.savingsGoals)
            .insert(
              SavingsGoalsCompanion.insert(
                name: name,
                targetMinor: targetMinor,
                targetDate: Value(date),
                createdAt: DateTime.now().millisecondsSinceEpoch,
              ),
            );
      }
      final changed =
          await (db.update(
            db.savingsGoals,
          )..where((row) => row.id.equals(id))).write(
            SavingsGoalsCompanion(
              name: Value(name),
              targetMinor: Value(targetMinor),
              targetDate: Value(date),
            ),
          );
      if (changed == 0) throw StateError('This savings goal no longer exists.');
      return id;
    });
    _push();
    return result;
  }

  Future<void> addContribution({
    required int goalId,
    required int amountMinor,
    String note = '',
  }) async {
    if (amountMinor == 0 || amountMinor.abs() > 99999999999999) {
      throw ArgumentError('Enter a valid amount.');
    }
    if (note.trim().length > 200) {
      throw ArgumentError('Keep the note within 200 characters.');
    }
    await db.transaction(() async {
      final goal = await (db.select(
        db.savingsGoals,
      )..where((row) => row.id.equals(goalId))).getSingleOrNull();
      if (goal == null) throw StateError('This savings goal no longer exists.');
      final balance = await balanceMinor(goalId);
      if (balance + amountMinor < 0) {
        throw StateError('You cannot withdraw more than the amount saved.');
      }
      await db
          .into(db.savingsContributions)
          .insert(
            SavingsContributionsCompanion.insert(
              goalId: goalId,
              amountMinor: amountMinor,
              note: Value(note.trim()),
              timestamp: DateTime.now().millisecondsSinceEpoch,
            ),
          );
    });
    _push();
  }

  Future<int> balanceMinor(int goalId) => savingsBalanceMinor(db, goalId);

  Future<void> deleteGoal(int id) async {
    await db.transaction(() async {
      await (db.update(db.transactions)
            ..where((row) => row.savingsGoalId.equals(id)))
          .write(const TransactionsCompanion(savingsGoalId: Value(null)));
      await (db.delete(
        db.savingsContributions,
      )..where((row) => row.goalId.equals(id))).go();
      await (db.delete(
        db.savingsGoals,
      )..where((row) => row.id.equals(id))).go();
    });
    _push();
  }

  void _push() {
    if (preferences.isLoggedIn && preferences.userEmail.trim().isNotEmpty) {
      sync.scheduleDebouncedPush(preferences.userEmail);
    }
  }
}

class GoalHistoryEntry {
  final int amountMinor;
  final String note;
  final int timestamp;
  final int? transactionId;

  const GoalHistoryEntry({
    required this.amountMinor,
    required this.note,
    required this.timestamp,
    this.transactionId,
  });
}
