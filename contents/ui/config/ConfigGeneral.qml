import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.kcmutils as KCM

KCM.SimpleKCM {
    id: root

    property alias cfg_useFahrenheit: fahrenheitCheck.checked
    property alias cfg_showGpu: showGpuCheck.checked
    property alias cfg_showIgpu: showIgpuCheck.checked
    property alias cfg_showNetwork: showNetworkCheck.checked
    property alias cfg_showDisks: showDisksCheck.checked
    property alias cfg_showProcesses: showProcessesCheck.checked
    property alias cfg_showTemps: showTempsCheck.checked
    property alias cfg_showAlerts: showAlertsCheck.checked
    property alias cfg_showBattery: showBatteryCheck.checked
    property alias cfg_showFans: showFansCheck.checked
    property alias cfg_showBtrfs: showBtrfsCheck.checked
    property alias cfg_showNetTalkers: showNetTalkersCheck.checked
    property alias cfg_showLoadSpark: showLoadSparkCheck.checked
    property alias cfg_showGpuSparks: showGpuSparksCheck.checked
    property alias cfg_showSpikes: showSpikesCheck.checked
    property alias cfg_pauseOnHover: pauseOnHoverCheck.checked
    property alias cfg_denseMode: denseModeCheck.checked
    property alias cfg_refreshRate: refreshSpin.value
    property alias cfg_procLimit: procLimitSpin.value
    property alias cfg_alertCpu: alertCpuSpin.value
    property alias cfg_alertGpuTemp: alertGpuSpin.value
    property alias cfg_alertMem: alertMemSpin.value
    property alias cfg_alertDisk: alertDiskSpin.value
    property alias cfg_alertNotify: alertNotifyCheck.checked
    property alias cfg_useDaemonHistory: historyCheck.checked
    property alias cfg_hideMounts: hideMountsField.text
    property alias cfg_showMounts: showMountsField.text
    property alias cfg_hideIfaces: hideIfacesField.text
    property alias cfg_showIfaces: showIfacesField.text

    property string cfg_layoutMode
    property string cfg_themeMode
    property bool _combosReady: false

    function syncCombosFromCfg() {
        var li = layoutCombo.indexOfValue(cfg_layoutMode || "full")
        layoutCombo.currentIndex = li >= 0 ? li : 0
        var ti = themeCombo.indexOfValue(cfg_themeMode || "tokyo")
        themeCombo.currentIndex = ti >= 0 ? ti : 0
    }

    Component.onCompleted: {
        syncCombosFromCfg()
        Qt.callLater(function () { root._combosReady = true })
    }

    Kirigami.FormLayout {
        wideMode: true

        Kirigami.Separator { Kirigami.FormData.isSection: true; Kirigami.FormData.label: i18n("Appearance") }

        CheckBox {
            id: fahrenheitCheck
            Kirigami.FormData.label: i18n("Temperature:")
            text: i18n("Use Fahrenheit")
        }
        ComboBox {
            id: layoutCombo
            Kirigami.FormData.label: i18n("Layout:")
            textRole: "text"; valueRole: "value"
            model: [
                { text: i18n("Full (btop grid)"), value: "full" },
                { text: i18n("Compact"), value: "compact" },
                { text: i18n("Sidebar (vertical)"), value: "sidebar" }
            ]
            onActivated: if (root._combosReady) cfg_layoutMode = currentValue
        }
        ComboBox {
            id: themeCombo
            Kirigami.FormData.label: i18n("Theme:")
            textRole: "text"; valueRole: "value"
            model: [
                { text: i18n("Tokyo Night accents"), value: "tokyo" },
                { text: i18n("Follow Plasma theme"), value: "plasma" },
                { text: i18n("Classic btop"), value: "classic" },
                { text: i18n("High contrast"), value: "contrast" }
            ]
            onActivated: if (root._combosReady) cfg_themeMode = currentValue
        }
        CheckBox { id: denseModeCheck; text: i18n("Dense mode (tighter spacing)") }
        CheckBox { id: pauseOnHoverCheck; text: i18n("Pause updates while hovering widget") }

        Kirigami.Separator { Kirigami.FormData.isSection: true; Kirigami.FormData.label: i18n("Panels") }

        CheckBox { id: showGpuCheck; Kirigami.FormData.label: i18n("Show:"); text: i18n("GPU") }
        CheckBox { id: showIgpuCheck; text: i18n("Integrated GPU"); enabled: showGpuCheck.checked }
        CheckBox { id: showGpuSparksCheck; text: i18n("GPU sparklines"); enabled: showGpuCheck.checked }
        CheckBox { id: showNetworkCheck; text: i18n("Network") }
        CheckBox { id: showDisksCheck; text: i18n("Disks") }
        CheckBox { id: showProcessesCheck; text: i18n("Processes") }
        CheckBox { id: showTempsCheck; text: i18n("Temps strip") }
        CheckBox { id: showAlertsCheck; text: i18n("Alert banner") }
        CheckBox { id: showBatteryCheck; text: i18n("Battery / UPS") }
        CheckBox { id: showFansCheck; text: i18n("Fans") }
        CheckBox { id: showBtrfsCheck; text: i18n("Btrfs summary") }
        CheckBox { id: showNetTalkersCheck; text: i18n("Top network talkers") }
        CheckBox { id: showLoadSparkCheck; text: i18n("Load sparkline") }
        CheckBox { id: showSpikesCheck; text: i18n("Session spike peaks") }
        CheckBox { id: historyCheck; text: i18n("Restore sparkline history from daemon") }

        Kirigami.Separator { Kirigami.FormData.isSection: true; Kirigami.FormData.label: i18n("Filters") }

        TextField {
            id: showIfacesField
            Kirigami.FormData.label: i18n("Only interfaces:")
            placeholderText: i18n("e.g. wlan0,tailscale0 (empty = all)")
        }
        TextField {
            id: hideIfacesField
            Kirigami.FormData.label: i18n("Hide interfaces:")
            placeholderText: i18n("comma-separated")
        }
        TextField {
            id: showMountsField
            Kirigami.FormData.label: i18n("Only mounts:")
            placeholderText: i18n("e.g. /,/home (empty = default set)")
        }
        TextField {
            id: hideMountsField
            Kirigami.FormData.label: i18n("Hide mounts:")
            placeholderText: i18n("e.g. /boot")
        }

        Kirigami.Separator { Kirigami.FormData.isSection: true; Kirigami.FormData.label: i18n("Timing & processes") }

        SpinBox {
            id: refreshSpin
            Kirigami.FormData.label: i18n("UI refresh (ms):")
            from: 250; to: 2000; stepSize: 50; editable: true
        }
        SpinBox {
            id: procLimitSpin
            Kirigami.FormData.label: i18n("Process rows:")
            from: 5; to: 80; stepSize: 1; editable: true
        }

        Kirigami.Separator { Kirigami.FormData.isSection: true; Kirigami.FormData.label: i18n("Alerts") }

        SpinBox { id: alertCpuSpin; Kirigami.FormData.label: i18n("CPU % ≥"); from: 50; to: 100; stepSize: 5 }
        SpinBox { id: alertGpuSpin; Kirigami.FormData.label: i18n("GPU °C ≥"); from: 50; to: 110; stepSize: 5 }
        SpinBox { id: alertMemSpin; Kirigami.FormData.label: i18n("Memory % ≥"); from: 50; to: 100; stepSize: 5 }
        SpinBox { id: alertDiskSpin; Kirigami.FormData.label: i18n("Disk % ≥"); from: 50; to: 100; stepSize: 5 }
        CheckBox { id: alertNotifyCheck; text: i18n("Desktop notifications (rate-limited)") }
    }
}
