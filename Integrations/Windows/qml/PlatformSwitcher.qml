import QtQuick
import QtQuick.Layouts
import AgentSignal

// Codex | Claude switch with the refresh button, at the top of both tray panels.
RowLayout {
    Layout.fillWidth: true
    spacing: 6
    Segmented {
        key: "usagePlatform"
        Layout.fillWidth: true
        segmentWidth: (width - 4) / 2
        options: [{ value: "codex", label: "Codex" }, { value: "claude", label: "Claude" }]
    }
    AsbButton {
        readonly property string provider: App.prefs.usagePlatform === "claude" ? "claude" : "codex"
        readonly property var usage: App.usage[provider]
        readonly property var quota: App.quota[provider]
        icon: "refresh"
        implicitWidth: 28
        enabled: App.liveData && !App.paused && !!usage && !usage.scanning && (!quota || !quota.fetching)
        Accessible.role: Accessible.Button
        Accessible.name: Theme.t("刷新用量", "Refresh usage")
        Accessible.onPressAction: if (enabled) clicked()
        onClicked: {
            App.refreshUsage()
            App.refreshQuota(provider)
        }
    }
}
