import 'package:drift/drift.dart';

class SavingsGoals extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().withLength(min: 1, max: 100)();
  IntColumn get targetMinor =>
      integer().customConstraint('NOT NULL CHECK (target_minor > 0)')();
  IntColumn get targetDate => integer().nullable()();
  IntColumn get createdAt => integer()();
}

@TableIndex(name: 'idx_savings_contribution_goal', columns: {#goalId})
class SavingsContributions extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get goalId => integer().references(SavingsGoals, #id)();
  // Integer hundredths keep deposits and withdrawals exact. Negative = withdrawal.
  IntColumn get amountMinor => integer().customConstraint('NOT NULL CHECK (amount_minor != 0)')();
  TextColumn get note => text().withDefault(const Constant(''))();
  IntColumn get timestamp => integer()();
}
