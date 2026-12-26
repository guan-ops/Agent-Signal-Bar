import QtQuick
import QtQuick.Layouts
import QtQuick.Window
import AgentSignal

// The main settings window (DebugWindowView): sidebar and one page per tab.
Window {
    id: win
    property string page: "activity"
    readonly property var tabs: {
        const list = [
            { id: "activity", icon: "activity", label: Theme.t("运行", "Activity") },
            { id: "usage", icon: "chart", label: Theme.t("用量", "Usage") },
            { id: "light", icon: "bulb", label: Theme.t("灯效", "Effects") },
            { id: "connections", icon: "link", label: Theme.t("连接", "Connect") },
            { id: "general", icon: "gear", label: Theme.t("通用", "General") }
        ]
        if (App.prefs.showDebugSettings) list.push({ id: "debug", icon: "debug", label: Theme.t("调试", "Debug") })
        return list
    }

    title: "Agent Signal Bar"
    width: 720
    height: 700
    minimumWidth: 640
    minimumHeight: 520
    color: Theme.windowBg

    function open(pageId) {
        const wasShowingUsage = win.visible && page === "usage" && visibility !== Window.Minimized
        if (pageId && pageId.length > 0) page = pageId
        // show() leaves a minimized window minimized.
        if (visibility === Window.Minimized) showNormal()
        else show()
        if (wasShowingUsage && page === "usage") App.checkLocalUsage()
        if (!(win.flags & Qt.WindowDoesNotAcceptFocus)) {
            raise()
            requestActivate()
        }
    }
    readonly property bool showingUsage: visible && visibility !== Window.Minimized && page === "usage"
    onShowingUsageChanged: if (showingUsage) App.checkLocalUsage()
    onVisibleChanged: if (visible) App.applyWindowFrame(win)
    // The theme preference and, while it follows the system, a Windows light/dark switch:
    // the title bar's dark mode is set through DWM, so it needs a new call.
    Connections {
        target: App
        function onThemeChanged() { if (win.visible) App.applyWindowFrame(win) }
    }

    Shortcut {
        sequence: "Ctrl+W"
        onActivated: win.close()
    }

    Rectangle {
        anchors.fill: parent
        color: Theme.windowBg
    }

    // No header row (macOS puts the logo and the name in its title bar): on Windows the native
    // title bar already shows the app icon and "Agent Signal Bar" at its left, as Windows 11
    // apps do. The space goes to the pages.
    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        RowLayout {
            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: 0

            // Sidebar.
            Rectangle {
                Layout.preferredWidth: 164
                Layout.fillHeight: true
                color: Theme.sidebarBg
                ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: 10
                    // 9, not 16: the first item's label then sits on the first page title's
                    // baseline (pages start their content 18 px down), within 1 px for both
                    // Segoe UI Variable and Microsoft YaHei UI.
                    anchors.topMargin: 9
                    spacing: 2
                    Repeater {
                        model: win.tabs
                        SidebarItem {
                            required property var modelData
                            icon: modelData.icon
                            label: modelData.label
                            selected: win.page === modelData.id
                            onClicked: win.page = modelData.id
                        }
                    }
                    Item { Layout.fillHeight: true }
                    SidebarItem {
                        icon: "info"
                        label: Theme.t("关于", "About")
                        selected: win.page === "about"
                        onClicked: win.page = "about"
                    }
                }
                Rectangle { anchors.right: parent.right; width: 1; height: parent.height; color: Theme.separator }
            }

            // Content.
            Rectangle {
                Layout.fillWidth: true
                Layout.fillHeight: true
                color: Theme.contentBg
                Loader {
                    anchors.fill: parent
                    source: {
                        switch (win.page) {
                        case "usage": return "UsagePage.qml"
                        case "light": return "LightPage.qml"
                        case "connections": return "ConnectionsPage.qml"
                        case "general": return "GeneralPage.qml"
                        case "debug": return "DebugPage.qml"
                        case "about": return "AboutPage.qml"
                        default: return "ActivityPage.qml"
                        }
                    }
                }
            }
        }
    }
}
