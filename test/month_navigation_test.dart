import 'package:expense_tracker/app_providers.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:expense_tracker/features/analytics/analytics_screen.dart';
import 'package:expense_tracker/features/dashboard/dashboard_screen.dart';
import 'package:expense_tracker/features/dashboard/dashboard_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_context.dart';

void main() {
  late TestContext context;
  late int decemberId;
  late int januaryId;

  setUp(() async {
    context = await TestContext.create();
    Future<int> insert(String name, int month, double amount) {
      final timestamp = DateTime(2026, month, 15).millisecondsSinceEpoch;
      return context.repository.insertTransaction(
        TransactionsCompanion.insert(
          title: name,
          amount: amount,
          type: 'EXPENSE',
          category: 'Food & Dining',
          timestamp: timestamp,
          lastProcessedDate: timestamp,
          effectiveFromTimestamp: timestamp,
        ),
      );
    }

    decemberId = await insert('December groceries', 12, 125);
    januaryId = await insert('January groceries', 13, 250);
  });
  tearDown(() async => context.close());

  Future<ProviderContainer> open(WidgetTester tester, Widget screen) async {
    tester.view.physicalSize = const Size(430, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userPreferencesProvider.overrideWithValue(context.preferences),
          databaseProvider.overrideWithValue(context.db),
          transactionRepositoryProvider.overrideWithValue(context.repository),
          savingsRepositoryProvider.overrideWithValue(context.savings),
          selectedMonthProvider.overrideWith((ref) => DateTime(2026, 12)),
        ],
        child: MaterialApp(home: screen),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(screen.runtimeType)),
    );
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Dashboard swipes change months and data across the year boundary without marking payments paid',
    (tester) async {
      final container = await open(tester, const DashboardScreen());
      expect(find.text('December groceries'), findsOneWidget);
      expect(
        container.read(monthlySummaryProvider).valueOrNull!.totalExpense,
        125,
      );

      // A deliberate slow swipe should work, not just a fast flick.
      await tester.timedDrag(
        find.text('Total Balance'),
        const Offset(-180, 0),
        const Duration(milliseconds: 700),
      );
      await tester.pumpAndSettle();
      expect(container.read(selectedMonthProvider), DateTime(2027, 1));
      expect(find.text('January groceries'), findsOneWidget);
      expect(find.text('December groceries'), findsNothing);
      expect(
        container.read(monthlySummaryProvider).valueOrNull!.totalExpense,
        250,
      );

      await tester.ensureVisible(find.byKey(ValueKey('txn_$januaryId')));
      await tester.drag(
        find.byKey(ValueKey('txn_$januaryId')),
        const Offset(180, 0),
      );
      await tester.pumpAndSettle();
      expect(container.read(selectedMonthProvider), DateTime(2026, 12));
      expect(
        (await context.transactions.getTransactionById(januaryId))!.isPaid,
        isFalse,
      );
      expect(
        (await context.transactions.getTransactionById(decemberId))!.isPaid,
        isFalse,
      );

      // Empty months still accept horizontal navigation.
      await tester.drag(find.text('December groceries'), const Offset(180, 0));
      await tester.pumpAndSettle();
      expect(container.read(selectedMonthProvider), DateTime(2026, 11));
      expect(find.text('No transactions this month'), findsOneWidget);
      await tester.drag(
        find.text('No transactions this month'),
        const Offset(-180, 0),
      );
      await tester.pumpAndSettle();
      expect(container.read(selectedMonthProvider), DateTime(2026, 12));
      expect(tester.takeException(), isNull);
      await close(tester);
    },
  );

  testWidgets(
    'Dashboard payment check button changes paid status without changing the selected month',
    (tester) async {
      final container = await open(tester, const DashboardScreen());
      final button = find.byKey(ValueKey('transaction-paid-$decemberId'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(
        (await context.transactions.getTransactionById(decemberId))!.isPaid,
        isTrue,
      );
      expect(container.read(selectedMonthProvider), DateTime(2026, 12));
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(
        (await context.transactions.getTransactionById(decemberId))!.isPaid,
        isFalse,
      );
      expect(tester.takeException(), isNull);
      await close(tester);
    },
  );

  testWidgets(
    'Analytics uses the same left-next and right-previous month gestures as Dashboard',
    (tester) async {
      final container = await open(tester, const AnalyticsScreen());
      await tester.drag(find.text('Category Breakdown'), const Offset(-180, 0));
      await tester.pumpAndSettle();
      expect(container.read(selectedMonthProvider), DateTime(2027, 1));
      await tester.drag(find.text('Category Breakdown'), const Offset(180, 0));
      await tester.pumpAndSettle();
      expect(container.read(selectedMonthProvider), DateTime(2026, 12));
      expect(tester.takeException(), isNull);
      await close(tester);
    },
  );
}
