/**
 * Registry for async cleanup that must finish before the extension host exits.
 *
 * Why this exists: `vscode.Disposable.dispose()` is synchronous by contract, so
 * a promise started there is abandoned when the host tears down. The only hook
 * VS Code awaits is the Thenable returned from `deactivate()`; tasks registered
 * here are awaited by it.
 */

/** Async cleanup callbacks, run in registration order by {@link runDeactivationTasks}. */
const tasks: Array<() => Promise<void>> = [];

/** Registers async cleanup to be awaited during `deactivate()`. */
export function registerDeactivationTask(task: () => Promise<void>): void {
  tasks.push(task);
}

/**
 * Runs and awaits every registered task. One failing task must not prevent the
 * others (or deactivation) from finishing, so each rejection is swallowed.
 * The list is drained so a repeated call (e.g. in tests) does not re-run tasks.
 */
export async function runDeactivationTasks(): Promise<void> {
  const pending = tasks.splice(0, tasks.length);
  await Promise.all(
    pending.map(async (task) => {
      try {
        await task();
      } catch {
        // Cleanup is best-effort; nothing useful to do on failure at shutdown.
      }
    }),
  );
}
