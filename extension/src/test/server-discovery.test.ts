import * as assert from 'assert';
import * as sinon from 'sinon';
import { messageMock, resetMocks } from './vscode-mock';
import { ServerDiscovery, IDiscoveryConfig } from '../server-discovery';

function defaultConfig(): IDiscoveryConfig {
  return { host: '127.0.0.1', portRangeStart: 8642, portRangeEnd: 8644 };
}

function healthJson(): string {
  return JSON.stringify({ ok: true, version: '2.8.2' });
}

function makeResponse(body: string): Response {
  return {
    ok: true,
    json: async () => JSON.parse(body),
  } as Response;
}

describe('ServerDiscovery', () => {
  let fetchStub: sinon.SinonStub;
  let clock: sinon.SinonFakeTimers;
  let discovery: ServerDiscovery;

  beforeEach(() => {
    resetMocks();
    fetchStub = sinon.stub(globalThis, 'fetch');
    fetchStub.rejects(new Error('connection refused'));
    clock = sinon.useFakeTimers();
  });

  afterEach(() => {
    discovery?.dispose();
    clock.restore();
    fetchStub.restore();
  });

  function stubPortAlive(port: number): void {
    fetchStub
      .withArgs(`http://127.0.0.1:${port}/api/health`, sinon.match.any)
      .resolves(makeResponse(healthJson()));
  }

  it('should start in searching state', () => {
    discovery = new ServerDiscovery(defaultConfig());
    assert.strictEqual(discovery.state, 'searching');
    assert.strictEqual(discovery.servers.length, 0);
  });

  it('should find a server and transition to connected', async () => {
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());

    const changed = sinon.stub();
    discovery.onDidChangeServers(changed);
    discovery.start();

    // Let the poll complete
    await clock.tickAsync(1);

    assert.strictEqual(discovery.state, 'connected');
    assert.strictEqual(discovery.servers.length, 1);
    assert.strictEqual(discovery.servers[0].port, 8642);
    assert.ok(changed.calledOnce);
    assert.strictEqual(messageMock.infos.length, 1);
    assert.ok(
      messageMock.infos[0].includes('Drift debug server detected on port 8642'),
      'notification should show detected port',
    );
  });

  it('should find multiple servers', async () => {
    stubPortAlive(8642);
    stubPortAlive(8643);
    discovery = new ServerDiscovery(defaultConfig());

    discovery.start();
    await clock.tickAsync(1);

    assert.strictEqual(discovery.servers.length, 2);
    const ports = discovery.servers.map((s) => s.port).sort();
    assert.deepStrictEqual(ports, [8642, 8643]);
  });

  it('fires onDidChangeServers with the freshly-found server in the payload, not a stale list', async () => {
    // Regression guard: the scan pipeline builds an updated server map and the
    // discovery must fire the change event with THAT list. A refactor once fired
    // the pre-scan (empty) copy while the tracked map was reassigned only after,
    // so the very first fire carried zero servers and downstream auto-connect
    // (ServerManager) never selected the server. Assert the EVENT ARGUMENT, not
    // just discovery.servers (the getter, which read correct state after the fire
    // and therefore hid the bug).
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());

    let firedPayload: number[] | undefined;
    discovery.onDidChangeServers((servers) => {
      firedPayload = servers.map((s) => s.port);
    });
    discovery.start();
    await clock.tickAsync(1);

    assert.deepStrictEqual(
      firedPayload,
      [8642],
      'the change event must carry the newly-found server, not a stale empty list',
    );
  });

  it('should require 2 consecutive misses before removing a server', async () => {
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());

    discovery.start();
    await clock.tickAsync(1);
    assert.strictEqual(discovery.servers.length, 1);

    // Server goes down — first miss
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    assert.strictEqual(discovery.servers.length, 1, 'should survive 1 miss');

    // Second miss — removed
    await clock.tickAsync(10001);
    assert.strictEqual(discovery.servers.length, 0, 'should be removed after 2 misses');
  });

  it('should transition to backoff after 5 empty scans', async () => {
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();

    // 5 empty scans at 30s intervals
    for (let i = 0; i < 5; i++) {
      await clock.tickAsync(30001);
    }

    assert.strictEqual(discovery.state, 'backoff');
  });

  it('should use correct intervals per state', async () => {
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);

    // Searching state — 30s interval
    const callsBefore = fetchStub.callCount;
    await clock.tickAsync(30001);
    assert.ok(fetchStub.callCount > callsBefore, 'should poll at 30s in searching');

    // Transition to connected
    stubPortAlive(8642);
    await clock.tickAsync(30001);
    assert.strictEqual(discovery.state, 'connected');

    // Connected state — 10s interval
    const callsConnected = fetchStub.callCount;
    await clock.tickAsync(3001);
    assert.strictEqual(
      fetchStub.callCount,
      callsConnected,
      'should NOT poll at 3s in connected',
    );
    await clock.tickAsync(7001);
    assert.ok(
      fetchStub.callCount > callsConnected,
      'should poll at 10s in connected',
    );
  });

  it('should stop polling on stop()', async () => {
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);

    discovery.stop();
    const callCount = fetchStub.callCount;
    await clock.tickAsync(10000);
    assert.strictEqual(fetchStub.callCount, callCount, 'no more polls after stop');
  });

  it('should retry from searching state on retry()', async () => {
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();

    // Go to backoff
    for (let i = 0; i < 5; i++) {
      await clock.tickAsync(30001);
    }
    assert.strictEqual(discovery.state, 'backoff');

    // Retry
    discovery.retry();
    assert.strictEqual(discovery.state, 'searching');
    await clock.tickAsync(1);
    // Should have polled again
    assert.ok(fetchStub.callCount > 0);
  });

  it('should not run further scans while paused', async () => {
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);

    discovery.pause();
    const n = fetchStub.callCount;
    await clock.tickAsync(120000);
    assert.strictEqual(
      fetchStub.callCount,
      n,
      'pause must stop scheduled polls',
    );

    stubPortAlive(8642);
    discovery.resume();
    await clock.tickAsync(1);
    assert.ok(
      fetchStub.callCount > n,
      'resume should run at least one new scan',
    );
  });

  it('should keep a single scan chain when resumed during an in-flight scan', async () => {
    // Regression: pause() did not retire the poll epoch, so a resume() that
    // landed while a scan was still awaiting let the old scan AND the new
    // chain both reschedule, doubling the probe rate.
    // Every probe hangs 4s (like a filtered port) before refusing.
    fetchStub.callsFake(
      () => new Promise((_, reject) => {
        setTimeout(() => reject(new Error('connection refused')), 4000);
      }),
    );
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(100); // scan #1 now in flight

    discovery.pause();
    discovery.resume(); // starts scan #2 while #1 is still awaiting

    // Let both scans resolve, then measure over several 30s cycles.
    await clock.tickAsync(5000);
    const before = fetchStub.callCount;
    await clock.tickAsync(30000 * 4);
    const probesPerCycle = (fetchStub.callCount - before) / 4;
    // One chain probes 3 ports per cycle; a forked chain would probe ~6.
    assert.ok(
      probesPerCycle <= 3.75,
      `expected one scan chain (~3 probes/cycle), got ${probesPerCycle}`,
    );
  });

  it('should auto-recover from backoff to searching after 3 backoff cycles', async () => {
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();

    // 5 empty scans → backoff (initial scan + 4 at 30s)
    for (let i = 0; i < 5; i++) {
      await clock.tickAsync(30001);
    }
    assert.strictEqual(discovery.state, 'backoff');

    // 3 backoff polls at 60s → auto-recovery to searching
    for (let i = 0; i < 3; i++) {
      await clock.tickAsync(60001);
    }
    assert.strictEqual(discovery.state, 'searching');
  });

  it('should reject health without package version', async () => {
    fetchStub
      .withArgs('http://127.0.0.1:8642/api/health', sinon.match.any)
      .resolves(makeResponse(JSON.stringify({ ok: true })));

    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);

    assert.strictEqual(discovery.servers.length, 0);
  });

  it('should reject servers with ok !== true', async () => {
    fetchStub
      .withArgs('http://127.0.0.1:8642/api/health', sinon.match.any)
      .resolves(
        makeResponse(JSON.stringify({ ok: false, version: '2.8.2' })),
      );

    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);

    assert.strictEqual(discovery.servers.length, 0);
  });

  it('should pass auth headers on discovery probes when configured', async () => {
    const authHeaders = { Authorization: 'Bearer test-token' };
    fetchStub
      .withArgs('http://127.0.0.1:8642/api/health', sinon.match.has('headers', authHeaders))
      .resolves(makeResponse(healthJson()));

    discovery = new ServerDiscovery({ ...defaultConfig(), authHeaders });
    discovery.start();
    await clock.tickAsync(1);

    assert.strictEqual(discovery.servers.length, 1);
    assert.strictEqual(discovery.servers[0].port, 8642);
  });

  it('should NOT warn when a lost server reappears within the grace window (flap)', async () => {
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);
    assert.strictEqual(messageMock.infos.length, 1, 'detected once');
    assert.strictEqual(messageMock.warnings.length, 0);

    // Server flaps off (2 misses → removed, lost toast deferred ~35s)
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    await clock.tickAsync(10001);
    assert.strictEqual(discovery.servers.length, 0, 'removed after 2 misses');
    assert.strictEqual(messageMock.warnings.length, 0, 'lost toast deferred, not shown yet');

    // Reappears on the next searching scan, before the grace window elapses
    stubPortAlive(8642);
    await clock.tickAsync(30001);
    assert.strictEqual(discovery.servers.length, 1, 'rediscovered');

    // Let the (now-cancelled) grace timer's deadline pass — still no warning,
    // and no second "detected" toast (the loss was never announced).
    await clock.tickAsync(35001);
    assert.strictEqual(messageMock.warnings.length, 0, 'flap should produce no lost warning');
    assert.strictEqual(messageMock.infos.length, 1, 'flap should produce no extra detected toast');
  });

  it('should warn once a lost server stays gone past the grace window', async () => {
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);
    assert.strictEqual(messageMock.warnings.length, 0);

    // Server goes down for good (2 misses → removed, lost toast deferred). The
    // warning fires even though the "detected" toast was recent: the lost path
    // bypasses the per-port throttle (the once-per-session latch is the guard).
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    await clock.tickAsync(10001);
    assert.strictEqual(messageMock.warnings.length, 0, 'not warned during grace window');

    await clock.tickAsync(35001);
    assert.strictEqual(messageMock.warnings.length, 1, 'genuine outage warns once');
    assert.ok(
      messageMock.warnings[0].includes('no longer responding'),
      'warning names the lost server',
    );
  });

  it('should warn at most once per session no matter how many times it flaps', async () => {
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);
    assert.strictEqual(messageMock.infos.length, 1, 'detected once on first connect');

    // First sustained drop → the one allowed warning fires after the grace window.
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    await clock.tickAsync(10001);
    await clock.tickAsync(35001);
    assert.strictEqual(messageMock.warnings.length, 1, 'first outage warns');

    // Reconnect after the warning: no "detected" toast (still the same flap episode).
    stubPortAlive(8642);
    await clock.tickAsync(30001);
    assert.strictEqual(discovery.servers.length, 1, 'reconnected');
    assert.strictEqual(messageMock.infos.length, 1, 'no detected toast after the warning');

    // Second sustained drop → no second warning; the session stays silent.
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    await clock.tickAsync(10001);
    await clock.tickAsync(35001);
    assert.strictEqual(messageMock.warnings.length, 1, 'still only one warning all session');

    // A fresh discovery session (e.g. Retry Discovery) re-arms the warning.
    // Stub the live port BEFORE retry(): retry() kicks off a poll synchronously,
    // so the alive stub must already be in place for that poll to re-find it.
    stubPortAlive(8642);
    discovery.retry();
    await clock.tickAsync(1);
    assert.strictEqual(discovery.servers.length, 1, 're-found after retry');
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    await clock.tickAsync(10001);
    await clock.tickAsync(35001);
    assert.strictEqual(messageMock.warnings.length, 2, 'new session warns again');
  });

  it('auto-recovery retry (resetNotifyLatch:false) must not re-announce on a flap', async () => {
    // Reproduces the wireless-debugging repeat-toast bug: the empty-servers
    // adb-forward recovery path calls retry() on every reconnect. A blanket
    // retry() re-armed the latch and re-fired "detected"; the auto path must
    // preserve the latch so a flapping link stays silent after the first warning.
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());
    discovery.start();
    await clock.tickAsync(1);
    assert.strictEqual(messageMock.infos.length, 1, 'detected once on first connect');

    // Sustained drop → the one allowed "lost" warning fires after the grace window.
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    await clock.tickAsync(10001);
    await clock.tickAsync(35001);
    assert.strictEqual(messageMock.warnings.length, 1, 'first outage warns');

    // adb-forward recovery restarts discovery WITHOUT re-arming the latch.
    // Stub the live port before retry(): retry() polls synchronously.
    stubPortAlive(8642);
    discovery.retry({ resetNotifyLatch: false });
    await clock.tickAsync(1);
    assert.strictEqual(discovery.servers.length, 1, 're-found after auto-recovery retry');
    assert.strictEqual(
      messageMock.infos.length,
      1,
      'auto-recovery must NOT re-fire the "detected" toast',
    );

    // A later sustained drop still warns at most once for the whole session.
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    await clock.tickAsync(10001);
    await clock.tickAsync(35001);
    assert.strictEqual(
      messageMock.warnings.length,
      1,
      'auto-recovery keeps the latch — no second warning',
    );
  });

  it('should throttle notifications per port', async () => {
    stubPortAlive(8642);
    discovery = new ServerDiscovery(defaultConfig());

    discovery.start();
    await clock.tickAsync(1);
    assert.strictEqual(messageMock.infos.length, 1);

    // Server goes down (2 misses → removed) then comes back
    fetchStub.reset();
    fetchStub.rejects(new Error('connection refused'));
    await clock.tickAsync(10001);
    await clock.tickAsync(10001);

    // Server back up within 60s of first notification — poll fires at 30s interval
    stubPortAlive(8642);
    await clock.tickAsync(30001);
    // Notification should be throttled
    assert.strictEqual(messageMock.infos.length, 1, 'should throttle notification');
  });
});
