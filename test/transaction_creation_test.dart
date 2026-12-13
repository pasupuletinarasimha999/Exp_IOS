import 'package:drift/drift.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:expense_tracker/data/repositories/transaction_repository.dart';

import 'support/test_context.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestContext context;

  setUp(() async => context = await TestContext.create());
  tearDown(() async => context.close());

  test(
    'new recurring transaction uses database defaults for all 25 months',
    () async {
      final timestamp = DateTime(2026, 1, 31).millisecondsSinceEpoch;
      final id = await context.repository.insertTransaction(
        TransactionsCompanion.insert(
          title: 'Rent',
          amount: 1000,
          type: 'EXPENSE',
          category: 'Rent & Housing',
          timestamp: timestamp,
          lastProcessedDate: timestamp,
          effectiveFromTimestamp: timestamp,
          isRecurring: const Value(true),
        ),
      );

      final rows = await (context.db.select(
        context.db.transactions,
      )..orderBy([(t) => OrderingTerm.asc(t.timestamp)])).get();
      expect(rows, hasLength(25));
      expect(rows.every((row) => row.recurringSeriesId == id), isTrue);
      expect(rows.every((row) => row.recurringInterval == 'MONTHLY'), isTrue);
      expect(rows.every((row) => row.notes.isEmpty), isTrue);
      expect(rows.every((row) => row.paymentMethod == 'Cash'), isTrue);
      expect(
        DateTime.fromMillisecondsSinceEpoch(rows[1].timestamp),
        DateTime(2026, 2, 28),
      );
      expect(
        DateTime.fromMillisecondsSinceEpoch(rows[2].timestamp),
        DateTime(2026, 3, 31),
      );
    },
  );
  test('a failed future occurrence rolls back the entire new series', () async {
    final timestamp = DateTime(2026, 1, 31).millisecondsSinceEpoch;
    await context.db.customStatement(
      "CREATE TRIGGER reject_future BEFORE INSERT ON transactions "
      "WHEN NEW.timestamp > $timestamp BEGIN SELECT RAISE(ABORT, 'test failure'); END",
    );
    await expectLater(
      context.repository.insertTransaction(
        TransactionsCompanion.insert(
          title: 'Rent',
          amount: 1000,
          type: 'EXPENSE',
          category: 'Rent & Housing',
          timestamp: timestamp,
          lastProcessedDate: timestamp,
          effectiveFromTimestamp: timestamp,
          isRecurring: const Value(true),
        ),
      ),
      throwsA(isA<Exception>()),
    );
    expect(await context.transactions.getAllTransactions(), isEmpty);
  });

  test(
    'future scope applies date and type changes from the original month',
    () async {
      final timestamp = DateTime(2026, 1, 15).millisecondsSinceEpoch;
      final id = await context.repository.insertTransaction(
        TransactionsCompanion.insert(
          title: 'Rent',
          amount: 1000,
          type: 'EXPENSE',
          category: 'Rent & Housing',
          timestamp: timestamp,
          lastProcessedDate: timestamp,
          effectiveFromTimestamp: timestamp,
          isRecurring: const Value(true),
        ),
      );
      final february = (await context.transactions.getAllTransactions())
          .singleWhere(
            (row) =>
                DateTime.fromMillisecondsSinceEpoch(row.timestamp).month == 2 &&
                DateTime.fromMillisecondsSinceEpoch(row.timestamp).year == 2026,
          );
      final editedTimestamp = DateTime(2026, 3, 31).millisecondsSinceEpoch;
      await context.repository.updateRecurringTransaction(
        february
            .toCompanion(false)
            .copyWith(
              timestamp: Value(editedTimestamp),
              type: const Value('INCOME'),
            ),
        RecurringUpdateScope.thisAndFutureMonths,
      );
      final rows = await context.transactions.getAllTransactions();
      expect(rows, hasLength(25));
      final january = rows.singleWhere((row) => row.id == id);
      expect(january.timestamp, timestamp);
      expect(january.type, 'EXPENSE');
      final updated = rows.where((row) => row.id != id).toList()
        ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
      expect(updated.every((row) => row.type == 'INCOME'), isTrue);
      expect(
        DateTime.fromMillisecondsSinceEpoch(updated[0].timestamp),
        DateTime(2026, 3, 31),
      );
      expect(
        DateTime.fromMillisecondsSinceEpoch(updated[1].timestamp),
        DateTime(2026, 4, 30),
      );
      expect(
        DateTime.fromMillisecondsSinceEpoch(updated[2].timestamp),
        DateTime(2026, 5, 31),
      );
    },
  );

  test(
    'switching a one-off transaction to recurring creates one series',
    () async {
      final timestamp = DateTime(2026, 1, 31).millisecondsSinceEpoch;
      final id = await context.repository.insertTransaction(
        TransactionsCompanion.insert(
          title: 'Rent',
          amount: 1000,
          type: 'EXPENSE',
          category: 'Rent & Housing',
          timestamp: timestamp,
          lastProcessedDate: timestamp,
          effectiveFromTimestamp: timestamp,
        ),
      );
      final original = (await context.transactions.getTransactionById(id))!;
      await context.repository.updateTransaction(
        original.toCompanion(false).copyWith(isRecurring: const Value(true)),
      );
      final master = (await context.transactions.getTransactionById(id))!;
      await context.repository.updateRecurringTransaction(
        master.toCompanion(false).copyWith(amount: const Value(1200)),
        RecurringUpdateScope.thisAndFutureMonths,
      );
      final rows = await context.transactions.getAllTransactions();
      expect(rows, hasLength(25));
      expect(
        rows.every((row) => row.amount == 1200 && row.recurringSeriesId == id),
        isTrue,
      );
    },
  );

  test(
    'type-only recurring edit updates this and future months in place',
    () async {
      final timestamp = DateTime(2026, 1, 15).millisecondsSinceEpoch;
      await context.repository.insertTransaction(
        TransactionsCompanion.insert(
          title: 'Transfer',
          amount: 100,
          type: 'EXPENSE',
          category: 'Miscellaneous',
          timestamp: timestamp,
          lastProcessedDate: timestamp,
          effectiveFromTimestamp: timestamp,
          isRecurring: const Value(true),
        ),
      );
      final february = (await context.transactions.getAllTransactions())
          .singleWhere(
            (row) =>
                DateTime.fromMillisecondsSinceEpoch(row.timestamp) ==
                DateTime(2026, 2, 15),
          );
      await context.repository.updateRecurringTransaction(
        february.toCompanion(false).copyWith(type: const Value('INCOME')),
        RecurringUpdateScope.thisAndFutureMonths,
      );
      final rows = await context.transactions.getAllTransactions();
      expect(rows.where((row) => row.type == 'EXPENSE'), hasLength(1));
      expect(rows.where((row) => row.type == 'INCOME'), hasLength(24));
    },
  );
}
