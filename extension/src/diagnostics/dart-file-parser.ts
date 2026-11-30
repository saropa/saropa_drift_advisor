/**
 * Dart file discovery and parsing for diagnostic context.
 * Finds *.dart files in the workspace and extracts table definitions.
 *
 * Skips scanning entirely when the workspace is not a Drift project
 * (neither `drift` nor `saropa_drift_advisor` appears in pubspec.yaml).
 */

import * as vscode from 'vscode';
import { parseDartTables } from '../schema-diff/dart-parser';
import type { IDartFileInfo } from './diagnostic-context-types';
import { parseInlineSuppressions } from './suppression';

/**
 * Matches raw-SQL call sites that need column validation even when no table
 * class is defined in the file. Without this, DAO/repository files — the
 * standard location for raw SQL in Drift projects — are silently skipped.
 * See BUG_RAW_SQL_UNKNOWN_COLUMN_FALSE_NEGATIVE_FILES_WITHOUT_TABLES.md.
 */
export const RAW_SQL_CALL = /\b(?:customSelect|customStatement)\s*\(/;

/**
 * Returns true when pubspec content declares `drift` or `saropa_drift_advisor`
 * anywhere (dependencies, dev_dependencies, dependency_overrides).
 * Used as a fast gate before the expensive workspace-wide Dart scan.
 */
export function isDriftProject(pubspecContent: string): boolean {
  return /\bdrift\s*:/.test(pubspecContent)
    || /\bsaropa_drift_advisor\s*:/.test(pubspecContent);
}

/**
 * Read the root pubspec.yaml and check whether this workspace uses Drift.
 * Returns false when the file is missing or unreadable.
 */
export async function workspaceUsesDrift(): Promise<boolean> {
  const folders = vscode.workspace.workspaceFolders;
  if (!folders?.length) return false;

  const pubspecUri = vscode.Uri.joinPath(folders[0].uri, 'pubspec.yaml');
  try {
    const bytes = await vscode.workspace.fs.readFile(pubspecUri);
    return isDriftProject(Buffer.from(bytes).toString('utf-8'));
  } catch {
    // pubspec.yaml missing or unreadable — not a Drift project
    return false;
  }
}

/**
 * Read the `store_date_time_values_as_text` flag from the workspace's
 * `build.yaml`. Drift reads this from two builder key forms:
 *   - `drift_dev` (short form)
 *   - `drift_dev|drift_dev` (fully-qualified form)
 * Returns `true` when the option is explicitly enabled, `false` when it
 * is explicitly disabled or absent, and `undefined` when `build.yaml`
 * is missing or unparseable (so callers can accept either type rather
 * than guessing wrong).
 */
export async function readDateTimeAsText(): Promise<boolean | undefined> {
  const folders = vscode.workspace.workspaceFolders;
  if (!folders?.length) return undefined;

  const buildUri = vscode.Uri.joinPath(folders[0].uri, 'build.yaml');
  let content: string;
  try {
    const bytes = await vscode.workspace.fs.readFile(buildUri);
    content = Buffer.from(bytes).toString('utf-8');
  } catch {
    // build.yaml missing or unreadable — caller will accept either type
    return undefined;
  }

  try {
    return parseDateTimeAsText(content);
  } catch {
    // Malformed YAML — treat as absent so we don't false-positive
    return undefined;
  }
}

/**
 * Extract `store_date_time_values_as_text` from parsed build.yaml text.
 * Handles both `drift_dev` and `drift_dev|drift_dev` builder key forms.
 * Exported for unit testing without filesystem access.
 */
export function parseDateTimeAsText(buildYamlContent: string): boolean {
  // Simple regex-based extraction to avoid adding a YAML parser dependency.
  // Drift's build.yaml is structured enough that the option value always
  // follows its key on the same line or the next.
  // Reject lines that start with a YAML comment — a commented-out
  // `# store_date_time_values_as_text: true` must not activate the flag.
  // Match only lines where the key is NOT preceded by a `#` comment marker.
  const pattern = /^[^#\n]*store_date_time_values_as_text\s*:\s*(true|false)/m;
  const match = pattern.exec(buildYamlContent);
  // When the key is absent the Drift default is false (INTEGER storage)
  return match ? match[1] === 'true' : false;
}

/**
 * Exclude glob for the workspace scan. Skips provably-empty inputs:
 * build output, .dart_tool, and generated code (drift_dev emits
 * `class $XTable extends X with TableInfo`, never `extends Table {`, and
 * generated files contain no user-actionable customSelect calls).
 * Single source of truth so tests can assert it.
 */
export const DART_SCAN_EXCLUDE =
  '{**/build/**,**/.dart_tool/**,**/*.g.dart,**/*.freezed.dart,**/*.mocks.dart,**/.symlinks/**}';

/** Max concurrent file reads — I/O-parallel without exhausting handles. */
const READ_BATCH_SIZE = 20;

/**
 * Module-level scan cache. Dart sources change on save, not on every
 * database poll, so a refresh triggered by a schema change must not re-read
 * thousands of unchanged files. `null` entries record "scanned, nothing
 * relevant" so irrelevant files are not re-read either.
 */
let _uriList: vscode.Uri[] | undefined;
const _perFile = new Map<string, IDartFileInfo | null>();
let _watcher: vscode.FileSystemWatcher | undefined;

/** Drop the cache (used by tests and on dispose). */
export function resetDartFileCache(): void {
  _uriList = undefined;
  _perFile.clear();
  _watcher?.dispose();
  _watcher = undefined;
}

/**
 * Lazily create the watcher that invalidates the cache. Change drops one
 * file; create/delete also drop the URI list so findFiles re-runs.
 */
function ensureWatcher(): void {
  if (_watcher) return;
  const w = vscode.workspace.createFileSystemWatcher('**/*.dart');
  w.onDidChange((u) => { _perFile.delete(u.toString()); });
  w.onDidCreate((u) => { _perFile.delete(u.toString()); _uriList = undefined; });
  w.onDidDelete((u) => { _perFile.delete(u.toString()); _uriList = undefined; });
  _watcher = w;
}

/** Parse one document's text into an info record, or null when irrelevant. */
function toInfo(uri: vscode.Uri, text: string): IDartFileInfo | null {
  const tables = parseDartTables(text, uri.toString());
  // Include files that define table classes (for schema checks) OR
  // contain raw-SQL calls like customSelect/customStatement (for
  // column-name validation). Without the raw-SQL arm, DAO/repository
  // files — the standard location for raw SQL — are never scanned.
  if (tables.length > 0 || RAW_SQL_CALL.test(text)) {
    return { uri, text, tables, suppressions: parseInlineSuppressions(text) };
  }
  return null;
}

/**
 * Find Dart files (excluding generated/vendored code) and parse table
 * definitions. Used by DiagnosticManager to build context for providers.
 *
 * Results are cached per file and invalidated by a FileSystemWatcher, so a
 * refresh with no file changes performs no reads. Dirty open editors bypass
 * the cache so unsaved edits are honoured without opening every file.
 *
 * Returns an empty array immediately when the workspace does not declare
 * `drift` or `saropa_drift_advisor` in pubspec.yaml, avoiding false
 * positives in non-Drift projects.
 */
export async function parseDartFilesInWorkspace(): Promise<IDartFileInfo[]> {
  // Guard: skip the entire scan for workspaces that don't use Drift
  if (!(await workspaceUsesDrift())) {
    return [];
  }

  ensureWatcher();
  if (!_uriList) {
    _uriList = await vscode.workspace.findFiles('**/*.dart', DART_SCAN_EXCLUDE);
  }
  const uris = _uriList;
  const files: IDartFileInfo[] = [];

  // Unsaved buffers by URI: their text is newer than disk and the cache.
  const dirty = new Map<string, vscode.TextDocument>();
  for (const d of vscode.workspace.textDocuments ?? []) {
    if (d.isDirty) dirty.set(d.uri.toString(), d);
  }

  const scanOne = async (uri: vscode.Uri): Promise<void> => {
    const key = uri.toString();
    try {
      const open = dirty.get(key);
      if (open) {
        const info = toInfo(uri, open.getText());
        if (info) files.push(info);
        return;
      }
      if (_perFile.has(key)) {
        const hit = _perFile.get(key);
        if (hit) files.push(hit);
        return;
      }
      // Read bytes directly: openTextDocument would keep every workspace
      // file resident in VS Code's document manager.
      const bytes = await vscode.workspace.fs.readFile(uri);
      const info = toInfo(uri, Buffer.from(bytes).toString('utf-8'));
      _perFile.set(key, info);
      if (info) files.push(info);
    } catch {
      // Skip files that can't be read
    }
  };

  for (let i = 0; i < uris.length; i += READ_BATCH_SIZE) {
    await Promise.all(uris.slice(i, i + READ_BATCH_SIZE).map(scanOne));
  }

  return files;
}
