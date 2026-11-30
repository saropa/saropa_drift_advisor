/**
 * Resolves caller location from QueryEntry data provided by the
 * Dart server. When the server captures a stack trace at query
 * time it populates callerFile / callerLine on the timing record.
 *
 * This lets runtime diagnostics (slow-query, N+1) point at the
 * Dart call site that issued the query, rather than the table
 * definition file — which the developer cannot change to fix a
 * runtime access pattern.
 */

import * as fs from 'fs';
import * as path from 'path';
import * as vscode from 'vscode';
import type { QueryEntry } from '../../api-types';

/** Resolved caller location ready for diagnostic placement. */
export interface CallerLocation {
  uri: vscode.Uri;
  line: number;
}

/** Reads the `name:` field of a pubspec.yaml; null when unreadable/absent. */
function readPubspecName(root: string): string | null {
  try {
    const text = fs.readFileSync(path.join(root, 'pubspec.yaml'), 'utf-8');
    const m = /^name\s*:\s*([A-Za-z0-9_]+)/m.exec(text);
    return m ? m[1] : null;
  } catch {
    return null;
  }
}

/**
 * Looks a package up in `.dart_tool/package_config.json` and returns the
 * absolute directory its sources live in (rootUri + packageUri), or null.
 * Covers dependencies and path/workspace packages that are not the root app.
 */
function lookupPackageLibDir(root: string, pkg: string): string | null {
  try {
    const cfgDir = path.join(root, '.dart_tool');
    const cfg = JSON.parse(
      fs.readFileSync(path.join(cfgDir, 'package_config.json'), 'utf-8'),
    ) as { packages?: Array<{ name: string; rootUri: string; packageUri?: string }> };
    const entry = cfg.packages?.find((p) => p.name === pkg);
    if (!entry) return null;
    // rootUri is relative to the .dart_tool dir unless it is absolute file:.
    const rootDir = entry.rootUri.startsWith('file:')
      ? vscode.Uri.parse(entry.rootUri).fsPath
      : path.resolve(cfgDir, decodeURIComponent(entry.rootUri));
    return path.resolve(rootDir, decodeURIComponent(entry.packageUri ?? 'lib/'));
  } catch {
    return null;
  }
}

/**
 * Maps a server-reported caller path to a file VS Code can open.
 * The server forwards raw stack-frame paths; application frames are
 * `package:<app>/...` URIs, which VS Code has no provider for, so they must
 * be translated to workspace files. Returns null when the path cannot be
 * resolved to an existing file, so callers fall back to the table definition
 * instead of pinning to a phantom, unopenable entry.
 */
export function resolveCallerFileUri(callerFile: string): vscode.Uri | null {
  if (callerFile.startsWith('file:')) {
    const uri = vscode.Uri.parse(callerFile);
    return fs.existsSync(uri.fsPath) ? uri : null;
  }
  // Plain absolute path (POSIX or Windows drive) with no scheme.
  if (/^([A-Za-z]:[\\/]|\/)/.test(callerFile)) {
    return fs.existsSync(callerFile) ? vscode.Uri.file(callerFile) : null;
  }

  const m = /^package:([^/]+)\/(.+)$/.exec(callerFile);
  if (!m) return null; // dart:, unknown scheme, or malformed
  const [, pkg, rest] = m;

  for (const folder of vscode.workspace.workspaceFolders ?? []) {
    const root = folder.uri.fsPath;
    // Own app: package:<name>/x is always <root>/lib/x by Dart layout.
    const libDir = readPubspecName(root) === pkg
      ? path.join(root, 'lib')
      : lookupPackageLibDir(root, pkg);
    if (!libDir) continue;
    const candidate = path.join(libDir, rest);
    // Stale paths from older builds must not create phantom diagnostics.
    if (fs.existsSync(candidate)) return vscode.Uri.file(candidate);
  }
  return null;
}

/**
 * Extracts a usable diagnostic location from a query's caller
 * fields. Returns null when the server did not provide caller
 * info (e.g. release builds, obfuscated code, or older server
 * versions that predate this feature) or the caller file cannot be
 * resolved to a real workspace file.
 */
export function resolveCallerLocation(
  query: QueryEntry | undefined,
): CallerLocation | null {
  if (!query?.callerFile || query.callerLine == null) {
    return null;
  }

  // Parsing a package: URI succeeds but yields an unopenable scheme;
  // resolve it to a real file or give up (null -> table-definition fallback).
  const uri = resolveCallerFileUri(query.callerFile);
  if (!uri) return null;

  // callerLine from the server is 1-based (Dart convention);
  // VS Code Range is 0-based, so subtract 1.
  const line = Math.max(0, query.callerLine - 1);

  return { uri, line };
}
