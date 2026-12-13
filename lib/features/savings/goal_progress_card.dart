import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../core/utils/currency_utils.dart';
import '../../data/repositories/savings_repository.dart';

class GoalProgressCard extends StatelessWidget {
  final GoalProgress progress;
  final String symbol;
  final VoidCallback? onTap;
  const GoalProgressCard({
    super.key,
    required this.progress,
    required this.symbol,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    String money(int amount) =>
        CurrencyUtils.formatAmount(amount / 100, symbol);
    final deadline = progress.goal.targetDate == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(progress.goal.targetDate!);
    final now = DateTime.now();
    final overdue =
        deadline != null &&
        deadline.isBefore(DateTime(now.year, now.month, now.day)) &&
        !progress.isComplete;
    final monthly = progress.monthlyContributionMinor(now);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    progress.isComplete
                        ? Icons.verified_outlined
                        : Icons.savings_outlined,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      progress.goal.name,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  if (onTap != null) const Icon(Icons.chevron_right),
                ],
              ),
              const SizedBox(height: 16),
              Text(
                money(progress.savedMinor),
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              Text('saved of ${money(progress.goal.targetMinor)}'),
              const SizedBox(height: 12),
              Semantics(
                label: '${(progress.fraction * 100).round()} percent saved',
                child: LinearProgressIndicator(
                  value: progress.fraction,
                  minHeight: 8,
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                progress.isComplete
                    ? 'Goal reached!'
                    : '${money(progress.remainingMinor)} left · ${(progress.fraction * 100).toStringAsFixed(0)}% saved',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              if (deadline != null) ...[
                const SizedBox(height: 8),
                Text(
                  '${overdue ? 'Target date passed' : 'Target'}: ${DateFormat.yMMMd().format(deadline)}',
                  style: TextStyle(
                    color: overdue ? theme.colorScheme.error : null,
                  ),
                ),
              ],
              if (monthly != null) ...[
                const SizedBox(height: 6),
                Text(
                  'Set aside ${money(monthly)} per month to reach your target.',
                  style: theme.textTheme.bodySmall,
                ),
                Text(
                  'Including this month and your target month.',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
