import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:expense_tracker/data/local/daos/transaction_dao.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:flutter_test/flutter_test.dart';

/// Regression coverage for the recurring-series update paths.
///
/// These previously used hand-written SQL with camelCase column names
/// (`paymentMethod`, `tripId`, `recurringSeriesId`, `isRecurringActive`) while
/// drift generates snake_case columns, so every call threw
/// `SqliteException: no such column`. Exercising them against a real database
/// is what catches that — the Dart analyzer cannot see inside a SQL string.
void main() {
  late AppDatabase db;
  late TransactionDao dao;

  const seriesId = 1;
  final january = DateTime(2026, 1, 15).millisecondsSinceEpoch;
  final february = DateTime(2026, 2, 15).millisecondsSinceEpoch;
  final march = DateTime(2026, 3, 15).millisecondsSinceEpoch;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    dao = TransactionDao(db);

    for (final timestamp in [january, february, march]) {
      await dao.insertTransaction(TransactionsCompanion.insert(
        title: 'Rent',
        amount: 1000,
        type: 'EXPENSE',
        category: 'Bills',
        timestamp: timestamp,
        isRecurring: const Value(true),
        lastProcessedDate: timestamp,
        recurringSeriesId: const Value(seriesId),
        effectiveFromTimestamp: timestamp,
        paymentMethod: const Value('Cash'),
      ));
    }
  });

  tearDown(() async => db.close());

  Future<List<Transaction>> allByDate() =>
      (db.select(db.transactions)..orderBy([(t) => OrderingTerm.asc(t.timestamp)])).get();

  test('updateSeriesFromTimestamp updates this and all future months only', () async {
    await dao.updateSeriesFromTimestamp(
      seriesId: seriesId,
      fromTimestamp: DateTime(2026, 2, 1).millisecondsSinceEpoch,
      amount: 1500,
      title: 'Rent (raised)',
      category: 'Housing',
      notes: 'new lease',
      paymentMethod: 'UPI',
      tripId: 0,
    );

    final rows = await allByDate();
    expect(rows, hasLength(3));

    // January is before the cutoff and must be untouched.
    expect(rows[0].amount, 1000);
    expect(rows[0].title, 'Rent');
    expect(rows[0].paymentMethod, 'Cash');

    for (final row in rows.sublist(1)) {
      expect(row.amount, 1500);
      expect(row.title, 'Rent (raised)');
      expect(row.category, 'Housing');
      expect(row.notes, 'new lease');
      expect(row.paymentMethod, 'UPI');
    }
  });

  test('updateSeriesFromTimestamp matches the series master by its own id', () async {
    // The master row carries recurringSeriesId == 0 but is addressed by id.
    final masterId = await dao.insertTransaction(TransactionsCompanion.insert(
      title: 'Gym',
      amount: 50,
      type: 'EXPENSE',
      category: 'Health',
      timestamp: march,
      isRecurring: const Value(true),
      lastProcessedDate: march,
      effectiveFromTimestamp: march,
    ));

    await dao.updateSeriesFromTimestamp(
      seriesId: masterId,
      fromTimestamp: march,
      amount: 75,
      title: 'Gym',
      category: 'Health',
      notes: '',
      paymentMethod: 'Card',
      tripId: 0,
    );

    final master = await (db.select(db.transactions)..where((t) => t.id.equals(masterId))).getSingle();
    expect(master.amount, 75);
    expect(master.paymentMethod, 'Card');
  });

  test('updateRecurringActiveState toggles the whole series', () async {
    await dao.updateRecurringActiveState(seriesId, false);

    final rows = await allByDate();
    expect(rows.every((r) => r.isRecurringActive), isFalse);
    expect(rows.any((r) => r.isRecurringActive), isFalse);

    await dao.updateRecurringActiveState(seriesId, true);
    final reactivated = await allByDate();
    expect(reactivated.every((r) => r.isRecurringActive), isTrue);
  });
}
