/**
 * Regression: ending one of several Dart/Flutter debug sessions must not tear
 * down the VM transport while another session is still live.
 */
import * as assert from 'assert';
import * as sinon from 'sinon';
import * as vscode from 'vscode';
import { registerDebugCommandsVm } from '../debug/debug-commands-vm';
import { resetMocks } from './vscode-mock';

const vscodeMock = vscode as any;

describe('debug-commands-vm teardown', () => {
  let setVmClient: sinon.SinonStub;
  let logs: string[];

  beforeEach(() => {
    resetMocks();
    setVmClient = sinon.stub();
    logs = [];
    // Minimal stubs: only members touched by the terminate path are real.
    const deps: any = {
      client: {
        setVmClient,
        dvrStop: sinon.stub().resolves(),
        usingVmService: false,
      },
      hoverCache: { clear: sinon.stub() },
      diagnosticManager: { clear: sinon.stub() },
      logBridge: { writeConnectionEvent: sinon.stub() },
      discovery: {},
      serverManager: {},
    };
    const options: any = {
      perfProvider: { stopAutoRefresh: sinon.stub(), data: undefined },
      refreshInterval: 1000,
      logConnection: (m: string) => logs.push(m),
    };
    registerDebugCommandsVm({ subscriptions: [] } as any, deps, options);
  });

  afterEach(() => sinon.restore());

  it('keeps the VM transport while another dart/flutter session is live', () => {
    const a = { id: 'a', type: 'flutter' };
    const b = { id: 'b', type: 'dart' };
    // Start handlers are async and call getVmServiceUri; failures are
    // irrelevant here, only the session bookkeeping matters.
    vscodeMock.debug.simulateStart(a);
    vscodeMock.debug.simulateStart(b);
    vscodeMock.debug.simulateTerminate(b);
    assert.strictEqual(setVmClient.called, false);
    assert.ok(!logs.some((l) => l.includes('Drift disconnected')));
  });

  it('tears down when the last dart/flutter session ends', () => {
    const a = { id: 'a', type: 'flutter' };
    const b = { id: 'b', type: 'dart' };
    vscodeMock.debug.simulateStart(a);
    vscodeMock.debug.simulateStart(b);
    vscodeMock.debug.simulateTerminate(b);
    vscodeMock.debug.simulateTerminate(a);
    assert.ok(setVmClient.calledOnceWith(null));
  });
});
