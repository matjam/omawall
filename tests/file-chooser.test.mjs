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

test('BarWidget.qml removes GridView gallery, routes dialogs via XDG portal, and decodes preview lazily', () => {
  assert.doesNotMatch(barWidgetSource, /\bGridView\b/);
  assert.doesNotMatch(barWidgetSource, /\bpickerImages\b/);
  assert.doesNotMatch(barWidgetSource, /\bhead -500\b/);
  assert.match(barWidgetSource, /id:\s*browseProc[\s\S]*?GDK_DEBUG:\s*"portals"[\s\S]*?GTK_USE_PORTAL:\s*"1"/);
  assert.match(barWidgetSource, /id:\s*imagePickProc[\s\S]*?GDK_DEBUG:\s*"portals"[\s\S]*?GTK_USE_PORTAL:\s*"1"/);
  assert.match(barWidgetSource, /Util\.fileUrl\(root\.expandHome\(root\.current\.pinned\)\)/);
  assert.match(barWidgetSource, /id:\s*pinnedPreview[\s\S]*?root\.opened\s*&&\s*root\.tab\s*===\s*"displays"/);
  assert.match(barWidgetSource, /textFormat:\s*Text\.PlainText/);
});
