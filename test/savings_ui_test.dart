import 'package:expense_tracker/app_providers.dart';
import 'package:expense_tracker/features/savings/goal_forms.dart';
import 'package:expense_tracker/features/savings/goal_progress_card.dart';
import 'package:expense_tracker/features/savings/savings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'support/test_context.dart';

Future<TestContext> _context(WidgetTester tester) async =>
    (await tester.runAsync(() async {
      final context = await TestContext.create();
      await context.db.select(context.db.categories).get();
      return context;
    }))!;

void main() {
  testWidgets(
    'create goal, add savings, and withdraw through the actual forms',
    (tester) async {
      final context = await _context(tester);
      addTearDown(context.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final router = GoRouter(
        initialLocation: '/goals',
        routes: [
          GoRoute(
            path: '/goals',
            builder: (_, _) => const SavingsScreen(),
            routes: [
              GoRoute(
                path: ':id',
                builder: (_, state) => GoalDetailScreen(
                  goalId: int.parse(state.pathParameters['id']!),
                ),
              ),
            ],
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            userPreferencesProvider.overrideWithValue(context.preferences),
            savingsRepositoryProvider.overrideWithValue(context.savings),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create Your First Goal'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Goal name'),
        'New laptop',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Target amount'),
        '1000',
      );
      await tester.tap(find.text('Save Goal'));
      await tester.pumpAndSettle();
      expect(find.text('New laptop'), findsOneWidget);
      await tester.tap(find.byType(GoalProgressCard));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Add Savings'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Amount'),
        '100.25',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Add Savings').last);
      await tester.pumpAndSettle();
      expect(await context.savings.balanceMinor(1), 10025);
      expect(find.text('Savings added'), findsOneWidget);
      await tester.tap(find.text('Withdraw'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Amount'),
        '200',
      );
      await tester.tap(find.text('Record Withdrawal'));
      await tester.pumpAndSettle();
      expect(find.text('Amount exceeds your saved balance'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Amount'),
        '25.25',
      );
      await tester.tap(find.text('Record Withdrawal'));
      await tester.pumpAndSettle();
      expect(await context.savings.balanceMinor(1), 7500);
      expect(find.text('Withdrawal'), findsOneWidget);
      expect(await context.transactions.getAllTransactions(), isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'goal form rejects invalid amounts instead of creating zero targets',
    (tester) async {
      final context = await _context(tester);
      addTearDown(context.close);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            userPreferencesProvider.overrideWithValue(context.preferences),
            savingsRepositoryProvider.overrideWithValue(context.savings),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showGoalForm(context),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Goal name'),
        'Laptop',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Target amount'),
        'NaN',
      );
      await tester.tap(find.text('Save Goal'));
      await tester.pumpAndSettle();
      expect(
        find.text('Enter a positive amount with up to 2 decimals'),
        findsOneWidget,
      );
      expect(
        await tester.runAsync(() => context.savings.watchGoals().first),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );
}
