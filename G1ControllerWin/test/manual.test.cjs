'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { createManual, upperIssue } = require('../main/manual.cjs');
const { checkStatus } = require('../main/transport.cjs');

function feedback(mode) {
  const low = mode === 'full';
  return { mode, runtime_id: 7, epoch: 3, sample: 1, authority: 'manual', reason: 'manual_' + mode,
    ready: true, switching: false, locked: false, moving: false, hardware_known: true, low_level: low,
    low_active: low, mobile_ready: !low, fsm: low ? -1 : 501, waist_hold: mode === 'mobile',
    direct_modes: true, vla_supported: true, upper_supported: true, upper_ready: mode !== 'sport',
    vla_enabled: false, model_positioning: false, vision_following: false, finger_stop_supported: true,
    joints: Array.from({length: 41}, (_, id) => ({id, label: 'J' + id, writable: false,
      actual_deg: 0, target_deg: null, min_deg: -90, max_deg: 90})) };
}

test('manual upper grants require feedback, ownership, and a matching PC2 capability', () => {
  for (const mode of ['upper', 'mobile', 'full']) {
    const m = feedback(mode);
    assert.equal(upperIssue(m), null);
    for (const fault of [{upper_ready:false}, {upper_supported:false}, {vision_following:true},
      {locked:true}, {finger_stop_supported:false}, {finger_faults:[32]}, {model_positioning:true}])
      assert.ok(upperIssue({...m, ...fault}));
    delete m.upper_supported;
    delete m.upper_ready;
    assert.equal(upperIssue(m) === null, mode === 'mobile');
  }
  assert.ok(upperIssue({...feedback('mobile'), waist_hold:false}));
  assert.ok(upperIssue({...feedback('full'), low_active:false}));
  assert.ok(upperIssue({...feedback('sport'), upper_ready:true}));
});

test('upper grants, revocations and pose holds use the active manual epoch', async () => {
  for (const mode of ['upper', 'mobile', 'full']) {
    const m = {...feedback(mode), mode:'off'};
    const state = {connected:true, page:'manual', statusAt:Date.now(), status:{runtime_id:7, simulation:false},
      vla:{uses12000Pose:true}};
    const transport = {connected:true, async request(method, route, body) {
      if (method === 'GET') return structuredClone(m);
      assert.equal(body.epoch, m.epoch);
      if (route.endsWith('/mode')) { m.mode = body.mode; ++m.epoch; }
      if (route.endsWith('/vla')) m.vla_enabled = body.enabled;
      if (route.endsWith('/pose')) m.model_positioning = true;
      if (route.endsWith('/hold')) m.model_positioning = false;
      ++m.sample;
      return {accepted:true, runtime_id:m.runtime_id, epoch:m.epoch, mode:m.mode};
    }};
    const client = createManual({transport, getState:()=>state, patch:p=>Object.assign(state, p), log:()=>{}});
    client.onState(state);
    await client.poll();
    await client.handlers['manual.mode'](mode, m.epoch, mode === 'full' ? 'suspended' : 'ordinary');
    assert.equal(state.owns, true);
    await client.handlers['manual.pose'](m.epoch);
    await client.handlers['manual.hold'](m.epoch);
    await client.authorizeVla();
    assert.equal(m.vla_enabled, true);
    await client.releaseVla();
    assert.equal(m.vla_enabled, false);
    client.dispose();
  }
});

test('headset status remains readable in manual sessions, including emergency transitions', () => {
  const s = {simulation:false, mode:'manual', locked:false, epoch:7, sample:2, reason:'manual_upper',
    mac_online:false, vision_online:true, vision_following:true, api_online:false, ready:true, hold_confirmed:false};
  for (const manual_mode of ['upper', 'mobile', 'full'])
    checkStatus({...s, manual_mode, head_follow:manual_mode === 'mobile'});
  checkStatus({...s, manual_mode:'sport', vision_following:false});
  checkStatus({...s, mode:'stopped', vision_following:false, locked:true, reason:'mac_stop'});
  assert.throws(() => checkStatus({...s, manual_mode:'sport'}));
  assert.throws(() => checkStatus({...s, manual_mode:'full', head_follow:true}));
});
