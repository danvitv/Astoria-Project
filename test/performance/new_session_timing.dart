import 'dart:async';

import 'package:drift/drift.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';

final _creation = Object();

/// Identifies the creation transaction, without counting startup's read
/// transaction or other queries on the same connection as part of the write.
class TimedChatRepo extends ChatRepo {
  TimedChatRepo(super.db, this.timing, {super.onMutationStarted});

  final NewSessionTiming timing;

  @override
  Future<T> transaction<T>(Future<T> Function() action) => runZoned(() {
    timing.request = timing.now;
    return super.transaction(() {
      timing.enter = timing.now;
      return action();
    });
  }, zoneValues: {_creation: timing});

  @override
  Future<List<ChatSession>> getByCharacterId(String charId) async {
    if (Zone.current[_creation] != timing) {
      return super.getByCharacterId(charId);
    }
    final start = timing.now;
    final result = await super.getByCharacterId(charId);
    timing.indexHydration += timing.now - start;
    return result;
  }
}

/// Client-side executor wall times include the background-isolate round trip.
/// The outer commit is distinct from nested savepoint releases in the body.
class NewSessionTiming extends QueryInterceptor {
  final _watch = Stopwatch();
  TransactionExecutor? _outer;
  int? initialReady, request, enter, commitStart, commitEnd;
  int sql = 0, indexHydration = 0;

  int get now => _watch.elapsedMicroseconds;
  bool get _inCreation => Zone.current[_creation] == this;

  void start() {
    _outer = null;
    initialReady = request = enter = commitStart = commitEnd = null;
    sql = indexHydration = 0;
    _watch
      ..reset()
      ..start();
  }

  Map<String, int> finish() {
    _watch.stop();
    return {
      'initialLoad': initialReady!,
      'prep': request! - initialReady!,
      'txnAdmission': enter! - request!,
      'txnBody': commitStart! - enter!,
      'sqlRoundTrips': sql,
      'indexHistoryHydration': indexHydration,
      'commit': commitEnd! - commitStart!,
      'postCommit': now - commitEnd!,
      'total': now,
    };
  }

  @override
  TransactionExecutor beginTransaction(QueryExecutor parent) {
    final executor = super.beginTransaction(parent);
    if (_inCreation) _outer ??= executor;
    return executor;
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    if (!_inCreation || !identical(inner, _outer)) {
      return super.commitTransaction(inner);
    }
    commitStart = now;
    await super.commitTransaction(inner);
    commitEnd = now;
  }

  Future<T> _measureSql<T>(Future<T> Function() run) async {
    if (!_inCreation) return run();
    final start = now;
    try {
      return await run();
    } finally {
      sql += now - start;
    }
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _measureSql(() => super.runSelect(executor, statement, args));

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _measureSql(() => super.runInsert(executor, statement, args));

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _measureSql(() => super.runUpdate(executor, statement, args));

  @override
  Future<void> runBatched(
    QueryExecutor executor,
    BatchedStatements statements,
  ) => _measureSql(() => super.runBatched(executor, statements));

  @override
  Future<void> runCustom(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _measureSql(() => super.runCustom(executor, statement, args));
}
