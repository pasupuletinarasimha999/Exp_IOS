import 'package:expense_tracker/app_providers.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:expense_tracker/features/transactions/add_edit_transaction_sheet.dart';
import 'package:expense_tracker/features/transactions/transactions_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_context.dart';

void main() {
  late TestContext context;
  var tripQueries = 0;

  setUp(() async {
    context = await TestContext.create();
    tripQueries = 0;
  });
  tearDown(() async => context.close());

  Future<void> openForm(
    WidgetTester tester, {
    int categoryCount = 2,
    Transaction? editing,
  }) async {
    tester.view.physicalSize = const Size(430, 932);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final categories = List.generate(
      categoryCount,
      (index) => Category(
        id: index + 1,
        name: 'Category $index',
        iconName: 'ic_food',
        colorHex: '#F97316',
        type: 'EXPENSE',
        isCustom: false,
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userPreferencesProvider.overrideWithValue(context.preferences),
          databaseProvider.overrideWithValue(context.db),
          transactionRepositoryProvider.overrideWithValue(context.repository),
          savingsRepositoryProvider.overrideWithValue(context.savings),
          expenseCategoriesProvider.overrideWith(
            (ref) => Stream.value(categories),
          ),
          allTripsProvider.overrideWith((ref) {
            tripQueries++;
            return Stream.value(const <Trip>[]);
          }),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    showAddEditTransactionSheet(context, editing: editing),
                child: const Text('Add transaction'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Add transaction'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '125.50');
    await tester.enterText(find.byType(TextField).at(1), 'Groceries');
  }

  Future<void> save(WidgetTester tester, {bool close = true}) async {
    final button = find.byKey(const Key('transaction-save'));
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    if (close) {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  }

  testWidgets(
    'saves the displayed default category without opening the picker',
    (tester) async {
      await openForm(tester);
      await save(tester);
      final rows = await context.transactions.getAllTransactions();
      expect(rows, hasLength(1));
      expect(rows.single.category, 'Category 0');
      expect(tripQueries, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('selects category and enables recurring before the first save', (
    tester,
  ) async {
    await openForm(tester, categoryCount: 200);
    await tester.tap(find.byKey(const Key('transaction-category')));
    await tester.pumpAndSettle();
    expect(find.text('Select Category'), findsOneWidget);
    expect(find.text('Category 199'), findsNothing);
    expect(find.byType(ListTile).evaluate().length, lessThan(20));
    await tester.tap(find.text('Category 1'));
    await tester.pumpAndSettle();
    final recurring = find.byKey(const Key('transaction-recurring'));
    await tester.ensureVisible(recurring);
    await tester.tap(recurring);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(recurring).value, isTrue);
    await save(tester);
    final rows = await context.transactions.getAllTransactions();
    expect(rows, hasLength(25));
    expect(
      rows.every((row) => row.category == 'Category 1' && row.isRecurring),
      isTrue,
    );
    expect(rows.map((row) => row.recurringSeriesId).toSet(), hasLength(1));
    expect(tripQueries, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'selects a savings goal and updates its progress when saving a transaction',
    (tester) async {
      final goalId = (await tester.runAsync(
        () => context.savings.saveGoal(name: 'Laptop', targetMinor: 100000),
      ))!;
      await tester.runAsync(
        () => context.savings.saveGoal(
          name: 'Emergency fund',
          targetMinor: 200000,
        ),
      );
      await openForm(tester);
      final toggle = find.byKey(const Key('transaction-goal-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      final picker = find.byKey(const Key('transaction-goal-picker'));
      await tester.ensureVisible(picker);
      await tester.tap(picker);
      await tester.pumpAndSettle();
      expect(find.text('Select Savings Goal'), findsOneWidget);
      expect(
        tester
            .getSize(find.byKey(const Key('savings-goal-selection-sheet')))
            .height,
        lessThan(tester.view.physicalSize.height / 2),
      );
      expect(
        find.descendant(
          of: find.widgetWithText(ListTile, 'Emergency fund'),
          matching: find.byIcon(Icons.check),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Laptop').last);
      await tester.pumpAndSettle();
      await save(tester);
      final row = (await context.transactions.getAllTransactions()).single;
      expect(row.savingsGoalId, goalId);
      expect(await context.savings.balanceMinor(goalId), 12550);
      expect(
        await tester.runAsync(
          () => context.savings.watchContributions(goalId).first,
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);

      await openForm(tester, editing: row);
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      await tester.ensureVisible(picker);
      await tester.tap(picker);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.widgetWithText(ListTile, 'Laptop'),
          matching: find.byIcon(Icons.check),
        ),
        findsOneWidget,
      );
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(find.text('Select Savings Goal'), findsNothing);
      expect(
        find.descendant(of: picker, matching: find.text('Laptop')),
        findsOneWidget,
      );
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await save(tester);
      expect(
        (await context.transactions.getAllTransactions()).single.savingsGoalId,
        isNull,
      );
      expect(await context.savings.balanceMinor(goalId), 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'goal linking without any goals explains how to create one and prevents saving',
    (tester) async {
      await openForm(tester);
      final toggle = find.byKey(const Key('transaction-goal-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('Create Savings Goal'), findsOneWidget);
      await save(tester, close: false);
      expect(find.text('Please select a savings goal'), findsOneWidget);
      expect(await context.transactions.getAllTransactions(), isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );
}
