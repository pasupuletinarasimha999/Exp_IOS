import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_providers.dart';
import '../../data/repositories/savings_repository.dart';

final savingsGoalsProvider = StreamProvider<List<GoalProgress>>(
  (ref) => ref.watch(savingsRepositoryProvider).watchGoals(),
);

final goalContributionsProvider = StreamProvider.autoDispose
    .family<List<GoalHistoryEntry>, int>(
      (ref, id) => ref.watch(savingsRepositoryProvider).watchHistory(id),
    );

int? parseSavingsAmount(String text) {
  final value = text.trim().replaceAll(',', '');
  if (!RegExp(r'^\d{1,12}(?:\.\d{1,2})?$').hasMatch(value)) return null;
  final parts = value.split('.');
  final minor =
      int.parse(parts.first) * 100 +
      (parts.length == 2 ? int.parse(parts.last.padRight(2, '0')) : 0);
  return minor > 0 ? minor : null;
}
