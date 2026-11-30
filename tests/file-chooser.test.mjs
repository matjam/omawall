import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { test } from 'node:test';

const barWidgetSource = readFileSync(new URL('../BarWidget.qml', import.meta.url), 'utf8');

function extractHelpers(names, home = '/home/alice') {
  const parts = [`const home = ${JSON.stringify(home)};`];
  for (const name of names) {
    const match = barWidgetSource.match(new RegExp('  function ' + name + '\\([^]*?\\n  \\}'));
    assert.ok(match, 'BarWidget.qml defines ' + name);
    parts.push(match[0]);
  }
  parts.push(`({ ${names.join(', ')} })`);
  return vm.runInNewContext(parts.join('\n'));
}

function plain(value) {
  return JSON.parse(JSON.stringify(value));
}

const helpers = extractHelpers([
  'expandHome',
  'parentDirOf',
  'dirArg',
  'folderDialogCommand',
  'imageDialogCommand',
  'fitPreviewSize',
  'computeDisplayLayout',
]);

test('expandHome resolves ~ and ~/ paths', () => {
  assert.equal(helpers.expandHome(''), '');
  assert.equal(helpers.expandHome('~'), '/home/alice');
  assert.equal(helpers.expandHome('~/Pictures/wallpapers'), '/home/alice/Pictures/wallpapers');
  assert.equal(helpers.expandHome('/mnt/media/walls'), '/mnt/media/walls');
});

test('parentDirOf and dirArg normalize home, root, and trailing slashes', () => {
  assert.equal(helpers.parentDirOf(''), '');
  assert.equal(helpers.parentDirOf('relative.png'), '');
  assert.equal(helpers.parentDirOf('/sky.png'), '/');
  assert.equal(helpers.parentDirOf('~/Pictures/favs/sky.png'), '/home/alice/Pictures/favs');

  assert.equal(helpers.dirArg(''), '');
  assert.equal(helpers.dirArg('/'), '/');
  assert.equal(helpers.dirArg('///'), '/');
  assert.equal(helpers.dirArg('~/Pictures/walls///'), '/home/alice/Pictures/walls/');
});

test('folderDialogCommand expands ~ and normalizes trailing slashes', () => {
  assert.deepEqual(plain(helpers.folderDialogCommand('')), [
    'zenity',
    '--file-selection',
    '--directory',
    '--title=Choose a wallpaper folder',
  ]);
  assert.deepEqual(plain(helpers.folderDialogCommand('~/Pictures/walls///')), [
    'zenity',
    '--file-selection',
    '--directory',
    '--title=Choose a wallpaper folder',
    '--filename=/home/alice/Pictures/walls/',
  ]);
});

test('imageDialogCommand prefers pinned parent folder, falls back to configured folder, and filters images', () => {
  const fromPinned = plain(helpers.imageDialogCommand('~/Pictures/favs/sky.png', '/mnt/walls'));
  assert.equal(fromPinned[0], 'zenity');
  assert.ok(fromPinned.includes('--file-selection'));
  assert.ok(!fromPinned.includes('--directory'));
  assert.ok(fromPinned.some((arg) => arg.startsWith('--file-filter=Images |') && arg.includes('*.png') && arg.includes('*.webp')));
  assert.ok(fromPinned.includes('--file-filter=All files | *'));
  assert.ok(fromPinned.includes('--filename=/home/alice/Pictures/favs/'));

  const fromFolder = plain(helpers.imageDialogCommand('', '/mnt/walls/'));
  assert.ok(fromFolder.includes('--filename=/mnt/walls/'));

  const noStart = plain(helpers.imageDialogCommand('', ''));
  assert.ok(!noStart.some((arg) => arg.startsWith('--filename=')));
});

test('fitPreviewSize matches landscape, portrait, ultrawide, and fallback aspect ratios', () => {
  // 16:9 landscape fits height 180 -> 320x180
  assert.deepEqual(
    plain(helpers.fitPreviewSize(2560, 1440, 16, 9, 392, 180, 56, 48)),
    { width: 320, height: 180 },
  );
  // 9:21 portrait fits height 180 -> 76x180 (narrow portrait card, zero cropping)
  assert.deepEqual(
    plain(helpers.fitPreviewSize(1080, 2560, 16, 9, 392, 180, 56, 48)),
    { width: 76, height: 180 },
  );
  // 21:9 ultrawide fits width 392 -> 392x164
  assert.deepEqual(
    plain(helpers.fitPreviewSize(3440, 1440, 16, 9, 392, 180, 56, 48)),
    { width: 392, height: 164 },
  );
  // Empty state falls back to monitor aspect ratio with readable minWidth
  assert.deepEqual(
    plain(helpers.fitPreviewSize(0, 0, 1080, 2560, 392, 140, 180, 80)),
    { width: 180, height: 140 },
  );
  assert.deepEqual(
    plain(helpers.fitPreviewSize(0, 0, 2560, 1440, 392, 140, 180, 80)),
    { width: 249, height: 140 },
  );
});

