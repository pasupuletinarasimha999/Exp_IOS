import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:expense_tracker/data/local/database.dart';
import 'package:expense_tracker/data/remote/drive_sync_manager.dart';
import 'package:expense_tracker/data/repositories/auth_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/test_context.dart';

class _GoogleAccount implements GoogleSignInAccount {
  @override
  final String email;
  _GoogleAccount(this.email);
  @override
  String? get displayName => 'Test User';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _seed(TestContext context) async {
  final timestamp = DateTime(2026, 11, 14).millisecondsSinceEpoch;
  await context.transactions.insertTransaction(
    TransactionsCompanion.insert(
      title: 'Local transaction',
      amount: 50,
      type: 'EXPENSE',
      category: 'Local category',
      timestamp: timestamp,
      lastProcessedDate: timestamp,
      effectiveFromTimestamp: timestamp,
    ),
  );
  await context.categories.insertCategory(
    CategoriesCompanion.insert(
      name: 'Local category',
      isCustom: const Value(true),
    ),
  );
  final tripId = await context.trips.insertTrip(
    TripsCompanion.insert(
      name: 'Local trip',
      startDate: timestamp,
      endDate: timestamp,
    ),
  );
  await context.expenses.insertExpense(
    TripExpensesCompanion.insert(
      tripId: tripId,
      category: 'Hotel',
      title: 'Local hotel',
      amount: 100,
      date: timestamp,
    ),
  );
  final goalId = await context.savings.saveGoal(name: 'Local savings goal', targetMinor: 100000);
  await context.savings.addContribution(goalId: goalId, amountMinor: 12345, note: 'First deposit');
}

Future<Map<String, dynamic>> _snapshot(TestContext context) async => {
  'transactions': (await context.transactions.getAllTransactions())
      .map((row) => row.toJson())
      .toList(),
  'categories': (await context.categories.getAllCategoriesSync())
      .map((row) => row.toJson())
      .toList(),
  'trips': (await context.trips.getAllTripsSync())
      .map((row) => row.toJson())
      .toList(),
  'tripExpenses': (await context.expenses.getAllExpensesSync())
      .map((row) => row.toJson())
      .toList(),
  'savingsGoals': (await context.db.select(context.db.savingsGoals).get()).map((row) => row.toJson()).toList(),
  'savingsContributions': (await context.db.select(context.db.savingsContributions).get()).map((row) => row.toJson()).toList(),
};

Map<String, dynamic> _cloudPayload(Map<String, dynamic> local) {
  final payload = jsonDecode(jsonEncode(local)) as Map<String, dynamic>;
  payload['userEmail'] = 'new@example.com';
  payload['currencySymbol'] = '₹';
  (payload['transactions'] as List).first['title'] = 'Cloud transaction';
  payload['categories'] = [(payload['categories'] as List).last];
  (payload['categories'] as List).first['name'] = 'Cloud category';
  (payload['trips'] as List).first['name'] = 'Cloud trip';
  return payload;
}

MockClient _backupClient(FutureOr<Map<String, dynamic>> Function() payload) {
  return MockClient((request) async {
    if (request.url.queryParameters['alt'] == 'media') {
      return http.Response(
        jsonEncode(await payload()),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }
    return http.Response('{"files":[{"id":"backup"}]}', 200);
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestContext context;
  tearDown(() async => context.close());

  for (final status in [401, 403, 500]) {
    test(
      'HTTP $status during backup lookup leaves every local table intact',
      () async {
        var uploads = 0;
        context = await TestContext.create(
          email: 'old@example.com',
          client: MockClient((request) async {
            if (request.method != 'GET') uploads++;
            return http.Response('lookup failed', status);
          }),
        );
        await _seed(context);
        final before = await _snapshot(context);
        expect(
          await context.sync.pullUserData('new@example.com'),
          isA<CloudSyncError>(),
        );
        expect(await _snapshot(context), before);
        expect(context.preferences.userEmail, 'old@example.com');
        expect(uploads, 0);
      },
    );
  }

  for (final listing in ['{}', '{"files":[{}]}']) {
    test('malformed Drive listing $listing preserves local data', () async {
      context = await TestContext.create(
        email: 'old@example.com',
        client: MockClient((_) async => http.Response(listing, 200)),
      );
      await _seed(context);
      final before = await _snapshot(context);
      expect(
        await context.sync.pullUserData('new@example.com'),
        isA<CloudSyncError>(),
      );
      expect(await _snapshot(context), before);
    });
  }

  test(
    'malformed rows are validated before any local table is replaced',
    () async {
      late Map<String, dynamic> payload;
      context = await TestContext.create(
        email: 'old@example.com',
        client: _backupClient(() => payload),
      );
      await _seed(context);
      final before = await _snapshot(context);
      payload = _cloudPayload(before);
      payload['tripExpenses'] = [
        {'id': 1, 'title': 'Incomplete expense'},
      ];
      expect(
        await context.sync.pullUserData('new@example.com'),
        isA<CloudSyncError>(),
      );
      expect(await _snapshot(context), before);
    },
  );

  test('incomplete backup cannot be interpreted as an empty account', () async {
    context = await TestContext.create(
      email: 'old@example.com',
      client: _backupClient(() => {'categories': []}),
    );
    await _seed(context);
    final before = await _snapshot(context);
    expect(
      await context.sync.pullUserData('new@example.com'),
      isA<CloudSyncError>(),
    );
    expect(await _snapshot(context), before);
  });

  test('database failure during restore rolls back all four tables', () async {
    late Map<String, dynamic> payload;
    context = await TestContext.create(
      email: 'old@example.com',
      client: _backupClient(() => payload),
    );
    await _seed(context);
    final before = await _snapshot(context);
    payload = _cloudPayload(before);
    await context.db.customStatement(
      "CREATE TRIGGER reject_restore BEFORE INSERT ON transactions "
      "WHEN NEW.title = 'Cloud transaction' BEGIN SELECT RAISE(ABORT, 'test failure'); END",
    );
    expect(
      await context.sync.pullUserData('new@example.com'),
      isA<CloudSyncError>(),
    );
    expect(await _snapshot(context), before);
  });

  test(
    'successful restore replaces categories and restores the currency code',
    () async {
      late Map<String, dynamic> payload;
      context = await TestContext.create(
        email: 'old@example.com',
        client: _backupClient(() => payload),
      );
      await _seed(context);
      payload = _cloudPayload(await _snapshot(context));
      expect(
        await context.sync.pullUserData('new@example.com'),
        isA<CloudSyncSuccess>(),
      );
      expect(
        (await context.transactions.getAllTransactions()).single.title,
        'Cloud transaction',
      );
      expect(
        (await context.categories.getAllCategoriesSync()).single.name,
        'Cloud category',
      );
      expect((await context.trips.getAllTripsSync()).single.name, 'Cloud trip');
      expect((await context.savings.watchGoals().first).single.savedMinor, 12345);
      expect(context.preferences.currencyCode, 'INR');
      expect(context.preferences.currencySymbol, '₹');
    },
  );

  test('legacy backup without trips restores successfully', () async {
    late Map<String, dynamic> payload;
    context = await TestContext.create(
      email: 'old@example.com',
      client: _backupClient(() => payload),
    );
    await _seed(context);
    payload = _cloudPayload(await _snapshot(context))
      ..remove('trips')
      ..remove('tripExpenses');
    expect(
      await context.sync.pullUserData('new@example.com'),
      isA<CloudSyncSuccess>(),
    );
    expect(await context.trips.getAllTripsSync(), isEmpty);
    expect(await context.expenses.getAllExpensesSync(), isEmpty);
  });

  test('legacy backup without savings restores with empty goals', () async {
    late Map<String, dynamic> payload;
    context = await TestContext.create(email: 'old@example.com', client: _backupClient(() => payload));
    await _seed(context);
    payload = _cloudPayload(await _snapshot(context))..remove('savingsGoals')..remove('savingsContributions');
    expect(await context.sync.pullUserData('new@example.com'), isA<CloudSyncSuccess>());
    expect(await context.savings.watchGoals().first, isEmpty);
    expect(await context.db.select(context.db.savingsContributions).get(), isEmpty);
  });

  test('orphan savings entries reject the entire restore before changing local data', () async {
    late Map<String, dynamic> payload;
    context = await TestContext.create(email: 'old@example.com', client: _backupClient(() => payload));
    await _seed(context);
    final before = await _snapshot(context);
    payload = _cloudPayload(before);
    (payload['savingsContributions'] as List).first['goalId'] = 999;
    expect(await context.sync.pullUserData('new@example.com'), isA<CloudSyncError>());
    expect(await _snapshot(context), before);
  });

  test('incomplete version 2 backup cannot erase local savings', () async {
    late Map<String, dynamic> payload;
    context = await TestContext.create(email: 'old@example.com', client: _backupClient(() => payload));
    await _seed(context);
    final before = await _snapshot(context);
    payload = _cloudPayload(before)..['backupVersion'] = 2;
    payload.remove('savingsContributions');
    expect(await context.sync.pullUserData('new@example.com'), isA<CloudSyncError>());
    expect(await _snapshot(context), before);
  });

  test('Drive upload and restore round trip includes goals and contribution history', () async {
    late Map<String, dynamic> uploaded;
    context = await TestContext.create(email: 'old@example.com', loggedIn: true, client: MockClient((request) async {
      if (request.method != 'GET') {
        uploaded = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response('{}', 200);
      }
      if (request.url.queryParameters['alt'] == 'media') return http.Response(jsonEncode(uploaded), 200);
      return http.Response('{"files":[{"id":"backup"}]}', 200);
    }));
    await _seed(context);
    await context.sync.pauseAutoSync();
    final before = await _snapshot(context);
    expect(await context.sync.pushUserData('old@example.com'), isTrue);
    expect(uploaded['backupVersion'], 3);
    expect(uploaded['savingsGoals'], hasLength(1));
    final goal = (await context.savings.watchGoals().first).single;
    await context.savings.addContribution(goalId: goal.goal.id, amountMinor: 500);
    expect(await context.sync.pullUserData('old@example.com'), isA<CloudSyncSuccess>());
    expect(await _snapshot(context), before);
  });

  test('backup round trip preserves future-dated goal savings and withdrawals funded by them', () async {
    late Map<String, dynamic> uploaded;
    context = await TestContext.create(email: 'old@example.com', loggedIn: true, client: MockClient((request) async {
      if (request.method != 'GET') {
        uploaded = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response('{}', 200);
      }
      if (request.url.queryParameters['alt'] == 'media') return http.Response(jsonEncode(uploaded), 200);
      return http.Response('{"files":[{"id":"backup"}]}', 200);
    }));
    final goal = await context.savings.saveGoal(name: 'Laptop', targetMinor: 100000);
    final timestamp = DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch;
    await context.repository.insertTransaction(TransactionsCompanion.insert(title: 'Saving for laptop', amount: 100,
      type: 'EXPENSE', category: 'Savings', timestamp: timestamp, lastProcessedDate: timestamp,
      effectiveFromTimestamp: timestamp, savingsGoalId: Value(goal)));
    await context.savings.addContribution(goalId: goal, amountMinor: -2500);
    await context.sync.pauseAutoSync();
    expect(await context.sync.pushUserData('old@example.com'), isTrue);
    await context.savings.deleteGoal(goal);
    expect(await context.sync.pullUserData('old@example.com'), isA<CloudSyncSuccess>());
    expect(await context.savings.balanceMinor(goal), 7500);
    expect((await context.transactions.getAllTransactions()).single.savingsGoalId, goal);
    expect(await context.savings.watchHistory(goal).first, hasLength(2));
  });

  test('orphan transaction goal links reject restore without changing any local records', () async {
    late Map<String, dynamic> payload;
    context = await TestContext.create(email: 'old@example.com', client: _backupClient(() => payload));
    await _seed(context);
    final before = await _snapshot(context);
    payload = _cloudPayload(before);
    (payload['transactions'] as List).first['savingsGoalId'] = 999;
    expect(await context.sync.pullUserData('new@example.com'), isA<CloudSyncError>());
    expect(await _snapshot(context), before);
  });

  test('failed account switch keeps the prior owner and disables automatic uploads', () async {
    var requests = 0;
    context = await TestContext.create(
      email: 'old@example.com',
      client: MockClient((_) async {
        requests++;
        return http.Response('download failed', 500);
      }),
    );
    await _seed(context);
    final before = await _snapshot(context);
    final auth = AuthRepository(context.preferences, context.sync);
    await expectLater(
      auth.handleGoogleSignIn(_GoogleAccount('new@example.com')),
      throwsStateError,
    );
    expect(context.preferences.userEmail, 'old@example.com');
    expect(context.preferences.isLoggedIn, isFalse);
    expect(await _snapshot(context), before);
    context.sync.scheduleDebouncedPush('new@example.com', delay: Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(requests, 1);
  });

  test(
    'a new account without a backup gets no previous-account data',
    () async {
      context = await TestContext.create(email: 'old@example.com');
      await _seed(context);
      final auth = AuthRepository(context.preferences, context.sync);
      await auth.handleGoogleSignIn(_GoogleAccount('new@example.com'));
      expect(context.preferences.userEmail, 'new@example.com');
      expect(context.preferences.isLoggedIn, isTrue);
      expect(await context.transactions.getAllTransactions(), isEmpty);
      expect(await context.trips.getAllTripsSync(), isEmpty);
      expect(await context.expenses.getAllExpensesSync(), isEmpty);
      expect(await context.savings.watchGoals().first, isEmpty);
      expect(
        (await context.categories.getAllCategoriesSync()).any(
          (row) => row.isCustom,
        ),
        isFalse,
      );
    },
  );

  test(
    'first sign-in keeps existing offline data when there is no backup',
    () async {
      context = await TestContext.create();
      await _seed(context);
      final before = await _snapshot(context);
      await AuthRepository(
        context.preferences,
        context.sync,
      ).handleGoogleSignIn(_GoogleAccount('new@example.com'));
      expect(await _snapshot(context), before);
      expect(context.preferences.userEmail, 'new@example.com');
      expect(context.preferences.isLoggedIn, isTrue);
    },
  );

  test(
    'same account without a cloud backup keeps its offline records',
    () async {
      context = await TestContext.create(email: 'old@example.com');
      await _seed(context);
      final before = await _snapshot(context);
      expect(
        await context.sync.pullUserData('old@example.com'),
        isA<CloudSyncSuccess>(),
      );
      expect(await _snapshot(context), before);
    },
  );

  test('failed upload lookup does not create a second backup', () async {
    var uploads = 0;
    context = await TestContext.create(
      email: 'old@example.com',
      loggedIn: true,
      client: MockClient((request) async {
        if (request.method != 'GET') uploads++;
        return http.Response('lookup failed', 500);
      }),
    );
    await _seed(context);
    expect(await context.sync.pushUserData('old@example.com'), isFalse);
    expect(uploads, 0);
  });

  test(
    'sign-out waits for pending backup before clearing the login flag',
    () async {
      var uploads = 0;
      context = await TestContext.create(
        email: 'old@example.com',
        loggedIn: true,
        client: MockClient((request) async {
          if (request.method == 'GET') {
            return http.Response('{"files":[{"id":"backup"}]}', 200);
          }
          uploads++;
          expect(context.preferences.isLoggedIn, isTrue);
          final payload = jsonDecode(request.body) as Map<String, dynamic>;
          expect(payload['userEmail'], 'old@example.com');
          expect(payload['currencyCode'], 'USD');
          return http.Response('{}', 200);
        }),
      );
      await _seed(context);
      context.sync.scheduleDebouncedPush('old@example.com');
      await AuthRepository(context.preferences, context.sync).logout();
      expect(uploads, 1);
      expect(context.preferences.isLoggedIn, isFalse);
    },
  );

  test('account change waits until an in-flight upload is finished', () async {
    final started = Completer<void>();
    final release = Completer<http.Response>();
    context = await TestContext.create(
      email: 'old@example.com',
      loggedIn: true,
      client: MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response('{"files":[{"id":"backup"}]}', 200);
        }
        started.complete();
        return release.future;
      }),
    );
    await _seed(context);
    final upload = context.sync.pushUserData('old@example.com');
    await started.future;
    var paused = false;
    final pause = context.sync.pauseAutoSync().then((_) => paused = true);
    await Future<void>.delayed(Duration.zero);
    expect(paused, isFalse);
    release.complete(http.Response('{}', 200));
    expect(await upload, isTrue);
    await pause;
    expect(paused, isTrue);
  });
}
