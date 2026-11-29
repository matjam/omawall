import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { test } from 'node:test';

const bgSource = readFileSync(new URL('../Background.qml', import.meta.url), 'utf8');

function qmlFunction(source, name) {
  const declaration = source.match(new RegExp('  function ' + name + '\\([^]*?\\n  \\}'));
  assert.ok(declaration, 'defines function ' + name);
  return vm.runInNewContext(declaration[0] + '\n' + name);
}

function plain(value) {
  return JSON.parse(JSON.stringify(value));
}

const decodeSizeFor = qmlFunction(bgSource, 'decodeSizeFor');

test('decodeSizeFor caps oversized zoom wallpapers to physical screen dimensions', () => {
  assert.deepEqual(
    plain(decodeSizeFor('zoom', 3840, 2160, 2560, 1440)),
    { width: 2560, height: 1440 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('zoom', 5120, 2880, 1080, 2560)),
    { width: 1080, height: 2560 },
  );
});

test('decodeSizeFor never upscales smaller, exact-fit, or short panoramic zoom wallpapers', () => {
  assert.deepEqual(
    plain(decodeSizeFor('zoom', 2560, 1440, 2560, 1440)),
    { width: 0, height: 0 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('zoom', 1920, 1080, 2560, 1440)),
    { width: 0, height: 0 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('zoom', 10456, 1000, 2560, 1440)),
    { width: 0, height: 0 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('zoom', 3840, 2160, 1080, 2560)),
    { width: 0, height: 0 },
  );
});

test('decodeSizeFor preserves aspect ratio for fitHeight/fitWidth and leaves actual unconstrained', () => {
  assert.deepEqual(
    plain(decodeSizeFor('fitHeight', 5120, 2880, 2560, 1440)),
    { width: 2560, height: 1440 },
  );
  // Wide image on portrait display under fitHeight must not clamp width to physW.
  assert.deepEqual(
    plain(decodeSizeFor('fitHeight', 5120, 2880, 1080, 1440)),
    { width: 2560, height: 1440 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('fitHeight', 1920, 1080, 2560, 1440)),
    { width: 0, height: 0 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('fitWidth', 3840, 2160, 1920, 1080)),
    { width: 1920, height: 1080 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('fitWidth', 1920, 2880, 1920, 1080)),
    { width: 0, height: 0 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('actual', 7680, 4320, 2560, 1440)),
    { width: 0, height: 0 },
  );
});

test('decodeSizeFor falls back safely when header probe fails (0x0)', () => {
  // zoom uses PreserveAspectCrop, so physical screen bounds stay aspect-safe.
  assert.deepEqual(
    plain(decodeSizeFor('zoom', 0, 0, 2560, 1440)),
    { width: 2560, height: 1440 },
  );
  // fitHeight/fitWidth/actual use Image.Stretch, so 0x0 must remain unconstrained.
  assert.deepEqual(
    plain(decodeSizeFor('fitHeight', 0, 0, 2560, 1440)),
    { width: 0, height: 0 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('fitWidth', 0, 0, 2560, 1440)),
    { width: 0, height: 0 },
  );
  assert.deepEqual(
    plain(decodeSizeFor('actual', 0, 0, 2560, 1440)),
    { width: 0, height: 0 },
  );
});

