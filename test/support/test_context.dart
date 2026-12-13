import 'package:drift/native.dart';
import 'package:expense_tracker/data/local/daos/category_dao.dart';
import 'package:expense_tracker/data/local/daos/transaction_dao.dart';
import 'package:expense_tracker/data/local/daos/trip_dao.dart';
import 'package:expense_tracker/data/local/daos/trip_expense_dao.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:expense_tracker/data/preferences/user_preferences.dart';
import 'package:expense_tracker/data/remote/drive_sync_manager.dart';
import 'package:expense_tracker/data/repositories/transaction_repository.dart';
import 'package:expense_tracker/data/repositories/savings_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class TestContext {
  final AppDatabase db;
  final UserPreferences preferences;
  late final transactions = TransactionDao(db);
  late final categories = CategoryDao(db);
  late final trips = TripDao(db);
  late final expenses = TripExpenseDao(db);
  late final DriveSyncManager sync;
  late final TransactionRepository repository;
  late final savings = SavingsRepository(db, preferences, sync);

  TestContext._(this.db, this.preferences, http.Client client) {
    sync = DriveSyncManager(
      transactionDao: transactions,
      categoryDao: categories,
      tripDao: trips,
      tripExpenseDao: expenses,
      preferences: preferences,
      getAccessToken: (_) async => 'test-token',
      client: client,
    );
    repository = TransactionRepository(transactions, preferences, sync);
  }

  static Future<TestContext> create({
    http.Client? client,
    String email = '',
    bool loggedIn = false,
  }) async {
    SharedPreferences.setMockInitialValues({
      'key_user_email': email,
      'key_user_logged_in': loggedIn,
    });
    return TestContext._(
      AppDatabase.forTesting(NativeDatabase.memory()),
      await UserPreferences.init(),
      client ?? MockClient((_) async => http.Response('{"files":[]}', 200)),
    );
  }

  Future<void> close() async {
    sync.dispose();
    await db.close();
  }
}
