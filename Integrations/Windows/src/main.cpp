// Agent Signal Bar for Windows: Qt 6 tray app. Same layering as CodexBar's
// Integrations/Linux desktop: a C++ controller plus QML windows.
//
//   --capture <dir>    render every surface and tray icon variant to PNGs (demo data), then quit
//   --settings <file>  use this INI file instead of the per-user settings
//   --signal <name>    demo mode: show this signal (working, permission, done, ...) instead of
//                      following Codex activity
//   --probe <seconds>  print what the Codex monitor sees (roots, lamp, sessions), no windows
//   --codex-dir <dir>  use this Codex data directory (replaying its recent history) for the
//                      app, --probe or --capture; with --capture the screenshots show live data
//   --claude-dir <dir> Claude Code config folder for the hook installer (development builds
//                      outside Windows change Claude settings only with this)
//
// The state lives in status.json (SignalStateFile::defaultPath), shared with agent-signal.exe,
// which Claude Code hooks run.
//
// Without --capture or --signal the lamp follows the Codex rollout files under
// <prefs codexDataDir | CODEX_HOME | %USERPROFILE%\.codex>\sessions.
#include "AppController.h"
#include "ActivityText.h"
#include "PresenceMonitor.h"
#include "SignalRuntime.h"
#include "SignalStateFile.h"
#include "TrayIconRenderer.h"
#include "UsageScanner.h"
#include "ClaudeUiMonitor.h"

#include <QApplication>
#include <QCommandLineParser>
#include <QCryptographicHash>
#include <QCursor>
#include <QDateTime>
#include <QDir>
#include <QFileInfo>
#include <QLocalServer>
#include <QLocalSocket>
#include <QLockFile>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTextStream>
#include <QThread>
#include <algorithm>
#include <cstdio>
#include <memory>

#ifdef Q_OS_WIN
#include <windows.h>
#endif
#include <QPainter>
#include <QQmlApplicationEngine>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QSystemTrayIcon>

