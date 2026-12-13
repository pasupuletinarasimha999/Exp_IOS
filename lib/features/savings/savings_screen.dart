import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../app_providers.dart';
import '../../core/utils/currency_utils.dart';
import 'goal_forms.dart';
import 'goal_progress_card.dart';
import 'savings_providers.dart';

class SavingsScreen extends ConsumerWidget {
  const SavingsScreen({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final goals = ref.watch(savingsGoalsProvider);
    final symbol = ref.watch(currencySymbolProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Savings Goals')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => showGoalForm(context),
        icon: const Icon(Icons.add),
        label: const Text('New Goal'),
      ),
      body: goals.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, _) =>
            _ErrorState(onRetry: () => ref.invalidate(savingsGoalsProvider)),
        data: (items) {
          if (items.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.savings_outlined,
                      size: 64,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Give your savings a purpose',
                      style: Theme.of(context).textTheme.titleLarge,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Plan for a laptop, an emergency fund, or anything that matters to you. Add money and watch your progress.',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 20),
                    FilledButton(
                      onPressed: () => showGoalForm(context),
                      child: const Text('Create Your First Goal'),
                    ),
                  ],
                ),
              ),
            );
          }
          final total = items.fold<int>(
            0,
            (sum, item) => sum + item.savedMinor,
          );
          final completed = items.where((item) => item.isComplete).length;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 100),
            children: [
              Padding(
                padding: const EdgeInsets.all(8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Total set aside'),
                    Text(
                      CurrencyUtils.formatAmount(total / 100, symbol),
                      style: Theme.of(context).textTheme.headlineMedium
                          ?.copyWith(fontWeight: FontWeight.bold),
                    ),
                    Text(
                      '${items.length - completed} active · $completed reached',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              ...items.map(
                (item) => Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: GoalProgressCard(
                    progress: item,
                    symbol: symbol,
                    onTap: () => context.push('/goals/${item.goal.id}'),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class GoalDetailScreen extends ConsumerStatefulWidget {
  final int goalId;
  const GoalDetailScreen({super.key, required this.goalId});
  @override
  ConsumerState<GoalDetailScreen> createState() => _GoalDetailScreenState();
}

class _GoalDetailScreenState extends ConsumerState<GoalDetailScreen> {
  bool _deleting = false;

  Future<void> _delete(String name) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Savings Goal?'),
        content: Text(
          'Delete “$name” and its contribution history? This does not change your transactions.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() => _deleting = true);
    try {
      await ref.read(savingsRepositoryProvider).deleteGoal(widget.goalId);
      if (mounted) context.pop();
    } catch (_) {
      if (mounted) {
        setState(() => _deleting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not delete this goal. Please try again.'),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final goals = ref.watch(savingsGoalsProvider);
    final history = ref.watch(goalContributionsProvider(widget.goalId));
    final progress = goals.valueOrNull
        ?.where((item) => item.goal.id == widget.goalId)
        .firstOrNull;
    final symbol = ref.watch(currencySymbolProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Savings Goal'),
        actions: [
          if (progress != null)
            PopupMenuButton<String>(
              enabled: !_deleting,
              onSelected: (value) {
                if (value == 'edit') showGoalForm(context, goal: progress.goal);
                if (value == 'delete') _delete(progress.goal.name);
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'edit', child: Text('Edit Goal')),
                PopupMenuItem(value: 'delete', child: Text('Delete Goal')),
              ],
            ),
        ],
      ),
      body: goals.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, _) =>
            _ErrorState(onRetry: () => ref.invalidate(savingsGoalsProvider)),
        data: (_) {
          if (progress == null) {
            return const Center(
              child: Text('This savings goal no longer exists.'),
            );
          }
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              GoalProgressCard(progress: progress, symbol: symbol),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: _deleting
                        ? null
                        : () => showContributionForm(context, widget.goalId),
                    icon: const Icon(Icons.add),
                    label: const Text('Add Savings'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _deleting || progress.savedMinor <= 0
                        ? null
                        : () => showContributionForm(
                            context,
                            widget.goalId,
                            withdraw: true,
                          ),
                    icon: const Icon(Icons.remove),
                    label: const Text('Withdraw'),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              Text(
                'Contribution History',
                style: Theme.of(context).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              history.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (_, _) => _ErrorState(
                  onRetry: () =>
                      ref.invalidate(goalContributionsProvider(widget.goalId)),
                ),
                data: (entries) => entries.isEmpty
                    ? const Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Text(
                          'No savings added yet. Start with your first contribution.',
                        ),
                      )
                    : Column(
                        children: entries
                            .map(
                              (entry) => ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: Icon(
                                  entry.amountMinor > 0
                                      ? Icons.add_circle_outline
                                      : Icons.remove_circle_outline,
                                ),
                                title: Text(
                                  entry.note.isEmpty
                                      ? entry.amountMinor > 0
                                            ? 'Savings added'
                                            : 'Withdrawal'
                                      : entry.note,
                                ),
                                subtitle: Text(
                                  '${entry.transactionId == null ? '' : 'From transaction · '}${DateFormat('MMM d, yyyy · h:mm a').format(DateTime.fromMillisecondsSinceEpoch(entry.timestamp))}',
                                ),
                                trailing: Text(
                                  '${entry.amountMinor > 0 ? '+' : '−'}${CurrencyUtils.formatAmount(entry.amountMinor.abs() / 100, symbol)}',
                                ),
                              ),
                            )
                            .toList(),
                      ),
              ),
              const SizedBox(height: 24),
            ],
          );
        },
      ),
    );
  }
}

class _ErrorState extends StatelessWidget {
  final VoidCallback onRetry;
  const _ErrorState({required this.onRetry});
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            'Could not load your savings. Your data has not been changed.',
          ),
          TextButton(onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    ),
  );
}