test('computeDisplayLayout scales heterogeneous landscape + portrait monitors and handles overlaps', () => {
  // Empty input
  assert.deepEqual(plain(helpers.computeDisplayLayout([], 260, 130, 3)), {
    width: 0,
    height: 0,
    items: [],
  });

  // Single 16:9 monitor centered horizontally with no gap inset
  const single = plain(
    helpers.computeDisplayLayout(
      [{ name: 'eDP-1', x: 0, y: 0, width: 1920, height: 1080 }],
      260,
      130,
      3,
    ),
  );
  assert.equal(single.items.length, 1);
  assert.equal(single.items[0].width, 231);
  assert.equal(single.items[0].height, 130);
  assert.equal(single.items[0].x, 14);
  assert.equal(single.items[0].y, 0);

  // Landscape DP-2 beside vertical HDMI-A-1 preserves relative position and orientation
  const mixed = plain(
    helpers.computeDisplayLayout(
      [
        { name: 'DP-2', x: 0, y: 704, width: 2048, height: 1152 },
        { name: 'HDMI-A-1', x: 2048, y: 0, width: 1080, height: 2560 },
      ],
      260,
      130,
      3,
    ),
  );
  assert.equal(mixed.items.length, 2);
  const dp = mixed.items[0];
  const hdmi = mixed.items[1];
  assert.ok(dp.width > dp.height, 'landscape monitor stays wider than tall');
  assert.ok(hdmi.height > hdmi.width, 'portrait monitor stays taller than wide');
  assert.ok(hdmi.x >= dp.x + dp.width, 'portrait monitor stays to the right of landscape monitor');
  assert.ok(dp.y > hdmi.y, 'landscape monitor preserves vertical offset');
  assert.ok(mixed.height <= 130 && mixed.width <= 260, 'layout fits inside bounds');

  // Overlapping/mirrored screens fall back to clean non-overlapping side-by-side layout
  const mirrored = plain(
    helpers.computeDisplayLayout(
      [
        { name: 'DP-1', x: 0, y: 0, width: 1920, height: 1080 },
        { name: 'HDMI-1', x: 0, y: 0, width: 1920, height: 1080 },
      ],
      260,
      130,
      3,
    ),
  );
  assert.equal(mirrored.items.length, 2);
  assert.ok(
    mirrored.items[1].x >= mirrored.items[0].x + mirrored.items[0].width,
    'overlapping displays do not stack on top of each other',
  );
});

test('BarWidget.qml removes GridView gallery, routes dialogs via XDG portal, and decodes previews lazily', () => {
  assert.doesNotMatch(barWidgetSource, /\bGridView\b/);
  assert.doesNotMatch(barWidgetSource, /\bpickerImages\b/);
  assert.doesNotMatch(barWidgetSource, /\bhead -500\b/);
  assert.match(barWidgetSource, /id:\s*browseProc[\s\S]*?GDK_DEBUG:\s*"portals"[\s\S]*?GTK_USE_PORTAL:\s*"1"/);
  assert.match(barWidgetSource, /id:\s*imagePickProc[\s\S]*?GDK_DEBUG:\s*"portals"[\s\S]*?GTK_USE_PORTAL:\s*"1"/);
  assert.match(barWidgetSource, /Util\.fileUrl\(root\.expandHome\(root\.current\.pinned\)\)/);
  assert.match(barWidgetSource, /id:\s*pinnedPreview[\s\S]*?root\.opened\s*&&\s*root\.tab\s*===\s*"displays"/);

  // Hover layout map is read-only and gates thumbnail decoding on preview.visible (B4)
  const mapMatch = barWidgetSource.match(/id:\s*hoverLayoutMap[\s\S]*?id:\s*panel/);
  assert.ok(mapMatch, 'BarWidget.qml defines hoverLayoutMap before panel');
  assert.match(mapMatch[0], /source:\s*\(preview\.visible\s*&&\s*monitorTile\.nextPath\s*!==\s*""\)/);
  assert.match(mapMatch[0], /cache:\s*false/);
  assert.doesNotMatch(mapMatch[0], /\bMouseArea\b|\bDragHandler\b/);

  // Dynamic filename displays enforce Text.PlainText
  assert.match(barWidgetSource, /textFormat:\s*Text\.PlainText\s*\n\s*text:\s*modelData\.screen\s*\+\s*"  ·  "\s*\+\s*modelData\.file/);
});
