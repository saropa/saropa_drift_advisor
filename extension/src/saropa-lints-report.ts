/**
 * Pure parsing and mapping for the `saropa_lints` scanner report (schema v1).
 *
 * Split out from saropa-lints-diagnostics so the JSON-parsing, severity
 * mapping, and path/range resolution stay free of any VS Code lifecycle code
 * and remain individually unit-testable. The owning class (SaropaLintsDiagnostics)
 * imports these and re-exports the ones tests consume.
 */

import * as path from 'node:path';
import * as vscode from 'vscode';

/** Diagnostic source label shown on each published finding. */
export const DIAGNOSTIC_SOURCE = 'Saropa Lints';

/** Label prefixing the rule-declared impact appended to diagnostic messages. */
const IMPACT_LABEL = 'Impact';

/** One finding from the scanner's `--format json` report (schema v1). */
export interface IScanDiagnostic {
  filePath: string;
  /** 1-based line (analyzer convention). */
  line: number;
  /** 1-based column (analyzer convention). */
  column: number;
  /** 1-based end line (inclusive). Optional: older scanners omit it. */
  endLine?: number;
  /** 1-based end column (exclusive). Optional: older scanners omit it. */
  endColumn?: number;
  /** Rule-declared impact (error/warning/info); null for non-saropa rules. */
  impact?: string | null;
  ruleName: string;
  /** Analyzer severity name: 'ERROR' | 'WARNING' | 'INFO' (case-insensitive). */
  severity: string;
  problemMessage?: string | null;
  correctionMessage?: string | null;
}

/** Top-level shape of `scan --format json` (schema v1). */
export interface IScanReport {
  version: number;
  diagnostics: IScanDiagnostic[];
  summary?: {
    totalCount: number;
    byFile: Record<string, number>;
    byRule: Record<string, number>;
  };
}

/** Map the scanner's analyzer-severity string to a VS Code severity. */
export function mapScanSeverity(severity: string): vscode.DiagnosticSeverity {
  // The scanner emits `DiagnosticSeverity.name` from the analyzer; case has
  // varied across analyzer versions, so compare case-insensitively. Unknown
  // values fall back to Information rather than silently dropping the finding.
  switch (severity.toUpperCase()) {
    case 'ERROR':
      return vscode.DiagnosticSeverity.Error;
    case 'WARNING':
      return vscode.DiagnosticSeverity.Warning;
    case 'INFO':
      return vscode.DiagnosticSeverity.Information;
    default:
      return vscode.DiagnosticSeverity.Information;
  }
}

/**
 * Tolerantly parse the scanner's stdout into a report. `dart run` can prepend
 * build chatter, so we slice from the first `{` to the last `}` before parsing
 * rather than assuming stdout is pure JSON. Returns null when no valid v1
 * report is present (caller treats that as "nothing to publish").
 */
export function parseScanReport(stdout: string): IScanReport | null {
  const start = stdout.indexOf('{');
  const end = stdout.lastIndexOf('}');
  if (start < 0 || end <= start) return null;

  let parsed: unknown;
  try {
    parsed = JSON.parse(stdout.slice(start, end + 1));
  } catch {
    return null;
  }

  if (
    typeof parsed !== 'object' ||
    parsed === null ||
    !Array.isArray((parsed as IScanReport).diagnostics)
  ) {
    return null;
  }
  return parsed as IScanReport;
}

/** Build a single VS Code diagnostic from one scanner finding. */
function toDiagnostic(d: IScanDiagnostic): vscode.Diagnostic {
  // Analyzer line/column are 1-based; VS Code ranges are 0-based. Clamp so a
  // 0/negative coordinate (defensive against a malformed report) can't throw.
  const line = Math.max(0, d.line - 1);
  const col = Math.max(0, d.column - 1);
  // Bug fix: the scanner (schema v1) DOES report the end position, which the
  // old code ignored, yielding one-character squiggles. Use it when present.
  // endLine is 1-based inclusive; endColumn is 1-based exclusive, so after the
  // -1 shift it is exactly the 0-based exclusive end vscode.Range expects.
  let endLine = line;
  let endCol = col + 1;
  if (typeof d.endLine === 'number' && typeof d.endColumn === 'number') {
    const candEndLine = Math.max(0, d.endLine - 1);
    const candEndCol = Math.max(0, d.endColumn - 1);
    // Reject an end that is not after the start (malformed or older scanner);
    // otherwise keep the single-character fallback so the finding still shows.
    if (candEndLine > line || (candEndLine === line && candEndCol > col)) {
      endLine = candEndLine;
      endCol = candEndCol;
    }
  }
  const range = new vscode.Range(line, col, endLine, endCol);

  const problem = d.problemMessage ?? d.ruleName;
  let message = d.correctionMessage
    ? `${problem}\n${d.correctionMessage}`
    : problem;
  // The rule-declared impact is independent of analyzer severity, so a rule at
  // INFO severity with high impact would otherwise look like any other info.
  // Surface it in the message rather than dropping it.
  if (d.impact) {
    message += `\n${IMPACT_LABEL}: ${d.impact}`;
  }

  const diag = new vscode.Diagnostic(range, message, mapScanSeverity(d.severity));
  diag.source = DIAGNOSTIC_SOURCE;
  diag.code = d.ruleName;
  return diag;
}

/**
 * Convert a parsed report into per-file diagnostics, ready for
 * `DiagnosticCollection.set`. `workspaceRoot` resolves any relative file paths
 * the scanner emits; absolute paths are used as-is. Pure (no I/O) so the
 * path-resolution, range, and severity mapping stay unit-testable.
 */
export function mapReportToFileDiagnostics(
  report: IScanReport,
  workspaceRoot: string,
): Array<{ uri: vscode.Uri; diagnostics: vscode.Diagnostic[] }> {
  const grouped = new Map<
    string,
    { uri: vscode.Uri; diagnostics: vscode.Diagnostic[] }
  >();

  for (const d of report.diagnostics) {
    const absPath = path.isAbsolute(d.filePath)
      ? d.filePath
      : path.join(workspaceRoot, d.filePath);
    const uri = vscode.Uri.file(absPath);
    const key = uri.toString();

    const entry = grouped.get(key);
    if (entry) {
      entry.diagnostics.push(toDiagnostic(d));
    } else {
      grouped.set(key, { uri, diagnostics: [toDiagnostic(d)] });
    }
  }

  return [...grouped.values()];
}
