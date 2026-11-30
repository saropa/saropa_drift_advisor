// Tests for [MutationTracker]: long-poll wait semantics and mutation capture wiring.
//
// Regression: idle `/api/mutations` long-poll must complete on timeout without
// treating the expected TimeoutException as a loggable error (VM overhead).

import 'package:saropa_drift_advisor/src/server/mutation_tracker.dart';
import 'package:saropa_drift_advisor/src/server/server_constants.dart';
import 'package:test/test.dart';

void main() {
  group('MutationTracker.waitForAnyEvent', () {
    test(
      'completes normally when timeout elapses with no mutations (idle long-poll)',
      () async {
        final tracker = MutationTracker();
        // Short timeout: exercises TimeoutException path used when no INSERT/UPDATE/DELETE
        // arrives before the long-poll deadline. Must complete without throwing.
        await expectLater(
          tracker.waitForAnyEvent(const Duration(milliseconds: 1)),
          completes,
        );
      },
    );

    test(
      'completes before deadline when a mutation is recorded first',
      () async {
        final tracker = MutationTracker();
        final longWait = tracker.waitForAnyEvent(const Duration(seconds: 30));

        await tracker.captureFromWriteQuery(
          originalWrite: (_) async {},
          readQuery: (_) async => <Map<String, dynamic>>[
            <String, dynamic>{'id': 1},
          ],
          sql: 'INSERT INTO t (id) VALUES (1)',
        );

        await expectLater(longWait, completes);
        expect(tracker.latestId, greaterThan(0));
      },
    );
  });

  group('MutationTracker insert capture', () {
    test(
      'finds new row via pre-insert max rowid, not last_insert_rowid()',
      () async {
        final tracker = MutationTracker();
        final seen = <String>[];
        await tracker.captureFromWriteQuery(
          originalWrite: (_) async {},
          // Read callback stands in for a separate read connection, where
          // last_insert_rowid() would be meaningless.
          readQuery: (sql) async {
            seen.add(sql);
            if (sql.contains('MAX(rowid)')) {
              return <Map<String, dynamic>>[
                <String, dynamic>{'m': 7},
              ];
            }
            return <Map<String, dynamic>>[
              <String, dynamic>{'id': 8},
            ];
          },
          sql: 'INSERT INTO t (id) VALUES (8)',
        );
        expect(seen.any((q) => q.contains('last_insert_rowid')), isFalse);
        expect(seen.any((q) => q.contains('rowid > 7')), isTrue);
      },
    );
  });

  group('MutationTracker bounded capture', () {
    test(
      'clips broad UPDATE capture to the row cap and flags truncation',
      () async {
        final tracker = MutationTracker();
        // Reader returns more rows than the cap for any WHERE-based select.
        final big = List<Map<String, dynamic>>.generate(
          ServerConstants.mutationCaptureMaxRows + 1,
          (i) => <String, dynamic>{'id': i},
        );
        final snap = await tracker.captureFromWriteQuery(
          originalWrite: (_) async {},
          readQuery: (sql) async =>
              sql.contains('table_info') ? <Map<String, dynamic>>[] : big,
          sql: 'UPDATE t SET a = 1 WHERE 1=1',
        );
        expect(snap!.truncated, isTrue);
        expect(snap.beforeRows!.length, ServerConstants.mutationCaptureMaxRows);
        expect(snap.afterRows!.length, ServerConstants.mutationCaptureMaxRows);
        expect(tracker.eventsSince(0).single.toJson()['truncated'], isTrue);
      },
    );

    test('evicts oldest events once the byte budget is exceeded', () async {
      final tracker = MutationTracker();
      // ~2 MB per event (before + after); budget is 8 MB so far fewer than 30 stay.
      final payload = 'x' * (1024 * 1024);
      for (var i = 0; i < 30; i++) {
        await tracker.captureFromWriteQuery(
          originalWrite: (_) async {},
          readQuery: (sql) async => sql.contains('table_info')
              ? <Map<String, dynamic>>[]
              : <Map<String, dynamic>>[
                  <String, dynamic>{'v': payload},
                ],
          sql: 'DELETE FROM t WHERE id = $i',
        );
      }
      expect(tracker.eventsSince(0).length, lessThan(10));
      // Newest event is always retained.
      expect(tracker.eventsSince(0).last.id, tracker.latestId);
    });
  });
}
