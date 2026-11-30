import * as assert from 'assert';
import { registerDeactivationTask, runDeactivationTasks } from '../deactivation-tasks';

describe('deactivation-tasks', () => {
  it('awaits async tasks before resolving', async () => {
    let done = false;
    registerDeactivationTask(async () => {
      // Simulates the two fs round-trips of removeHostManifest.
      await new Promise((r) => setTimeout(r, 20));
      done = true;
    });
    await runDeactivationTasks();
    assert.strictEqual(done, true);
  });

  it('a rejecting task does not block others or reject', async () => {
    let ran = false;
    registerDeactivationTask(async () => {
      throw new Error('boom');
    });
    registerDeactivationTask(async () => {
      ran = true;
    });
    await runDeactivationTasks();
    assert.strictEqual(ran, true);
  });

  it('drains tasks so a second run does not repeat them', async () => {
    let count = 0;
    registerDeactivationTask(async () => {
      count++;
    });
    await runDeactivationTasks();
    await runDeactivationTasks();
    assert.strictEqual(count, 1);
  });
});
