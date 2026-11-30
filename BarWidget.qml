import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

// Bar icon + settings panel for the folder-backed background service.
//
// The widget exists mainly so the settings have somewhere to live: shell.json
// plugin settings can only be persisted through `setBarWidget`, which targets
// entries in bar.layout.*. Everything here writes through that IPC rather than
// touching shell.json, so the shell stays the only writer.
//
// The service reads the same entry from shell.json, so a saved change reaches
// the wallpaper without a restart.
Panel {
  id: root
  moduleName: "matjam.omawall"
  ipcTarget: "matjam.omawall"
  manageIpc: false

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  readonly property bool perDisplay: setting("perDisplay", true) === true
  readonly property int intervalSec: Math.max(0, Number(setting("intervalSec", 0)) || 0)
  readonly property bool shuffleOnWake: setting("shuffleOnWake", false) === true
  readonly property bool autoTheme: setting("autoTheme", false) === true
  readonly property string primaryDisplay: String(setting("primaryDisplay", "")).trim()
  readonly property string themeMode: String(setting("themeMode", "dark")) === "light" ? "light" : "dark"

  readonly property string autoDisplayLabel: "Automatic (first display)"

  // ---------------------------------------------------- per-display config

  readonly property bool perDisplayConfig: setting("perDisplayConfig", false) === true
  readonly property var displayConfig: setting("displayConfig", null)

  // Which display's settings the panel is showing. Empty means the shared
  // "all" entry, which is also what every display reads when the per-display
  // toggle is off.
  property string editing: ""

  // Must resolve exactly as editingTabLabel() does. `editing` stays empty until
  // a display tab is actually clicked, and falling back to "all" here while the
  // tab row already highlights the first display meant that a change made
  // before any click landed on the shared entry rather than on the display
  // shown as selected: the setting saved, the panel updated to match, and
  // nothing happened on screen.
  readonly property string editingKey: {
    if (!perDisplayConfig) return "all"
    var tabs = displayTabs()
    if (editing !== "" && tabs.indexOf(editing) !== -1) return editing
    return tabs.length ? tabs[0] : "all"
  }

  // The same resolution the service performs, so the panel shows what is
  // actually in effect rather than what was last typed. Legacy top-level
  // folder/recursive are the fallback, which is what makes an older settings
  // file open correctly instead of looking empty.
  function configFor(key) {
    var dc = displayConfig
    var c = (dc && typeof dc === "object" && dc[key] && typeof dc[key] === "object") ? dc[key] : null
    if (!c && dc && dc.all && typeof dc.all === "object") c = dc.all
    var pick = function(k, legacy) {
      return (c && c[k] !== undefined && c[k] !== null) ? c[k] : legacy
    }
    var mode = String(pick("mode", "shuffle"))
    var scaling = String(pick("scaling", "zoom"))
    return {
      folder: String(pick("folder", setting("folder", ""))),
      recursive: pick("recursive", setting("recursive", true)) === true,
      mode: mode === "single" ? "single" : "shuffle",
      pinned: String(pick("pinned", "")),
      scaling: ["zoom", "fitHeight", "fitWidth", "actual"].indexOf(scaling) !== -1 ? scaling : "zoom"
    }
  }

  readonly property var current: configFor(editingKey)

  // Writes the whole displayConfig back, because setBarWidget replaces a key
  // rather than merging into it. Seeding from the resolved config also folds
  // any legacy top-level settings into the new shape on the first edit, which
  // is the only migration this needs.
  function persistDisplayFor(targetKey, key, value) {
    var target = String(targetKey || editingKey || "all")
    var dc = ({})
    var existing = displayConfig
    if (existing && typeof existing === "object") {
      for (var k in existing) {
        if (existing[k] && typeof existing[k] === "object") {
          var copy = ({})
          for (var f in existing[k]) copy[f] = existing[k][f]
          dc[k] = copy
        }
      }
    }
    if (!dc[target]) dc[target] = configFor(target)
    dc[target][key] = value
    persist("displayConfig", dc)
  }

  function persistDisplay(key, value) {
    persistDisplayFor(editingKey, key, value)
  }

  readonly property var scalingOptions: [
    { key: "zoom", label: "Zoom" },
    { key: "fitHeight", label: "Fit ↕" },
    { key: "fitWidth", label: "Fit ↔" },
    { key: "actual", label: "Actual" }
  ]

  function scalingLabels() {
    var out = []
    for (var i = 0; i < scalingOptions.length; i++) out.push(scalingOptions[i].label)
    return out
  }

  function scalingLabelFor(key) {
    for (var i = 0; i < scalingOptions.length; i++)
      if (scalingOptions[i].key === key) return scalingOptions[i].label
    return "Zoom"
  }

  function scalingKeyFor(label) {
    for (var i = 0; i < scalingOptions.length; i++)
      if (scalingOptions[i].label === label) return scalingOptions[i].key
    return "zoom"
  }

  // Primary first, so the display driving the theme reads as the default.
  function displayTabs() {
    var out = []
    var primary = resolvedPrimary
    if (primary !== "" && displays.indexOf(primary) !== -1) out.push(primary)
    for (var i = 0; i < displays.length; i++)
      if (String(displays[i]) !== primary) out.push(String(displays[i]))
    return out
  }

  function displayTabLabels() {
    var tabs = displayTabs()
    var out = []
    for (var i = 0; i < tabs.length; i++)
      out.push(tabs[i] === resolvedPrimary ? "★ " + tabs[i] : tabs[i])
    return out
  }

  function tabLabelToDisplay(label) {
    return String(label).replace(/^★ /, "")
  }

  // Which group of settings is on show.
  property string tab: "displays"

  function tabLabel() {
    if (tab === "shuffling") return "Shuffling"
    if (tab === "theme") return "Theme"
    return "Displays"
  }

  function editingTabLabel() {
    var tabs = displayTabs()
    var name = editing !== "" && tabs.indexOf(editing) !== -1 ? editing : (tabs.length ? tabs[0] : "")
    return name === resolvedPrimary ? "★ " + name : name
  }

  // ----------------------------------------------------------- file chooser

  readonly property string home: Quickshell.env("HOME")
  property string _dialogTargetKey: ""

  function expandHome(path) {
    if (!path) return ""
    if (path === "~") return home
    if (path.indexOf("~/") === 0) return home + path.substring(1)
    return path
  }

  function parentDirOf(path) {
    var p = expandHome(String(path || "").trim())
    if (p === "") return ""
    var idx = p.lastIndexOf("/")
    if (idx < 0) return ""
    return idx === 0 ? "/" : p.substring(0, idx)
  }

  function dirArg(path) {
    var p = expandHome(String(path || "").trim())
    if (p === "") return ""
    var stripped = p.replace(/\/+$/, "")
    return stripped === "" ? "/" : stripped + "/"
  }

  function folderDialogCommand(folder) {
    var cmd = ["zenity", "--file-selection", "--directory",
      "--title=Choose a wallpaper folder"]
    var start = dirArg(folder)
    if (start !== "") cmd.push("--filename=" + start)
    return cmd
  }

  function imageDialogCommand(pinned, folder) {
    var cmd = ["zenity", "--file-selection",
      "--title=Choose a wallpaper",
      "--file-filter=Images | *.jpg *.jpeg *.png *.gif *.bmp *.webp *.JPG *.JPEG *.PNG *.GIF *.BMP *.WEBP",
      "--file-filter=All files | *"]
    var start = dirArg(parentDirOf(pinned)) || dirArg(folder)
    if (start !== "") cmd.push("--filename=" + start)
    return cmd
  }

  // Fit a preview card snugly to the pinned image's natural aspect ratio,
  // falling back to the selected monitor's aspect ratio before an image loads.
  function fitPreviewSize(natW, natH, fallbackW, fallbackH, maxWidth, maxHeight, minWidth, minHeight) {
    var maxW = Math.max(1, Number(maxWidth) || 1)
    var maxH = Math.max(1, Number(maxHeight) || 1)
    var minW = Math.min(maxW, Math.max(1, Number(minWidth) || 1))
    var minH = Math.min(maxH, Math.max(1, Number(minHeight) || 1))
    var hasNat = Number(natW) > 0 && Number(natH) > 0
    var refW = hasNat ? Number(natW) : (Number(fallbackW) > 0 ? Number(fallbackW) : 16)
    var refH = hasNat ? Number(natH) : (Number(fallbackH) > 0 ? Number(fallbackH) : 9)
    var ratio = refW / refH
    var w = maxW
    var h = w / ratio
    if (h > maxH) {
      h = maxH
      w = h * ratio
    }
    w = Math.max(minW, Math.min(maxW, Math.round(w)))
    h = Math.max(minH, Math.min(maxH, Math.round(h)))
    return { width: w, height: h }
  }

  function screenForKey(key) {
    var screens = Quickshell.screens || []
    if (!screens.length) return null
    if (key && key !== "all") {
      for (var i = 0; i < screens.length; i++)
        if (String(screens[i].name) === key) return screens[i]
    }
    if (resolvedPrimary !== "") {
      for (var j = 0; j < screens.length; j++)
        if (String(screens[j].name) === resolvedPrimary) return screens[j]
    }
    return screens[0]
  }

  // Read-only spatial layout for the hover preview map, modeled on Omarchy's
  // monitor LayoutMap. Scales real screen geometry proportionally into
  // (maxWidth, maxHeight) and falls back to side-by-side tiles if compositor
  // coordinates overlap (e.g. mirrored outputs).
  function computeDisplayLayout(screens, maxWidth, maxHeight, gap) {
    var maxW = Math.max(1, Number(maxWidth) || 1)
    var maxH = Math.max(1, Number(maxHeight) || 1)
    var inset = Math.max(0, Number(gap) || 0)
    var rects = []
    for (var i = 0; screens && i < screens.length; i++) {
      var s = screens[i]
      var w = Number(s && s.width) || 0
      var h = Number(s && s.height) || 0
      if (w <= 0 || h <= 0) continue
      rects.push({
        name: String(s.name || ""),
        x: Number(s.x) || 0,
        y: Number(s.y) || 0,
        w: w,
        h: h
      })
    }
    if (!rects.length) return { width: 0, height: 0, items: [] }

    var hasOverlap = false
    for (var a = 0; a < rects.length && !hasOverlap; a++) {
      for (var b = a + 1; b < rects.length; b++) {
        if (rects[a].x < rects[b].x + rects[b].w && rects[b].x < rects[a].x + rects[a].w
            && rects[a].y < rects[b].y + rects[b].h && rects[b].y < rects[a].y + rects[a].h) {
          hasOverlap = true
          break
        }
      }
    }
    if (hasOverlap) {
      var tall = 0
      for (var t = 0; t < rects.length; t++) tall = Math.max(tall, rects[t].h)
      var spacer = Math.round(tall * 0.06)
      var cursorX = 0
      for (var f = 0; f < rects.length; f++) {
        rects[f].x = cursorX
        rects[f].y = Math.round((tall - rects[f].h) / 2)
        cursorX += rects[f].w + spacer
      }
    }

    var minX = Infinity, minY = Infinity, maxRight = -Infinity, maxBottom = -Infinity
    for (var k = 0; k < rects.length; k++) {
      minX = Math.min(minX, rects[k].x)
      minY = Math.min(minY, rects[k].y)
      maxRight = Math.max(maxRight, rects[k].x + rects[k].w)
      maxBottom = Math.max(maxBottom, rects[k].y + rects[k].h)
    }
    var spanW = Math.max(1, maxRight - minX)
    var spanH = Math.max(1, maxBottom - minY)
    var ratio = Math.min(maxW / spanW, maxH / spanH)
    var totalW = spanW * ratio
    var totalH = spanH * ratio
    var offsetX = (maxW - totalW) / 2
    var pad = rects.length > 1 ? inset : 0

    var items = []
    for (var m = 0; m < rects.length; m++) {
      var r = rects[m]
      items.push({
        name: r.name,
        x: Math.round(offsetX + (r.x - minX) * ratio),
        y: Math.round((r.y - minY) * ratio),
        width: Math.max(16, Math.round(r.w * ratio - pad)),
        height: Math.max(16, Math.round(r.h * ratio - pad))
      })
    }
    return {
      width: Math.round(totalW),
      height: Math.max(16, Math.round(totalH)),
      items: items
    }
  }

  function hoverScreens() {
    var screens = Quickshell.screens || []
    var out = []
    for (var i = 0; i < screens.length; i++) {
      out.push({
        name: String(screens[i].name),
        x: Number(screens[i].x) || 0,
        y: Number(screens[i].y) || 0,
        width: Number(screens[i].width) || 0,
        height: Number(screens[i].height) || 0
      })
    }
    if (out.length) return out
    for (var j = 0; j < nextEntries.length; j++) {
      out.push({ name: nextEntries[j].screen, x: j * 16, y: 0, width: 16, height: 9 })
    }
    return out
  }

  // Reported by the service, so the picker lists the outputs it will actually
  // choose between rather than the bar's own view of them.
  property var displays: []
  property string resolvedPrimary: ""

  // -1 until the check has run, so the warning below is not shown in the moment
  // before we know either way.
  property int matugenPresent: -1

  function displayOptions() {
    var out = [autoDisplayLabel]
    for (var i = 0; i < displays.length; i++) out.push(String(displays[i]))
    return out
  }

  function displayValue() {
    return primaryDisplay === "" ? autoDisplayLabel : primaryDisplay
  }

  readonly property color fg: bar ? bar.foreground : Color.foreground
  readonly property string fontFamily: Style.font.family

  property int poolSize: -1
  property var screenPicks: ({})
  property var nextPicks: ({})

  property int skipped: 0
  readonly property string version: serviceVersion.version
  readonly property string wakeDescription: wakeDetails.text

  ServiceVersion {
    id: serviceVersion
    shell: bar ? bar.shell : null
    moduleName: root.moduleName
  }

  WakeDescription {
    id: wakeDetails
    backgroundStatusParsed: root.backgroundStatusParsed
    wakeSourcesReady: root.wakeSourcesReady
  }

  property bool backgroundStatusParsed: false
  property bool wakeSourcesReady: true

  // Which display keys are in play. Before the service has reported its
  // outputs -- and whenever displays share one configuration -- that is the
  // single "all" entry.
  function displayKeysInUse() {
    if (!perDisplayConfig || !displays.length) return ["all"]
    var out = []
    for (var i = 0; i < displays.length; i++) out.push(String(displays[i]))
    return out
  }

  // Whether there is a next image to fetch at all. A display in single mode
  // keeps its pinned image, so with every display pinned -- or with no folder
  // set -- the button would do nothing and is hidden instead.
  readonly property bool canAdvance: {
    var keys = displayKeysInUse()
    for (var i = 0; i < keys.length; i++) {
      var c = configFor(keys[i])
      if (c.mode === "shuffle" && String(c.folder).trim() !== "") return true
    }
    return false
  }

  readonly property bool anyWallpaperConfigured: {
    var keys = displayKeysInUse()
    for (var i = 0; i < keys.length; i++) {
      var c = configFor(keys[i])
      if (String(c.folder).trim() !== "" || (c.mode === "single" && String(c.pinned).trim() !== ""))
        return true
    }
    return false
  }

  // Sorted, because the service reports its outputs in whatever order
  // Quickshell hands them over and a card that reorders itself between
  // restarts is hard to read.
  readonly property var nextEntries: {
    var names = []
    for (var n in nextPicks) names.push(n)
    names.sort()
    var out = []
    for (var i = 0; i < names.length; i++) {
      var p = String(nextPicks[names[i]] || "")
      if (p === "") continue
      out.push({ screen: names[i], path: p, file: p.substring(p.lastIndexOf("/") + 1) })
    }
    return out
  }

  readonly property string previewTitle: "omawall" + (version === "" ? "" : " v" + version)

  // Only when there is nothing to list; otherwise the images speak for
  // themselves.
  readonly property string previewNote: {
    if (!canAdvance)
      return anyWallpaperConfigured
        ? "Every display is pinned to one image."
        : "Using the current theme's backgrounds."
    if (!nextEntries.length) return "No images to deal yet."
    return ""
  }

  readonly property string statusLine: {
    if (current.folder === "") return "No folder set — using the current theme's backgrounds."
    if (poolSize < 0) return "Scanning…"
    if (poolSize === 0)
      return skipped > 0
        ? "No usable images — " + skipped + (skipped === 1 ? " file" : " files")
          + " could not be decoded."
        : "No images found in that folder."
    var line = poolSize + (poolSize === 1 ? " image" : " images") + " found."
    if (skipped > 0)
      line += " " + skipped + (skipped === 1 ? " image was" : " images were")
        + " skipped as undecodable; rescan to retry."
    return line
  }

  // ------------------------------------------------------------- persistence

  property var _saveQueue: []

  function persist(key, value) {
    _saveQueue = _saveQueue.concat([[key, value]])
    drainSaves()
  }

  function drainSaves() {
    if (saveProc.running || !_saveQueue.length) return
    var job = _saveQueue[0]
    _saveQueue = _saveQueue.slice(1)
    saveProc.command = ["omarchy-shell", "shell", "setBarWidget",
      root.moduleName, String(job[0]), JSON.stringify(job[1]), "{}"]
    saveProc.running = true
  }

  Process {
    id: saveProc
    onExited: function(code, status) {
      if (code !== 0) console.warn("omawall: failed to save setting (exit " + code + ")")
      root.drainSaves()
      if (!root._saveQueue.length) refreshTimer.restart()
    }
  }

  // ------------------------------------------------------------------ status

  // quiet leaves poolSize alone: the hover refresh below runs behind an open
  // panel, and resetting it there would flash "Scanning…" over a count that
  // was already correct.
  function refreshStatus(quiet) {
    if (statusProc.running) return
    if (quiet !== true) root.poolSize = -1
    statusProc.running = true
  }

  // No -q here: the omarchy-shell wrapper's quiet mode suppresses stdout
  // entirely, so the reply would arrive as an empty string and parse into a
  // poolSize of 0 — the panel would report "no images found" for a folder
  // that had just scanned hundreds. Quiet mode is only right for the
  // fire-and-forget calls below, whose output nobody reads.
  Process {
    id: statusProc
    command: ["omarchy-shell", "background", "status"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").trim()
        if (raw === "") return
        var data = null
        try { data = JSON.parse(raw) } catch (e) { return }
        if (!data || data.poolSize === undefined) return
        root.poolSize = Number(data.poolSize)
        root.skipped = Number(data.skipped || 0)
        root.screenPicks = data.screens || ({})
        root.nextPicks = data.next || ({})
        root.displays = Array.isArray(data.displays) ? data.displays : []
        root.resolvedPrimary = String(data.primaryDisplay || "")
        root.wakeSourcesReady = data.wakeSourcesReady === true
        root.backgroundStatusParsed = true
      }
    }
  }

  // Settings land asynchronously (write -> shell.json -> service rescan), so
  // give the service a beat before asking it what it found.
  Timer {
    id: refreshTimer
    interval: 400
    repeat: false
    onTriggered: root.refreshStatus()
  }

  // ----------------------------------------------------------------- actions

  function browse() {
    if (browseProc.running || imagePickProc.running) return
    // Choosing the dialog supersedes anything half-typed in the field.
    root.folderEdited = false
    root._dialogTargetKey = root.editingKey

    // Close before launching, not because the dialog needs it but because the
    // panel holds exclusive keyboard focus while it is open. The file chooser
    // maps behind that and comes up unfocused; the click needed to focus it
    // then lands outside the panel's card and dismisses it anyway. Standing
    // aside first lets the dialog take focus normally and turns a panel that
    // gets knocked over into one that hands off deliberately. It comes back
    // in onExited.
    root.close()

    browseProc.command = folderDialogCommand(root.current.folder)
    browseProc.running = true
  }

  function chooseImage() {
    if (browseProc.running || imagePickProc.running) return
    root._dialogTargetKey = root.editingKey
    root.close()
    imagePickProc.command = imageDialogCommand(root.current.pinned, root.current.folder)
    imagePickProc.running = true
  }

  // Cancelling zenity exits nonzero with no stdout, which lands here as an
  // empty string — treated the same as "no change".
  // GDK_DEBUG=portals (GTK 4) and GTK_USE_PORTAL=1 (GTK 3) route
  // GtkFileChooserNative through org.freedesktop.portal.FileChooser so Omarchy
  // opens Folio (or the user's configured portal file chooser) and falls back
  // to GTK automatically when no portal is available.
  Process {
    id: browseProc
    environment: ({ GDK_DEBUG: "portals", GTK_USE_PORTAL: "1" })
    // Come back whether a folder was chosen or the dialog was cancelled: the
    // dialog is an excursion from the panel, so returning to it is what the
    // gesture implies either way. stdout is delivered before exit, so by now
    // any chosen path has already been persisted and the panel reopens showing
    // it rather than the path it replaced.
    onExited: if (!root.opened) root.open()

    // Without this, a zenity that fails to start says so into a void and the
    // button just looks inert.
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var err = String(text || "").trim()
        if (err !== "") console.warn("omawall: zenity: " + err)
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var picked = String(text || "").trim()
        if (picked === "") return
        root.folderEdited = false
        root.persistDisplayFor(root._dialogTargetKey, "folder", picked)
      }
    }
  }

  Process {
    id: imagePickProc
    environment: ({ GDK_DEBUG: "portals", GTK_USE_PORTAL: "1" })
    onExited: if (!root.opened) root.open()

    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var err = String(text || "").trim()
        if (err !== "") console.warn("omawall: zenity: " + err)
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var picked = String(text || "").trim()
        if (picked === "") return
        root.persistDisplayFor(root._dialogTargetKey, "pinned", picked)
      }
    }
  }

  // Quickshell.execDetached with an argv array, NOT Util.execDetached: that
  // helper takes a command *string* and wraps it in `bash -lc`, so an array
  // silently stringifies to "omarchy-shell,-q,background,next" and the button
  // does nothing.
  //
  // "next", not "shuffle": the pool is dealt from a queue that only reshuffles
  // once it empties, so this hands out the following image rather than
  // re-randomising what is left. It is a no-op when nothing shuffles.
  function nextImage() {
    Quickshell.execDetached(["omarchy-shell", "-q", "background", "next"])
    refreshTimer.restart()
  }

  function rescanNow() {
    Quickshell.execDetached(["omarchy-shell", "-q", "background", "rescan"])
    refreshTimer.restart()
  }

  function generateThemeNow() {
    Quickshell.execDetached(["omarchy-shell", "-q", "background", "generateTheme"])
  }

  // The generator is useless without matugen, and its absence is the one
  // failure a user can actually fix, so surface it in the panel rather than
  // only in the shell log when a run fails.
  Process {
    id: matugenProbe
    command: ["bash", "-c", "command -v matugen >/dev/null && echo yes || echo no"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.matugenPresent = String(text || "").trim() === "yes" ? 1 : 0
    }
  }

  // True only while the user has typed something not yet committed. Guards the
  // field's write-back so it can never resurrect a stale path.
  property bool folderEdited: false

  // The setting changes from more places than this field: the file dialog, the
  // CLI, or this same panel on another monitor. Mirror it back unless the user
  // is part-way through typing something else.
  // The folder can change from the file dialog, the CLI, or by switching to
  // another display's tab. Mirror it back unless the user is mid-edit.
  onCurrentChanged: if (!folderEdited && folderField) folderField.text = current.folder

  onOpenedChanged: if (opened) {
    folderEdited = false
    folderField.text = root.current.folder
    refreshStatus()
    if (!matugenProbe.running) matugenProbe.running = true
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  // The bar is instantiated once per screen, so on a multi-monitor setup this
  // registers twice and Quickshell logs "another handler is registered for
  // target matjam.omawall". First one wins, the panel still opens, and the
  // stock omarchy.power / omarchy.dropbox widgets emit the same warning — it
  // is the house pattern, not a fault here.
  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function next(): string { root.nextImage(); return "ok" }
    function shuffle(): string { root.nextImage(); return "ok" }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰸉"
    // No tooltipText: the bar's tooltip is a single line of text, and the card
    // below shows the images instead.
    active: root.opened
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.MiddleButton) root.nextImage()
      else root.toggle()
    }
  }

  // ------------------------------------------------------------ hover preview
  //
  // A card of our own rather than the bar's tooltip, which takes text and
  // nothing else. Being our own popup also keeps it out of the bar's popout
  // coordinator, which closes whatever panel is open when a new one is
  // requested -- fine for a click, wrong for a pointer merely crossing an icon.
  property bool previewShown: false

  Timer {
    id: previewDelay
    interval: 400
    repeat: false
    onTriggered: root.previewShown = button.tooltipHovered && !root.opened
  }

  Connections {
    target: button
    function onTooltipHoveredChanged() {
      if (!button.tooltipHovered) {
        previewDelay.stop()
        root.previewShown = false
        return
      }
      // The images go stale as soon as anything shuffles; the reply lands well
      // inside the delay below.
      root.refreshStatus(true)
      previewDelay.restart()
    }
  }

  PopupWindow {
    id: preview

    readonly property var anchorWindow: button.QsWindow ? button.QsWindow.window : null
    readonly property int gap: Style.space(6)
    readonly property string barPosition: root.bar ? root.bar.position : "top"

    visible: root.previewShown && !!anchorWindow
    color: "transparent"
    implicitWidth: Math.ceil(previewCard.implicitWidth)
    implicitHeight: Math.ceil(previewCard.implicitHeight)

    // The placement the bar gives its own tooltip: off the bar's inner edge,
    // centred on the icon, slid back inside the screen rather than hanging
    // over an edge.
    anchor {
      id: previewAnchor
      window: preview.anchorWindow
      adjustment: PopupAdjustment.Slide
      edges: Edges.Top | Edges.Left
      gravity: Edges.Bottom | Edges.Right
      rect.width: 1
      rect.height: 1

      onAnchoring: {
        var window = preview.anchorWindow
        if (!window) return

        var w = preview.implicitWidth
        var h = preview.implicitHeight
        var localX = button.width / 2 - w / 2
        var localY = button.height + preview.gap

        if (preview.barPosition === "bottom") {
          localY = -h - preview.gap
        } else if (preview.barPosition === "left") {
          localX = button.width + preview.gap
          localY = button.height / 2 - h / 2
        } else if (preview.barPosition === "right") {
          localX = -w - preview.gap
          localY = button.height / 2 - h / 2
        }

        var point = window.contentItem.mapFromItem(button, localX, localY)
        if (preview.barPosition === "top" || preview.barPosition === "bottom")
          point.x = Math.max(preview.gap, Math.min(point.x, window.width - w - preview.gap))
        else
          point.y = Math.max(preview.gap, Math.min(point.y, window.height - h - preview.gap))

        previewAnchor.rect.x = Math.round(point.x)
        previewAnchor.rect.y = Math.round(point.y)
      }
    }

    BorderSurface {
      id: previewCard

      readonly property color text: Color.tooltip.text
      readonly property color dim: Qt.darker(Color.tooltip.text, 1.5)

      implicitWidth: previewColumn.width + contentLeftInset + contentRightInset
      implicitHeight: previewColumn.implicitHeight + contentTopInset + contentBottomInset
      padding: Style.space(10)
      color: Color.tooltip.background
      borderSpec: Border.surfaceSpec("tooltip", "border", Color.tooltip.border, 1)
      radius: Style.cornerRadius

      Column {
        id: previewColumn
        x: previewCard.contentLeftInset
        y: previewCard.contentTopInset
        width: Style.space(260)
        spacing: Style.space(8)

        Text {
          textFormat: Text.PlainText
          text: root.previewTitle
          color: previewCard.text
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: true
        }

        Text {
          visible: root.previewNote !== ""
          width: parent.width
          textFormat: Text.PlainText
          text: root.previewNote
          color: previewCard.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          wrapMode: Text.WordWrap
        }

        Text {
          visible: root.canAdvance && root.nextEntries.length > 0
          textFormat: Text.PlainText
          text: "Next Images"
          color: previewCard.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }

        // Read-only spatial monitor map showing upcoming images in each
        // monitor's actual orientation and relative position. Images decode
        // lazily only while the popup is visible, while box geometry stays
        // fixed so popup anchoring is exact on the first frame.
        Item {
          id: hoverLayoutMap
          visible: root.canAdvance && root.nextEntries.length > 0 && layout.items.length > 0
          width: previewColumn.width
          height: layout.height

          readonly property var layout: root.computeDisplayLayout(
            root.hoverScreens(),
            previewColumn.width,
            Style.space(130),
            Style.space(3)
          )

          Repeater {
            model: hoverLayoutMap.layout.items

            Rectangle {
              id: monitorTile
              required property var modelData

              readonly property string nextPath: String(root.nextPicks[modelData.name] || "")
              readonly property var cfg: root.configFor(modelData.name)
              readonly property bool isPinned: cfg.mode === "single"

              x: modelData.x
              y: modelData.y
              width: modelData.width
              height: modelData.height
              radius: Style.cornerRadius > 0 ? Style.space(3) : 0
              color: Style.hoverFillFor(previewCard.text, Color.accent)
              border.width: 1
              border.color: nextPath !== ""
                ? Qt.darker(previewCard.text, 1.35)
                : Qt.darker(previewCard.text, 1.65)
              clip: true

              // Decoded at thumbnail size and only while the hover popup is
              // actually visible so hidden bar instances hold no textures.
              Image {
                anchors.fill: parent
                anchors.margins: 1
                visible: monitorTile.nextPath !== ""
                source: (preview.visible && monitorTile.nextPath !== "")
                  ? Util.fileUrl(monitorTile.nextPath)
                  : ""
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
                cache: false
                sourceSize: Qt.size(320, 320)
              }

              Rectangle {
                visible: monitorTile.nextPath !== ""
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                anchors.margins: 1
                height: Math.min(parent.height - 2, tileNameLabel.implicitHeight + Style.space(4))
                color: Qt.rgba(0, 0, 0, 0.58)

                Text {
                  id: tileNameLabel
                  anchors.centerIn: parent
                  width: parent.width - Style.space(6)
                  horizontalAlignment: Text.AlignHCenter
                  textFormat: Text.PlainText
                  text: monitorTile.modelData.name
                  color: "#ffffff"
                  font.family: root.fontFamily
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  elide: Text.ElideRight
                }
              }

              Column {
                visible: monitorTile.nextPath === ""
                anchors.centerIn: parent
                width: parent.width - Style.space(6)
                spacing: Style.space(1)

                Text {
                  width: parent.width
                  horizontalAlignment: Text.AlignHCenter
                  textFormat: Text.PlainText
                  text: monitorTile.modelData.name
                  color: previewCard.text
                  font.family: root.fontFamily
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  elide: Text.ElideRight
                }

                Text {
                  width: parent.width
                  horizontalAlignment: Text.AlignHCenter
                  textFormat: Text.PlainText
                  text: monitorTile.isPinned ? "pinned" : "theme"
                  color: previewCard.dim
                  font.family: root.fontFamily
                  font.pixelSize: Math.max(8, Style.font.caption - 2)
                  elide: Text.ElideRight
                }
              }
            }
          }
        }

        Column {
          visible: root.canAdvance && root.nextEntries.length > 0
          width: previewColumn.width
          spacing: Style.space(2)

          Repeater {
            model: root.nextEntries

            Text {
              required property var modelData
              width: previewColumn.width
              textFormat: Text.PlainText
              text: modelData.screen + "  ·  " + modelData.file
              color: previewCard.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideMiddle
            }
          }
        }

        Text {
          visible: root.canAdvance
          width: parent.width
          textFormat: Text.PlainText
          text: "middle click to change to next image"
          color: previewCard.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          wrapMode: Text.WordWrap
        }
      }
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(400))
    // No cap. The cap is a maximum, not a scroll viewport, so content taller
    // than it spills past the panel's border rather than becoming reachable --
    // which is what the old 620 did once the theme section was added. The stock
    // panels whose content is a fixed set of controls (clock, weather) also
    // pass no cap and let fittedContentHeight clamp to the screen instead;
    // the ones that do cap are those listing an unbounded number of devices.
    contentHeight: panel.fittedContentHeight(column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      // Typing in the folder field must reach the field, not the panel's
      // single-key shortcuts.
      blocked: folderField.activeFocus
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "n" || t === "N") root.nextImage()
        else if (t === "r" || t === "R") root.rescanNow()
        else if (t === "b" || t === "B") {
          if (root.current.mode === "single") root.chooseImage()
          else root.browse()
        }
        else if (t === "t" || t === "T") root.generateThemeNow()
      }

      Column {
        id: column
        width: parent.width
        spacing: Style.space(12)

        // Three groups of settings, one visible at a time. The panel outgrew a
        // single scroll of controls once displays could be configured
        // individually, and the cap on its height is a clamp rather than a
        // viewport -- content past it spills outside the border instead of
        // becoming reachable.
        ButtonGroup {
          width: parent.width
          options: ["Displays", "Shuffling", "Theme"]
          value: root.tabLabel()
          foreground: root.fg
          fontFamily: root.fontFamily
          onChanged: function(v) { root.tab = String(v).toLowerCase() }
        }

        // ═══════════════════════════════════════════════════════ displays

        Column {
          visible: root.tab === "displays"
          width: parent.width
          spacing: Style.space(12)

          Dropdown {
            width: parent.width
            label: "Primary display"
            options: root.displayOptions()
            value: root.displayValue()
            foreground: root.fg
            fontFamily: root.fontFamily
            onChanged: function(v) {
              root.persist("primaryDisplay", v === root.autoDisplayLabel ? "" : String(v))
            }
          }

          Toggle {
            width: parent.width
            label: "Configure each display separately"
            description: "Off: one configuration shared by every display."
            checked: root.perDisplayConfig
            foreground: root.fg
            fontFamily: root.fontFamily
            onClicked: root.persist("perDisplayConfig", !root.perDisplayConfig)
          }

          ButtonGroup {
            visible: root.perDisplayConfig && root.displays.length > 0
            width: parent.width
            options: root.displayTabLabels()
            value: root.editingTabLabel()
            foreground: root.fg
            fontFamily: root.fontFamily
            onChanged: function(v) { root.editing = root.tabLabelToDisplay(v) }
          }

          Text {
            visible: !root.perDisplayConfig
            width: parent.width
            text: "All displays"
            color: Qt.darker(root.fg, 1.5)
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          PanelSectionHeader {
            text: "MODE"
            foreground: root.fg
            fontFamily: root.fontFamily
          }

          ButtonGroup {
            width: parent.width
            options: ["Shuffle", "Single"]
            value: root.current.mode === "single" ? "Single" : "Shuffle"
            foreground: root.fg
            fontFamily: root.fontFamily
            onChanged: function(v) {
              root.persistDisplay("mode", String(v).toLowerCase())
            }
          }

          Column {
            visible: root.current.mode !== "single"
            width: parent.width
            spacing: Style.space(12)

            PanelSectionHeader {
              text: "FOLDER"
              foreground: root.fg
              fontFamily: root.fontFamily
            }

            Row {
              width: parent.width
              spacing: Style.space(8)

              TextField {
                id: folderField
                width: parent.width - browseButton.implicitWidth - parent.spacing
                foreground: root.fg
                placeholderText: "~/Pictures/wallpapers"
                // Only a keystroke counts as an edit. Assigning text from the
                // setting must not arm the write-back.
                onTextChanged: if (activeFocus) root.folderEdited = true
                onAccepted: {
                  root.folderEdited = false
                  root.persistDisplay("folder", text.trim())
                }
                // editingFinished fires on any focus loss, including the panel
                // being dismissed because the file dialog took focus. Writing
                // back unconditionally there is what made Browse… look broken:
                // the field still held the old path and overwrote the one just
                // chosen.
                onEditingFinished: {
                  if (!root.folderEdited) return
                  root.folderEdited = false
                  if (text.trim() !== root.current.folder) root.persistDisplay("folder", text.trim())
                }
              }

              Button {
                id: browseButton
                text: "Browse…"
                bordered: true
                foreground: root.fg
                fontFamily: root.fontFamily
                anchors.verticalCenter: parent.verticalCenter
                onClicked: root.browse()
              }
            }

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: root.statusLine
              color: Qt.darker(root.fg, 1.5)
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            Button {
              visible: root.current.folder !== ""
              text: "Clear folder (use theme backgrounds)"
              bordered: true
              leftAlign: true
              width: parent.width
              foreground: root.fg
              fontFamily: root.fontFamily
              onClicked: root.persistDisplay("folder", "")
            }

            Toggle {
              width: parent.width
              label: "Search subfolders"
              description: "Include images nested below the chosen folder."
              checked: root.current.recursive
              foreground: root.fg
              fontFamily: root.fontFamily
              onClicked: root.persistDisplay("recursive", !root.current.recursive)
            }
          }

          // Single-image preview + system file chooser. Delegating image
          // browsing to the desktop's file chooser (via XDG portal) avoids
          // decoding hundreds of full-resolution wallpapers inside the shell
          // process and removes any folder-size cap.
          Column {
            visible: root.current.mode === "single"
            width: parent.width
            spacing: Style.space(10)

            PanelSectionHeader {
              text: "IMAGE"
              foreground: root.fg
              fontFamily: root.fontFamily
            }

            Item {
              id: singlePreviewWrap
              width: parent.width
              height: previewFrame.height

              readonly property var fallbackScreen: root.screenForKey(root.editingKey)
              readonly property bool imageReady: pinnedPreview.active && pinnedPreview.status === Image.Ready
              readonly property var previewDims: root.fitPreviewSize(
                imageReady ? pinnedPreview.implicitWidth : 0,
                imageReady ? pinnedPreview.implicitHeight : 0,
                fallbackScreen ? fallbackScreen.width : 16,
                fallbackScreen ? fallbackScreen.height : 9,
                singlePreviewWrap.width,
                imageReady ? Style.space(180) : Style.space(140),
                imageReady ? Style.space(56) : Math.min(singlePreviewWrap.width, Style.space(180)),
                imageReady ? Style.space(48) : Style.space(80)
              )

              Rectangle {
                id: previewFrame
                anchors.horizontalCenter: parent.horizontalCenter
                width: singlePreviewWrap.previewDims.width
                height: singlePreviewWrap.previewDims.height
                radius: Style.cornerRadius > 0 ? Style.space(3) : 0
                color: "transparent"
                border.width: Style.normalBorderWidth
                border.color: Qt.darker(root.fg, 2.0)
                clip: true

                Image {
                  id: pinnedPreview
                  readonly property bool active: root.opened && root.tab === "displays"
                    && root.current.mode === "single" && root.current.pinned !== ""
                  anchors.fill: parent
                  anchors.margins: Style.normalBorderWidth
                  visible: active && status === Image.Ready
                  source: active ? Util.fileUrl(root.expandHome(root.current.pinned)) : ""
                  fillMode: Image.PreserveAspectFit
                  asynchronous: true
                  cache: false
                  sourceSize: Qt.size(640, 640)
                }

                Text {
                  visible: root.current.pinned === "" || (pinnedPreview.active && pinnedPreview.status === Image.Error)
                  anchors.centerIn: parent
                  width: parent.width - Style.space(20)
                  horizontalAlignment: Text.AlignHCenter
                  textFormat: Text.PlainText
                  text: root.current.pinned === ""
                    ? "No image chosen yet.\nClick to pick a wallpaper."
                    : "Could not load image."
                  color: Qt.darker(root.fg, 1.5)
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  wrapMode: Text.WordWrap
                }

                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.chooseImage()
                }
              }
            }

            Row {
              width: parent.width
              spacing: Style.space(8)

              Button {
                id: chooseImageButton
                text: root.current.pinned === "" ? "Choose image…" : "Change image…"
                bordered: true
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.chooseImage()
              }

              Button {
                visible: root.current.pinned !== ""
                text: "Clear"
                bordered: true
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.persistDisplay("pinned", "")
              }
            }

            Text {
              visible: root.current.pinned !== ""
              width: parent.width
              textFormat: Text.PlainText
              text: root.current.pinned.substring(root.current.pinned.lastIndexOf("/") + 1)
              color: Qt.darker(root.fg, 1.5)
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideMiddle
            }
          }

          PanelSectionHeader {
            text: "SCALING"
            foreground: root.fg
            fontFamily: root.fontFamily
          }

          ButtonGroup {
            width: parent.width
            options: root.scalingLabels()
            value: root.scalingLabelFor(root.current.scaling)
            foreground: root.fg
            fontFamily: root.fontFamily
            onChanged: function(v) { root.persistDisplay("scaling", root.scalingKeyFor(v)) }
          }
        }

        // ══════════════════════════════════════════════════════ shuffling

        Column {
          visible: root.tab === "shuffling"
          width: parent.width
          spacing: Style.space(12)

          NumberField {
            label: "Auto-shuffle every (seconds, 0 = off)"
            value: root.intervalSec
            from: 0
            to: 86400
            stepSize: 60
            foreground: root.fg
            fontFamily: root.fontFamily
            onModified: function(v) { root.persist("intervalSec", v) }
          }

          Toggle {
            width: parent.width
            label: "Shuffle on unlock or wake"
            description: root.wakeDescription
            checked: root.shuffleOnWake
            foreground: root.fg
            fontFamily: root.fontFamily
            onClicked: root.persist("shuffleOnWake", !root.shuffleOnWake)
          }

          Toggle {
            // With each display configured separately this has no meaning:
            // every display already draws from its own folder.
            visible: !root.perDisplayConfig
            width: parent.width
            label: "Different image per display"
            description: "Off mirrors one image across every display."
            checked: root.perDisplay
            foreground: root.fg
            fontFamily: root.fontFamily
            onClicked: root.persist("perDisplay", !root.perDisplay)
          }

          Text {
            width: parent.width
            text: "Displays set to Single keep their image and are left alone."
            color: Qt.darker(root.fg, 1.6)
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
        }

        // ══════════════════════════════════════════════════════════ theme

        Column {
          visible: root.tab === "theme"
          width: parent.width
          spacing: Style.space(12)

          Toggle {
            width: parent.width
            label: "Generate theme from wallpaper"
            description: "Build an 'omawall' theme from the primary display's image and switch to it."
            checked: root.autoTheme
            foreground: root.fg
            fontFamily: root.fontFamily
            onClicked: root.persist("autoTheme", !root.autoTheme)
          }

          Text {
            visible: root.matugenPresent === 0
            width: parent.width
            text: "matugen is not installed — run: sudo pacman -S matugen"
            color: Color.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }

          Toggle {
            width: parent.width
            label: "Light theme"
            description: "Generate a light palette instead of a dark one."
            checked: root.themeMode === "light"
            foreground: root.fg
            fontFamily: root.fontFamily
            onClicked: root.persist("themeMode", root.themeMode === "light" ? "dark" : "light")
          }

          Text {
            width: parent.width
            text: root.resolvedPrimary === ""
              ? "Built from your primary display."
              : "Built from " + root.resolvedPrimary + ", your primary display."
            color: Qt.darker(root.fg, 1.6)
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
        }

        // ════════════════════════════════════════════ always visible

        PanelSeparator {}

        Row {
          width: parent.width
          spacing: Style.space(8)

          // Hidden rather than disabled when every display is pinned: there is
          // no next image to fetch, and a greyed button invites a click that
          // was never going to do anything.
          Button {
            visible: root.canAdvance
            text: "Next image"
            bordered: true
            foreground: root.fg
            fontFamily: root.fontFamily
            onClicked: root.nextImage()
          }

          Button {
            text: "Rescan"
            bordered: true
            foreground: root.fg
            fontFamily: root.fontFamily
            onClicked: root.rescanNow()
          }

          Button {
            text: "Generate theme"
            bordered: true
            foreground: root.fg
            fontFamily: root.fontFamily
            onClicked: root.generateThemeNow()
          }
        }

        Column {
          width: parent.width
          spacing: Style.space(2)

          Repeater {
            model: {
              var out = []
              for (var name in root.screenPicks) {
                var p = String(root.screenPicks[name] || "")
                out.push({ screen: name, file: p.substring(p.lastIndexOf("/") + 1) })
              }
              return out
            }
            Text {
              required property var modelData
              width: column.width
              textFormat: Text.PlainText
              text: modelData.screen + "  ·  " + modelData.file
              color: Qt.darker(root.fg, 1.6)
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideMiddle
            }
          }
        }
      }
    }
  }
}
