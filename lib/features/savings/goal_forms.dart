import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app_providers.dart';
import '../../core/utils/currency_utils.dart';
import '../../data/local/database.dart';
import 'savings_providers.dart';

Future<void> showGoalForm(BuildContext context, {SavingsGoal? goal}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _GoalForm(goal: goal),
    );

Future<void> showContributionForm(
  BuildContext context,
  int goalId, {
  bool withdraw = false,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) => _ContributionForm(goalId: goalId, withdraw: withdraw),
);

class _GoalForm extends ConsumerStatefulWidget {
  final SavingsGoal? goal;
  const _GoalForm({this.goal});
  @override
  ConsumerState<_GoalForm> createState() => _GoalFormState();
}

class _GoalFormState extends ConsumerState<_GoalForm> {
  final _formKey = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.goal?.name ?? '');
  late final _target = TextEditingController(
    text: widget.goal == null
        ? ''
        : (widget.goal!.targetMinor / 100).toStringAsFixed(2),
  );
  late DateTime? _date = widget.goal?.targetDate == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(widget.goal!.targetDate!);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _target.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !_formKey.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref
          .read(savingsRepositoryProvider)
          .saveGoal(
            id: widget.goal?.id,
            name: _name.text,
            targetMinor: parseSavingsAmount(_target.text)!,
            targetDate: _date,
          );
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Could not save this goal. Please try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final symbol = ref.watch(currencySymbolProvider);
    return _FormSheet(
      title: widget.goal == null ? 'New Savings Goal' : 'Edit Savings Goal',
      saving: _saving,
      child: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextFormField(
              controller: _name,
              enabled: !_saving,
              maxLength: 100,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'Goal name',
                hintText: 'Emergency fund, laptop, new home…',
              ),
              validator: (value) => value == null || value.trim().isEmpty
                  ? 'Enter a goal name'
                  : null,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _target,
              enabled: !_saving,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: 'Target amount',
                prefixText: '$symbol ',
              ),
              validator: (value) => parseSavingsAmount(value ?? '') == null
                  ? 'Enter a positive amount with up to 2 decimals'
                  : null,
            ),
            const SizedBox(height: 12),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.event_outlined),
              title: const Text('Target date (optional)'),
              subtitle: Text(
                _date == null
                    ? 'No deadline'
                    : DateFormat.yMMMd().format(_date!),
              ),
              trailing: _date == null
                  ? const Icon(Icons.chevron_right)
                  : IconButton(
                      tooltip: 'Clear target date',
                      onPressed: _saving
                          ? null
                          : () => setState(() => _date = null),
                      icon: const Icon(Icons.close),
                    ),
              onTap: _saving
                  ? null
                  : () async {
                      final now = DateTime.now();
                      final today = DateTime(now.year, now.month, now.day);
                      final initial = _date ?? today;
                      final first = initial.isBefore(today) ? initial : today;
                      final date = await showDatePicker(
                        context: context,
                        initialDate: initial,
                        firstDate: first,
                        lastDate: DateTime(math.max(2100, initial.year + 1)),
                      );
                      if (date != null && mounted) setState(() => _date = date);
                    },
            ),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _saving ? null : _save,
              child: Text(_saving ? 'Saving…' : 'Save Goal'),
            ),
          ],
        ),
      ),
    );
  }
}

class _ContributionForm extends ConsumerStatefulWidget {
  final int goalId;
  final bool withdraw;
  const _ContributionForm({required this.goalId, required this.withdraw});
  @override
  ConsumerState<_ContributionForm> createState() => _ContributionFormState();
}

class _ContributionFormState extends ConsumerState<_ContributionForm> {
  final _formKey = GlobalKey<FormState>();
  final _amount = TextEditingController();
  final _note = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !_formKey.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final amount = parseSavingsAmount(_amount.text)!;
      await ref
          .read(savingsRepositoryProvider)
          .addContribution(
            goalId: widget.goalId,
            amountMinor: widget.withdraw ? -amount : amount,
            note: _note.text,
          );
      if (mounted) Navigator.pop(context);
    } on StateError catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = error.message.toString();
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Could not save this entry. Please try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final symbol = ref.watch(currencySymbolProvider);
    final goals = ref.watch(savingsGoalsProvider).valueOrNull;
    final goal = goals
        ?.where((item) => item.goal.id == widget.goalId)
        .firstOrNull;
    return _FormSheet(
      title: widget.withdraw ? 'Withdraw Savings' : 'Add Savings',
      saving: _saving,
      child: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (goal != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  '${goal.goal.name} · ${CurrencyUtils.formatAmount(goal.savedMinor / 100, symbol)} saved',
                ),
              ),
            TextFormField(
              controller: _amount,
              enabled: !_saving,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: 'Amount',
                prefixText: '$symbol ',
              ),
              validator: (value) {
                final amount = parseSavingsAmount(value ?? '');
                if (amount == null) {
                  return 'Enter a positive amount with up to 2 decimals';
                }
                if (widget.withdraw && goal != null && amount > goal.savedMinor) {
                  return 'Amount exceeds your saved balance';
                }
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _note,
              enabled: !_saving,
              maxLength: 200,
              decoration: const InputDecoration(labelText: 'Note (optional)'),
            ),
            const SizedBox(height: 8),
            const Text(
              'This records money set aside or taken back. Your income and expense totals stay the same.',
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _saving ? null : _save,
              child: Text(
                _saving
                    ? 'Saving…'
                    : widget.withdraw
                    ? 'Record Withdrawal'
                    : 'Add Savings',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FormSheet extends StatelessWidget {
  final String title;
  final Widget child;
  final bool saving;
  const _FormSheet({
    required this.title,
    required this.child,
    required this.saving,
  });
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving,
    child: SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        24,
        24,
        24,
        MediaQuery.viewInsetsOf(context).bottom + 24,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 20),
          child,
        ],
      ),
    ),
  );
}
