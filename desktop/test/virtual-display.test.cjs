const assert = require('node:assert/strict');
const test = require('node:test');
const {createVirtualDisplay} = require('../lib/virtual-display.cjs');

const displayId = '{5eb52002-659f-5729-bdd8-9cdc4efd1bf5}';
const anotherId = '{4d845f49-cfdb-59e3-9da4-529ceb2a8293}';
const firstMode = {width: 1920, height: 1080, refreshRate: 60};
const secondMode = {width: 2560, height: 1440, refreshRate: 120};

test('a Windows-attached MttVDD monitor resolves to the current Sunshine device ID and supported modes', async () => {
  const adapter = createVirtualDisplay({
    probe: async () => ({
      detected: true,
      outputs: [{
        windowsName: String.raw`\\.\DISPLAY2`,
        mode: firstMode,
        modes: [secondMode, firstMode, secondMode, {width: 1, height: 1, refreshRate: 0}]
      }]
    }),
    getEngineOutputs: async () => [
      {device_id: anotherId, display_name: String.raw`\\.\DISPLAY1`},
      {device_id: displayId, display_name: String.raw`\\.\display2`}
    ]
  });

  const status = await adapter.getStatus();
  assert.equal(status.detected, true);
  assert.equal(status.enabled, true);
  assert.equal(status.available, false);
  assert.equal(status.controllable, false);
  assert.equal(status.outputId, displayId);
  assert.deepEqual(status.modes, [firstMode, secondMode]);
  assert.deepEqual(status.outputs[0].mode, firstMode);
});

test('a shared installed driver is detected even when Windows has no attached extended output', async () => {
  const adapter = createVirtualDisplay({
    probe: async () => ({detected: true, outputs: []}),
    getEngineOutputs: async () => [{device_id: displayId, display_name: ''}]
  });

  const status = await adapter.getStatus();
  assert.equal(status.detected, true);
  assert.equal(status.enabled, false);
  assert.equal(status.outputId, undefined);
  assert.deepEqual(status.modes, []);
});

test('legacy engine failures leave a shared output visible without guessing the device ID', async () => {
  const adapter = createVirtualDisplay({
    probe: async () => ({detected: true, outputs: [{windowsName: String.raw`\\.\DISPLAY2`, modes: [firstMode]}]}),
    getEngineOutputs: async () => {throw new Error('HTTP 404');}
  });

  const status = await adapter.getStatus();
  assert.equal(status.enabled, true);
  assert.equal(status.outputId, undefined);
  assert.deepEqual(status.modes, [firstMode]);
});

test('multiple shared displays have separate IDs and leave the automatic choice unset', async () => {
  const first = {windowsName: String.raw`\\.\DISPLAY2`, modes: [firstMode]};
  const second = {windowsName: String.raw`\\.\DISPLAY3`, modes: [secondMode]};
  const adapter = createVirtualDisplay({
    probe: async () => ({detected: true, outputs: [first, second]}),
    getEngineOutputs: async () => [
      {device_id: displayId, display_name: first.windowsName},
      {device_id: anotherId, display_name: second.windowsName}
    ]
  });

  const status = await adapter.getStatus();
  assert.equal(status.outputId, undefined);
  assert.deepEqual(status.outputs.map(output => output.outputId), [displayId, anotherId]);
});

test('apply and teardown never change the shared driver even when the monitor is present', async () => {
  let probes = 0;
  const adapter = createVirtualDisplay({
    probe: async () => {probes++; return {detected: true, outputs: []};}
  });

  await assert.rejects(adapter.apply({enabled: true, ...firstMode}), {code: 'DISPLAY_NOT_OWNED'});
  await assert.rejects(adapter.apply({enabled: false}), {code: 'DISPLAY_NOT_OWNED'});
  await adapter.teardown();
  assert.equal(probes, 0);
});

test('failed Windows enumeration reports unavailable rather than an invented output', async () => {
  const adapter = createVirtualDisplay({probe: async () => {throw new Error('probe failed');}});
  const status = await adapter.getStatus();
  assert.equal(status.enabled, false);
  assert.equal(status.detected, false);
  assert.equal(status.available, false);
  assert.deepEqual(status.outputs, []);
  assert.match(status.reason, /无法读取/);
});

test('without a Windows probe on macOS returns a clear pending status', {skip: process.platform !== 'darwin'}, async () => {
  const adapter = createVirtualDisplay();
  const status = await adapter.getStatus();
  assert.equal(status.enabled, false);
  assert.equal(status.detected, false);
  assert.equal(status.available, false);
  assert.match(status.reason, /启动服务后可管理 macOS 虚拟显示器/);
});

