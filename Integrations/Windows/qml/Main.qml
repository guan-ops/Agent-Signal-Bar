import QtQuick
import AgentSignal

// Owns every window and routes tray / menu requests to them. With --capture it renders
// each surface to PNG (dark and light, Chinese and English) and quits.
QtObject {
    id: root

    property SettingsWindow settings: SettingsWindow {}
    property TrayPanel panel: TrayPanel {}
    property SystemMenu systemMenu: SystemMenu {}
    property UpdateWindow updateWindow: UpdateWindow {}
    property FloatingSignal floating: FloatingSignal {
        visible: App.captureDir.length === 0 && App.prefs.floatingEnabled
    }

    property Connections router: Connections {
        target: App
        function onSettingsRequested(page) { root.settings.open(page) }
        function onUpdateWindowRequested() { root.updateWindow.present(false) }
        function onUpdatePermissionRequested() { root.updateWindow.present(true) }
        // A click on the icon while a popup is open closes it: by the time the click arrives the
        // taskbar took focus and the popup already hid itself, so do not open it again.
        function onPanelRequested() {
            root.systemMenu.hide()
            if (root.panel.visible) root.panel.hide()
            else if (!root.panel.justAutoHidden()) root.panel.present()
        }
        function onSystemMenuRequested() {
            root.panel.hide()
            if (root.systemMenu.visible) root.systemMenu.hide()
            else if (!root.systemMenu.justAutoHidden()) root.systemMenu.present()
        }
    }

    Component.onCompleted: {
        if (App.captureDir.length > 0) {
            pending = captureSteps()
            captureTimer.start()
        }
        else if (!App.prefs.statusBarEnabled) settings.open("")
    }

    // ---- Capture mode -------------------------------------------------------------
    // Keep each surface exposed for the whole series. In particular, never
    // resize a D3D11 floating window in the same step as hiding it.
    function captureSteps() {
        const steps = []
        const variants = [
            { lang: "zh-Hans", theme: "dark", tag: "zh-CN-dark" },
            { lang: "en", theme: "dark", tag: "en-dark" },
            { lang: "zh-Hans", theme: "light", tag: "zh-CN-light" },
            { lang: "ja", theme: "light", tag: "ja-light" }
        ]
        function style(variant) {
            App.prefs.language = variant.lang
            App.prefs.theme = variant.theme
        }
        function shot(win, name, prepare) {
            steps.push(prepare, () => save(win, name))
        }
        steps.push(() => { App.prefs.showDebugSettings = true })
        for (const variant of variants) {
            for (const page of ["activity", "usage", "light", "connections", "general", "debug", "about"]) {
                shot(settings, "settings-" + page + "-" + variant.tag, () => {
                    style(variant)
                    settings.open(page)
                })
            }
        }
        steps.push(() => settings.hide())
        for (const variant of variants) {
            shot(panel, "panel-card-" + variant.tag, () => { style(variant); panel.present() })
        }
        steps.push(() => panel.hide())
        for (const variant of variants) {
            shot(systemMenu, "panel-system-menu-" + variant.tag, () => { style(variant); systemMenu.present() })
        }
        steps.push(() => systemMenu.hide())
        for (const variant of [variants[0], { lang: "en", theme: "light", tag: "en-light" }]) {
            shot(updateWindow, "update-permission-" + variant.tag, () => {
                style(variant)
                updateWindow.present(true)
            })
            for (const stage of ["available", "downloading", "ready"]) {
                shot(updateWindow, "update-" + stage + "-" + variant.tag, () => {
                    App.setDemoUpdate(stage)
                    updateWindow.present(false)
                })
            }
        }
        steps.push(() => { updateWindow.hide(); App.setDemoUpdate("") })
        for (const variant of variants) {
            shot(floating, "floating-" + variant.tag, () => {
                style(variant)
                App.prefs.floatingLayout = "vertical"
                floating.show()
            })
            shot(floating, "floating-horizontal-" + variant.tag, () => { App.prefs.floatingLayout = "horizontal" })
        }
        steps.push(() => {
            style(variants[0])
            App.prefs.floatingLayout = "vertical"
            App.setDemoSignal("permission")
        })
        for (let i = 0; i < 4; ++i) steps.push(() => save(floating, "floating-permission-" + App.tick))
        shot(floating.popoverWindow, "floating-popover-zh-CN-dark", () => floating.popoverWindow.toggle())
        steps.push(() => Qt.quit())
        return steps
    }

    function failCapture(name) {
        pending = []
        captureTimer.stop()
        deadline.stop()
        console.error("Unable to capture", name)
        Qt.exit(1)
    }

    // grabToImage completes on a later frame. Never change page or language
    // until the callback has written this exact frame.
    function save(win, name) {
        if (!App.captureExposed(win)) {
            // A Windows launcher can suppress the first show. Re-expose the
            // same page once, retaining the launcher's hidden presentation.
            if (retrying) { failCapture(name); return }
            retrying = true
            win.hide()
            win.show()
            pending.unshift(() => save(win, name))
            return
        }
        retrying = false
        deadline.frame = name
        deadline.start()
        const ok = win.contentItem.grabToImage(result => {
            if (!deadline.running) return
            deadline.stop()
            if (!result.saveToFile(App.captureDir + "/" + name + ".png")) {
                failCapture(name)
                return
            }
            captureTimer.restart()
        })
        if (!ok) failCapture(name)
    }

    property var pending: []
    property bool retrying: false
    property Timer deadline: Timer {
        property string frame
        interval: 10000
        onTriggered: root.failCapture(frame)
    }
    property Timer captureTimer: Timer {
        interval: 700
        onTriggered: {
            const step = root.pending.shift()
            step()
            if (!root.deadline.running && root.pending.length) restart()
        }
    }
}
