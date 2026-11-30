/**
 * Rate-prompt — shows a one-time message asking the user to rate
 * Saropa Drift on the VS Code Marketplace or Open VSX.
 */
import * as vscode from 'vscode';
import { t } from './l10n';

// globalState key — also honors the legacy dismissed flag from earlier versions.
const SHOWN_KEY = 'driftViewer.rate.shown';
const LEGACY_DISMISSED_KEY = 'driftViewer.rate.dismissed';

// Review URLs built from publisher "saropa" and extension name "drift-viewer".
const MARKETPLACE_REVIEW_URL =
  'https://marketplace.visualstudio.com/items?itemName=saropa.drift-viewer&ssr=false#review-details';
const OPEN_VSX_REVIEW_URL =
  'https://open-vsx.org/extension/saropa/drift-viewer/reviews';

/**
 * Show the rating prompt once, ever. Safe to call on every activation —
 * returns immediately if the prompt was already shown or the user
 * dismissed an earlier version's prompt. Failures are logged, never thrown.
 */
export async function maybeShowRatePrompt(context: vscode.ExtensionContext): Promise<void> {
  try {
    // Honor both the new "shown" flag and the legacy "dismissed" flag.
    if (context.globalState.get<boolean>(SHOWN_KEY, false)) return;
    if (context.globalState.get<boolean>(LEGACY_DISMISSED_KEY, false)) return;

    // Mark as shown BEFORE displaying, so closing the toast counts as "shown".
    await context.globalState.update(SHOWN_KEY, true);

    const marketplace = t('host.rate.marketplace');
    const openVsx = t('host.rate.openVsx');

    const picked = await vscode.window.showInformationMessage(
      t('host.rate.message'),
      marketplace,
      openVsx,
    );

    // Each button opens its own store's review page; closing does nothing.
    if (picked === marketplace) {
      void vscode.env.openExternal(vscode.Uri.parse(MARKETPLACE_REVIEW_URL));
    } else if (picked === openVsx) {
      void vscode.env.openExternal(vscode.Uri.parse(OPEN_VSX_REVIEW_URL));
    }
  } catch (err) {
    // Never let the rating prompt break activation.
    console.warn('Rate prompt failed:', err);
  }
}
