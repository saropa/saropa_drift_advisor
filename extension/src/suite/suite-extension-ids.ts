/**
 * Marketplace IDs of the sibling Saropa Suite extensions, in one place so a
 * rename is a one-line change.
 *
 * Saropa Capture: the v9.8.0 rename from "Saropa Log Capture" changed the
 * display name and command prefix only. The published extension ID is still
 * `saropa.saropa-log-capture`; `saropa.saropa-capture` was an accidental
 * duplicate listing that has since been unpublished, and is kept here only as
 * the planned future ID (Capture plan 126) so a later move keeps working.
 */
export const CAPTURE_EXTENSION_ID = 'saropa.saropa-log-capture';

/** Saropa Capture's planned future ID; checked only after {@link CAPTURE_EXTENSION_ID}. */
export const CAPTURE_FUTURE_EXTENSION_ID = 'saropa.saropa-capture';
