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