test('managed macOS virtual display reports modes, output ID when enabled, and delegates apply', async () => {
  const applied = [];
  let enabled = false;
  const adapter = createVirtualDisplay({
    platform: 'darwin',
    getManagedDisplay: async () => ({
      available: true,
      controllable: true,
      detected: true,
      enabled,
      outputId: 'macos-virtual-sidelantern',
      displayName: enabled ? '2' : '',
      mode: enabled ? firstMode : null,
      modes: [secondMode, firstMode],
    }),
    setManagedDisplay: async payload => {
      applied.push(payload);
      enabled = payload.enabled;
      return {available: true, controllable: true, detected: true, enabled};
    }
  });

  const ready = await adapter.getStatus();
  assert.equal(ready.available, true);
  assert.equal(ready.controllable, true);
  assert.equal(ready.enabled, false);
  assert.equal(ready.outputId, undefined);
  assert.deepEqual(ready.modes, [firstMode, secondMode]);
  assert.match(ready.reason, /macOS 虚拟显示器已就绪/);

  await adapter.apply({enabled: true, ...firstMode});
  assert.deepEqual(applied, [{enabled: true, ...firstMode}]);
  const active = await adapter.getStatus();
  assert.equal(active.enabled, true);
  assert.equal(active.outputId, 'macos-virtual-sidelantern');
  assert.deepEqual(active.outputs[0].mode, firstMode);
  assert.match(active.reason, /SideLantern 虚拟副屏已启用/);
});

test('managed Windows virtual display reports ready/active states, modes, and delegates apply', async () => {
  const applied = [];
  let enabled = false;
  let activeMode = firstMode;
  const upperId = displayId.toUpperCase();
  const adapter = createVirtualDisplay({
    platform: 'win32',
    probe: async () => { throw new Error('probe should not run when managed display succeeds'); },
    getManagedDisplay: async () => ({
      available: true,
      controllable: true,
      detected: true,
      enabled,
      state: enabled ? 'active' : 'ready',
      outputId: upperId,
      displayName: enabled ? String.raw`\\.\DISPLAY2` : '',
      mode: enabled ? activeMode : null,
      modes: enabled ? [secondMode, firstMode, secondMode] : [],
    }),
    setManagedDisplay: async payload => {
      applied.push(payload);
      enabled = payload.enabled;
      if (payload.width && payload.height && payload.refreshRate) {
        activeMode = {width: payload.width, height: payload.height, refreshRate: payload.refreshRate};
      }
      return {available: true, controllable: true, detected: true, enabled};
    }
  });

  const ready = await adapter.getStatus();
  assert.equal(ready.available, true);
  assert.equal(ready.controllable, true);
  assert.equal(ready.detected, true);
  assert.equal(ready.enabled, false);
  assert.equal(ready.outputId, undefined);
  assert.deepEqual(ready.modes, []);
  assert.deepEqual(ready.outputs, []);
  assert.match(ready.reason, /Windows 虚拟显示器已就绪/);

  await adapter.apply({enabled: true});
  await adapter.apply({enabled: true, ...secondMode});
  assert.deepEqual(applied, [{enabled: true}, {enabled: true, ...secondMode}]);

  const active = await adapter.getStatus();
  assert.equal(active.available, true);
  assert.equal(active.controllable, true);
  assert.equal(active.enabled, true);
  assert.equal(active.outputId, displayId);
  assert.deepEqual(active.modes, [firstMode, secondMode]);
  assert.deepEqual(active.outputs[0].mode, secondMode);
  assert.equal(active.outputs[0].windowsName, String.raw`\\.\DISPLAY2`);
  assert.match(active.reason, /SideLantern 虚拟副屏已启用/);

  await adapter.apply({enabled: false});
  const disabled = await adapter.getStatus();
  assert.equal(disabled.enabled, false);
  assert.equal(disabled.outputId, undefined);
});

