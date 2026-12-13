import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app_providers.dart';
import '../../core/utils/currency_utils.dart';
import 'savings_providers.dart';

class SavingsOverviewCard extends ConsumerWidget {
  const SavingsOverviewCard({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final goals = ref.watch(savingsGoalsProvider);
    final symbol = ref.watch(currencySymbolProvider);
    return Card(
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        leading: Icon(
          Icons.savings_outlined,
          color: Theme.of(context).colorScheme.primary,
        ),
        title: const Text(
          'Savings Goals',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        subtitle: goals.when(
          loading: () => const Text('Loading savings…'),
          error: (_, _) => const Text('View and manage your savings'),
          data: (items) => Text(
            items.isEmpty
                ? 'Set a target and start saving'
                : '${CurrencyUtils.formatAmount(items.fold<int>(0, (sum, item) => sum + item.savedMinor) / 100, symbol)} saved · ${items.length} goals',
          ),
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => context.push('/goals'),
      ),
    );
  }
}