test('Background.qml enforces upstream memory, layer, and teardown invariants', () => {
  assert.ok(!/mipmap:\s*true/.test(bgSource), 'wallpaper Images do not enable mipmap: true');
  assert.ok(
    /id:\s*revealMask[\s\S]*?layer\.enabled:\s*panel\.incPath\s*!==\s*""/.test(bgSource),
    'revealMask layer is only allocated while panel.incPath is active',
  );
  assert.ok(
    /id:\s*incomingLayer[\s\S]*?layer\.enabled:\s*panel\.incPath\s*!==\s*""\s*&&\s*panel\.maskReady/.test(bgSource),
    'incomingLayer keeps its mask enabled through handoff teardown',
  );
  assert.ok(
    /FrameAnimation\s*\{[\s\S]*?readyFrames\s*<\s*2/.test(bgSource),
    'baseReady waits two rendered frames via FrameAnimation before tearing down incomingLayer',
  );
  assert.ok(
    /function maybeFinishTransition\(\)/.test(bgSource),
    'transition teardown checks live panel.baseReady instances',
  );
  assert.ok(
    /sourceSize:\s*panel\.decodeSize\(panel\.dispPath\)/.test(bgSource)
      && /sourceSize:\s*panel\.decodeSize\(panel\.oldPath\)/.test(bgSource)
      && /sourceSize:\s*panel\.decodeSize\(panel\.incPath\)/.test(bgSource),
    'wallpaper Images bind atomic sourceSize instead of split width/height',
  );
  assert.ok(
    !/sourceSize\.(width|height)\s*:/.test(bgSource),
    'no split sourceSize.width/height bindings remain',
  );
  assert.ok(
    /function recoverBackground\(failedPath\)/.test(bgSource),
    'stock-mode dangling symlink recovery is present',
  );
});

const diffPerScreenTransition = qmlFunction(bgSource, 'diffPerScreenTransition');

test('diffPerScreenTransition keeps unchanged/pinned monitors out of animated incomingMap', () => {
  const diff = plain(diffPerScreenTransition(
    ['DP-2', 'HDMI-A-1'],
    { 'DP-2': '/a.png', 'HDMI-A-1': '/b.png' },
    { 'DP-2': '/a.png', 'HDMI-A-1': '/c.png' },
    false,
  ));
  assert.equal(diff.changed, true);
  assert.equal(diff.hasNextIncoming, true);
  assert.deepEqual(diff.nextIncoming, { 'HDMI-A-1': '/c.png' });
  assert.deepEqual(diff.nextOld, { 'HDMI-A-1': '/b.png' });
  assert.deepEqual(diff.nextDisplayed, { 'DP-2': '/a.png', 'HDMI-A-1': '/b.png' });
});

test('diffPerScreenTransition preserves unchanged monitors during instant transitions', () => {
  const diff = plain(diffPerScreenTransition(
    ['DP-2', 'HDMI-A-1'],
    { 'DP-2': '/a.png', 'HDMI-A-1': '/b.png' },
    { 'DP-2': '/a.png', 'HDMI-A-1': '/c.png' },
    true,
  ));
  assert.equal(diff.changed, true);
  assert.deepEqual(diff.nextIncoming, { 'DP-2': '/a.png', 'HDMI-A-1': '/c.png' });
  assert.deepEqual(diff.nextDisplayed, { 'DP-2': '/a.png', 'HDMI-A-1': '/b.png' });
});

test('diffPerScreenTransition reports unchanged when all screens keep current image', () => {
  const diff = plain(diffPerScreenTransition(
    ['DP-2', 'HDMI-A-1'],
    { 'DP-2': '/a.png', 'HDMI-A-1': '/b.png' },
    { 'DP-2': '/a.png', 'HDMI-A-1': '/b.png' },
    false,
  ));
  assert.equal(diff.changed, false);
  assert.equal(diff.hasNextIncoming, false);
  assert.deepEqual(diff.nextIncoming, {});
});

test('Background.qml eliminates redundant folder-shuffle decodes', () => {
  assert.ok(
    /readonly property bool needsOldFrame:\s*panel\.oldPath\s*!==\s*""[\s\S]*?panel\.oldPath\s*!==\s*panel\.dispPath/.test(bgSource),
    'oldFrame is skipped whenever oldPath already matches base dispPath',
  );
  assert.ok(
    /id:\s*oldFrame[\s\S]*?source:\s*needsOldFrame\s*&&\s*panel\.sizeReady\(panel\.oldPath\)/.test(bgSource),
    'oldFrame.source stays empty when needsOldFrame is false',
  );
  assert.ok(
    /id:\s*incomingFrame[\s\S]*?cache:\s*true/.test(bgSource),
    'incomingFrame enables QQuickPixmapCache so base handoff is a cache hit',
  );
  assert.ok(
    /function onBackgroundVersionChanged\(\)[\s\S]*?panel\.maybeStartReveal\(\)/.test(bgSource),
    'panel re-checks incoming readiness on backgroundVersion changes',
  );
});

const parseIdentifyBatch = qmlFunction(bgSource, 'parseIdentifyBatch');

test('parseIdentifyBatch records scene 0 only and handles spaces in paths', () => {
  const batch = ['/wallpapers/anim.gif', '/wallpapers/my folder/photo 1.png'];
  const output = [
    '0 1920 1080 /wallpapers/anim.gif',
    '1 400 300 /wallpapers/anim.gif',
    '2 400 300 /wallpapers/anim.gif',
    '0 2560 1440 /wallpapers/my folder/photo 1.png',
  ].join('\n');
  const parsed = plain(parseIdentifyBatch(output, batch));
  assert.deepEqual(parsed.resolved, {
    '/wallpapers/anim.gif': { width: 1920, height: 1080 },
    '/wallpapers/my folder/photo 1.png': { width: 2560, height: 1440 },
  });
  assert.equal(parsed.failedPath, '');
  assert.deepEqual(parsed.remaining, []);
});

test('parseIdentifyBatch keeps valid paths before a failure and marks only the first unparsed path', () => {
  const batch = ['/ok1.png', '/corrupt:file.png', '/ok2.png', '/ok3.png'];
  const output = '0 3840 2160 /ok1.png\n';
  const parsed = plain(parseIdentifyBatch(output, batch));
  assert.deepEqual(parsed.resolved, {
    '/ok1.png': { width: 3840, height: 2160 },
  });
  assert.equal(parsed.failedPath, '/corrupt:file.png');
  assert.deepEqual(parsed.remaining, ['/ok2.png', '/ok3.png']);
});

test('Background.qml batches magick identify probes and pre-probes nextPicks after settle', () => {
  assert.ok(
    /"magick",\s*"identify",\s*"-ping",\s*"-format",\s*"%\[scene\] %w %h %i\\n",\s*"--"/.test(bgSource),
    'sizeProbe runs batched magick identify -ping with scene-tagged format',
  );
  assert.ok(
    /function maybeFinishTransition\(\)[\s\S]*?pruneNativeSizes\(\)[\s\S]*?preProbeNextPicks\(\)/.test(bgSource),
    'nextPicks are pre-probed after reveal teardown settles',
  );
  assert.ok(
    /function pruneNativeSizes\(\)[\s\S]*?nextPicks\(\)/.test(bgSource),
    'pruneNativeSizes retains pre-probed nextPicks entries',
  );
});

const shellSettingsSource = readFileSync(new URL('../ShellSettings.qml', import.meta.url), 'utf8');
const poolConfigKeyFor = qmlFunction(bgSource, 'poolConfigKeyFor');

test('poolConfigKeyFor is order-independent and ignores monitor count for shared folders', () => {
  const keyA = JSON.stringify(['/wallpapers/land', true]);
  const keyB = JSON.stringify(['/wallpapers/port', true]);
  assert.equal(poolConfigKeyFor([keyA, keyB]), poolConfigKeyFor([keyB, keyA]));
  assert.equal(poolConfigKeyFor([keyA]), poolConfigKeyFor([keyA]));
  assert.notEqual(
    poolConfigKeyFor([JSON.stringify(['/wallpapers', true])]),
    poolConfigKeyFor([JSON.stringify(['/wallpapers', false])]),
  );
});

test('Background.qml separates pool rescans from selection/scaling edits and deduplicates ShellSettings', () => {
  assert.ok(
    /function handleConfigChange\(\)[\s\S]*?poolChanged[\s\S]*?applySelectionChange\(\)/.test(bgSource),
    'configReload dispatches pool rescans separately from selection changes',
  );
  assert.ok(
    /function computeSelectionConfigKey\(\)[\s\S]*?c\.mode,\s*c\.pinned/.test(bgSource)
      && !/function computeSelectionConfigKey\(\)[\s\S]*?c\.scaling/.test(bgSource),
    'scaling changes are excluded from selection/pool reload keys',
  );
  assert.ok(
    /function handleScreensChanged\(\)[\s\S]*?preserveDisplayedAfterScan/.test(bgSource),
    'monitor hotplug scans only missing folders and preserves existing displays',
  );
  assert.ok(
    /function usablePoolCount\(\)/.test(bgSource)
      && /poolSize:\s*root\.usablePoolCount\(\)/.test(bgSource)
      && /if \(usablePoolCount\(\) === 0\) return/.test(bgSource),
    'status IPC and replaceBadImage use allocation-free usablePoolCount()',
  );
  assert.ok(
    /queue\.slice\(take\)/.test(bgSource) && !/queue\.shift\(\)/.test(bgSource),
    'dealNext uses chunk slicing instead of per-item array shift()',
  );
  assert.ok(
    /property string _settingsJson:\s*"\{\}"/.test(shellSettingsSource)
      && /if \(nextJson !== _settingsJson\)/.test(shellSettingsSource),
    'ShellSettings deduplicates unchanged plugin settings writes',
  );
});