namespace {

TrayIconSpec currentSpec(const AppController &app) {
    TrayIconSpec spec;
    spec.signal = app.signalName();
    spec.tick = app.tick();
    spec.style = app.prefs()->value("statusStyle").toString();
    spec.layout = app.prefs()->value("statusLayout").toString();
    spec.lightTaskbar = TrayIconRenderer::taskbarUsesLightTheme();
    spec.customization = app.effectCustomization();
    return spec;
}

// One sheet with every style × layout × state at 16/24/32 px, for review on any OS.
bool writeTraySheet(const QString &dir) {
    const QStringList states = {"idle", "thinking", "working", "done", "attention", "permission", "blocked", "stale", "paused"};
    const QList<QPair<QString, QString>> variants = {
        {"trafficLight", "horizontal"}, {"trafficLight", "vertical"}, {"macOS", "horizontal"},
        {"macOS", "vertical"}, {"singleLamp", "horizontal"}};
    const int cell = 40;
    for (bool light : {false, true}) {
        QImage sheet(cell * states.size(), cell * variants.size() * 3, QImage::Format_ARGB32_Premultiplied);
        sheet.fill(light ? QColor(243, 243, 243) : QColor(32, 32, 32));
        QPainter p(&sheet);
        int row = 0;
        for (const auto &variant : variants) {
            for (int size : {16, 24, 32}) {
                for (int col = 0; col < states.size(); ++col) {
                    TrayIconSpec spec;
                    spec.signal = states[col];
                    spec.tick = 2;
                    spec.style = variant.first;
                    spec.layout = variant.second;
                    spec.lightTaskbar = light;
                    const QImage icon = TrayIconRenderer::render(spec, size);
                    p.drawImage(col * cell + (cell - size) / 2, row * cell + (cell - size) / 2, icon);
                }
                ++row;
            }
        }
        p.end();
        if (!sheet.save(dir + (light ? "/tray-sheet-light.png" : "/tray-sheet-dark.png"))) return false;
    }
    return true;
}

// --probe: run the live Codex pipeline without any window and print what it sees, so the
// data directory can be checked from a terminal (also on Windows, where the GUI app
// attaches to the calling console).
int runProbe(QApplication &app, int seconds, const QString &dataDir, const QString &claudeDir) {
#ifdef Q_OS_WIN
    // A GUI-subsystem exe has no console of its own; borrow the caller's (use `start /wait`),
    // unless stdout is already redirected to a file or pipe.
    const HANDLE redirected = GetStdHandle(STD_OUTPUT_HANDLE);
    const bool hasStdout = redirected && redirected != INVALID_HANDLE_VALUE && GetFileType(redirected) != FILE_TYPE_UNKNOWN;
    if (!hasStdout && AttachConsole(ATTACH_PARENT_PROCESS)) {
        std::freopen("CONOUT$", "w", stdout);
        SetConsoleOutputCP(CP_UTF8);
    }
#endif
    QTextStream out(stdout);
    const QList<asb::codex::Root> roots = dataDir.isEmpty()
        ? asb::codex::activityRoots(QDir::homePath(), qEnvironmentVariable("CODEX_HOME"), dataDir)
        : asb::codex::rootsForDirectory(QDir::homePath(), dataDir);
    out << "Codex home: "
        << QDir::toNativeSeparators(asb::codex::primaryCodexHome(QDir::homePath(), qEnvironmentVariable("CODEX_HOME"), dataDir))
        << "\n";
    for (const auto &root : roots) out << "  root: " << QDir::toNativeSeparators(root.path) << "\n";
    // Work on a copy of status.json, so the probe never writes the app's state; Claude Code
    // hook sessions already in it still show.
    const QString realState = asb::SignalStateFile::defaultPath();
    out << "State file: " << QDir::toNativeSeparators(realState) << (QFileInfo::exists(realState) ? "" : " (not created yet)")
        << "\n";
    QStringList apps;
    for (const asb::SessionStatus &s : asb::presence::detect(asb::presence::runningProcesses(), 0)) apps.append(s.agent);
    out << "Apps running: " << (apps.isEmpty() ? QStringLiteral("none detected") : apps.join(", ")) << "\n";
    out.flush();
    // Local token usage over 30 days, priced from the bundled tables and the cached models.dev copy.
    {
        QStringList codexRoots;
        for (const auto &root : roots) codexRoots.append(root.path);
        codexRoots.append(asb::codex::primaryCodexHome(QDir::homePath(), qEnvironmentVariable("CODEX_HOME"), dataDir)
                          + "/archived_sessions");
        QFile cached(QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation) + "/AgentSignalBar/Cache/models-dev.json");
        std::optional<asb::usage::ModelsDevCatalog> catalog;
        if (cached.open(QIODevice::ReadOnly)) catalog = asb::usage::ModelsDevCatalog::fromJson(cached.readAll());
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        const auto summarize = [&](const char *name, const asb::usage::Report &report) {
            qint64 month = 0, today = 0;
            double cost = 0;
            bool partial = false, priced = false;
            bool incomplete = report.incompleteTail || report.readFailed || report.excludedSessions > 0;
            const QString todayKey = QDateTime::fromMSecsSinceEpoch(now).date().toString("yyyy-MM-dd");
            for (const asb::usage::Day &day : report.days) {
                month += day.totalTokens;
                if (day.key == todayKey) today = day.totalTokens;
                cost += day.cost.value_or(0);
                priced = priced || day.cost.has_value();
                partial = partial || day.partial;
                incomplete = incomplete || day.incomplete > 0;
            }
            out << "Usage " << name << ": " << report.files << " files, " << report.sessions.size() << " sessions, ";
            if (incomplete && month == 0) {
                out << "usage unavailable";
            } else {
                out << "today ";
                if (incomplete && today == 0) out << "unavailable";
                else out << today << " tokens";
                out << ", 30 days " << month << " tokens, ";
                if (month > 0 && !priced) out << "cost unavailable";
                else out << (partial || incomplete ? ">= " : "") << "USD " << QString::number(cost, 'f', 2);
            }
            if (incomplete) out << ", incomplete usage";
            if (report.readFailed && !report.incompleteTail) out << ", read failed";
            if (report.excludedSessions > 0) out << ", " << report.excludedSessions << " conflicting sessions left out";
            out << "\n";
            QMap<QString, QPair<qint64, bool>> models; // tokens, priced
            for (const asb::usage::Day &day : report.days) {
                for (auto it = day.models.cbegin(); it != day.models.cend(); ++it) {
                    if (it->totalTokens == 0 && it->incomplete > 0) continue;
                    auto &entry = models[it.key()];
                    entry.first += it->totalTokens;
                    entry.second = entry.second || it->cost.has_value();
                }
            }
            for (auto it = models.cbegin(); it != models.cend(); ++it)
                out << "  model " << it.key() << ": " << it->first << " tokens" << (it->second ? "" : " (no price)") << "\n";
            out.flush();
        };
        summarize("Codex", asb::usage::CodexScanner(codexRoots).scan(now, 30, catalog ? &*catalog : nullptr));
        summarize("Claude", asb::usage::ClaudeScanner(asb::usage::ClaudeScanner::defaultRoots(
                                QDir::homePath(), claudeDir.isEmpty() ? qEnvironmentVariable("CLAUDE_CONFIG_DIR") : claudeDir,
                                qEnvironmentVariable("APPDATA")))
                                .scan(now, 30, catalog ? &*catalog : nullptr));
        out << "Prices: bundled tables" << (catalog ? " + cached models.dev" : " only (models.dev not cached yet)") << "\n";
    }
    // The optional Claude desktop reply-state check (UI Automation, read-only).
    out << "Claude desktop reply state: " << asb::claudeui::stateKey(asb::claudeui::observe()) << "\n";
    out.flush();
    QTemporaryDir scratch;
    const QString probeState = scratch.path() + "/status.json";
    QFile::copy(realState, probeState);
    out << "Probe copy: " << QDir::toNativeSeparators(probeState) << "\n";
    out.flush();

