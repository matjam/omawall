import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import QtQuick
import QtQuick.Effects
import QtQuick.Shapes
import qs.Commons
import qs.Ui

// Cloned from omarchy.background and extended with folder mode.
//
// With no folder configured this behaves exactly like the stock plugin: one
// image for every display, driven by the ~/.local/state/omarchy/current/background
// symlink and the theme-transition IPC.
//
// With a folder configured, the image pool comes from that folder instead and
// every display is dealt its own random pick. Theme switches still apply their
// color payload — only the image choice is taken over — so `omarchy theme set`
// keeps recoloring the bar correctly.
//
// All transition state is per-screen (keyed by screen name) in both modes; the
// global mode simply fills every key with the same value. That keeps one code
// path for the reveal animation.
Item {
  id: root

  // Injected by the shell's service loader (see shell.qml ensureService).
  property var shell: null
  property var manifest: null

  readonly property string home: Quickshell.env("HOME")
  readonly property string stateHome: home + "/.local/state"
  readonly property string currentBackgroundLink: stateHome + "/omarchy/current/background"
  readonly property string currentThemeBackgrounds: stateHome + "/omarchy/current/theme/backgrounds"

  // ------------------------------------------------------------- settings

  readonly property string pluginId: (manifest && manifest.id) || "matjam.omawall"
  readonly property var settings: shellSettings.settings

  ShellSettings {
    id: shellSettings
    pluginId: root.pluginId
  }

  readonly property bool perDisplay: setting("perDisplay", true) === true
  readonly property int intervalSec: Math.max(0, Number(setting("intervalSec", 0)) || 0)

  // ---------------------------------------------------- per-display config
  //
  // Each display can carry its own folder, mode and scaling, held under
  // displayConfig keyed by output name. With perDisplayConfig off every
  // display reads the shared "all" entry instead, so the two arrangements are
  // one lookup rather than two code paths.
  //
  // Nothing migrates anything. A settings file written before this existed has
  // folder and recursive at the top level, and the lookup falls back to them,
  // so an install that never opens the panel keeps working and one that does
  // is upgraded by the first edit.
  readonly property bool perDisplayConfig: setting("perDisplayConfig", false) === true
  readonly property var displayConfig: setting("displayConfig", null)

  // What the rebuild below actually watches.
  //
  // `settings` is read out of shell.json, and the shell replaces that whole
  // object on every write -- by any plugin, about any
  // setting. `displayConfig` therefore arrives as a new object with identical
  // contents whenever some other widget saves a checkbox, and QML compares var
  // properties by reference: it cannot tell that nothing changed. Watching the
  // serialised form can, which is the difference between a rescan when the
  // folder is edited and a rescan every time anything anywhere is edited.
  readonly property string displayConfigKey: JSON.stringify(displayConfig)
  readonly property bool legacyRecursive: setting("recursive", true) === true
  property string appliedPoolKey: ""
  property string appliedSelectionKey: ""
  property bool preserveDisplayedAfterScan: false

  function poolConfigKeyFor(keys) {
    return JSON.stringify((keys || []).slice().sort())
  }

  function computePoolConfigKey() {
    return poolConfigKeyFor(distinctPoolKeys())
  }

  function computeSelectionConfigKey() {
    var names = screenNames().slice().sort()
    var parts = []
    for (var i = 0; i < names.length; i++) {
      var c = configFor(names[i])
      parts.push([names[i], c.mode, c.pinned, c.folder !== ""])
    }
    return JSON.stringify(parts)
  }

  readonly property var defaultDisplayConfig: ({
    folder: "", recursive: true, mode: "shuffle", pinned: "", scaling: "zoom"
  })

  function rawConfigFor(name) {
    var dc = displayConfig
    if (!dc || typeof dc !== "object") return null
    var key = (perDisplayConfig && name) ? String(name) : "all"
    if (dc[key] && typeof dc[key] === "object") return dc[key]
    // A display plugged in after the others has no entry of its own yet;
    // "all" is a better starting point than an empty folder.
    if (dc.all && typeof dc.all === "object") return dc.all
    return null
  }

  function configFor(name) {
    var c = rawConfigFor(name)
    var pick = function(key, legacy) {
      if (c && c[key] !== undefined && c[key] !== null) return c[key]
      return legacy
    }
    var mode = String(pick("mode", "shuffle"))
    var scaling = String(pick("scaling", "zoom"))
    return {
      folder: expandHome(String(pick("folder", setting("folder", ""))).trim()),
      recursive: pick("recursive", setting("recursive", true)) === true,
      mode: mode === "single" ? "single" : "shuffle",
      pinned: expandHome(String(pick("pinned", "")).trim()),
      scaling: ["zoom", "fitHeight", "fitWidth", "actual"].indexOf(scaling) !== -1 ? scaling : "zoom"
    }
  }

  // Displays sharing a folder share a pool and a deal queue: dealing them
  // independently would let the same image land on both at once and would
  // undo the guarantee that every image shows before any repeats.
  // JSON rather than a delimiter: a folder path may contain any character, so
  // there is no separator that could be split back out again safely.
  function poolKeyFor(name) {
    var c = configFor(name)
    return c.folder === "" ? "" : JSON.stringify([c.folder, c.recursive])
  }

  function poolKeyFolder(key) { try { return JSON.parse(key)[0] } catch (e) { return "" } }
  function poolKeyRecursive(key) { try { return JSON.parse(key)[1] === true } catch (e) { return true } }

  // ------------------------------------------------------------------ scaling
  //
  // Only "zoom" maps onto a QML fillMode. Fitting a single axis needs the
  // image's natural size, so the other three are resolved to an explicit size
  // here and drawn with fillMode Stretch -- exact dimensions, aspect already
  // correct. Before the image has loaded its natural size reads as 0, so the
  // box is returned and the picture simply fills until it knows better.
  function scaledW(mode, natW, natH, boxW, boxH) {
    if (natW <= 0 || natH <= 0) return boxW
    if (mode === "actual") return natW
    if (mode === "fitHeight") return natW * (boxH / natH)
    return boxW
  }

  function scaledH(mode, natW, natH, boxW, boxH) {
    if (natW <= 0 || natH <= 0) return boxH
    if (mode === "actual") return natH
    if (mode === "fitWidth") return natH * (boxW / natW)
    return boxH
  }

  // Resolve the decode bounding box (in physical pixels) for a wallpaper.
  // Returns { width: 0, height: 0 } when decoding should remain unconstrained
  // (actual mode, already display-sized or smaller images, or probe failure in
  // Stretch-based modes where a screen-sized box would distort aspect).
  function decodeSizeFor(scaling, natW, natH, physW, physH) {
    if (physW <= 0 || physH <= 0) return { width: 0, height: 0 }
    if (scaling === "actual") return { width: 0, height: 0 }
    if (natW <= 0 || natH <= 0) {
      return scaling === "zoom" ? { width: physW, height: physH } : { width: 0, height: 0 }
    }
    if (scaling === "fitHeight") {
      if (natH <= physH) return { width: 0, height: 0 }
      return { width: Math.max(1, Math.round(natW * physH / natH)), height: physH }
    }
    if (scaling === "fitWidth") {
      if (natW <= physW) return { width: 0, height: 0 }
      return { width: physW, height: Math.max(1, Math.round(natH * physW / natW)) }
    }
    // zoom (PreserveAspectCrop): only cap when the image exceeds the screen on
    // both axes; otherwise Qt would scale up or round fractional DPR.
    if (natW <= physW || natH <= physH) return { width: 0, height: 0 }
    return { width: physW, height: physH }
  }

  function distinctPoolKeys() {
    var names = screenNames()
    var seen = ({})
    var keys = []
    for (var i = 0; i < names.length; i++) {
      var k = poolKeyFor(names[i])
      if (k === "" || seen[k]) continue
      seen[k] = true
      keys.push(k)
    }
    return keys
  }


  // Theme generation. autoTheme drives it from every shuffle; the IPC command
  // below runs it once regardless, so the palette can be refreshed by hand
  // while auto stays off.
  readonly property bool shuffleOnWake: setting("shuffleOnWake", false) === true
  readonly property bool autoTheme: setting("autoTheme", false) === true
  readonly property string primaryDisplay: String(setting("primaryDisplay", "")).trim()
  readonly property string themeMode: String(setting("themeMode", "dark")) === "light" ? "light" : "dark"

  LocalPath {
    id: localPath
  }

  readonly property string themeGenerator: localPath.fromUrl(Qt.resolvedUrl("bin/omawall-generate-theme"))
  // For the paths that still speak of a single folder -- the status IPC and
  // the bar tooltip. The primary display's is the one a single-folder setup
  // has anyway.
  readonly property string folder: configFor(primaryScreenName()).folder

  // Bindings may use folderMode freely. Imperative code must not: when the
  // shell injects `shell` after construction this and its inputs all
  // re-evaluate, and QML gives no ordering guarantee between a dependent
  // binding and an onXChanged handler, so a handler reading it could still see
  // the pre-change value. hasFolder() reads the settings directly.
  readonly property bool folderMode: hasFolder()

  // True when omawall owns the wallpaper on any display, whether that display
  // shuffles a folder or is pinned to one image.
  function hasFolder() {
    var names = screenNames()
    for (var i = 0; i < names.length; i++) {
      var c = configFor(names[i])
      if (c.folder !== "" || c.pinned !== "") return true
    }
    return false
  }

  // True when at least one display would actually change. A display in single
  // mode keeps its pinned image, so on an all-single desktop there is no next
  // image to fetch and the bar hides the button rather than offering a no-op.
  function hasShuffling() {
    var names = screenNames()
    for (var i = 0; i < names.length; i++) {
      var c = configFor(names[i])
      if (c.mode === "shuffle" && c.folder !== "") return true
    }
    return false
  }

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function expandHome(path) {
    if (!path) return ""
    if (path === "~") return home
    if (path.indexOf("~/") === 0) return home + path.substring(1)
    return path
  }

  // ------------------------------------------------------- transition state

  // screenName -> path. Reassigned wholesale (never mutated) so the delegate
  // bindings below actually re-evaluate.
  property var displayedMap: ({})
  property var incomingMap: ({})
  property var oldMap: ({})

  // Global-mode bookkeeping, kept so the stock symlink/theme paths behave
  // identically to upstream.
  property string currentBackground: ""
  property string failedBackground: ""
  property int recoverVersion: -1

  // Native pixel size per wallpaper path, read from the file header before the
  // image loads so oversized wallpapers decode at display size without
  // upscaling smaller images.
  property var nativeSizes: ({})
  property var sizeQueue: []
  property bool probeAvailable: true
  property int probeSeq: 0

  property bool finishingTransition: false
  property int backgroundVersion: 0
  property int revealStartedVersion: -1
  property int pendingThemeVersion: -1
  property string pendingColorsRaw: ""
  property string pendingShellRaw: ""
  property real revealProgress: 1

  function imageUrl(path) {
    return Util.fileUrl(path)
  }

  function screenNames() {
    var screens = Quickshell.screens || []
    var names = []
    for (var i = 0; i < screens.length; i++) names.push(String(screens[i].name))
    return names
  }

  // The display whose image stands for the whole desktop: it feeds the state
  // symlink the lock screen reads, and the palette the theme is built from. An
  // unset or disconnected primaryDisplay falls back to the first screen rather
  // than to nothing, so unplugging a monitor cannot leave either without a
  // source.
  function primaryScreenName() {
    var names = screenNames()
    if (!names.length) return ""
    if (primaryDisplay && names.indexOf(primaryDisplay) !== -1) return primaryDisplay
    // Sorted, not names[0]: Quickshell.screens comes back in a different order
    // between restarts, and an unsorted fallback would silently change which
    // display the theme is derived from. Alphabetical is arbitrary but stable,
    // which is the property that matters.
    return names.slice().sort()[0]
  }

  // ------------------------------------------------------------- image pool

  property bool poolLoaded: false

  // Paths Qt refused to decode, kept as a set so each is only diagnosed once.
  // A file can be in the folder and still be undecodable: larger than Qt's
  // image allocation limit, truncated, or renamed to an extension it is not.
  // The scan cannot tell -- only the decoder can -- so the pool is filtered
  // here as failures surface rather than up front.
  property var badImages: ({})

  // poolKey -> [paths]. One entry per distinct folder in use, so two displays
  // pointed at the same folder share both the pool and the deal queue below.
  property var pools: ({})

  function poolFor(key) { return pools[key] || [] }

  function usablePoolFor(key) {
    var bad = badImages
    return poolFor(key).filter(function(p) { return !bad[p] })
  }

  // Count every usable image across every pool without building an
  // intermediate array, for status IPC and bad-image checks. Deduped: shared
  // folders would otherwise be counted once per display using them.
  function usablePoolCount() {
    var bad = badImages
    var seen = ({})
    var count = 0
    for (var key in pools) {
      var list = pools[key] || []
      for (var i = 0; i < list.length; i++) {
        var p = list[i]
        if (bad[p] || seen[p]) continue
        seen[p] = true
        count += 1
      }
    }
    return count
  }

  // Scans run one at a time through a single Process rather than one Process
  // per folder: the count is driven by how many displays are configured
  // differently, and a queue keeps that from becoming a fork storm.
  property var scanQueue: []
  property string scanningKey: ""

  function rescan() {
    // Clearing the skip list here makes a rescan the way to retry a file that
    // has since been repaired or replaced. The cost of being wrong is one
    // failed decode, after which it is skipped again.
    badImages = ({})
    preserveDisplayedAfterScan = false
    if (scanProc.running) scanProc.running = false
    pools = ({})
    dealQueues = ({})
    poolLoaded = false
    if (!hasFolder()) return
    scanQueue = distinctPoolKeys()
    drainScans()
  }

  function drainScans() {
    if (scanProc.running) return
    if (!scanQueue.length) {
      poolLoaded = true
      var preserve = preserveDisplayedAfterScan
      preserveDisplayedAfterScan = false
      if (!hasFolder()) return
      if (preserve) applySelectionChange()
      else shuffle(displayedIsEmpty())
      return
    }
    var key = scanQueue[0]
    scanQueue = scanQueue.slice(1)
    scanningKey = key
    // Newline-delimited, not -print0: StdioCollector hands the output over as
    // a string, and NUL separators do not survive that conversion.
    scanProc.command = ["bash", "-c",
      "find -L " + Util.shellQuote(poolKeyFolder(key)) +
      (poolKeyRecursive(key) ? "" : " -maxdepth 1") +
      " -type f \\( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.gif'" +
      " -o -iname '*.bmp' -o -iname '*.webp' \\) 2>/dev/null"]
    scanProc.running = true
  }

  Process {
    id: scanProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var found = String(text || "").split("\n").filter(function(p) { return p !== "" })
        var next = ({})
        for (var k in root.pools) next[k] = root.pools[k]
        next[root.scanningKey] = found
        root.pools = next
      }
    }
    // Chained on exit, not on stdout: stdout can finish before the process
    // does, and starting the next scan while this one is still running would
    // drop it.
    onExited: root.drainScans()
  }

  function displayedIsEmpty() {
    for (var k in displayedMap) if (displayedMap[k]) return false
    return true
  }

  // Fisher-Yates over a copy, so a reshuffle never reorders `pool` itself.
  function shuffled(list) {
    var out = list.slice()
    for (var i = out.length - 1; i > 0; i--) {
      var j = Math.floor(Math.random() * (i + 1))
      var tmp = out[i]; out[i] = out[j]; out[j] = tmp
    }
    return out
  }

  // ------------------------------------------------------------- deal order

  // What is left of the current pass through the pool. Images are dealt off
  // the front and the queue is reshuffled only once it empties, so a folder of
  // 500 wallpapers shows all 500 before any of them comes round again.
  //
  // Re-randomising the whole pool on every shuffle -- which is what this used
  // to do -- is sampling with replacement: over 500 shuffles you would expect
  // to see roughly a third of the folder not at all, and some images three or
  // four times. The randomness feels worse than it is, because a repeat two
  // wallpapers apart is much more noticeable than an even rotation.
  // poolKey -> remaining paths. One pass per folder, so a display pointed at a
  // small folder wraps often without dragging a larger one round with it.
  property var dealQueues: ({})

  function setQueue(key, list) {
    var next = ({})
    for (var k in dealQueues) next[k] = dealQueues[k]
    next[key] = list
    dealQueues = next
  }

  // The one place a repeat can still show up is across the wrap: the tail of a
  // pass and the head of the next are drawn independently, so an image can
  // land on the same display twice running. `avoid` is every image currently
  // on screen -- not just the primary's -- because on a two-monitor setup the
  // second draw is just as visible as the first, and guarding only the head
  // leaves it free to repeat.
  function refillQueue(key, avoid) {
    var next = shuffled(usablePoolFor(key))
    var avoidList = Array.isArray(avoid) ? avoid : (avoid ? [avoid] : [])

    // Guard the leading positions a deal will consume, and only as far as the
    // pool can actually supply alternatives. A pool no larger than the number
    // of displays has nothing to swap in, and must repeat.
    var guard = Math.min(avoidList.length, Math.max(0, next.length - avoidList.length))
    for (var i = 0; i < guard; i++) {
      if (avoidList.indexOf(next[i]) === -1) continue
      for (var j = guard; j < next.length; j++) {
        if (avoidList.indexOf(next[j]) !== -1) continue
        var tmp = next[i]; next[i] = next[j]; next[j] = tmp
        break
      }
    }
    setQueue(key, next)
  }

  // Take `count` images off a pool's queue, refilling as it runs dry. Returns
  // fewer than asked for only when that pool is empty, which is the caller's
  // cue that there is nothing to show on those displays.
  function dealNext(key, count, avoid) {
    var avoidList = Array.isArray(avoid) ? avoid.slice() : (avoid ? [avoid] : [])
    var out = []
    while (out.length < count) {
      var queue = dealQueues[key] || []
      if (!queue.length) {
        // Mid-deal refills must also avoid what this deal has already handed
        // out, or one shuffle could put the same image on two displays.
        refillQueue(key, avoidList.concat(out))
        queue = dealQueues[key] || []
        if (!queue.length) break
      }
      var take = Math.min(count - out.length, queue.length)
      for (var i = 0; i < take; i++) out.push(String(queue[i]))
      setQueue(key, queue.slice(take))
    }
    return out
  }

  // Refill a queue that has just run dry rather than waiting for the next deal
  // to need it. The same refill happens either way and the deal order is
  // unchanged; doing it now means the head of the next pass is decided ahead
  // of time, which is what lets the bar say which image each display is about
  // to get.
  function topUpQueues(picks) {
    var avoid = []
    for (var n in picks) {
      var p = String(picks[n] || "")
      if (p && avoid.indexOf(p) === -1) avoid.push(p)
    }
    var keys = distinctPoolKeys()
    for (var i = 0; i < keys.length; i++) {
      if ((dealQueues[keys[i]] || []).length) continue
      refillQueue(keys[i], avoid)
    }
  }

  // What the next advance would put on each shuffling display, peeked rather
  // than dealt. The grouping mirrors pickForScreens, and the queues are topped
  // up after every deal, so these heads are the images that call will hand out
  // rather than a guess at them.
  function nextPicks() {
    var names = screenNames()
    var out = ({})
    var groups = ({})
    var order = []
    for (var i = 0; i < names.length; i++) {
      var name = names[i]
      if (configFor(name).mode !== "shuffle") continue
      var key = poolKeyFor(name)
      if (key === "") continue
      if (!groups[key]) { groups[key] = []; order.push(key) }
      groups[key].push(name)
    }

    for (var g = 0; g < order.length; g++) {
      var members = groups[order[g]]
      var queue = dealQueues[order[g]] || []
      if (!queue.length) continue
      for (var m = 0; m < members.length; m++)
        out[members[m]] = String(perDisplay ? queue[m % queue.length] : queue[0])
    }
    return out
  }

  function dropFromQueue(path) {
    var next = ({})
    for (var k in dealQueues) {
      next[k] = dealQueues[k].filter(function(p) { return p !== path })
    }
    dealQueues = next
  }

  // Deal one image per screen. Displays are grouped by the folder they draw
  // from and dealt a group at a time, so displays sharing a folder never get
  // the same image at once while displays on different folders are unaffected
  // by each other's pool running short.
  //
  // A display in single mode keeps its pinned image and consumes nothing from
  // any queue: that is how one monitor stays put while another rotates.
  function pickForScreens() {
    var names = screenNames()
    var picks = ({})
    if (!names.length) return picks

    // What is on screen now, kept out of the head of a refilled queue.
    var avoid = []
    for (var a = 0; a < names.length; a++) {
      var showing = String(displayedMap[names[a]] || "")
      if (showing && avoid.indexOf(showing) === -1) avoid.push(showing)
    }

    // Group the shuffling displays by pool; pin the single ones as we go.
    var groups = ({})
    var order = []
    for (var i = 0; i < names.length; i++) {
      var name = names[i]
      var cfg = configFor(name)
      if (cfg.mode === "single") {
        if (cfg.pinned !== "") picks[name] = cfg.pinned
        continue
      }
      var key = poolKeyFor(name)
      if (key === "") continue
      if (!groups[key]) { groups[key] = []; order.push(key) }
      groups[key].push(name)
    }

    for (var g = 0; g < order.length; g++) {
      var poolKey = order[g]
      var members = groups[poolKey]
      if (!usablePoolFor(poolKey).length) continue

      // perDisplay only has meaning within a group: it asks whether these
      // displays mirror one image or each get their own.
      if (!perDisplay) {
        var one = dealNext(poolKey, 1, avoid)[0] || ""
        if (!one) continue
        for (var m = 0; m < members.length; m++) picks[members[m]] = one
        continue
      }

      var dealt = dealNext(poolKey, members.length, avoid)
      if (!dealt.length) continue
      for (var d = 0; d < members.length; d++) picks[members[d]] = dealt[d % dealt.length]
    }
    return picks
  }

  function shuffle(instant) {
    if (!hasFolder()) return
    if (!poolLoaded) { rescan(); return }
    var picks = pickForScreens()
    var empty = true
    for (var k in picks) { empty = false; break }
    if (empty) return
    applyPerScreen(picks, instant === true)
    syncCurrentLink(picks)
    topUpQueues(picks)
    if (instant === true || !hasIncoming()) preProbeNextPicks()
    if (autoTheme) requestTheme(primaryPick(picks))
  }

  // The user-facing "next image". Distinct from shuffle(), which is also how a
  // pinned image and a freshly scanned folder are applied and so must still run
  // when nothing is set to shuffle.
  function advance() {
    if (!hasShuffling()) return
    shuffle(false)
  }

  function primaryPick(picks) {
    var name = primaryScreenName()
    return name ? String(picks[name] || "") : ""
  }

  // ------------------------------------------------------- undecodable images

  function noteBadImage(path) {
    path = String(path || "")
    if (!path || badImages[path]) return
    var next = ({})
    for (var k in badImages) next[k] = badImages[k]
    next[path] = true
    badImages = next
    dropFromQueue(path)
    console.warn("omawall: skipping image that could not be decoded: " + path)
    replaceBadImage(path)
  }

  // Re-deal only the displays holding the bad image. Reshuffling everything
  // would punish the other monitors for one unreadable file, and the swap is
  // instant because there is nothing worth animating away from -- the failed
  // image was never visible.
  function replaceBadImage(path) {
    if (!hasFolder()) return
    if (usablePoolCount() === 0) return

    var names = screenNames()
    var picks = ({})
    var inUse = ({})
    var affected = []

    for (var i = 0; i < names.length; i++) {
      var n = names[i]
      var cur = String(incomingMap[n] || displayedMap[n] || "")
      if (!cur || cur === path || badImages[cur]) affected.push(n)
      else { picks[n] = cur; inUse[cur] = true }
    }
    if (!affected.length) return

    for (var j = 0; j < affected.length; j++) {
      // Drawn from the same queue as an ordinary deal, so a decode failure
      // costs the pass one position rather than reaching outside the rotation.
      var chosen = ""
      var drawn = ""
      var key = poolKeyFor(affected[j])
      for (var attempt = 0; attempt < 8; attempt++) {
        drawn = dealNext(key, 1, path)[0] || ""
        if (!drawn) break
        if (!perDisplay || !inUse[drawn]) { chosen = drawn; break }
      }
      // Fewer usable images than displays: repeating one beats a black screen.
      if (!chosen) chosen = drawn
      if (!chosen) return
      picks[affected[j]] = chosen
      inUse[chosen] = true
    }

    // A replacement that also fails to decode lands back here, but each pass
    // removes one path from the pool, so the retries are bounded by its size.
    applyPerScreen(picks, true)
    syncCurrentLink(picks)
    topUpQueues(picks)
    preProbeNextPicks()
    if (autoTheme) requestTheme(primaryPick(picks))
  }

  // The lock screen and `omarchy theme bg current` both read the state
  // symlink, so keep it pointed at something we are actually showing.
  function syncCurrentLink(picks) {
    var primary = primaryPick(picks)
    if (!primary) return
    linkProc.command = ["ln", "-nsf", primary, currentBackgroundLink]
    linkProc.running = true
  }

  Process { id: linkProc }

  // ------------------------------------------------------ theme generation

  // The image the applied palette was built from, so a reshuffle that happens
  // to redeal the same picture does not re-run the generator.
  property string themedFrom: ""
  property string pendingThemeImage: ""

  function currentPrimaryImage() {
    var name = primaryScreenName()
    if (!name) return ""
    return String(incomingMap[name] || displayedMap[name] || "")
  }

  function requestTheme(image) {
    image = String(image || "")
    if (!image) return
    pendingThemeImage = image
    themeDebounce.restart()
  }

  // A shuffle reassigns several maps in a row and a settings edit can land as
  // two writes; both would otherwise start a generator run per change. Coalesce
  // into one run once the dust settles.
  Timer {
    id: themeDebounce
    interval: 300
    repeat: false
    onTriggered: root.runThemeGeneration(false)
  }

  function runThemeGeneration(force) {
    var image = pendingThemeImage || currentPrimaryImage()
    if (!image) return
    if (!force && image === themedFrom) return
    // matugen plus the theme hooks take about a second. Re-arming instead of
    // queueing means a burst of shuffles ends in one run against the latest
    // image rather than a backlog of runs against stale ones.
    if (themeProc.running) { themeDebounce.restart(); return }
    themedFrom = image
    themeProc.command = [themeGenerator,
      "--image", image, "--mode", themeMode]
    themeProc.running = true
  }

  Process { id: themeProc }

  // ------------------------------------------------------------ wake shuffle

  // Shuffling on a timer is the wrong shape when autoTheme is on: applying a
  // theme retints every app Omarchy themes, which stalls the compositor for a
  // moment. Mid-sentence or mid-game that reads as a freeze. Tying the shuffle
  // to unlock and screensaver dismissal instead puts the stall where the user
  // is already waiting to resume, and where a new wallpaper is what they
  // expect to see anyway.
  //
  // These are bindings rather than one-shot lookups: services are created
  // lazily, and the shell reassigns its whole service map when one lands, so
  // they re-evaluate as soon as omarchy.lock and omarchy.idle exist.
  readonly property var lockService: (shell && shell.serviceFor) ? shell.serviceFor("omarchy.lock") : null
  readonly property var idleService: (shell && shell.serviceFor) ? shell.serviceFor("omarchy.idle") : null

  readonly property bool sessionLocked: lockService ? lockService.locked === true : false
  readonly property bool screensaverShowing: idleService ? Number(idleService.screensaverWindowCount) > 0 : false

  onSessionLockedChanged: if (!sessionLocked) wakeShuffle()
  onScreensaverShowingChanged: if (!screensaverShowing) wakeShuffle()

  function wakeShuffle() {
    if (!shuffleOnWake || !hasFolder()) return
    wakeDebounce.restart()
  }

  // Dismissing a screensaver that had already escalated to a lock clears both
  // flags a moment apart, which is one wake but two signals.
  Timer {
    id: wakeDebounce
    interval: 400
    repeat: false
    onTriggered: root.shuffle(false)
  }

  // Turning the toggle on, or changing what the palette is derived from, should
  // take effect immediately rather than at the next shuffle. force, because the
  // image has not changed -- only the instructions for reading it have.
  onAutoThemeChanged: if (autoTheme) { pendingThemeImage = ""; runThemeGeneration(true) }
  onThemeModeChanged: if (autoTheme) { pendingThemeImage = ""; runThemeGeneration(true) }
  onPrimaryDisplayChanged: if (autoTheme) { pendingThemeImage = ""; runThemeGeneration(true) }

  // --------------------------------------------------------- transitioning

  // Parse batched `magick identify -ping -format "%[scene] %w %h %i\n"` output.
  // Only scene 0 is recorded (so multi-frame GIFs do not overwrite frame 0 with
  // sub-frame canvas dimensions). Because ImageMagick aborts left-to-right at
  // the first unreadable/missing/colon-prefixed file, all paths parsed before
  // the failure are kept, only the first unparsed path is marked failed (0x0),
  // and any subsequent unparsed paths stay queued for retry.
  function parseIdentifyBatch(output, batch) {
    var wanted = ({})
    for (var i = 0; i < batch.length; i++) wanted[batch[i]] = true

    var resolved = ({})
    var lines = String(output || "").split(/\r?\n/)
    for (var j = 0; j < lines.length; j++) {
      var line = lines[j]
      if (!line) continue
      var match = line.match(/^(\d+)\s+(\d+)\s+(\d+)\s+(.+)$/)
      if (!match || match[1] !== "0") continue
      var width = parseInt(match[2], 10)
      var height = parseInt(match[3], 10)
      var path = match[4]
      if (!wanted[path] || resolved[path] !== undefined) continue
      if (width > 0 && height > 0) resolved[path] = { width: width, height: height }
    }

    var unparsed = []
    for (var k = 0; k < batch.length; k++) {
      if (resolved[batch[k]] === undefined) unparsed.push(batch[k])
    }

    return {
      resolved: resolved,
      failedPath: unparsed.length > 0 ? unparsed[0] : "",
      remaining: unparsed.length > 1 ? unparsed.slice(1) : []
    }
  }

  function recordNativeSizes(entries) {
    var hasEntry = false
    for (var k in entries) { hasEntry = true; break }
    if (!hasEntry) return
    var known = ({})
    for (var existing in nativeSizes) known[existing] = nativeSizes[existing]
    for (var path in entries) {
      var sz = entries[path]
      known[path] = {
        width: (sz && sz.width > 0) ? sz.width : 0,
        height: (sz && sz.height > 0) ? sz.height : 0
      }
    }
    nativeSizes = known
  }

  function requestNativeSizes(paths) {
    if (!paths || !paths.length) return
    if (!probeAvailable) {
      var fallback = ({})
      for (var i = 0; i < paths.length; i++) {
        var fp = String(paths[i] || "")
        if (!fp || fp.charAt(0) !== "/" || nativeSizes[fp] !== undefined) continue
        fallback[fp] = { width: 0, height: 0 }
      }
      recordNativeSizes(fallback)
      return
    }
    var added = []
    for (var j = 0; j < paths.length; j++) {
      var p = String(paths[j] || "")
      if (!p || p.charAt(0) !== "/" || nativeSizes[p] !== undefined) continue
      if (sizeQueue.indexOf(p) !== -1 || added.indexOf(p) !== -1) continue
      added.push(p)
    }
    if (!added.length) return
    sizeQueue = sizeQueue.concat(added)
    probeNextSize()
  }

  function requestNativeSize(path) {
    requestNativeSizes([path])
  }

  function collectMapPaths(maps) {
    var out = []
    for (var m = 0; m < maps.length; m++) {
      var map = maps[m]
      if (!map) continue
      for (var k in map) if (map[k]) out.push(map[k])
    }
    return out
  }

  function preProbeNextPicks() {
    if (!hasFolder() || !poolLoaded) return
    var picks = nextPicks()
    var paths = collectMapPaths([picks])
    if (paths.length) requestNativeSizes(paths)
  }

  function probeNextSize() {
    if (sizeProbe.running || sizeQueue.length === 0) return
    if (!probeAvailable) {
      var pending = sizeQueue.slice()
      sizeQueue = []
      var fallback = ({})
      for (var i = 0; i < pending.length; i++) {
        if (nativeSizes[pending[i]] === undefined) fallback[pending[i]] = { width: 0, height: 0 }
      }
      recordNativeSizes(fallback)
      return
    }
    var batch = sizeQueue.slice(0, 16)
    probeSeq += 1
    sizeProbe.seq = probeSeq
    sizeProbe.batch = batch
    sizeProbe.exited = false
    sizeProbe.exitCode = -1
    sizeProbe.streamDone = false
    sizeProbe.output = ""
    sizeProbe.command = ["magick", "identify", "-ping", "-format", "%[scene] %w %h %i\n", "--"].concat(batch)
    sizeProbe.running = true
  }

  function finishSizeProbe() {
    if (!sizeProbe.exited || !sizeProbe.streamDone) return
    var batch = sizeProbe.batch || []
    var done = ({})

    if (!probeAvailable) {
      var fallback = ({})
      for (var i = 0; i < batch.length; i++) {
        fallback[batch[i]] = { width: 0, height: 0 }
        done[batch[i]] = true
      }
      recordNativeSizes(fallback)
    } else {
      var parsed = parseIdentifyBatch(sizeProbe.output, batch)
      var updates = ({})
      for (var p in parsed.resolved) {
        updates[p] = parsed.resolved[p]
        done[p] = true
      }
      if (parsed.failedPath) {
        updates[parsed.failedPath] = { width: 0, height: 0 }
        done[parsed.failedPath] = true
      }
      recordNativeSizes(updates)
    }

    sizeQueue = sizeQueue.filter(function(queued) { return !done[queued] })
    sizeProbe.batch = []
    probeNextSize()
  }

  function pruneNativeSizes() {
    var kept = ({})
    var keepPath = function(p) {
      if (p && nativeSizes[p] !== undefined) kept[p] = nativeSizes[p]
    }
    var maps = [displayedMap, incomingMap, oldMap]
    if (hasFolder()) maps.push(nextPicks())
    for (var m = 0; m < maps.length; m++) {
      for (var k in maps[m]) keepPath(maps[m][k])
    }
    for (var i = 0; i < sizeQueue.length; i++) keepPath(sizeQueue[i])
    var activeBatch = sizeProbe.batch || []
    for (var j = 0; j < activeBatch.length; j++) keepPath(activeBatch[j])
    nativeSizes = kept
  }

  // Stock-mode recovery: a dangling symlink or deleted theme image resolves
  // back through the background link or the current theme's backgrounds dir.
  function recoverBackground(failedPath) {
    if (hasFolder()) return
    if (!failedPath || failedPath !== currentBackground) return
    failedBackground = failedPath
    if (recoverProc.running) return
    recoverVersion = backgroundVersion
    recoverProc.running = true
  }

  function finishRecovery(path) {
    if (hasFolder()) return
    path = String(path || "").trim()
    var failedPath = failedBackground
    failedBackground = ""
    if (recoverVersion !== backgroundVersion) {
      recoverBackground(failedPath)
      return
    }
    if (!path || path === failedPath) return
    applyGlobal("", path, path, true, true)
  }

  // Compute the per-screen transition maps. For animated transitions, only
  // screens whose wallpaper actually changes enter nextIncoming/nextOld so
  // pinned or unchanged displays stay completely idle. For instant transitions,
  // merge with active displayed paths so unchanged screens are never blanked.
  function diffPerScreenTransition(names, displayed, picks, instant) {
    var nextDisplayed = ({})
    var nextIncoming = ({})
    var nextOld = ({})
    var changed = false
    var hasNextIncoming = false
    for (var i = 0; i < names.length; i++) {
      var n = names[i]
      var prev = (displayed && displayed[n]) ? String(displayed[n]) : ""
      var pick = (picks && picks[n]) ? String(picks[n]) : ""
      if (prev) nextDisplayed[n] = prev
      if (pick !== prev) {
        changed = true
        if (pick) {
          nextIncoming[n] = pick
          hasNextIncoming = true
        }
        if (prev) nextOld[n] = prev
      } else if (instant && pick) {
        nextIncoming[n] = pick
        hasNextIncoming = true
      }
    }
    return {
      nextDisplayed: nextDisplayed,
      nextIncoming: nextIncoming,
      nextOld: nextOld,
      changed: changed,
      hasNextIncoming: hasNextIncoming
    }
  }

  function beginTransition(nextDisplayed, nextIncoming, nextOld, instant) {
    // Batch-probe incoming paths first (since they gate the reveal) alongside
    // any outgoing/displayed paths in a single magick invocation.
    requestNativeSizes(collectMapPaths([nextIncoming, nextOld, nextDisplayed]))

    failedBackground = ""
    revealStartedVersion = -1
    revealAnimation.stop()
    revealArmTimeout.stop()
    finishingTransition = false
    for (var panel of backgrounds.instances) panel.maskReady = false

    if (instant) {
      var merged = ({})
      for (var dk in nextDisplayed) if (nextDisplayed[dk]) merged[dk] = nextDisplayed[dk]
      for (var ik in nextIncoming) if (nextIncoming[ik]) merged[ik] = nextIncoming[ik]
      displayedMap = merged
      incomingMap = ({})
      oldMap = ({})
      revealProgress = 1
      backgroundVersion += 1
      pruneNativeSizes()
      return
    }

    displayedMap = nextDisplayed
    oldMap = nextOld
    incomingMap = nextIncoming
    revealProgress = 0
    backgroundVersion += 1
    revealArmTimeout.restart()
  }

  function applyPerScreen(picks, instant) {
    var isInstant = instant === true || displayedIsEmpty()
    var diff = diffPerScreenTransition(screenNames(), displayedMap, picks, isInstant)
    if (!diff.changed && !isInstant) return
    if (!isInstant && !diff.hasNextIncoming) return
    beginTransition(diff.nextDisplayed, diff.nextIncoming, diff.nextOld, isInstant)
  }

  // Stock single-image path: fill every screen with the same value.
  function applyGlobal(fromPath, path, finalPath, instant, force) {
    path = String(path || "").trim()
    finalPath = String(finalPath || path).trim()
    fromPath = String(fromPath || "").trim()
    if (!path || (!force && finalPath === currentBackground)) return
    currentBackground = finalPath
    if (finalPath !== path) requestNativeSize(finalPath)

    var names = screenNames()
    var nextIncoming = ({})
    var nextOld = ({})
    var nextDisplayed = ({})
    for (var i = 0; i < names.length; i++) {
      var n = names[i]
      nextIncoming[n] = path
      nextOld[n] = fromPath || displayedMap[n] || ""
      nextDisplayed[n] = displayedMap[n] || ""
    }
    beginTransition(nextDisplayed, nextIncoming, nextOld, instant === true || displayedIsEmpty())
  }

  function refreshBackground() {
    if (hasFolder()) { shuffle(false); return }
    if (!readlinkProc.running) readlinkProc.running = true
  }

  function setBackground(path, instant) {
    if (hasFolder()) { shuffle(instant); return }
    applyGlobal("", path, path, instant, false)
  }

  // ----------------------------------------------------------- theme colors

  function setPendingTheme(colorsB64, shellB64) {
    pendingColorsRaw = Util.decodeBase64(colorsB64)
    pendingShellRaw = Util.decodeBase64(shellB64)
    pendingThemeVersion = backgroundVersion
    pendingThemeFallbackTimer.restart()
  }

  function applyPendingTheme() {
    if (pendingThemeVersion < 0) return
    pendingThemeFallbackTimer.stop()
    Color.loadColors(pendingColorsRaw)
    Color.loadShell(pendingShellRaw)
    Style.scheduleRefresh()
    pendingThemeVersion = -1
    pendingColorsRaw = ""
    pendingShellRaw = ""
  }

  // In folder mode the theme's image is ignored but its palette is not: a
  // theme switch must still recolor the bar, so the payload is applied
  // immediately rather than being carried by a reveal that never starts.
  function transitionBackgroundWithTheme(fromPath, path, finalPath, colorsB64, shellB64) {
    if (hasFolder()) {
      setPendingTheme(colorsB64, shellB64)
      applyPendingTheme()
      return
    }
    applyGlobal(fromPath, path, finalPath, false, true)
    setPendingTheme(colorsB64, shellB64)
    if (revealProgress >= 1) applyPendingTheme()
  }

  function hasIncoming() {
    for (var k in incomingMap) if (incomingMap[k]) return true
    return false
  }

  // Every screen slides together, so the reveal waits until each one has
  // decoded its incoming frame. A screen that cannot decode in time, or at
  // all, does not hold the others past the grace timeout; it joins the running
  // reveal once its frame is ready.
  function startReveal(panel) {
    if (!hasIncoming()) return
    if (revealStartedVersion === backgroundVersion) {
      panel.maskReady = true
      return
    }
    for (var other of backgrounds.instances) {
      if (other.incPath !== "" && !other.incomingReady()) {
        revealArmTimeout.start()
        return
      }
    }
    beginReveal()
  }

  function beginReveal() {
    if (!hasIncoming() || revealStartedVersion === backgroundVersion) return
    revealArmTimeout.stop()
    revealStartedVersion = backgroundVersion
    for (var panel of backgrounds.instances) {
      if (panel.incomingReady()) panel.maskReady = true
    }
    applyPendingTheme()
    revealAnimation.restart()
  }

  // A screen whose image fails to decode would otherwise hold the reveal
  // forever, leaving the old wallpaper up. Start anyway after a grace period.
  Timer {
    id: revealArmTimeout
    interval: 1500
    repeat: false
    onTriggered: root.beginReveal()
  }

  // The incoming layer stays over base until base has drawn the new wallpaper
  // on every screen for two rendered frames, preventing a 1-frame flash while
  // still tearing down cleanly on cache hits and unchanged/pinned displays.
  function maybeFinishTransition() {
    if (!finishingTransition) return
    for (var panel of backgrounds.instances) {
      if (!panel.baseReady) return
    }
    incomingMap = ({})
    oldMap = ({})
    finishingTransition = false
    pruneNativeSizes()
    preProbeNextPicks()
  }

  // --------------------------------------------------------------- actions

  function openSelector() {
    // In folder mode the theme background switcher would list images we are
    // not using, so the desktop gesture reshuffles instead.
    if (hasFolder()) { rescan(); return }
    if (!bgSwitchProc.running) bgSwitchProc.running = true
  }

  function openThemeSwitcher() {
    if (!themeSwitchProc.running) themeSwitchProc.running = true
  }

  Process {
    id: sizeProbe
    property int seq: 0
    property var batch: []
    property bool exited: false
    property int exitCode: -1
    property bool streamDone: false
    property string output: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        sizeProbe.output = String(text || "")
        sizeProbe.streamDone = true
        root.finishSizeProbe()
      }
    }
    onExited: function(code) {
      sizeProbe.exited = true
      sizeProbe.exitCode = code
      root.finishSizeProbe()
    }
    onRunningChanged: {
      if (!running && !exited && batch.length > 0) {
        var failedSeq = seq
        Qt.callLater(function() {
          if (sizeProbe.seq !== failedSeq || sizeProbe.exited || sizeProbe.running) return
          root.probeAvailable = false
          sizeProbe.exited = true
          sizeProbe.streamDone = true
          sizeProbe.exitCode = -1
          root.finishSizeProbe()
        })
      }
    }
  }

  Process {
    id: bgSwitchProc
    command: ["bash", "-c", "background=$(omarchy-theme-bg-switcher); [[ -n $background ]] && omarchy-theme-bg-set \"$background\""]
    onExited: root.refreshBackground()
  }

  Process {
    id: themeSwitchProc
    command: ["bash", "-c", "theme=$(omarchy-theme-switcher); [[ -n $theme ]] && omarchy-theme-set \"$theme\" >/dev/null 2>&1 &"]
    onExited: root.refreshBackground()
  }

  Process {
    id: readlinkProc
    command: ["readlink", "-f", root.currentBackgroundLink]
    stdout: StdioCollector {
      onStreamFinished: {
        if (root.hasFolder()) return
        root.applyGlobal("", String(text || "").trim(), String(text || "").trim(), false, false)
      }
    }
  }

  // The link's target when it exists, or else the theme's first background,
  // so a link left dangling in stock mode still finds a wallpaper.
  Process {
    id: recoverProc
    command: [
      "bash", "-c",
      'target=$(readlink -f "$1"); if [[ -e $target ]]; then echo "$target"; else ' +
      'find "$2" -maxdepth 1 -type f \\( -iname "*.jpg" -o -iname "*.jpeg" -o -iname "*.png" -o -iname "*.webp" \\) | sort | head -n 1; fi',
      "resolve", root.currentBackgroundLink, root.currentThemeBackgrounds
    ]
    stdout: StdioCollector {
      onStreamFinished: root.finishRecovery(text)
    }
  }

  IpcHandler {
    target: "background"

    function refresh(): void {
      root.refreshBackground()
    }

    function set(path: string): void {
      root.setBackground(path, false)
    }

    function setInstant(path: string): void {
      root.setBackground(path, true)
    }

    function transition(fromPath: string, path: string): void {
      if (root.hasFolder()) { root.shuffle(false); return }
      root.applyGlobal(fromPath, path, path, false, false)
    }

    function themeTransition(fromPath: string, path: string, finalPath: string, colorsB64: string, shellB64: string): void {
      root.transitionBackgroundWithTheme(fromPath, path, finalPath, colorsB64, shellB64)
    }

    // Added by this clone. The queue is only reshuffled once it empties, so
    // this deals the following image rather than re-randomising anything --
    // hence "next".
    function next(): string {
      if (!root.hasFolder()) return "no folder configured"
      if (!root.hasShuffling()) return "no display is set to shuffle"
      root.advance()
      return "ok"
    }

    // The older name for the same thing, kept because it is in people's key
    // binds.
    function shuffle(): string {
      return next()
    }

    function rescan(): string {
      root.rescan()
      return "ok"
    }

    // Deliberately not gated on autoTheme: this is the manual path, for a
    // one-off palette refresh with the automatic toggle left off.
    function generateTheme(): string {
      var image = root.currentPrimaryImage()
      if (!image) return "no wallpaper is displayed yet"
      root.pendingThemeImage = image
      root.runThemeGeneration(true)
      return "ok"
    }

    function status(): string {
      return JSON.stringify({
        folder: root.folder,
        recursive: configFor(root.primaryScreenName()).recursive,
        perDisplay: root.perDisplay,
        intervalSec: root.intervalSec,
        poolSize: root.usablePoolCount(),
        skipped: Object.keys(root.badImages).length,
        queued: (root.dealQueues[root.poolKeyFor(root.primaryScreenName())] || []).length,
        screens: root.displayedMap,
        // What each shuffling display would get next, for the bar's tooltip.
        next: root.nextPicks(),
        shuffling: root.hasShuffling(),
        shuffleOnWake: root.shuffleOnWake,
        // Whether the lock and idle services were found. Without them the wake
        // shuffle silently never fires, which is otherwise indistinguishable
        // from the setting not working.
        wakeSourcesReady: !!root.lockService && !!root.idleService,
        sessionLocked: root.sessionLocked,
        screensaverShowing: root.screensaverShowing,
        autoTheme: root.autoTheme,
        themeMode: root.themeMode,
        primaryDisplay: root.primaryScreenName(),
        displays: root.screenNames()
      })
    }
  }

  // Poll the symlink so out-of-band changes (a theme switch that raced the
  // IPC, another tool writing the link) still land. Idle in folder mode.
  Timer {
    interval: 2000
    running: !root.folderMode
    repeat: true
    onTriggered: root.refreshBackground()
  }

  Timer {
    id: autoShuffleTimer
    interval: Math.max(1, root.intervalSec) * 1000
    running: root.folderMode && root.intervalSec > 0
    repeat: true
    onTriggered: root.shuffle(false)
  }

  Timer {
    id: pendingThemeFallbackTimer
    interval: 300
    repeat: false
    onTriggered: root.applyPendingTheme()
  }

  NumberAnimation {
    id: revealAnimation
    target: root
    property: "revealProgress"
    from: 0
    to: 1
    duration: Style.duration ? Style.duration(420) : 420
    easing.type: Easing.OutCubic
    onFinished: {
      var names = root.screenNames()
      var next = ({})
      for (var i = 0; i < names.length; i++) {
        var n = names[i]
        next[n] = root.incomingMap[n] || root.displayedMap[n] || ""
      }
      root.displayedMap = next
      root.finishingTransition = true
      root.revealProgress = 1
      // A base already holding the new background (pinned display or cache hit)
      // stays ready, so no change of baseReady would end the transition.
      Qt.callLater(root.maybeFinishTransition)
    }
  }

  // Coalesce config writes through one debounce timer so scaling edits do not
  // rescan or reshuffle, mode/pinned edits apply without rescanning folders,
  // and only folder/recursive changes rebuild pools.
  onDisplayConfigKeyChanged: configReload.restart()
  onPerDisplayConfigChanged: configReload.restart()
  onFolderChanged: configReload.restart()
  onLegacyRecursiveChanged: configReload.restart()
  onPerDisplayChanged: if (hasFolder()) shuffle(false)

  function handleConfigChange() {
    var nextPoolKey = computePoolConfigKey()
    var nextSelKey = computeSelectionConfigKey()
    var poolChanged = nextPoolKey !== appliedPoolKey
    var selChanged = nextSelKey !== appliedSelectionKey
    appliedPoolKey = nextPoolKey
    appliedSelectionKey = nextSelKey

    if (!hasFolder()) {
      if (poolChanged || selChanged || poolLoaded) {
        poolLoaded = false
        pools = ({})
        dealQueues = ({})
        refreshBackground()
      }
      return
    }

    if (poolChanged || (!poolLoaded && distinctPoolKeys().length > 0)) {
      rescan()
      return
    }

    if (selChanged) {
      applySelectionChange()
    }
  }

  function applySelectionChange() {
    if (!hasFolder()) { refreshBackground(); return }
    var names = screenNames()
    if (!names.length) return

    var picks = ({})
    var avoid = []
    for (var a = 0; a < names.length; a++) {
      var showing = String(displayedMap[names[a]] || "")
      if (showing && avoid.indexOf(showing) === -1) avoid.push(showing)
    }

    var needDealGroups = ({})
    var needDealOrder = []
    for (var i = 0; i < names.length; i++) {
      var n = names[i]
      var cfg = configFor(n)
      var cur = String(displayedMap[n] || "")
      if (cfg.mode === "single") {
        if (cfg.pinned !== "") picks[n] = cfg.pinned
        else if (cur !== "") picks[n] = cur
        continue
      }
      var key = poolKeyFor(n)
      if (key === "") continue
      if (cur !== "" && poolFor(key).indexOf(cur) !== -1) {
        picks[n] = cur
        continue
      }
      if (!needDealGroups[key]) { needDealGroups[key] = []; needDealOrder.push(key) }
      needDealGroups[key].push(n)
    }

    for (var g = 0; g < needDealOrder.length; g++) {
      var poolKey = needDealOrder[g]
      var members = needDealGroups[poolKey]
      if (!usablePoolFor(poolKey).length) continue
      if (!perDisplay) {
        var one = dealNext(poolKey, 1, avoid)[0] || ""
        if (!one) continue
        for (var m = 0; m < members.length; m++) picks[members[m]] = one
        continue
      }
      var dealt = dealNext(poolKey, members.length, avoid)
      if (!dealt.length) continue
      for (var d = 0; d < members.length; d++) picks[members[d]] = dealt[d % dealt.length]
    }

    if (!perDisplay) {
      var sharedPick = ({})
      for (var s = 0; s < names.length; s++) {
        var sn = names[s]
        var sc = configFor(sn)
        if (sc.mode !== "shuffle") continue
        var sk = poolKeyFor(sn)
        if (sk === "") continue
        if (sharedPick[sk] === undefined && picks[sn]) sharedPick[sk] = picks[sn]
        else if (sharedPick[sk]) picks[sn] = sharedPick[sk]
      }
    }

    var hasAny = false
    for (var k in picks) { hasAny = true; break }
    if (!hasAny) return

    applyPerScreen(picks, displayedIsEmpty())
    syncCurrentLink(picks)
    topUpQueues(picks)
    if (!hasIncoming()) preProbeNextPicks()
    if (autoTheme) requestTheme(primaryPick(picks))
  }

  function handleScreensChanged() {
    if (!hasFolder()) { refreshBackground(); return }
    appliedPoolKey = computePoolConfigKey()
    appliedSelectionKey = computeSelectionConfigKey()

    var missing = []
    var keys = distinctPoolKeys()
    for (var i = 0; i < keys.length; i++) {
      if (pools[keys[i]] === undefined && scanQueue.indexOf(keys[i]) === -1 && scanningKey !== keys[i]) {
        missing.push(keys[i])
      }
    }
    if (missing.length) {
      preserveDisplayedAfterScan = !displayedIsEmpty()
      scanQueue = scanQueue.concat(missing)
      drainScans()
      return
    }
    if (!poolLoaded && keys.length > 0) {
      rescan()
      return
    }
    applySelectionChange()
  }

  Timer {
    id: configReload
    interval: 250
    repeat: false
    onTriggered: root.handleConfigChange()
  }

  Connections {
    target: Quickshell
    // A newly-plugged display has no pick yet; scan only missing folders and
    // deal only for the new display without reshuffling existing ones.
    function onScreensChanged() {
      root.handleScreensChanged()
    }
  }

  Component.onCompleted: {
    appliedPoolKey = computePoolConfigKey()
    appliedSelectionKey = computeSelectionConfigKey()
    if (hasFolder()) rescan()
    else refreshBackground()
  }

  Variants {
    id: backgrounds
    model: Quickshell.screens

    PanelWindow {
      id: panel
      required property var modelData

      readonly property string screenKey: String(modelData.name)
      readonly property string dispPath: root.displayedMap[screenKey] || ""
      readonly property string incPath: root.incomingMap[screenKey] || ""
      readonly property string oldPath: root.oldMap[screenKey] || ""
      readonly property string scaling: root.configFor(screenKey).scaling

      screen: modelData
      visible: !remapGuard.remapping
      anchors { top: true; bottom: true; left: true; right: true }

      ScreenMoveRemap {
        id: remapGuard
        window: panel
      }
      // Zoom covers the screen, so it keeps the transparency it always had.
      // The fitting modes deliberately do not cover it, and the bars they
      // leave should read as part of the theme rather than as a hole.
      color: panel.scaling === "zoom" ? "transparent" : Color.background
      // Keep render updates enabled. The background layer has been observed to
      // lose its committed buffer while parked with updatesEnabled=false,
      // leaving a black desktop until omarchy-shell is restarted.
      updatesEnabled: true

      property bool maskReady: false
      // A function, not a binding: onStatusChanged can run before a binding
      // on the same status has caught up.
      function incomingReady() {
        return panel.incPath !== "" && incomingFrame.status === Image.Ready
      }

      property int readyFrames: 0
      readonly property bool baseReady: dispPath === ""
        || (base.status === Image.Ready && readyFrames >= 2)
        || base.status === Image.Error

      onBaseReadyChanged: root.maybeFinishTransition()

      FrameAnimation {
        running: base.status === Image.Ready && panel.readyFrames < 2
        onTriggered: panel.readyFrames += 1
      }

      // Wait for the window's physical size and the wallpaper's native header
      // size before decoding so oversized wallpapers decode at display size
      // without ever upscaling smaller images.
      readonly property bool sized: width > 0 && height > 0
      readonly property real dpr: (screen && screen.devicePixelRatio > 0) ? screen.devicePixelRatio : 1
      readonly property int decodeWidth: sized ? Math.ceil(width * dpr) : 0
      readonly property int decodeHeight: sized ? Math.ceil(height * dpr) : 0

      function sizeReady(path) {
        if (!sized || !path) return false
        if (String(path).charAt(0) !== "/") return true
        return root.nativeSizes[path] !== undefined
      }

      function decodeSize(path) {
        if (!sized || !path) return Qt.size(0, 0)
        var info = root.nativeSizes[path]
        var sz = root.decodeSizeFor(
          panel.scaling,
          info ? info.width : 0,
          info ? info.height : 0,
          decodeWidth,
          decodeHeight
        )
        return Qt.size(sz.width, sz.height)
      }

      function maybeStartReveal() {
        if (!incomingReady() || root.revealProgress >= 1 || maskReady) return
        Qt.callLater(function() {
          if (!incomingReady() || root.revealProgress >= 1 || maskReady) return
          root.startReveal(panel)
        })
      }

      WlrLayershell.namespace: "omarchy-background"
      WlrLayershell.layer: WlrLayer.Background
      WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
      exclusionMode: ExclusionMode.Ignore

      // Centred with an explicit size rather than anchored to fill: three of
      // the four scaling modes need a size the box cannot express. Anything
      // larger than the screen is cropped by the layer surface, which is what
      // "zoom" and an oversized "actual" both want.
      Image {
        id: base
        anchors.centerIn: parent
        width: root.scaledW(panel.scaling, implicitWidth, implicitHeight, parent.width, parent.height)
        height: root.scaledH(panel.scaling, implicitWidth, implicitHeight, parent.width, parent.height)
        source: panel.sizeReady(panel.dispPath) ? root.imageUrl(panel.dispPath) : ""
        sourceSize: panel.decodeSize(panel.dispPath)
        fillMode: panel.scaling === "zoom" ? Image.PreserveAspectCrop : Image.Stretch
        asynchronous: true
        cache: true
        smooth: true
        onSourceChanged: panel.readyFrames = 0
        onStatusChanged: {
          panel.readyFrames = 0
          if (status === Image.Error) {
            if (root.hasFolder()) root.noteBadImage(panel.dispPath)
            else root.recoverBackground(panel.dispPath)
          }
        }
      }

      Image {
        id: oldFrame
        // Only needed when an external caller explicitly transitions from a
        // path other than what base already renders underneath incomingLayer.
        readonly property bool needsOldFrame: panel.oldPath !== ""
          && panel.oldPath !== panel.dispPath
          && root.revealProgress < 1
        anchors.centerIn: parent
        width: root.scaledW(panel.scaling, implicitWidth, implicitHeight, parent.width, parent.height)
        height: root.scaledH(panel.scaling, implicitWidth, implicitHeight, parent.width, parent.height)
        source: needsOldFrame && panel.sizeReady(panel.oldPath) ? root.imageUrl(panel.oldPath) : ""
        sourceSize: panel.decodeSize(panel.oldPath)
        fillMode: panel.scaling === "zoom" ? Image.PreserveAspectCrop : Image.Stretch
        asynchronous: true
        cache: false
        smooth: true
        visible: needsOldFrame
        onStatusChanged: panel.maybeStartReveal()
      }

      Item {
        id: incomingLayer
        anchors.fill: parent
        visible: panel.incPath !== "" && incomingFrame.status === Image.Ready && (root.revealProgress >= 1 || panel.maskReady)
        // The mask stays on until the base takes over: turning the layer off
        // as the reveal ends redraws the frame unmasked mid-transition.
        layer.enabled: panel.incPath !== "" && panel.maskReady
        layer.smooth: true
        layer.effect: MultiEffect {
          maskEnabled: true
          maskSource: revealMask
          maskThresholdMin: 0.5
          maskSpreadAtMin: 0.02
        }

        Image {
          id: incomingFrame
          anchors.centerIn: parent
          width: root.scaledW(panel.scaling, implicitWidth, implicitHeight, parent.width, parent.height)
          height: root.scaledH(panel.scaling, implicitWidth, implicitHeight, parent.width, parent.height)
          source: panel.sizeReady(panel.incPath) ? root.imageUrl(panel.incPath) : ""
          sourceSize: panel.decodeSize(panel.incPath)
          fillMode: panel.scaling === "zoom" ? Image.PreserveAspectCrop : Image.Stretch
          asynchronous: true
          cache: true
          smooth: true
          // An incoming image that errors never reports ready, so the reveal
          // would sit armed until its timeout and then commit a blank layer.
          // Swap the path out instead.
          onStatusChanged: {
            if (status === Image.Error) {
              if (root.hasFolder()) root.noteBadImage(panel.incPath)
            } else {
              panel.maybeStartReveal()
            }
          }
        }
      }

      Item {
        id: revealMask
        anchors.fill: parent
        visible: false
        // Only allocate the full-screen mask layer while a transition is active.
        layer.enabled: panel.incPath !== ""

        readonly property real slant: -0.18
        readonly property real centerTop: width / 2 - slant * height / 2
        readonly property real centerBottom: width / 2 + slant * height / 2
        readonly property real reach: width / 2 + Math.abs(slant) * height / 2 + 4
        readonly property real spread: reach * root.revealProgress

        Shape {
          anchors.fill: parent
          antialiasing: true
          preferredRendererType: Shape.CurveRenderer
          ShapePath {
            fillColor: "white"
            strokeColor: "transparent"
            startX: revealMask.centerTop - revealMask.spread; startY: 0
            PathLine { x: revealMask.centerTop + revealMask.spread; y: 0 }
            PathLine { x: revealMask.centerBottom + revealMask.spread; y: revealMask.height }
            PathLine { x: revealMask.centerBottom - revealMask.spread; y: revealMask.height }
            PathLine { x: revealMask.centerTop - revealMask.spread; y: 0 }
          }
        }
      }

      Connections {
        target: panel
        function onIncPathChanged() {
          panel.maskReady = false
          panel.maybeStartReveal()
        }
      }

      Connections {
        target: root
        function onBackgroundVersionChanged() {
          panel.maskReady = false
          panel.maybeStartReveal()
        }
      }

      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onDoubleClicked: function(mouse) {
          if (mouse.button === Qt.RightButton) root.openThemeSwitcher()
          else root.openSelector()
          mouse.accepted = true
        }
      }
    }
  }
}
