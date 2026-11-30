/**
 * Tests for resolveCallerLocation: package:/file: caller paths must map to
 * real workspace files, and anything unresolvable must yield null so the
 * checkers fall back to the table definition.
 */

import * as assert from 'assert';
import * as fs from 'fs';
import * as path from 'path';
import { resetMocks, workspace } from './vscode-mock';
import { Uri } from './vscode-mock-classes';
import { createCallerWorkspace } from './performance-provider-test-helpers';
import { resolveCallerLocation } from '../diagnostics/utils/caller-location-utils';

/** Builds a minimal query entry carrying only caller fields. */
function q(callerFile: string | undefined, callerLine = 10): any {
  return { sql: 'SELECT 1', durationMs: 1, rowCount: 0, at: 'x', callerFile, callerLine };
}

describe('resolveCallerLocation', () => {
  let root: string;

  beforeEach(() => {
    resetMocks();
    root = createCallerWorkspace(['db/contacts_dao.dart']);
    (workspace as any).workspaceFolders = [{ uri: Uri.file(root), name: 'ws', index: 0 }];
  });

  it('resolves package:<own app>/ to lib/ and converts line to 0-based', () => {
    const loc = resolveCallerLocation(q('package:myapp/db/contacts_dao.dart', 14));
    assert.ok(loc);
    assert.strictEqual(loc.uri.scheme, 'file');
    assert.strictEqual(loc.uri.fsPath, path.join(root, 'lib', 'db', 'contacts_dao.dart'));
    assert.strictEqual(loc.line, 13);
  });

  it('resolves package:<dependency>/ via package_config.json', () => {
    const dep = path.join(root, 'deps', 'other');
    fs.mkdirSync(path.join(dep, 'lib'), { recursive: true });
    fs.writeFileSync(path.join(dep, 'lib', 'x.dart'), '//');
    fs.mkdirSync(path.join(root, '.dart_tool'), { recursive: true });
    fs.writeFileSync(
      path.join(root, '.dart_tool', 'package_config.json'),
      JSON.stringify({ packages: [{ name: 'other', rootUri: '../deps/other', packageUri: 'lib/' }] }),
    );
    const loc = resolveCallerLocation(q('package:other/x.dart'));
    assert.ok(loc);
    assert.strictEqual(loc.uri.fsPath, path.join(dep, 'lib', 'x.dart'));
  });

  it('resolves an existing absolute path', () => {
    const f = path.join(root, 'lib', 'db', 'contacts_dao.dart');
    const loc = resolveCallerLocation(q(f));
    assert.ok(loc);
  });

  it('returns null for an unresolvable package name', () => {
    assert.strictEqual(resolveCallerLocation(q('package:nope/a.dart')), null);
  });

  it('returns null when the resolved file no longer exists', () => {
    assert.strictEqual(resolveCallerLocation(q('package:myapp/db/gone.dart')), null);
  });

  it('returns null when caller info is absent', () => {
    assert.strictEqual(resolveCallerLocation(q(undefined)), null);
  });
});