    SignalRuntime runtime(probeState);
    const bool zh = false;
    QString last;
    QObject::connect(&runtime, &SignalRuntime::changed, &app, [&] {
        if (!runtime.hasPolled()) return;
        const auto &health = runtime.connection();
        QString report;
        QTextStream line(&report);
        line << "existing roots " << health.existingRoots << ", recent files " << health.recentFiles;
        if (!health.unreadable.isEmpty()) line << ", unreadable: " << health.unreadable.join(", ");
        line << "\n";
        // Size, modification age and bytes consumed per file: shows whether appends are seen
        // and whether the file system's modification time keeps up while Codex writes.
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        for (const asb::codex::TrackedFile &f : runtime.trackedFiles())
            line << "  file " << QFileInfo(f.path).fileName() << " size " << f.size << " read " << f.consumed
                 << " modified " << (now - f.modifiedMs) / 1000 << "s ago\n";
        line << "lamp: " << runtime.display().aggregate << "\n";
        for (const asb::SessionStatus &s : runtime.visibleSessions())
            line << "  session " << asb::text::sessionTitle(s, zh) << " | " << asb::text::sessionSubtitle(s, zh) << " | "
                 << QDateTime::fromMSecsSinceEpoch(s.updatedAt).toString("HH:mm:ss") << "\n";
        if (report == last) return;
        last = report;
        out << QDateTime::currentDateTime().toString("HH:mm:ss") << " " << report;
        out.flush();
    });
    runtime.start(roots, false, /*replayRecentHistory=*/true); // show work already in progress
    QTimer::singleShot(seconds * 1000, &app, &QCoreApplication::quit);
    return app.exec();
}

// One running app per user session: autostart plus a manual launch would otherwise show two
// tray icons and two floating lamps, and both would poll Codex into the same status.json.
QString instanceName() {
    // Per user: named pipes on Windows are visible to every session on the machine.
    const QByteArray user = QCryptographicHash::hash(QDir::homePath().toUtf8(), QCryptographicHash::Sha256).toHex().left(16);
    return QStringLiteral("AgentSignalBar-") + QString::fromLatin1(user);
}

