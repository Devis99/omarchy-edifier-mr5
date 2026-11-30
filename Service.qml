import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons

Item {
  id: root

  property var settings: ({})

  property bool connected: false
  property string address: ""
  property string firmwareVersion: ""
  property int volumeMax: 30
  property int volume: 0
  property int eqMode: -1
  property int lowCutoffFreq: -1
  property int lowCutoffSlope: -1
  property int acousticSpace: -1
  property bool desktopControl: false
  property var customEqBands: []
  property string customEqName: ""
  property var eqProfiles: []
  property string eqShareCode: ""
  property string lastError: ""
  property double lastUpdateMs: 0
  property bool everConnected: false

  // The command currently awaiting a reply, "" when idle. Status polls don't
  // count: they run every few seconds, so treating them as "busy" would make
  // anything bound to this flicker constantly.
  property string pendingCommand: ""
  readonly property bool connectionBusy:
    pendingCommand === "reconnect" || pendingCommand === "rescan" || pendingCommand === "hard_reconnect"
  readonly property bool applyingPreset: pendingCommand === "apply_eq_profile"

  readonly property int refreshIntervalSec: intSetting("refreshIntervalSec", 5, 2, 60)
  readonly property string ctlPath: String(Qt.resolvedUrl("scripts/edifier_ctl.py")).replace("file://", "")
  readonly property string socketPath: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/edifier-mr5.sock"

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function intSetting(name, fallback, min, max) {
    var n = parseInt(String(setting(name, fallback)), 10)
    if (!isFinite(n)) n = fallback
    return Math.max(min, Math.min(max, n))
  }

  function applyResult(raw) {
    var text = String(raw || "").trim()
    if (text === "") return
    var data
    try {
      data = JSON.parse(text.split("\n").pop())
    } catch (e) {
      lastError = "Failed to parse daemon response"
      return
    }
    var now = Date.now()
    if (data.connected !== undefined) {
      connected = !!data.connected
      if (connected) everConnected = true
    }
    if (data.address !== undefined) address = data.address || ""
    if (data.firmware_version !== undefined) firmwareVersion = data.firmware_version || ""
    if (data.volume_max !== null && data.volume_max !== undefined) volumeMax = data.volume_max

    // Guard optimistic local updates against an in-flight status poll that
    // started before the user interacted with a control.
    if (data.volume !== null && data.volume !== undefined && (now - _lastVolumeSetMs) >= 800) {
      volume = data.volume
    }
    if (data.eq_mode !== null && data.eq_mode !== undefined && (now - _lastEqSetMs) >= 800) {
      eqMode = data.eq_mode
    }
    if ((now - _lastTuningSetMs) >= 800) {
      if (data.low_cutoff_freq !== null && data.low_cutoff_freq !== undefined) lowCutoffFreq = data.low_cutoff_freq
      if (data.low_cutoff_slope !== null && data.low_cutoff_slope !== undefined) lowCutoffSlope = data.low_cutoff_slope
      if (data.acoustic_space !== null && data.acoustic_space !== undefined) acousticSpace = data.acoustic_space
      if (data.desktop_control !== null && data.desktop_control !== undefined) desktopControl = data.desktop_control
    }
    if (data.custom_eq_bands !== null && data.custom_eq_bands !== undefined && (now - _lastCustomEqSetMs) >= 800) {
      customEqBands = data.custom_eq_bands
    }
    if (data.custom_eq_name !== null && data.custom_eq_name !== undefined && (now - _lastCustomEqSetMs) >= 800) {
      customEqName = data.custom_eq_name
    }
    if (data.eq_profiles !== null && data.eq_profiles !== undefined) eqProfiles = data.eq_profiles
    if (data.eq_share_code !== null && data.eq_share_code !== undefined && data.eq_share_code !== "") {
      eqShareCode = data.eq_share_code
    }
    lastError = data.error || data.last_error || ""
    lastUpdateMs = now
  }

  // ---------- transport ----------
  //
  // One long-lived Unix socket to the daemon. Status polls and user commands
  // are serialized through one in-flight slot and one queue so a periodic
  // refresh can never land out-of-order with a write. Same-key commands
  // (e.g. rapid drag samples) coalesce to the latest value.

  property var _queue: []
  property bool _inflight: false

  function _coalesceKey(cmd) {
    if (cmd.cmd === "set_custom_eq_band") return cmd.cmd + ":" + cmd.band
    return cmd.cmd
  }

  function _enqueue(cmd) {
    var key = _coalesceKey(cmd)
    var next = []
    for (var i = 0; i < _queue.length; i++) {
      if (_queue[i].key !== key) next.push(_queue[i])
    }
    next.push({ key: key, cmd: cmd })
    _queue = next
    _pump()
  }

  function _pump() {
    if (_inflight) return
    if (_queue.length === 0) return
    if (!sock || !sock.connected) { _ensureDaemon(); return }
    var next = _queue[0]
    _queue = _queue.slice(1)
    _inflight = true
    pendingCommand = next.cmd.cmd === "status" ? "" : next.cmd.cmd
    replyTimeout.restart()
    sock.write(JSON.stringify(next.cmd) + "\n")
    sock.flush()
  }

  function _onReply(line) {
    replyTimeout.stop()
    _inflight = false
    pendingCommand = ""
    applyResult(line)
    _pump()
  }

  function _ensureDaemon() {
    if (bootstrap.running) return
    bootstrap.running = true
  }

  function refresh() {
    _enqueue({ cmd: "status" })
  }

  function runCommand(cmd) {
    _enqueue(cmd)
  }

  function copyToClipboard(text) {
    if (!text) return
    Quickshell.execDetached(["bash", "-c", "printf %s " + Util.shellQuote(String(text)) + " | wl-copy"])
  }

  property double _lastVolumeSetMs: 0
  property double _lastEqSetMs: 0
  property double _lastCustomEqSetMs: 0
  property double _lastTuningSetMs: 0

  function setVolume(value) {
    var v = Math.max(0, Math.min(volumeMax > 0 ? volumeMax : 100, Math.round(value)))
    if (v === volume) return
    volume = v
    _lastVolumeSetMs = Date.now()
    runCommand({ cmd: "set_volume", value: v })
  }

  function setEq(mode) {
    var m = Math.max(0, Math.min(2, Math.round(mode)))
    if (m === eqMode) return
    eqMode = m
    _lastEqSetMs = Date.now()
    runCommand({ cmd: "set_eq", mode: m })
  }

  function setAcousticTuning(fields) {
    var changed = false
    if (fields.freq !== undefined && fields.freq !== lowCutoffFreq) {
      lowCutoffFreq = fields.freq
      changed = true
    }
    if (fields.slope !== undefined && fields.slope !== lowCutoffSlope) {
      lowCutoffSlope = fields.slope
      changed = true
    }
    if (fields.space !== undefined && fields.space !== acousticSpace) {
      acousticSpace = fields.space
      changed = true
    }
    if (fields.desktop !== undefined && Boolean(fields.desktop) !== desktopControl) {
      desktopControl = Boolean(fields.desktop)
      changed = true
    }
    if (!changed) return
    _lastTuningSetMs = Date.now()
    runCommand({
      cmd: "set_acoustic_tuning",
      low_cutoff_freq: lowCutoffFreq,
      low_cutoff_slope: lowCutoffSlope,
      acoustic_space: acousticSpace,
      desktop_control: desktopControl
    })
  }

  function setCustomEqBand(bandIndex, gain) {
    var g = Math.max(0, Math.min(20, Math.round(gain)))
    var bands = customEqBands.slice()
    if (!bands[bandIndex]) return
    if (bands[bandIndex].gain === g) return
    bands[bandIndex] = { freq: bands[bandIndex].freq, gain: g }
    customEqBands = bands
    _lastCustomEqSetMs = Date.now()
    runCommand({ cmd: "set_custom_eq_band", band: bandIndex, gain: g })
  }

  function setCustomEqName(name) {
    var clean = String(name || "").trim()
    if (clean === "") return
    customEqName = clean
    _lastCustomEqSetMs = Date.now()
    runCommand({ cmd: "set_custom_eq_name", name: clean })
  }

  function saveEqProfile(name) {
    var clean = String(name || "").trim()
    if (clean === "") return
    runCommand({ cmd: "save_eq_profile", name: clean })
  }

  function deleteEqProfile(name) {
    if (!name || name.length === 0) return
    runCommand({ cmd: "delete_eq_profile", name: name })
  }

  function applyEqProfile(name) {
    if (!name || name.length === 0) return
    customEqName = name
    _lastCustomEqSetMs = Date.now()
    runCommand({ cmd: "apply_eq_profile", name: name })
  }

  function exportEqProfile(name) {
    if (!name || name.length === 0) return
    eqShareCode = ""
    runCommand({ cmd: "export_eq_profile", name: name })
  }

  function importEqProfile(code) {
    var clean = String(code || "").trim()
    if (clean === "") return
    runCommand({ cmd: "import_eq_profile", code: clean })
  }

  function reconnect() {
    if (connectionBusy) return
    runCommand({ cmd: "reconnect" })
  }

  function hardReconnect() {
    if (connectionBusy) return
    runCommand({ cmd: "hard_reconnect" })
  }

  function rescan() {
    if (connectionBusy) return
    runCommand({ cmd: "rescan" })
  }

  // Quickshell's Socket is single-use: once a connect attempt fails or the
  // connection drops, setting `connected` back to true does nothing — the
  // object has to be recreated via the Loader.
  readonly property var sock: sockLoader.item

  function _reconnect() {
    sockLoader.active = false
    sockLoader.active = true
  }

  Loader {
    id: sockLoader
    active: true
    sourceComponent: Socket {
      path: root.socketPath
      connected: true

      parser: SplitParser {
        onRead: function(line) { root._onReply(line) }
      }

      onConnectionStateChanged: {
        if (connected) {
          root._pump()
        } else {
          replyTimeout.stop()
          root._inflight = false
          root.pendingCommand = ""
          if (root._queue.length > 0) root._ensureDaemon()
        }
      }
    }
  }

  Process {
    id: bootstrap
    running: false
    command: ["python3", root.ctlPath, "status"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyResult(text)
    }
    stderr: StdioCollector { waitForEnd: true }
    onExited: root._reconnect()
  }

  Timer {
    id: replyTimeout
    interval: 30000
    repeat: false
    onTriggered: {
      root._inflight = false
      root.pendingCommand = ""
      root.lastError = "Timed out waiting for the daemon"
      root._pump()
    }
  }

  Timer {
    interval: root.refreshIntervalSec * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    interval: 3000
    running: !(sock && sock.connected)
    repeat: true
    onTriggered: root._reconnect()
  }
}
