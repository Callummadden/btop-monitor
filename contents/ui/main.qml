import QtQuick
import QtQuick.Layouts
import QtQuick.Controls

import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.kirigami as Kirigami
import org.kde.ksysguard.sensors as Sensors
import org.kde.plasma.plasma5support as P5Support

PlasmoidItem {
    id: root

    Plasmoid.backgroundHints: PlasmaCore.Types.DefaultBackground | PlasmaCore.Types.ConfigurableBackground
    preferredRepresentation: fullRepresentation

    // Run shell commands (btop, systemctl, open folders) — program:// URLs do NOT work
    P5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: function (source, data) {
            disconnectSource(source)
        }
        function run(cmd) {
            if (!cmd || cmd.length === 0)
                return
            connectSource(cmd)
        }
    }

    function runCmd(cmd) { exec.run(cmd) }

    function openBtop() {
        // Prefer terminal so the TUI is usable
        runCmd("sh -c 'command -v konsole >/dev/null && exec konsole -e btop; command -v kitty >/dev/null && exec kitty -e btop; exec xdg-terminal btop 2>/dev/null || exec btop'")
    }
    function openSystemMonitor() {
        runCmd("plasma-systemmonitor")
    }
    function openPath(path) {
        // Dolphin / default file manager
        runCmd("xdg-open '" + path.replace(/'/g, "'\\''") + "'")
    }
    function startDaemon() {
        runCmd("systemctl --user start btop-proc-daemon.service")
        // Retry fetch shortly after
        startDaemonRetry.restart()
    }

    Timer {
        id: startDaemonRetry
        interval: 800; repeat: false
        onTriggered: readProcFile()
    }

    // Kill confirm — must live on root so confirmKill() can open it
    Dialog {
        id: killDialog
        title: pendingKillForce ? i18n("Force kill") : i18n("End process")
        modal: true
        standardButtons: Dialog.Yes | Dialog.No
        onAccepted: {
            if (pendingKillPid > 1)
                killProcess(pendingKillPid, pendingKillForce)
            pendingKillPid = -1; pendingKillName = ""; pendingKillForce = false
        }
        onRejected: { pendingKillPid = -1; pendingKillName = ""; pendingKillForce = false }
        Label {
            text: pendingKillForce
                  ? i18n("Send SIGKILL to %1 (pid %2)?", pendingKillName, pendingKillPid)
                  : i18n("Send SIGTERM to %1 (pid %2)?", pendingKillName, pendingKillPid)
            wrapMode: Text.WordWrap
        }
    }

    Timer {
        id: killRefreshTimer
        interval: 300; repeat: false
        onTriggered: readProcFile()
    }

    // ═══ CONFIG ═══
    // Read config keys with safe defaults (main.xml). showIgpu defaults FALSE.
    function cfgOn(key, defaultOn) {
        // Plasma may expose unset keys as undefined; never treat undefined as true for opt-in flags.
        var v = Plasmoid.configuration[key]
        if (v === undefined || v === null)
            return defaultOn
        if (v === false || v === 0 || v === "false" || v === "False" || v === "0")
            return false
        if (v === true || v === 1 || v === "true" || v === "True" || v === "1")
            return true
        return !!v
    }

    property bool useFahrenheit: cfgOn("useFahrenheit", false)
    property bool showGpu: cfgOn("showGpu", true)
    property bool showIgpu: cfgOn("showIgpu", false)
    property bool showNetwork: cfgOn("showNetwork", true)
    property bool showDisks: cfgOn("showDisks", true)
    property bool showProcesses: cfgOn("showProcesses", true)
    property bool showTemps: cfgOn("showTemps", true)
    property bool showAlerts: cfgOn("showAlerts", true)
    property bool showBattery: cfgOn("showBattery", true)
    property bool showFans: cfgOn("showFans", true)
    property bool showBtrfs: cfgOn("showBtrfs", true)
    property bool showNetTalkers: cfgOn("showNetTalkers", true)
    property bool showLoadSpark: cfgOn("showLoadSpark", true)
    property bool showGpuSparks: cfgOn("showGpuSparks", true)
    property bool showSpikes: cfgOn("showSpikes", true)
    property bool pauseOnHover: cfgOn("pauseOnHover", true)
    property bool denseMode: cfgOn("denseMode", false)
    property int refreshRate: Math.max(250, Math.min(2000, Plasmoid.configuration.refreshRate || 500))
    property int procLimit: Math.max(5, Math.min(80, Plasmoid.configuration.procLimit || 30))
    property string layoutMode: Plasmoid.configuration.layoutMode || "full"
    property string themeMode: Plasmoid.configuration.themeMode || "tokyo"
    property bool useDaemonHistory: cfgOn("useDaemonHistory", true)
    property int alertCpu: Plasmoid.configuration.alertCpu || 90
    property int alertGpuTemp: Plasmoid.configuration.alertGpuTemp || 80
    property int alertMem: Plasmoid.configuration.alertMem || 90
    property int alertDisk: Plasmoid.configuration.alertDisk || 90
    property bool alertNotify: cfgOn("alertNotify", false)
    property string hideMounts: Plasmoid.configuration.hideMounts || ""
    property string showMounts: Plasmoid.configuration.showMounts || ""
    property string hideIfaces: Plasmoid.configuration.hideIfaces || ""
    property string showIfaces: Plasmoid.configuration.showIfaces || "wlan0,tailscale0"

    property bool paused: false
    property bool hoverPaused: false
    property bool daemonOnline: false
    property int daemonFailCount: 0
    property var pinnedPids: []
    property var spikes: ({})

    // Frozen display samples — only refreshed when NOT paused (sensors keep running underneath)
    property real dispCpu: 0
    property real dispCpuTemp: 0
    property real dispCpuUser: 0
    property real dispCpuSys: 0
    property real dispCpuWait: 0
    property real dispCpuFreq: 0
    property real dispMemUsed: 0
    property real dispMemTotal: 0
    property real dispMemFree: 0
    property real dispMemAvail: 0
    property real dispMemCached: 0
    property real dispSwapUsed: 0
    property real dispSwapTotal: 0
    property var dispCoreUsages: []
    property var dispCoreTemps: []
    property var dispCoreFreqs: []
    property real dispGpuUsage: 0
    property real dispGpuTemp: 0
    property real dispGpuVramPct: 0

    // Keep local props in sync when user hits Apply in config dialog
    Connections {
        target: Plasmoid.configuration
        function onShowIgpuChanged() { showIgpu = cfgOn("showIgpu", false); if (lastDaemonData) applyGpus(lastDaemonData.gpu || []) }
        function onShowGpuChanged() { showGpu = cfgOn("showGpu", true) }
        function onShowDisksChanged() { showDisks = cfgOn("showDisks", true) }
        function onShowNetworkChanged() { showNetwork = cfgOn("showNetwork", true) }
        function onShowProcessesChanged() { showProcesses = cfgOn("showProcesses", true) }
        function onShowTempsChanged() { showTemps = cfgOn("showTemps", true) }
        function onShowAlertsChanged() { showAlerts = cfgOn("showAlerts", true) }
        function onUseFahrenheitChanged() { useFahrenheit = cfgOn("useFahrenheit", false) }
        function onLayoutModeChanged() { layoutMode = Plasmoid.configuration.layoutMode || "full" }
        function onThemeModeChanged() { themeMode = Plasmoid.configuration.themeMode || "tokyo" }
        function onRefreshRateChanged() { refreshRate = Math.max(250, Math.min(2000, Plasmoid.configuration.refreshRate || 500)) }
        function onProcLimitChanged() { procLimit = Math.max(5, Math.min(80, Plasmoid.configuration.procLimit || 24)); pushDaemonConfig() }
        function onAlertCpuChanged() { alertCpu = Plasmoid.configuration.alertCpu || 90; pushDaemonConfig() }
        function onAlertGpuTempChanged() { alertGpuTemp = Plasmoid.configuration.alertGpuTemp || 80; pushDaemonConfig() }
        function onAlertMemChanged() { alertMem = Plasmoid.configuration.alertMem || 90; pushDaemonConfig() }
        function onAlertDiskChanged() { alertDisk = Plasmoid.configuration.alertDisk || 90; pushDaemonConfig() }
        function onAlertNotifyChanged() { alertNotify = cfgOn("alertNotify", false); pushDaemonConfig() }
        function onUseDaemonHistoryChanged() { useDaemonHistory = cfgOn("useDaemonHistory", true) }
    }

    // ═══ SENSORS ═══
    Sensors.Sensor { id: cpuTotal; sensorId: "cpu/all/usage"; updateRateLimit: refreshRate }
    Sensors.Sensor { id: cpuFreq;  sensorId: "cpu/all/frequency"; updateRateLimit: 1000 }
    Sensors.Sensor { id: cpuUser;  sensorId: "cpu/all/user"; updateRateLimit: refreshRate }
    Sensors.Sensor { id: cpuSys;   sensorId: "cpu/all/system"; updateRateLimit: refreshRate }
    Sensors.Sensor { id: cpuWait;  sensorId: "cpu/all/wait"; updateRateLimit: refreshRate }
    Sensors.Sensor { id: cpuTemp; sensorId: "cpu/all/temperature"; updateRateLimit: 2000 }

    Sensors.Sensor { id: memUsed;      sensorId: "memory/physical/used";      updateRateLimit: 1000 }
    Sensors.Sensor { id: memTotal;     sensorId: "memory/physical/total";     updateRateLimit: 5000 }
    Sensors.Sensor { id: memFree;      sensorId: "memory/physical/free";      updateRateLimit: 1000 }
    Sensors.Sensor { id: memAvailable; sensorId: "memory/physical/available"; updateRateLimit: 1000 }
    Sensors.Sensor { id: memCached;    sensorId: "memory/physical/cached";    updateRateLimit: 1000 }
    Sensors.Sensor { id: swapUsed;     sensorId: "memory/swap/used";          updateRateLimit: 1000 }
    Sensors.Sensor { id: swapTotal;    sensorId: "memory/swap/total";         updateRateLimit: 5000 }

    Sensors.Sensor { id: diskRead;  sensorId: "disk/all/read";  updateRateLimit: refreshRate }
    Sensors.Sensor { id: diskWrite; sensorId: "disk/all/write"; updateRateLimit: refreshRate }
    Sensors.Sensor { id: netDown; sensorId: "network/all/download"; updateRateLimit: refreshRate }
    Sensors.Sensor { id: netUp;   sensorId: "network/all/upload";   updateRateLimit: refreshRate }

    property int coreCount: 8
    property var coreUsages: []
    property var coreTemps: []
    property var coreFreqs: []

    Instantiator {
        model: coreCount
        delegate: Sensors.Sensor {
            property int coreIndex: index
            sensorId: "cpu/cpu" + index + "/usage"
            updateRateLimit: refreshRate
            onValueChanged: root._setCoreArr("usage", coreIndex, value)
        }
    }
    Instantiator {
        model: coreCount
        delegate: Sensors.Sensor {
            property int coreIndex: index
            sensorId: "cpu/cpu" + index + "/temperature"
            updateRateLimit: 2000
            onValueChanged: root._setCoreArr("temp", coreIndex, value)
        }
    }
    Instantiator {
        model: coreCount
        delegate: Sensors.Sensor {
            property int coreIndex: index
            sensorId: "cpu/cpu" + index + "/frequency"
            updateRateLimit: 2000
            onValueChanged: root._setCoreArr("freq", coreIndex, value)
        }
    }

    function _setCoreArr(kind, idx, value) {
        var v = (value !== undefined && value !== null && !isNaN(value)) ? value : 0
        var src = kind === "usage" ? coreUsages : kind === "temp" ? coreTemps : coreFreqs
        var a = src.slice()
        while (a.length <= idx) a.push(0)
        a[idx] = v
        if (kind === "usage") coreUsages = a
        else if (kind === "temp") coreTemps = a
        else coreFreqs = a
    }


    // ═══ THEME ═══
    Kirigami.Theme.colorSet: Kirigami.Theme.View

    readonly property color bg: Kirigami.Theme.backgroundColor
    readonly property color panelBg: Qt.rgba(bg.r, bg.g, bg.b, themeMode === "classic" ? 0.95 : 0.85)
    readonly property color surfaceBg: Qt.rgba(textMain.r, textMain.g, textMain.b, 0.06)
    readonly property color borderCol: Qt.rgba(textMain.r, textMain.g, textMain.b, 0.08)
    readonly property color textMain: Kirigami.Theme.textColor
    readonly property color textDim: Qt.rgba(textMain.r, textMain.g, textMain.b, 0.45)
    readonly property color textMuted: Qt.rgba(textMain.r, textMain.g, textMain.b, 0.3)
    readonly property color accentColor: Kirigami.Theme.highlightColor

    // Palette switches with themeMode
    readonly property color green:   themeMode === "contrast" ? "#00ff66" : themeMode === "plasma" ? accentColor : themeMode === "classic" ? "#68b723" : "#9ece6a"
    readonly property color red:     themeMode === "contrast" ? "#ff3355" : themeMode === "classic" ? "#c6262e" : "#f7768e"
    readonly property color yellow:  themeMode === "contrast" ? "#ffee00" : themeMode === "classic" ? "#f9c440" : "#e0af68"
    readonly property color cyan:    themeMode === "contrast" ? "#00eeff" : themeMode === "classic" ? "#3689e6" : "#7dcfff"
    readonly property color blue:    themeMode === "contrast" ? "#3399ff" : themeMode === "plasma" ? accentColor : themeMode === "classic" ? "#64baff" : "#7aa2f7"
    readonly property color magenta: themeMode === "contrast" ? "#ff66ff" : themeMode === "classic" ? "#a56de2" : "#bb9af7"
    readonly property color orange:  themeMode === "contrast" ? "#ff9900" : themeMode === "classic" ? "#f37329" : "#ff9e64"
    readonly property color teal:    themeMode === "contrast" ? "#00ffcc" : themeMode === "classic" ? "#28bca3" : "#73daca"

    // ═══ HELPERS ═══
    function sv(s) { var v = s.value; return (v !== undefined && v !== null && !isNaN(v)) ? v : 0 }
    function pushHist(arr, val, maxLen) {
        var h = arr.slice(); h.push(val); if (h.length > maxLen) h.shift(); return h
    }
    // Mild sample smoothing only (no per-frame graph morphing)
    function pushHistSmooth(arr, val, maxLen, alpha) {
        if (alpha === undefined) alpha = 0.55
        var h = arr.slice()
        var prev = h.length > 0 ? h[h.length - 1] : val
        var s = prev * (1 - alpha) + val * alpha
        h.push(s)
        if (h.length > maxLen) h.shift()
        return h
    }
    function arrMax(a) {
        if (!a || a.length === 0) return 0
        var m = a[0]; for (var i = 1; i < a.length; i++) if (a[i] > m) m = a[i]; return m
    }
    function fmtBytes(b) {
        b = Number(b) || 0
        if (b < 1024) return b.toFixed(0) + " B"
        if (b < 1048576) return (b / 1024).toFixed(1) + " KiB"
        if (b < 1073741824) return (b / 1048576).toFixed(1) + " MiB"
        if (b < 1099511627776) return (b / 1073741824).toFixed(1) + " GiB"
        return (b / 1099511627776).toFixed(1) + " TiB"
    }
    function fmtRate(bps) {
        if (bps < 1024) return bps.toFixed(0) + " B/s"
        if (bps < 1048576) return (bps / 1024).toFixed(1) + " KiB/s"
        if (bps < 1073741824) return (bps / 1048576).toFixed(1) + " MiB/s"
        return (bps / 1073741824).toFixed(2) + " GiB/s"
    }
    function fmtRateShort(bps) {
        if (bps < 1024) return bps.toFixed(0) + "B"
        if (bps < 1048576) return (bps / 1024).toFixed(0) + "K"
        if (bps < 1073741824) return (bps / 1048576).toFixed(1) + "M"
        return (bps / 1073741824).toFixed(1) + "G"
    }
    function usageCol(pct) { return pct > 90 ? red : pct > 70 ? orange : pct > 40 ? yellow : green }
    function tempCol(t) { return t > 85 ? red : t > 70 ? orange : t > 55 ? yellow : teal }
    function tempDisplay(c) {
        if (c <= 0) return "–"
        if (useFahrenheit) return (c * 9/5 + 32).toFixed(0) + "°F"
        return c.toFixed(0) + "°C"
    }
    function tempStr(t) { return t > 0 ? tempDisplay(t) : "–" }
    function fmtBytesTotal(b) {
        if (b < 1024) return b.toFixed(0) + " B"
        if (b < 1048576) return (b / 1024).toFixed(0) + " KB"
        if (b < 1073741824) return (b / 1048576).toFixed(1) + " MB"
        if (b < 1099511627776) return (b / 1073741824).toFixed(2) + " GB"
        return (b / 1099511627776).toFixed(2) + " TB"
    }

    function openApp(desktopOrBin) {
        if (desktopOrBin === "btop") openBtop()
        else if (desktopOrBin.indexOf("systemmonitor") >= 0) openSystemMonitor()
        else runCmd(desktopOrBin)
    }

    // ═══ HISTORY ═══
    property var cpuHist: []
    property var memHist: []
    property var netDownHist: []
    property var netUpHist: []
    property var diskReadHist: []
    property var diskWriteHist: []
    property var gpuHist: []
    property var gpuVramHist: []
    property var gpu1Hist: []
    property var loadHist: []
    property var tempCpuHist: []
    property var tempNvmeHist: []
    property var cpuTempHist: []
    property var gpuTempHist: []
    property var cpuPowerHist: []
    readonly property int hLen: 80
    property real cpuPeak: 0
    property real gpuPeak: 0
    property bool historySeeded: false
    property bool effectivelyPaused: paused || (pauseOnHover && hoverPaused)
    // Freeze process table while hovering / expanded so the row doesn't vanish mid-click
    property bool procListHovered: false
    property bool procListFrozen: effectivelyPaused || procListHovered || expandedPid > 0

    onPausedChanged: {
        if (paused)
            sampleLiveSensors()
    }
    onEffectivelyPausedChanged: {
        if (effectivelyPaused)
            sampleLiveSensors()
    }
    onProcListFrozenChanged: {
        // Catch up to latest daemon snapshot when unfreezing the list
        if (!procListFrozen && lastDaemonData)
            applyProcs(lastDaemonData.procs || [])
    }

    // Pre-smoothed rates (feeds both history + live tip) — kills sensor spikes
    property real netDownSmooth: 0
    property real netUpSmooth: 0
    property real diskReadSmooth: 0
    property real diskWriteSmooth: 0
    // Shared graph scales so up/down (or r/w) don't pump independently
    property real netGraphMax: 64 * 1024      // start ~64 KiB/s
    property real diskGraphMax: 256 * 1024    // start ~256 KiB/s

    property int _histTick: 0
    property int histGeneration: 0

    function easeRate(prev, next, alpha) {
        // alpha low = smoother. Soft-land near zero instead of hard snap.
        var v = prev * (1 - alpha) + next * alpha
        if (v < 256 && next < 256) v *= 0.85
        return v
    }

    function easeScale(cur, peak, rise, fall) {
        var want = Math.max(peak * 1.25, 1024)
        if (want > cur) return cur + (want - cur) * rise
        return cur + (want - cur) * fall
    }

    // Snapshot live sensors into disp* — call only when not paused
    function sampleLiveSensors() {
        dispCpu = sv(cpuTotal)
        dispCpuTemp = sv(cpuTemp)
        dispCpuUser = sv(cpuUser)
        dispCpuSys = sv(cpuSys)
        dispCpuWait = sv(cpuWait)
        dispCpuFreq = sv(cpuFreq)
        // Prefer non-zero sensor values; daemon /proc/meminfo fills gaps (avail/cache
        // sensors are often missing on Plasma 6 and would otherwise stick at 0 B).
        var mu = sv(memUsed), mt = sv(memTotal), mf = sv(memFree)
        var ma = sv(memAvailable), mc = sv(memCached)
        var su = sv(swapUsed), st = sv(swapTotal)
        if (mu > 0) dispMemUsed = mu
        if (mt > 0) dispMemTotal = mt
        if (mf > 0) dispMemFree = mf
        if (ma > 0) dispMemAvail = ma
        if (mc > 0) dispMemCached = mc
        if (su > 0 || st > 0) { dispSwapUsed = su; if (st > 0) dispSwapTotal = st }
        dispCoreUsages = coreUsages.slice()
        dispCoreTemps = coreTemps.slice()
        dispCoreFreqs = coreFreqs.slice()
        if (gpuModel.count > 0) {
            dispGpuUsage = gpuModel.get(0).gusage
            dispGpuTemp = gpuModel.get(0).gtemp
            dispGpuVramPct = gpuModel.get(0).gmem_total > 0
                ? gpuModel.get(0).gmem_used / gpuModel.get(0).gmem_total * 100 : 0
        }
    }

    function coreVal(idx) {
        var a = effectivelyPaused ? dispCoreUsages : coreUsages
        return (idx >= 0 && idx < a.length) ? a[idx] : 0
    }
    function coreTmp(idx) {
        var a = effectivelyPaused ? dispCoreTemps : coreTemps
        return (idx >= 0 && idx < a.length) ? a[idx] : 0
    }
    function coreFrq(idx) {
        var a = effectivelyPaused ? dispCoreFreqs : coreFreqs
        return (idx >= 0 && idx < a.length) ? a[idx] : 0
    }

    readonly property real memPctLive: dispMemTotal > 0 ? dispMemUsed / dispMemTotal * 100 : 0

    Timer {
        interval: refreshRate; running: true; repeat: true
        onTriggered: {
            // While paused: do not touch history, smooth rates, peaks, or display samples
            if (effectivelyPaused)
                return

            sampleLiveSensors()

            cpuHist = pushHistSmooth(cpuHist, dispCpu, hLen, 0.4)
            memHist = pushHistSmooth(memHist, memPctLive, hLen, 0.35)

            // Network: heavy pre-smooth, then history (no extra EMA fight)
            netDownSmooth = easeRate(netDownSmooth, sv(netDown), 0.22)
            netUpSmooth = easeRate(netUpSmooth, sv(netUp), 0.22)
            netDownHist = pushHist(netDownHist, netDownSmooth, hLen)
            netUpHist = pushHist(netUpHist, netUpSmooth, hLen)
            var netPeak = Math.max(arrMax(netDownHist), arrMax(netUpHist), netDownSmooth, netUpSmooth)
            netGraphMax = easeScale(netGraphMax, netPeak, 0.12, 0.015)

            // Disk: same treatment
            diskReadSmooth = easeRate(diskReadSmooth, sv(diskRead), 0.2)
            diskWriteSmooth = easeRate(diskWriteSmooth, sv(diskWrite), 0.2)
            diskReadHist = pushHist(diskReadHist, diskReadSmooth, hLen)
            diskWriteHist = pushHist(diskWriteHist, diskWriteSmooth, hLen)
            var diskPeak = Math.max(arrMax(diskReadHist), arrMax(diskWriteHist), diskReadSmooth, diskWriteSmooth)
            diskGraphMax = easeScale(diskGraphMax, diskPeak, 0.12, 0.015)

            _histTick++
            var gu = dispGpuUsage
            gpuHist = pushHistSmooth(gpuHist, gu, hLen, 0.35)
            gpuVramHist = pushHistSmooth(gpuVramHist, dispGpuVramPct, hLen, 0.3)
            var gu1 = gpuModel.count > 1 ? gpuModel.get(1).gusage : 0
            gpu1Hist = pushHistSmooth(gpu1Hist, gu1, hLen, 0.35)
            cpuTempHist = pushHistSmooth(cpuTempHist, dispCpuTemp, hLen, 0.25)
            gpuTempHist = pushHistSmooth(gpuTempHist, dispGpuTemp, hLen, 0.25)
            cpuPowerHist = pushHistSmooth(cpuPowerHist, cpuPowerW, hLen, 0.3)
            // loadavg first number
            var lp = parseFloat((loadAvg || "0").split(" ")[0])
            if (isNaN(lp)) lp = 0
            loadHist = pushHistSmooth(loadHist, lp, hLen, 0.3)
            cpuPeak = Math.max(cpuPeak * 0.997, dispCpu)
            gpuPeak = Math.max(gpuPeak * 0.997, gu)
            histGeneration++
        }
        Component.onCompleted: sampleLiveSensors()
    }

    // ═══ DAEMON ═══
    property string loadAvg: "..."
    property string uptime: "..."
    property string cpuModelName: "..."
    property string hostname: "..."
    property int hoveredCore: -1
    property string procFilter: ""
    property string sortCol: "cpu"
    property bool sortDesc: true
    property real netTotalDown: 0
    property real netTotalUp: 0
    property real cpuPowerW: 0
    property bool cpuPowerAvail: false
    property string authToken: ""
    property var lastDaemonData: null
    property int pendingKillPid: -1
    property string pendingKillName: ""
    property bool pendingKillForce: false
    property int expandedPid: -1
    property var alertList: []
    property real diskIoTotalRead: 0
    property real diskIoTotalWrite: 0
    property real diskIoDisplayRead: 0
    property real diskIoDisplayWrite: 0
    property double _lastDiskIoUiMs: 0
    property string _diskCapFingerprint: ""

    ListModel { id: procModel }
    ListModel { id: diskModel }
    ListModel { id: diskIoModel }
    ListModel { id: physicalDiskModel }
    ListModel { id: unmountedModel }
    ListModel { id: gpuModel }
    ListModel { id: gpuProcModel }
    ListModel { id: ifaceModel }
    ListModel { id: tempModel }
    ListModel { id: batteryModel }
    ListModel { id: fanModel }
    ListModel { id: btrfsModel }
    ListModel { id: netTalkerModel }
    ListModel { id: alertHistModel }

    onProcFilterChanged: { if (lastDaemonData) applyProcs(lastDaemonData.procs || []) }
    onShowIgpuChanged: { if (lastDaemonData) applyGpus(lastDaemonData.gpu || []) }
    onShowGpuChanged: { if (lastDaemonData) applyGpus(lastDaemonData.gpu || []) }
    onProcLimitChanged: pushDaemonConfig()
    onAlertCpuChanged: pushDaemonConfig()
    onAlertGpuTempChanged: pushDaemonConfig()
    onAlertMemChanged: pushDaemonConfig()
    onAlertDiskChanged: pushDaemonConfig()
    onAlertNotifyChanged: pushDaemonConfig()
    onHideMountsChanged: pushDaemonConfig()
    onShowMountsChanged: pushDaemonConfig()
    onHideIfacesChanged: pushDaemonConfig()
    onShowIfacesChanged: pushDaemonConfig()

    Timer {
        interval: 1000; running: true; repeat: true
        onTriggered: { if (!effectivelyPaused) readProcFile() }
        Component.onCompleted: {
            readProcFile()
            pushDaemonConfig()
        }
    }

    function csvList(s) {
        if (!s) return []
        return ("" + s).split(",").map(function (x) { return x.trim() }).filter(function (x) { return x.length > 0 })
    }

    function isPinned(pid) {
        return pinnedPids.indexOf(pid) >= 0 || pinnedPids.indexOf(Number(pid)) >= 0
    }

    function togglePin(pid) {
        var p = Number(pid)
        var a = pinnedPids.slice()
        var i = a.indexOf(p)
        if (i >= 0) a.splice(i, 1)
        else a.push(p)
        pinnedPids = a
        if (lastDaemonData) applyProcs(lastDaemonData.procs || [])
    }

    function rowEqual(existing, row) {
        // Compare role values without thrashing ListModel on identical data
        if (!existing || !row) return false
        for (var k in row) {
            var ev = existing[k]
            var nv = row[k]
            // Coerce numbers: ListModel sometimes stores as different numeric types
            if (typeof nv === "number" || typeof ev === "number") {
                if (Number(ev) !== Number(nv)) return false
            } else if (("" + ev) !== ("" + nv)) {
                return false
            }
        }
        return true
    }

    function syncModel(model, rows) {
        // Only touch roles that changed — avoids bar/text thrash every poll
        while (model.count > rows.length) model.remove(model.count - 1)
        for (var i = 0; i < rows.length; i++) {
            if (i < model.count) {
                if (!rowEqual(model.get(i), rows[i]))
                    model.set(i, rows[i])
            } else {
                model.append(rows[i])
            }
        }
    }

    function applyProcs(ps) {
        var rows = []
        var filt = procFilter.toLowerCase()
        for (var i = 0; i < ps.length; i++) {
            var p = ps[i]
            if (filt !== "") {
                var blob = ("" + p[0] + " " + p[1] + " " + p[2] + " " + (p[4] || "") + " " + (p[15] || "")).toLowerCase()
                if (blob.indexOf(filt) < 0) continue
            }
            rows.push({
                pid: p[0], name: p[1], cmd: p[2], threads: p[3], user: p[4],
                mem: p[5], cpu: p[6], cpus_allowed: p[7] || "",
                state: p[9] || "?", nice: p[10] !== undefined ? p[10] : 0,
                io_r: p[11] || 0, io_w: p[12] || 0, ppid: p[13] || 0,
                full_cmd: p[14] || p[2] || "", tag: p[15] || "",
                pinned: isPinned(p[0]),
                mem_bytes: p[8] || 0
            })
        }
        // Client-side sort so header clicks feel instant (daemon also sorts)
        rows.sort(function (a, b) {
            if (a.pinned !== b.pinned)
                return a.pinned ? -1 : 1
            var av, bv, cmp = 0
            if (sortCol === "pid") { av = Number(a.pid); bv = Number(b.pid); cmp = av - bv }
            else if (sortCol === "name") {
                av = ("" + a.name).toLowerCase(); bv = ("" + b.name).toLowerCase()
                cmp = av < bv ? -1 : av > bv ? 1 : 0
            } else if (sortCol === "mem") { av = Number(a.mem_bytes) || 0; bv = Number(b.mem_bytes) || 0; cmp = av - bv }
            else if (sortCol === "io") { av = (Number(a.io_r) || 0) + (Number(a.io_w) || 0); bv = (Number(b.io_r) || 0) + (Number(b.io_w) || 0); cmp = av - bv }
            else { av = Number(a.cpu) || 0; bv = Number(b.cpu) || 0; cmp = av - bv }
            return sortDesc ? -cmp : cmp
        })
        syncModel(procModel, rows)
    }

    function seedHistory(h) {
        if (!useDaemonHistory || historySeeded || !h) return
        if (h.cpu && h.cpu.length > 2) { cpuHist = h.cpu.slice(); historySeeded = true }
        if (h.mem && h.mem.length > 2) memHist = h.mem.slice()
        if (h.gpu0 && h.gpu0.length > 2) gpuHist = h.gpu0.slice()
        // Don't seed net/disk rate graphs from daemon — ksysguard + local smooth only
        if (h.cpu_power && h.cpu_power.length > 2) cpuPowerHist = h.cpu_power.slice()
    }

    // Robust iGPU detection — don't rely only on daemon "integrated" flag
    function isIgpuEntry(g) {
        if (!g) return false
        if (g.integrated === true || g.integrated === 1 || g.integrated === "true")
            return true
        var vendor = (g.vendor || "").toLowerCase()
        var name = (g.name || "").toLowerCase()
        var vram = Number(g.mem_total) || 0
        // APU carve-out VRAM is typically ≤ 2 GiB
        if (vendor === "amd" && vram > 0 && vram <= 2048)
            return true
        var apuHints = ["raphael", "rembrandt", "phoenix", "hawk point", "strix",
                        "radeon graphics", "radeon(tm) graphics", "vega", "cezanne",
                        "renoir", "barcelo", "lucienne", "gpu 0"]
        for (var i = 0; i < apuHints.length; i++) {
            if (name.indexOf(apuHints[i]) >= 0)
                return true
        }
        return false
    }

    function applyGpus(gs) {
        var gpuRows = []
        // Re-read flag live from configuration (avoids stale property)
        var wantIgpu = cfgOn("showIgpu", false)
        showIgpu = wantIgpu
        for (var i = 0; i < gs.length; i++) {
            var g = gs[i]
            var ig = isIgpuEntry(g)
            if (!wantIgpu && ig)
                continue
            gpuRows.push({
                gname: g.name || "GPU",
                gtemp: g.temp || 0,
                gusage: g.usage || 0,
                gmem_used: g.mem_used || 0,
                gmem_total: g.mem_total || 0,
                gfan: g.fan || 0,
                gpower: g.power || 0,
                gpower_limit: g.power_limit || 0,
                gvendor: g.vendor || "",
                gintegrated: ig
            })
        }
        syncModel(gpuModel, gpuRows)
    }

    function applyDiskCapacity(ds) {
        // Only touch the model when capacity fingerprint changes (pct/used)
        var fp = ""
        var diskRows = []
        var devCount = {}
        for (var i = 0; i < ds.length; i++) {
            var dev = ds[i].device || ""
            devCount[dev] = (devCount[dev] || 0) + 1
        }
        for (var i = 0; i < ds.length; i++) {
            var dev = ds[i].device || ""
            fp += ds[i].mount + ":" + ds[i].pct + ":" + Math.round((ds[i].used || 0) / (64 * 1024 * 1024)) + ";"
            diskRows.push({
                mount: ds[i].mount,
                total: ds[i].total,
                used: ds[i].used,
                pct: ds[i].pct,
                device: dev,
                fstype: ds[i].fstype || "",
                label: ds[i].label || "",
                parent: ds[i].parent || "",
                avail: ds[i].avail || 0,
                sameVol: (devCount[dev] || 0) > 1
            })
        }
        if (fp !== _diskCapFingerprint) {
            _diskCapFingerprint = fp
            syncModel(diskModel, diskRows)
        }
    }

    function applyPhysicalDisks(pd) {
        var pr = []
        for (var i = 0; i < (pd || []).length; i++) {
            pr.push({
                device: pd[i].device || "",
                product: pd[i].model || pd[i].device || "",
                size: pd[i].size || 0,
                tran: pd[i].tran || "",
                part_count: pd[i].part_count || 0,
                mounted_parts: pd[i].mounted_parts || 0
            })
        }
        syncModel(physicalDiskModel, pr)
    }

    function applyUnmounted(um) {
        var ur = []
        for (var i = 0; i < (um || []).length; i++) {
            ur.push({
                device: um[i].device || "",
                parent: um[i].parent || "",
                size: um[i].size || 0,
                fstype: um[i].fstype || "",
                label: um[i].label || ""
            })
        }
        syncModel(unmountedModel, ur)
    }

    function applyDiskIo(dio) {
        var dior = []
        var tr = 0, tw = 0
        for (var i = 0; i < dio.length; i++) {
            var rd = dio[i].read || 0, wr = dio[i].write || 0
            tr += rd; tw += wr
            // Role names: never use "model" (shadows QML model). Avoid "diskModel"
            // too — that collides with ListModel id diskModel in this file.
            dior.push({
                device: dio[i].device || "",
                product: dio[i].model || "",
                size: dio[i].size || 0,
                tran: dio[i].tran || "",
                readBps: rd,
                writeBps: wr,
                busy: dio[i].busy || 0
            })
        }
        diskIoTotalRead = tr
        diskIoTotalWrite = tw

        // Always keep structure (device/product) in sync; only throttle rate display
        var now = Date.now()
        var throttle = (_lastDiskIoUiMs !== 0 && (now - _lastDiskIoUiMs) < 1200)
        if (!throttle) {
            _lastDiskIoUiMs = now
            diskIoDisplayRead = tr
            diskIoDisplayWrite = tw
        }
        // Still update rows so names never stick empty after a partial first payload
        syncModel(diskIoModel, dior)
    }

    function applyDaemonData(d) {
        lastDaemonData = d
        if (d.auth_token) authToken = d.auth_token
        if (d.cores && d.cores > 0 && d.cores !== coreCount) coreCount = d.cores
        loadAvg = d.load || "..."; uptime = d.uptime || "..."
        cpuModelName = d.cpu_model || "..."; hostname = d.hostname || "..."
        if (d.net_totals) {
            netTotalDown = d.net_totals.total_down || 0
            netTotalUp = d.net_totals.total_up || 0
        }
        if (d.net) {
            netTotalDown = d.net.total_down || netTotalDown
            netTotalUp = d.net.total_up || netTotalUp
            var ifs = d.net.ifaces || []
            var ir = []
            for (var i = 0; i < ifs.length; i++) {
                var iname = ifs[i].name || ""
                var idn = ifs[i].down || 0, iup = ifs[i].up || 0
                // Keep primary NICs always; hide idle tunnels/VPNs (tailscale, etc.)
                var primary = /^(wlan|wlp|eth|enp|eno|ens)/.test(iname)
                var active = (idn + iup) > 256
                ir.push({
                    name: iname, down: idn, up: iup,
                    rx: ifs[i].rx || 0, tx: ifs[i].tx || 0,
                    show: primary || active || ifs.length <= 2
                })
            }
            syncModel(ifaceModel, ir)
        }
        // Prefer daemon /proc/meminfo (reliable avail + cache on Plasma 6)
        if (d.mem) {
            var m = d.mem
            if (m.total > 0) dispMemTotal = m.total
            if (m.used > 0) dispMemUsed = m.used
            if (m.free > 0) dispMemFree = m.free
            if (m.available > 0) dispMemAvail = m.available
            if (m.cached > 0) dispMemCached = m.cached
            if (m.swap_total > 0) {
                dispSwapTotal = m.swap_total
                dispSwapUsed = m.swap_used || 0
            }
        }
        if (d.sort) sortCol = d.sort
        if (d.sort_desc !== undefined) sortDesc = !!d.sort_desc
        if (d.cpu_power) {
            cpuPowerW = d.cpu_power.watts || 0
            cpuPowerAvail = !!d.cpu_power.available
        }
        if (d.alerts) alertList = d.alerts
        if (d.spikes) spikes = d.spikes
        seedHistory(d.history)

        // Seed GPU/temp/load hist from daemon once
        if (useDaemonHistory && !historySeeded && d.history) {
            var hh = d.history
            if (hh.gpu0 && hh.gpu0.length > 2) gpuHist = hh.gpu0.slice()
            if (hh.gpu0_vram && hh.gpu0_vram.length > 2) gpuVramHist = hh.gpu0_vram.slice()
            if (hh.load && hh.load.length > 2) loadHist = hh.load.slice()
            if (hh.temp_cpu && hh.temp_cpu.length > 2) tempCpuHist = hh.temp_cpu.slice()
            if (hh.temp_nvme && hh.temp_nvme.length > 2) tempNvmeHist = hh.temp_nvme.slice()
        }

        applyDiskCapacity(d.disks || [])
        applyPhysicalDisks(d.physical_disks || [])
        applyUnmounted(d.unmounted || [])
        applyDiskIo(d.disk_io || [])
        applyGpus(d.gpu || [])

        var gp = d.gpu_procs || [], gpr = []
        for (var i = 0; i < gp.length; i++)
            gpr.push({ gpid: gp[i].pid, gname: gp[i].name, gvram: gp[i].vram })
        syncModel(gpuProcModel, gpr)

        var ts = d.temps || [], tempRows = []
        for (var i = 0; i < ts.length; i++) {
            tempRows.push({ name: ts[i].name || ts[i].id, temp: ts[i].temp || 0 })
            if ((ts[i].id === "cpu" || ts[i].name === "cpu") && ts[i].temp)
                tempCpuHist = pushHistSmooth(tempCpuHist, ts[i].temp, hLen, 0.35)
            if ((ts[i].id === "nvme" || ts[i].name === "nvme") && ts[i].temp)
                tempNvmeHist = pushHistSmooth(tempNvmeHist, ts[i].temp, hLen, 0.35)
        }
        syncModel(tempModel, tempRows)

        var bats = d.batteries || [], br = []
        for (var i = 0; i < bats.length; i++) {
            br.push({
                name: bats[i].name || "",
                display: bats[i].display || bats[i].product || bats[i].model || bats[i].name || "battery",
                product: bats[i].product || bats[i].model || "",
                kind: bats[i].kind || "battery",
                kind_label: bats[i].kind_label || bats[i].kind || "battery",
                scope: bats[i].scope || "",
                manufacturer: bats[i].manufacturer || "",
                capacity: bats[i].capacity || 0,
                status: bats[i].status || "",
                technology: bats[i].technology || "",
                btype: bats[i].type || "battery"
            })
        }
        syncModel(batteryModel, br)

        var fans = d.fans || [], fr = []
        for (var i = 0; i < fans.length; i++)
            fr.push({ name: fans[i].name, rpm: fans[i].rpm || 0 })
        syncModel(fanModel, fr)

        var bt = d.btrfs || [], btr = []
        for (var i = 0; i < bt.length; i++)
            btr.push({ label: bt[i].label || "btrfs", used: bt[i].used || 0, devices: bt[i].devices || 0, uuid: bt[i].uuid || "" })
        syncModel(btrfsModel, btr)

        var nt = d.net_talkers || [], ntr = []
        for (var i = 0; i < nt.length; i++)
            ntr.push({ pid: nt[i].pid, name: nt[i].name, sockets: nt[i].sockets || 0 })
        syncModel(netTalkerModel, ntr)

        var ah = d.alert_history || [], ahr = []
        for (var i = 0; i < Math.min(8, ah.length); i++)
            ahr.push({ msg: ah[i].msg || "", level: ah[i].level || "warn", ts: ah[i].ts || 0 })
        syncModel(alertHistModel, ahr)

        // Don't reshuffle the table while user is hovering/expanding a row
        if (!procListFrozen)
            applyProcs(d.procs || [])
    }

    function readProcFile() {
        var xhr = new XMLHttpRequest()
        xhr.open("GET", "http://127.0.0.1:18765/")
        xhr.timeout = 1500
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            if (xhr.status === 0 || xhr.status === 200) {
                try {
                    applyDaemonData(JSON.parse(xhr.responseText))
                    daemonOnline = true
                    daemonFailCount = 0
                } catch (e) {
                    daemonFailCount++
                    if (daemonFailCount > 2) daemonOnline = false
                }
            } else {
                daemonFailCount++
                if (daemonFailCount > 2) daemonOnline = false
            }
        }
        xhr.onerror = function() {
            daemonFailCount++
            if (daemonFailCount > 2) daemonOnline = false
        }
        xhr.send()
    }

    function pushDaemonConfig() {
        var xhr = new XMLHttpRequest()
        xhr.open("POST", "http://127.0.0.1:18765/config")
        xhr.setRequestHeader("Content-Type", "application/json")
        xhr.send(JSON.stringify({
            proc_limit: procLimit,
            alerts: {
                cpu: alertCpu, gpu_temp: alertGpuTemp, mem: alertMem,
                disk: alertDisk, notify: alertNotify
            },
            filters: {
                hide_ifaces: csvList(hideIfaces),
                show_ifaces: csvList(showIfaces),
                hide_mounts: csvList(hideMounts),
                show_mounts: csvList(showMounts)
            }
        }))
    }

    function tryStartDaemon() {
        startDaemon()
    }

    function killProcess(pid, force) {
        var xhr = new XMLHttpRequest()
        xhr.open("POST", "http://127.0.0.1:18765/kill")
        xhr.setRequestHeader("Content-Type", "application/json")
        if (authToken) xhr.setRequestHeader("X-Btop-Token", authToken)
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE) {
                // Drop row locally even if process is already gone
                if (lastDaemonData && lastDaemonData.procs) {
                    var kept = []
                    for (var i = 0; i < lastDaemonData.procs.length; i++) {
                        if (Number(lastDaemonData.procs[i][0]) !== Number(pid))
                            kept.push(lastDaemonData.procs[i])
                    }
                    lastDaemonData.procs = kept
                    applyProcs(kept)
                }
                killRefreshTimer.restart()
            }
        }
        xhr.send(JSON.stringify({ pid: pid, token: authToken, force: !!force }))
    }

    function requestSort(col) {
        // Toggle direction if same column; new column gets a sensible default
        if (col === sortCol)
            sortDesc = !sortDesc
        else {
            sortCol = col
            sortDesc = (col !== "name" && col !== "pid")
        }
        // Immediate local re-sort
        if (lastDaemonData)
            applyProcs(lastDaemonData.procs || [])
        // Tell daemon (rebuilds cache) so the next poll stays consistent
        var xhr = new XMLHttpRequest()
        xhr.open("POST", "http://127.0.0.1:18765/sort")
        xhr.setRequestHeader("Content-Type", "application/json")
        xhr.send(JSON.stringify({ sort: sortCol, desc: sortDesc }))
    }

    function confirmKill(pid, name, force) {
        pendingKillPid = Number(pid)
        pendingKillName = "" + name
        pendingKillForce = !!force
        // Ensure dialog is visible even if Overlay is quirky on desktop widgets
        killDialog.parent = root
        killDialog.open()
    }

    function copyStats() {
        var lines = []
        lines.push(hostname + "  up " + uptime + "  load " + loadAvg)
        lines.push("cpu " + sv(cpuTotal).toFixed(1) + "%  " + cpuModelName)
        if (cpuPowerAvail) lines.push("cpu power " + cpuPowerW.toFixed(1) + " W")
        lines.push("mem " + (sv(memTotal) > 0 ? (sv(memUsed)/sv(memTotal)*100).toFixed(0) : "?") + "%  "
                   + fmtBytes(sv(memUsed)) + " / " + fmtBytes(sv(memTotal)))
        for (var i = 0; i < gpuModel.count; i++) {
            var g = gpuModel.get(i)
            lines.push("gpu " + g.gname + "  " + g.gusage + "%  " + g.gtemp + "C  "
                       + g.gpower + "W  vram " + g.gmem_used + "/" + g.gmem_total + " MiB")
        }
        for (var i = 0; i < diskModel.count; i++) {
            var d = diskModel.get(i)
            lines.push("disk " + d.mount + "  " + d.pct + "%")
        }
        lines.push("net ▼" + fmtRate(netDownSmooth) + " ▲" + fmtRate(netUpSmooth))
        if (spikes && spikes.cpu_peak !== undefined) {
            lines.push("session peaks  cpu " + spikes.cpu_peak + "%  mem " + spikes.mem_peak
                       + "%  gpu " + spikes.gpu_peak + "%")
        }
        lines.push("top processes:")
        for (var i = 0; i < Math.min(12, procModel.count); i++) {
            var p = procModel.get(i)
            lines.push("  " + p.pid + "  " + p.cpu + "%  " + p.mem + "  " + p.name
                       + (p.tag ? " [" + p.tag + "]" : ""))
        }
        clipHelper.text = lines.join("\n")
        clipHelper.selectAll()
        clipHelper.copy()
    }

    function exportConfigJson() {
        var cfg = {
            useFahrenheit: useFahrenheit, showGpu: showGpu, showIgpu: showIgpu,
            showNetwork: showNetwork, showDisks: showDisks, showProcesses: showProcesses,
            showTemps: showTemps, showAlerts: showAlerts, showBattery: showBattery,
            showFans: showFans, layoutMode: layoutMode, themeMode: themeMode,
            refreshRate: refreshRate, procLimit: procLimit,
            alertCpu: alertCpu, alertGpuTemp: alertGpuTemp, alertMem: alertMem,
            alertDisk: alertDisk, alertNotify: alertNotify,
            hideMounts: hideMounts, showMounts: showMounts,
            hideIfaces: hideIfaces, showIfaces: showIfaces,
            denseMode: denseMode, pauseOnHover: pauseOnHover
        }
        clipHelper.text = JSON.stringify(cfg, null, 2)
        clipHelper.selectAll()
        clipHelper.copy()
    }

    TextEdit {
        id: clipHelper
        visible: false
        text: ""
    }

    // ═══ COMPONENTS ═══
    // SparkLine lives in SparkLine.qml (smooth lerp + scroll + curves)

    component Section: Rectangle {
        default property alias content: inner.data
        property string title: ""
        property string subtitle: ""
        property color titleColor: textMain
        property color accentBar: accentColor
        property var onHeaderClick: null
        color: panelBg; radius: 6; clip: true
        border.color: borderCol; border.width: 1

        ColumnLayout {
            anchors.fill: parent; spacing: 0
            Rectangle {
                Layout.fillWidth: true; Layout.preferredHeight: 22
                color: Qt.rgba(accentBar.r, accentBar.g, accentBar.b, 0.08)
                MouseArea {
                    anchors.fill: parent
                    enabled: !!onHeaderClick
                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: if (onHeaderClick) onHeaderClick()
                }
                RowLayout {
                    anchors.fill: parent; anchors.leftMargin: 10; anchors.rightMargin: 10
                    Rectangle { width: 6; height: 6; radius: 3; color: accentBar; Layout.alignment: Qt.AlignVCenter }
                    Text { text: title; font.family: "monospace"; font.pixelSize: 11; font.bold: true; color: titleColor; leftPadding: 4 }
                    Item { Layout.fillWidth: true }
                    Text { text: subtitle; font.family: "monospace"; font.pixelSize: 9; color: textDim }
                }
            }
            Rectangle { Layout.fillWidth: true; height: 1; color: Qt.rgba(accentBar.r, accentBar.g, accentBar.b, 0.15) }
            Item { id: inner; Layout.fillWidth: true; Layout.fillHeight: true; Layout.margins: 8 }
        }
    }

    component UsageBar: Item {
        property real value: 0
        property color barColor: usageCol(value)
        property bool animate: true
        // Display value lerps toward target for butter-smooth bars
        property real _shown: 0
        implicitHeight: 6
        onValueChanged: {
            if (!animate) _shown = value
        }
        Timer {
            interval: 16; running: animate && parent.visible; repeat: true
            onTriggered: {
                var d = parent.value - parent._shown
                if (Math.abs(d) < 0.05) { parent._shown = parent.value; return }
                parent._shown += d * 0.12
            }
        }
        Component.onCompleted: _shown = value
        Rectangle { anchors.fill: parent; color: surfaceBg; radius: 3 }
        Rectangle {
            anchors.left: parent.left; anchors.top: parent.top; anchors.bottom: parent.bottom
            anchors.margins: 1; radius: 2; color: barColor
            width: Math.max(4, parent.width * Math.min(animate ? _shown : value, 100) / 100 - 2)
        }
    }

    component StatLabel: RowLayout {
        property string label: ""; property string value: ""; property color valueColor: textMain
        spacing: 4
        Text { text: label; font.family: "monospace"; font.pixelSize: 9; color: textDim }
        Text { text: value; font.family: "monospace"; font.pixelSize: 9; color: valueColor; font.weight: Font.Medium }
    }

    component CoreRow: Item {
        id: coreRow
        property int coreIdx: 0
        property real val: coreVal(coreIdx)
        property real tmp: coreTmp(coreIdx)
        property real freq: coreFrq(coreIdx)
        Layout.fillWidth: true; implicitHeight: 14
        RowLayout {
            anchors.fill: parent; spacing: 6
            Text { text: "C" + coreRow.coreIdx; font.family: "monospace"; font.pixelSize: 9
                   color: hoveredCore === coreRow.coreIdx ? textMain : textDim; Layout.preferredWidth: 16 }
            UsageBar { Layout.fillWidth: true; value: coreRow.val; barColor: usageCol(coreRow.val) }
            Text { text: coreRow.val.toFixed(0) + "%"; font.family: "monospace"; font.pixelSize: 9
                   color: usageCol(coreRow.val); Layout.preferredWidth: 28; horizontalAlignment: Text.AlignRight }
            Text {
                text: hoveredCore === coreRow.coreIdx && coreRow.freq > 0
                      ? (coreRow.freq/1000).toFixed(2) + "G" : tempStr(coreRow.tmp)
                font.family: "monospace"; font.pixelSize: 9; Layout.preferredWidth: 32; horizontalAlignment: Text.AlignRight
                color: hoveredCore === coreRow.coreIdx && coreRow.freq > 0 ? cyan
                       : (coreRow.tmp > 0 ? tempCol(coreRow.tmp) : textMuted)
            }
        }
        MouseArea {
            anchors.fill: parent; hoverEnabled: true
            onEntered: hoveredCore = coreRow.coreIdx
            onExited: if (hoveredCore === coreRow.coreIdx) hoveredCore = -1
        }
        ToolTip {
            visible: hoveredCore === coreRow.coreIdx
            text: "C" + coreRow.coreIdx + "  " + coreRow.val.toFixed(1) + "%  "
                  + tempDisplay(coreRow.tmp) + "  " + (coreRow.freq/1000).toFixed(2) + " GHz"
            delay: 400
        }
    }

    component SortableHeader: Item {
        id: sortHdr
        property string col: ""
        property string label: ""
        property real prefWidth: 36
        Layout.preferredWidth: prefWidth
        Layout.preferredHeight: 14
        Layout.fillHeight: true

        readonly property bool active: sortCol === col
        readonly property string arrow: active ? (sortDesc ? " ▼" : " ▲") : ""

        Text {
            anchors.fill: parent
            verticalAlignment: Text.AlignVCenter
            text: sortHdr.label + sortHdr.arrow
            font.family: "monospace"; font.pixelSize: 8
            font.weight: sortHdr.active ? Font.DemiBold : Font.Medium
            color: sortHdr.active ? accentColor : textDim
        }
        MouseArea {
            anchors.fill: parent
            // Larger hit target than bare text
            anchors.margins: -2
            cursorShape: Qt.PointingHandCursor
            hoverEnabled: true
            onClicked: root.requestSort(sortHdr.col)
        }
    }

    // Shared panel contents as loaders via inline in layouts

    fullRepresentation: Item {
        id: fullRoot
        Layout.preferredWidth: layoutMode === "sidebar" ? 360 : layoutMode === "compact" ? 500 : (denseMode ? 700 : 780)
        Layout.preferredHeight: layoutMode === "sidebar" ? 760 : layoutMode === "compact" ? 300 : (denseMode ? 520 : 580)

        HoverHandler {
            id: fullHover
            onHoveredChanged: hoverPaused = hovered
        }

        ColumnLayout {
            anchors.fill: parent; anchors.margins: denseMode ? 5 : 8; spacing: denseMode ? 4 : 6

            // Daemon offline
            Rectangle {
                Layout.fillWidth: true; Layout.preferredHeight: 28
                visible: !daemonOnline
                color: Qt.rgba(red.r, red.g, red.b, 0.18); radius: 4; border.color: red; border.width: 1
                RowLayout {
                    anchors.fill: parent; anchors.margins: 6; spacing: 8
                    Text { text: "daemon offline"; font.family: "monospace"; font.pixelSize: 10; color: red }
                    Text {
                        text: "btop-proc-daemon offline"
                        font.family: "monospace"; font.pixelSize: 9; color: textDim
                        Layout.fillWidth: true; elide: Text.ElideRight
                    }
                    Text {
                        text: "start"
                        font.family: "monospace"; font.pixelSize: 9; color: green; font.bold: true
                        MouseArea {
                            anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                            onClicked: root.startDaemon()
                        }
                    }
                    Text {
                        text: "retry"; font.family: "monospace"; font.pixelSize: 9; color: cyan
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.readProcFile() }
                    }
                }
            }

            // Alert banner
            Rectangle {
                Layout.fillWidth: true; Layout.preferredHeight: alertRow.implicitHeight + 8
                visible: showAlerts && alertList && alertList.length > 0
                color: Qt.rgba(red.r, red.g, red.b, 0.15); radius: 4; border.color: red; border.width: 1
                RowLayout {
                    id: alertRow
                    anchors.fill: parent; anchors.margins: 6; spacing: 8
                    Text { text: "⚠"; color: red; font.pixelSize: 12 }
                    Repeater {
                        model: alertList
                        Text {
                            required property var modelData
                            text: (typeof modelData === "object" ? modelData.msg : modelData) + "  "
                            font.family: "monospace"; font.pixelSize: 10; color: red
                        }
                    }
                    Item { Layout.fillWidth: true }
                }
            }

            // Toolbar
            RowLayout {
                Layout.fillWidth: true; spacing: 8
                Text {
                    text: hostname + " · " + uptime + (effectivelyPaused ? "  ⏸" : "")
                    font.family: "monospace"; font.pixelSize: 10; color: textDim
                }
                Item {
                    Layout.preferredWidth: 48; Layout.preferredHeight: 14
                    visible: showLoadSpark && loadHist.length > 2
                    SparkLine {
                        anchors.fill: parent; history: loadHist; lineColor: yellow
                        maxVal: Math.max(coreCount, 1); slotCount: hLen; animateScroll: false
                            }
                }
                Item { Layout.fillWidth: true }
                Rectangle {
                    radius: 3
                    color: effectivelyPaused ? Qt.rgba(yellow.r, yellow.g, yellow.b, 0.25) : "transparent"
                    border.color: yellow; border.width: effectivelyPaused ? 1 : 0
                    implicitWidth: pauseLab.implicitWidth + 10
                    implicitHeight: 16
                    Text {
                        id: pauseLab
                        anchors.centerIn: parent
                        text: paused ? "resume" : (effectivelyPaused ? "hover-⏸" : "pause")
                        font.family: "monospace"; font.pixelSize: 9; color: yellow
                    }
                    MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            root.paused = !root.paused
                            // Snapshot immediately so UI holds current values
                            if (root.paused)
                                root.sampleLiveSensors()
                        }
                    }
                }
                Text {
                    text: "copy"
                    font.family: "monospace"; font.pixelSize: 9; color: cyan
                    MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.copyStats() }
                }
                Text {
                    text: "cfg"
                    font.family: "monospace"; font.pixelSize: 9; color: textDim
                    MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.exportConfigJson() }
                }
                Text {
                    text: "btop"
                    font.family: "monospace"; font.pixelSize: 9; color: orange
                    MouseArea {
                        anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                        onClicked: root.openBtop()
                    }
                }
            }

            // Spikes strip
            Rectangle {
                Layout.fillWidth: true; Layout.preferredHeight: 18
                visible: showSpikes && spikes && spikes.cpu_peak !== undefined
                color: "transparent"
                Text {
                    anchors.verticalCenter: parent.verticalCenter
                    text: "peaks  cpu " + (spikes.cpu_peak || 0) + "%  mem " + (spikes.mem_peak || 0)
                          + "%  gpu " + (spikes.gpu_peak || 0) + "%  net↓ " + fmtRateShort(spikes.net_down_peak || 0)
                    font.family: "monospace"; font.pixelSize: 8; color: textMuted
                }
            }

            // Temps strip + mini hist
            Rectangle {
                Layout.fillWidth: true; Layout.preferredHeight: showTemps && tempModel.count > 0 ? (denseMode ? 28 : 36) : 0
                visible: showTemps && tempModel.count > 0
                color: surfaceBg; radius: 4
                ColumnLayout {
                    anchors.fill: parent; anchors.margins: 4; spacing: 2
                    RowLayout {
                        Layout.fillWidth: true; spacing: 10
                        Text { text: "temps"; font.family: "monospace"; font.pixelSize: 9; color: textDim }
                        Repeater {
                            model: tempModel
                            RowLayout {
                                spacing: 3
                                required property string name
                                required property real temp
                                Text { text: name; font.family: "monospace"; font.pixelSize: 9; color: textMuted }
                                Text { text: tempDisplay(temp); font.family: "monospace"; font.pixelSize: 9; color: tempCol(temp) }
                            }
                        }
                        Item { Layout.fillWidth: true }
                    }
                    RowLayout {
                        Layout.fillWidth: true; Layout.preferredHeight: 10; spacing: 6
                        visible: !denseMode
                        SparkLine {
                            Layout.fillWidth: true; Layout.fillHeight: true
                            history: tempCpuHist; lineColor: teal; maxVal: 100; slotCount: hLen; animateScroll: false
                            }
                        SparkLine {
                            Layout.fillWidth: true; Layout.fillHeight: true
                            history: tempNvmeHist; lineColor: cyan; maxVal: 100; slotCount: hLen; animateScroll: false
                            }
                    }
                }
            }

            // Battery / fans — always show kind (laptop|device|ups) + product name
            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: batFanCol.implicitHeight + 8
                visible: (showBattery && batteryModel.count > 0) || (showFans && fanModel.count > 0)
                color: surfaceBg; radius: 4
                ColumnLayout {
                    id: batFanCol
                    anchors.left: parent.left; anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.leftMargin: 8; anchors.rightMargin: 8
                    spacing: 3

                    Repeater {
                        model: showBattery ? batteryModel : 0
                        Text {
                            // Use model.* so missing roles don't blank the whole row
                            Layout.fillWidth: true
                            font.family: "monospace"
                            font.pixelSize: 9
                            elide: Text.ElideRight
                            color: {
                                var c = Number(model.capacity)
                                return c < 20 ? red : c < 50 ? yellow : green
                            }
                            // e.g. "device · Logitech G Pro Wireless Gaming Mouse  67%  Discharging"
                            text: {
                                var kind = model.kind_label || model.kind || "battery"
                                var prod = model.product || model.display || model.name || "unknown"
                                // Avoid "device · device · …" duplication
                                if (("" + prod).toLowerCase().indexOf(("" + kind).toLowerCase()) === 0)
                                    return prod + "  " + model.capacity + "%  " + (model.status || "")
                                return kind + " · " + prod + "  " + model.capacity + "%  " + (model.status || "")
                            }
                            ToolTip.visible: batMa.containsMouse
                            ToolTip.delay: 300
                            ToolTip.text: {
                                var k = model.kind || ""
                                var head = k === "laptop" ? "Laptop / system battery"
                                         : k === "device" ? "Peripheral / accessory battery"
                                         : k === "ups" ? "UPS"
                                         : "Battery"
                                var lines = [head]
                                if (model.manufacturer) lines.push("Manufacturer: " + model.manufacturer)
                                if (model.product) lines.push("Product: " + model.product)
                                if (model.scope) lines.push("Scope: " + model.scope)
                                if (model.technology) lines.push("Tech: " + model.technology)
                                lines.push((model.capacity || 0) + "% · " + (model.status || ""))
                                return lines.join("\n")
                            }
                            MouseArea { id: batMa; anchors.fill: parent; hoverEnabled: true; acceptedButtons: Qt.NoButton }
                        }
                    }

                    Flow {
                        Layout.fillWidth: true
                        spacing: 10
                        visible: showFans && fanModel.count > 0
                        Repeater {
                            model: showFans ? fanModel : 0
                            Text {
                                text: (model.name || "fan") + " " + (model.rpm || 0) + "rpm"
                                font.family: "monospace"; font.pixelSize: 8; color: textMuted
                            }
                        }
                    }
                }
            }

            // ── FULL / COMPACT grid ──
            Loader {
                Layout.fillWidth: true; Layout.fillHeight: true
                sourceComponent: layoutMode === "sidebar" ? sidebarLayout : mainGridLayout
            }
        }

        Component {
            id: mainGridLayout
            GridLayout {
                columns: layoutMode === "compact" ? 2 : 3
                rows: layoutMode === "compact" ? 1 : 2
                columnSpacing: 6; rowSpacing: 6

                // CPU
                Section {
                    Layout.columnSpan: layoutMode === "compact" ? 2 : 3
                    Layout.fillWidth: true
                    Layout.preferredHeight: layoutMode === "compact" ? 160 : (showGpu ? 260 : 200)
                    Layout.fillHeight: layoutMode === "compact"
                    title: "cpu"
                    titleColor: orange; accentBar: orange
                    subtitle: loadAvg
                              + (dispCpuFreq > 0 ? "  " + (dispCpuFreq/1000).toFixed(1) + "GHz" : "")
                              + (cpuPowerAvail ? "  " + cpuPowerW.toFixed(0) + "W" : "")
                              + "  ×" + coreCount
                    onHeaderClick: function() { root.openBtop() }

                    content: ColumnLayout {
                        anchors.fill: parent; spacing: 4
                        RowLayout {
                            Layout.fillWidth: true
                            Text {
                                text: cpuModelName; font.family: "monospace"; font.pixelSize: 10
                                color: textMain; elide: Text.ElideRight; Layout.fillWidth: true
                            }
                            Text {
                                text: cpuPeak > 5 ? "▲" + cpuPeak.toFixed(0) + "%" : ""
                                font.family: "monospace"; font.pixelSize: 8; color: textMuted
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            Layout.preferredHeight: layoutMode === "compact" ? 28 : 36
                            spacing: 6
                            Item {
                                Layout.fillWidth: true; Layout.fillHeight: true; clip: true
                                SparkLine {
                                    anchors.fill: parent
                                    history: cpuHist
                                    lineColor: orange
                                    maxVal: 100
                                    peakVal: cpuPeak
                                    slotCount: hLen
                                    generation: histGeneration
                                    samplePeriod: refreshRate
                                    liveValue: dispCpu; frozen: effectivelyPaused
                                }
                                Text {
                                    anchors { left: parent.left; top: parent.top; margins: 4 }
                                    text: dispCpuTemp > 0 ? tempDisplay(dispCpuTemp) : ""
                                    font.family: "monospace"; font.pixelSize: 9; color: tempCol(dispCpuTemp)
                                }
                            }
                            Text {
                                Layout.alignment: Qt.AlignVCenter
                                text: dispCpu.toFixed(1) + "%"
                                font.family: "monospace"; font.pixelSize: 16; font.weight: Font.Bold
                                color: usageCol(dispCpu)
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true; Layout.fillHeight: true; spacing: 10
                            visible: layoutMode !== "compact"
                            ColumnLayout {
                                Layout.fillWidth: true; spacing: 2
                                Repeater { model: Math.ceil(coreCount / 2); CoreRow { coreIdx: index } }
                            }
                            ColumnLayout {
                                Layout.fillWidth: true; spacing: 2
                                Repeater {
                                    model: Math.floor(coreCount / 2)
                                    CoreRow { coreIdx: Math.ceil(coreCount / 2) + index }
                                }
                            }
                        }
                        // GPUs
                        Repeater {
                            model: showGpu ? gpuModel : 0
                            ColumnLayout {
                                Layout.fillWidth: true; spacing: 3
                                required property int index
                                required property string gname; required property real gtemp
                                required property real gusage; required property real gmem_used
                                required property real gmem_total; required property real gfan
                                required property real gpower; required property real gpower_limit
                                required property string gvendor
                                Rectangle { Layout.fillWidth: true; height: 1; color: Qt.rgba(magenta.r, magenta.g, magenta.b, 0.15) }
                                RowLayout {
                                    Layout.fillWidth: true; spacing: 6
                                    Text {
                                        text: (gvendor ? gvendor + " " : "") + gname
                                        font.family: "monospace"; font.pixelSize: 9; color: magenta
                                        Layout.preferredWidth: 150; elide: Text.ElideRight
                                    }
                                    UsageBar { Layout.fillWidth: true; value: gusage; barColor: tempCol(gtemp > 0 ? gtemp : 40) }
                                    Text { text: gusage + "%"; font.family: "monospace"; font.pixelSize: 9; color: usageCol(gusage); Layout.preferredWidth: 28; horizontalAlignment: Text.AlignRight }
                                    Text { text: gtemp > 0 ? tempDisplay(gtemp) : "–"; font.family: "monospace"; font.pixelSize: 9; color: gtemp > 0 ? tempCol(gtemp) : textMuted; Layout.preferredWidth: 32; horizontalAlignment: Text.AlignRight }
                                    Text {
                                        visible: gpower > 0
                                        text: gpower + (gpower_limit > 0 ? "/" + gpower_limit : "") + "W"
                                        font.family: "monospace"; font.pixelSize: 9
                                        color: gpower_limit > 0 && gpower > gpower_limit * 0.8 ? orange : textDim
                                    }
                                }
                                Item {
                                    Layout.fillWidth: true; Layout.preferredHeight: 14
                                    visible: showGpuSparks
                                    SparkLine {
                                        anchors.fill: parent
                                        history: index === 0 ? gpuHist : gpu1Hist
                                        lineColor: magenta; maxVal: 100; slotCount: hLen
                                        liveValue: gusage; frozen: effectivelyPaused; animateScroll: false
                                    }
                                }
                                Item {
                                    Layout.fillWidth: true; Layout.preferredHeight: 10
                                    visible: showGpuSparks && gmem_total > 0 && index === 0
                                    SparkLine {
                                        anchors.fill: parent
                                        history: gpuVramHist; lineColor: blue; maxVal: 100; slotCount: hLen
                                        liveValue: gmem_total > 0 ? gmem_used / gmem_total * 100 : 0; frozen: effectivelyPaused; animateScroll: false
                                    }
                                }
                                RowLayout {
                                    Layout.fillWidth: true; visible: gmem_total > 0; spacing: 6
                                    Text { text: "vram"; font.family: "monospace"; font.pixelSize: 8; color: textDim; Layout.preferredWidth: 150 }
                                    UsageBar {
                                        Layout.fillWidth: true
                                        value: gmem_total > 0 ? gmem_used / gmem_total * 100 : 0; barColor: blue
                                    }
                                    Text {
                                        text: fmtBytes(gmem_used * 1048576) + " / " + fmtBytes(gmem_total * 1048576)
                                        font.family: "monospace"; font.pixelSize: 8; color: textDim
                                    }
                                }
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            Text {
                                text: "usr " + dispCpuUser.toFixed(0) + "% sys " + dispCpuSys.toFixed(0)
                                      + "% io " + dispCpuWait.toFixed(0) + "%"
                                font.family: "monospace"; font.pixelSize: 8; color: textDim
                            }
                            Item { Layout.fillWidth: true }
                            Repeater {
                                model: showGpu ? gpuProcModel : 0
                                Text {
                                    required property int gpid; required property string gname; required property real gvram
                                    text: gname + " " + fmtBytes(gvram * 1048576)
                                    font.family: "monospace"; font.pixelSize: 8
                                    color: Qt.rgba(magenta.r, magenta.g, magenta.b, 0.55)
                                    MouseArea {
                                        anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                        onClicked: root.confirmKill(gpid, gname, false)
                                    }
                                }
                            }
                        }
                    }
                }

                // MEM (+ net in full)
                Section {
                    Layout.fillWidth: true; Layout.fillHeight: true
                    visible: layoutMode !== "compact" || true
                    title: "mem"; titleColor: yellow; accentBar: yellow
                    subtitle: fmtBytes(dispMemTotal)
                    content: ColumnLayout {
                        anchors.fill: parent; spacing: 5
                        RowLayout {
                            Layout.fillWidth: true; Layout.preferredHeight: 28; spacing: 6
                            Item {
                                Layout.fillWidth: true; Layout.fillHeight: true; clip: true
                                SparkLine {
                                    anchors.fill: parent
                                    history: memHist; lineColor: yellow; maxVal: 100
                                    slotCount: hLen
                                    liveValue: memPctLive; frozen: effectivelyPaused
                                    animateScroll: false
                            }
                            }
                            Text {
                                Layout.alignment: Qt.AlignVCenter
                                text: memPctLive > 0 || dispMemTotal > 0 ? memPctLive.toFixed(0) + "%" : ""
                                font.family: "monospace"; font.pixelSize: 14; font.weight: Font.Bold; color: yellow
                                // Keep % outside the plot so it never sits on the line
                            }
                        }
                        UsageBar {
                            Layout.fillWidth: true
                            value: memPctLive; barColor: yellow
                        }
                        GridLayout {
                            Layout.fillWidth: true; columns: 2; columnSpacing: 12; rowSpacing: 2
                            StatLabel { label: "used"; value: fmtBytes(dispMemUsed); valueColor: yellow }
                            StatLabel { label: "avail"; value: fmtBytes(dispMemAvail); valueColor: teal }
                            StatLabel { label: "free"; value: fmtBytes(dispMemFree); valueColor: green }
                            StatLabel { label: "cache"; value: fmtBytes(dispMemCached); valueColor: blue }
                        }
                        RowLayout {
                            Layout.fillWidth: true; visible: dispSwapTotal > 0; spacing: 6
                            Text { text: "swap"; font.family: "monospace"; font.pixelSize: 8; color: textDim; Layout.preferredWidth: 28 }
                            UsageBar {
                                Layout.fillWidth: true
                                value: dispSwapTotal > 0 ? dispSwapUsed/dispSwapTotal*100 : 0
                                barColor: Qt.rgba(yellow.r, yellow.g, yellow.b, 0.5)
                            }
                            Text { text: fmtBytes(dispSwapUsed); font.family: "monospace"; font.pixelSize: 8; color: textDim }
                        }
                        Item { Layout.fillHeight: true; visible: layoutMode !== "compact" }
                        // Network
                        Rectangle { Layout.fillWidth: true; height: 1; color: borderCol; visible: showNetwork && layoutMode !== "compact" }
                        RowLayout {
                            Layout.fillWidth: true; visible: showNetwork && layoutMode !== "compact"
                            Text { text: "net"; font.family: "monospace"; font.pixelSize: 9; font.weight: Font.Medium; color: textMain }
                            Item { Layout.fillWidth: true }
                            Text { text: "▼" + fmtRate(netDownSmooth); font.family: "monospace"; font.pixelSize: 9; color: cyan }
                            Text { text: "▲" + fmtRate(netUpSmooth); font.family: "monospace"; font.pixelSize: 9; color: red }
                        }
                        Item {
                            Layout.fillWidth: true; Layout.preferredHeight: 22; clip: true
                            visible: showNetwork && layoutMode !== "compact"
                            SparkLine {
                                anchors.fill: parent; history: netDownHist; lineColor: cyan
                                maxVal: netGraphMax; slotCount: hLen; liveValue: netDownSmooth; frozen: effectivelyPaused; animateScroll: false
                            }
                            SparkLine {
                                anchors.fill: parent; history: netUpHist; lineColor: red
                                maxVal: netGraphMax; slotCount: hLen; liveValue: netUpSmooth; frozen: effectivelyPaused; animateScroll: false
                            }
                        }
                        Repeater {
                            model: showNetwork && layoutMode !== "compact" ? ifaceModel : 0
                            RowLayout {
                                Layout.fillWidth: true; spacing: 4
                                // model.* — avoid required-property issues on ListModel roles
                                visible: model.show !== false
                                opacity: ((model.down || 0) + (model.up || 0)) > 256 ? 1.0 : 0.45
                                Text { text: model.name; font.family: "monospace"; font.pixelSize: 8; color: textDim; Layout.preferredWidth: 72; elide: Text.ElideRight }
                                Text { text: "▼" + fmtRateShort(model.down || 0); font.family: "monospace"; font.pixelSize: 8; color: cyan }
                                Text { text: "▲" + fmtRateShort(model.up || 0); font.family: "monospace"; font.pixelSize: 8; color: red }
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true; visible: showNetwork && netTotalDown > 0 && layoutMode !== "compact"; spacing: 6
                            Text { text: "session"; font.family: "monospace"; font.pixelSize: 8; color: textMuted }
                            Text { text: "▼" + fmtBytesTotal(netTotalDown); font.family: "monospace"; font.pixelSize: 8; color: Qt.rgba(cyan.r, cyan.g, cyan.b, 0.6) }
                            Text { text: "▲" + fmtBytesTotal(netTotalUp); font.family: "monospace"; font.pixelSize: 8; color: Qt.rgba(red.r, red.g, red.b, 0.6) }
                        }
                        // Top network talkers (socket owners from ss)
                        ColumnLayout {
                            Layout.fillWidth: true; spacing: 1
                            visible: showNetwork && showNetTalkers && netTalkerModel.count > 0 && layoutMode !== "compact"
                            Text { text: "talkers"; font.family: "monospace"; font.pixelSize: 8; color: textMuted }
                            Repeater {
                                model: netTalkerModel
                                Text {
                                    required property var pid
                                    required property string name
                                    required property real sockets
                                    text: name + "  " + sockets + " sock  pid " + pid
                                    font.family: "monospace"; font.pixelSize: 8; color: cyan
                                }
                            }
                        }
                    }
                }

                // DISKS — btop-style: aggregate graph + physical diskio + filesystems + unmounted
                Section {
                    Layout.fillWidth: true; Layout.fillHeight: true
                    visible: showDisks && layoutMode !== "compact"
                    title: "disks"; titleColor: teal; accentBar: teal
                    subtitle: diskIoModel.count + " dev  r " + fmtRateShort(diskIoDisplayRead)
                              + " w " + fmtRateShort(diskIoDisplayWrite)
                    onHeaderClick: function() { root.openPath("/") }
                    content: ColumnLayout {
                        anchors.fill: parent; spacing: 3

                        // Aggregate IO sparkline (same idea as btop diskio graph)
                        Item {
                            Layout.fillWidth: true; Layout.preferredHeight: 22; clip: true
                            SparkLine {
                                anchors.fill: parent; history: diskReadHist; lineColor: cyan
                                maxVal: diskGraphMax; slotCount: hLen; liveValue: diskReadSmooth
                                frozen: effectivelyPaused; animateScroll: false
                            }
                            SparkLine {
                                anchors.fill: parent; history: diskWriteHist; lineColor: red
                                maxVal: diskGraphMax; slotCount: hLen; liveValue: diskWriteSmooth
                                frozen: effectivelyPaused; animateScroll: false
                            }
                        }

                        // Physical disks (btop diskio) — one compact line per device
                        // Use model.* roles; avoid role names "model" / "diskModel".
                        Text {
                            text: "diskio"
                            font.family: "monospace"; font.pixelSize: 8; font.bold: true; color: textMuted
                            visible: diskIoModel.count > 0
                        }
                        Repeater {
                            model: diskIoModel
                            ColumnLayout {
                                Layout.fillWidth: true; spacing: 0
                                RowLayout {
                                    Layout.fillWidth: true; spacing: 4
                                    Text {
                                        text: model.device || "?"
                                        font.family: "monospace"; font.pixelSize: 9; font.weight: Font.DemiBold
                                        color: teal; Layout.preferredWidth: 52; elide: Text.ElideRight
                                    }
                                    Text {
                                        text: {
                                            var bits = []
                                            if (model.tran) bits.push(model.tran)
                                            if (model.product) bits.push(model.product)
                                            if (model.size > 0) bits.push(fmtBytes(model.size))
                                            return bits.join(" · ")
                                        }
                                        font.family: "monospace"; font.pixelSize: 8; color: textDim
                                        Layout.fillWidth: true; elide: Text.ElideRight
                                    }
                                }
                                RowLayout {
                                    Layout.fillWidth: true; spacing: 4
                                    Text {
                                        text: "r " + fmtRateShort(model.readBps || 0)
                                        font.family: "monospace"; font.pixelSize: 8; color: cyan
                                        Layout.preferredWidth: 48
                                    }
                                    Text {
                                        text: "w " + fmtRateShort(model.writeBps || 0)
                                        font.family: "monospace"; font.pixelSize: 8; color: red
                                        Layout.preferredWidth: 48
                                    }
                                    UsageBar {
                                        Layout.fillWidth: true; Layout.preferredHeight: 5
                                        value: Math.min(100, model.busy || 0); animate: false
                                        barColor: (model.busy || 0) > 80 ? red : (model.busy || 0) > 40 ? orange : teal
                                    }
                                    Text {
                                        text: (model.busy || 0).toFixed(0) + "%"
                                        font.family: "monospace"; font.pixelSize: 8; color: textDim
                                        Layout.preferredWidth: 26; horizontalAlignment: Text.AlignRight
                                    }
                                }
                            }
                        }

                        // Filesystems (btop disks box)
                        Text {
                            text: "filesystems"
                            font.family: "monospace"; font.pixelSize: 8; font.bold: true; color: textMuted
                            Layout.topMargin: 2
                            visible: diskModel.count > 0
                        }
                        Repeater {
                            model: diskModel
                            ColumnLayout {
                                Layout.fillWidth: true; spacing: 1
                                RowLayout {
                                    Layout.fillWidth: true; spacing: 4
                                    Text {
                                        text: model.mount
                                        font.family: "monospace"; font.pixelSize: 9; color: teal
                                        font.weight: Font.DemiBold
                                        Layout.preferredWidth: 52; elide: Text.ElideRight
                                        MouseArea {
                                            anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: root.openPath(model.mount === "/" ? "/" : model.mount)
                                        }
                                    }
                                    Text {
                                        text: (model.device || "") + (model.fstype ? " " + model.fstype : "")
                                        font.family: "monospace"; font.pixelSize: 8; color: textMuted
                                        Layout.preferredWidth: 72; elide: Text.ElideRight
                                    }
                                    UsageBar {
                                        Layout.fillWidth: true; value: model.pct; animate: false
                                        barColor: model.pct > 90 ? red : model.pct > 75 ? orange : teal
                                    }
                                    Text {
                                        text: model.pct + "%"
                                        font.family: "monospace"; font.pixelSize: 9; color: textDim
                                        Layout.preferredWidth: 28; horizontalAlignment: Text.AlignRight
                                    }
                                }
                                Text {
                                    text: fmtBytes(model.used) + " / " + fmtBytes(model.total)
                                          + "  free " + fmtBytes(model.avail || 0)
                                          + (model.sameVol ? "  · same vol" : "")
                                          + (model.label ? "  [" + model.label + "]" : "")
                                    font.family: "monospace"; font.pixelSize: 8; color: textMuted
                                    leftPadding: 4
                                }
                            }
                        }

                        // Unmounted partitions (e.g. Windows NTFS on nvme)
                        Text {
                            text: "unmounted"
                            font.family: "monospace"; font.pixelSize: 8; font.bold: true; color: textMuted
                            Layout.topMargin: 2
                            visible: unmountedModel.count > 0
                        }
                        Repeater {
                            model: unmountedModel
                            Text {
                                Layout.fillWidth: true
                                font.family: "monospace"; font.pixelSize: 8; color: textDim
                                elide: Text.ElideRight
                                // device already includes parent (nvme0n1p2) — no nvme0n1/nvme0n1p2
                                text: model.device
                                      + "  " + (model.fstype || "?")
                                      + "  " + fmtBytes(model.size || 0)
                                      + (model.label ? "  [" + model.label + "]" : "")
                                      + "  (not mounted)"
                            }
                        }

                        ColumnLayout {
                            Layout.fillWidth: true; spacing: 1
                            visible: showBtrfs && btrfsModel.count > 0
                            Text { text: "btrfs"; font.family: "monospace"; font.pixelSize: 8; font.bold: true; color: textMuted }
                            Repeater {
                                model: btrfsModel
                                Text {
                                    // model.* — label may be device/uuid when FS has no name
                                    text: (model.label || "btrfs")
                                          + "  used " + fmtBytes(model.used || 0)
                                          + "  devs " + (model.devices || 0)
                                          + (model.uuid ? "  " + model.uuid : "")
                                    font.family: "monospace"; font.pixelSize: 8; color: textDim
                                }
                            }
                        }
                        Item { Layout.fillHeight: true }
                    }
                }

                // PROCESSES
                Section {
                    Layout.fillWidth: true; Layout.fillHeight: true
                    Layout.columnSpan: layoutMode === "compact" ? 1 : 1
                    visible: showProcesses && layoutMode !== "compact"
                    title: "proc"; titleColor: magenta; accentBar: magenta
                    subtitle: procModel.count + (procFilter !== "" ? " filtered" : "")
                              + (pinnedPids.length ? "  ★" + pinnedPids.length : "")
                              + (procListFrozen && !effectivelyPaused ? "  hold" : "")
                    onHeaderClick: function() { root.openSystemMonitor() }
                    content: ColumnLayout {
                        anchors.fill: parent; spacing: 0
                        RowLayout {
                            Layout.fillWidth: true; Layout.preferredHeight: 20; spacing: 4
                            Text { text: "⌕"; font.pixelSize: 12; color: textDim }
                            TextField {
                                id: filterField
                                Layout.fillWidth: true; Layout.preferredHeight: 18
                                placeholderText: "filter pid/name/user/tag..."
                                font.family: "monospace"; font.pixelSize: 9
                                background: Rectangle {
                                    color: surfaceBg; radius: 3
                                    border.color: filterField.activeFocus ? accentColor : borderCol; border.width: 1
                                }
                                color: textMain; placeholderTextColor: textMuted; padding: 4
                                onTextChanged: procFilter = text
                            }
                        }
                        Rectangle {
                            Layout.fillWidth: true; Layout.preferredHeight: 16; Layout.topMargin: 4
                            color: surfaceBg; radius: 3
                            RowLayout {
                                anchors.fill: parent; anchors.leftMargin: 6; anchors.rightMargin: 8; spacing: 2
                                SortableHeader { col: "pid"; label: "PID"; prefWidth: 34 }
                                SortableHeader { col: "name"; label: "Name"; prefWidth: 64 }
                                Text { text: "St"; font.family: "monospace"; font.pixelSize: 8; color: textDim; Layout.preferredWidth: 14 }
                                Text { text: "Cmd"; font.family: "monospace"; font.pixelSize: 8; color: textDim; Layout.fillWidth: true }
                                SortableHeader { col: "io"; label: "IO"; prefWidth: 40 }
                                SortableHeader { col: "mem"; label: "Mem"; prefWidth: 32 }
                                SortableHeader { col: "cpu"; label: "CPU"; prefWidth: 48 }
                            }
                        }
                        ListView {
                            id: procListView
                            Layout.fillWidth: true; Layout.fillHeight: true; Layout.topMargin: 2
                            clip: true; model: procModel; boundsBehavior: Flickable.StopAtBounds; spacing: 1
                            // Freeze list updates for the whole table while pointer is over it
                            HoverHandler {
                                onHoveredChanged: root.procListHovered = hovered
                            }
                            // Visual cue that list is held
                            opacity: root.procListFrozen && !root.effectivelyPaused ? 0.98 : 1.0
                            delegate: Column {
                                id: procCol
                                width: ListView.view.width
                                required property int index
                                required property var pid; required property string name
                                required property string cmd; required property var threads
                                required property string user; required property string mem
                                required property real cpu; required property string cpus_allowed
                                required property string state; required property var nice
                                required property real io_r; required property real io_w
                                required property var ppid; required property string full_cmd
                                required property string tag
                                required property bool pinned
                                property bool hovered: false
                                property bool expanded: expandedPid === pid

                                Rectangle {
                                    width: parent.width; height: 15; radius: 2
                                    color: hovered ? Qt.rgba(accentColor.r, accentColor.g, accentColor.b, 0.18)
                                                   : (index % 2 === 0 ? "transparent" : surfaceBg)
                                    border.color: hovered ? Qt.rgba(accentColor.r, accentColor.g, accentColor.b, 0.35) : "transparent"
                                    border.width: hovered ? 1 : 0
                                    MouseArea {
                                        anchors.fill: parent; hoverEnabled: true
                                        onEntered: {
                                            procCol.hovered = true
                                            root.procListHovered = true
                                        }
                                        onExited: {
                                            procCol.hovered = false
                                            // HoverHandler on ListView will clear when leaving the list
                                        }
                                        onClicked: expandedPid = (expandedPid === pid ? -1 : pid)
                                    }
                                    RowLayout {
                                        anchors.fill: parent; anchors.leftMargin: 6; anchors.rightMargin: 4; spacing: 2
                                        Text { text: ""+pid; font.family: "monospace"; font.pixelSize: 8; color: textDim; Layout.preferredWidth: 34 }
                                        Text {
                                            text: name; font.family: "monospace"; font.pixelSize: 8
                                            Layout.preferredWidth: 64; elide: Text.ElideRight; font.weight: Font.Medium
                                            color: cpu > 50 ? red : cpu > 20 ? orange : cpu > 5 ? yellow : green
                                        }
                                        Text { text: state; font.family: "monospace"; font.pixelSize: 8; color: textMuted; Layout.preferredWidth: 14 }
                                        Text {
                                            text: (tag ? "[" + tag + "] " : "") + cmd
                                            font.family: "monospace"; font.pixelSize: 8; color: textDim
                                            Layout.fillWidth: true; elide: Text.ElideRight
                                        }
                                        Text {
                                            text: (io_r + io_w) > 0 ? fmtRateShort(io_r + io_w) : "–"
                                            font.family: "monospace"; font.pixelSize: 8; color: textMuted; Layout.preferredWidth: 40
                                        }
                                        Text { text: mem; font.family: "monospace"; font.pixelSize: 8; color: textDim; Layout.preferredWidth: 32; horizontalAlignment: Text.AlignRight }
                                        RowLayout {
                                            Layout.preferredWidth: 48; spacing: 2
                                            UsageBar { Layout.preferredWidth: 20; Layout.preferredHeight: 4; value: Math.min(cpu, 100); barColor: usageCol(cpu) }
                                            Text { text: cpu.toFixed(1); font.family: "monospace"; font.pixelSize: 8; color: usageCol(cpu) }
                                        }
                                        Text {
                                            text: "×"; font.pixelSize: 11; font.bold: true; color: red
                                            Layout.preferredWidth: 14; Layout.preferredHeight: 14
                                            visible: hovered
                                            horizontalAlignment: Text.AlignHCenter
                                            MouseArea {
                                                anchors.fill: parent
                                                z: 10
                                                cursorShape: Qt.PointingHandCursor
                                                // Stop row MouseArea from eating the click
                                                preventStealing: true
                                                onClicked: function(mouse) {
                                                    mouse.accepted = true
                                                    root.confirmKill(pid, name, false)
                                                }
                                            }
                                        }
                                    }
                                }
                                Rectangle {
                                    width: parent.width; visible: expanded
                                    height: expCol.implicitHeight + 8
                                    color: Qt.rgba(magenta.r, magenta.g, magenta.b, 0.06)
                                    ColumnLayout {
                                        id: expCol
                                        anchors { left: parent.left; right: parent.right; top: parent.top; margins: 6 }
                                        spacing: 2
                                        Text {
                                            text: full_cmd || cmd
                                            font.family: "monospace"; font.pixelSize: 8; color: textMain
                                            wrapMode: Text.WrapAnywhere; Layout.fillWidth: true
                                        }
                                        Text {
                                            text: "ppid " + ppid + "  nice " + nice + "  thr " + threads
                                                  + "  user " + user
                                                  + (cpus_allowed ? "  cores " + cpus_allowed : "")
                                                  + (tag ? "  " + tag : "")
                                            font.family: "monospace"; font.pixelSize: 8; color: textDim
                                            Layout.fillWidth: true; wrapMode: Text.WordWrap
                                        }
                                        Text {
                                            text: "io ▼" + fmtRate(io_r) + " ▲" + fmtRate(io_w)
                                            font.family: "monospace"; font.pixelSize: 8; color: textMuted
                                        }
                                        RowLayout {
                                            spacing: 10
                                            Text {
                                                text: "SIGTERM"; font.family: "monospace"; font.pixelSize: 8; color: orange
                                                MouseArea {
                                                    anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                    preventStealing: true
                                                    onClicked: function(mouse) {
                                                        mouse.accepted = true
                                                        root.confirmKill(pid, name, false)
                                                    }
                                                }
                                            }
                                            Text {
                                                text: "SIGKILL"; font.family: "monospace"; font.pixelSize: 8; color: red
                                                MouseArea {
                                                    anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                    preventStealing: true
                                                    onClicked: function(mouse) {
                                                        mouse.accepted = true
                                                        root.confirmKill(pid, name, true)
                                                    }
                                                }
                                            }
                                            Text {
                                                text: pinned ? "unpin" : "pin"
                                                font.family: "monospace"; font.pixelSize: 8; color: yellow
                                                MouseArea {
                                                    anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                    preventStealing: true
                                                    onClicked: function(mouse) {
                                                        mouse.accepted = true
                                                        root.togglePin(pid)
                                                    }
                                                }
                                            }
                                            Text {
                                                text: "sysmon"
                                                font.family: "monospace"; font.pixelSize: 8; color: cyan
                                                MouseArea {
                                                    anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                    preventStealing: true
                                                    onClicked: function(mouse) {
                                                        mouse.accepted = true
                                                        root.openSystemMonitor()
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        Component {
            id: sidebarLayout
            ColumnLayout {
                spacing: 6
                Section {
                    Layout.fillWidth: true; Layout.preferredHeight: 140
                    title: "cpu"; titleColor: orange; accentBar: orange
                    subtitle: dispCpu.toFixed(0) + "%" + (cpuPowerAvail ? "  " + cpuPowerW.toFixed(0) + "W" : "")
                    content: ColumnLayout {
                        anchors.fill: parent; spacing: 4
                        SparkLine { Layout.fillWidth: true; Layout.preferredHeight: 40; history: cpuHist; lineColor: orange; maxVal: 100; peakVal: cpuPeak; generation: histGeneration; samplePeriod: refreshRate; slotCount: hLen; liveValue: dispCpu; frozen: effectivelyPaused }
                        Text { text: cpuModelName; font.family: "monospace"; font.pixelSize: 9; color: textDim; elide: Text.ElideRight; Layout.fillWidth: true }
                        Text { text: "load " + loadAvg; font.family: "monospace"; font.pixelSize: 8; color: textMuted }
                    }
                }
                Section {
                    Layout.fillWidth: true; Layout.preferredHeight: 100; visible: showGpu
                    title: "gpu"; titleColor: magenta; accentBar: magenta
                    content: ColumnLayout {
                        anchors.fill: parent; spacing: 3
                        Repeater {
                            model: gpuModel
                            ColumnLayout {
                                required property string gname; required property real gusage
                                required property real gtemp; required property real gpower
                                Text { text: gname; font.family: "monospace"; font.pixelSize: 8; color: magenta; elide: Text.ElideRight; Layout.fillWidth: true }
                                UsageBar { Layout.fillWidth: true; value: gusage }
                                Text { text: gusage + "%  " + tempDisplay(gtemp) + "  " + gpower + "W"; font.family: "monospace"; font.pixelSize: 8; color: textDim }
                            }
                        }
                    }
                }
                Section {
                    Layout.fillWidth: true; Layout.preferredHeight: 90
                    title: "mem"; titleColor: yellow; accentBar: yellow
                    subtitle: dispMemTotal > 0 ? memPctLive.toFixed(0) + "%" : ""
                    content: ColumnLayout {
                        anchors.fill: parent
                        SparkLine { Layout.fillWidth: true; Layout.preferredHeight: 32; history: memHist; lineColor: yellow; maxVal: 100; generation: histGeneration; samplePeriod: refreshRate; slotCount: hLen; liveValue: memPctLive; frozen: effectivelyPaused }
                        Text { text: fmtBytes(dispMemUsed) + " / " + fmtBytes(dispMemTotal); font.family: "monospace"; font.pixelSize: 9; color: textDim }
                    }
                }
                Section {
                    Layout.fillWidth: true; Layout.fillHeight: true; visible: showProcesses
                    title: "proc"; titleColor: magenta; accentBar: magenta
                    content: ListView {
                        anchors.fill: parent; clip: true; model: procModel; spacing: 2
                        delegate: RowLayout {
                            width: ListView.view.width
                            required property string name; required property real cpu; required property string mem; required property var pid
                            Text { text: name; font.family: "monospace"; font.pixelSize: 8; color: usageCol(cpu); Layout.fillWidth: true; elide: Text.ElideRight }
                            Text { text: cpu.toFixed(0) + "%"; font.family: "monospace"; font.pixelSize: 8; color: textDim }
                            Text { text: mem; font.family: "monospace"; font.pixelSize: 8; color: textMuted }
                        }
                    }
                }
            }
        }
    }

    compactRepresentation: Item {
        Layout.minimumWidth: 60
        Layout.preferredWidth: compactRow.implicitWidth + 12
        RowLayout {
            id: compactRow
            anchors.centerIn: parent; spacing: 4
            Rectangle {
                width: 4; height: 4; radius: 2
                color: (alertList && alertList.length > 0) ? red : usageCol(dispCpu)
            }
            Text {
                text: dispCpu.toFixed(0) + "%"
                font.family: "monospace"; font.pixelSize: 10; font.weight: Font.Bold
                color: usageCol(dispCpu)
            }
            Rectangle { width: 1; height: 10; color: borderCol; visible: showGpu }
            Text {
                visible: showGpu
                text: gpuModel.count > 0 && gpuModel.get(0).gtemp > 0 ? tempDisplay(gpuModel.get(0).gtemp) : ""
                font.family: "monospace"; font.pixelSize: 10
                color: gpuModel.count > 0 ? tempCol(gpuModel.get(0).gtemp) : textDim
            }
            Rectangle { width: 1; height: 10; color: borderCol }
            Text {
                text: memPctLive > 0 || dispMemTotal > 0 ? memPctLive.toFixed(0) + "%" : ""
                font.family: "monospace"; font.pixelSize: 10; color: yellow
            }
            Text {
                visible: cpuPowerAvail
                text: cpuPowerW.toFixed(0) + "W"
                font.family: "monospace"; font.pixelSize: 9; color: textDim
            }
        }
        MouseArea { anchors.fill: parent; onClicked: root.expanded = !root.expanded }
    }
}
