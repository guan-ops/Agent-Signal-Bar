import QtQuick
import QtQuick.Layouts
import AgentSignal
import "DemoData.js" as Demo

// 运行 / Activity: current state, which agent drives the light, sessions, recent events.
SettingsPage {
    // activitySessionRows: the running sessions, or the open desktop apps while nothing runs.
    readonly property var runningRows: App.paused ? [] : (App.liveData ? App.sessions : Demo.sessions(Theme.t))
    readonly property var sessionRows: runningRows.length > 0 || App.paused ? runningRows : App.presenceSessions
    readonly property var eventRows: App.liveData ? App.events : Demo.events(Theme.t)
    readonly property string updatedTime: App.liveData ? (App.codexConnection.lastActivity || "") : "16:05"

    // Current state card, titled like the sections below it.
    AsbSection {
        title: Theme.t("当前状态", "Status")
        RowLayout {
            Layout.fillWidth: true
            spacing: Theme.m
            // ActivitySignalLampView (macOS): one dot that follows the light, on the same tick and
            // effect curves as the tray icon and the floating light (breathing, flashing, cycling).
            Item {
                id: statusLamp
                Layout.alignment: Qt.AlignTop
                Layout.topMargin: 3
                implicitWidth: 12
                implicitHeight: 12
                readonly property bool paused: App.displayState === "paused"
                readonly property string fallbackLamp: {
                    switch (App.displayState) {
                    case "needs_review":
                    case "stale": return "yellow"
                    case "permission":
                    case "blocked": return "red"
                    default: return "green"
                    }
                }
                // The lit lamp (a traffic cycle moves through all three); while all are dark the
                // dot is too, so the state's own lamp is only a placeholder colour.
                readonly property string lampName: {
                    const lit = App.dominantLamp(App.signalName, App.tick)
                    return lit.length > 0 ? lit : fallbackLamp
                }
                readonly property real intensity: paused ? 0.38 : App.lampIntensity(lampName, App.signalName, App.tick, false)
                readonly property real lampScale: paused ? 1 : App.lampScale(lampName, App.signalName, App.tick, false, "trafficLight")
                readonly property color lampColor: paused ? Theme.secondary : Theme.lampBody(lampName)

                // Glow (the macOS shadow at 35 % of the intensity).
                Rectangle {
                    visible: !statusLamp.paused && statusLamp.intensity > 0
                    anchors.centerIn: parent
                    width: parent.width * statusLamp.lampScale + 6
                    height: width
                    radius: width / 2
                    color: Qt.rgba(statusLamp.lampColor.r, statusLamp.lampColor.g, statusLamp.lampColor.b, statusLamp.intensity * 0.22)
                }
                Rectangle {
                    anchors.centerIn: parent
                    width: parent.width * statusLamp.lampScale
                    height: width
                    radius: width / 2
                    color: statusLamp.lampColor
                    opacity: statusLamp.intensity
                }
            }
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 3
                AsbText { text: Theme.stateTitle(App.displayState); strong: true; Layout.fillWidth: true }
                AsbText { text: Theme.stateSummary(App.displayState); caption: true; secondary: true; wrapMode: Text.WordWrap; Layout.fillWidth: true }
                AsbText {
                    visible: updatedTime.length > 0
                    text: Theme.t("更新 ", "Updated ") + updatedTime
                    caption: true
                    color: Theme.tertiary
                }
            }
            ColumnLayout {
                Layout.alignment: Qt.AlignTop
                spacing: 3
                RowLayout {
                    Layout.alignment: Qt.AlignRight
                    spacing: 4
                    Icon { name: "live"; size: 13; color: Theme.secondary }
                    AsbText {
                        text: App.paused ? Theme.t("监控已暂停", "Paused") : Theme.t("实时监控", "Live")
                        caption: true
                        strong: true
                        secondary: true
                    }
                }
                AsbText {
                    Layout.alignment: Qt.AlignRight
                    text: Theme.sessionCountText(runningRows.length)
                    caption: true
                    color: Theme.tertiary
                }
            }
        }
    }

    AsbSection {
        title: Theme.t("灯效 Agent", "Light Agent")
        AsbRow {
            title: Theme.t("跟随", "Follow")
            // Which agent the lamp shows right now, once there is live data.
            subtitle: App.lightFollowingText.length > 0 ? App.lightFollowingText
                : Theme.t("灯效跟随最活跃的 Agent", "The light follows the most active agent")
            Dropdown {
                key: "lightAgentMode"
                pickerWidth: 150
                // Each Codex source, not the whole Codex group: on macOS "Codex" is only the
                // heading over its sources. Xcode does not run on Windows.
                options: [
                    { value: "following", label: Theme.t("自动", "Automatic") },
                    { value: "codexDesktop", label: Theme.t("Codex 桌面版", "Codex Desktop") },
                    { value: "codexCLI", label: Theme.t("Codex 终端", "Codex CLI") },
                    { value: "codexVSCode", label: "Codex VS Code" },
                    { value: "codexIDEA", label: "Codex IDEA" },
                    { value: "claude", label: "Claude" },
                    { value: "localScript", label: Theme.t("本地脚本", "Local Script") }
                ]
            }
        }
        AsbRow {
            title: Theme.t("空闲时显示其他 Agent", "Show Others While Idle")
            subtitle: Theme.t("已选 Agent 没在工作时，灯效暂时显示正在工作的其他 Agent", "When the selected agent is idle, the light shows another working agent")
            PrefSwitch { key: "showOtherAgentsWhenIdle" }
        }
        AsbText {
            visible: text.length > 0
            text: App.lightAgentHint
            caption: true
            color: Theme.toneForeground("caution")
            wrapMode: Text.WordWrap
            Layout.fillWidth: true
        }
    }

    AsbSection {
        title: Theme.t("正在运行", "Running")
        Repeater {
            model: sessionRows
            RowLayout {
                required property var modelData
                Layout.fillWidth: true
                spacing: 10
                Rectangle {
                    Layout.alignment: Qt.AlignTop
                    Layout.topMargin: 5
                    width: 7
                    height: 7
                    radius: 3.5
                    color: Theme.toneLamp(Theme.toneForState(modelData.state))
                }
                ColumnLayout {
                    spacing: 2
                    Layout.fillWidth: true
                    RowLayout {
                        Layout.fillWidth: true
                        AsbText { text: modelData.agent; strong: true; textFormat: Text.PlainText }
                        StatusPill { text: modelData.pill; tone: Theme.toneForState(modelData.state) }
                        Item { Layout.fillWidth: true }
                        AsbText { text: modelData.time; caption: true; color: Theme.tertiary }
                    }
                    AsbText { text: modelData.detail; caption: true; secondary: true; textFormat: Text.PlainText; Layout.fillWidth: true }
                }
            }
        }
        ColumnLayout {
            visible: sessionRows.length === 0
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            spacing: 2
            AsbText {
                text: Theme.t("当前没有正在工作的 Agent", "No agent is working")
                secondary: true
                wrapMode: Text.Wrap
                Layout.fillWidth: true
                Layout.minimumWidth: 0
            }
            AsbText {
                text: Theme.t("空闲时不会点亮状态栏和悬浮信号灯。", "Idle agents do not light the tray or the floating signal.")
                caption: true
                color: Theme.tertiary
                wrapMode: Text.Wrap
                Layout.fillWidth: true
                Layout.minimumWidth: 0
            }
        }
    }

    AsbSection {
        title: Theme.t("最近事件", "Recent Events")
        Repeater {
            model: eventRows
            RowLayout {
                required property var modelData
                Layout.fillWidth: true
                spacing: 10
                Rectangle {
                    Layout.alignment: Qt.AlignTop
                    Layout.topMargin: 5
                    width: 7
                    height: 7
                    radius: 3.5
                    color: Theme.toneLamp(Theme.toneForState(modelData.state))
                }
                ColumnLayout {
                    spacing: 2
                    Layout.fillWidth: true
                    AsbText { text: modelData.title; strong: true; textFormat: Text.PlainText; Layout.fillWidth: true }
                    AsbText { text: modelData.detail; caption: true; secondary: true; textFormat: Text.PlainText; Layout.fillWidth: true }
                }
                AsbText { text: modelData.time; caption: true; color: Theme.tertiary; Layout.alignment: Qt.AlignTop }
            }
        }
    }
}