test('managed Windows virtual display reports non-controllable edge states accurately', async () => {
  for (const [state, pattern] of [
    ['multiple_targets', /多个 MttVDD 虚拟显示器/],
    ['primary_or_sole', /主显示器或唯一活动屏幕/],
    ['mirrored', /复制\/镜像模式/],
  ]) {
    const adapter = createVirtualDisplay({
      platform: 'win32',
      getManagedDisplay: async () => ({
        available: true,
        controllable: false,
        detected: true,
        enabled: true,
        state,
        outputId: state === 'multiple_targets' ? '' : displayId,
        displayName: state === 'multiple_targets' ? '' : String.raw`\\.\DISPLAY2`,
        mode: state === 'multiple_targets' ? null : firstMode,
        modes: [],
      }),
    });
    const status = await adapter.getStatus();
    assert.equal(status.available, true);
    assert.equal(status.controllable, false);
    assert.equal(status.detected, true);
    assert.match(status.reason, pattern);
    if (state === 'multiple_targets') {
      assert.deepEqual(status.outputs, []);
      assert.equal(status.outputId, undefined);
    } else {
      assert.equal(status.outputs.length, 1);
      assert.equal(status.outputs[0].windowsName, String.raw`\\.\DISPLAY2`);
    }
  }

  const driverOnly = createVirtualDisplay({
    platform: 'win32',
    getManagedDisplay: async () => ({
      available: false, controllable: false, detected: true, enabled: false, state: 'unavailable', modes: []
    }),
  });
  const driverOnlyStatus = await driverOnly.getStatus();
  assert.equal(driverOnlyStatus.available, false);
  assert.equal(driverOnlyStatus.detected, true);
  assert.match(driverOnlyStatus.reason, /驱动已安装/);

  const missing = createVirtualDisplay({
    platform: 'win32',
    getManagedDisplay: async () => ({
      available: false, controllable: false, detected: false, enabled: false, state: 'unavailable', modes: []
    }),
  });
  const missingStatus = await missing.getStatus();
  assert.equal(missingStatus.detected, false);
  assert.match(missingStatus.reason, /未检测到 MttVDD/);
});

test('Windows falls back to probe when engine is stopped or runs a legacy version without /api/virtual-display', async () => {
  const stoppedAdapter = createVirtualDisplay({
    platform: 'win32',
    getManagedDisplay: () => undefined,
    probe: async () => ({detected: true, outputs: []}),
  });
  const stoppedStatus = await stoppedAdapter.getStatus();
  assert.equal(stoppedStatus.detected, true);
  assert.equal(stoppedStatus.controllable, false);
  assert.equal(stoppedStatus.enabled, false);
  assert.match(stoppedStatus.reason, /启动服务后可在此启停和调整分辨率/);

  const stoppedMissing = createVirtualDisplay({
    platform: 'win32',
    getManagedDisplay: () => undefined,
    probe: async () => ({detected: false, outputs: []}),
  });
  assert.match((await stoppedMissing.getStatus()).reason, /未检测到 MttVDD/);

  const legacyAdapter = createVirtualDisplay({
    platform: 'win32',
    getManagedDisplay: async () => null,
    probe: async () => ({
      detected: true,
      outputs: [{windowsName: String.raw`\\.\DISPLAY2`, mode: firstMode, modes: [firstMode]}],
    }),
    getEngineOutputs: async () => [{device_id: displayId, display_name: String.raw`\\.\DISPLAY2`}],
  });
  const legacyStatus = await legacyAdapter.getStatus();
  assert.equal(legacyStatus.detected, true);
  assert.equal(legacyStatus.enabled, true);
  assert.equal(legacyStatus.controllable, false);
  assert.equal(legacyStatus.outputId, displayId);
  assert.match(legacyStatus.reason, /请在 Windows 或驱动控制面板中启停/);
});

test('passes syncResolution through for macOS and Windows and delegates sync-only updates', async () => {
  const calls = [];
  let syncResolution = true;
  for (const platform of ['darwin', 'win32']) {
    const adapter = createVirtualDisplay({
      platform,
      getManagedDisplay: async () => ({
        available: true,
        controllable: false,
        detected: true,
        enabled: false,
        syncResolution,
        state: 'ready',
        outputId: platform === 'darwin' ? 'macos-virtual-sidelantern' : displayId,
        displayName: '',
        mode: null,
        modes: [],
      }),
      setManagedDisplay: async payload => {
        calls.push([platform, payload]);
        if (typeof payload.syncResolution === 'boolean') syncResolution = payload.syncResolution;
        return {available: true, controllable: false, detected: true, enabled: false, syncResolution};
      },
    });
    const status = await adapter.getStatus();
    assert.equal(status.syncResolution, syncResolution);
    await adapter.apply({syncResolution: !syncResolution});
  }
  assert.deepEqual(calls, [
    ['darwin', {syncResolution: false}],
    ['win32', {syncResolution: true}],
  ]);
});
