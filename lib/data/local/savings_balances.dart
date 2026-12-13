import 'package:drift/drift.dart';

import 'database.dart';

/// Compute from the source rows so transaction edits and deletes cannot leave
/// duplicate or stale deposits in a goal's contribution history.
const goalBalancesSql = '''
SELECT g.*,
  COALESCE((SELECT SUM(c.amount_minor) FROM savings_contributions c WHERE c.goal_id = g.id), 0)
  + COALESCE((SELECT SUM(CAST(ROUND(t.amount * 100) AS INTEGER)) FROM transactions t
      WHERE t.savings_goal_id = g.id AND t.amount > 0
      AND (t.is_recurring = 0 OR t.is_paid = 1)), 0) AS saved_minor
FROM savings_goals g
''';

Future<int> savingsBalanceMinor(AppDatabase db, int goalId) async {
  final row = await db
      .customSelect(
        'SELECT saved_minor FROM ($goalBalancesSql) WHERE id = ?',
        variables: [Variable.withInt(goalId)],
      )
      .getSingleOrNull();
  return row?.read<int>('saved_minor') ?? 0;
}

Future<void> ensureSavingsBalances(AppDatabase db) async {
  final row = await db
      .customSelect(
        'SELECT name FROM ($goalBalancesSql) WHERE saved_minor < 0 LIMIT 1',
      )
      .getSingleOrNull();
  if (row != null) {
    throw StateError(
      'This change would make ${row.read<String>('name')} savings negative. Add the withdrawn money back to that goal first.',
    );
  }
}