// True when no other instance holds the guard. The guard lives until the process exits.
bool claimInstance(const QString &name) {
#ifdef Q_OS_WIN
    const std::wstring mutexName = (QStringLiteral("Local\\") + name).toStdWString();
    if (!CreateMutexW(nullptr, FALSE, mutexName.c_str())) return true; // cannot tell; do not block startup
    return GetLastError() != ERROR_ALREADY_EXISTS;
#else
    static QLockFile lock(QDir::tempPath() + '/' + name + ".lock");
    return lock.tryLock(0);
#endif
}

// Asks the running instance to show its settings window; it may still be starting up.
void notifyRunningInstance(const QString &name) {
#ifdef Q_OS_WIN
    // This launch came from the user and may take the foreground; pass that on, or Windows
    // refuses the running instance's activation and only flashes its taskbar button.
    AllowSetForegroundWindow(ASFW_ANY);
#endif
    QLocalSocket socket;
    for (int attempt = 0; attempt < 10; ++attempt) {
        socket.connectToServer(name);
        if (socket.waitForConnected(200)) {
            socket.write("settings\n");
            socket.waitForBytesWritten(500);
            socket.disconnectFromServer();
            return;
        }
        QThread::msleep(200);
    }
}

} // namespace

int main(int argc, char *argv[]) {
    QQuickWindow::setDefaultAlphaBuffer(true); // translucent popups and Mica-backed settings
    QApplication app(argc, argv);
    QApplication::setApplicationName("Agent Signal Bar");
    QApplication::setOrganizationName("AgentSignalBar");
    QApplication::setQuitOnLastWindowClosed(false);
    QQuickStyle::setStyle("Basic");

    QCommandLineParser parser;
    parser.addHelpOption();
    QCommandLineOption captureOption("capture", "Render all surfaces to PNG files in <dir> and quit.", "dir");
    QCommandLineOption settingsOption("settings", "Settings INI file.", "file");
    QCommandLineOption signalOption("signal", "Initial demo signal.", "name", "working");
    QCommandLineOption probeOption("probe", "Print what the Codex monitor sees for <seconds>, then quit.", "seconds");
    QCommandLineOption codexDirOption("codex-dir", "Codex data directory (default: settings, CODEX_HOME or ~/.codex).", "dir");
    QCommandLineOption claudeDirOption("claude-dir", "Claude Code config folder for usage and hooks (default: CLAUDE_CONFIG_DIR or ~/.claude).", "dir");
    parser.addOptions({captureOption, settingsOption, signalOption, probeOption, codexDirOption, claudeDirOption});
    parser.process(app);
    if (parser.isSet(probeOption)) return runProbe(app, std::max(1, parser.value(probeOption).toInt()),
                                                  parser.value(codexDirOption), parser.value(claudeDirOption));

    const QString captureDir = parser.value(captureOption);
    QString settingsFile = parser.value(settingsOption);
    if (!captureDir.isEmpty()) {
        if (!QDir().mkpath(captureDir)) return 1;
        // Capture runs never read or write the user's real settings.
        if (settingsFile.isEmpty()) {
            settingsFile = captureDir + "/capture-settings.ini";
            QFile::remove(settingsFile);
        }
        if (!writeTraySheet(captureDir)) {
            qCritical("Could not save the tray icon sheets");
            return 1;
        }
    }

    // Capture, demo (--signal) and separate-settings runs may run beside the real app.
    std::unique_ptr<QLocalServer> instanceServer;
    if (captureDir.isEmpty() && !parser.isSet(signalOption) && !parser.isSet(settingsOption)) {
        const QString name = instanceName();
        if (!claimInstance(name)) {
            notifyRunningInstance(name);
            return 0;
        }
#ifdef Q_OS_WIN
        // The installer (installer/AgentSignalBar.iss, CheckForMutexes) waits for this to go away
        // before it replaces or removes files.
        CreateMutexW(nullptr, FALSE, L"AgentSignalBarRunning");
#endif
        instanceServer = std::make_unique<QLocalServer>();
        instanceServer->setSocketOptions(QLocalServer::UserAccessOption);
        QLocalServer::removeServer(name); // a crashed instance can leave its socket file (not on Windows)
        instanceServer->listen(name);
    }

    // --codex-dir makes even a capture run live, against that (fixture) directory only.
    const QString codexDir = parser.value(codexDirOption);
    const bool live = !codexDir.isEmpty() || (captureDir.isEmpty() && !parser.isSet(signalOption));
    AppController controller(settingsFile, captureDir, live, codexDir, parser.value(claudeDirOption));
    controller.setDemoSignal(parser.value(signalOption));
    qmlRegisterSingletonInstance("AgentSignal", 1, 0, "App", &controller);

    QSystemTrayIcon tray;
    TrayIconSpec lastSpec;
    const auto refreshTray = [&] {
        if (!captureDir.isEmpty()) return;
        const TrayIconSpec spec = currentSpec(controller);
        if (!(spec == lastSpec) || tray.icon().isNull()) {
            lastSpec = spec;
            tray.setIcon(TrayIconRenderer::icon(spec));
        }
        tray.setToolTip("Agent Signal Bar · " + controller.displayStateTitle());
        tray.setVisible(controller.prefs()->value("statusBarEnabled").toBool());
        controller.setTrayGeometry(tray.geometry());
    };
    QObject::connect(&controller, &AppController::tickChanged, &tray, refreshTray);
    QObject::connect(&controller, &AppController::signalNameChanged, &tray, refreshTray);
    QObject::connect(controller.prefs(), &QQmlPropertyMap::valueChanged, &tray, refreshTray);
    QObject::connect(&tray, &QSystemTrayIcon::activated, &controller, [&](QSystemTrayIcon::ActivationReason reason) {
        controller.setTrayActivation(tray.geometry(), QCursor::pos());
        if (reason == QSystemTrayIcon::Trigger) {
            if (controller.prefs()->value("menuMode").toString() == "simple") controller.showSystemMenu();
            else controller.showPanel();
        } else if (reason == QSystemTrayIcon::Context) {
            controller.showSystemMenu();
        } else if (reason == QSystemTrayIcon::DoubleClick) {
            controller.openSettings();
        }
    });
    QObject::connect(&controller, &AppController::notificationRequested, &tray,
                     [&](const QString &title, const QString &body) {
                         if (tray.isVisible()) tray.showMessage(title, body, QSystemTrayIcon::Information, 10000);
                     });
    QObject::connect(&tray, &QSystemTrayIcon::messageClicked, &controller, &AppController::showUpdate);
    if (captureDir.isEmpty()) refreshTray();
    if (instanceServer) {
        QObject::connect(instanceServer.get(), &QLocalServer::newConnection, &controller, [&] {
            while (QLocalSocket *socket = instanceServer->nextPendingConnection()) {
                QObject::connect(socket, &QLocalSocket::disconnected, socket, &QObject::deleteLater);
                controller.openSettings(); // another launch: show that the app is already running
            }
        });
    }

    QQmlApplicationEngine engine;
    QObject::connect(&engine, &QQmlApplicationEngine::objectCreationFailed, &app, [] { QCoreApplication::exit(1); },
                     Qt::QueuedConnection);
    engine.load(QUrl("qrc:/qml/Main.qml"));
#ifdef Q_OS_WIN
    if (!captureDir.isEmpty()) {
        STARTUPINFOW startup{};
        GetStartupInfoW(&startup);
        if ((startup.dwFlags & STARTF_USESHOWWINDOW) && startup.wShowWindow == SW_HIDE) {
            // A hidden launcher suppresses the first native show. Keep the
            // capture surfaces transparent and non-interactive while Qt renders.
            for (QWindow *window : QGuiApplication::allWindows()) {
                window->setFlag(Qt::WindowDoesNotAcceptFocus);
                window->setFlag(Qt::WindowTransparentForInput);
                window->setFlag(Qt::Tool);
                window->setOpacity(0);
            }
        }
    }
#endif
    return app.exec();
}
