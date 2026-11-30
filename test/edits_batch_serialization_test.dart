// Regression test: concurrent EditsBatchHandler.runValidatedBatchStatements
// calls must not interleave their BEGIN..COMMIT windows on the shared
// write connection (BUG_INFRA_EDITS_BATCH_TRANSACTION_RACE).

import 'package:saropa_drift_advisor/src/server/edits_batch_handler.dart';
import 'package:saropa_drift_advisor/src/server/server_context.dart';
import 'package:test/test.dart';

void main() {
  test('overlapping batches serialize their transactions', () async {
    final log = <String>[];
    final ctx = ServerContext(
      query: (_) async => <Map<String, dynamic>>[],
      writeQuery: (String sql) async {
        log.add(sql);
        // Yield so an unserialized second batch would get to interleave.
        await Future<void>.delayed(const Duration(milliseconds: 2));
      },
    );
    final handler = EditsBatchHandler(ctx);

    await Future.wait(<Future<void>>[
      handler.runValidatedBatchStatements(<String>[
        'UPDATE t SET v = 1 WHERE id = 1',
        'UPDATE t SET v = 2 WHERE id = 1',
      ]),
      handler.runValidatedBatchStatements(<String>[
        'UPDATE t SET v = 999 WHERE id = 1',
      ]),
    ]);

    // Each BEGIN must be followed by its own statements and COMMIT before the
    // next BEGIN appears.
    expect(log, <String>[
      'BEGIN IMMEDIATE;',
      'UPDATE t SET v = 1 WHERE id = 1;',
      'UPDATE t SET v = 2 WHERE id = 1;',
      'COMMIT;',
      'BEGIN IMMEDIATE;',
      'UPDATE t SET v = 999 WHERE id = 1;',
      'COMMIT;',
    ]);
  });

  test('failed BEGIN does not emit ROLLBACK', () async {
    final log = <String>[];
    final ctx = ServerContext(
      query: (_) async => <Map<String, dynamic>>[],
      writeQuery: (String sql) async {
        log.add(sql);
        if (sql.startsWith('BEGIN')) throw StateError('busy');
      },
    );
    final handler = EditsBatchHandler(ctx);

    await expectLater(
      handler.runValidatedBatchStatements(<String>[
        'UPDATE t SET v = 1 WHERE id = 1',
      ]),
      throwsStateError,
    );
    // A ROLLBACK here would discard another request's open transaction.
    expect(log, <String>['BEGIN IMMEDIATE;']);
  });

  test('a failing write does not block later writers', () async {
    final ctx = ServerContext(query: (_) async => <Map<String, dynamic>>[]);
    await expectLater(
      ctx.runExclusiveWrite<void>(() async => throw StateError('x')),
      throwsStateError,
    );
    expect(await ctx.runExclusiveWrite<int>(() async => 7), 7);
  });
}
