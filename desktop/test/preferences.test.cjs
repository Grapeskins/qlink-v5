const assert = require('node:assert/strict');
const test = require('node:test');
const {
  DEFAULT_HOST_PORT,
  COEXIST_HOST_PORT,
  validatePreferences,
  resolvePairingPopupEnabled,
  validateHostPort,
  resolveActiveHostPort,
  languageFromWindows
} = require('../lib/preferences.cjs');

test('uses the first supported Windows language and falls back to English', () => {
  assert.equal(languageFromWindows(['fr-FR', 'zh-Hans-CN', 'en-US']), 'zh-CN');
  assert.equal(languageFromWindows(['ko-KR']), 'en');
});

test('restores an explicit language and upgrades existing preferences without a language', () => {
  const base = {theme: 'light', launchAtLogin: true};
  assert.deepEqual(validatePreferences(base, 'zh-CN'), {...base, language: 'zh-CN'});
  assert.deepEqual(validatePreferences({...base, language: 'en'}, 'zh-CN'), {...base, language: 'en'});
  assert.throws(() => validatePreferences({...base, language: 'fr'}, 'en'), /设置/);
});

test('preserves valid permission guide progress and rejects out-of-range steps', () => {
  const base = {theme: 'system', launchAtLogin: false, language: 'en'};
  const permissionGuide = {step: 3, complete: false};
  assert.deepEqual(validatePreferences({...base, permissionGuide}, 'en'), {...base, permissionGuide});
  assert.throws(() => validatePreferences({...base, permissionGuide: {step: 5, complete: false}}, 'en'), /设置/);
});

test('validates and resolves custom hostPort for installed and dev/test modes', () => {
  const base = {theme: 'system', launchAtLogin: false, language: 'en'};
  assert.deepEqual(validatePreferences({...base, hostPort: 48989}, 'en'), {...base, hostPort: 48989});
  assert.deepEqual(validatePreferences({...base, hostPort: 1029}, 'en'), {...base, hostPort: 1029});
  assert.deepEqual(validatePreferences({...base, hostPort: 65514}, 'en'), {...base, hostPort: 65514});
  assert.throws(() => validatePreferences({...base, hostPort: 1028}, 'en'), /设置/);
  assert.throws(() => validatePreferences({...base, hostPort: 65515}, 'en'), /设置/);
  assert.throws(() => validatePreferences({...base, hostPort: 47980}, 'en'), /设置/);
  assert.throws(() => validatePreferences({...base, hostPort: 47985}, 'en'), /设置/);
  assert.throws(() => validatePreferences({...base, hostPort: 47959}, 'en'), /设置/);
  assert.throws(() => validatePreferences({...base, hostPort: '48989'}, 'en'), /设置/);

  assert.equal(validateHostPort(47989, {installed: true}), 47989);
  assert.equal(validateHostPort('48989', {installed: true}), 48989);
  assert.throws(() => validateHostPort(1028, {installed: true}), /1029/);
  assert.throws(() => validateHostPort(65515, {installed: true}), /65514/);
  assert.throws(() => validateHostPort(47959, {installed: true}), /47980/);
  assert.throws(() => validateHostPort(47980, {installed: true}), /47980/);
  assert.throws(() => validateHostPort(47985, {installed: true}), /47980/);
  assert.throws(() => validateHostPort(47989, {installed: false}), /默认端口/);
  assert.equal(validateHostPort(48989, {installed: false}), 48989);

  assert.equal(resolveActiveHostPort({installed: true, preferences: null}), DEFAULT_HOST_PORT);
  assert.equal(resolveActiveHostPort({installed: true, preferences: {hostPort: 48989}}), 48989);
  assert.equal(resolveActiveHostPort({installed: false, preferences: null}), COEXIST_HOST_PORT);
  assert.equal(resolveActiveHostPort({installed: false, preferences: null, envTestPort: '49989'}), 49989);
  assert.equal(resolveActiveHostPort({installed: false, preferences: {hostPort: 47989}, envTestPort: '49989'}), 49989);
  assert.equal(resolveActiveHostPort({installed: false, preferences: {hostPort: 50000}, envTestPort: '49989'}), 50000);
});

test('validates and resolves pairingPopupEnabled with true default', () => {
  const base = {theme: 'system', launchAtLogin: false, language: 'en'};
  assert.deepEqual(validatePreferences({...base, pairingPopupEnabled: true}, 'en'), {...base, pairingPopupEnabled: true});
  assert.deepEqual(validatePreferences({...base, pairingPopupEnabled: false}, 'en'), {...base, pairingPopupEnabled: false});
  assert.throws(() => validatePreferences({...base, pairingPopupEnabled: 'yes'}, 'en'), /设置/);
  assert.equal(resolvePairingPopupEnabled(null), true);
  assert.equal(resolvePairingPopupEnabled(base), true);
  assert.equal(resolvePairingPopupEnabled({...base, pairingPopupEnabled: true}), true);
  assert.equal(resolvePairingPopupEnabled({...base, pairingPopupEnabled: false}), false);
});
