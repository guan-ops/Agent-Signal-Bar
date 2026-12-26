// Codex data layer: the parser and the store replay tests/golden/codex_golden.jsonl
// (generated from the Swift sources); the monitor and display rules are checked against
// hand-written scenarios in temporary directories. Nothing here reads the real ~/.codex.
#include "../src/ActivityDisplay.h"
#include "../src/ActivityText.h"
#include "../src/ClaudeHookInstaller.h"
#include "../src/CodexActivityMonitor.h"
#include "../src/CodexSessionParser.h"
#include "../src/HookAdapters.h"
#include "../src/SignalStateFile.h"
#include "../src/SignalStore.h"
#include "../src/SoundFile.h"
#include "../src/LightScope.h"
#include "../src/PresenceMonitor.h"
#include "../src/SignalModel.h"
#include "../src/CliPath.h"
#include "../src/UsagePricing.h"
#include "../src/UsageScanner.h"
#include "../src/I18n.h"
#include "../src/ClaudeUiMonitor.h"
#include "../src/CodexAccounts.h"
#include "../src/QuotaFetcher.h"
#include "../src/Secrets.h"
#include "../src/Ed25519.h"
#include "../src/Appcast.h"
#include "../src/UpdateService.h"
#include "../src/QuotaService.h"
#include "../src/UsageService.h"

#include <QLockFile>
#include <QBuffer>
#include <QCryptographicHash>
#include <QOperatingSystemVersion>
#include <QSemaphore>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTextStream>

#include <QDateTime>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QTemporaryDir>
#include <QtTest>
#include <atomic>
#include <cstdint>
#include <thread>
#ifdef Q_OS_WIN
#include <windows.h>
#endif

using namespace asb;

namespace {

QList<QJsonObject> goldenRows(const QString &kind) {
    QFile file(QStringLiteral(CODEX_GOLDEN_PATH));
    if (!file.open(QIODevice::ReadOnly)) qFatal("cannot open %s", CODEX_GOLDEN_PATH);
    QList<QJsonObject> rows;
    for (const QByteArray &line : file.readAll().split('\n')) {
        if (line.isEmpty()) continue;
        const QJsonObject row = QJsonDocument::fromJson(line).object();
        if (row.value("kind").toString() == kind) rows.append(row);
    }
    return rows;
}

QList<QByteArray> fixtureLines() {
    QFile file(QStringLiteral(CODEX_LINES_PATH));
    if (!file.open(QIODevice::ReadOnly)) qFatal("cannot open %s", CODEX_LINES_PATH);
    QList<QByteArray> lines;
    for (const QByteArray &line : file.readAll().split('\n')) {
        if (!line.isEmpty()) lines.append(line);
    }
    return lines;
}

QJsonValue orNull(const std::optional<QString> &value) { return value ? QJsonValue(*value) : QJsonValue(); }

QString iso(qint64 ms) { return QDateTime::fromMSecsSinceEpoch(ms, QTimeZone::UTC).toString(Qt::ISODateWithMs); }

QByteArray line(qint64 ms, const QString &type, const QString &payload) {
    return QStringLiteral(R"({"timestamp":"%1","type":"%2","payload":%3})").arg(iso(ms), type, payload).toUtf8() + '\n';
}

void append(const QString &path, const QByteArray &data) {
    QFile f(path);
    QVERIFY(f.open(QIODevice::Append));
    f.write(data);
}

const QString kRolloutName = QStringLiteral("rollout-2026-03-01T10-00-00-0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b.jsonl");
const QString kRolloutID = QStringLiteral("0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b");

codex::ActivityMonitor monitorFor(const QString &sessionsDir) {
    codex::ActivityMonitor::Options options;
    options.fullScanIntervalMs = 0; // rescan on every poll so new files show up at once
    return codex::ActivityMonitor({{sessionsDir, QString()}}, options);
}

SessionStatus session(const QString &id, const QString &signal, qint64 updatedAt, const QString &agent,
                      const QString &event) {
    return SessionStatus{id, signal, updatedAt, agent, event};
}

QJsonObject readJson(const QString &path) {
    QFile f(path);
    if (!f.open(QIODevice::ReadOnly)) return {};
    return QJsonDocument::fromJson(f.readAll()).object();
}

void writeText(const QString &path, const QByteArray &data) {
    QFile f(path);
    QVERIFY(f.open(QIODevice::WriteOnly | QIODevice::Truncate));
    f.write(data);
}

int ownedCommands(const QJsonObject &settings) {
    int count = 0;
    const QJsonObject hooks = settings.value("hooks").toObject();
    for (const QString &event : hooks.keys()) {
        for (const QJsonValue &block : hooks.value(event).toArray()) {
            for (const QJsonValue &item : block.toObject().value("hooks").toArray()) {
                if (item.toObject().value("command").toString().contains("agent-signal")) ++count;
            }
        }
    }
    return count;
}

// Local time on a November 2026 day, as a UTC ISO timestamp (the form agents log).
QString isoAt(int day, int hour, int minute = 0) {
    return QDateTime(QDate(2026, 11, day), QTime(hour, minute)).toUTC().toString(Qt::ISODateWithMs);
}

QByteArray jsonLine(const QJsonObject &object) { return QJsonDocument(object).toJson(QJsonDocument::Compact) + '\n'; }

QByteArray codexLine(const QString &type, const QString &timestamp, const QJsonObject &payload) {
    return jsonLine({{"timestamp", timestamp}, {"type", type}, {"payload", payload}});
}

QJsonObject codexUsage(qint64 input, qint64 cached, qint64 output) {
    return {{"input_tokens", input}, {"cached_input_tokens", cached}, {"output_tokens", output},
            {"total_tokens", input + output}};
}

QByteArray tokenCount(const QString &timestamp, const QJsonObject &total, const QJsonObject &last) {
    QJsonObject info;
    if (!total.isEmpty()) info.insert("total_token_usage", total);
    if (!last.isEmpty()) info.insert("last_token_usage", last);
    return codexLine("event_msg", timestamp, {{"type", "token_count"}, {"info", info}});
}

void writeFile(const QString &path, const QByteArray &data) {
    QDir().mkpath(QFileInfo(path).absolutePath());
    QFile f(path);
    QVERIFY(f.open(QIODevice::WriteOnly | QIODevice::Truncate));
    f.write(data);
}

const usage::Day *findDay(const usage::Report &report, int day) {
    const QString key = QDate(2026, 11, day).toString("yyyy-MM-dd");
    for (const usage::Day &d : report.days) {
        if (d.key == key) return &d;
    }
    return nullptr;
}

} // namespace

class CodexTest : public QObject {
    Q_OBJECT
private slots:
    void parserMatchesSwiftGolden() {
        const QList<QByteArray> lines = fixtureLines();
        int checked = 0;
        for (const QJsonObject &row : goldenRows("activity")) {
            const QByteArray &input = lines.at(row.value("line").toInt());
            const auto a = codex::activity(input, "default-session", row.value("defaultAgent").toString());
            const QJsonValue expected = row.value("result");
            if (expected.isNull()) {
                QVERIFY2(!a, input.constData());
            } else {
                QVERIFY2(a.has_value(), input.constData());
                const QJsonObject e = expected.toObject();
                QCOMPARE(a->signal, e.value("signal").toString());
                QCOMPARE(a->sessionID, e.value("sessionID").toString());
                QCOMPARE(a->agent, e.value("agent").toString());
                QCOMPARE(a->event, e.value("event").toString());
                const QJsonValue ts = e.value("timestamp");
                QVERIFY2(ts.isNull() == !a->timestampMs.has_value(), input.constData());
                if (!ts.isNull()) QCOMPARE(*a->timestampMs, qint64(ts.toDouble()));
            }
            ++checked;
        }
        for (const QJsonObject &row : goldenRows("meta")) {
            const QByteArray &input = lines.at(row.value("line").toInt());
            QCOMPARE(orNull(codex::agentNameFromSessionMeta(input)), row.value("agent"));
            QCOMPARE(orNull(codex::sessionIDFromSessionMeta(input)), row.value("sessionID"));
            QCOMPARE(orNull(codex::forkedFromSessionIDFromSessionMeta(input)), row.value("forkedFrom"));
            ++checked;
        }
        QVERIFY(checked > 150);
    }

    void storeMatchesSwiftGolden() {
        const qint64 base = 1'800'000'000'000;
        QString scenario;
        SignalStore store;
        int checked = 0;
        for (const QJsonObject &row : goldenRows("store")) {
            if (row.value("scenario").toString() != scenario) {
                scenario = row.value("scenario").toString();
                store = SignalStore();
            }
            const QJsonObject input = row.value("input").toObject();
            const QString signal = input.value("signal").toString();
            const SignalSnapshot snapshot = signal.isEmpty()
                ? store.readSnapshot(base)
                : store.applySessionSignal(signal, input.value("session").toString(), input.value("agent").toString(),
                                           input.value("event").toString(), base + input.value("offset").toInt() * 1000, base);
            const QString where = scenario + " step " + QString::number(row.value("step").toInt());
            QVERIFY2(snapshot.aggregate == row.value("aggregate").toString(),
                     qPrintable(where + ": aggregate " + snapshot.aggregate));
            const QJsonArray sessions = row.value("sessions").toArray();
            QVERIFY2(snapshot.sessions.size() == sessions.size(), qPrintable(where + ": session count"));
            for (int i = 0; i < sessions.size(); ++i) {
                const QJsonObject e = sessions[i].toObject();
                QCOMPARE(snapshot.sessions[i].sessionID, e.value("id").toString());
                QCOMPARE(snapshot.sessions[i].signal, e.value("signal").toString());
                QCOMPARE(snapshot.sessions[i].lastEvent, e.value("event").toString());
                QCOMPARE((snapshot.sessions[i].updatedAt - base) / 1000, qint64(e.value("offset").toInt()));
            }
            const QJsonArray events = row.value("events").toArray();
            QVERIFY2(snapshot.recentEvents.size() == events.size(), qPrintable(where + ": event count"));
            for (int i = 0; i < events.size(); ++i) {
                const QJsonObject e = events[i].toObject();
                QCOMPARE(snapshot.recentEvents[i].sessionID, e.value("session").toString());
                QCOMPARE(snapshot.recentEvents[i].signal, e.value("signal").toString());
                QCOMPARE(snapshot.recentEvents[i].event, e.value("event").toString());
                QCOMPARE((snapshot.recentEvents[i].updatedAt - base) / 1000, qint64(e.value("offset").toInt()));
            }
            ++checked;
        }
        QVERIFY(checked > 30);
    }

    void rootsFollowSelectionThenEnvironment() {
        // Native absolute paths, so this holds on Windows too.
        QTemporaryDir tmp;
        const QString home = tmp.path() + "/home";
        const QString data = tmp.path() + "/data";
        QCOMPARE(codex::primaryCodexHome(home, "", ""), QDir::cleanPath(home + "/.codex"));
        QCOMPARE(codex::primaryCodexHome(home, " " + data + " ", ""), QDir::cleanPath(data));
        QCOMPARE(codex::primaryCodexHome(home, data, "~/picked"), QDir::cleanPath(home + "/picked"));
        QCOMPARE(codex::primaryCodexHome(home, data, "  "), QDir::cleanPath(data));
        QCOMPARE(codex::activityRoots(home, "", "").first().path, QDir::cleanPath(home + "/.codex/sessions"));
        QCOMPARE(codex::rootsForDirectory(home, data).size(), 1);
#ifdef Q_OS_WIN
        QCOMPARE(codex::primaryCodexHome(home, "", "C:\\Codex Data"), QString("C:/Codex Data"));
        QCOMPARE(codex::primaryCodexHome(home, "", "~\\.codex-alt"), QDir::cleanPath(home + "/.codex-alt"));
        QCOMPARE(codex::primaryCodexHome(home, "", "\\\\wsl.localhost\\Ubuntu\\home\\u\\.codex"),
                 QString("//wsl.localhost/Ubuntu/home/u/.codex"));
#endif
    }

    // A user-picked directory (and app start) replays recent history: a pending permission is
    // reported, while work that its session already completed is not.
    void monitorReplaysRecentHistoryWhenAsked() {
        QTemporaryDir dir;
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        // Session a runs in the terminal; b in the desktop app. (Two desktop sessions share one
        // display source, where b's later completion would also hide a's request, as on macOS.)
        append(dir.path() + "/rollout-2026-03-01T10-00-00-0199a1b2-0000-7000-8000-00000000000a.jsonl",
               QByteArray(R"({"type":"session_meta","payload":{"id":"0199a1b2-0000-7000-8000-00000000000a","source":"exec"}})") + '\n'
                   + line(now - 50000, "event_msg", R"({"type":"task_started"})")
                   + line(now - 20000, "response_item",
                          R"({"type":"function_call","name":"shell","arguments":{"sandbox_permissions":"require_escalated"}})"));
        append(dir.path() + "/rollout-2026-03-01T10-00-00-0199a1b2-0000-7000-8000-00000000000b.jsonl",
               line(now - 40000, "event_msg", R"({"type":"task_started"})")
                   + line(now - 30000, "response_item", R"({"type":"function_call","name":"apply_patch"})")
                   + line(now - 5000, "event_msg", R"({"type":"task_complete"})"));
        codex::ActivityMonitor::Options options;
        options.replaysInitialHistory = true;
        codex::ActivityMonitor monitor({{dir.path(), QString()}}, options);
        const codex::PollResult result = monitor.poll(now);

        QStringList seen;
        for (const codex::Activity &a : result.activities) seen << a.sessionID.right(1) + ':' + a.signal;
        QCOMPARE(seen, (QStringList{"a:thinking", "a:permission_request", "b:done"}));

        SignalStore store;
        for (const codex::Activity &a : result.activities)
            store.applySessionSignal(a.signal, a.sessionID, a.agent, a.event, *a.timestampMs, now);
        QCOMPARE(display::displaySnapshot(store.readSnapshot(now), now).aggregate, QString("permission"));
        QCOMPARE(monitor.poll(now).activities.size(), 0); // replayed once only
    }

    void initialTailPreservesEventExactlyOnLineBoundary() {
        QTemporaryDir dir;
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        const auto row = line(now - 1000, "event_msg", R"({"type":"task_started"})");
        append(dir.filePath(kRolloutName), QByteArray("{}\n") + row);
        codex::ActivityMonitor::Options options;
        options.replaysInitialHistory = true;
        options.maxInitialTailBytes = row.size();
        codex::ActivityMonitor monitor({{dir.path(), QString()}}, options);
        const auto result = monitor.poll(now);
        QCOMPARE(result.activities.size(), 1);
        QCOMPARE(result.activities.first().signal, QString("thinking"));
    }

    void monitorPrimesThenTailsAppends() {
        QTemporaryDir dir;
        const QString day = dir.path() + "/2026/03/01";
        QVERIFY(QDir().mkpath(day));
        const QString path = day + '/' + kRolloutName;
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        append(path, R"({"type":"session_meta","payload":{"id":")" + kRolloutID.toUtf8()
                         + R"(","source":"vscode","originator":"codex_vscode"}})" + '\n');
        append(path, line(now - 5000, "event_msg", R"({"type":"task_started"})"));

        auto monitor = monitorFor(dir.path());
        codex::PollResult first = monitor.poll(now);
        QCOMPARE(first.activities.size(), 0); // existing history is not replayed
        QCOMPARE(first.connection.recentFiles, 1);
        QCOMPARE(first.connection.existingRoots, 1);

        append(path, line(now - 1000, "response_item", R"({"type":"function_call","name":"shell","arguments":"{}"})"));
        append(path, R"({"timestamp":")" + iso(now).toUtf8() + R"(","type":"response_item","payload":{"type":"reas)");
        codex::PollResult second = monitor.poll(now);
        QCOMPARE(second.activities.size(), 1); // the partial line waits for its newline
        QCOMPARE(second.activities[0].event, QString("DesktopToolCall:shell"));
        QCOMPARE(second.activities[0].agent, QString("codex-vscode"));
        QCOMPARE(second.activities[0].sessionID, "codex-vscode:" + kRolloutID);

        append(path, R"(oning"}})" "\n");
        codex::PollResult third = monitor.poll(now);
        QCOMPARE(third.activities.size(), 1);
        QCOMPARE(third.activities[0].signal, QString("thinking"));
        QCOMPARE(monitor.poll(now).activities.size(), 0);
    }

    void monitorDrainsBusyFilesWithoutReplayingBeforeStartup() {
        QTemporaryDir dir;
        const auto now = QDateTime::currentMSecsSinceEpoch();
        const auto permission = line(now, "response_item", R"({"type":"function_call","name":"shell","arguments":{"sandbox_permissions":"require_escalated"}})");
        const QString waiting = dir.filePath("rollout-waiting.jsonl");
        writeFile(waiting, codexLine("session_meta", iso(now), {{"id","waiting"},{"source","exec"}}) + permission);
        for (int i = 0; i < 8; ++i) {
            QTest::qSleep(3);
            writeFile(dir.filePath("rollout-" + QString::number(i) + ".jsonl"), line(now, "event_msg", R"({"type":"task_started"})"));
        }
        codex::ActivityMonitor::Options options;
        options.replaysInitialHistory = true;
        codex::ActivityMonitor replay({{dir.path(), {}}}, options);
        QCOMPARE(replay.poll(now).connection.recentFiles, 8);
        const auto deferred = replay.poll(now + 1000);
        QVERIFY(std::any_of(deferred.activities.cbegin(), deferred.activities.cend(), [](const auto &a) { return a.signal == "permission_request"; }));

        auto live = monitorFor(dir.path());
        QVERIFY(live.poll(now).activities.isEmpty());
        append(waiting, line(now + 100, "event_msg", R"({"type":"task_started"})"));
        const auto next = live.poll(now + 1000);
        QCOMPARE(next.activities.size(), 1);
        QCOMPARE(next.activities.first().signal, QString("thinking"));
    }

    void monitorReadsNewFilesAndRewrites() {
        QTemporaryDir dir;
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        auto monitor = monitorFor(dir.path());
        QCOMPARE(monitor.poll(now).activities.size(), 0);

        // A file that appears after priming is read from its start (within the lookback).
        const QString path = dir.path() + '/' + kRolloutName;
        append(path, line(now - 3000, "event_msg", R"({"type":"task_started"})"));
        codex::PollResult created = monitor.poll(now);
        QCOMPARE(created.activities.size(), 1);
        QCOMPARE(created.activities[0].sessionID, "codex-desktop:" + kRolloutID); // from the file name

        // Rewritten in place (shorter): state is reset and the tail is read again.
        QFile f(path);
        QVERIFY(f.open(QIODevice::WriteOnly | QIODevice::Truncate));
        f.write(line(now - 1000, "event_msg", R"({"type":"agent_message","phase":"x"})"));
        f.close();
        codex::PollResult rewritten = monitor.poll(now);
        QCOMPARE(rewritten.activities.size(), 1);
        QCOMPARE(rewritten.activities[0].event, QString("DesktopMessage"));
    }

    void monitorSkipsStaleFilesAndCompletionReplays() {
        QTemporaryDir dir;
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        auto monitor = monitorFor(dir.path());
        monitor.poll(now);

        const QString old = dir.path() + "/rollout-old.jsonl";
        append(old, line(now - 40 * 60 * 1000, "event_msg", R"({"type":"task_started"})"));
        QFile oldFile(old);
        QVERIFY(oldFile.open(QIODevice::ReadWrite));
        QVERIFY(oldFile.setFileTime(QDateTime::fromMSecsSinceEpoch(now - 40 * 60 * 1000), QFileDevice::FileModificationTime));
        oldFile.close();
        QCOMPARE(monitor.poll(now).activities.size(), 0); // older than the 30 min lookback

        const QString path = dir.path() + '/' + kRolloutName;
        append(path, line(now - 4000, "event_msg", R"({"type":"task_complete"})")
                         + line(now - 3000, "event_msg", R"({"type":"agent_message","phase":"x"})")
                         + line(now - 60000, "event_msg", R"({"type":"task_complete"})"));
        codex::PollResult result = monitor.poll(now);
        // The message after the completion is a replay; the 60 s old "done" is past 15 s.
        QCOMPARE(result.activities.size(), 1);
        QCOMPARE(result.activities[0].signal, QString("done"));

        append(path, line(now - 1000, "event_msg", R"({"type":"task_started"})"));
        QCOMPARE(monitor.poll(now).activities.size(), 1); // a new turn is accepted
    }

    // A killed turn must not keep the lamp green: active sessions leave the display after
    // 5 minutes (45 s for passive events) even though the store keeps them for 30 minutes.
    void displayDropsAbandonedWork() {
        const qint64 t0 = 1'800'000'000'000;
        SignalStore store;
        store.applySessionSignal("working", "codex-cli:a", "codex-cli", "DesktopToolCall:shell", t0, t0);
        QCOMPARE(display::displaySnapshot(store.readSnapshot(t0), t0).aggregate, QString("working"));
        const qint64 later = t0 + 6 * 60 * 1000;
        QCOMPARE(store.readSnapshot(later).aggregate, QString("working"));
        QCOMPARE(display::displaySnapshot(store.readSnapshot(later), later).aggregate, QString("idle"));

        SignalStore passive;
        passive.applySessionSignal("working", "codex-desktop:b", "codex-desktop", "DesktopMessage", t0, t0);
        QCOMPARE(display::displaySnapshot(passive.readSnapshot(t0 + 40000), t0 + 40000).aggregate, QString("working"));
        QCOMPARE(display::displaySnapshot(passive.readSnapshot(t0 + 50000), t0 + 50000).aggregate, QString("idle"));
    }

    void displayShowsDoneBrieflyAndKeepsAlerts() {
        const qint64 t0 = 1'800'000'000'000;
        SignalStore store;
        store.applySessionSignal("done", "codex-cli:a", "codex-cli", "DesktopTaskComplete", t0, t0);
        QCOMPARE(display::displaySnapshot(store.readSnapshot(t0 + 20000), t0 + 20000).aggregate, QString("done"));
        QCOMPARE(display::displaySnapshot(store.readSnapshot(t0 + 40000), t0 + 40000).aggregate, QString("idle"));

        SignalStore alert;
        alert.applySessionSignal("permission_request", "codex-cli:a", "codex-cli", "DesktopToolCall:shell", t0, t0);
        const qint64 hour = t0 + 20 * 60 * 1000;
        QCOMPARE(display::displaySnapshot(alert.readSnapshot(hour), hour).aggregate, QString("permission"));
        // Later work from the same source resolves the request.
        alert.applySessionSignal("working", "codex-cli:other", "codex-cli", "DesktopToolCall:shell", hour, hour);
        QCOMPARE(display::displaySnapshot(alert.readSnapshot(hour), hour).aggregate, QString("working"));
    }

    // Claude Code ends every turn with Stop and then, about a second later, SubagentStop.
    // The late SubagentStop must not turn the finished session back to Working.
    void subagentStopAfterStopKeepsDone() {
        const qint64 t0 = 1'800'000'000'000;
        SignalStore store;
        store.applySessionSignal("working", "c1", "claude-desktop", "PreToolUse:Bash", t0, t0);
        store.applySessionSignal("done", "c1", "claude-desktop", "Stop", t0 + 1000, t0 + 1000);
        store.applySessionSignal("subagent_stop", "c1", "claude-desktop", "SubagentStop", t0 + 2500, t0 + 2500);
        const SignalSnapshot snap = store.readSnapshot(t0 + 3000);
        QCOMPARE(snap.aggregate, QString("done"));
        QCOMPARE(display::displaySnapshot(snap, t0 + 3000).aggregate, QString("done"));
        QCOMPARE(snap.recentEvents.first().signal, QString("subagent_stop")); // still listed
        // Done lasts its own 30 s from Stop, then the light goes idle.
        QCOMPARE(display::displaySnapshot(store.readSnapshot(t0 + 32000), t0 + 32000).aggregate, QString("idle"));
        // The next turn still lights up.
        store.applySessionSignal("thinking", "c1", "claude-desktop", "UserPromptSubmit", t0 + 40000, t0 + 40000);
        QCOMPARE(store.readSnapshot(t0 + 40000).aggregate, QString("thinking"));

        // A SubagentStop that arrives after Done has expired, with no read in between, leaves
        // the store Idle rather than stuck on the old Done.
        SignalStore late;
        late.applySessionSignal("done", "c3", "claude-desktop", "Stop", t0, t0);
        late.applySessionSignal("subagent_stop", "c3", "claude-desktop", "SubagentStop", t0 + 31000, t0 + 31000);
        QCOMPARE(late.readSnapshot(t0 + 31000).aggregate, QString("idle"));
        QCOMPARE(display::displaySnapshot(late.readSnapshot(t0 + 31000), t0 + 31000).aggregate, QString("idle"));
        late.applySessionSignal("subagent_stop", "c3", "claude-desktop", "SubagentStop", t0 + 35000, t0 + 35000);
        QCOMPARE(display::displaySnapshot(late.readSnapshot(t0 + 35000), t0 + 35000).aggregate, QString("idle"));
        QCOMPARE(late.readSnapshot(t0 + 60000).aggregate, QString("idle"));

        // A state file from an older agent-signal.exe, where the late SubagentStop replaced Done.
        SignalSnapshot old;
        old.aggregate = "subagent_stop";
        old.sessions = {SessionStatus{"c1", "subagent_stop", t0 + 2500, "claude-desktop", "SubagentStop"}};
        old.recentEvents = {SignalEvent{"e3", "c1", "claude-desktop", "subagent_stop", "SubagentStop", t0 + 2500},
                            SignalEvent{"e2", "c1", "claude-desktop", "done", "Stop", t0 + 1000},
                            SignalEvent{"e1", "c1", "claude-desktop", "working", "PreToolUse:Bash", t0}};
        QCOMPARE(display::displaySnapshot(old, t0 + 3000).aggregate, QString("done"));

        // A subagent finishing while the main agent works still counts as work.
        SignalStore working;
        working.applySessionSignal("working", "c2", "claude-code", "PreToolUse:Task", t0, t0);
        working.applySessionSignal("subagent_stop", "c2", "claude-code", "SubagentStop", t0 + 1000, t0 + 1000);
        QCOMPARE(working.readSnapshot(t0 + 1000).aggregate, QString("subagent_stop"));
    }

    void claudeAdapterMatchesSwiftGolden() {
        QFile file(QStringLiteral(CLAUDE_PAYLOADS_PATH));
        QVERIFY(file.open(QIODevice::ReadOnly));
        QList<QJsonObject> fixtures;
        for (const QByteArray &line : file.readAll().split('\n')) {
            if (!line.isEmpty()) fixtures.append(QJsonDocument::fromJson(line).object());
        }
        int checked = 0;
        for (const QJsonObject &row : goldenRows("claude")) {
            const QJsonObject fixture = fixtures.at(row.value("line").toInt());
            hooks::Environment env;
            const QJsonObject envObject = fixture.value("env").toObject();
            for (auto it = envObject.constBegin(); it != envObject.constEnd(); ++it) env.insert(it.key(), it.value().toString());
            const QJsonObject payload = fixture.value("payload").toObject();
            const std::optional<QString> event = fixture.value("event").isString()
                ? std::optional<QString>(fixture.value("event").toString())
                : hooks::claude::eventName(payload);
            const QByteArray where = QJsonDocument(fixture).toJson(QJsonDocument::Compact);
            QVERIFY2(hooks::claude::chooseSignal(event, payload) == row.value("signal").toString(), where.constData());
            QVERIFY2(hooks::claude::sessionKey(payload, env) == row.value("sessionID").toString(), where.constData());
            QVERIFY2(hooks::claude::agentName(env) == row.value("agent").toString(), where.constData());
            QCOMPARE(orNull(hooks::claude::displayEventName(event, payload)), row.value("event"));
            ++checked;
        }
        QVERIFY(checked >= 40);
    }

    void stateFileReadsSwiftDocumentAndRoundTrips() {
        const QJsonObject swift = readJson(QStringLiteral(SWIFT_STATUS_PATH));
        QVERIFY(!swift.isEmpty());
        const qint64 written = QDateTime::fromString(swift.value("updated_at").toString(), Qt::ISODate).toMSecsSinceEpoch();
        SignalStore store;
        store.loadJson(swift, written);
        const SignalSnapshot snapshot = store.readSnapshot(written);
        QCOMPARE(snapshot.aggregate, QString("thinking"));
        QCOMPARE(snapshot.sessions.size(), 1);
        QCOMPARE(snapshot.sessions[0].sessionID, QString("codex-desktop:s1"));
        QCOMPARE(snapshot.recentEvents.size(), swift.value("events").toArray().size());

        SignalStore copy;
        copy.loadJson(store.toJson(), written);
        QCOMPARE(copy.toJson(), store.toJson());

        // A document that does not decode is treated as stale, like SignalStateStore.readDocument.
        SignalStore broken;
        broken.loadJson(QJsonObject{{"sessions", QJsonObject{{"x", QJsonObject{{"signal", "Working"}}}}}}, written);
        QCOMPARE(broken.readSnapshot(written).aggregate, QString("stale"));
    }

    void hooksProtectIndependentSourcesAndRejectClockSkew() {
        const qint64 now = 1'800'000'000'000;
        SignalStore store;
        store.applySessionSignal("working", "same", "claude-code", "PreToolUse", now, now, true);
        store.applySessionSignal("working", "same", "local-script", "AgentStarted", now, now, true);
        QCOMPARE(store.readSnapshot(now).sessions.size(), 2);
        store.applySessionSignal("session_end", "same", "claude-code", "SessionEnd", now, now, true);
        const auto active = store.readSnapshot(now);
        QCOMPARE(active.sessions.size(), 1);
        QCOMPARE(active.sessions.first().agent, QString("local-script"));
        store.applySessionSignal("done", "same", "local-script", "Stop", now + 800, now + 800, true);
        store.applySessionSignal("working", "same", "local-script", "AgentStarted", now + 100, now + 800, true);
        store.applySessionSignal("working", "same", "local-script", "AgentStarted", now + 90'000, now + 800, true);
        QCOMPARE(store.readSnapshot(now + 800).aggregate, QString("done"));

        SignalStore old;
        old.applySessionSignal("working", "a", "fixture", "Start", now + 90'000, now + 90'000);
        SignalStore restored;
        restored.loadJson(old.toJson(), now);
        QVERIFY(restored.readSnapshot(now).sessions.isEmpty());
        QVERIFY(restored.readSnapshot(now).aggregate != "working");
    }

    void stateFileSharesUpdatesUnderTheLock() {
        QTemporaryDir dir;
        const QString path = dir.path() + "/state/status.json";
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        SignalStateFile app(path), hook(path);
        QVERIFY(hook.update([&](SignalStore &s) { s.applySessionSignal("working", "c1", "claude-code", "PreToolUse:Bash", now, now); },
                            now, 500));
        const auto seen = app.readSnapshot(now, 500);
        QVERIFY(seen.has_value());
        QCOMPARE(seen->aggregate, QString("working"));
        QCOMPARE(readJson(path).value("sessions").toObject().value("c1").toObject().value("last_event").toString(),
                 QString("PreToolUse:Bash"));

        // Busy lock: the event is dropped and the file is left alone.
        const QByteArray before = [&] {
            QFile f(path);
            return f.open(QIODevice::ReadOnly) ? f.readAll() : QByteArray();
        }();
        QVERIFY(!before.isEmpty());
        QLockFile held(path + ".lock");
        QVERIFY(held.tryLock(0));
        QVERIFY(!hook.update([&](SignalStore &s) { s.applySessionSignal("done", "c1", "claude-code", "Stop", now, now); },
                             now, 50));
        held.unlock();
        QFile after(path);
        QVERIFY(after.open(QIODevice::ReadOnly));
        QCOMPARE(after.readAll(), before);

        // Corrupt content becomes stale (and is then replaced), as on macOS.
        writeText(path, "{not json");
        const auto stale = app.readSnapshot(now, 500);
        QVERIFY(stale.has_value());
        QCOMPARE(stale->aggregate, QString("stale"));
    }

    void presenceFindsAgentAppsByExecutablePath() {
        using asb::presence::ProcessInfo;
        const auto agents = [](const QList<ProcessInfo> &processes) {
            QStringList out;
            for (const asb::SessionStatus &s : asb::presence::detect(processes, 1000)) out.append(s.agent);
            return out;
        };
        const QString codexApp = R"(C:\Program Files\WindowsApps\OpenAI.Codex_26.1117.4957.0_x64__2p2nqsd0c76g0\app\)";
        const QString claudeApp = R"(C:\Program Files\WindowsApps\Claude_6.28899.6.0_x64__pzs8sxrjxfjjc\app\claude.exe)";
        // Desktop apps count only with a visible window.
        QCOMPARE(agents({{codexApp + "ChatGPT.exe", true}}), QStringList{"codex-desktop"});
        QCOMPARE(agents({{codexApp + "ChatGPT.exe", false}}), QStringList());
        QCOMPARE(agents({{claudeApp, true}}), QStringList{"claude-desktop"});
        QCOMPARE(agents({{claudeApp, false}}), QStringList());
        QCOMPARE(agents({{R"(C:\Users\u\AppData\Local\AnthropicClaude\app-1.2.3\claude.exe)", true}}), QStringList{"claude-desktop"});
        // The desktop apps' own helpers are not a CLI; the bundled Claude Code is not the desktop app.
        QCOMPARE(agents({{codexApp + R"(resources\codex.exe)", false}}), QStringList());
        QCOMPARE(agents({{R"(C:\Users\u\AppData\Local\Claude-Data\claude_x\claude-code\2.1.330\abc\claude.exe)", true}}), QStringList());
        // The ChatGPT desktop app is not Codex.
        QCOMPARE(agents({{R"(C:\Program Files\WindowsApps\OpenAI.ChatGPT-Desktop_1.0_x64__x\app\ChatGPT.exe)", true}}), QStringList());
        // CLI, VS Code and JetBrains binaries.
        QCOMPARE(agents({{R"(C:\Users\u\AppData\Roaming\npm\node_modules\@openai\codex\vendor\x86_64-pc-windows-msvc\codex\codex.exe)", false}}),
                 QStringList{"codex-cli"});
        QCOMPARE(agents({{R"(C:\Users\u\.vscode\extensions\openai.chatgpt-26.5-win32-x64\bin\windows-x86_64\codex.exe)", false}}),
                 QStringList{"codex-vscode"});
        QCOMPARE(agents({{R"(C:\Users\u\AppData\Local\JetBrains\IntelliJIdea2026.1\aia\codex\codex.exe)", false}}),
                 QStringList{"codex-idea"});

        // Merged into the display: an open app shows until a live session of that source does.
        asb::SignalSnapshot snapshot;
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        const QList<asb::SessionStatus> presence =
            asb::presence::detect({{codexApp + "ChatGPT.exe", true}, {claudeApp, true}}, now);
        auto display = asb::display::displaySnapshot(snapshot, now, presence);
        QCOMPARE(asb::display::visibleDesktopPresenceSessions(display.sessions).size(), 2);
        QCOMPARE(asb::displayState(display.aggregate), asb::DisplayState::Ready); // open apps are idle
        asb::SessionStatus working;
        working.sessionID = "claude-session";
        working.agent = "claude-desktop";
        working.signal = "working";
        working.updatedAt = now;
        working.lastEvent = "PreToolUse:Bash";
        snapshot.sessions = {working};
        display = asb::display::displaySnapshot(snapshot, now, presence);
        const auto open = asb::display::visibleDesktopPresenceSessions(display.sessions);
        QCOMPARE(open.size(), 1); // Claude's presence gives way to its live session
        QCOMPARE(open.first().agent, QStringLiteral("codex-desktop"));
    }

    void lightFollowsAndBorrowsAgentsLikeMacOS() {
        using asb::SessionStatus;
        const auto session = [](const QString &agent, const QString &id, const QString &signal, qint64 at) {
            SessionStatus s;
            s.agent = agent;
            s.sessionID = id;
            s.signal = signal;
            s.updatedAt = at;
            s.lastEvent = "PreToolUse";
            return s;
        };
        const auto snapshot = [](const QList<SessionStatus> &sessions, const QString &stored = "idle") {
            asb::display::DisplaySnapshot d;
            d.sessions = sessions;
            d.storedAggregate = stored;
            return d;
        };
        const auto state = [](const asb::light::Selection &s) { return asb::displayState(s.aggregate); };
        const SessionStatus codexWorking = session("codex-cli", "codex-cli:1", "working", 100);
        const SessionStatus claudeWorking = session("claude-code", "claude-code:2", "working", 200);
        const SessionStatus claudePermission = session("claude-code", "claude-code:2", "permission", 50);

        QVERIFY(asb::light::matches("codex-cli", codexWorking));
        QVERIFY(asb::light::matches("claude-code", session("claude-desktop", "x", "working", 1)));
        QVERIFY(!asb::light::matches("codex-cli", claudeWorking));

        const auto script = session("local-script", "local-script:build", "working", 150);
        const auto scriptScope = asb::light::scopesForPreference("localScript");
        QCOMPARE(scriptScope, QStringList{"local-script"});
        const auto manualScript = asb::light::Selector().select(snapshot({script, claudePermission}), false, scriptScope, true);
        QCOMPARE(manualScript.scopes, scriptScope);
        QCOMPARE(manualScript.sessionCount, 1);
        QCOMPARE(state(manualScript), asb::DisplayState::Active);
        QVERIFY(!manualScript.borrowed);
        QCOMPARE(state(asb::light::Selector().select(snapshot({claudeWorking}), false, scriptScope, false)),
                 asb::DisplayState::Ready);

        // Automatic: the most urgent agent wins, whatever its age.
        asb::light::Selector follow;
        auto picked = follow.select(snapshot({codexWorking, claudePermission}), true, {}, true);
        QCOMPARE(picked.scopes, QStringList{"claude-code"});
        QCOMPARE(state(picked), asb::DisplayState::Permission);
        // displayName(for: scopes) names the whole Claude group "Claude" (a borrowed single scope,
        // below, uses the scope's own name).
        QCOMPARE(asb::light::followingText(picked, true, true), QStringLiteral("自动跟随 · Claude"));

        // Sticky: a newer agent that is also just working does not take the light over...
        asb::light::Selector sticky;
        QCOMPARE(sticky.select(snapshot({codexWorking}), true, {}, true).scopes, QStringList{"codex-cli"});
        QCOMPARE(sticky.select(snapshot({codexWorking, claudeWorking}), true, {}, true).scopes, QStringList{"codex-cli"});
        // ...but one waiting for permission does at once.
        QCOMPARE(sticky.select(snapshot({codexWorking, claudePermission}), true, {}, true).scopes, QStringList{"claude-code"});

        // Manual: an idle selection borrows the busy other agent, unless that is switched off.
        asb::light::Selector manual;
        auto borrowed = manual.select(snapshot({claudeWorking}), false, {"codex-cli"}, true);
        QCOMPARE(borrowed.borrowed, std::optional<QString>("claude-code"));
        QCOMPARE(state(borrowed), asb::DisplayState::Active);
        QCOMPARE(asb::light::followingText(borrowed, false, false), QStringLiteral("Showing Claude Desktop"));
        QCOMPARE(borrowed.scopes, QStringList{"codex-cli"});
        auto strict = asb::light::Selector().select(snapshot({claudeWorking}), false, {"codex-cli"}, false);
        QVERIFY(!strict.borrowed);
        QCOMPARE(state(strict), asb::DisplayState::Ready);
        QVERIFY(!asb::light::unavailableHint(strict, {"codex-cli"}, false, {claudeWorking}, true).isEmpty());
        // A busy selection keeps the light.
        auto own = asb::light::Selector().select(snapshot({codexWorking, claudePermission}), false, {"codex-cli"}, true);
        QVERIFY(!own.borrowed);
        QCOMPARE(state(own), asb::DisplayState::Active);

        // No sessions: automatic keeps a stored blocked state; a manual selection shows idle.
        QCOMPARE(state(asb::light::Selector().select(snapshot({}, "blocked"), true, {}, true)), asb::DisplayState::Blocked);
        QCOMPARE(state(asb::light::Selector().select(snapshot({}, "blocked"), false, {"codex-cli"}, false)), asb::DisplayState::Ready);

        // The dropdown values map to macOS scope sets.
        QCOMPARE(asb::light::scopesForPreference("following"), QStringList());
        QCOMPARE(asb::light::scopesForPreference("claude"), QStringList{"claude-code"});
        QCOMPARE(asb::light::scopesForPreference("codex").size(), 5);
        QCOMPARE(asb::light::displayName(asb::light::scopesForPreference("codex"), true), QStringLiteral("Codex"));
    }

    void soundVolumeScalesPcmSamplesOnly() {
        // A minimal 16-bit mono PCM WAV: RIFF header, fmt chunk, data chunk of four samples.
        const auto wav = [](quint16 format, quint16 bits, const QList<qint16> &samples) {
            QByteArray data;
            for (qint16 s : samples) data.append(reinterpret_cast<const char *>(&s), 2);
            QByteArray fmt(16, '\0');
            qToLittleEndian<quint16>(format, fmt.data());
            qToLittleEndian<quint16>(1, fmt.data() + 2);
            qToLittleEndian<quint32>(22050, fmt.data() + 4);
            qToLittleEndian<quint16>(bits, fmt.data() + 14);
            QByteArray out = "RIFF" + QByteArray(4, '\0') + "WAVE";
            out += "fmt " + QByteArray(4, '\0') + fmt;
            qToLittleEndian<quint32>(16, out.data() + 16);
            const qsizetype dataHeader = out.size();
            out += "data" + QByteArray(4, '\0') + data;
            qToLittleEndian<quint32>(quint32(data.size()), out.data() + dataHeader + 4);
            return out;
        };
        const auto samples = [](const QByteArray &file) {
            QList<qint16> out;
            for (qsizetype i = file.size() - 8; i < file.size(); i += 2) out.append(qFromLittleEndian<qint16>(file.constData() + i));
            return out;
        };
        const QByteArray original = wav(1, 16, {1000, -1000, 32767, -32768});
        const QByteArray half = asb::sound::scaledWav(original, 0.5);
        QCOMPARE(half.size(), original.size());
        QCOMPARE(half.left(original.size() - 8), original.left(original.size() - 8)); // headers untouched
        QCOMPARE(samples(half), (QList<qint16>{500, -500, 16384, -16384}));
        QCOMPARE(samples(asb::sound::scaledWav(original, 2.0)), (QList<qint16>{2000, -2000, 32767, -32768})); // clamped
        const QByteArray eightBit = wav(1, 8, {1000, -1000, 32767, -32768});
        QCOMPARE(asb::sound::scaledWav(eightBit, 0.5), eightBit);
        QCOMPARE(asb::sound::scaledWav(QByteArray("not a wav"), 0.5), QByteArray("not a wav"));
        QCOMPARE(asb::sound::volume("soft"), 0.28);
        QCOMPARE(asb::sound::volume("standard"), 0.55);
        QCOMPARE(asb::sound::volume("loud"), 0.88);
        QCOMPARE(asb::sound::volume("unknown"), 0.55);
    }

    void installerAddsKeepsAndRemovesOnlyItsHooks() {
        QTemporaryDir dir;
        const QString root = dir.path() + "/claude";
        const QString exe = dir.path() + "/Agent Signal Bar/agent-signal.exe";
        QVERIFY(QDir().mkpath(root));
        const QString manualBackup = root + "/settings.json.bak-before-upgrade";
        writeFile(manualBackup, "manual backup");
        QVERIFY(QDir().mkpath(QFileInfo(exe).absolutePath()));
        writeText(exe, "fake");
        writeText(root + "/settings.json", R"({"model":"opus","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"my-linter"}]}]}})");

        hooks::ClaudeHookInstaller installer(root, exe);
        QVERIFY(!installer.install().ok); // fake exe lives in a temporary folder
        installer.allowTemporaryLocationForTests();

        hooks::HookReport check = installer.check();
        QVERIFY(check.ok);
        QVERIFY(!check.configured);
        QCOMPARE(check.missing.size(), hooks::claude::installedEvents().size());

        hooks::HookReport report = installer.install();
        QVERIFY2(report.ok, qPrintable(report.error));
        QVERIFY(report.changed);
        QVERIFY(!report.backup.isEmpty());
        QJsonObject settings = readJson(root + "/settings.json");
        QCOMPARE(settings.value("model").toString(), QString("opus"));
        QCOMPARE(ownedCommands(settings), hooks::claude::installedEvents().size());
        const QJsonArray preToolUse = settings.value("hooks").toObject().value("PreToolUse").toArray();
        QCOMPARE(preToolUse.size(), 2); // the user's own Bash hook stays first
        QCOMPARE(preToolUse[0].toObject().value("hooks").toArray()[0].toObject().value("command").toString(), QString("my-linter"));
        const QJsonObject entry = preToolUse[1].toObject().value("hooks").toArray()[0].toObject();
        QCOMPARE(entry.value("args").toArray(), (QJsonArray{"claude-hook"}));
        QCOMPARE(entry.value("command").toString(), hooks::ClaudeHookInstaller::commandPath(exe));
        // A short (8.3) folder keeps the long file name, which marks the entry as ours.
        QVERIFY(entry.value("command").toString().endsWith("/agent-signal.exe"));
        QCOMPARE(settings.value("hooks").toObject().value("PermissionRequest").toArray()[0].toObject()
                     .value("hooks").toArray()[0].toObject().value("timeout").toInt(), 10);

        QVERIFY(installer.check().configured);
        QVERIFY(installer.check().missing.isEmpty());
        const hooks::HookReport again = installer.install();
        QVERIFY(again.ok && !again.changed); // idempotent

        // An entry for an old install location needs repair and is replaced.
        hooks::ClaudeHookInstaller moved(root, dir.path() + "/elsewhere/agent-signal.exe");
        moved.allowTemporaryLocationForTests();
        const hooks::HookReport stale = moved.check();
        QVERIFY(!stale.configured);
        QCOMPARE(stale.stale.size(), hooks::claude::installedEvents().size());

        const hooks::HookReport removed = installer.uninstall();
        QVERIFY(removed.ok && removed.changed);
        settings = readJson(root + "/settings.json");
        QCOMPARE(ownedCommands(settings), 0);
        QCOMPARE(settings.value("hooks").toObject().keys(), QStringList{"PreToolUse"});

        // Repeated changes keep at most five backups.
        for (int i = 0; i < 4; ++i) {
            installer.install();
            installer.uninstall();
        }
        QVERIFY(QFileInfo::exists(manualBackup));
        QStringList backups = QDir(root).entryList({"settings.json.bak-agent-signal-bar-*"}, QDir::Files | QDir::Hidden);
        QVERIFY(backups.size() <= hooks::ClaudeHookInstaller::kRetainedBackups);
    }

    // Cases from AgentSignalLightCoreTests (testCodexHookMapping..., testHookAdapters...).
    void codexAndGenericAdaptersMatchSwiftTests() {
        const auto obj = [](const char *json) { return QJsonDocument::fromJson(json).object(); };
        QCOMPARE(hooks::codex::chooseSignal(QString("PreToolUse"), {}), QString("working"));
        QCOMPARE(hooks::codex::chooseSignal(QString("Stop"), {}), QString("done"));
        QCOMPARE(hooks::codex::chooseSignal(QString(" pre_tool_use "), {}), QString("working"));
        QCOMPARE(hooks::codex::chooseSignal(QString("permission-request"), {}), QString("permission_request"));
        QCOMPARE(hooks::codex::chooseSignal(std::nullopt, obj(R"({"hookEventName":"post tool use"})")), QString("tool_done"));
        QCOMPARE(hooks::codex::chooseSignal(QString("PreToolUse"), obj(R"({"signal":"attention"})")), QString("attention"));
        QCOMPARE(hooks::codex::chooseSignal(QString("PostToolUse"), obj(R"({"exitStatus":1})")), QString("tool_done"));
        QCOMPARE(displayState(hooks::codex::chooseSignal(std::nullopt, obj(R"({"Status":"failed"})"))), DisplayState::Blocked);
        QCOMPARE(hooks::codex::chooseSignal(QString("PostToolUse"), obj(R"({"tool_response":{"error":"exit 2"},"status":"failed"})")),
                 QString("tool_done"));

        const hooks::Environment env{{"CODEX_SESSION_ID", "env-session"}};
        QCOMPARE(hooks::codex::sessionKey(obj(R"({"tool":{"context":{"threadId":"nested-thread"}}})"), env), QString("nested-thread"));
        QCOMPARE(hooks::codex::sessionKey(obj(R"({"sessionId":"camel-session"})"), env), QString("camel-session"));
        QCOMPARE(hooks::codex::sessionKey(obj(R"({"session_id":12345})"), {}), QString("12345"));

        // Tool arguments never count as metadata; trusted nested metadata does.
        const QJsonObject lookalike = obj(R"({"toolInput":{"sessionId":"user-supplied-session","source":"xcode","error":"example"}})");
        QCOMPARE(hooks::codex::sessionKey(lookalike, {{"CODEX_SESSION_ID", "real-session"}}), QString("real-session"));
        QCOMPARE(hooks::codex::agentName(lookalike, {{"TERM_PROGRAM", "Apple_Terminal"}}), QString("codex-cli"));
        QCOMPARE(hooks::codex::chooseSignal(QString("PreToolUse"), lookalike), QString("working"));
        const QJsonObject trusted = obj(R"({"payload":{"metadata":{"sessionId":"trusted-session","source":"VS Code"},"result":{"error":true}}})");
        QCOMPARE(hooks::codex::sessionKey(trusted, {}), QString("trusted-session"));
        QCOMPARE(hooks::codex::agentName(trusted, {}), QString("codex-vscode"));
        QCOMPARE(hooks::codex::chooseSignal(QString("Stop"), trusted), QString("blocked"));
        QCOMPARE(hooks::codex::agentName({}, {{"TERMINAL_EMULATOR", "JetBrains-JediTerm"}}), QString("codex-jetbrains"));

        QCOMPARE(hooks::codex::sourceScopedSessionKey("abc", "codex-vscode"), QString("codex-vscode:abc"));
        QCOMPARE(hooks::codex::sourceScopedSessionKey("codex-vscode:abc", "codex-vscode"), QString("codex-vscode:abc"));
        QCOMPARE(hooks::codex::sourceScopedSessionKey("abc", "codex-desktop"), QString("abc"));
        QCOMPARE(hooks::codex::installedEvents(), (QStringList{"SessionStart", "UserPromptSubmit", "PreToolUse",
                                                               "PostToolUse", "PermissionRequest", "Stop"}));

        QCOMPARE(hooks::generic::chooseSignal(QString("ToolFailed"), obj(R"({"error":"boom"})")), QString("tool_done"));
        QCOMPARE(hooks::generic::chooseSignal(QString("PreToolUse"), obj(R"({"signal":"permission"})")), QString("permission"));
        QCOMPARE(displayState(hooks::generic::chooseSignal(QString("RunFailed"), {})), DisplayState::Blocked);
        QCOMPARE(hooks::generic::sessionKey(obj(R"({"run_id":42})"), {}, QString("local")), QString("42"));
        const QJsonObject script = obj(R"({"event":"AgentStarted","agent":"local-script","session_id":"local-script-main"})");
        QCOMPARE(hooks::generic::eventName(script).value_or(QString()), QString("AgentStarted"));
        QCOMPARE(hooks::generic::agentName(script, {}), QString("local-script"));
        QCOMPARE(hooks::generic::sessionKey(script, {}), QString("local-script-main"));
    }

    // testManualSignalsParticipateInSessionAggregation, testManualIdleStillClearsSessions.
    void manualSignalJoinsSessionsAndIdleClears() {
        const qint64 t0 = 1'800'000'000'000;
        SignalStore store;
        store.applySessionSignal("permission", "codex-main", "codex", "PermissionRequest", t0, t0);
        SignalSnapshot snapshot = store.setManualSignal("working", t0 + 1000);
        QCOMPARE(snapshot.aggregate, QString("permission"));
        QCOMPARE(snapshot.sessions.size(), 2);
        QCOMPARE(snapshot.sessions[0].sessionID, QString("codex-main"));
        QCOMPARE(snapshot.sessions[1].sessionID, QString("manual"));
        QCOMPARE(snapshot.sessions[1].signal, QString("working"));
        QCOMPARE(snapshot.sessions[1].agent, QString("manual"));
        QCOMPARE(snapshot.sessions[1].lastEvent, QString("ManualSet"));

        snapshot = store.setManualSignal("idle", t0 + 2000);
        QCOMPARE(snapshot.aggregate, QString("idle"));
        QVERIFY(snapshot.sessions.isEmpty());
        QCOMPARE(snapshot.recentEvents.first().event, QString("ManualSet"));

        snapshot = store.setManualSignal("pause", t0 + 3000);
        QCOMPARE(displayState(snapshot.aggregate), DisplayState::Paused);
        QVERIFY(snapshot.sessions.isEmpty());
    }

    void uninstallPreservesSimilarlyNamedExternalHooks() {
        QTemporaryDir dir;
        const auto path = dir.filePath("settings.json");
        const QByteArray original = R"({"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"C:/tools/agent-signal-notifier.exe"},{"type":"command","command":"C:/tools/AgentSignal/report.exe"},{"type":"command","command":"C:/other/agent-signal.exe","args":["status"]}]}]}})";
        writeFile(path, original);
        const auto result = hooks::ClaudeHookInstaller(dir.path(), dir.filePath("agent-signal.exe")).uninstall();
        QVERIFY(result.ok && !result.changed);
        QCOMPARE(readJson(path), QJsonDocument::fromJson(original).object());
    }

    void installerWritesCodexHooksJson() {
        QTemporaryDir dir;
        const QString home = dir.path() + "/codex";
        const QString exe = dir.path() + "/Agent Signal Bar/agent-signal.exe";
        QVERIFY(QDir().mkpath(home));
        QVERIFY(QDir().mkpath(QFileInfo(exe).absolutePath()));
        writeText(exe, "fake");
        writeText(home + "/hooks.json", R"({"hooks":{"Stop":[{"matcher":"*","hooks":[{"type":"command","command":"notify-me"}]}]}})");
        hooks::ClaudeHookInstaller installer(home, exe, hooks::ClaudeHookInstaller::Target::Codex);
        installer.allowTemporaryLocationForTests();

        const hooks::HookReport preview = installer.preview(false);
        QVERIFY(preview.ok && preview.wouldChange && !preview.changed);
        QCOMPARE(preview.added, hooks::codex::installedEvents());
        QCOMPARE(ownedCommands(readJson(home + "/hooks.json")), 0); // a preview writes nothing

        const hooks::HookReport report = installer.install();
        QVERIFY2(report.ok, qPrintable(report.error));
        QVERIFY(report.changed);
        QVERIFY(report.settingsPath.endsWith("hooks.json"));
        const QJsonObject json = readJson(home + "/hooks.json");
        QCOMPARE(ownedCommands(json), hooks::codex::installedEvents().size());
        const QJsonArray stop = json.value("hooks").toObject().value("Stop").toArray();
        QCOMPARE(stop.size(), 2); // the user's own hook stays
        const QJsonObject block = stop[1].toObject();
        QCOMPARE(block.value("matcher").toString(), QString("*"));
        const QJsonObject entry = block.value("hooks").toArray()[0].toObject();
        QVERIFY(!entry.contains("args"));
        const QString program = hooks::ClaudeHookInstaller::commandPath(exe);
        QCOMPARE(entry.value("command").toString(), (program.contains(' ') ? '"' + program + '"' : program) + " codex-hook Stop");
        QCOMPARE(json.value("hooks").toObject().value("PermissionRequest").toArray()[0].toObject()
                     .value("hooks").toArray()[0].toObject().value("timeout").toInt(), 10);
        QVERIFY(installer.check().configured);
        QVERIFY(!installer.preview(false).wouldChange);
        // Each entry is recognised as current, not merely replaced by an identical one.
        QVERIFY(installer.check().missing.isEmpty());
        // The entry for another event is not current for this one.
        writeText(home + "/hooks.json", QString(QJsonDocument(json).toJson()).replace("codex-hook Stop", "codex-hook Other").toUtf8());
        QCOMPARE(installer.check().stale, QStringList{"Stop"});
        QVERIFY(installer.install().ok);

        const hooks::HookReport removal = installer.preview(true);
        QCOMPARE(removal.removed.size(), hooks::codex::installedEvents().size());
        QVERIFY(installer.uninstall().changed);
        QCOMPARE(ownedCommands(readJson(home + "/hooks.json")), 0);
        QCOMPARE(readJson(home + "/hooks.json").value("hooks").toObject().keys(), QStringList{"Stop"});
    }

    // CostUsagePricing / ModelsDevPricing: model names, long-context tiers, historical rates and
    // the models.dev fallback.
    void usagePricingMatchesMacOSRules() {
        QCOMPARE(usage::normalizeCodexModel("openai/gpt-5.2-2025-12-11"), QString("gpt-5.2"));
        QCOMPARE(usage::normalizeCodexModel(" gpt-9-experimental "), QString("gpt-9-experimental"));
        QCOMPARE(usage::normalizeClaudeModel("anthropic.claude-sonnet-4-5-20250929-v1:0"), QString("claude-sonnet-4-5"));
        QCOMPARE(usage::normalizeClaudeModel("us.anthropic.claude-opus-4-1"), QString("claude-opus-4-1"));

        // gpt-5.5: 800 uncached x 5e-6 + 200 cached x 5e-7 + 100 out x 3e-5.
        QVERIFY(qFuzzyCompare(*usage::codexCostUSD("gpt-5.5", 1000, 200, 100), 0.0071));
        // gpt-6-astra above 272K input uses the long-context rates (2e-5 in, 7.5e-5 out).
        QVERIFY(qFuzzyCompare(*usage::codexCostUSD("gpt-6-astra", 300'000, 0, 1000), 6.075));
        QVERIFY(!usage::codexCostUSD("gpt-9", 1000, 0, 1000));

        // claude-sonnet-4-5: 100 in, 5000 read, 800 5-minute + 200 1-hour writes (2x input), 50 out.
        QVERIFY(qFuzzyCompare(*usage::claudeCostUSD("claude-sonnet-4-5", 100, 5000, 1000, 200, 50), 0.00675));
        // opus-4-6 had long-context rates before 2026-03-13.
        const qint64 before = QDateTime(QDate(2026, 3, 1), QTime(12, 0), QTimeZone::UTC).toMSecsSinceEpoch();
        const qint64 after = QDateTime(QDate(2026, 4, 1), QTime(12, 0), QTimeZone::UTC).toMSecsSinceEpoch();
        QVERIFY(qFuzzyCompare(*usage::claudeCostUSD("claude-opus-4-6", 250'000, 0, 0, 0, 0, before), 2.5));
        QVERIFY(qFuzzyCompare(*usage::claudeCostUSD("claude-opus-4-6", 250'000, 0, 0, 0, 0, after), 1.25));
        QVERIFY(!usage::claudeCostUSD("claude-opus-99-9", 1000, 0, 0, 0, 1000));

        const QStringList candidates = usage::modelsDevCandidates("claude-opus-99-9@20261101");
        QVERIFY(candidates.contains("claude-opus-99-9-20261101"));
        QVERIFY(candidates.contains("claude-opus-99-9"));

        const auto catalog = usage::ModelsDevCatalog::fromJson(R"({
            "anthropic": {"id": "anthropic", "models": {"claude-opus-99-9": {"id": "claude-opus-99-9",
                "cost": {"input": 5, "output": 25, "cache_read": 0.5, "cache_write": 6.25}}}},
            "openai": {"id": "openai", "models": {"gpt-9": {"id": "gpt-9", "cost": {"input": 1, "output": 2}},
                "gpt-5.5": {"id": "gpt-5.5", "cost": {"input": 6, "output": 30, "cache_read": 0.6}}}},
            "other": {"id": "other", "models": {"x": {"id": "x"}}}})");
        QVERIFY(catalog.has_value());
        QVERIFY(catalog->isPlausible());
        QVERIFY(qFuzzyCompare(*usage::claudeCostUSD("claude-opus-99-9-20261101", 1000, 0, 0, 0, 1000, {}, &*catalog), 0.03));
        QVERIFY(qFuzzyCompare(*usage::codexCostUSD("gpt-9", 1000, 0, 1000, &*catalog), 0.003));
        // Non-official models prefer the catalog; the bundled 272K tier still applies.
        QVERIFY(qFuzzyCompare(*usage::codexCostUSD("gpt-5.5", 1000, 0, 0, &*catalog), 0.006));
        QVERIFY(qFuzzyCompare(*usage::codexCostUSD("gpt-5.5", 300'000, 0, 0, &*catalog), 300'000 * 1e-5));
        // Official rates win over the catalog for the newest models.
        QVERIFY(qFuzzyCompare(*usage::codexCostUSD("gpt-6-astra", 1000, 0, 0, &*catalog), 0.01));
        QVERIFY(!usage::ModelsDevCatalog::fromJson(R"({"openai": {"models": {}}})")->isPlausible());
    }

    // parseCodexFile + the daily report: growth of cumulative totals per event, per-event prices,
    // copies of one session counted once, forks without their inherited history.
    void codexUsageScanCountsEachTokenOnce() {
        QTemporaryDir dir;
        const QString sessions = dir.path() + "/codex/sessions";
        const QString archived = dir.path() + "/codex/archived_sessions";
        QByteArray a;
        const QString projectPath = dir.filePath("work/alpha");
        a += codexLine("session_meta", isoAt(19, 8), {{"id", "A"}, {"cwd", projectPath}, {"timestamp", isoAt(19, 8)}});
        a += codexLine("turn_context", isoAt(19, 8), {{"model", "gpt-5.5"}});
        a += codexLine("event_msg", isoAt(19, 8), {{"type", "task_started"}, {"turn_id", "t1"}});
        a += tokenCount(isoAt(19, 9), codexUsage(1000, 200, 100), codexUsage(1000, 200, 100));
        a += tokenCount(isoAt(20, 9), codexUsage(3000, 1200, 300), codexUsage(2000, 1000, 200));
        a += tokenCount(isoAt(20, 9, 1), codexUsage(3000, 1200, 300), codexUsage(2000, 1000, 200)); // repeat, no growth
        a += codexLine("turn_context", isoAt(20, 10), {{"model", "gpt-6-astra"}});
        a += tokenCount(isoAt(20, 10), codexUsage(303'000, 1200, 1300), codexUsage(300'000, 0, 1000));
        writeFile(sessions + "/2026/11/19/rollout-a.jsonl", a);
        writeFile(archived + "/rollout-a.jsonl", a); // an archived copy counts once

        // Two copies of B that disagree: left out, as on macOS.
        QByteArray b = codexLine("session_meta", isoAt(20, 8), {{"id", "B"}})
            + codexLine("turn_context", isoAt(20, 8), {{"model", "gpt-5.5"}});
        writeFile(sessions + "/2026/11/20/rollout-b1.jsonl", b + tokenCount(isoAt(20, 9), codexUsage(10, 0, 1), {}));
        writeFile(sessions + "/2026/11/20/rollout-b2.jsonl", b + tokenCount(isoAt(20, 9), codexUsage(20, 0, 2), {}));

        // P is forked into C at 10:00 on the 18th: C's totals include P's 1100 tokens from 09:00.
        QByteArray p = codexLine("session_meta", isoAt(18, 8), {{"id", "P"}})
            + codexLine("turn_context", isoAt(18, 8), {{"model", "gpt-5.5"}})
            + tokenCount(isoAt(18, 9), codexUsage(1000, 0, 100), codexUsage(1000, 0, 100))
            + tokenCount(isoAt(18, 12), codexUsage(2000, 0, 200), codexUsage(1000, 0, 100));
        writeFile(sessions + "/2026/11/18/rollout-p.jsonl", p);
        QByteArray c = codexLine("session_meta", isoAt(18, 10), {{"id", "C"}, {"forked_from_id", "P"}, {"timestamp", isoAt(18, 10)}})
            + codexLine("turn_context", isoAt(18, 10), {{"model", "gpt-5.5"}})
            + tokenCount(isoAt(18, 11), codexUsage(1500, 0, 150), codexUsage(500, 0, 50));
        writeFile(sessions + "/2026/11/18/rollout-c.jsonl", c);
        // A fork whose parent is gone counts its own last_token_usage, capped by total growth.
        QByteArray d = codexLine("session_meta", isoAt(17, 8), {{"id", "D"}, {"forked_from_id", "gone"}, {"timestamp", isoAt(17, 8)}})
            + codexLine("turn_context", isoAt(17, 8), {{"model", "gpt-5.5"}})
            + tokenCount(isoAt(17, 9), codexUsage(5000, 0, 500), codexUsage(400, 0, 40))
            + tokenCount(isoAt(17, 10), codexUsage(5600, 0, 560), codexUsage(600, 0, 60));
        writeFile(sessions + "/2026/11/17/rollout-d.jsonl", d);

        usage::CodexScanner scanner({sessions, archived});
        const qint64 now = QDateTime(QDate(2026, 11, 20), QTime(23, 0)).toMSecsSinceEpoch();
        const usage::Report report = scanner.scan(now, 30, nullptr);
        QCOMPARE(report.excludedSessions, 1);

        const usage::Day *d19 = findDay(report, 19);
        QVERIFY(d19);
        QCOMPARE(d19->totalTokens, 1100);
        QVERIFY(qFuzzyCompare(*d19->cost, 0.0071));
        const usage::Day *d20 = findDay(report, 20);
        QVERIFY(d20);
        QCOMPARE(d20->models.value("gpt-5.5").totalTokens, 2200);
        QCOMPARE(d20->models.value("gpt-5.5").cached, 1000);
        QCOMPARE(d20->models.value("gpt-6-astra").totalTokens, 301'000);
        QCOMPARE(d20->totalTokens, 303'200);
        QVERIFY(qFuzzyCompare(*d20->cost, 0.0115 + 6.075));
        QVERIFY(!d20->partial);

        const usage::Day *d18 = findDay(report, 18);
        QVERIFY(d18);
        QCOMPARE(d18->totalTokens, 2200 + 550); // P's own 2200 + C's 550 after the fork
        const usage::Day *d17 = findDay(report, 17);
        QVERIFY(d17);
        QCOMPARE(d17->totalTokens, 440 + 660);

        QCOMPARE(report.sessions.size(), 4); // A, C, P, D (B is excluded)
        const auto sessionA = std::find_if(report.sessions.cbegin(), report.sessions.cend(),
                                           [](const usage::Session &s) { return s.id == "A"; });
        QVERIFY(sessionA != report.sessions.cend());
        QCOMPARE(sessionA->totalTokens, 304'300);
        QCOMPARE(sessionA->projectPath, QDir::toNativeSeparators(projectPath));
        QCOMPARE(sessionA->models, (QStringList{"gpt-5.5", "gpt-6-astra"}));
        QCOMPARE(report.sessions.first().id, QString("A")); // newest activity first

        // An unpriced model makes the day partial, never zero-cost.
        writeFile(sessions + "/2026/11/20/rollout-e.jsonl",
                  codexLine("session_meta", isoAt(20, 8), {{"id", "E"}})
                      + codexLine("turn_context", isoAt(20, 8), {{"model", "gpt-9"}})
                      + tokenCount(isoAt(20, 9), codexUsage(100, 0, 10), {}));
        const usage::Report again = scanner.scan(now, 30, nullptr);
        QVERIFY(findDay(again, 20)->partial);
        QCOMPARE(findDay(again, 20)->models.value("gpt-9").unpricedTokens, 110);
        QVERIFY(qFuzzyCompare(*findDay(again, 20)->cost, 0.0115 + 6.075));

        // A fork scanned before its parent log exists is parsed again once the parent shows up,
        // although the fork's own file did not change.
        writeFile(sessions + "/2026/11/16/rollout-f.jsonl",
                  codexLine("session_meta", isoAt(16, 10), {{"id", "F"}, {"forked_from_id", "late"}, {"timestamp", isoAt(16, 10)}})
                      + codexLine("turn_context", isoAt(16, 10), {{"model", "gpt-5.5"}})
                      + tokenCount(isoAt(16, 11), codexUsage(1300, 0, 130), {}));
        const usage::Report beforeParent = scanner.scan(now, 30, nullptr);
        QVERIFY(!findDay(beforeParent, 16)); // cumulative totals only and no baseline yet: left out
        writeFile(sessions + "/2026/11/16/rollout-late.jsonl",
                  codexLine("session_meta", isoAt(16, 8), {{"id", "late"}})
                      + codexLine("turn_context", isoAt(16, 8), {{"model", "gpt-5.5"}})
                      + tokenCount(isoAt(16, 9), codexUsage(1000, 0, 100), {}));
        const usage::Report afterParent = scanner.scan(now, 30, nullptr);
        const usage::Day *d16 = findDay(afterParent, 16);
        QVERIFY(d16);
        QCOMPARE(d16->totalTokens, 1100 + 330); // the parent's own 1100 + F's 330 after the fork
    }

    // parseClaudeFile + reconciledClaudeRows: the final streaming chunk wins, a message logged by a
    // parent and a subagent counts once, incomplete and unpriced requests mark the day partial.
    void sameCurrencyTotalUsesOneRoundingPolicyRegardlessOfBatching() {
        for (const int count : {1, 3, 10, 100, 1000, 10000}) {
            double sum = 0;
            for (int i = 0; i < count; ++i) sum += 1.005 / count;
            QCOMPARE(UsageService::roundedDisplayAmount(sum, 2), 1.01);
        }
        QCOMPARE(UsageService::roundedDisplayAmount(0.004999, 2), 0.0);
        QCOMPARE(UsageService::roundedDisplayAmount(0.005, 2), 0.01);
        QCOMPARE(UsageService::roundedDisplayAmount(112.5, 0), 113.0);
    }

    void verifiedDecemberPricingAndHistoricalBoundaries() {
        using namespace asb::usage;
        const auto priced = [](std::optional<double> value, double expected) {
            return value && qFuzzyCompare(*value, expected);
        };
        for (const QString &model : {QString("openai/gpt-6.3-astra-2026-12-11"), QString("gpt-6.2-astra")}) {
            QVERIFY(priced(codexCostUSD(model, 272'000, 20'000, 10'000), 2.424));
            QVERIFY(priced(codexCostUSD(model, 272'001, 20'000, 10'000), 4.648016));
            QVERIFY(priced(codexPriorityCostUSD(model, 272'001, 20'000, 10'000), 9.296032));
        }
        QVERIFY(priced(codexPriorityCostUSD("gpt-6.2-sol", 100'000, 20'000, 10'000, "2026-12-24"), 0.524));
        QVERIFY(priced(codexCostUSD("gpt-6.1-terra", 272'001, 20'000, 10'000), 0.581002));
        QVERIFY(!codexPriorityCostUSD("gpt-5.5", 272'001, 0, 100));
        QVERIFY(!codexPriorityCostUSD("gpt-6.3-astra-custom", 1000, 0, 100));
        QVERIFY(priced(codexCostUSD("gpt-5.5-pro", 300'000, 0, 1000), 18.27));
        QVERIFY(priced(codexCostUSD("gpt-5.5-pro", 300'000, 100'000, 1000), 18.27));
        QCOMPARE(normalizeCodexModel("openai/gpt-5.6-2026-07-09"), QString("gpt-5.6-sol"));
        for (const QString &day : {QString("2026-08-21"), QString("2026-11-29")}) {
            QVERIFY(priced(codexCostUSD("gpt-5.6", 100'000, 20'000, 10'000, nullptr, day), 0.528));
            QVERIFY(priced(codexPriorityCostUSD("gpt-5.6-sol", 100'000, 20'000, 10'000, day), 1.056));
        }
        QVERIFY(priced(codexCostUSD("gpt-5.6", 100'000, 20'000, 10'000, nullptr, "2026-11-30"), 0.71));
        QVERIFY(!codexPriorityCostUSD("gpt-5.6-sol", 272'001, 0, 100, "2026-08-04"));
        QVERIFY(priced(codexCostUSD("gpt-5.6-terra", 100'000, 20'000, 10'000, nullptr, "2026-07-29"), 0.355));
        QVERIFY(priced(claudeCostUSD("global.anthropic.claude-opus-5-6", 100, 5000, 1000, 200, 50), 0.008));
        QVERIFY(priced(claudeCostUSD("claude-opus-5-5", 100, 5000, 1000, 200, 50, {}, nullptr, true), 0.016));
        QVERIFY(priced(claudeCostUSD("claude-fable-5-2", 100, 5000, 1000, 200, 50, {}, nullptr, true), 0.03));
        QVERIFY(!claudeCostUSD("claude-sonnet-5-6", 100, 5000, 1000, 200, 50, {}, nullptr, true));
        QVERIFY(priced(claudeCostUSD("claude-haiku-5-5", 94'000, 5000, 1000, 200, 50), 0.009615));
        QVERIFY(priced(claudeCostUSD("claude-haiku-5-5", 94'001, 5000, 1000, 200, 50), 0.0480755));
        QVERIFY(priced(claudeCostUSD("claude-sonnet-5-5", 0, 1'000'000, 0, 0, 0, 1'791'331'199'999), 0.2));
        QVERIFY(priced(claudeCostUSD("claude-sonnet-5-5", 0, 1'000'000, 0, 0, 0, 1'791'331'200'000), 0.1));
    }

    void codexUltrafastPricingAtPacificCutoff() {
        using namespace asb::usage;
        constexpr qint64 cutoff = 1'803'888'000'000; // 2027-03-01T08:00:00Z
        const auto priced = [](std::optional<double> value, double expected) {
            return value && qFuzzyCompare(*value, expected);
        };
        QVERIFY(priced(codexUltrafastCostUSD("gpt-6.2-sol", 100'000, 20'000, 10'000, cutoff - 1), 0.786));
        QVERIFY(priced(codexUltrafastCostUSD("gpt-6.2-sol", 100'000, 20'000, 10'000, cutoff), 1.572));
        QVERIFY(priced(codexUltrafastCostUSD("openai/gpt-6.2-astra-2026-11-17", 272'000, 20'000, 10'000,
                                               cutoff - 1), 7.272));
        QVERIFY(priced(codexUltrafastCostUSD("gpt-6.2-astra", 272'001, 20'000, 10'000, cutoff - 1), 13.944048));
        QVERIFY(priced(codexUltrafastCostUSD("gpt-6.2-astra", 272'001, 20'000, 10'000, cutoff), 27.888096));
        QVERIFY(priced(codexUltrafastCostUSD("gpt-6-astra", 100'000, 20'000, 10'000), 7.92));
        QVERIFY(priced(codexUltrafastCostUSD("gpt-6.1-sol", 272'001, 20'000, 10'000), 6.972024));
        QVERIFY(!codexUltrafastCostUSD("gpt-6.2-sol", 100'000, 20'000, 10'000));
        QVERIFY(!codexUltrafastCostUSD("gpt-6.3-astra", 100'000, 20'000, 10'000, cutoff));
        QVERIFY(!codexUltrafastCostUSD("gpt-6.2-sol-custom", 100'000, 20'000, 10'000, cutoff));
    }

    void codexTierChangesOnlyAffectFollowingRequests() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString stamp = "2026-12-24T07:00:00.000Z";
        const auto now = QDateTime::fromString(stamp, Qt::ISODateWithMs).toMSecsSinceEpoch();
        const auto settings = [&](const QString &tier) {
            return codexLine("event_msg", stamp, {{"type","thread_settings_applied"},
                {"thread_settings",QJsonObject{{"service_tier",tier}}}});
        };
        const auto next = [&](const QString &turn) {
            return codexLine("event_msg", stamp, {{"type","task_started"},{"turn_id",turn}})
                + codexLine("turn_context", stamp, {{"model","gpt-6.2-sol"},{"turn_id",turn}});
        };
        const auto use = [&](int index, const QString &tier = {}, const QString &turnID = {}) {
            QJsonObject info{{"total_token_usage", codexUsage(100'000*index,20'000*index,10'000*index)},
                             {"last_token_usage",codexUsage(100'000,20'000,10'000)}};
            if (!tier.isEmpty()) info.insert("service_tier",tier);
            if (!turnID.isEmpty()) info.insert("turn_id", turnID);
            return codexLine("event_msg", stamp, {{"type","token_count"},{"info",info}});
        };
        const auto log = dir.filePath("rollout-tiers.jsonl");
        const auto start = codexLine("session_meta",stamp,{{"id","service-tiers"}})
            + next("t1") + use(1) + settings("priority") + use(2) + next("t2") + use(3);
        writeFile(log,start);
        usage::CodexScanner scanner({dir.path()});
        auto report = scanner.scan(now, 30, nullptr);
        QCOMPARE(report.days.size(), 1);
        QVERIFY(qFuzzyCompare(report.days.first().cost.value_or(-1),1.048));
        const auto resume = codexLine("turn_context", stamp,
            {{"model","gpt-6.2-sol"},{"turn_id","t3"},{"service_tier","ultrafast"}});
        writeFile(log, start + next("t3") + use(4) + resume + use(5) + use(6,"standard")
            + next("t4") + use(7) + settings("default") + next("t5") + use(8) + use(9, {}, "t2"));
        for (int i = 0; i < 2; ++i) {
            report = scanner.scan(now,30,nullptr);
            QCOMPARE(report.days.size(),1);
            QCOMPARE(report.days.first().totalTokens,990'000);
            // Four Standard, three Fast (including delayed t2), two Ultrafast.
            QVERIFY(qFuzzyCompare(report.days.first().cost.value_or(-1),4.192));
        }
    }

    void usageLogsRespectExplicitServiceTiersAndMissingCacheTotals() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = isoAt(20, 9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto codex = dir.filePath("codex/rollout-tier.jsonl");
        const auto turn = codexUsage(100'000, 20'000, 10'000);
        const auto rows = codexLine("session_meta", stamp, {{"id", "tier"}})
            + codexLine("turn_context", stamp, {{"model", "gpt-6.2-sol"}, {"service_tier", "fast"}})
            + tokenCount(stamp, turn, turn)
            + codexLine("turn_context", stamp, {{"model", "gpt-6.2-sol"}, {"service_tier", "standard"}})
            + tokenCount(stamp, codexUsage(200'000, 40'000, 20'000), turn);
        writeFile(codex, rows);
        usage::CodexScanner scanner({dir.filePath("codex")});
        const auto report = scanner.scan(now, 30, nullptr);
        QCOMPARE(report.days.size(), 1);
        QCOMPARE(report.days.first().totalTokens, 220'000);
        QVERIFY(qFuzzyCompare(report.days.first().cost.value_or(-1), 0.786));
        const auto claude = dir.filePath("claude/chat.jsonl");
        const auto message = [&](QString model, QString speed, QString id) {
            QJsonObject usage{{"speed",speed}, {"input_tokens",100}, {"cache_read_input_tokens",5000},
                {"cache_creation",QJsonObject{{"ephemeral_1h_input_tokens",200},{"ephemeral_5m_input_tokens",800}}},
                {"output_tokens",50}};
            return jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","test"},{"requestId",id},
                {"message",QJsonObject{{"model", model},{"id",id},{"usage",usage}}}});
        };
        writeFile(claude, message("claude-opus-5-5","fast","m1") + message("claude-sonnet-5-6","standard","m2")
                              + message("claude-sonnet-5-6","fast","m3"));
        usage::ClaudeScanner chat(QStringList{dir.filePath("claude")});
        const auto result = chat.scan(now,30,nullptr);
        QCOMPARE(result.days.size(),1);
        const auto day = result.days.first();
        QCOMPARE(day.totalTokens,18450);
        QVERIFY(day.partial);
        QVERIFY(qFuzzyCompare(day.models.value("claude-opus-5-5").cost.value_or(-1),0.016));
        QCOMPARE(day.models.value("claude-sonnet-5-6").unpricedTokens,6150);
        QVERIFY(qFuzzyCompare(day.cost.value_or(-1),0.020));
    }

    void codexContextAliasesAndLateTurnsKeepTheirOriginalTier() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = isoAt(20, 9);
        const auto now = QDateTime(QDate(2026,11,20), QTime(22,0)).toMSecsSinceEpoch();
        const auto turn = [&](const QString &id) {
            return codexLine("event_msg", stamp, {{"type","task_started"}, {"turn_id",id}});
        };
        const auto event = [&](const QString &id, const QString &model = {}) {
            QJsonObject info{{"last_token_usage",codexUsage(100,20,10)}};
            if (!model.isEmpty()) info.insert("model_name",model);
            return codexLine("event_msg", stamp, {{"type","token_count"}, {"turn_id",id}, {"info",info}});
        };
        auto log = codexLine("session_meta", stamp, {{"id","alias"}})
            + turn("a") + codexLine("turn_context", stamp, {{"model_name","gpt-6-astra"}}) + event("a")
            + codexLine("event_msg", stamp, {{"type","thread_settings_applied"},
                {"thread_settings", QJsonObject{{"service_tier","priority"}}}})
            + turn("b") + codexLine("turn_context", stamp, {{"info",QJsonObject{{"model_name","gpt-6.1-sol"}}}})
            + event("a") + event("b") + event("a","gpt-6.1-sol");
        writeFile(dir.filePath("rollout-alias.jsonl"), log.trimmed());
        usage::CodexScanner scanner({dir.path()});
        for (int i = 0; i < 2; ++i) {
            const auto report = scanner.scan(now,30,nullptr);
            QVERIFY(!report.readFailed);
            QCOMPARE(report.sessions.size(),1);
            QCOMPARE(report.sessions.first().totalTokens,440);
            QCOMPARE(report.days.size(),1);
            const auto day = report.days.first();
            // A delayed unlabelled event belongs to A. An explicitly labelled
            // event for A uses that request's model and still has A's tier.
            QCOMPARE(day.models.value("gpt-6-astra").totalTokens,220);
            const auto sol = day.models.value("gpt-6.1-sol");
            QCOMPARE(sol.totalTokens,220);
            QVERIFY(qFuzzyCompare(sol.cost.value_or(-1),0.000262 + 0.000524));
            QVERIFY(qFuzzyCompare(report.sessions.first().cost.value_or(-1),0.00264 + 0.000262 + 0.000524));
        }
    }

    void codexReusedPathDoesNotCarryCountsAcrossKnownSessionIds() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto root = dir.filePath("sessions"), path = root + "/x.jsonl";
        const auto stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const auto header = [&](const QString &id) { return codexLine("session_meta",stamp,{{"session_id",id}}); };
        const auto paid = [&](int n) { return tokenCount(stamp,codexUsage(n,0,0),{}); };
        const QByteArray blob(8*1024*1024,'x');
        const auto large = QByteArray("{\"type\":\"event_msg\",\"timestamp\":\"") + stamp.toUtf8()
            + "\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":\"" + blob + "\"}}";
        writeFile(path,header("one") + paid(110));
        UsageService service;
        service.start({root},[] { return QStringList{}; },dir.filePath("cache"),false);
        QTRY_VERIFY(service.hasResult());
        const auto change = [&](const QByteArray &data) {
            writeFile(path,data);
            service.requestScan(true);
            QTRY_VERIFY(!service.scanning());
        };
        change(header("one") + large);
        QVERIFY(service.codex().incompleteTail);
        QCOMPARE(service.codex().sessions.size(),1);
        QCOMPARE(service.codex().sessions.first().totalTokens,110);
        change(header("two") + large);
        QVERIFY(service.codex().incompleteTail && service.codex().sessions.isEmpty() && service.codex().days.isEmpty());
        change(header("two") + paid(90));
        QCOMPARE(service.codex().sessions.first().id,QString("two"));
        const auto newHeader = QByteArray("{\"payload\":{\"instructions\":\"") + blob
            + "\",\"sessionId\":\"three\"},\"type\":\"session_meta\"}\n";
        change(newHeader + paid(75));
        QCOMPARE(service.codex().sessions.first().id,QString("three"));
        QCOMPARE(service.codex().sessions.first().totalTokens,75);
        const auto pending = QByteArray("{\"payload\":{\"info\":{\"total_token_usage\":{");
        change(header("three") + pending);
        QCOMPARE(service.codex().sessions.first().totalTokens,75);
        change(header("four") + pending);
        QVERIFY(!service.hasResult() && service.codex().incompleteTail && service.codex().sessions.isEmpty());
        change(header("four") + paid(160));
        QVERIFY(service.hasResult() && !service.codex().incompleteTail);
        QCOMPARE(service.codex().sessions.first().id,QString("four"));
        QCOMPARE(service.codex().sessions.first().totalTokens,160);
    }

    void codexProjectIdentityAcceptsConsistentAliasesOnly() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto path = dir.filePath("x.jsonl"), project = dir.filePath("project");
        const auto stamp = isoAt(20,9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        usage::CodexScanner scanner({dir.path()});
        for (const auto &key : {"id","session_id","sessionId"}) for (bool outer : {false,true}) {
            QJsonObject row{{"type","session_meta"},{"timestamp",stamp}}, payload{{"cwd",project}};
            (outer ? row : payload).insert(QLatin1String(key),"test");
            row.insert("payload",payload);
            writeFile(path,jsonLine(row) + tokenCount(stamp,codexUsage(100,20,10),{}));
            const auto report = scanner.scan(now,30,nullptr);
            QCOMPARE(report.sessions.size(),1);
            QCOMPARE(report.sessions.first().id,QString("test"));
            QCOMPARE(report.sessions.first().projectPath,QDir::toNativeSeparators(project));
        }
        writeFile(path,codexLine("session_meta",stamp,{{"id","s"},{"sessionId","other"},{"cwd",project}})
            + tokenCount(stamp,codexUsage(100,20,10),{}));
        QVERIFY(scanner.scan(now,30,nullptr).sessions.first().projectPath.isEmpty());
        writeFile(path,codexLine("session_meta",stamp,{{"id","child"},{"session_id","parent"},{"cwd",project}})
            + tokenCount(stamp,codexUsage(100,20,10),{}));
        const auto child = scanner.scan(now,30,nullptr);
        QCOMPARE(child.sessions.first().id,QString("child"));
        QCOMPARE(child.sessions.first().projectPath,QDir::toNativeSeparators(project));
    }

    void oversizedCounterBeforeItsTypeRequiresATrustworthyNextCheckpoint() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto path = dir.filePath("x.jsonl");
        const auto stamp = isoAt(19,9), later = isoAt(20,9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto header = codexLine("session_meta",stamp,{{"id","x"}});
        const auto paid = header + tokenCount(stamp,codexUsage(100,20,10),{});
        const auto interrupted = QByteArray("{\"payload\":{\"info\":{\"total_token_usage\":{\"input_tokens\":125}},"
            "\"rate_limits\":\"") + QByteArray(8*1024*1024,'x');
        usage::CodexScanner scanner({dir.path()});
        writeFile(path,paid);
        QCOMPARE(scanner.scan(now,30,nullptr).days.first().totalTokens,110);
        writeFile(path,header + interrupted);
        const auto kept = scanner.scan(now,30,nullptr);
        QVERIFY(kept.incompleteTail && !kept.readFailed);
        QCOMPARE(kept.days.size(),1);
        QCOMPARE(kept.days.first().totalTokens,110);
        for (bool hasTotal : {false,true}) {
            QJsonObject checkpoint{{"input_tokens",145},{"cached_input_tokens",25}};
            if (hasTotal) checkpoint.insert("total_tokens",160);
            writeFile(path,paid + interrupted + "\",\"type\":\"token_count\"},\"type\":\"event_msg\"}\n"
                + tokenCount(later,checkpoint,{}) + tokenCount(later,codexUsage(170,25,20),{}));
            const auto result = scanner.scan(now,30,nullptr);
            QVERIFY(result.incompleteTail && !result.readFailed);
            QCOMPARE(result.days.size(),hasTotal ? 2 : 1);
            QCOMPARE(result.days.first().totalTokens,110);
            if (hasTotal) {
                QCOMPARE(result.days.last().totalTokens,30);
                QVERIFY(!result.days.last().cost);
            }
        }
    }

    void codexLargeMetadataAndForkSnapshotsUseTheBillingLimit() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto root = dir.filePath("project");
        const auto first = isoAt(19,11), next = isoAt(20,9);
        const auto parent = codexLine("session_meta",first,{{"id","p"},{"cwd",root},
                {"base_instructions",QString(2 * 1024 * 1024 + 100,'a')}})
            + codexLine("turn_context",first,{{"model","gpt-6-astra"}})
            + codexLine("event_msg",first,{{"type","token_count"},{"rate_limits",QString(600 * 1024,'p')},
                {"info",QJsonObject{{"total_token_usage",codexUsage(100,20,10)}}}});
        const auto child = codexLine("session_meta",next,{{"id","c"},{"timestamp",next},{"forked_from_id","p"}})
            + codexLine("turn_context",next,{{"model","gpt-6.1-sol"}})
            + codexLine("event_msg",next,{{"type","token_count"},{"rate_limits",QString(2 * 1024 * 1024 + 200,'c')},
                {"info",QJsonObject{{"total_token_usage",codexUsage(145,25,15)}}}});
        writeFile(dir.filePath("p.jsonl"),parent);
        writeFile(dir.filePath("archive/p.jsonl"),parent);
        writeFile(dir.filePath("child.jsonl"),child.trimmed());
        usage::CodexScanner scanner({dir.path()});
        for (int pass = 0; pass < 2; ++pass) {
            const auto report = scanner.scan(now,30,nullptr);
            QVERIFY(!report.readFailed && !report.incompleteTail);
            QCOMPARE(report.sessions.size(),2);
            QCOMPARE(report.days.size(),2);
            QCOMPARE(report.days.at(0).totalTokens,110);
            QCOMPARE(report.days.at(1).totalTokens,50);
            QCOMPARE(report.sessions.last().id,QString("p"));
            QCOMPARE(report.sessions.last().projectPath,QDir::toNativeSeparators(root));
            QVERIFY(qFuzzyCompare(report.days.at(1).cost.value_or(-1),0.0001305));
        }
    }

    void oversizedCodexCounterKeepsConfirmedUsageAndDoesNotShiftDays() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto path = dir.filePath("usage.jsonl");
        const auto before = isoAt(19,11), today = isoAt(20,9);
        const auto header = codexLine("session_meta",before,{{"id","s"}})
            + codexLine("turn_context",before,{{"model","gpt-6-astra"}});
        const auto paid = header + tokenCount(before,codexUsage(100,20,10),{});
        const auto giant = QByteArray("{\"payload\":{\"rate_limits\":{\"name\":\"") + QByteArray(8*1024*1024,'x')
            + "\"},\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":130}}},"
              "\"timestamp\":\"" + before.toUtf8() + "\",\"type\":\"event_msg\"}";
        writeFile(path,paid);
        usage::CodexScanner scanner({dir.path()});
        QCOMPARE(scanner.scan(now,30,nullptr).days.first().totalTokens,110);
        writeFile(path,header + giant);
        const auto held = scanner.scan(now,30,nullptr);
        QVERIFY(held.incompleteTail && !held.readFailed);
        QCOMPARE(held.days.first().totalTokens,110);
        const auto later = tokenCount(today,codexUsage(145,25,15),{}) + tokenCount(today,codexUsage(170,25,20),{});
        writeFile(path,paid + giant + "\r\n" + later);
        for (int pass = 0; pass < 3; ++pass) {
            if (pass == 2) scanner.clearMemo();
            const auto report = scanner.scan(now,30,nullptr);
            QVERIFY(report.incompleteTail && !report.readFailed);
            QCOMPARE(report.days.size(),2);
            QCOMPARE(report.days.at(0).totalTokens,110);
            QCOMPARE(report.days.at(1).totalTokens,30);
        }
        writeFile(path,paid + tokenCount(before,codexUsage(125,25,15),{}) + later.trimmed());
        const auto repaired = scanner.scan(now,30,nullptr);
        QVERIFY(!repaired.incompleteTail && !repaired.readFailed);
        QCOMPARE(repaired.days.size(),2);
        QCOMPARE(repaired.days.at(0).totalTokens,140);
        QCOMPARE(repaired.days.at(1).totalTokens,50);
    }

    void oversizedCodexMetadataPreservesIdentityAndIgnoresLargeTools() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto stamp = isoAt(20,9);
        const auto x = dir.filePath("original.jsonl"), y = dir.filePath("archive.jsonl");
        const QByteArray pad(8 * 1024 * 1024,'x');
        const auto header = QByteArray("{\"payload\":{\"base_instructions\":{\"text\":\"") + pad
            + "\",\"id\":\"decoy\"},\"id\":\"s\"},\"type\":\"session_meta\"}\n";
        const auto usageLine = tokenCount(stamp,codexUsage(100,20,10),{});
        writeFile(x,header + usageLine);
        writeFile(y,header + usageLine);
        usage::CodexScanner scanner({dir.path()});
        const auto duplicate = scanner.scan(now,30,nullptr);
        QVERIFY(duplicate.incompleteTail && !duplicate.readFailed);
        QCOMPARE(duplicate.sessions.size(),1);
        QCOMPARE(duplicate.sessions.first().id,QString("s"));
        QCOMPARE(duplicate.days.first().totalTokens,110);
        QVERIFY(QFile::remove(y));
        const auto tool = QByteArray("{\"payload\":{\"fake\":{\"type\":\"token_count\"},\"output\":\"") + pad
            + "\\\"type\\\":\\\"token_count\\\"\",\"type\":\"function_call_output\"},\"type\":\"response_item\"}\n";
        const auto context = QByteArray("{\"payload\":{\"content\":\"") + pad
            + "\",\"model\":\"gpt-6.1-sol\"},\"type\":\"turn_context\"}\n";
        writeFile(x,codexLine("session_meta",stamp,{{"id","s"}}) + tool + context + usageLine.trimmed());
        const auto ordinary = scanner.scan(now,30,nullptr);
        QVERIFY(!ordinary.readFailed && !ordinary.incompleteTail);
        QCOMPARE(ordinary.days.first().totalTokens,110);
        QVERIFY(qFuzzyCompare(ordinary.days.first().cost.value_or(-1),0.000262));
    }

    void codexLargeTurnContextCanPutTypeAfterPrompt() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = isoAt(20,9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto context = QByteArray("{\"payload\":{\"content\":\"") + QByteArray(340 * 1024,'x')
            + "\",\"model\":\"gpt-6.2-sol\",\"service_tier\":\"fast\"},\"type\":\"turn_context\"}\n";
        writeFile(dir.filePath("long.jsonl"),codexLine("session_meta",stamp,{{"id","tail-type"}})
            + codexLine("turn_context",stamp,{{"model","gpt-6.1-sol"}}) + context
            + tokenCount(stamp,codexUsage(100'000,20'000,10'000),{}));
        const auto report = usage::CodexScanner({dir.path()}).scan(now,30,nullptr);
        QVERIFY(!report.readFailed);
        QCOMPARE(report.days.size(),1);
        const auto model = report.days.first().models.value("gpt-6.2-sol");
        QCOMPARE(model.totalTokens,110'000);
        QVERIFY(qFuzzyCompare(model.cost.value_or(-1),0.524));
    }

    void codexTruncatedContextKeepsExplicitTierAndIgnoresNestedLabels() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = isoAt(20,9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto context = [](const QByteArray &tier) {
            return QByteArray(R"({"type":"turn_context","payload":{"tools":[{"model":"other","service_tier":"fast"}],"model_name":"gpt-6-astra","turn_id":"a","service_tier":")")
                + tier + R"(","content":")" + QByteArray(2 * 1024 * 1024 + 512,'x') + "\"}}\n";
        };
        auto use = tokenCount(stamp,{},codexUsage(100,20,10));
        writeFile(dir.filePath("large.jsonl"), codexLine("session_meta",stamp,{{"id","large"}})
            + context("ultrafast") + use + context("default") + use.trimmed());
        const auto report = usage::CodexScanner({dir.path()}).scan(now,30,nullptr);
        QVERIFY(!report.readFailed);
        QCOMPARE(report.days.size(),1);
        const auto model = report.days.first().models.value("gpt-6-astra");
        QCOMPARE(model.totalTokens,220);
        QVERIFY(qFuzzyCompare(model.cost.value_or(-1),0.00792 + 0.00132));
    }

    void usageUnfinishedAppendsDoNotBlockOtherCompletedRows() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = isoAt(20,9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto codex = dir.filePath("codex/a.jsonl"), claude = dir.filePath("claude/a.jsonl");
        const auto header = codexLine("session_meta",stamp,{{"id","single"}})
            + codexLine("turn_context", stamp, {{"model","gpt-6-astra"}});
        const auto first = header + tokenCount(stamp, codexUsage(100,20,10),{});
        const auto chat = [&](const QString &id, int count) {
            return jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","chat"},{"requestId",id},
                {"message",QJsonObject{{"id",id},{"model","claude-sonnet-4-6"},
                                       {"usage",QJsonObject{{"input_tokens",count}}}}}});
        };
        const auto one = chat("m1",110);
        writeFile(codex,first);
        writeFile(claude,one);
        usage::CodexScanner x({dir.filePath("codex")});
        usage::ClaudeScanner c(QStringList{dir.filePath("claude")});
        const auto check = [&](qint64 expected) {
            for (const auto &r : {x.scan(now,30,nullptr),c.scan(now,30,nullptr)}) {
                QVERIFY(!r.readFailed);
                QCOMPARE(r.days.size(),1);
                QCOMPARE(r.days.first().totalTokens,expected);
            }
        };
        check(110);
        const auto second = first + tokenCount(stamp,codexUsage(200,40,20),{});
        const auto two = one + chat("m2",110);
        writeFile(codex, second + "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":");
        writeFile(claude, two + "{\"type\":\"assistant\",\"message\":{\"content\":\"writing");
        check(220);
        const auto third = second + tokenCount(stamp,codexUsage(300,60,30),{});
        const auto three = two + chat("m3",110);
        const auto pendingX = QByteArray("{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{");
        const auto pendingC = QByteArray("{\"type\":\"assistant\",\"message\":{\"usage\":{\"input_tokens\":");
        writeFile(codex, third + pendingX);
        writeFile(claude, three + pendingC);
        check(330);
        const auto completed = x.scan(now,30,nullptr);
        QVERIFY(completed.incompleteTail);
        QCOMPARE(completed.days.size(),1);
        QVERIFY(qFuzzyCompare(completed.days.first().cost.value_or(-1),0.00396));
        // A longer replacement that withdrew an earlier row is still unsafe.
        const QByteArray padding(4'096,' ');
        writeFile(codex,first + pendingX + padding);
        writeFile(claude,one + pendingC + padding);
        for (const auto &r : {x.scan(now,30,nullptr),c.scan(now,30,nullptr)}) {
            QVERIFY(r.readFailed);
            QCOMPARE(r.days.size(),1);
            QCOMPARE(r.days.first().totalTokens,330);
        }
        writeFile(codex,third.trimmed());
        writeFile(claude,three.trimmed());
        check(330);
        check(330);

        // Older files without session_meta still have a verified prefix.
        // Looking up their metadata must not mask a safe partial append.
        const auto path = dir.filePath("legacy/rollout.jsonl");
        usage::CodexScanner legacy({dir.filePath("legacy")});
        writeFile(path,first.mid(header.size()));
        const auto verified = legacy.scan(now,30,nullptr);
        QCOMPARE(verified.days.size(),1);
        QCOMPARE(verified.days.first().totalTokens,110);
        writeFile(path,second.mid(header.size()) + pendingX);
        legacy.clearMemo();
        const auto appended = legacy.scan(now,30,nullptr);
        QVERIFY(!appended.readFailed);
        QCOMPARE(appended.days.size(),1);
        QCOMPARE(appended.days.first().totalTokens,220);
    }

    void claudeSkipsGeneratedFilesAndStillReadsSubagents() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = isoAt(20,9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto assistant = [&](const QString &id,int amount) {
            return jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","fixture"},{"requestId",id},
                {"message",QJsonObject{{"id",id},{"model","claude-sonnet-4-6"},
                                       {"usage",QJsonObject{{"input_tokens",amount}}}}}});
        };
        writeFile(dir.filePath("project/main.jsonl"),assistant("main",100));
        writeFile(dir.filePath("project/subagents/worker.jsonl"),assistant("main",100)+assistant("worker",50));
        writeFile(dir.filePath("project/outputs/data.jsonl"),assistant("example",600));
        writeFile(dir.filePath("project/node_modules/sample/test.jsonl"),assistant("other",800));
        const auto report = usage::ClaudeScanner(QStringList{dir.path()}).scan(now,30,nullptr);
        QVERIFY(!report.readFailed);
        QCOMPARE(report.files,2);
        QCOMPARE(report.sessions.size(),1);
        QCOMPARE(report.sessions.first().totalTokens,150);
        QCOMPARE(report.days.size(),1);
        QCOMPARE(report.days.first().models.value("claude-sonnet-4-6").requests,2);
    }

    void earlyUsageRewritePreservesBothRowsAcrossForcedRefresh() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const auto codex = dir.filePath("codex/early.jsonl"), claude = dir.filePath("claude/early.jsonl");
        const auto first = codexLine("session_meta",stamp,{{"id","early"}})
            + codexLine("turn_context",stamp,{{"model","gpt-6-astra"}})
            + tokenCount(stamp,codexUsage(100,20,10),{});
        const auto full = first + tokenCount(stamp,codexUsage(250,50,23),{});
        const auto chat = [&](const QString &id, int count) {
            return jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","chat"},{"requestId",id},
                {"message",QJsonObject{{"id",id},{"model","claude-sonnet-4-6"},
                                       {"usage",QJsonObject{{"input_tokens",count}}}}}});
        };
        const auto one = chat("m1",110), both = one + chat("m2",163);
        writeFile(codex,full);
        writeFile(claude,both);
        UsageService service;
        const QString projects = dir.filePath("claude");
        service.start({dir.filePath("codex")},[projects] { return QStringList{projects}; },dir.filePath("cache"),false);
        QTRY_VERIFY(service.hasResult(true) && service.hasResult());
        const auto check = [&]() {
            for (const auto &report : {service.codex(), service.claude()}) {
                QCOMPARE(report.days.size(),1);
                QCOMPARE(report.days.first().totalTokens,273);
            }
        };
        check();
        for (const auto &end : {QByteArray(), QByteArray("\n"), QByteArray("\r\n")}) {
            const auto padding = end.isEmpty() ? QByteArray() : QByteArray(4096,' ');
            const auto pendingX = padding + "{\"payload\":{\"info\":{\"total_token_usage\":{\"input_tokens\":" + end;
            const auto pendingC = padding + "{\"message\":{\"id\":\"m2\",\"model\":\"clau" + end;
            writeFile(codex,first + pendingX);
            writeFile(claude,one + pendingC);
            for (bool rebuild : {true,false}) {
                service.requestScan(rebuild);
                QTRY_VERIFY(!service.scanning() && service.codex().readFailed && service.claude().readFailed);
                check();
            }
            // A valid append still contains every confirmed row, even after a refresh.
            writeFile(codex,full + pendingX);
            writeFile(claude,both + pendingC);
            service.requestScan(true);
            QTRY_VERIFY(!service.scanning() && !service.codex().readFailed && !service.claude().readFailed);
            check();
            writeFile(codex,full.trimmed());
            writeFile(claude,both.trimmed());
            service.requestScan();
            QTRY_VERIFY(!service.scanning() && !service.codex().readFailed && !service.claude().readFailed);
            check();
        }
        writeFile(codex,{});
        writeFile(claude,{});
        service.requestScan(true);
        QTRY_VERIFY(!service.scanning() && !service.codex().readFailed && !service.claude().readFailed);
        QVERIFY(service.codex().days.isEmpty());
        QVERIFY(service.claude().days.isEmpty());
    }

    void claudeLargeAssistantKeepsUsageAtTheEndAndReplacesStreamingChunks() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto path = dir.filePath("large.jsonl");
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto message = [&](int bytes, int output) {
            return QByteArray("{\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"") + QByteArray(bytes,'x')
                + "\"}],\"id\":\"m\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":100,\"output_tokens\":"
                + QByteArray::number(output) + "}},\"sessionId\":\"s\",\"requestId\":\"r\",\"timestamp\":\""
                + isoAt(20,9).toUtf8() + "\",\"type\":\"assistant\"}";
        };
        const auto early = message(1,10);
        for (const int bytes : {600 * 1024, 2 * 1024 * 1024}) {
            const auto complete = message(bytes,50);
            usage::ClaudeScanner scanner(QStringList{dir.path()});
            writeFile(path,complete);
            const auto cold = scanner.scan(now,30,nullptr);
            QVERIFY(!cold.readFailed && !cold.incompleteTail);
            QCOMPARE(cold.days.size(),1);
            QCOMPARE(cold.days.first().totalTokens,150);
            writeFile(path,early);
            QCOMPARE(scanner.scan(now,30,nullptr).days.first().totalTokens,110);
            writeFile(path,early + "\n" + complete);
            for (int pass = 0; pass < 2; ++pass) {
                if (pass) scanner.clearMemo();
                const auto report = scanner.scan(now,30,nullptr);
                QVERIFY(!report.readFailed && !report.incompleteTail);
                QCOMPARE(report.sessions.size(),1);
                QCOMPARE(report.sessions.first().totalTokens,150);
                QCOMPARE(report.days.first().models.first().requests,1);
                QVERIFY(qFuzzyCompare(report.days.first().cost.value_or(-1),0.00105));
            }
        }
    }

    void oversizedClaudeAssistantIsPartialButToolResultsAreNot() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto path = dir.filePath("large.jsonl");
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto valid = jsonLine({{"timestamp",isoAt(20,9)},{"type","assistant"},{"sessionId","ok"},
            {"message",QJsonObject{{"model","claude-sonnet-4-6"},{"usage",QJsonObject{{"input_tokens",110}}}}}});
        const QByteArray body(8 * 1024 * 1024 + 512,'x');
        const auto large = QByteArray("{\"message\":{\"content\":\"") + body
            + "\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":100}},\"timestamp\":\""
            + isoAt(20,9).toUtf8() + "\",\"type\":\"assistant\"}\n";
        usage::ClaudeScanner scanner(QStringList{dir.path()});
        writeFile(path,large);
        const auto cold = scanner.scan(now,30,nullptr);
        QVERIFY(cold.incompleteTail && !cold.readFailed);
        writeFile(path,large + valid);
        for (int pass = 0; pass < 2; ++pass) {
            const auto report = scanner.scan(now,30,nullptr);
            QVERIFY(report.incompleteTail && !report.readFailed);
            QCOMPARE(report.days.size(),1);
            QCOMPARE(report.days.first().totalTokens,110);
        }
        writeFile(path,large.trimmed());
        const auto held = scanner.scan(now,30,nullptr);
        QVERIFY(held.incompleteTail && !held.readFailed);
        QCOMPARE(held.days.first().totalTokens,110);
        const auto user = QByteArray("{\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"")
            + body + "\\\"type\\\":\\\"assistant\\\"\",\"nested\":{\"type\":\"assistant\"}}]},\"type\":\"user\"}\n";
        writeFile(path,user + valid);
        const auto recovered = scanner.scan(now,30,nullptr);
        QVERIFY(!recovered.incompleteTail && !recovered.readFailed);
        QCOMPARE(recovered.days.first().totalTokens,110);
    }

    void escapedCodexEventsAndCounterNamesRemainBillable() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = isoAt(20,9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        auto data = codexLine("session_meta",stamp,{{"id","escaped"}})
            + codexLine("turn_context",stamp,{{"model","gpt-5.5"}})
            + tokenCount(stamp,codexUsage(100,0,10),{});
        data.replace("session_meta","session\\u005fmeta");
        data.replace("turn_context","turn\\u005fcontext");
        data.replace("token_count","token\\u005fcount");
        data.replace("input_tokens","in\\u0070ut_tokens");
        writeFile(dir.filePath("one.jsonl"),data);
        usage::CodexScanner scanner({dir.path()});
        for (int pass=0; pass<2; ++pass) {
            const auto r = scanner.scan(now,30,nullptr);
            QVERIFY(!r.readFailed);
            QCOMPARE(r.sessions.size(),1);
            QCOMPARE(r.sessions.first().id,QStringLiteral("escaped"));
            QCOMPARE(r.sessions.first().totalTokens,110);
            QCOMPARE(r.days.first().models.firstKey(),QStringLiteral("gpt-5.5"));
        }
    }

    void claudeLineLimitIgnoresLineEndingsAndHandlesEscapedFields_data() {
        QTest::addColumn<QByteArray>("type");
        QTest::addColumn<QByteArray>("ending");
        QTest::addColumn<int>("length");
        QTest::addColumn<bool>("escapedKey");
        QTest::addColumn<bool>("oversized");
        constexpr int limit = 8 * 1024 * 1024;
        const QByteArray normal("assistant"), escaped("assista\\u006et");
        QTest::newRow("LF") << normal << QByteArray("\n") << limit << false << false;
        QTest::newRow("CRLF") << normal << QByteArray("\r\n") << limit << false << false;
        QTest::newRow("CRLF-plus-one") << escaped << QByteArray("\r\n") << (limit + 1) << false << true;
        QTest::newRow("escaped-role") << escaped << QByteArray() << (limit + 1) << true << true;
        QTest::newRow("escaped-user") << QByteArray("us\\u0065r") << QByteArray("\n") << (limit + 1) << true << false;
        QTest::newRow("escaped-usage") << escaped << QByteArray("\n") << 512 << true << false;
    }

    void claudeLineLimitIgnoresLineEndingsAndHandlesEscapedFields() {
        QFETCH(QByteArray, type);
        QFETCH(QByteArray, ending);
        QFETCH(int, length);
        QFETCH(bool, escapedKey);
        QFETCH(bool, oversized);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const QByteArray prefix("{\"message\":{\"content\":\"");
        const auto suffix = QByteArray("\",\"model\":\"claude-sonnet-4-6\",\"")
            + (escapedKey ? "us\\u0061ge" : "usage") + "\":{\"input_tokens\":110}},\"timestamp\":\""
            + isoAt(20,9).toUtf8() + "\",\"" + (escapedKey ? "ty\\u0070e" : "type") + "\":\"" + type + "\"}";
        const auto payload = prefix + QByteArray(length-prefix.size()-suffix.size(),'x') + suffix;
        QCOMPARE(payload.size(),length);
        usage::ClaudeScanner scanner(QStringList{dir.path()});
        writeFile(dir.filePath("edge.jsonl"),payload+ending);
        for (int pass=0; pass<2; ++pass) {
            const auto r = scanner.scan(now,30,nullptr);
            QVERIFY(!r.readFailed);
            QCOMPARE(r.incompleteTail,oversized);
            if (oversized || type.startsWith("us")) QVERIFY(r.days.isEmpty());
            else {
                QCOMPARE(r.days.size(),1);
                QCOMPARE(r.days.first().totalTokens,110);
            }
        }
    }

    void openingUsageAfterMidnightRecognizesAnUnchangedHeldRecord_data() {
        QTest::addColumn<bool>("isClaude");
        QTest::addColumn<bool>("rebuild");
        QTest::newRow("codex") << false << false;
        QTest::newRow("claude") << true << false;
        QTest::newRow("codex-rebuild") << false << true;
        QTest::newRow("claude-rebuild") << true << true;
    }

    void openingUsageAfterMidnightRecognizesAnUnchangedHeldRecord() {
        QFETCH(bool, isClaude);
        QFETCH(bool, rebuild);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString path = dir.filePath("one.jsonl");
        const auto before = QDateTime(QDate(2026,11,20),QTime(23,59)).toMSecsSinceEpoch();
        const auto after = QDateTime(QDate(2026,11,21),QTime(0,1)).toMSecsSinceEpoch();
        const auto stamp = isoAt(20,23,55);
        const QStringList roots{dir.path()};
        usage::CodexScanner codex(roots);
        usage::ClaudeScanner claude(roots);
        const auto record = [&](int output) {
            if (isClaude) return jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","s"},{"requestId","r"},
                {"message",QJsonObject{{"id","m"},{"model","claude-sonnet-4-6"},
                                       {"usage",QJsonObject{{"input_tokens",100},{"output_tokens",output}}}}}});
            return codexLine("session_meta",stamp,{{"id","s"}})
                 + codexLine("turn_context",stamp,{{"model","gpt-5.5"}})
                 + tokenCount(stamp,codexUsage(100,0,output),{});
        };
        const auto scan = [&](qint64 now) {
            return isClaude ? claude.scan(now,30,nullptr) : codex.scan(now,30,nullptr);
        };
        const auto unchanged = [&](qint64 now) {
            return isClaude ? claude.matchesLastScan(now,30,roots) : codex.matchesLastScan(now,30);
        };
        writeFile(path,record(10));
        QCOMPARE(scan(before).sessions.first().totalTokens,110);
        QVERIFY(!unchanged(after)); // Rollover itself still requires a scan.
        writeFile(path,record(5) + QByteArray("{\"timestamp\":\"2026-"));
        if (rebuild) { codex.clearMemo(); claude.clearMemo(); }
        const auto held = scan(after);
        QVERIFY(held.incompleteTail && held.readFailed);
        QCOMPARE(held.sessions.first().totalTokens,110);
        QVERIFY(unchanged(after)); // Opening the page is a passive inventory check.
        QVERIFY(!unchanged(before));
        QVERIFY(scan(after).readFailed); // An explicit retry still reads the unfinished record.
        writeFile(path,record(50));
        QVERIFY(!unchanged(after));
        const auto fixed = scan(after);
        QVERIFY(!fixed.readFailed && !fixed.incompleteTail);
        QCOMPARE(fixed.sessions.first().totalTokens,150);
        QVERIFY(unchanged(after));
    }

    void unfinishedLogRetainsCompletedChunksAcrossLocalMidnight_data() {
        QTest::addColumn<bool>("changeWindow");
        QTest::addColumn<bool>("changeMessageDay");
        QTest::newRow("same-day") << false << false;
        QTest::newRow("message-only") << false << true;
        QTest::newRow("scan-only") << true << false;
        QTest::newRow("both") << true << true;
    }

    void unfinishedLogRetainsCompletedChunksAcrossLocalMidnight() {
        QFETCH(bool, changeWindow);
        QFETCH(bool, changeMessageDay);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto x = dir.filePath("sessions/x.jsonl"), c = dir.filePath("projects/c.jsonl");
        const auto stamp = isoAt(20,23,55);
        const auto next = changeMessageDay ? isoAt(21,0,3) : isoAt(20,23,57);
        const auto before = QDateTime(QDate(2026,11,20),QTime(23,56)).toMSecsSinceEpoch();
        const auto after = QDateTime(QDate(2026,11,21),QTime(0,10)).toMSecsSinceEpoch();
        const auto chunk = [](const QString &time, int output) {
            return jsonLine({{"type","assistant"},{"timestamp",time},{"sessionId","s"},{"requestId","r"},
                {"message",QJsonObject{{"id","m"},{"model","claude-sonnet-4-6"},
                                       {"usage",QJsonObject{{"input_tokens",100},{"output_tokens",output}}}}}});
        };
        const auto initial = codexLine("session_meta",stamp,{{"id","x"}})
            + codexLine("turn_context",stamp,{{"model","gpt-5.5"}})
            + tokenCount(stamp,codexUsage(100,0,10),{});
        const auto completed = initial + tokenCount(next,codexUsage(100,0,50),{});
        const auto streamed = chunk(stamp,10) + chunk(next,50);
        usage::CodexScanner codex({dir.filePath("sessions")});
        usage::ClaudeScanner claude(QStringList{dir.filePath("projects")});
        writeFile(x,initial);
        writeFile(c,chunk(stamp,10));
        const auto firstScan = changeWindow ? before : after;
        QCOMPARE(codex.scan(firstScan,30,nullptr).sessions.first().totalTokens,110);
        QCOMPARE(claude.scan(firstScan,30,nullptr).sessions.first().totalTokens,110);
        for (int step = 0; step < 4; ++step) {
            const bool pending = step != 3;
            if (step == 0 || !pending) {
                writeFile(x,completed + (pending ? QByteArray("{\"payload\":{\"info\":{\"total_token_usage\":{") : QByteArray()));
                writeFile(c,streamed + (pending ? QByteArray("{\"message\":{\"usage\":{") : QByteArray()));
            }
            if (step == 2) { codex.clearMemo(); claude.clearMemo(); }
            const auto cr = claude.scan(after,30,nullptr);
            const auto xr = codex.scan(after,30,nullptr);
            QCOMPARE(cr.sessions.size(),1);
            QCOMPARE(xr.sessions.size(),1);
            QCOMPARE(cr.sessions.first().totalTokens,150);
            QCOMPARE(xr.sessions.first().totalTokens,150);
            QCOMPARE(cr.days.size(),1);
            QCOMPARE(cr.days.first().key,usage::dayKeyFromTimestamp(next));
            QCOMPARE(cr.days.first().models.first().requests,1);
            QVERIFY(qFuzzyCompare(cr.days.first().cost.value_or(-1),0.00105));
            QCOMPARE(cr.incompleteTail,pending);
            QCOMPARE(xr.incompleteTail,pending);
            QVERIFY(!cr.readFailed && !xr.readFailed);
        }
    }

    void interruptedAppendsRetainCacheCorrectionsAndFinalMessageChunks() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = isoAt(20,9);
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto codex = dir.filePath("sessions/one.jsonl"), claude = dir.filePath("projects/one.jsonl");
        const auto pendingX = QByteArray("{\"payload\":{\"info\":{\"total_token_usage\":{");
        const auto pendingC = QByteArray("{\"message\":{\"usage\":{");
        auto middle = codexUsage(109000,0,12000);
        middle["cached_input_tokens"] = QJsonValue::Null;
        const auto first = codexLine("session_meta",stamp,{{"id","x"}})
            + codexLine("turn_context",stamp,{{"model","gpt-5.5"}})
            + tokenCount(stamp,codexUsage(100000,20000,10000),{}) + tokenCount(stamp,middle,{});
        const auto corrected = first + tokenCount(stamp,codexUsage(110000,25000,15000),{});
        const auto chunk = [&](int minute, int output) {
            return jsonLine({{"type","assistant"},{"timestamp",isoAt(20,9,minute)},{"sessionId","s"},{"requestId","r"},
                {"message",QJsonObject{{"id","m"},{"model","claude-sonnet-4-6"},
                                       {"usage",QJsonObject{{"input_tokens",100},{"output_tokens",output}}}}}});
        };
        const auto early = chunk(0,10), final = early + chunk(1,50);
        usage::CodexScanner x({dir.filePath("sessions")});
        usage::ClaudeScanner c(QStringList{dir.filePath("projects")});
        writeFile(codex,first);
        writeFile(claude,early);
        QCOMPARE(x.scan(now,30,nullptr).days.first().totalTokens,121000);
        QCOMPARE(c.scan(now,30,nullptr).days.first().totalTokens,110);
        writeFile(codex,corrected + pendingX);
        writeFile(claude,final + pendingC);
        for (int pass = 0; pass < 2; ++pass) {
            if (pass) { x.clearMemo(); c.clearMemo(); }
            const auto xr = x.scan(now,30,nullptr), cr = c.scan(now,30,nullptr);
            QVERIFY(!xr.readFailed && xr.incompleteTail && !cr.readFailed && cr.incompleteTail);
            QCOMPARE(xr.days.first().totalTokens,125000);
            QCOMPARE(xr.days.first().models.first().cached,25000);
            QVERIFY(qFuzzyCompare(xr.days.first().cost.value_or(-1),0.8875));
            QCOMPARE(cr.days.first().totalTokens,150);
            QCOMPARE(cr.days.first().models.first().requests,1);
            QVERIFY(qFuzzyCompare(cr.days.first().cost.value_or(-1),0.00105));
        }
        // Lowering the previously confirmed cache or output still requires rollback.
        writeFile(codex,first + pendingX);
        writeFile(claude,chunk(2,20) + pendingC);
        const auto heldX = x.scan(now,30,nullptr), heldC = c.scan(now,30,nullptr);
        QVERIFY(heldX.readFailed && heldC.readFailed);
        QCOMPARE(heldX.days.first().totalTokens,125000);
        QCOMPARE(heldC.days.first().totalTokens,150);
        writeFile(codex,corrected.trimmed());
        writeFile(claude,final.trimmed());
        QVERIFY(!x.scan(now,30,nullptr).incompleteTail);
        QVERIFY(!c.scan(now,30,nullptr).incompleteTail);
    }

    void claudeCatalogChangesDoNotHideCompletedRowsBeforeAnInterruptedTail() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime::currentMSecsSinceEpoch();
        const auto stamp = iso(now);
        const auto path = dir.filePath("usage.jsonl");
        const QString model = "claude-review-4-6";
        const auto catalog = [&](int input) {
            const QJsonObject item{{"id",model},{"cost",QJsonObject{{"input",input},{"output",10}}}};
            const QJsonObject provider{{"models",QJsonObject{{model,item}}}};
            return usage::ModelsDevCatalog::fromJson(jsonLine({{"anthropic",provider},{"openai",provider}}));
        };
        const auto free = catalog(0), old = catalog(2), changed = catalog(4);
        QVERIFY(free && old && changed && changed->isPlausible());
        const auto message = [&](const QString &id) {
            return jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","s"},{"requestId",id},
                {"message",QJsonObject{{"id",id},{"model",model},{"usage",QJsonObject{{"input_tokens",1000000}}}}}});
        };
        const auto first = message("a"), both = first + message("b");
        const auto tail = QByteArray("{\"message\":{\"usage\":{");
        for (const usage::ModelsDevCatalog *initial : {&*free, &*old, static_cast<const usage::ModelsDevCatalog *>(nullptr)}) {
            usage::ClaudeScanner scanner(QStringList{dir.path()});
            writeFile(path,first);
            scanner.scan(now,30,initial);
            const auto repriced = scanner.scan(now,30,&*changed);
            QCOMPARE(repriced.days.size(),1);
            QCOMPARE(repriced.days.first().cost.value_or(-1),4.0);
            writeFile(path,both + tail);
            for (int pass = 0; pass < 2; ++pass) {
                if (pass) scanner.clearMemo();
                const auto partial = scanner.scan(now,30,&*changed);
                QVERIFY(!partial.readFailed && partial.incompleteTail);
                QCOMPARE(partial.days.size(),1);
                QCOMPARE(partial.days.first().totalTokens,2000000);
                QCOMPARE(partial.days.first().cost.value_or(-1),8.0);
                QCOMPARE(partial.sessions.size(),1);
                QCOMPARE(partial.sessions.first().cost.value_or(-1),8.0);
            }
            // A real withdrawal still requires the verified rows.
            writeFile(path,first + tail);
            const auto held = scanner.scan(now,30,&*old);
            QVERIFY(held.readFailed && held.incompleteTail);
            QCOMPARE(held.days.first().totalTokens,2000000);
            QCOMPARE(held.days.first().cost.value_or(-1),4.0);
            writeFile(path,both.trimmed());
            const auto recovered = scanner.scan(now,30,&*changed);
            QVERIFY(!recovered.readFailed && !recovered.incompleteTail);
            QCOMPARE(recovered.days.first().cost.value_or(-1),8.0);
        }
    }

    void lowPowerPeriodicTickRespectsTheFirstReadRetry() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto file = dir.filePath("sessions/first.jsonl");
        writeFile(file,"{\"payload\":{\"info\":{\"total_token_usage\":{");
        UsageService service;
        service.setLowPower(true);
        service.start({dir.filePath("sessions")},[] { return QStringList{}; },dir.filePath("cache"),false);
        QTRY_VERIFY(!service.scanning() && service.codex().readFailed);
        QVERIFY(!service.hasResult());
        // Currency changes call the same tick as the 15-second heartbeat.
        service.setCurrency("EUR");
        QVERIFY(!service.scanning());
        writeFile(file,tokenCount(iso(QDateTime::currentMSecsSinceEpoch()),codexUsage(100,0,2),{}));
        service.requestScan(true); // explicit refresh still bypasses the backoff
        QVERIFY(service.scanning());
        QTRY_VERIFY(!service.scanning() && service.hasResult() && !service.codex().readFailed);
        QCOMPARE(service.codex().days.first().totalTokens,102);
    }

    void unfinishedLogDoesNotFreezeIndependentSessions() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime::currentMSecsSinceEpoch();
        const auto stamp = iso(now);
        const auto root = dir.filePath("sessions"), projects = dir.filePath("projects");
        const auto staleX = root + "/stale.jsonl", staleC = projects + "/stale.jsonl";
        const auto codex = [&](const QString &id, int count) {
            return codexLine("session_meta",stamp,{{"id",id}})
                + codexLine("turn_context",stamp,{{"model","gpt-5.5"}})
                + tokenCount(stamp,codexUsage(count,0,0),{});
        };
        const auto claude = [&](const QString &id, int count) {
            return jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId",id},{"requestId",id},
                {"message",QJsonObject{{"id",id},{"model","claude-sonnet-4-6"},
                                       {"usage",QJsonObject{{"input_tokens",count}}}}}});
        };
        const auto active = [&](int count) {
            writeFile(root + "/active.jsonl",codex("active",count));
            writeFile(projects + "/active.jsonl",claude("active",count));
        };
        const auto pendingX = QByteArray("{\"payload\":{\"info\":{\"total_token_usage\":{");
        const auto pendingC = QByteArray("{\"message\":{\"usage\":{");
        const auto start = [&](UsageService &service) {
            service.start({root}, [projects] { return QStringList{projects}; },dir.filePath("cache"),false);
        };
        const auto totals = [](const UsageService &service, qint64 tokens, bool partial) {
            for (const auto &report : {service.codex(),service.claude()}) {
                QCOMPARE(report.incompleteTail,partial);
                QCOMPARE(report.days.size(),1);
                QCOMPARE(report.days.first().totalTokens,tokens);
            }
        };
        active(110);
        writeFile(staleX,codex("stale",55));
        writeFile(staleC,claude("stale",55));
        {
            UsageService service;
            start(service);
            QTRY_VERIFY(service.hasResult() && service.hasResult(true));
            totals(service,165,false);
            writeFile(staleX,pendingX);
            active(330);
            service.requestScan();
            QTRY_VERIFY(!service.scanning());
            QVERIFY(service.codex().incompleteTail);
            QVERIFY(!service.claude().incompleteTail);
            QCOMPARE(service.codex().days.first().totalTokens,385);
            QCOMPARE(service.claude().days.first().totalTokens,385);
            writeFile(staleC,pendingC);
            active(550);
            service.requestScan(true);
            QTRY_VERIFY(!service.scanning());
            totals(service,605,true);
            service.setPaused(true);
            active(770);
            service.setPaused(false);
            QTRY_VERIFY(!service.scanning());
            totals(service,825,true);
        }
        // A new process can only confirm the independent file. Keep its totals
        // visible and the warning active until the interrupted file recovers.
        {
            UsageService service;
            start(service);
            QTRY_VERIFY(service.hasResult() && service.hasResult(true));
            totals(service,770,true);
            active(990);
            service.requestScan(true);
            QTRY_VERIFY(!service.scanning());
            totals(service,990,true);
            writeFile(staleX,codex("stale",55).trimmed());
            writeFile(staleC,claude("stale",55).trimmed());
            service.requestScan();
            QTRY_VERIFY(!service.scanning());
            totals(service,1045,false);
        }
        active(0);
        writeFile(staleX,pendingX);
        writeFile(staleC,pendingC);
        UsageService service;
        start(service);
        QTRY_VERIFY(!service.scanning() && service.codex().readFailed && service.claude().readFailed);
        QVERIFY(!service.hasResult());
        QVERIFY(!service.hasResult(true));
        writeFile(staleX,codex("stale",55) + pendingX);
        writeFile(staleC,claude("stale",55) + pendingC);
        service.requestScan(true);
        QTRY_VERIFY(!service.scanning());
        totals(service,55,true);
        service.requestScan();
        QTRY_VERIFY(!service.scanning());
        totals(service,55,true);
    }

    void incompleteParentAndCopiesKeepWholeReportProtection() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime::currentMSecsSinceEpoch();
        const auto stamp = iso(now);
        const auto parent = codexLine("session_meta",stamp,{{"id","parent"}});
        const auto counts = tokenCount(stamp,codexUsage(50,0,0),{});
        writeFile(dir.filePath("parent.jsonl"),parent + counts + "{\"payload\":{\"info\":{\"total_token_usage\":{");
        writeFile(dir.filePath("other.jsonl"),codexLine("session_meta",stamp,{{"id","other"}}) + counts);
        for (const auto &header : {parent,codexLine("session_meta",stamp,{{"id","child"},
                                      {"timestamp",stamp},{"forked_from_id","parent"}})}) {
            writeFile(dir.filePath("related.jsonl"),header + counts);
            usage::CodexScanner scanner({dir.path()});
            for (int pass = 0; pass < 2; ++pass) {
                const auto report = scanner.scan(now,30,nullptr);
                QVERIFY(report.readFailed);
                QVERIFY(!report.incompleteTail);
            }
        }
    }

    void coldUnknownPrefixesDoNotBlockHistoryButBrokenCountersDo() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto stamp = isoAt(20,9);
        const auto x = dir.filePath("codex/new.jsonl"), c = dir.filePath("claude/new.jsonl");
        const auto header = codexLine("session_meta",stamp,{{"id","fixture"}})
            + codexLine("turn_context",stamp,{{"model","gpt-6-astra"}});
        const auto incompleteX = QByteArray("{\"payload\":{\"info\":{\"last_token_usage\":{");
        const auto incompleteC = QByteArray("{\"message\":{\"usage\":{");
        const auto sample = [&]() {
            return QList<usage::Report>{
                usage::CodexScanner({dir.filePath("codex")}).scan(now,30,nullptr),
                usage::ClaudeScanner(QStringList{dir.filePath("claude")}).scan(now,30,nullptr)
            };
        };
        writeFile(x,"{\"timestamp\":\"2026");
        writeFile(c,"{\"message\":{\"id\":\"m");
        for (const auto &report : sample()) QVERIFY(!report.readFailed);
        writeFile(x,header + incompleteX);
        writeFile(c,incompleteC);
        for (const auto &report : sample()) QVERIFY(report.readFailed);
        writeFile(x,header + incompleteX + "\n" + tokenCount(stamp,codexUsage(100,20,10),{}).trimmed());
        writeFile(c,incompleteC + "\n" + jsonLine({{"type","assistant"},{"timestamp",stamp},
            {"message",QJsonObject{{"model","claude-sonnet-4-6"},{"usage",QJsonObject{{"input_tokens",110}}}}}}).trimmed());
        for (const auto &report : sample()) {
            QVERIFY(!report.readFailed);
            QCOMPARE(report.days.size(),1);
            QCOMPARE(report.days.first().totalTokens,110);
        }
    }

    void brokenLastRecordDoesNotEraseConfirmedTotals() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const auto codex = dir.filePath("codex/rollout-tail.jsonl"), claude = dir.filePath("claude/tail.jsonl");
        const auto header = codexLine("session_meta", stamp, {{"id","tail"}})
            + codexLine("turn_context", stamp, {{"model","gpt-5.5"}});
        const auto logs = header + tokenCount(stamp, codexUsage(100,20,10), {});
        const auto chat = jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","chat"},
            {"message",QJsonObject{{"model","claude-sonnet-4-6"},{"usage",QJsonObject{{"input_tokens",120}}}}}});
        writeFile(codex, logs);
        writeFile(claude, chat);
        UsageService service;
        const QString projects = dir.filePath("claude");
        service.start({dir.filePath("codex")}, [projects] { return QStringList{projects}; }, dir.filePath("cache"), false);
        QTRY_VERIFY(service.hasResult(true) && service.hasResult());
        for (const auto &end : {QByteArray(), QByteArray("\n")}) {
            writeFile(codex, header + R"({"type":"event_msg","payload":{"type":"token_count","info":{)" + end);
            writeFile(claude, R"({"type":"assistant","message":{"usage":{"input_tokens":)" + end);
            service.requestScan(true);
            QTRY_VERIFY(!service.scanning() && service.codex().readFailed && service.claude().readFailed);
            QCOMPARE(service.codex().days.size(),1);
            QCOMPARE(service.claude().days.size(),1);
            QCOMPARE(service.codex().days.first().totalTokens,110);
            QCOMPARE(service.claude().days.first().totalTokens,120);
            writeFile(codex, logs.trimmed());
            writeFile(claude, chat.trimmed());
            service.requestScan(true);
            QTRY_VERIFY(!service.scanning() && !service.codex().readFailed && !service.claude().readFailed);
        }
    }

    void codexDivergentEmptyCopyDoesNotDiscardUsage() {
        QTemporaryDir dir;
        const auto ts = isoAt(20, 9);
        const auto header = codexLine("session_meta", ts, {{"id", "same"}});
        const auto counts = tokenCount(ts, codexUsage(250, 0, 50), {});
        const auto good = header + codexLine("turn_context", ts, {{"model","gpt-5.5"}}) + counts;
        writeFile(dir.filePath("rollout-good.jsonl"), good);
        const auto empty = dir.filePath("rollout-empty.jsonl");
        const auto interrupted = header + codexLine("event_msg", ts, {{"type","token_count"},{"info",QJsonValue::Null}});
        writeFile(empty, interrupted);
        usage::CodexScanner scanner({dir.path()});
        const auto now = QDateTime(QDate(2026,11,20),QTime(23,0)).toMSecsSinceEpoch();
        const auto report = scanner.scan(now,30,nullptr);
        QCOMPARE(report.excludedSessions,0);
        QCOMPARE(report.days.size(),1);
        QCOMPARE(report.days.first().totalTokens,300LL);
        for (const auto &tail : {QByteArray("{broken}\n"), QByteArray("{"), counts}) {
            writeFile(empty, interrupted + tail);
            QCOMPARE(scanner.scan(now,30,nullptr).excludedSessions,1);
        }
    }

    void claudeCrossFileChunksRequireTheSameRequestAndNondecreasingOutput() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const auto part = [&](int minute, int output, int input = 100, bool sidechain = false) {
            return jsonLine({{"timestamp",isoAt(20,9,minute)},{"type","assistant"},{"sessionId","s"},{"requestId","r"},
                {"isSidechain",sidechain},{"message",QJsonObject{{"id","m"},{"model","claude-sonnet-4-6"},
                    {"usage",QJsonObject{{"input_tokens",input},{"output_tokens",output}}}}}});
        };
        usage::ClaudeScanner scanner(QStringList{dir.path()});
        const auto compare = [&](const QByteArray &a, const QByteArray &b, qint64 expected) {
            writeFile(dir.filePath("a.jsonl"),a);
            writeFile(dir.filePath("b.jsonl"),b);
            const auto report = scanner.scan(now,30,nullptr);
            QCOMPARE(report.days.size(),1);
            QCOMPARE(report.days.first().models.first().requests,1);
            QCOMPARE(report.days.first().totalTokens,expected);
            QCOMPARE(report.sessions.size(),1);
            QCOMPARE(report.sessions.first().totalTokens,expected);
            if (expected == 150) QVERIFY(qFuzzyCompare(report.sessions.first().cost.value_or(-1),0.00105));
        };
        for (int later : {0,1}) {
            compare(part(0,5),part(later,50),150);
            compare(part(later,50),part(0,5),150);
        }
        // Decreases could be corrections. Preserve source precedence.
        compare(part(1,5),part(0,50),105);
        compare(part(0,50),part(1,5),150);
        compare(part(0,5),part(1,50,105),105);
        compare(part(0,5),part(1,50,100,true),105);
        writeFile(dir.filePath("subagents/child.jsonl"),part(2,90));
        compare(part(0,5),part(1,50),150);
    }

    void claudeGroupsNestedSessionProjectsOnColdAndWarmReads() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime(QDate(2026,11,20),QTime(22,0)).toMSecsSinceEpoch();
        const QJsonObject meta{{"sessionId","meta"}};
        const auto assistant = [&](const QString &id, int tokens, QJsonObject record) {
            record["type"] = "assistant";
            record["timestamp"] = isoAt(20,9);
            record["cwd"] = dir.filePath("work/" + id);
            record["requestId"] = id;
            record["message"] = QJsonObject{{"id",id},{"model","claude-sonnet-4-6"},
                {"metadata",QJsonObject{{"sessionId","inner"}}},{"usage",QJsonObject{{"input_tokens",tokens}}}};
            return jsonLine(record);
        };
        // Conflicting aliases must not give a later session an earlier project's path.
        QByteArray data(" \r\n\r\n");
        data += assistant("top",10,{{"sessionId","top"},{"session_id","snake"},{"metadata",meta}});
        data += assistant("snake",20,{{"session_id","snake"},{"metadata",meta}});
        data += assistant("meta",30,{{"metadata",meta}});
        data += assistant("inner",40,{});
        writeFile(dir.filePath("mixed.jsonl"),data);
        writeFile(dir.filePath("late.jsonl"),QByteArray(65'536,' ') + '\n' +
                  assistant("late",50,{{"metadata",QJsonObject{{"sessionId","late"}}}}).trimmed());
        usage::ClaudeScanner scanner(QStringList{dir.path()});
        const QMap<QString,qint64> expected{{"top",10},{"snake",20},{"meta",30},{"inner",40},{"late",50}};
        for (int pass = 0; pass < 2; ++pass) {
            const auto report = scanner.scan(now,30,nullptr);
            QVERIFY(!report.readFailed);
            QCOMPARE(report.days.size(),1);
            QCOMPARE(report.days.first().totalTokens,150);
            QCOMPARE(report.sessions.size(),expected.size());
            for (const auto &session : report.sessions) {
                QCOMPARE(session.totalTokens,expected.value(session.id));
                const auto path = session.id == "late" ? QString() : QDir::toNativeSeparators(dir.filePath("work/" + session.id));
                QCOMPARE(session.projectPath,path);
            }
        }
    }

    void claudeAnonymousAndBlankSessionProjects_data() {
        QTest::addColumn<bool>("blankAlias");
        QTest::newRow("anonymous") << false;
        QTest::newRow("blank-before-metadata") << true;
    }

    void claudeAnonymousAndBlankSessionProjects() {
        QFETCH(bool, blankAlias);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime::currentDateTimeUtc();
        const QString path = dir.filePath("mixed.jsonl");
        const auto row = [&](const QString &id, int tokens, const QString &project) {
            QJsonObject record{{"type","assistant"},{"timestamp",now.toString(Qt::ISODateWithMs)},
                {"requestId",id},{"cwd",dir.filePath(project)},
                {"message",QJsonObject{{"id",id},{"model","claude-sonnet-4-6"},
                    {"usage",QJsonObject{{"input_tokens",tokens}}}}}};
            if (id == "first") record["sessionId"] = "one";
            else if (blankAlias) {
                record["sessionId"] = "   ";
                record["metadata"] = QJsonObject{{"sessionId","two"}};
            }
            return jsonLine(record);
        };
        usage::ClaudeScanner scanner(QStringList{dir.path()});
        const auto check = [&](const QString &project, qint64 tokens) {
            const auto report = scanner.scan(now.toMSecsSinceEpoch(),30,nullptr);
            QVERIFY(!report.readFailed);
            QCOMPARE(report.days.size(),1);
            QCOMPARE(report.days.first().totalTokens,10 + tokens);
            QCOMPARE(report.sessions.size(),2);
            for (const auto &session : report.sessions) {
                const bool first = session.id == "one";
                QCOMPARE(session.id,first ? QStringLiteral("one") : (blankAlias ? QStringLiteral("two") : path));
                QCOMPARE(session.totalTokens,first ? 10 : tokens);
                QCOMPARE(session.projectPath,QDir::toNativeSeparators(dir.filePath(first ? QStringLiteral("A") : project)));
            }
        };
        for (const auto &project : {QStringLiteral("B"),QStringLiteral("C")}) {
            writeFile(path,row("first",10,"A") + row("second",20,project));
            QFile file(path);
            QVERIFY(file.open(QIODevice::ReadWrite));
            QVERIFY(file.setFileTime(now,QFileDevice::FileModificationTime));
            file.close();
            check(project,20); // Cold read, then same-size rewrite with the original mtime.
            if (project == "B") check(project,20); // Warm memo.
        }
        append(path,row("third",30,"C"));
        check("C",50);
    }

    void claudeUsageScanReconcilesMessages() {
        QTemporaryDir dir;
        const QString projects = dir.path() + "/claude/projects";
        const auto assistant = [](const QString &ts, const QString &id, const QString &request, const QString &model,
                                  const QJsonObject &usageObject, bool stopNull = false) {
            QJsonObject message{{"id", id}, {"model", model}, {"usage", usageObject}};
            if (stopNull) message.insert("stop_reason", QJsonValue::Null);
            return jsonLine({{"type", "assistant"}, {"timestamp", ts}, {"sessionId", "S1"}, {"requestId", request},
                             {"message", message}});
        };
        const QJsonObject m1Partial{{"input_tokens", 100}, {"cache_creation_input_tokens", 1000},
                                    {"cache_creation", QJsonObject{{"ephemeral_1h_input_tokens", 200}}},
                                    {"cache_read_input_tokens", 5000}, {"output_tokens", 10}};
        QJsonObject m1Final = m1Partial;
        m1Final.insert("output_tokens", 50);
        const QString projectPath = dir.filePath("work/beta");
        QByteArray main = jsonLine({{"type", "user"}, {"sessionId", "S1"}, {"cwd", projectPath}, {"timestamp", isoAt(20, 9)}});
        main += assistant(isoAt(20, 9, 1), "m1", "r1", "claude-sonnet-4-5", m1Partial);
        main += assistant(isoAt(20, 9, 2), "m1", "r1", "claude-sonnet-4-5", m1Final);
        main += assistant(isoAt(20, 9, 3), "m2", "r2", "claude-opus-4-1", {{"input_tokens", 10}, {"output_tokens", 5}});
        main += assistant(isoAt(20, 9, 4), "m3", "r3", "claude-opus-4-1", {{"input_tokens", 7}}, true);
        main += assistant(isoAt(20, 9, 5), "m4", "r4", "claude-unknown-9", {{"input_tokens", 100}, {"output_tokens", 100}});
        writeFile(projects + "/proj/s1.jsonl", main);
        writeFile(projects + "/proj/s1/subagents/agent-x.jsonl",
                  assistant(isoAt(20, 9, 2), "m1", "r1", "claude-sonnet-4-5", m1Final));

        usage::ClaudeScanner scanner({projects});
        const qint64 now = QDateTime(QDate(2026, 11, 20), QTime(23, 0)).toMSecsSinceEpoch();
        const usage::Report report = scanner.scan(now, 30, nullptr);
        const usage::Day *day = findDay(report, 20);
        QVERIFY(day);
        QCOMPARE(day->models.value("claude-sonnet-4-5").totalTokens, 6150); // counted once, final chunk
        QCOMPARE(day->models.value("claude-opus-4-1").totalTokens, 15);
        QCOMPARE(day->models.value("claude-opus-4-1").incomplete, 1);
        QCOMPARE(day->incomplete, 1);
        QCOMPARE(day->totalTokens, 6150 + 15 + 200);
        QVERIFY(qFuzzyCompare(*day->cost, 0.00675 + 0.000525));
        QVERIFY(!day->models.value("claude-unknown-9").cost);
        QVERIFY(day->partial);
        QCOMPARE(report.sessions.size(), 1);
        QCOMPARE(report.sessions.first().projectPath, QDir::toNativeSeparators(projectPath));
        QCOMPARE(report.sessions.first().totalTokens, 6365);

        // Default roots are looked up on every scan: a Claude desktop session started later is found.
        {
            QTemporaryDir appData;
            const QString homeDir = appData.path() + "/home";
            usage::ClaudeScanner live([homeDir, base = appData.path()] {
                return usage::ClaudeScanner::defaultRoots(homeDir, "", base);
            });
            QVERIFY(!findDay(live.scan(now, 30, nullptr), 20));
            writeFile(appData.path() + "/Claude/claude-code-sessions/u1/.claude/projects/p/s.jsonl",
                      assistant(isoAt(20, 10), "d1", "rd1", "claude-opus-4-1", {{"input_tokens", 4}, {"output_tokens", 1}}));
            const usage::Report later = live.scan(now, 30, nullptr);
            QVERIFY(findDay(later, 20));
            QCOMPARE(findDay(later, 20)->totalTokens, 5);
        }

        const QStringList roots = usage::ClaudeScanner::defaultRoots("C:/Users/me", "", "");
        QCOMPARE(roots, (QStringList{"C:/Users/me/.config/claude/projects", "C:/Users/me/.claude/projects"}));
        QCOMPARE(usage::ClaudeScanner::defaultRoots("C:/Users/me", "D:/profile", ""), QStringList{"D:/profile/projects"});
    }

    // A history file that cannot be read (locked mid-write) is not cached as empty: the last good
    // rows stand in, and the next scan reads it again although its size and time are unchanged.
    void usageScanRetriesHistoryItCouldNotRead() {
#ifdef Q_OS_WIN
        QTemporaryDir dir;
        const QString projects = dir.path() + "/claude/projects";
        const QString path = projects + "/proj/s1.jsonl";
        const auto assistant = [](int minute, const QString &id, qint64 input) {
            const QJsonObject message{{"id", id}, {"model", "claude-opus-4-1"},
                                      {"usage", QJsonObject{{"input_tokens", input}, {"output_tokens", 0}}}};
            return jsonLine({{"type", "assistant"}, {"timestamp", isoAt(20, 9, minute)}, {"sessionId", "S1"},
                             {"requestId", "r-" + id}, {"message", message}});
        };
        writeFile(path, assistant(1, "m1", 10));
        usage::ClaudeScanner scanner({projects});
        const qint64 now = QDateTime(QDate(2026, 11, 20), QTime(23, 0)).toMSecsSinceEpoch();
        const usage::Report first = scanner.scan(now, 30, nullptr);
        QVERIFY(findDay(first, 20));
        QCOMPARE(findDay(first, 20)->totalTokens, 10);

        append(path, assistant(2, "m2", 5));
        const std::wstring nativePath = QDir::toNativeSeparators(path).toStdWString();
        HANDLE lock = CreateFileW(nativePath.c_str(), GENERIC_READ, 0, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        QVERIFY(lock != INVALID_HANDLE_VALUE);
        bool readOk = true;
        usage::ClaudeScanner::parseFile(path, usage::DayRange::lastDays(now, 30), nullptr, &readOk);
        QVERIFY(!readOk);
        bool codexReadOk = true;
        usage::CodexScanner::parseFile(path, usage::DayRange::lastDays(now, 30), {}, &codexReadOk);
        QVERIFY(!codexReadOk);
        const usage::Report locked = scanner.scan(now, 30, nullptr);
        CloseHandle(lock);
        QVERIFY(findDay(locked, 20));
        QCOMPARE(findDay(locked, 20)->totalTokens, 10); // the last good parse, not an empty file

        const usage::Report reread = scanner.scan(now, 30, nullptr);
        QVERIFY(findDay(reread, 20));
        QCOMPARE(findDay(reread, 20)->totalTokens, 15);
#endif
    }

    void quotaServiceDropsResultsAfterCredentialChange_data() {
        QTest::addColumn<bool>("useCookie");
        QTest::newRow("external Codex login") << false;
        QTest::newRow("replaced manual cookie") << true;
    }

    void quotaServiceDropsResultsAfterCredentialChange() {
        QFETCH(bool, useCookie);
        QTemporaryDir dir;
        const QString authPath = dir.filePath("codex/auth.json");
        const auto login = [](const QString &account) {
            return QJsonDocument(QJsonObject{
                {"tokens", QJsonObject{{"account_id", account}, {"access_token", account}}},
                {"last_refresh", iso(QDateTime::currentMSecsSinceEpoch())}
            }).toJson();
        };
        if (!useCookie) writeFile(authPath, login("fixture-a"));
        const auto entered = std::make_shared<QSemaphore>();
        const auto release = std::make_shared<QSemaphore>();
        const auto requests = std::make_shared<std::atomic<int>>(0);
        QuotaService service(dir.filePath("data"), dir.filePath("home"), nullptr,
            [entered, release, requests, useCookie](const quota::HttpRequest &request) {
                if (!request.url.path().endsWith("/usage")) return quota::HttpResponse{404, {}, {}};
                const auto oldHeader = useCookie ? qMakePair(QByteArray("Cookie"), QByteArray("session=fixture-a"))
                                                 : qMakePair(QByteArray("Authorization"), QByteArray("Bearer fixture-a"));
                if (!request.headers.contains(oldHeader)) return quota::HttpResponse{};
                if (++*requests == 2) {
                    entered->release();
                    release->tryAcquire(1, 5000);
                }
                return quota::HttpResponse{200, R"({"rate_limit":{"primary_window":{
                    "used_percent":42,"reset_at":1800000000,"limit_window_seconds":18000}}})", {}};
            });
        const auto unblock = qScopeGuard([&] { release->release(); });
        service.setCodexHome(dir.filePath("codex"));
        if (useCookie) {
            service.setCookieMode("manual");
            QVERIFY(service.setCookie("session=fixture-a"));
        }
        const auto state = [&] { return service.codex(codexauth::fingerprint(codexauth::readAuthData(authPath))); };
        service.start(true);
        QTRY_VERIFY(state().hasResult);

        service.refreshCodex();
        QVERIFY(entered->tryAcquire(1, 2000));
        bool displayedOldQuota = false;
        const auto updates = connect(&service, &QuotaService::changed, this, [&] { displayedOldQuota |= state().hasResult; });
        const auto disconnectUpdates = qScopeGuard([&] { disconnect(updates); });
        if (useCookie) QVERIFY(service.setCookie("session=fixture-b"));
        else writeFile(authPath, login("fixture-b"));
        QVERIFY(!state().hasResult);
        QCOMPARE(state().updatedAtMs, 0);
        release->release();
        QTRY_VERIFY(!state().fetching && state().error == (useCookie ? "noCredentials" : "network"));
        QVERIFY(!displayedOldQuota);
    }

    void claudeQuotaDropsInFlightResultAfterExternalAccountSwitch() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QMap<QByteArray, QByteArray> environment{{"CLAUDE_CONFIG_DIR", dir.path().toUtf8()},
            {"APPDATA", dir.filePath("appdata").toUtf8()}, {"PATH", dir.filePath("bin").toUtf8()}};
        QMap<QByteArray, QByteArray> original;
        for (auto it = environment.cbegin(); it != environment.cend(); ++it) {
            original.insert(it.key(), qgetenv(it.key()));
            qputenv(it.key(), it.value());
        }
        const auto restore = qScopeGuard([&] {
            for (auto it = original.cbegin(); it != original.cend(); ++it) {
                if (it.value().isNull()) qunsetenv(it.key());
                else qputenv(it.key(), it.value());
            }
        });
        const QString path = dir.filePath(".credentials.json");
        writeFile(path, R"({"claudeAiOauth":{"accessToken":"fixture-a","subscriptionType":"plan-a"}})");
        const auto entered = std::make_shared<QSemaphore>();
        const auto release = std::make_shared<QSemaphore>();
        const auto calls = std::make_shared<std::atomic<int>>(0);
        QuotaService service(dir.filePath("data"), dir.filePath("home"), nullptr,
            [entered, release, calls](const quota::HttpRequest &request) {
                if (request.url.path() != "/api/oauth/usage") return quota::HttpResponse{404, {}, {}};
                if (++*calls == 1) {
                    entered->release();
                    if (!release->tryAcquire(1, 5000)) return quota::HttpResponse{};
                }
                return quota::HttpResponse{200, R"({"five_hour":{"utilization":42}})", {}};
            });
        const auto unblock = qScopeGuard([&] { release->release(); });
        service.setCodexHome(dir.filePath("codex"));
        service.start(true);
        service.refreshClaude();
        QCOMPARE(service.claude().error, QString("consentRequired"));
        QCOMPARE(calls->load(), 0);
        service.setClaudeConsent(true);
        QVERIFY(entered->tryAcquire(1, 2000));
        bool publishedOldQuota = false;
        const auto updates = connect(&service, &QuotaService::changed, &service, [&] {
            publishedOldQuota |= service.claude().hasResult && service.claude().result.usage.plan == "plan-a";
        });
        const auto disconnectUpdates = qScopeGuard([&] { disconnect(updates); });
        writeFile(path, R"({"claudeAiOauth":{"accessToken":"fixture-b","subscriptionType":"plan-b"}})");
        release->release();
        QTRY_VERIFY(service.claude().hasResult && service.claude().result.usage.plan == "plan-b");
        QVERIFY(!publishedOldQuota);

        // The poll also clears a previously published result when Claude Code signs out.
        service.setPaused(true);
        QVERIFY(QFile::remove(path));
        QTRY_VERIFY(!service.claude().hasResult);
        QCOMPARE(service.claude().updatedAtMs, 0);
        QCOMPARE(calls->load(), 2);
    }

    void claudeSessionEditsKeepOAuthBackoff() {
        QTemporaryDir dir;
        const auto original = qgetenv("CLAUDE_CONFIG_DIR");
        const auto originalPath = qgetenv("PATH");
        qputenv("CLAUDE_CONFIG_DIR", dir.path().toUtf8());
        qputenv("PATH", dir.path().toUtf8());
        const auto restore = qScopeGuard([&] {
            if (original.isNull()) qunsetenv("CLAUDE_CONFIG_DIR"); else qputenv("CLAUDE_CONFIG_DIR", original);
            qputenv("PATH", originalPath);
        });
        writeFile(dir.filePath(".credentials.json"), R"({"claudeAiOauth":{"accessToken":"fixture"}})");
        std::atomic<int> requests = 0;
        QuotaService service(dir.filePath("data"), dir.path(), nullptr, [&](const quota::HttpRequest &r) {
            if (r.url.path() == "/api/oauth/usage") ++requests;
            return quota::HttpResponse{429, {}, {{"retry-after", "600"}}};
        });
        service.setCodexHome(dir.filePath("codex"));
        service.setClaudeSource("automatic");
        service.setClaudeConsent(true);
        service.start(true);
        QTRY_COMPARE(service.claude().error, QString("rateLimited"));
        const auto deadline = service.claude().retryAfterMs;
        QVERIFY(service.setClaudeSession("fixture-web"));
        service.setClaudeSource("oauth");
        service.refreshClaude();
        QCOMPARE(service.claude().retryAfterMs, deadline);
        QVERIFY(!service.claude().fetching);
        QCOMPARE(requests.load(), 1);
    }

    void claudeWebOrganizationSwitchClearsPreviousRateLimit() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        QuotaService service(dir.filePath("data"), dir.filePath("home"), nullptr, [](const quota::HttpRequest &request) {
            if (request.url.path() == "/api/organizations")
                return quota::HttpResponse{200, R"([{"uuid":"org-a","name":"A"},{"uuid":"org-b","name":"B"}])", {}};
            if (request.url.path() == "/api/organizations/org-a/usage")
                return quota::HttpResponse{429, {}, {{"retry-after", "600"}}};
            if (request.url.path() == "/api/organizations/org-b/usage")
                return quota::HttpResponse{200, R"({"five_hour":{"utilization":24}})", {}};
            return quota::HttpResponse{404, {}, {}};
        });
        service.setCodexHome(dir.filePath("codex"));
        service.setClaudeSource("web");
        service.setClaudeOrganization("org-a");
        QVERIFY(service.setClaudeSession("sessionKey=fixture-web"));
        service.start(true);
        QTRY_COMPARE(service.claude().error, QString("rateLimited"));
        QVERIFY(service.claude().retryAfterMs > QDateTime::currentMSecsSinceEpoch());
        service.setClaudeOrganization("org-b");
        QTRY_VERIFY(service.claude().hasResult);
        QCOMPARE(service.claude().result.usage.organization, QString("B"));
        QCOMPARE(service.claude().retryAfterMs, 0);
    }

    void codexUsageScansNewDirectoryImmediatelyAfterResume() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const auto rollout = [&](const QString &id) {
            return codexLine("session_meta", stamp, {{"id", id}, {"timestamp", stamp}})
                + codexLine("turn_context", stamp, {{"model", "gpt-5.5"}})
                + tokenCount(stamp, codexUsage(10, 0, 2), codexUsage(10, 0, 2));
        };
        writeFile(dir.filePath("old/rollout-a.jsonl"), rollout("fixture-a"));
        writeFile(dir.filePath("new/rollout-b.jsonl"), rollout("fixture-b"));
        UsageService service;
        service.setLowPower(true);
        service.start({dir.filePath("old")}, [] { return QStringList(); }, dir.filePath("cache"), false);
        QTRY_COMPARE(service.codex().sessions.size(), 1);
        QCOMPARE(service.codex().sessions.first().id, QString("fixture-a"));
        service.setPaused(true);
        service.setCodexRoots({dir.filePath("new")});
        QVERIFY(service.codex().sessions.isEmpty());
        QVERIFY(!service.hasResult());
        QVERIFY(service.hasResult(true));
        QVERIFY(!service.scanning());
        service.setPaused(false);
        QTRY_COMPARE(service.codex().sessions.size(), 1);
        QCOMPARE(service.codex().sessions.first().id, QString("fixture-b"));
    }

    void largeUsageFileChangedOutsideSamplesWithOriginalWriteTime() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto now = QDateTime::currentDateTimeUtc();
        const auto ms = now.toMSecsSinceEpoch();
        const auto stamp = iso(ms);
        for (bool claude : {false, true}) {
            const auto root = dir.filePath(claude ? "projects" : "sessions");
            const auto fileName = root + (claude ? "/chat.jsonl" : "/rollout-1.jsonl");
            const auto padding = jsonLine({{"type", "user"}, {"text", QString(16000, 'x')}});
            auto fixture = [&](int input) {
                QByteArray bytes;
                if (!claude) {
                    bytes = codexLine("session_meta", stamp, {{"id", "first"}})
                        + codexLine("turn_context", stamp, {{"model", "gpt-5.5"}});
                }
                // Only the counter in the first quarter of the file changes.
                bytes += padding;
                bytes += claude
                    ? jsonLine({{"type", "assistant"}, {"sessionId", "first"}, {"timestamp", stamp},
                                {"message", QJsonObject{{"id", "m"}, {"model", "claude-sonnet-4-6"},
                                    {"usage", QJsonObject{{"input_tokens", input}, {"output_tokens", 2}}}}}})
                    : tokenCount(stamp, codexUsage(input, 0, 2), codexUsage(input, 0, 2));
                return bytes + padding.repeated(3);
            };
            auto write = [&](const QString &path, int input) {
                writeFile(path, fixture(input));
                QFile file(path);
                QVERIFY(file.open(QIODevice::ReadWrite));
                QVERIFY(file.setFileTime(now, QFileDevice::FileModificationTime));
            };
            const auto first = fixture(10);
            const auto other = fixture(30);
            QCOMPARE(first.size(), other.size());
            QCOMPARE(first.left(4096), other.left(4096));
            QCOMPARE(first.mid((first.size() - 4096) / 2, 4096), other.mid((other.size() - 4096) / 2, 4096));
            QCOMPARE(first.right(4096), other.right(4096));
            usage::CodexScanner c({root});
            usage::ClaudeScanner a({root});
            auto scan = [&] { return claude ? a.scan(ms, 30, nullptr) : c.scan(ms, 30, nullptr); };
            auto matches = [&] { return claude ? a.matchesLastScan(ms, 30, {root}) : c.matchesLastScan(ms, 30); };
            write(fileName, 10);
            const auto mtime = QFileInfo(fileName).lastModified();
            const auto base = scan();
            QCOMPARE(base.sessions.size(), 1);
            QCOMPARE(base.sessions.first().totalTokens, 12);
            QVERIFY(matches());
            for (bool replace : {false, true}) {
                QTest::qWait(35);
                if (!replace) write(fileName, 30);
                else {
                    const auto tmp = fileName + ".tmp";
                    write(tmp, 50);
                    QVERIFY(QFile::remove(fileName));
                    QVERIFY(QFile::rename(tmp, fileName));
                }
                QCOMPARE(QFileInfo(fileName).lastModified(), mtime);
                QVERIFY(!matches());
                const auto current = scan();
                QCOMPARE(current.sessions.size(), 1);
                QCOMPARE(current.sessions.first().totalTokens, replace ? 52 : 32);
                QVERIFY(matches());
            }
        }
    }

    void openingUsageDuringAnInterruptedStartupOnlyRechecksTheInventory() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto root = dir.filePath("sessions"), projects = dir.filePath("projects");
        const auto x = root + "/x.jsonl", c = projects + "/c.jsonl";
        const auto stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const auto record = [&](int input) {
            return codexLine("session_meta",stamp,{{"id","first"}})
                + tokenCount(stamp,codexUsage(input,0,2),{});
        };
        const auto chat = jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","c"},
            {"message",QJsonObject{{"model","claude-sonnet-4-6"},{"usage",QJsonObject{{"input_tokens",80}}}}}});
        const auto pendingX = QByteArray("{\"payload\":{\"info\":{\"total_token_usage\":{");
        const auto pendingC = QByteArray("{\"message\":{\"usage\":{");
        for (const bool prefix : {false,true}) for (const bool changed : {false,true}) {
            const auto initial = (prefix ? record(10) : QByteArray()) + pendingX;
            writeFile(x,initial);
            writeFile(c,(prefix ? chat : QByteArray()) + pendingC);
            const auto calls = std::make_shared<std::atomic<int>>(0);
            const auto blocked = std::make_shared<QSemaphore>();
            const auto release = std::make_shared<QSemaphore>();
            UsageService service;
            QSignalSpy updates(&service,&UsageService::changed);
            service.start({root},[=] {
                if (++*calls == 1) {
                    blocked->release(); // Codex input was read before any history watch was armed.
                    release->tryAcquire(1,5000);
                }
                return QStringList{projects};
            },dir.filePath("cache"),false);
            QTRY_VERIFY(blocked->available() == 1);
            if (changed) writeFile(x,record(30).leftJustified(initial.size(),' '));
            service.checkHistoryChanges();
            service.checkHistoryChanges();
            release->release();
            QTRY_VERIFY(calls->load() >= 2 && !service.scanning());
            QCOMPARE(updates.count(),changed ? 4 : 2);
            QCOMPARE(service.hasResult(),prefix || changed);
            QCOMPARE(service.hasResult(true),prefix);
            QCOMPARE(service.codex().incompleteTail,!changed);
            QVERIFY(service.claude().incompleteTail);
            if (changed || prefix) QCOMPARE(service.codex().sessions.first().totalTokens,changed ? 32 : 12);
            const int previous = updates.count();
            service.requestScan(true);
            QTRY_VERIFY(updates.count() >= previous + 2 && !service.scanning());
            QCOMPARE(updates.count(),previous + 2);
            writeFile(c,chat.trimmed());
            service.checkHistoryChanges();
            QTRY_VERIFY(!service.scanning() && service.hasResult(true) && !service.claude().incompleteTail);
            QCOMPARE(service.claude().sessions.first().totalTokens,80);
        }
    }

    void openingUsageDuringStartupDoesNotRebuildUnchangedReports() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto root = dir.filePath("sessions");
        const auto path = root + "/rollout-first.jsonl";
        const auto stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const auto record = [&](int input) {
            return codexLine("session_meta", stamp, {{"id", "first"}})
                + codexLine("turn_context", stamp, {{"model", "gpt-5.5"}})
                + tokenCount(stamp, codexUsage(input, 0, 2), {});
        };
        for (const bool rewrite : {false, true}) {
            writeFile(path, record(10));
            const auto calls = std::make_shared<std::atomic<int>>(0);
            const auto blocked = std::make_shared<QSemaphore>();
            const auto release = std::make_shared<QSemaphore>();
            UsageService service;
            QSignalSpy updates(&service, &UsageService::changed);
            service.start({root}, [=] {
                // Hold the first scan after Codex was read, before watches are armed.
                if (++*calls == 1) {
                    blocked->release();
                    release->tryAcquire(1, 5000);
                }
                return QStringList{};
            }, dir.filePath("cache"), false);
            QTRY_VERIFY(blocked->available() == 1);
            if (rewrite) writeFile(path, record(30));
            service.checkHistoryChanges(); // opening the tray
            service.checkHistoryChanges(); // then opening the usage page
            release->release();
            QTRY_VERIFY(calls->load() >= 2 && !service.scanning());
            QCOMPARE(service.codex().sessions.size(), 1);
            QCOMPARE(service.codex().sessions.first().totalTokens, rewrite ? 32 : 12);
            QCOMPARE(updates.count(), rewrite ? 4 : 2); // scan start and finish
            service.requestScan(true);
            QTRY_VERIFY(updates.count() >= (rewrite ? 6 : 4) && !service.scanning());
            QCOMPARE(updates.count(), rewrite ? 6 : 4);
        }
    }

    void historyNotificationRechecksInputsWithoutRepublishingIdenticalReports() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto root = dir.filePath("sessions");
        const auto projects = dir.filePath("projects");
        QVERIFY(QDir().mkpath(projects));
        const auto stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const auto path = root + "/first/rollout-1.jsonl";
        const auto record = [&](int input) {
            return codexLine("session_meta", stamp, {{"id", "first"}, {"timestamp", stamp}})
                + codexLine("turn_context", stamp, {{"model", "gpt-5.5"}})
                + tokenCount(stamp, codexUsage(input, 0, 2), codexUsage(input, 0, 2));
        };
        writeFile(path, record(10));
        const auto calls = std::make_shared<std::atomic<int>>(0);
        const auto blocked = std::make_shared<QSemaphore>();
        const auto release = std::make_shared<QSemaphore>();
        UsageService service;
        service.start({root}, [=] {
            // Stall the third inventory after Codex input was checked.
            if (++*calls == 3) {
                blocked->release();
                release->tryAcquire(1, 5000);
            }
            return QStringList{projects};
        }, dir.filePath("cache"), false);
        QTRY_VERIFY(service.hasResult() && !service.scanning());
        QCOMPARE(service.codex().sessions.size(), 1);
        const auto completed = service.completedAtMs();
        QSignalSpy updates(&service, &UsageService::changed);
        service.checkHistoryChanges();
        QTRY_VERIFY(calls->load() >= 2);
        service.checkHistoryChanges();
        QTRY_VERIFY(blocked->available() == 1);
        QCOMPARE(updates.count(), 0);
        QCOMPARE(service.completedAtMs(), completed);
        // Same-length rewrite during the check must not be swallowed.
        writeFile(path, record(30));
        service.checkHistoryChanges();
        release->release();
        QTRY_COMPARE(service.codex().sessions.first().totalTokens, 32);
        QTRY_VERIFY(!service.scanning());
        QCOMPARE(updates.count(), 2); // exactly one real scan, start and finish
        writeFile(projects + "/nested/session.jsonl", jsonLine({
            {"type", "assistant"}, {"sessionId", "chat"}, {"timestamp", stamp},
            {"message", QJsonObject{{"model", "claude-sonnet-4-6"}, {"usage", QJsonObject{{"input_tokens", 80}}}}}
        }));
        service.checkHistoryChanges();
        QTRY_COMPARE(service.claude().sessions.size(), 1);
        QCOMPARE(service.claude().sessions.first().totalTokens, 80);
        QVERIFY(QFile::remove(path));
        service.checkHistoryChanges();
        QTRY_VERIFY(service.codex().sessions.isEmpty());
    }

    void localUsageRefreshesAfterWritesAndResume() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const QString path = dir.filePath("sessions/nested/rollout-a.jsonl");
        const auto session = [&](QString id, int input) {
            return codexLine("session_meta", stamp, {{"id", id}, {"timestamp", stamp}})
                + codexLine("turn_context", stamp, {{"model", "gpt-5.5"}})
                + tokenCount(stamp, codexUsage(input, 0, 2), codexUsage(input, 0, 2));
        };
        writeFile(path, session("fixture-a", 10));
        const QString projects = dir.filePath("projects");
        QVERIFY(QDir().mkpath(projects));
        UsageService service;
        service.start({dir.filePath("sessions")}, [projects] { return QStringList{projects}; }, dir.filePath("cache"), false);
        QTRY_COMPARE(service.codex().sessions.size(), 1);
        QCOMPARE(service.codex().sessions.first().totalTokens, 12);
        writeFile(path, session("fixture-a", 20));
        writeFile(dir.filePath("sessions/new/date/rollout-b.jsonl"), session("fixture-b", 30));
        writeFile(dir.filePath("projects/new/chat.jsonl"), jsonLine({
            {"type", "assistant"}, {"sessionId", "fixture"}, {"timestamp", stamp},
            {"message", QJsonObject{{"model", "claude-sonnet-4-6"}, {"usage", QJsonObject{{"input_tokens", 80}}}}}
        }));
#ifndef Q_OS_WIN
        // The portable test build has no Win32 change notification handles.
        service.requestScan();
#endif
        QTRY_COMPARE_WITH_TIMEOUT(service.codex().sessions.size(), 2, 8000);
        QTRY_COMPARE_WITH_TIMEOUT(service.claude().sessions.size(), 1, 8000);
        QCOMPARE(service.codex().sessions.at(0).totalTokens + service.codex().sessions.at(1).totalTokens, 54);
        QCOMPARE(service.claude().sessions.first().totalTokens, 80);
        service.setPaused(true);
        QVERIFY(QFile::remove(path));
        service.requestScan();
        QTest::qWait(350);
        QCOMPARE(service.codex().sessions.size(), 2);
        QVERIFY(!service.scanning());
        service.setPaused(false);
        QTRY_COMPARE(service.codex().sessions.size(), 1);
        QCOMPARE(service.codex().sessions.first().totalTokens, 32);
    }

#ifdef Q_OS_WIN
    void usageWatchersRefreshBothLongLocalRootsIndependently() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString base = dir.path() + QStringLiteral("/deep local folder-用量").repeated(24);
        const QString sessions = base + "/sessions", projects = base + "/projects";
        QVERIFY(sessions.size() > MAX_PATH && projects.size() > MAX_PATH);
        QVERIFY(QDir().mkpath(sessions));
        QVERIFY(QDir().mkpath(projects));
        UsageService service;
        service.start({sessions}, [projects] { return QStringList{projects}; }, dir.filePath("cache"), false);
        QTRY_VERIFY(service.hasResult() && service.hasResult(true));
        const QString stamp = iso(QDateTime::currentMSecsSinceEpoch());
        writeFile(sessions + "/rollout-long.jsonl", codexLine("session_meta", stamp, {{"id","long"}})
            + codexLine("turn_context",stamp,{{"model","gpt-5.5"}}) + tokenCount(stamp,codexUsage(100,10,5),{}));
        QTRY_VERIFY_WITH_TIMEOUT(!service.codex().days.isEmpty()
                                 && service.codex().days.first().totalTokens == 105, 8000);
        QVERIFY(service.claude().days.isEmpty());
        writeFile(projects + "/chat.jsonl", jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","long"},
            {"message",QJsonObject{{"model","claude-sonnet-4-6"},{"usage",QJsonObject{{"input_tokens",125}}}}}}));
        QTRY_VERIFY_WITH_TIMEOUT(!service.claude().days.isEmpty()
                                 && service.claude().days.first().totalTokens == 125, 8000);
    }

    void firstSessionCreatedAfterLaunchTriggersBothProviders() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        UsageService service;
        const auto sessions = dir.filePath("codex/sessions"), projects = dir.filePath("claude/projects");
        service.start({sessions}, [projects] { return QStringList{projects}; }, dir.filePath("cache"), false);
        QTRY_VERIFY(service.hasResult() && service.hasResult(true));
        QVERIFY(service.codex().days.isEmpty() && service.claude().days.isEmpty());
        const QString stamp = iso(QDateTime::currentMSecsSinceEpoch());
        writeFile(sessions + "/date/rollout-first.jsonl", codexLine("session_meta", stamp, {{"id","first"}})
            + codexLine("turn_context",stamp,{{"model","gpt-5.5"}}) + tokenCount(stamp,codexUsage(100,10,5),{}));
        writeFile(projects + "/new/chat.jsonl", jsonLine({{"type","assistant"},{"timestamp",stamp},{"sessionId","first"},
            {"message",QJsonObject{{"model","claude-sonnet-4-6"},{"usage",QJsonObject{{"input_tokens",125}}}}}}));
        QTRY_COMPARE_WITH_TIMEOUT(service.codex().days.size(),1,8000);
        QTRY_COMPARE_WITH_TIMEOUT(service.claude().days.size(),1,8000);
        QCOMPARE(service.codex().days.first().totalTokens,105);
        QCOMPARE(service.claude().days.first().totalTokens,125);
    }

    void lockedUsageFilesKeepTheLastVerifiedResultAndRetry() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString stamp = iso(QDateTime::currentMSecsSinceEpoch());
        const QString codexPath = dir.filePath("sessions/rollout-a.jsonl");
        const QString claudePath = dir.filePath("projects/fixture.jsonl");
        const auto codexRow = [&](int input) {
            return codexLine("session_meta", stamp, {{"id", "fixture-a"}, {"timestamp", stamp}})
                + codexLine("turn_context", stamp, {{"model", "gpt-5.5"}})
                + tokenCount(stamp, codexUsage(input, 0, 2), codexUsage(input, 0, 2));
        };
        const auto claudeRow = [&](int input) {
            return jsonLine({{"type", "assistant"}, {"sessionId", "fixture"}, {"timestamp", stamp},
                {"message", QJsonObject{{"model", "claude-sonnet-4-6"}, {"usage", QJsonObject{{"input_tokens", input}}}}}});
        };
        struct Lock {
            explicit Lock(const QString &path) : handle(CreateFileW(QDir::toNativeSeparators(path).toStdWString().c_str(),
                GENERIC_READ, 0, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr)) {}
            ~Lock() { if (handle != INVALID_HANDLE_VALUE) CloseHandle(handle); }
            HANDLE handle;
        };
        writeFile(codexPath, codexRow(10));
        writeFile(claudePath, claudeRow(70));
        UsageService service;
        const QString projects = dir.filePath("projects");
        {
            Lock lock(codexPath);
            QVERIFY(lock.handle != INVALID_HANDLE_VALUE);
            service.start({dir.filePath("sessions")}, [projects] { return QStringList{projects}; }, dir.filePath("cache"), false);
            QTRY_VERIFY(service.codex().readFailed);
            QVERIFY(!service.hasResult());
            QVERIFY(service.hasResult(true));
        }
        // Unlike an interrupted tail, a real lock leaves no comparable inventory.
        service.checkHistoryChanges();
        QVERIFY(service.scanning());
        QTRY_VERIFY(!service.scanning() && !service.codex().readFailed);
        QCOMPARE(service.codex().sessions.size(), 1);
        QCOMPARE(service.claude().sessions.size(), 1);
        const qint64 previousCodex = service.completedAtMs(), previousClaude = service.completedAtMs(true);
        writeFile(codexPath, codexRow(20));
        writeFile(claudePath, claudeRow(80));
        {
            Lock a(codexPath), b(claudePath);
            QVERIFY(a.handle != INVALID_HANDLE_VALUE && b.handle != INVALID_HANDLE_VALUE);
            // A partial tail in a different file must not hide a real lock.
            writeFile(dir.filePath("sessions/partial.jsonl"),"{\"payload\":{\"info\":{\"last_token_usage\":{");
            writeFile(dir.filePath("projects/partial.jsonl"),"{\"message\":{\"usage\":{");
            service.requestScan(true);
            QTRY_VERIFY(service.codex().readFailed && service.claude().readFailed && !service.scanning());
            QCOMPARE(service.completedAtMs(), previousCodex);
            QCOMPARE(service.completedAtMs(true), previousClaude);
            QVERIFY(!service.codex().incompleteTail && !service.claude().incompleteTail);
            QVERIFY(QFile::remove(dir.filePath("sessions/partial.jsonl")));
            QVERIFY(QFile::remove(dir.filePath("projects/partial.jsonl")));
            QCOMPARE(service.codex().sessions.first().totalTokens, 12);
            QCOMPARE(service.claude().sessions.first().totalTokens, 70);
        }
        QTRY_VERIFY_WITH_TIMEOUT(!service.codex().readFailed && !service.claude().readFailed, 9000);
        QCOMPARE(service.codex().sessions.first().totalTokens, 22);
        QCOMPARE(service.claude().sessions.first().totalTokens, 80);
    }
#endif

    void brokenIndexDoesNotReplaceSavedAccounts() {
        QTemporaryDir dir;
        const QString file = dir.filePath("auth.json"), index = dir.filePath("codex-accounts.json");
        codexauth::AccountStore store(dir.path(), file);
        writeFile(file, R"({"tokens":{"access_token":"fixture","account_id":"A"}})");
        QString error;
        const auto a = store.saveCurrent(&error);
        QVERIFY(a);
        const auto original = store.secret(*a);
        const QByteArray broken = "malformed JSON";
        writeFile(index, broken);
        writeFile(file, R"({"tokens":{"access_token":"other","account_id":"B"}})");
        QVERIFY(!store.saveCurrent(&error));
        QVERIFY(!error.isEmpty());
        QCOMPARE(codexauth::readAuthData(index), broken);
        QVERIFY(store.secret(*a) == original);
        QCOMPARE(QDir(dir.filePath("codex-accounts")).entryList(QDir::Files).size(), 1);
    }

    void scannerNoticesSameLengthRewriteAtSameMtime() {
        QTemporaryDir dir;
        const auto now = QDateTime::currentDateTimeUtc();
        const QString path = dir.filePath("projects/fixture.jsonl");
        const auto write = [&](int n) {
            const QByteArray row = QJsonDocument(QJsonObject{
                {"type", "assistant"}, {"sessionId", "fixture"}, {"timestamp", now.toString(Qt::ISODateWithMs)},
                {"message", QJsonObject{{"model", "claude-sonnet-4-5"}, {"usage", QJsonObject{{"input_tokens", n}}}}}
            }).toJson(QJsonDocument::Compact) + '\n';
            writeFile(path, row);
            QFile file(path);
            QVERIFY(file.open(QIODevice::ReadWrite));
            QVERIFY(file.setFileTime(now, QFileDevice::FileModificationTime));
        };
        asb::usage::ClaudeScanner scanner(QStringList{dir.filePath("projects")});
        for (int n : {100, 900}) {
            write(n);
            const auto report = scanner.scan(now.toMSecsSinceEpoch(), 30, nullptr);
            QCOMPARE(report.days.size(), 1);
            QCOMPARE(report.days.first().totalTokens, qint64(n));
        }
    }

    void quotaCredentialStorageFailureDoesNotChangeInMemoryCredentials() {
        QTemporaryDir dir;
        const QString data = dir.filePath("data");
        QuotaService service(data, dir.filePath("home"));
        service.setCodexHome(dir.filePath("codex"));
        QVERIFY(service.setCookie("session=fixture"));
        QVERIFY(service.setClaudeSession("sessionKey=fixture"));
        for (const QString &name : {QStringLiteral("openai-cookie.bin"), QStringLiteral("claude-session.bin")}) {
            const QString path = data + "/secrets/" + name;
            QVERIFY(QFile::remove(path));
            QVERIFY(QDir().mkdir(path)); // the credential path cannot be written as a file or unlinked
        }
        QVERIFY(!service.setCookie("session=replacement"));
        QVERIFY(!service.setClaudeSession("sessionKey=replacement"));
        QVERIFY(!service.setCookie(""));
        QVERIFY(!service.setClaudeSession(""));
        QVERIFY(service.hasCookie());
        QVERIFY(service.hasClaudeSession());
        QVERIFY(QDir().rmdir(data + "/secrets/openai-cookie.bin"));
        QVERIFY(QDir().rmdir(data + "/secrets/claude-session.bin"));
        QVERIFY(service.setCookie(""));
        QVERIFY(service.setClaudeSession(""));
        QVERIFY(!service.hasCookie());
        QVERIFY(!service.hasClaudeSession());
    }

    void claudeVersionProbeLeavesEventLoopFree() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        QVERIFY(QDir().mkpath(dir.filePath("bin")));
#ifdef Q_OS_WIN
        const QString exe = dir.filePath("bin/claude.exe");
#else
        const QString exe = dir.filePath("bin/claude");
#endif
        // Run this test binary in fixture mode. Preserve the Qt DLL search path on Windows.
        QVERIFY(QFile::copy(QCoreApplication::applicationFilePath(), exe));
        const QString marker = dir.filePath("event-loop-responded");
        const QMap<QByteArray, QByteArray> overrides{
            {"PATH", QDir::toNativeSeparators(dir.filePath("bin")).toLocal8Bit()
                         + QDir::listSeparator().toLatin1() + qgetenv("PATH")},
            {"ASB_TEST_CLAUDE_READY", marker.toLocal8Bit()},
            {"CLAUDE_CONFIG_DIR", dir.filePath("claude").toLocal8Bit()}
        };
        QMap<QByteArray, QByteArray> original;
        for (auto it = overrides.cbegin(); it != overrides.cend(); ++it) {
            original.insert(it.key(), qgetenv(it.key()));
            qputenv(it.key(), it.value());
        }
        const auto restore = qScopeGuard([&] {
            for (auto it = original.cbegin(); it != original.cend(); ++it) {
                if (it.value().isNull()) qunsetenv(it.key());
                else qputenv(it.key(), it.value());
            }
        });
        QCOMPARE(QFileInfo(QStandardPaths::findExecutable("claude")).canonicalFilePath(),
                 QFileInfo(exe).canonicalFilePath());
        writeFile(dir.filePath("claude/.credentials.json"), R"({"claudeAiOauth":{"accessToken":"fixture"}})");
        QuotaService service(dir.filePath("data"), dir.filePath("home"), nullptr,
            [](const quota::HttpRequest &request) {
                if (!request.headers.contains({"User-Agent", "claude-cli/99.1.2 (external, cli)"}))
                    return quota::HttpResponse{};
                return quota::HttpResponse{200, R"({"five_hour":{"utilization":42}})", {}};
            });
        service.setCodexHome(dir.filePath("codex"));
        service.start(true);
        QTimer::singleShot(0, &service, [&] { writeFile(marker, "ready"); });
        service.setClaudeConsent(true);
        QTRY_VERIFY(service.claude().hasResult);
        QVERIFY(QFile::remove(exe));
        service.refreshClaude();
        QTRY_VERIFY(!service.claude().fetching);
        QVERIFY(service.claude().error.isEmpty()); // a later fetch reuses the probed version
    }

    // Add Account with a codex that cannot start (a stale path after a CLI update): FailedToStart
    // never emits `finished`, so the login state must be cleared there or later attempts are ignored.
    void quotaServiceRecoversWhenCodexLoginCannotStart() {
#ifdef Q_OS_WIN
        QTemporaryDir dir;
        const QString fake = dir.path() + "/bin/codex.exe";
        writeFile(fake, "not a program");
        // Keep the fake in place for the whole test: a lookup without it would find the real codex.
        const QByteArray oldBinary = qgetenv("CODEX_BINARY"), oldHome = qgetenv("CODEX_HOME");
        const bool hadBinary = qEnvironmentVariableIsSet("CODEX_BINARY"), hadHome = qEnvironmentVariableIsSet("CODEX_HOME");
        qputenv("CODEX_BINARY", QDir::toNativeSeparators(fake).toLocal8Bit());
        qputenv("CODEX_HOME", QDir::toNativeSeparators(dir.path() + "/codex-home").toLocal8Bit());
        const auto restore = qScopeGuard([&] {
            if (hadBinary) qputenv("CODEX_BINARY", oldBinary); else qunsetenv("CODEX_BINARY");
            if (hadHome) qputenv("CODEX_HOME", oldHome); else qunsetenv("CODEX_HOME");
        });
        const QString data = dir.path() + "/data";
        QuotaService service(data, dir.path() + "/home");
        for (int attempt = 0; attempt < 2; ++attempt) { // the second one must start again, not return at once
            QSignalSpy changed(&service, &QuotaService::changed);
            service.addAccount();
            QTRY_VERIFY(!service.addingAccount());
            QVERIFY(changed.count() > 0);
            QCOMPARE(service.accountMessage(), QString("loginFailed"));
            QVERIFY(QDir(data + "/managed-codex-homes").isEmpty());
        }
#endif
    }

    void tokenCountsRoundHalfUpWithoutLosingIntegerPrecision() {
        const QString saved = i18n::language();
        const auto restore = qScopeGuard([saved] { i18n::setLanguage(saved); });
        i18n::setLanguage("zh-Hans");
        QCOMPARE(i18n::compactTokenCount(0), QString("0"));
        QCOMPARE(i18n::compactTokenCount(9'999), QString("9,999"));
        QCOMPARE(i18n::compactTokenCount(10'049), QString("1.00万"));
        QCOMPARE(i18n::compactTokenCount(10'050), QString("1.01万"));
        QCOMPARE(i18n::compactTokenCount(8'155'349), QString("815.53万"));
        QCOMPARE(i18n::compactTokenCount(8'155'350), QString("815.54万"));
        QCOMPARE(i18n::compactTokenCount(8'155'351), QString("815.54万"));
        QCOMPARE(i18n::compactTokenCount(99'999'949), QString("9,999.99万"));
        QCOMPARE(i18n::compactTokenCount(99'999'950), QString("1.00亿"));
        QCOMPARE(i18n::compactTokenCount(100'500'000), QString("1.01亿"));
        QCOMPARE(i18n::compactTokenCount(INT64_MAX), QString("92,233,720,368.55亿"));
        i18n::setLanguage("zh-Hant");
        QCOMPARE(i18n::compactTokenCount(8'155'350), QString("815.54萬"));
        QCOMPARE(i18n::compactTokenCount(99'999'950), QString("1.00億"));
        i18n::setLanguage("en");
        QCOMPARE(i18n::compactTokenCount(999), QString("999"));
        QCOMPARE(i18n::compactTokenCount(1'005), QString("1.01K"));
        QCOMPARE(i18n::compactTokenCount(999'994), QString("999.99K"));
        QCOMPARE(i18n::compactTokenCount(999'995), QString("1.00M"));
        QCOMPARE(i18n::compactTokenCount(1'005'000), QString("1.01M"));
        QCOMPARE(i18n::compactTokenCount(999'994'999), QString("999.99M"));
        QCOMPARE(i18n::compactTokenCount(999'995'000), QString("1.00B"));
        QCOMPARE(i18n::compactTokenCount(1'005'000'000), QString("1.01B"));
        QCOMPARE(i18n::compactTokenCount(INT64_MAX), QString("9,223,372,036.85B"));
        QCOMPARE(i18n::compactTokenBadge(INT64_MIN), QString("0"));
        QCOMPARE(i18n::compactTokenBadge(999), QString("999"));
        QCOMPARE(i18n::compactTokenBadge(1'049), QString("1K"));
        QCOMPARE(i18n::compactTokenBadge(1'050), QString("1.1K"));
        QCOMPARE(i18n::compactTokenBadge(9'950), QString("10K"));
        QCOMPARE(i18n::compactTokenBadge(10'500), QString("11K"));
        QCOMPARE(i18n::compactTokenBadge(999'499), QString("999K"));
        QCOMPARE(i18n::compactTokenBadge(999'500), QString("1M"));
        QCOMPARE(i18n::compactTokenBadge(999'500'000), QString("1B"));
        QCOMPARE(i18n::compactTokenBadge(INT64_MAX), QString("9,223,372,037B"));
        i18n::setLanguage("fr");
        QCOMPARE(i18n::compactTokenCount(1'005), QString("1,01K"));
        QCOMPARE(i18n::compactTokenBadge(1'050), QString("1,1K"));
    }

    void localizedQuotaWindowsAndLiveActivity() {
        i18n::loadTable(TRANSLATIONS_PATH);
        const QList<QPair<QString, QString>> examples{
            {"zh-Hans", "1 分钟|30 分钟|1 小时|3 小时|5 小时|1 天|2 天|一周|30 天"},
            {"zh-Hant", "1 分鐘|30 分鐘|1 小時|3 小時|5 小時|1 天|2 天|一週|30 天"},
            {"en", "1 minute|30 minutes|1 hour|3 hours|5 hours|1d|2d|1 week|30d"},
            {"ja", "1分|30分|1時間|3時間|5時間|1日間|2日間|1週間|30日間"},
            {"ko", "1분|30분|1시간|3시간|5시간|1일|2일|1주|30일"},
            {"es", "1 minuto|30 minutos|1 hora|3 horas|5 horas|1 d|2 d|1 semana|30 d"},
            {"fr", "1 minute|30 minutes|1 heure|3 heures|5 heures|1 j|2 j|1 semaine|30 j"},
            {"de", "1 Minute|30 Minuten|1 Stunde|3 Stunden|5 Stunden|1 T.|2 T.|1 Woche|30 T."},
            {"pt", "1 minuto|30 minutos|1 hora|3 horas|5 horas|1 d|2 d|1 semana|30 d"}
        };
        for (const auto &[language, expected] : examples) {
            i18n::setLanguage(language);
            QStringList actual;
            for (const int duration : {1, 30, 60, 180, 300, 1440, 2880, 10080, 43200})
                actual.append(i18n::quotaWindowTitle(duration));
            QCOMPARE(actual.join('|'), expected);
            QCOMPARE(i18n::quotaWindowTitle(0), actual.at(4));
            QCOMPARE(i18n::quotaWindowTitle(-1), actual.at(4));
            if (language == "zh-Hans" || language == "en") continue;
            for (const char *key : {"Appearance & Language", "Startup", "Open Agent Signal Bar when you sign in to Windows",
                                    "Show debug settings", "Adds a Debug page to the sidebar.", "Command Line Tool", "Install CLI",
                                    "Adds %1 to the user PATH so new terminals can run agent-signal.", "On PATH", "Remove from PATH",
                                    "Already on PATH: %1", "Running", "Desktop running", "Local running", "No agent is working",
                                    "Tool Failed", "Showing %1", "Following %1", "Account added.", "Current account saved."}) {
                const QString value = i18n::translate(key);
                QVERIFY2(!value.isEmpty() && value != key, key);
                QCOMPARE(value.count("%1"), QString::fromUtf8(key).count("%1"));
            }
            const QString tool = " shell:%1-$&";
            for (const QString &prefix : {"DesktopToolCall:", "PreToolUse:", "PostToolUse:", "PostToolUseFailure:"}) {
                const QString status = prefix == "PostToolUse:" ? "Step Done" : prefix == "PostToolUseFailure:" ? "Tool Failed" : "Running Step";
                QCOMPARE(asb::text::friendlyEventName(prefix + tool.mid(1), false), i18n::translate(status) + tool);
            }
            asb::light::Selection selected;
            selected.scopes = {"codex-vscode"};
            QCOMPARE(asb::light::followingText(selected, true, false), i18n::translate("Following %1").arg("Codex VS Code"));
            selected.borrowed = "codex-xcode";
            QCOMPARE(asb::light::followingText(selected, false, false), i18n::translate("Showing %1").arg("Codex Xcode"));
        }
        i18n::setLanguage("en");
        QCOMPARE(asb::text::friendlyEventName("DesktopToolCall:editor", false), QString("Running step editor"));
        QCOMPARE(asb::text::friendlyEventName("PostToolUse:editor", true), QString("步骤完成 editor"));
    }

    void billingAmountsUseTheSelectedLocaleAndRetainTheOriginalCurrency() {
        for (const char *lang : {"zh-Hans", "zh-Hant", "en", "ja", "ko", "es", "fr", "de", "pt"}) {
            i18n::setLanguage(lang);
            const auto locale = i18n::locale();
            const QString grouped = locale.toString(123456789.12, 'f', 2);
            QCOMPARE(UsageService::moneyText(123456789.12, "USD", locale), "USD " + grouped);
            QCOMPARE(UsageService::moneyText(123456789.12, "nzd", locale, true), "≥ NZD " + grouped);
            QCOMPARE(UsageService::moneyText(1.005, "EUR", locale), "EUR " + locale.toString(1.01, 'f', 2));
            QCOMPARE(UsageService::moneyText(-1.005, "USD", locale), "USD " + locale.toString(-1.01, 'f', 2));
            QCOMPARE(UsageService::moneyText(0.0, "USD", locale), "USD " + locale.toString(0.0, 'f', 2));
            for (const QString code : {"JPY", "KRW"})
                QCOMPARE(UsageService::moneyText(1234.5, code, locale), code + ' ' + locale.toString(1235));
            QCOMPARE(UsageService::moneyText(std::nullopt, "USD", locale), QString("—"));
            QCOMPARE(UsageService::moneyText(qQNaN(), "USD", locale), QString("—"));
            QCOMPARE(UsageService::moneyText(qInf(), "USD", locale), QString("—"));
            QCOMPARE(UsageService::moneyText(1234.5, "  ", locale), QString("—"));
        }
        QCOMPARE(UsageService::moneyText(123456789.12, "USD", QLocale("de_DE")), QString("USD 123.456.789,12"));
        i18n::setLanguage("en");
    }

    // AppLanguage.systemPreferredLanguage and AppLocalization.text over the extracted table.
    void languagesResolveAndFallBackToEnglishLikeMacOS() {
        QCOMPARE(i18n::systemLanguage({"zh-Hant-TW"}), QString("zh-Hant"));
        QCOMPARE(i18n::systemLanguage({"zh_HK"}), QString("zh-Hant"));
        QCOMPARE(i18n::systemLanguage({"zh-CN"}), QString("zh-Hans"));
        QCOMPARE(i18n::systemLanguage({"it-IT", "de-DE"}), QString("de"));
        QCOMPARE(i18n::systemLanguage({"it-IT"}), QString("en"));
        QCOMPARE(i18n::resolve("ja", {"en-US"}), QString("ja"));
        QCOMPARE(i18n::resolve("system", {"ko-KR"}), QString("ko"));
        QCOMPARE(i18n::resolve("xx", {"ko-KR"}), QString("en"));

        i18n::loadTable(TRANSLATIONS_PATH);
        for (const auto &language : {"zh-Hant", "ja", "ko", "es", "fr", "de", "pt"}) {
            i18n::setLanguage(language);
            const auto translations = i18n::table(language);
            for (const char *key : {"Follow", "Tray", "Tray layout", "Badges", "Running count", "Single",
                                    "Data directory", "Check Connection", "Choose Directory…", "Export…", "Use Default",
                                    "Logs", "Verbosity", "Error", "Info", "Verbose", "Copy", "Copied", "Caches",
                                    "Clear cost / cookie cache", "Not ported", "Enable light debug",
                                    "Automatically download and install updates"}) {
                // Some correct translations (for example Spanish 'Error') are spelled like English.
                QVERIFY2(!translations.value(key).toString().isEmpty(), key);
            }
            QCOMPARE(i18n::translate("Writes logs to %1 for debugging.").count("%1"), 1);
            for (const auto &key : {"Usage", "Overview", "Today", "30 days", "Refresh usage", "Token Usage",
                                    "Data source", "Scan complete", "Credit balance", "Projects", "%1 left",
                                    "Cost display currency", "No ", " rate yet; showing USD", "calculating…",
                                    "cost unavailable", "Quota", "Tokens", "Opus · 7 days", "Sonnet · 7 days",
                                    "1 session has conflicting records and is excluded from history; trusted usage is shown.",
                                    "%1 sessions have conflicting records and are excluded from history; trusted usage is shown.",
                                    "%1 available", "Reset time unavailable", "Local Codex sessions, not attributed to the selected account."}) {
                QVERIFY2(!i18n::translate(key).isEmpty() && i18n::translate(key) != key, key);
            }
            QCOMPARE(i18n::translate("%1 left").count("%1"), 1);
            QCOMPARE(i18n::translate("%1 available").count("%1"), 1);
            const auto conflict = i18n::translate("%1 sessions have conflicting records and are excluded from history; trusted usage is shown.");
            QCOMPARE(conflict.count("%1"), 1);
            QVERIFY(conflict.arg(27).contains("27"));
            for (const auto *key : {"cost ", "Previous snapshot · ", "Prepaid balance "}) {
                QVERIFY2(i18n::translate(key) != key && i18n::translate(key).endsWith(' '), key);
            }
            QVERIFY(i18n::translate("Effects") != i18n::translate("Light"));
        }
        i18n::setLanguage("ja");
        QCOMPARE(i18n::translate("%1 left").arg("35%"), QString::fromUtf8("残り 35%"));
        QCOMPARE(i18n::text("通用", "General"), QString::fromUtf8("一般"));
        QCOMPARE(i18n::text("没有这条", "Not in the table"), QString("Not in the table")); // English fallback
        i18n::setLanguage("zh-Hant");
        QCOMPARE(i18n::text("空闲", "Idle"), QString::fromUtf8("空閒"));
        QVERIFY(i18n::usesChineseNumbers());
        i18n::setLanguage("de");
        QCOMPARE(i18n::translate("Refresh"), QString("Aktualisieren"));
        QVERIFY(!i18n::usesChineseNumbers());
        QVERIFY(i18n::table("fr").size() > 200);
        QVERIFY(i18n::table("en").isEmpty());
        i18n::setLanguage("zh-Hans");
        QCOMPARE(i18n::text("通用", "General"), QString::fromUtf8("通用"));
        i18n::setLanguage("en"); // the other tests expect English activity text
        QCOMPARE(i18n::text("通用", "General"), QString("General"));
    }

    // CodexUsageResponse / usageStatus and the reset-credit list.
    void codexQuotaResponseParsesLikeMacOS() {
        const auto usage = quota::parseCodexUsage(R"({"plan_type":"pro",
            "rate_limit":{"limit_name":"Codex","primary_window":{"used_percent":24,"reset_at":1800000000,"limit_window_seconds":18000},
                          "secondary_window":{"used_percent":138,"reset_at":1800500000,"limit_window_seconds":604800}},
            "credits":{"balance":"12.5"},
            "spend_control":{"individual_limit":{"limit":100,"remaining_percent":40,"resets_at":1801000000}}})");
        QVERIFY(usage.has_value());
        QCOMPARE(usage->plan, QString("pro"));
        QCOMPARE(usage->limitName, QString("Codex"));
        QCOMPARE(usage->primary->usedPercent, 24.0);
        QCOMPARE(*usage->primary->minutes, 300);
        QCOMPARE(*usage->primary->resetsAtMs, 1'800'000'000'000LL);
        QCOMPARE(usage->secondary->usedPercent, 100.0); // clamped
        QCOMPARE(usage->credits->title, QString("Monthly credit limit"));
        QCOMPARE(*usage->credits->used, 60.0);
        QCOMPARE(*usage->credits->balance, 12.5);
        // A secondary window alone becomes the primary; nothing at all is no quota.
        QCOMPARE(*quota::parseCodexUsage(R"({"rate_limit":{"secondary_window":{"used_percent":5,"reset_at":1,"limit_window_seconds":604800}}})")
                      ->primary->minutes, 10080);
        QVERIFY(!quota::parseCodexUsage(R"({"plan_type":"free"})"));
        QVERIFY(!quota::parseCodexUsage(R"({"rate_limit":{"primary_window":{"used_percent":5,"reset_at":1e100,"limit_window_seconds":60}}})"));
        const auto huge = quota::parseCodexUsage(
            R"({"spend_control":{"individual_limit":{"limit":100,"used":10,"resets_at":1e100}}})");
        QVERIFY(huge && huge->credits);
        QVERIFY(!huge->credits->resetsAtMs);

        const auto reset = quota::parseResetCredits(R"({"available_count":2,"credits":[
            {"status":"available","granted_at":"2026-11-01T00:00:00Z","expires_at":"2026-12-01T00:00:00Z"},
            {"status":"redeemed","granted_at":"2026-11-01T00:00:00Z"},
            {"status":"available","granted_at":"2026-11-01T00:00:00Z","expires_at":"2026-11-25T00:00:00Z"},
            {"status":"available","granted_at":"2026-11-01T00:00:00Z","expires_at":"2026-11-02T00:00:00Z"}]})");
        QVERIFY(reset.has_value());
        const qint64 now = QDateTime(QDate(2026, 11, 20), QTime(0, 0), QTimeZone::UTC).toMSecsSinceEpoch();
        const auto available = quota::availableResetCredits(*reset, now);
        QCOMPARE(available.size(), 2); // redeemed and expired ones drop out
        QVERIFY(*available[0].expiresAtMs < *available[1].expiresAtMs);

        QCOMPARE(quota::sanitizeCookieHeader("curl 'https://chatgpt.com/x' -H 'Cookie: a=1; b=2' -H 'x: y'"), QString("a=1; b=2"));
        QCOMPARE(quota::sanitizeCookieHeader("Cookie: a=1"), QString("a=1"));
        QCOMPARE(quota::sanitizeCookieHeader("no cookie here"), QString());
        QCOMPARE(quota::sanitizeClaudeSessionKey("Cookie: other=1; sessionKey=sk-ant-sid01-AbC; x=2"), QString("sessionKey=sk-ant-sid01-AbC"));
        QCOMPARE(quota::sanitizeClaudeSessionKey("sk-ant-sid01-AbC"), QString("sessionKey=sk-ant-sid01-AbC"));
        QCOMPARE(quota::sanitizeClaudeSessionKey("bad value\nx"), QString());
    }

    // CodexRateLimitFetcher with a fake transport: headers, the 8-day refresh written back only
    // over unchanged bytes, the retry after a 401, and the cookie route's identity check.
    void codexQuotaFetchRefreshesAndWritesBackSafely() {
        QTemporaryDir dir;
        const QString authPath = dir.path() + "/auth.json";
        const QByteArray payload = QByteArray(R"({"email":"me@example.com"})").toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals);
        const auto authJson = [&](const QString &access, const QString &lastRefresh) {
            return QJsonDocument(QJsonObject{{"tokens", QJsonObject{{"access_token", access}, {"refresh_token", "r1"},
                                                                    {"id_token", "h." + QString::fromLatin1(payload) + ".s"},
                                                                    {"account_id", "acct-1"}}},
                                             {"last_refresh", lastRefresh}}).toJson();
        };
        const qint64 now = QDateTime(QDate(2026, 11, 20), QTime(12, 0), QTimeZone::UTC).toMSecsSinceEpoch();
        const QByteArray usageBody = R"({"rate_limit":{"primary_window":{"used_percent":30,"reset_at":1800000000,"limit_window_seconds":18000}}})";
        QStringList calls;
        QString persistedFrom;
        quota::CodexOptions options;
        options.authPath = authPath;
        options.configPath = dir.path() + "/config.toml";
        writeFile(options.configPath, "[profiles.other]\nchatgpt_base_url = \"https://unused.example.invalid\"\n");
        options.persistRefreshed = [&](const QString &oldFp, const QByteArray &) { persistedFrom = oldFp; };
        QString expectBearer = "Bearer a1";
        int usageStatus = 200;
        const quota::Http http = [&](const quota::HttpRequest &r) {
            const QString url = r.url.toString();
            calls.append(QString::fromLatin1(r.method) + ' ' + url);
            QHash<QByteArray, QByteArray> headers;
            for (const auto &[k, v] : r.headers) headers.insert(k.toLower(), v);
            quota::HttpResponse response;
            if (url == "https://auth.openai.com/oauth/token") {
                response.status = 200;
                response.body = R"({"access_token":"a2","refresh_token":"r2"})";
            } else if (url.endsWith("/wham/usage")) {
                if (headers.contains("cookie")) {
                    response.status = 200;
                    response.body = usageBody;
                } else {
                    response.status = headers.value("authorization") == expectBearer.toUtf8() ? usageStatus : 401;
                    response.body = usageBody;
                }
                if (!headers.contains("cookie")) {
                    if (headers.value("chatgpt-account-id") != "acct-1") response.status = 400;
                }
            } else if (url.endsWith("/wham/rate-limit-reset-credits")) {
                response.status = headers.value("openai-beta") == "codex-1" ? 200 : 400;
                response.body = R"({"available_count":1,"credits":[{"status":"available","granted_at":"2026-11-01T00:00:00Z"}]})";
            } else if (url == "https://chatgpt.com/backend-api/me") {
                response.status = 200;
                response.body = headers.value("cookie") == "good=1" ? R"({"user":{"email":"ME@example.com"}})" : R"({"email":"other@x.com"})";
            }
            return response;
        };

        // Fresh login: no refresh, Bearer + account id, then reset credits.
        writeText(authPath, authJson("a1", "2026-11-19T00:00:00Z"));
        quota::CodexResult result = quota::fetchCodex(options, http, now);
        QVERIFY2(result.ok, qPrintable(result.error));
        QCOMPARE(result.source, QString("OAuth"));
        QCOMPARE(result.usage.primary->usedPercent, 30.0);
        QCOMPARE(result.resetCredits->availableCount, 1);
        QVERIFY(!calls.join('\n').contains("oauth/token"));

        QVERIFY(calls.contains("GET https://chatgpt.com/backend-api/wham/usage"));
        const auto intact = authJson("a1", "2026-11-01T00:00:00Z");
        writeText(authPath, intact);
        quota::fetchCodex(options, [](const quota::HttpRequest &) {
            return quota::HttpResponse{200, R"({"access_token":""})", {}};
        }, now);
        QCOMPARE(codexauth::fingerprint(codexauth::readAuthData(authPath)), codexauth::fingerprint(intact));
        QVERIFY(persistedFrom.isEmpty());

        // Older than 8 days: refresh first, written back over the unchanged file.
        writeText(authPath, authJson("a1", "2026-11-01T00:00:00Z"));
        const QString before = codexauth::fingerprint(authJson("a1", "2026-11-01T00:00:00Z"));
        expectBearer = "Bearer a2";
        calls.clear();
        result = quota::fetchCodex(options, http, now);
        QVERIFY2(result.ok, qPrintable(result.error));
        QVERIFY(calls.first().contains("oauth/token"));
        QCOMPARE(persistedFrom, before);
        const auto saved = codexauth::parseCredentials(codexauth::readAuthData(authPath));
        QVERIFY(saved.has_value());
        QCOMPARE(saved->accessToken, QString("a2"));
        QCOMPARE(saved->refreshToken, QString("r2"));
        QVERIFY(saved->lastRefreshMs.has_value());

        // A 401 triggers one refresh and one retry.
        writeText(authPath, authJson("a1", "2026-11-19T00:00:00Z"));
        calls.clear();
        result = quota::fetchCodex(options, http, now);
        QVERIFY2(result.ok, qPrintable(result.error));
        QCOMPARE(calls.size(), 4); // usage 401, refresh, usage, reset credits

        // The cookie route needs the same email; a stranger's cookie falls back to OAuth.
        writeText(authPath, authJson("a2", "2026-11-19T00:00:00Z"));
        options.cookieHeader = "good=1";
        result = quota::fetchCodex(options, http, now);
        QCOMPARE(result.source, QString("Cookie"));
        options.cookieHeader = "bad=1";
        result = quota::fetchCodex(options, http, now);
        QCOMPARE(result.source, QString("OAuth"));
        options.cookieHeader.clear();

        // A rejected refresh token, and no login at all.
        const quota::Http rejecting = [&](const quota::HttpRequest &r) {
            quota::HttpResponse response;
            response.status = r.url.toString().contains("oauth/token") ? 400 : 401;
            return response;
        };
        QCOMPARE(quota::fetchCodex(options, rejecting, now).error, QString("refreshRejected"));
        QFile::remove(authPath);
        QCOMPARE(quota::fetchCodex(options, http, now).error, QString("noCredentials"));
    }

    // CodexAccountManager: save, switch (never over a file that changed), remove, refreshed copies.
    void incompleteCodexLoginCannotUseUnverifiedCookie() {
        QTemporaryDir dir;
        const auto file = dir.filePath("auth.json");
        quota::CodexOptions options{file, dir.filePath("config.toml"), "fixture=cookie", {}};
        int requests = 0;
        const auto http = [&](const quota::HttpRequest &) {
            ++requests;
            return quota::HttpResponse{200, R"({"rate_limit":{"primary_window":{"used_percent":37,"reset_at":1800000000,"limit_window_seconds":18000}}})", {}};
        };
        for (const QByteArray &bytes : {QByteArray(R"({"tokens":{"account_id":"different-owner"}})"), QByteArray(), QByteArray("{")}) {
            writeFile(file, bytes);
            QCOMPARE(quota::fetchCodex(options, http, 0).error, QString("noCredentials"));
            QCOMPARE(requests, 0);
        }
        QVERIFY(QFile::remove(file));
        QVERIFY(quota::fetchCodex(options, http, 0).ok);
        QCOMPARE(requests, 1);
    }

    void switchingPreservesRotatedCopyAfterActiveFileChanged() {
        QTemporaryDir dir;
        const auto file = dir.filePath("codex/auth.json"), data = dir.filePath("data");
        codexauth::AccountStore store(data, file);
        auto login = [](const QString &id) {
            return QJsonDocument(QJsonObject{{"tokens", QJsonObject{{"account_id", id}, {"access_token", "fixture-old"},
                {"refresh_token", "fixture-refresh"}}}}).toJson();
        };
        writeFile(file, login("b"));
        const auto b = store.saveCurrent(nullptr);
        QVERIFY(b);
        const auto old = login("a");
        writeFile(file, old);
        const auto a = store.saveCurrent(nullptr);
        QVERIFY(a);
        quota::CodexOptions options{file, dir.filePath("config.toml"), {}, [&](const QString &fp,const QByteArray &updated) {
            store.persistRefreshed(fp, updated);
            writeFile(file, old + '\n');
        }};
        const auto result = quota::fetchCodex(options, [](const quota::HttpRequest &) {
            return quota::HttpResponse{200, R"({"access_token":"fixture-new","refresh_token":"fixture-rotated"})", {}};
        }, QDateTime::currentMSecsSinceEpoch());
        QCOMPARE(result.error, QString("credentialsChanged"));
        codexauth::AccountStore reopened(data, file);
        QVERIFY(!reopened.currentNeedsSaving());
        QCOMPARE(reopened.saveCurrent(nullptr), a);
        QVERIFY(reopened.switchTo(*b, nullptr));
        QVERIFY(reopened.switchTo(*a, nullptr));
        QVERIFY(codexauth::readAuthData(file).contains("fixture-rotated"));
        QByteArray fresh = login("a");
        fresh.replace("fixture-old", "fixture-next-login");
        writeFile(dir.filePath("new.json"), fresh);
        QCOMPARE(reopened.addFromFile(dir.filePath("new.json"), nullptr), a);
        QCOMPARE(codexauth::readAuthData(file), fresh);
    }

    void repeatedRotationsPreserveTheLatestLogin() {
        QTemporaryDir dir;
        const auto file = dir.filePath("codex/auth.json"), data = dir.filePath("data");
        codexauth::AccountStore store(data, file);
        const auto login = [](const QString &id, const QString &version) {
            return QJsonDocument(QJsonObject{{"tokens", QJsonObject{{"account_id", id}, {"access_token", "a-" + version},
                {"refresh_token", "r-" + version}}}}).toJson();
        };
        writeFile(file, login("other", "b"));
        const auto other = store.saveCurrent(nullptr);
        QVERIFY(other);
        const auto initial = login("one", "initial"), second = login("one", "second"), third = login("one", "third");
        writeFile(file, initial);
        const auto first = store.saveCurrent(nullptr);
        QVERIFY(first);
        store.persistRefreshed(codexauth::fingerprint(initial), second);
        store.persistRefreshed(codexauth::fingerprint(second), third);
        codexauth::AccountStore reopened(data, file);
        for (const auto &old : {initial, second}) {
            writeFile(file, old + '\n');
            QVERIFY(!reopened.currentNeedsSaving());
            QVERIFY(reopened.switchTo(*other, nullptr));
            QVERIFY(reopened.switchTo(*first, nullptr));
            QVERIFY(codexauth::readAuthData(file) == third);
        }
        const auto fresh = login("one", "fresh");
        writeFile(file, fresh);
        QVERIFY(reopened.switchTo(*other, nullptr));
        QVERIFY(reopened.switchTo(*first, nullptr));
        QVERIFY(codexauth::readAuthData(file) == fresh);
    }

    void codexAccountsSaveSwitchAndRemove() {
        QTemporaryDir dir;
        const QString authPath = dir.path() + "/codex/auth.json";
        const auto login = [](const QString &email, const QString &account) {
            const QByteArray payload = QJsonDocument(QJsonObject{{"email", email},
                {"https://api.openai.com/auth", QJsonObject{{"chatgpt_plan_type", "plus"}}}}).toJson(QJsonDocument::Compact)
                .toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals);
            return QJsonDocument(QJsonObject{{"tokens", QJsonObject{{"access_token", "t-" + account},
                {"id_token", "h." + QString::fromLatin1(payload) + ".s"}, {"account_id", account}}}}).toJson();
        };
        QVERIFY(QDir().mkpath(dir.path() + "/codex"));
        writeText(authPath, login("a@example.com", "acct-a"));
        codexauth::AccountStore store(dir.path() + "/data", authPath);
        QVERIFY(store.currentNeedsSaving());
        QString error;
        const auto idA = store.saveCurrent(&error);
        QVERIFY2(idA.has_value(), qPrintable(error));
        QCOMPARE(store.accounts().first().plan, QString("plus"));
        QVERIFY(!store.currentNeedsSaving());

        // A second login (codex login into a temporary home) is added and becomes active.
        writeText(dir.path() + "/new-auth.json", login("b@example.com", "acct-b"));
        const auto idB = store.addFromFile(dir.path() + "/new-auth.json", &error);
        QVERIFY2(idB.has_value(), qPrintable(error));
        QCOMPARE(store.active()->email, QString("b@example.com"));
        QCOMPARE(store.accounts().size(), 2);
        // The Windows secret copies use DPAPI. The macOS development build uses fixture bytes.
#ifdef Q_OS_WIN
        {
            QFile raw(dir.path() + "/data/codex-accounts/" + *idA + ".bin");
            QVERIFY(raw.open(QIODevice::ReadOnly));
            QVERIFY(!raw.readAll().contains("acct-a"));
        }
#endif

        QVERIFY2(store.switchTo(*idA, &error), qPrintable(error));
        QCOMPARE(store.active()->id, *idA);
        const auto original = login("a@example.com", "acct-a");
        store.persistRefreshed(codexauth::fingerprint(original), login("b@example.com", "acct-b"));
        store.persistRefreshed(codexauth::fingerprint(original), R"({"tokens":{"account_id":"acct-a"}})");
        QVERIFY(store.secret(*idA) == original);
        // A refreshed token for A keeps A's saved copy current.
        const QByteArray refreshed = login("a@example.com", "acct-a") + " ";
        store.persistRefreshed(codexauth::fingerprint(login("a@example.com", "acct-a")), refreshed);
        QCOMPARE(*store.secret(*idA), refreshed);

        // Signing in again to the active account (an expired login) keeps the new credentials:
        // the outgoing copy of the same account must not be saved back over them.
        QByteArray fresh = login("a@example.com", "acct-a");
        fresh.replace("t-acct-a", "t-acct-a-fresh");
        writeText(dir.path() + "/again-auth.json", fresh);
        const auto again = store.addFromFile(dir.path() + "/again-auth.json", &error);
        QVERIFY2(again.has_value(), qPrintable(error));
        QCOMPARE(*again, *idA);
        QCOMPARE(store.accounts().size(), 2);
        QCOMPARE(*store.secret(*idA), fresh);
        {
            QFile current(authPath);
            QVERIFY(current.open(QIODevice::ReadOnly));
            QCOMPARE(current.readAll(), fresh);
        }
        QVERIFY(!store.currentNeedsSaving());

        // Never overwrite a file that changed since it was read.
        QVERIFY(!codexauth::replaceIfUnchanged(authPath, "0000", "x", &error));

        QVERIFY2(store.remove(*idA, &error), qPrintable(error)); // active: B takes over
        QCOMPARE(store.active()->id, *idB);
        QVERIFY2(store.remove(*idB, &error), qPrintable(error)); // the last one: signed out
        QVERIFY(!QFile::exists(authPath));
        QVERIFY(store.accounts().isEmpty());
    }

    void codexAccountRemovalKeepsCredentialsWhenReplacementCannotBeRead() {
        QTemporaryDir dir;
        const QString authPath = dir.filePath("codex/auth.json");
        const QByteArray a = R"({"tokens":{"access_token":"fixture-a","account_id":"fixture-a"}})";
        const QByteArray b = R"({"tokens":{"access_token":"fixture-b","account_id":"fixture-b"}})";
        writeFile(authPath, a);
        codexauth::AccountStore store(dir.filePath("data"), authPath);
        QString error;
        const auto idA = store.saveCurrent(&error);
        QVERIFY2(idA, qPrintable(error));
        writeFile(authPath, b);
        const auto idB = store.saveCurrent(&error);
        QVERIFY2(idB, qPrintable(error));
        const QString firstCopy = dir.filePath("data/codex-accounts/" + *idA + ".bin");
        QVERIFY(QFile::remove(firstCopy));

        QVERIFY(!store.remove(*idB, &error));
        QVERIFY(!error.isEmpty());
        QCOMPARE(store.accounts().size(), 2);
        QCOMPARE(store.active()->id, *idB);
        QCOMPARE(codexauth::readAuthData(authPath), b);
        QCOMPARE(store.secret(*idB), std::optional<QByteArray>(b));

        QVERIFY(secrets::writeProtected(firstCopy, a));
        const QString secondCopy = dir.filePath("data/codex-accounts/" + *idB + ".bin");
        QVERIFY(QFile::remove(secondCopy));
        QVERIFY(QDir().mkdir(secondCopy));
        QVERIFY(!store.remove(*idB, &error));
        QVERIFY(error.contains("cannot remove the saved account credentials"));
        QCOMPARE(store.accounts().size(), 2);
        QCOMPARE(codexauth::readAuthData(authPath), b);
        QVERIFY(QDir().rmdir(secondCopy));
        QVERIFY(secrets::writeProtected(secondCopy, b));

        QVERIFY2(store.remove(*idB, &error), qPrintable(error));
        QCOMPARE(store.active()->id, *idA);
        QVERIFY(!store.secret(*idB));
    }

    // A token refresh writing back from a worker thread while the UI removes and re-adds an
    // account: every saved-account transaction is serialized, so neither loses the other's update
    // (without the lock the refresh could bring back a removed entry whose secret is gone).
    void codexAccountsSerializeRefreshWithChanges() {
        QTemporaryDir dir;
        const QString authPath = dir.path() + "/codex/auth.json";
        const auto login = [](const QString &email, const QString &account) {
            const QByteArray payload = QJsonDocument(QJsonObject{{"email", email}}).toJson(QJsonDocument::Compact)
                .toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals);
            return QJsonDocument(QJsonObject{{"tokens", QJsonObject{{"access_token", "t-" + account},
                {"id_token", "h." + QString::fromLatin1(payload) + ".s"}, {"account_id", account}}}}).toJson();
        };
        QVERIFY(QDir().mkpath(dir.path() + "/codex"));
        const QByteArray a1 = login("a@example.com", "acct-a"), a2 = a1 + "  ";
        writeText(authPath, a1);
        codexauth::AccountStore store(dir.path() + "/data", authPath);
        QString error;
        const auto idA = store.saveCurrent(&error);
        QVERIFY2(idA.has_value(), qPrintable(error));
        const QString bFile = dir.path() + "/b-auth.json";
        writeText(bFile, login("b@example.com", "acct-b"));
        auto idB = store.addFromFile(bFile, &error); // B is active, A is only saved
        QVERIFY2(idB.has_value(), qPrintable(error));

        std::thread refresher([&] {
            codexauth::AccountStore worker(dir.path() + "/data", authPath);
            for (int i = 0; i < 40; ++i) {
                worker.persistRefreshed(codexauth::fingerprint(a1), a2);
                worker.persistRefreshed(codexauth::fingerprint(a2), a1);
            }
        });
        QString cycleError;
        bool cycled = true;
        for (int i = 0; i < 20 && cycled; ++i) {
            cycled = store.remove(*idB, &cycleError); // A takes over auth.json
            if (cycled) {
                idB = store.addFromFile(bFile, &cycleError); // and B again
                cycled = idB.has_value();
            }
        }
        refresher.join();
        QVERIFY2(cycled, qPrintable(cycleError));

        const QList<codexauth::Account> accounts = store.accounts();
        QCOMPARE(accounts.size(), 2);
        for (const codexauth::Account &account : accounts) QVERIFY(store.secret(account.id).has_value());
        QCOMPARE(store.active()->id, *idB);
        const QByteArray savedA = *store.secret(*idA);
        QVERIFY(savedA == a1 || savedA == a2);
    }

    void codexCreditPrecisionAndExpiry() {
        const QLocale english("en_US"), german("de_DE");
        QCOMPARE(UsageService::creditText(std::nullopt, english), QString("—"));
        QCOMPARE(UsageService::creditText(-1, english), QString("—"));
        QCOMPARE(UsageService::creditText(0, english), QString("0"));
        QCOMPARE(UsageService::creditText(0.0000001, english), QString("<0.000001"));
        QCOMPARE(UsageService::creditText(0.001, english), QString("0.001"));
        QCOMPARE(UsageService::creditText(0.995, english), QString("0.995"));
        QCOMPARE(UsageService::creditText(0.9999999, english), QString("0.9999999"));
        QCOMPARE(UsageService::creditText(999.9999999, german), QString("999,9999999"));
        QCOMPARE(UsageService::creditText(0.9999999999999999, german), QString("<1"));
        QCOMPARE(UsageService::creditBadge(0.9999999), QString("<1c"));
        QCOMPARE(UsageService::creditText(999.995, german), QString("999,995"));
        QCOMPARE(UsageService::creditText(0.25, german), QString("0,25"));
        QCOMPARE(UsageService::creditText(0.75, english), QString("0.75"));
        QCOMPARE(UsageService::creditText(12.5, english), QString("12.5"));
        QCOMPARE(UsageService::creditText(1234.56, german), QString("1.234,56"));
        QCOMPARE(UsageService::creditBadge(0), QString("0c"));
        QCOMPARE(UsageService::creditBadge(0.75), QString("<1c"));
        QCOMPARE(UsageService::creditBadge(12.5), QString("12c"));
        QCOMPARE(UsageService::creditBadge(999.99), QString("999c"));
        QCOMPARE(UsageService::creditBadge(1050), QString("1.0Kc"));
        QCOMPARE(UsageService::creditBadge(1150), QString("1.2Kc"));
        QCOMPARE(UsageService::creditBadge(1250), QString("1.2Kc"));
        QCOMPARE(UsageService::creditBadge(1450), QString("1.4Kc"));
        QCOMPARE(UsageService::creditBadge(9950), QString("10.0Kc"));
        QCOMPARE(UsageService::creditBadge(999949), QString("999.9Kc"));
        QCOMPARE(UsageService::creditBadge(999950), QString("1.0Mc"));
        QCOMPARE(UsageService::creditBadge(1150000), QString("1.2Mc"));
        const auto balance = quota::parseCodexUsage(R"({"credits":{"balance":"0.75"}})");
        QVERIFY(balance && balance->badgeCredits(1000) == 0.75);
        const auto both = quota::parseCodexUsage(R"({"credits":{"balance":12.5},
            "individual_limit":{"limit":100,"used":99.8,"resets_at":10},
            "rate_limit":{"primary_window":{"used_percent":80,"reset_at":20,"limit_window_seconds":18000},
                          "secondary_window":{"used_percent":100,"reset_at":5,"limit_window_seconds":604800}}})");
        QVERIFY(both && both->credits && both->credits->balance == 12.5);
        QCOMPARE(UsageService::creditText(both->badgeCredits(4999), english), QString("0.2"));
        QVERIFY(!both->badgeCredits(5000)); // The exhausted window just reset.
        auto expired = *both;
        expired.secondary->resetsAtMs = 15000;
        QVERIFY(!expired.badgeCredits(10000)); // The monthly credit cap reset first.
        expired.credits->remaining = 0;
        QVERIFY(!expired.badgeCredits(1000));
        QVERIFY(!quota::parseResetCredits(R"({"available_count":-1,"credits":[]})"));
        QVERIFY(!quota::parseResetCredits(R"({"available_count":0.5,"credits":[]})"));
        QVERIFY(!quota::parseResetCredits(R"({"available_count":1})"));
        QVERIFY(!quota::parseResetCredits(R"({"available_count":1,"credits":[{"status":"available","expires_at":"bad"}]})"));
    }

    void invalidCapsAndIncompleteResetDetailsDoNotInventCredit() {
        QVERIFY(!quota::parseCodexUsage(R"({"individual_limit":{"limit":100,"used":-3}})"));
        QVERIFY(!quota::parseCodexUsage(R"({"individual_limit":{"limit":100,"remaining_percent":101}})"));
        const auto malformed = quota::parseCodexUsage(R"({"individual_limit":{"limit":100,"used":5,"resets_at":"bad"}})");
        QVERIFY(!malformed || !malformed->badgeCredits(1000));
        const auto valid = quota::parseCodexUsage(R"({"individual_limit":{"limit":100,"used":5,"resets_at":null}})");
        QVERIFY(valid && valid->badgeCredits(1000) == 95);
        const auto paid = quota::parseCodexUsage(R"({"individual_limit":{"limit":100,"used":5,"resets_at":"bad"},"credits":{"balance":12.5}})");
        QVERIFY(paid && paid->badgeCredits(1000) == 12.5 && !paid->credits->limit);
        const auto count = quota::parseResetCredits(R"({"credits":[],"available_count":8})");
        QVERIFY(count && count->missingDetails() && count->availableCount == 8);
        const auto listed = quota::parseResetCredits(R"({"credits":[{"status":"available","expires_at":"1970-01-01T00:00:01Z"}],"available_count":8})");
        QVERIFY(listed && !listed->missingDetails() && quota::availableResetCredits(*listed, 1000).isEmpty());
        quota::Window w;
        QVERIFY(!w.hasReset(1000));
        w.resetsAtMs = 1000;
        QVERIFY(!w.hasReset(999) && w.hasReset(1000) && w.hasReset(1001));
    }

    void claudePartialBalancesAndErrorResponses() {
        const auto fetch = [](const QByteArray &overage, const QByteArray &prepaid, int status = 200) {
            return quota::fetchClaudeWeb("sessionKey=fixture", "org", [&](const quota::HttpRequest &request) {
                quota::HttpResponse result;
                result.status = 200;
                const QString path = request.url.path();
                if (path.endsWith("/organizations")) result.body = R"([{"uuid":"org","name":"Test"}])";
                else if (path.endsWith("/usage"))
                    result.body = R"({"extra_usage":{"is_enabled":true,"used_credits":1234,"monthly_limit":9000,"currency":"USD"}})";
                else {
                    result.status = status;
                    if (path.endsWith("/overage_spend_limit")) result.body = overage;
                    else if (path.endsWith("/prepaid/credits")) result.body = prepaid;
                    else if (path.endsWith("/account")) result.body = R"({"email_address":"mock@example.invalid"})";
                    else result.body = R"({"status":"active","next_charge_date":"2032-05-10"})";
                }
                return result;
            });
        };
        const QByteArray limit = R"({"is_enabled":true,"monthly_credit_limit":5000,"currency":" eur "})";
        const auto partial = fetch(limit, R"({"amount":1357})");
        QVERIFY(partial.ok && !partial.usage.extraUsed && partial.usage.extraLimit == 50);
        QCOMPARE(partial.usage.extraCurrency, QString("EUR"));
        QVERIFY(!partial.usage.prepaidBalance);
        const auto zero = fetch(R"({"is_enabled":true,"used_credits":0,"currency":"EUR"})",
                                R"({"amount":0,"currency":" jPy "})");
        QVERIFY(zero.ok && zero.usage.extraUsed == 0 && !zero.usage.extraLimit);
        QVERIFY(zero.usage.prepaidBalance == 0 && zero.usage.prepaidCurrency == "JPY");
        const auto currencyOnly = fetch(R"({"is_enabled":true,"currency":"EUR"})", R"({"amount":100,"currency":" "})");
        QVERIFY(currencyOnly.usage.extraCurrency == "USD" && currencyOnly.usage.extraUsed == 12.34
                && currencyOnly.usage.extraLimit == 90 && !currencyOnly.usage.prepaidBalance);
        const auto bad = fetch(R"({"is_enabled":true,"used_credits":false,"monthly_credit_limit":-10,"currency":"EUR"})",
                               R"({"amount":-100,"currency":"CAD"})");
        QVERIFY(bad.usage.extraCurrency == "USD" && bad.usage.extraUsed == 12.34 && !bad.usage.prepaidBalance);
        const auto noCurrency = fetch(R"({"is_enabled":true,"used_credits":1700})", R"({"amount":100,"currency":"???"})");
        QVERIFY(noCurrency.usage.extraCurrency == "USD" && noCurrency.usage.extraUsed == 12.34
                && noCurrency.usage.extraLimit == 90 && !noCurrency.usage.prepaidBalance);
        const auto wrongUnit = fetch(R"({"is_enabled":true,"used_credits":1700,"currency":"US1"})", "{}");
        QVERIFY(wrongUnit.usage.extraUsed == 12.34 && wrongUnit.usage.extraLimit == 90);
        const auto disabled = fetch(R"({"is_enabled":false})", "{}");
        QVERIFY(!disabled.usage.extraUsed && !disabled.usage.extraLimit);
        for (const int status : {0, 302, 401, 403, 429, 500}) {
            const auto failed = fetch(limit, R"({"amount":1357,"currency":"EUR"})", status);
            QVERIFY(failed.ok && failed.usage.extraUsed == 12.34 && failed.usage.extraLimit == 90);
            QVERIFY(failed.usage.extraCurrency == "USD" && !failed.usage.prepaidBalance);
            QVERIFY(failed.usage.email.isEmpty() && !failed.usage.renewsOn.isValid());
        }
    }

    void claudeCloudAndActiveResets() {
        const qint64 now = QDateTime::fromString("2030-01-01T00:00:00Z", Qt::ISODate).toMSecsSinceEpoch();
        const auto remaining = quota::parseClaudeUsage(R"({"iguana_necktie":{"remaining_dollars":0}})");
        QVERIFY(remaining && remaining->cloudAvailable(now) && !remaining->cloudLimit && remaining->cloudRemaining == 0);
        const auto limit = quota::parseClaudeUsage(R"({"iguana_necktie":{"limit_dollars":50,"used_dollars":12.5,
            "resets_at":"2030-01-01T00:01:00Z"}})");
        QVERIFY(limit && limit->cloudRemaining == 37.5 && limit->cloudAvailable(now));
        QVERIFY(!limit->cloudAvailable(now + 60000));
        const auto locked = quota::parseClaudeUsage(R"({"iguana_necktie":{"remaining_dollars":5,"locked_reason":"paused"}})");
        QVERIFY(locked && !locked->cloudAvailable(now));
        QVERIFY(!quota::parseClaudeUsage(R"({"iguana_necktie":{"remaining_dollars":true,"limit_dollars":50,"used_dollars":12.5}})"));
        QVERIFY(!quota::parseClaudeUsage(R"({"iguana_necktie":{"remaining_dollars":-1}})"));
        QVERIFY(!quota::parseClaudeUsage(R"({"iguana_necktie":{"limit_dollars":10,"remaining_dollars":25}})"));
        QVERIFY(!quota::parseClaudeUsage(R"({"cedar_ember":{"eligible":true,"grants":[{"paused":false,"resets_left":2,"ends_at":"bad"}]}})"));
        const auto empty = quota::parseClaudeUsage(R"({"cedar_ember":{"eligible":true,"grants":[]}})");
        QVERIFY(empty && empty->resetCredits && empty->resetCredits->availableCount == 0);
        QVERIFY(!quota::parseClaudeUsage(R"({"iguana_necktie":{"remaining_dollars":5,"resets_at":"invalid"}})"));
        QVERIFY(!quota::parseClaudeUsage(R"({"routines":{"utilization":-1}})"));
        QVERIFY(!quota::parseClaudeUsage(R"({"error":"limited"})", true));
        QVERIFY(quota::parseClaudeUsage(R"({"extra_usage":{"is_enabled":true,"used_credits":0}})"));
        const auto grant = quota::parseClaudeUsage(R"({"cedar_ember":{"eligible":true,"grants":[
            {"paused":false,"resets_left":2,"resets_total":3,"ends_at":"2030-01-01T00:01:00Z"},
            {"paused":false,"resets_left":1},{"paused":true,"resets_left":7},{"paused":0,"resets_left":6},
            {"paused":false,"resets_left":4,"ends_at":"2030-01-01T00:00:00Z"},
            {"paused":false,"resets_left":4,"starts_at":"2030-01-02T00:00:00Z"},
            {"paused":false,"resets_left":1,"ends_at":"invalid"},{"paused":false,"resets_left":2,"resets_total":1},
            {"paused":false,"resets_left":1.3},{"paused":false,"resets_left":2147483647}]}})", false, now);
        QVERIFY(grant && grant->resetCredits);
        QCOMPARE(quota::availableResetCredits(*grant->resetCredits, now).size(), 3);
        QCOMPARE(quota::availableResetCredits(*grant->resetCredits, now + 60000).size(), 1);
        QVERIFY(!quota::parseClaudeUsage(R"({"cedar_ember":{"eligible":true,"grants":[
            {"paused":false,"resets_left":50},{"paused":false,"resets_left":1}]}})"));
    }

    void claudeBillingDateMeaning() {
        const auto dates = [](const QByteArray &subscription) {
            return quota::fetchClaudeWeb("sessionKey=fixture", "org", [&](const quota::HttpRequest &request) {
                quota::HttpResponse response;
                response.status = 200;
                if (request.url.path().endsWith("/organizations")) response.body = R"([{"uuid":"org"}])";
                else if (request.url.path().endsWith("/subscription_details")) response.body = subscription;
                else response.body = "{}";
                return response;
            }).usage;
        };
        const auto end = dates(R"({"subscription":{"status":"active","plan_ending_before":"2030-03-31","next_charge_date":"2030-04-01"}})");
        QCOMPARE(end.endsOn, QDate(2030, 3, 31));
        QVERIFY(!end.renewsOn.isValid());
        const auto active = dates(R"({"status":"active","next_charge_date":"2032-02-29"})");
        QCOMPARE(active.renewsOn, QDate(2032, 2, 29));
        QVERIFY(!active.endsOn.isValid());
        QVERIFY(!dates(R"({"status":"canceled","next_charge_date":"2030-02-01"})").renewsOn.isValid());
        QVERIFY(!dates(R"({"status":"unknown","next_charge_date":"2030-02-01"})").renewsOn.isValid());
        QVERIFY(!dates(R"({"status":"active","current_period_end":"2030-02-01"})").renewsOn.isValid());
        QVERIFY(!dates(R"({"status":"active","next_charge_date":"2030-02-29"})").renewsOn.isValid());
    }

    // ClaudeUsageService / ClaudeWebUsageService with a fake transport.
    void claudeQuotaFetchesLikeMacOS() {
        const auto usage = quota::parseClaudeUsage(R"({"five_hour":{"utilization":12,"resets_at":"2026-11-20T15:00:00Z"},
            "seven_day":{"utilization":40.5,"resets_at":"2026-11-25T00:00:00Z"}, "seven_day_opus":{"utilization":true},
            "limits":[{"kind":"weekly_scoped","group":"weekly","percent":7,"scope":{"model":{"display_name":"Fable","id":"fable-5"}}},
                      {"kind":"weekly_scoped","group":"weekly","percent":9,"scope":{"model":{"display_name":"All models"}}}],
            "extra_usage":{"is_enabled":true,"used_credits":1234,"monthly_limit":5000,"currency":"usd"}})");
        QVERIFY(usage.has_value());
        QCOMPARE(usage->windows.size(), 3); // five_hour, seven_day, scoped Fable (a boolean is not a number)
        QCOMPARE(usage->windows[2].id, QString("scoped-fable-5"));
        QCOMPARE(*usage->extraUsed, 12.34);
        QCOMPARE(usage->extraCurrency, QString("USD"));

        quota::ClaudeCredentials credentials{"tok", std::nullopt, "max", "id"};
        QStringList agents;
        const quota::Http oauth = [&](const quota::HttpRequest &r) {
            quota::HttpResponse response;
            for (const auto &[k, v] : r.headers) if (k == "User-Agent") agents.append(QString::fromLatin1(v));
            const QString url = r.url.toString();
            if (url.endsWith("?cedar_ember=1")) response.status = 404; // retried without the query
            else if (url.endsWith("/usage")) { response.status = 200; response.body = R"({"five_hour":{"utilization":50}})"; }
            else if (url.endsWith("/profile")) { response.status = 200; response.body = R"({"account":{"email_address":"me@x.com"}})"; }
            return response;
        };
        const quota::ClaudeResult ok = quota::fetchClaudeOAuth(credentials, "2.3.4", oauth, 0);
        QVERIFY2(ok.ok, qPrintable(ok.error));
        QCOMPARE(ok.usage.email, QString("me@x.com"));
        QCOMPARE(ok.usage.plan, QString("max"));
        QCOMPARE(agents.value(0), QString("claude-cli/2.3.4 (external, cli)"));
        QCOMPARE(agents.value(1), QString("claude-code/2.3.4"));

        const quota::Http limited = [](const quota::HttpRequest &) {
            quota::HttpResponse response;
            response.status = 429;
            response.headers.insert("retry-after", "5");
            return response;
        };
        const quota::ClaudeResult rate = quota::fetchClaudeOAuth(credentials, "", limited, 1000);
        QCOMPARE(rate.error, QString("rateLimited"));
        QCOMPARE(rate.retryAfterMs, 1000 + 60'000); // clamped to at least 60 s
        credentials.expiresAtMs = 10;
        QCOMPARE(quota::fetchClaudeOAuth(credentials, "", oauth, 20).error, QString("loginRequired"));

        const quota::Http web = [](const quota::HttpRequest &r) {
            quota::HttpResponse response;
            const QString url = r.url.toString();
            response.status = 200;
            if (url.endsWith("/organizations")) response.body = R"([{"uuid":"o1","name":"Mine"},{"uuid":"o2","name":"Work"}])";
            else if (url.contains("/usage")) response.body = R"({"seven_day":{"utilization":10}})";
            else if (url.endsWith("/prepaid/credits")) response.body = R"({"amount":2500,"currency":"eur"})";
            else response.body = "{}";
            return response;
        };
        const quota::ClaudeResult choose = quota::fetchClaudeWeb("sessionKey=x", "", web);
        QCOMPARE(choose.error, QString("chooseOrganization"));
        QCOMPARE(choose.organizations.size(), 2);
        const quota::ClaudeResult chosen = quota::fetchClaudeWeb("sessionKey=x", "o2", web);
        QVERIFY2(chosen.ok, qPrintable(chosen.error));
        QCOMPARE(chosen.organizations.size(), 2); // still there to switch organizations later
        QCOMPARE(chosen.usage.organization, QString("Work"));
        QCOMPARE(*chosen.usage.prepaidBalance, 25.0);
        QCOMPARE(chosen.usage.prepaidCurrency, QString("EUR"));

        // The reply-state labels: exact stop buttons only.
        QVERIFY(claudeui::isStopLabel(" Stop Response "));
        QVERIFY(claudeui::isStopLabel(QString::fromUtf8("停止回复")));
        QVERIFY(!claudeui::isStopLabel("Stop"));
        QVERIFY(!claudeui::isStopLabel(QString::fromUtf8("任务运行中")));
        QVERIFY(claudeui::isMessagesGroup("Conversation messages"));
        const auto roundTrip = secrets::unprotect(*secrets::protect("secret"));
        QCOMPARE(*roundTrip, QByteArray("secret"));
    }

    // Install CLI edits the user PATH as a string; the registry calls are not exercised here.
    void cliPathAddsAndRemovesOnlyItsFolder() {
        const QString dir = "C:\\Users\\me\\AppData\\Local\\Programs\\AgentSignalBar";
        const clipath::Expand expand = [](const QString &value) {
            return QString(value).replace("%LOCALAPPDATA%", "C:\\Users\\me\\AppData\\Local", Qt::CaseInsensitive);
        };
        const QString original = "%USERPROFILE%\\bin;;C:\\Tools\\";
        QVERIFY(!clipath::contains(original, dir, expand));
        const QString added = clipath::withDirectory(original, dir, true, expand);
        QCOMPARE(added, "%USERPROFILE%\\bin;C:\\Tools\\;" + dir);
        QVERIFY(clipath::contains(added, dir, expand));
        QCOMPARE(clipath::withDirectory(added, dir, true, expand), added); // no duplicate

        // Another spelling of the same folder counts as present and is removed with it.
        const QString spelled = original + ";%LocalAppData%\\Programs\\agentsignalbar\\;\"c:/users/me/appdata/local/programs/AgentSignalBar\"";
        QVERIFY(clipath::contains(spelled, dir, expand));
        QCOMPARE(clipath::withDirectory(spelled, dir, false, expand), QString("%USERPROFILE%\\bin;C:\\Tools\\"));
        QCOMPARE(clipath::withDirectory("", dir, true, expand), dir);
        QVERIFY(!clipath::contains("C:\\Users\\me\\AppData\\Local\\Programs", dir, expand));
    }

    void installerLeavesUnreadableSettingsAlone() {
        QTemporaryDir dir;
        const QString exe = dir.path() + "/agent-signal.exe";
        writeText(exe, "fake");
        writeText(dir.path() + "/settings.json", "{ \"hooks\": [ broken");
        hooks::ClaudeHookInstaller installer(dir.path(), exe);
        installer.allowTemporaryLocationForTests();
        QVERIFY(!installer.install().ok);
        QFile f(dir.path() + "/settings.json");
        QVERIFY(f.open(QIODevice::ReadOnly));
        QCOMPARE(f.readAll(), QByteArray("{ \"hooks\": [ broken"));
        QVERIFY(QDir(dir.path()).entryList({"settings.json.bak-*"}).isEmpty());
#ifndef Q_OS_WIN
        QTemporaryDir linked;
        QVERIFY(QFile::link(dir.path() + "/settings.json", linked.path() + "/settings.json"));
        hooks::ClaudeHookInstaller viaLink(linked.path(), exe);
        viaLink.allowTemporaryLocationForTests();
        QVERIFY(!viaLink.install().ok);
#endif
    }

    void displayDeduplicatesBySourceAndLabelsRuntime() {
        const qint64 t0 = 1'800'000'000'000;
        SignalSnapshot snapshot;
        snapshot.aggregate = "working";
        snapshot.sessions = {session("codex-cli:a", "working", t0 - 1000, "codex-cli", "DesktopMessage"),
                             session("codex-cli:b", "thinking", t0 - 500, "codex-cli", "DesktopTaskStarted"),
                             session("codex-vscode:c", "working", t0 - 800, "codex-vscode", "DesktopToolCall:x")};
        const auto shown = display::displaySnapshot(snapshot, t0);
        QCOMPARE(shown.sessions.size(), 2); // one terminal source, one VS Code source
        QCOMPARE(shown.sessions[0].sessionID, QString("codex-cli:b"));
        QCOMPARE(display::runtimeKind("codex-cli", "codex-cli:b", ""), display::RuntimeKind::Terminal);
        QCOMPARE(display::runtimeKind("codex-vscode", "codex-vscode:c", ""), display::RuntimeKind::Ide);
        QCOMPARE(display::sourceDetail("codex-vscode", "codex-vscode:c", "").value(), QString("VS Code"));
        QCOMPARE(display::runtimeKind("codex-desktop", "codex-desktop:d", ""), display::RuntimeKind::Desktop);
        QCOMPARE(display::activitySourceKey("codex-vscode", "codex-vscode:c", ""), QString("codex:ide:vs-code"));
    }

    // Sparkle's EdDSA: vectors from OpenSSL 3.5 (pkeyutl -rawin) and RFC 8032 test 1.
    void ed25519MatchesOpenSslAndRfc8032() {
        const QByteArray rfcSeed = QByteArray::fromHex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60");
        const QByteArray rfcPublic = QByteArray::fromHex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
        QCOMPARE(ed25519::publicKey(rfcSeed).toHex(), rfcPublic.toHex());
        const QByteArray emptySignature = QByteArray::fromHex(
            "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
        QCOMPARE(ed25519::sign(QByteArray(), rfcSeed).toHex(), emptySignature.toHex());
        QVERIFY(ed25519::verify(QByteArray(), emptySignature, rfcPublic));
        const QByteArray rSignature = QByteArray::fromHex(
            "1b79abc415a34efe5915b4c1b53d2435e731b3c92d0ba440de29cab2999fa885bd0eb3c71dfd8df6fbecf8c0ef403e8902dec8e2abd00ab9b04b1df027929609");
        QCOMPARE(ed25519::sign("r", rfcSeed).toHex(), rSignature.toHex());
        QVERIFY(ed25519::verify("r", rSignature, rfcPublic));
        QVERIFY(!ed25519::verify("s", rSignature, rfcPublic));

        const QByteArray seed = QByteArray::fromBase64("LjBSnw6WkxxE86oHWPBBZ1/TQ8D6qyCHYjetD2Z+UmA=");
        const QByteArray publicKey = QByteArray::fromBase64("ILEdNWHg3lNJxG2un3MRxhJzZZIrePh0xiGUhBBHJ4g=");
        const QByteArray message = "Agent Signal Bar update test payload.\n";
        const QByteArray signature = QByteArray::fromBase64(
            "UmDUPA+GGe32jOAKu2bY5hnl5mZUGe1T8aMGm90v2SnL/lrpqG5ocibQNEO3yoqEbr9nkn3HjmHl17/BAXzWCQ==");
        QCOMPARE(ed25519::publicKey(seed).toBase64(), publicKey.toBase64());
        QCOMPARE(ed25519::sign(message, seed).toBase64(), signature.toBase64());
        QBuffer device;
        device.setData(message);
        QVERIFY(device.open(QIODevice::ReadOnly));
        QVERIFY(ed25519::verify(&device, signature, publicKey));

        // Sparkle's other exports: the expanded key, and the legacy expanded key + public key.
        QByteArray expanded = QCryptographicHash::hash(seed, QCryptographicHash::Sha512);
        expanded[0] = char(quint8(expanded[0]) & 248);
        expanded[31] = char((quint8(expanded[31]) & 127) | 64);
        QCOMPARE(ed25519::sign(message, expanded).toBase64(), signature.toBase64());
        QCOMPARE(ed25519::sign(message, expanded + publicKey).toBase64(), signature.toBase64());
        QVERIFY(ed25519::sign(message, expanded + rfcPublic).isEmpty()); // a mixed-up legacy key
        QVERIFY(ed25519::sign(message, seed.left(31)).isEmpty());

        // Tampering, and a second encoding of S (S + L) that RFC 8032 rejects.
        QByteArray flipped = signature;
        flipped[10] = char(flipped[10] ^ 1);
        QVERIFY(!ed25519::verify(message, flipped, publicKey));
        QVERIFY(!ed25519::verify(message + "x", signature, publicKey));
        QVERIFY(!ed25519::verify(message, signature, rfcPublic));
        QByteArray malleable = signature;
        const QByteArray order = QByteArray::fromHex("edd3f55c1a631258d69cf7a2def9de1400000000000000000000000000000010");
        int carry = 0;
        for (int i = 0; i < 32; ++i) {
            const int sum = quint8(malleable[32 + i]) + quint8(order[i]) + carry;
            malleable[32 + i] = char(sum & 0xff);
            carry = sum >> 8;
        }
        QVERIFY(!ed25519::verify(message, malleable, publicKey));
        QVERIFY(!ed25519::verify(message, signature.left(63), publicKey));
    }

    void appcastParsesSparkleFeedsAndPicksTheNewestWindowsItem() {
        using appcast::compareVersions;
        QCOMPARE(compareVersions("1.0", "1.0.0"), 0);
        QVERIFY(compareVersions("1.0b1", "1.0") < 0);
        QVERIFY(compareVersions("1.0a", "1.0b") < 0);
        QVERIFY(compareVersions("1.10", "1.9") > 0);
        QVERIFY(compareVersions("1.0.1", "1.0") > 0);
        QVERIFY(compareVersions("25", "24") > 0);
        QVERIFY(compareVersions("2", "10") < 0);
        QVERIFY(compareVersions("10.0.26100", "10.0.17763") > 0);

        const QByteArray sig = QByteArray(64, char(83)).toBase64();
        const auto enclosure = [&sig](const QByteArray &url, const QByteArray &attributes) {
            return QByteArray("<enclosure url='") + url + "' type='application/octet-stream' " + attributes
                + " sparkle:edSignature='" + sig + "'/>";
        };
        // Single-quoted attributes: moc loses track of the class in a multi-line raw string.
        const QByteArray feed = QByteArray("<?xml version='1.0' standalone='yes'?>\n"
            "<rss xmlns:sparkle='http://www.andymatuschak.org/xml-namespaces/sparkle' version='2.0'><channel>\n"
            "<title>Agent Signal Bar</title>\n"
            "<item><title>1.9.0</title><sparkle:version>30</sparkle:version>"
            "<sparkle:shortVersionString>1.9.0</sparkle:shortVersionString>")
            + enclosure("https://example.invalid/AgentSignalBar.dmg", "length='10'") + "</item>\n"
            "<item><title>1.8.0</title><pubDate>Mon, 23 Nov 2026 10:00:00 +0000</pubDate>"
            "<sparkle:version>25</sparkle:version><sparkle:shortVersionString>1.8.0</sparkle:shortVersionString>"
            "<sparkle:minimumSystemVersion>10.0.17763</sparkle:minimumSystemVersion>"
            "<sparkle:fullReleaseNotesLink>https://github.com/guan-ops/Agent-Signal-Bar/releases/tag/v1.8.0</sparkle:fullReleaseNotesLink>"
            "<description sparkle:format='markdown'><![CDATA[## Highlights\n- In-app updates]]></description>"
            + enclosure("https://example.invalid/AgentSignalBar-v1.8.0-windows-x64-setup.exe", "length='1234' sparkle:os='windows'")
            + "</item>\n"
            "<item><title>1.8.2</title><sparkle:version>26</sparkle:version>"
            "<sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>"
            + enclosure("https://example.invalid/a.exe", "length='1' sparkle:os='windows'") + "</item>\n"
            "<item><title>1.9.0 beta</title><sparkle:version>27</sparkle:version><sparkle:channel>beta</sparkle:channel>"
            + enclosure("https://example.invalid/b.exe", "length='1' sparkle:os='windows'") + "</item>\n"
            "<item><title>unsigned</title><sparkle:version>28</sparkle:version>"
            "<enclosure url='https://example.invalid/c.exe' length='1' sparkle:os='windows'/></item>\n"
            "</channel></rss>";
        QString error;
        const QList<appcast::Item> items = appcast::parse(feed, &error);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        QCOMPARE(items.size(), 5);
        const appcast::Item &windows = items.at(1);
        QCOMPARE(windows.version, QString("25"));
        QCOMPARE(windows.displayVersion(), QString("1.8.0"));
        QCOMPARE(windows.os, QString("windows"));
        QCOMPARE(windows.length, qint64(1234));
        QCOMPARE(windows.edSignature.size(), 64);
        QCOMPARE(windows.notesFormat, QString("markdown"));
        QVERIFY(windows.notes.startsWith("## Highlights"));
        QCOMPARE(windows.fullReleaseNotesLink.toString(), QString("https://github.com/guan-ops/Agent-Signal-Bar/releases/tag/v1.8.0"));
        QVERIFY(!appcast::isWindowsItem(items.at(0)));

        appcast::Criteria criteria;
        criteria.currentVersion = "24";
        criteria.osVersion = "10.0.26100";
        // The macOS disk image (30), the one needing a newer system (26), the beta (27) and the
        // unsigned one (28) never count on the stable channel.
        auto best = appcast::bestUpdate(items, criteria);
        QVERIFY(best);
        QCOMPARE(best->version, QString("25"));
        criteria.channels = {QString(), QStringLiteral("beta")};
        QCOMPARE(appcast::bestUpdate(items, criteria)->version, QString("27"));
        criteria.channels = {QString()};
        criteria.currentVersion = "25";
        QVERIFY(!appcast::bestUpdate(items, criteria));
        criteria.currentVersion = "24";
        criteria.skippedVersion = "25";
        QVERIFY(!appcast::bestUpdate(items, criteria)); // skipped: scheduled checks stay quiet
        criteria.userInitiated = true;
        QCOMPARE(appcast::bestUpdate(items, criteria)->version, QString("25"));

        QVERIFY(appcast::parse("<rss><channel><item><title>x</item></rss>", &error).isEmpty());
        QVERIFY(!error.isEmpty());
        QVERIFY(UpdateService::osVersion().startsWith(QString::number(QOperatingSystemVersion::current().majorVersion()) + "."));
    }

    // The whole updater short of running the installer, over file:// (QNetworkAccessManager reads it
    // like a download): check, download, EdDSA verification, and the refusals.
    void updateServiceDownloadsAndVerifiesLikeSparkle() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QByteArray seed = QByteArray::fromBase64("LjBSnw6WkxxE86oHWPBBZ1/TQ8D6qyCHYjetD2Z+UmA=");
        QByteArray installer;
        for (int i = 0; i < 200000; ++i) installer.append(char(i * 31 % 251));
        const QString installerPath = dir.filePath("AgentSignalBar-v1.8.0-windows-x64-setup.exe");
        {
            QFile file(installerPath);
            QVERIFY(file.open(QIODevice::WriteOnly));
            file.write(installer);
        }
        const auto writeFeed = [&](const QString &name, const QByteArray &signedBytes, qint64 length) {
            const QByteArray xml = "<?xml version=\"1.0\"?><rss xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\" version=\"2.0\"><channel><item>"
                "<title>1.8.0</title><sparkle:version>25</sparkle:version><sparkle:shortVersionString>1.8.0</sparkle:shortVersionString>"
                "<enclosure url=\"" + QUrl::fromLocalFile(installerPath).toEncoded() + "\" length=\"" + QByteArray::number(length)
                + "\" type=\"application/octet-stream\" sparkle:os=\"windows\" sparkle:edSignature=\""
                + ed25519::sign(signedBytes, seed).toBase64() + "\"/></item></channel></rss>";
            QFile file(dir.filePath(name));
            if (!file.open(QIODevice::WriteOnly)) return QUrl();
            file.write(xml);
            return QUrl::fromLocalFile(file.fileName());
        };
        const auto run = [&](const QUrl &feed) {
            UpdateService::Config config;
            config.feedUrl = feed;
            config.publicKey = ed25519::publicKey(seed);
            config.version = "1.7.0";
            config.build = "24";
            config.cacheDir = dir.filePath("cache");
            config.appDir = dir.path();
            auto service = std::make_unique<UpdateService>(config);
            QSignalSpy checked(service.get(), &UpdateService::checkFinished);
            appcast::Criteria criteria;
            criteria.userInitiated = true;
            service->check(criteria);
            if (!checked.wait(5000) || service->stage() != UpdateService::Stage::Available) return service;
            QSignalSpy changed(service.get(), &UpdateService::changed);
            service->download();
            for (int i = 0; i < 50 && service->stage() != UpdateService::Stage::Ready
                            && service->stage() != UpdateService::Stage::Failed;
                 ++i)
                changed.wait(200);
            return service;
        };

        auto good = run(writeFeed("good.xml", installer, installer.size()));
        QCOMPARE(good->stage(), UpdateService::Stage::Ready);
        QCOMPARE(good->item()->displayVersion(), QString("1.8.0"));
        QVERIFY(good->installerPath().startsWith(dir.filePath("cache/25/")));
        QFile staged(good->installerPath());
        QVERIFY(staged.open(QIODevice::ReadOnly));
        QCOMPARE(staged.readAll(), installer);
        staged.close();

        auto forged = run(writeFeed("forged.xml", installer + "tampered", installer.size()));
        QCOMPARE(forged->stage(), UpdateService::Stage::Failed);
        QVERIFY(forged->error().contains("EdDSA"));
        QVERIFY(!QFile::exists(dir.filePath("cache/25/AgentSignalBar-v1.8.0-windows-x64-setup.exe")));

        auto truncated = run(writeFeed("short.xml", installer, installer.size() - 1));
        QCOMPARE(truncated->stage(), UpdateService::Stage::Failed);

        // Nothing newer than the running build: up to date.
        UpdateService::Config config;
        config.feedUrl = writeFeed("same.xml", installer, installer.size());
        config.publicKey = ed25519::publicKey(seed);
        config.version = "1.8.0";
        config.build = "25";
        config.cacheDir = dir.filePath("cache");
        UpdateService current(config);
        QSignalSpy checked(&current, &UpdateService::checkFinished);
        current.check({});
        QVERIFY(checked.wait(5000));
        QCOMPARE(current.stage(), UpdateService::Stage::UpToDate);
        // A build without a feed or key is not a release build: no updater, as Sparkle without SUFeedURL.
        config.publicKey.clear();
        QVERIFY(!UpdateService(config).configured());
    }


    void codexSpacedJSONL() {
        QTemporaryDir dir;
        const auto ts = isoAt(20, 9);
        auto rows = codexLine("session_meta", ts, {{"id", "spaced"}}) +
                    codexLine("turn_context", ts, {{"model", "gpt-5.5"}}) + tokenCount(ts, codexUsage(250, 0, 50), {});
        rows.replace("\":", "\": ");
        writeFile(dir.filePath("rollout-spaced.jsonl"), rows);
        usage::CodexScanner scanner({dir.path()});
        auto report = scanner.scan(QDateTime(QDate(2026, 11, 20), QTime(20, 0)).toMSecsSinceEpoch(), 30, nullptr);
        QCOMPARE(report.days.size(), 1);
        QCOMPARE(report.days.first().totalTokens, 300LL);
    }

    void independentScopedIDs() {
        SignalStore store;
        const qint64 now = 1800000000000;
        store.applySessionSignal("working", "alpha:x", "alpha", "AgentStarted", now, now, true);
        auto result = store.applySessionSignal("done", "x", "alpha", "AgentFinished", now + 1, now + 1, true);
        QCOMPARE(result.sessions.size(), 2);
    }

    void manualResetDoesNotReplayBlockedEvents() {
        SignalStore store;
        const qint64 now = 1800000000000;
        store.applySessionSignal("blocked", "one", "claude-code", "StopFailure", now - 2000, now);
        const auto snap = store.setManualSignal("idle", now);
        QCOMPARE(snap.aggregate, QString("idle"));
        QCOMPARE(display::displaySnapshot(snap, now).aggregate, QString("idle"));
    }

    void sessionEndClearsPermissionFromDisplay() {
        SignalStore store;
        const qint64 now = 1800000000000;
        store.applySessionSignal("permission_request", "one", "claude-code", "PermissionRequest", now - 2000, now);
        auto snap = store.applySessionSignal("session_end", "one", "claude-code", "SessionEnd", now, now);
        QCOMPARE(snap.aggregate, QString("idle"));
        QCOMPARE(display::displaySnapshot(snap, now).aggregate, QString("idle"));
    }

    void expiredPermissionIsNotReplayed() {
        SignalStore store;
        const qint64 now = 1800000000000;
        store.applySessionSignal("permission_request", "one", "claude-code", "PermissionRequest", now - 90000000,
                                 now - 90000000);
        const auto snap = store.readSnapshot(now);
        QVERIFY(snap.sessions.isEmpty());
        QVERIFY(displayState(display::displaySnapshot(snap, now).aggregate) != DisplayState::Permission);
    }

    void unreadableStateRemainsStale() {
        const qint64 now = 1800000000000;
        SignalStore store = SignalStore::staleDocument(now);
        const auto snap = store.readSnapshot(now);
        QCOMPARE(snap.aggregate, QString("stale"));
        const auto shown = display::displaySnapshot(snap, now);
        QCOMPARE(shown.aggregate, QString("stale"));
        QCOMPARE(light::Selector().select(shown, false, {"claude-code"}, false).aggregate, QString("stale"));
        QCOMPARE(display::displaySnapshot(store.setManualSignal("idle", now), now).aggregate, QString("idle"));
    }

    void generatedSessionIDsSurviveReopeningAndOwnerExit() {
        SignalStore store;
        const qint64 now = 1800000000000;
        store.applySessionSignal("working", "x", "a", "start", now, now, true);
        store.applySessionSignal("working", "x", "b", "start", now, now, true);
        store.applySessionSignal("blocked", "b:x", "b", "failed", now, now, true);
        QCOMPARE(store.readSnapshot(now).sessions.size(), 3);
        SignalStore reopened;
        reopened.loadJson(store.toJson(), now);
        reopened.applySessionSignal("session_end", "x", "a", "end", now, now, true);
        const auto result = reopened.applySessionSignal("done", "x", "b", "done", now, now, true);
        QCOMPARE(result.sessions.size(), 2);
        QCOMPARE(result.sessions.first().signal, QString("blocked"));
        QCOMPARE(result.sessions.last().sessionID, QString("b:x"));
        QCOMPARE(result.sessions.last().signal, QString("done"));
    }

    void sameWorkspaceWithDifferentOwnersIsNotMerged() {
        QTemporaryDir dir;
        const QString auth = dir.filePath("auth.json");
        codexauth::AccountStore store(dir.filePath("data"), auth);
        auto save = [&](QString owner) {
            const QByteArray payload = QJsonDocument(QJsonObject{{"email", owner + "@example.invalid"}})
                                           .toJson(QJsonDocument::Compact)
                                           .toBase64(QByteArray::Base64UrlEncoding);
            writeFile(auth, QJsonDocument(
                                QJsonObject{{"tokens",
                                             QJsonObject{{"account_id", "same"},
                                                         {"id_token", "head." + QString::fromLatin1(payload) + ".end"},
                                                         {"access_token", "fixture-" + owner}}}})
                                .toJson());
            return store.saveCurrent(nullptr);
        };
        auto a = save("one");
        QVERIFY(a);
        auto b = save("two");
        QVERIFY(b);
        QVERIFY(store.active());
        QCOMPARE(store.active()->email, QString("two@example.invalid"));
        QVERIFY(*a != *b);
    }

    void credentialDetectionHonorsClaudeConsent() {
        QTemporaryDir dir;
        int reads = 0;
        QuotaService service(dir.filePath("data"), dir.filePath("home"), nullptr,
            [](const quota::HttpRequest &) { return quota::HttpResponse{}; },
            [&](const QString &, const QString &) {
                ++reads;
                return std::optional<quota::ClaudeCredentials>{};
            });
        service.setCodexHome(dir.filePath("codex"));
        service.start(true);
        service.refreshClaude();
        QCOMPARE(reads, 0);
        QCOMPARE(service.claude().error, QString("consentRequired"));
        service.setClaudeConsent(true);
        QVERIFY(reads > 0);
        const int allowedReads = reads;
        service.setClaudeConsent(false);
        service.refreshClaude();
        QCOMPARE(reads, allowedReads);
        QVERIFY(!service.claude().hasResult);
        QCOMPARE(service.claude().error, QString("consentRequired"));
    }

    void quotaAccountAliases() {
        QByteArray bytes = R"({"tokens":{"access_token":"fixture","accountId":"example"}})";
        QCOMPARE(codexauth::parseIdentity(bytes)->accountId, QString("example"));
        QCOMPARE(codexauth::parseCredentials(bytes)->accountId, QString("example"));
    }

    void whitespaceMetadataDeduplicates() {
        QTemporaryDir dir;
        auto rows = codexLine("session_meta", isoAt(20, 9), {{"id", "test"}});
        rows.replace("\":", "\": ");
        auto events = codexLine("turn_context", isoAt(20, 9), {{"model", "gpt-5.5"}}) +
                      tokenCount(isoAt(20, 9), codexUsage(300, 0, 50), {});
        writeFile(dir.filePath("rollout-a.jsonl"), rows + events);
        writeFile(dir.filePath("rollout-b.jsonl"), rows + events);
        usage::CodexScanner scanner({dir.path()});
        auto report = scanner.scan(QDateTime(QDate(2026, 11, 20), QTime(20, 0)).toMSecsSinceEpoch(), 30, nullptr);
        QCOMPARE(report.days.size(), 1);
        QCOMPARE(report.days.first().totalTokens, 350LL);
    }

    void unknownModelRemainsUnpriced() {
        QTemporaryDir dir;
        const auto ts = isoAt(20, 9);
        writeFile(dir.filePath("rollout-no-model.jsonl"),
                  codexLine("session_meta", ts, {{"id", "abc"}}) + tokenCount(ts, codexUsage(300, 0, 0), {}));
        usage::CodexScanner scanner({dir.path()});
        const auto report = scanner.scan(QDateTime(QDate(2026, 11, 20), QTime(20, 0)).toMSecsSinceEpoch(), 30, nullptr);
        QCOMPARE(report.days.first().totalTokens, 300LL);
        QCOMPARE(report.days.first().models.firstKey(), QString("unknown"));
        QVERIFY(!report.days.first().cost);
        QCOMPARE(report.days.first().models.first().unpricedTokens, 300LL);
    }

    void invalidHistoryCountersKeepValidFields() {
        QTemporaryDir dir;
        const auto ts = isoAt(20, 9);
        const QJsonObject mixed{{"input_tokens", Q_INT64_C(9007199254740993)}, {"output_tokens", 7}};
        writeFile(dir.filePath("rollout-invalid.jsonl"),
                  codexLine("session_meta", ts, {{"id", "abc"}}) + tokenCount(ts, mixed, {}));
        usage::CodexScanner scanner({dir.path()});
        const auto report = scanner.scan(QDateTime(QDate(2026, 11, 20), QTime(20, 0)).toMSecsSinceEpoch(), 30, nullptr);
        QCOMPARE(report.days.size(), 1);
        QCOMPARE(report.days.first().totalTokens, 7LL);
    }

    void incompleteCountersKeepIndependentBaselinesAcrossForks() {
        for (const auto &field : {"input_tokens", "output_tokens", "cached_input_tokens"}) {
            for (int variant = 0; variant < 4; ++variant) {
                QTemporaryDir dir;
                auto mixed = codexUsage(105, 22, 12);
                mixed.insert(QLatin1String(field), Q_INT64_C(9007199254740993));
                const auto middle = (variant & 1) ? codexUsage(5, 2, 2) : QJsonObject{};
                const auto finalTurn = (variant & 2) ? codexUsage(5, 3, 3) : QJsonObject{};
                writeFile(dir.filePath("rollout-parent.jsonl"),
                          codexLine("session_meta", isoAt(20, 8), {{"id", "parent"}})
                          + tokenCount(isoAt(20, 9), codexUsage(100, 20, 10), {})
                          + tokenCount(isoAt(20, 9, 1), mixed, middle)
                          + tokenCount(isoAt(20, 9, 2), codexUsage(110, 25, 15), finalTurn));
                writeFile(dir.filePath("rollout-child.jsonl"),
                          codexLine("session_meta", isoAt(20, 10), {{"id", "child"}, {"forked_from_id", "parent"}})
                          + tokenCount(isoAt(20, 11), codexUsage(120, 28, 20), {}));
                usage::CodexScanner scanner({dir.path()});
                for (int pass = 0; pass < 2; ++pass) {
                    const auto report = scanner.scan(QDateTime(QDate(2026, 11, 20), QTime(20, 0)).toMSecsSinceEpoch(), 30, nullptr);
                    QCOMPARE(report.days.size(), 1);
                    QCOMPARE(report.days.first().totalTokens, 140LL);
                    QCOMPARE(report.days.first().models.first().cached, 28LL);
                    QCOMPARE(report.sessions.size(), 2);
                    QCOMPARE(report.sessions.first().totalTokens, 15LL);
                    QCOMPARE(report.sessions.last().totalTokens, 125LL);
                }
            }
        }
    }

    void recoveredCacheLargerThanLatestInputRepricesEarlierRows() {
        for (bool withLast : {false, true}) {
            QTemporaryDir dir;
            auto middle = codexUsage(109000, 0, 12000);
            middle["cached_input_tokens"] = QJsonValue::Null;
            const auto path = dir.filePath("rollout-small-final.jsonl");
            writeFile(path, codexLine("session_meta", isoAt(20, 8), {{"id", "small-final"}})
                + codexLine("turn_context", isoAt(20, 8), {{"model", "gpt-5.5"}})
                + tokenCount(isoAt(20, 9), codexUsage(100000, 20000, 10000), {})
                + tokenCount(isoAt(20, 9, 1), middle, {})
                + tokenCount(isoAt(20, 9, 2), codexUsage(110000, 25000, 15000),
                             withLast ? codexUsage(1000, 1000, 3000) : QJsonObject{}));
            const auto now = QDateTime(QDate(2026, 11, 20), QTime(20, 0)).toMSecsSinceEpoch();
            const auto result = usage::CodexScanner::parseFile(path, usage::DayRange::lastDays(now, 30));
            QCOMPARE(result.rows.size(), 3);
            for (const auto &row : result.rows) QVERIFY(row.cached <= row.input);
            QCOMPARE(result.rows[1].cached, 4000LL);
            QCOMPARE(result.rows[2].cached, 1000LL);
            usage::CodexScanner scanner({dir.path()});
            const auto report = scanner.scan(now, 30, nullptr);
            QCOMPARE(report.days.size(), 1);
            QCOMPARE(report.days.first().totalTokens, 125000LL);
            QCOMPARE(report.days.first().models.first().cached, 25000LL);
            QVERIFY(report.days.first().cost && qFuzzyCompare(*report.days.first().cost, 0.8875));
        }
    }

    void totalOnlyRecordsCountTokens() {
        QTemporaryDir dir;
        const auto ts = isoAt(20, 9);
        writeFile(dir.filePath("rollout-total.jsonl"), codexLine("session_meta", ts, {{"id", "abc"}}) +
                                                           codexLine("turn_context", ts, {{"model", "gpt-5.5"}}) +
                                                           tokenCount(ts, {{"total_tokens", 300}}, {}));
        usage::CodexScanner scanner({dir.path()});
        const auto report = scanner.scan(QDateTime(QDate(2026, 11, 20), QTime(20, 0)).toMSecsSinceEpoch(), 30, nullptr);
        QCOMPARE(report.days.size(), 1);
        QCOMPARE(report.days.first().totalTokens, 300LL);
        QCOMPARE(report.days.first().models.first().input, 0LL);
        QCOMPARE(report.days.first().models.first().output, 0LL);
        QCOMPARE(report.days.first().models.first().unpricedTokens, 300LL);
        QVERIFY(!report.days.first().cost);
        QVERIFY(report.sessions.first().partial);
    }

    void cumulativeTotalsWithoutBreakdownDoNotDoubleCountOrReplaceKnownCost() {
        QTemporaryDir dir;
        const auto ts = isoAt(20, 9);
        const auto rows = codexLine("session_meta", ts, {{"id", "mixed"}})
            + codexLine("turn_context", ts, {{"model","gpt-5.5"}})
            + tokenCount(ts, {{"total_tokens",300}}, {})
            + tokenCount(ts, {{"total_tokens",300}}, {})
            + tokenCount(ts, codexUsage(310,0,30), codexUsage(10,0,30))
            + tokenCount(ts, {{"total_tokens",360}}, {});
        writeFile(dir.filePath("rollout-cumulative.jsonl"), rows);
        usage::CodexScanner scanner({dir.path()});
        const auto report = scanner.scan(QDateTime(QDate(2026, 11, 20), QTime(20, 0)).toMSecsSinceEpoch(), 30, nullptr);
        QCOMPARE(report.days.size(), 1);
        QCOMPARE(report.days.first().totalTokens, 360LL);
        const auto model = report.days.first().models.first();
        QCOMPARE(model.input, 10LL);
        QCOMPARE(model.output, 30LL);
        QCOMPARE(model.unpricedTokens, 320LL);
        QVERIFY(model.cost && *model.cost > 0);
        QVERIFY(report.days.first().partial);
    }

    void cookieIdentityRequiresSuccessfulResponse() {
        QTemporaryDir dir;
        const auto file = dir.filePath("auth.json");
        const auto payload = QJsonDocument(QJsonObject{{"email", "sample@example.invalid"}})
                                 .toJson(QJsonDocument::Compact)
                                 .toBase64(QByteArray::Base64UrlEncoding);
        const auto data =
            QJsonDocument(
                QJsonObject{{"tokens", QJsonObject{{"account_id", "test"},
                                                   {"access_token", "fixture"},
                                                   {"id_token", "h." + QString::fromLatin1(payload) + ".s"}}}})
                .toJson();
        writeFile(file, data);
        quota::CodexOptions opts{file, dir.filePath("config.toml"), "session=fixture", {}};
        const auto result = quota::fetchCodex(
            opts,
            [](const quota::HttpRequest &request) {
                if (request.url.path().endsWith("/usage"))
                    return quota::HttpResponse{
                        200,
                        R"({"rate_limit":{"primary_window":{"used_percent":22,"reset_at":2000000000,"limit_window_seconds":18000}}})",
                        {}};
                return quota::HttpResponse{403, R"({"email":"sample@example.invalid","error":"expired"})", {}};
            },
            QDateTime::currentMSecsSinceEpoch());
        QVERIFY(result.ok);
        QVERIFY2(result.source != "Cookie", "a failed identity check supplied the address used to approve the cookie");
    }

    void identityAtRootReachesQuota() {
        QByteArray data = R"({"account_id":"example","tokens":{"access_token":"fixture"}})";
        QCOMPARE(codexauth::parseIdentity(data)->accountId, QString("example"));
        QCOMPARE(codexauth::parseCredentials(data)->accountId, QString("example"));
    }

private:
    static auto isolateQuotaEnvironment(const QTemporaryDir &dir) {
        QList<QPair<QByteArray, QByteArray>> saved;
        for (const char *key : {"CODEX_HOME", "CLAUDE_CONFIG_DIR", "CODEX_BINARY", "CODEX_CLI_PATH",
                                "APPDATA", "LOCALAPPDATA", "PATH"}) {
            saved.append({key, qgetenv(key)});
            qputenv(key, dir.path().toUtf8());
        }
        return qScopeGuard([saved] {
            for (const auto &[key, value] : saved) {
                if (value.isNull()) qunsetenv(key.constData());
                else qputenv(key.constData(), value);
            }
        });
    }

    static std::optional<quota::ClaudeCredentials> syntheticClaudeLogin(const QString &, const QString &) {
        return quota::ClaudeCredentials{"fixture", std::nullopt, "test", "same-login"};
    }

private slots:
    void claudeRejectedOAuthClearsSnapshotBeforeWebFallback_data() {
        QTest::addColumn<QString>("mode");
        for (const char *name : {"offline", "choose", "success", "transient", "forbidden", "scope-denied"})
            QTest::newRow(name) << QString::fromLatin1(name);
    }

    void claudeRejectedOAuthClearsSnapshotBeforeWebFallback() {
        QFETCH(QString, mode);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto env = isolateQuotaEnvironment(dir);
        const auto entered = std::make_shared<QSemaphore>();
        const auto release = std::make_shared<QSemaphore>();
        const auto attempts = std::make_shared<std::atomic<int>>(0);
        QuotaService service(dir.filePath("data"), dir.path(), nullptr,
            [=](const quota::HttpRequest &r) -> quota::HttpResponse {
                const QString path = r.url.path();
                if (path == "/api/oauth/usage") {
                    if (++*attempts == 1)
                        return {200, R"({"five_hour":{"utilization":80},"extra_usage":{"is_enabled":true,"used_credits":1234,"currency":"usd"}})", {}};
                    if (mode == "forbidden") return {403, {}, {}};
                    if (mode == "scope-denied") return {403, R"({"error":"missing user:profile"})", {}};
                    return {mode == "transient" ? 0 : 401, {}, {}};
                }
                if (path == "/api/organizations") {
                    entered->release();
                    if (!release->tryAcquire(1, 5000)) return {};
                    if (mode == "choose") return {200, R"([{"uuid":"a"},{"uuid":"b"}])", {}};
                    if (mode == "success") return {200, R"([{"uuid":"a"}])", {}};
                    return {};
                }
                if (path.endsWith("/a/usage")) return {200, R"({"five_hour":{"utilization":10}})", {}};
                return {200, "{}", {}};
            }, syntheticClaudeLogin);
        const auto unblock = qScopeGuard([&] { release->release(); });
        service.setClaudeSource("automatic");
        service.setClaudeConsent(true);
        QVERIFY(service.setClaudeSession("fixture-web"));
        service.start(true);
        QTRY_VERIFY(service.claude().hasResult && !service.claude().fetching);
        QCOMPARE(service.claude().result.usage.extraUsed.value_or(-1), 12.34);
        service.refreshClaude();
        QVERIFY(entered->tryAcquire(1, 3000));
        // Ordinary 403 gets the compatibility retry, missing scope fails immediately.
        // Both must clear the previous snapshot before the failed web response.
        if (mode == "forbidden" || mode == "scope-denied")
            QCOMPARE(attempts->load(), mode == "forbidden" ? 3 : 2);
        QCoreApplication::sendPostedEvents(nullptr, QEvent::MetaCall);
        QCOMPARE(service.claude().hasResult, mode == "transient");
        release->release();
        QTRY_VERIFY(!service.claude().fetching);
        if (mode == "success") {
            QVERIFY(service.claude().hasResult);
            QCOMPARE(service.claude().result.usage.source, QString("claude.ai"));
            QVERIFY(!service.claude().result.usage.extraUsed);
        } else if (mode == "transient") {
            QVERIFY(service.claude().hasResult);
            QCOMPARE(service.claude().result.usage.extraUsed.value_or(-1), 12.34);
        } else {
            QVERIFY(!service.claude().hasResult);
            QCOMPARE(service.claude().updatedAtMs, 0);
            QVERIFY(service.claude().result.usage.windows.isEmpty());
            QVERIFY(!service.claude().result.usage.extraUsed);
            QCOMPARE(service.claude().error, mode == "choose" ? QString("chooseOrganization") : QString("network"));
            QCOMPARE(service.claude().result.organizations.size(), mode == "choose" ? 2 : 0);
        }
    }

    void claudeChangesStopFurtherRequestsInFlight() {
        for (const QString action : {"clear", "source", "consent", "organization", "web-retry", "extras", "late-429"}) {
            QTemporaryDir dir;
            QVERIFY(dir.isValid());
            const auto env = isolateQuotaEnvironment(dir);
            const auto entered = std::make_shared<QSemaphore>();
            const auto release = std::make_shared<QSemaphore>();
            const auto blocked = std::make_shared<std::atomic<bool>>(false);
            const auto late = std::make_shared<std::atomic<int>>(0);
            const bool automatic = action == "clear" || action == "source" || action == "consent";
            const QString stop = automatic ? "/api/oauth/usage" : action == "extras" ? "/api/account"
                : action == "web-retry" ? "/api/organizations/a/usage" : "/api/organizations";
            QuotaService service(dir.filePath("data"), dir.path(), nullptr,
                [=](const quota::HttpRequest &r) -> quota::HttpResponse {
                    if (*blocked) { ++*late; return {}; }
                    const auto path = r.url.path();
                    if (path == stop) {
                        *blocked = true;
                        entered->release();
                        if (!release->tryAcquire(1, 5000)) return {};
                        if (action == "late-429") return {429, {}, {{"retry-after", "600"}}};
                        if (action == "web-retry") return {422, {}, {}};
                        if (automatic && action != "consent") return {401, {}, {}};
                    }
                    if (path == "/api/organizations") return {200, R"([{"uuid":"a"}])", {}};
                    return {200, R"({"five_hour":{"utilization":42}})", {}};
                }, syntheticClaudeLogin);
            const auto unblock = qScopeGuard([&] { release->release(); });
            service.setClaudeSource(automatic ? "automatic" : "web");
            service.setClaudeConsent(true);
            QVERIFY(service.setClaudeSession("fixture-web"));
            service.start(true);
            service.refreshClaude();
            QVERIFY2(entered->tryAcquire(1, 3000), qPrintable(action));
            service.setPaused(true); // isolate the old chain from the next authorized refresh
            if (action == "source") service.setClaudeSource("oauth");
            else if (action == "consent") service.setClaudeConsent(false);
            else if (action == "organization") service.setClaudeOrganization("b");
            else QVERIFY(service.setClaudeSession(""));
            release->release();
            QTRY_VERIFY(!service.claude().fetching);
            QCOMPARE(late->load(), 0);
            QVERIFY(!service.claude().hasResult);
            if (action == "late-429") {
                QVERIFY(service.setClaudeSession("fixture-web"));
                QCOMPARE(service.claude().retryAfterMs, 0);
            }
        }
    }

    void codexChangesStopFurtherRequestsButKeepRotatedLogin() {
        for (const QString action : {"source", "cookie", "home", "rotate"}) {
            QTemporaryDir dir;
            QVERIFY(dir.isValid());
            const auto env = isolateQuotaEnvironment(dir);
            const QString path = dir.filePath("auth.json");
            const auto payload = QByteArray(R"({"email":"fixture@example.invalid"})").toBase64(QByteArray::Base64UrlEncoding);
            QJsonObject tokens{{"account_id", "fixture"}, {"access_token", "test"},
                               {"id_token", "h." + QString::fromLatin1(payload) + ".s"}};
            if (action == "rotate") tokens.insert("refresh_token", "old");
            writeFile(path, QJsonDocument(QJsonObject{{"tokens", tokens}}).toJson());
            const auto entered = std::make_shared<QSemaphore>();
            const auto release = std::make_shared<QSemaphore>();
            const auto calls = std::make_shared<std::atomic<int>>(0);
            QuotaService service(dir.filePath("data"), dir.path(), nullptr,
                [=](const quota::HttpRequest &r) -> quota::HttpResponse {
                    if (++*calls > 1) return {};
                    const auto expected = action == "cookie" ? "/backend-api/me" : action == "rotate" ? "/oauth/token"
                                                                                                     : "/backend-api/wham/usage";
                    if (r.url.path() != expected) return {};
                    entered->release();
                    if (!release->tryAcquire(1, 5000)) return {};
                    if (action == "rotate") return {200, R"({"access_token":"next","refresh_token":"new"})", {}};
                    if (action == "cookie") return {200, R"({"email":"fixture@example.invalid"})", {}};
                    return {200, R"({"credits":{"balance":"1.25"}})", {}};
                });
            const auto unblock = qScopeGuard([&] { release->release(); });
            if (action == "cookie") {
                service.setCookieMode("manual");
                QVERIFY(service.setCookie("session=fixture"));
            }
            service.start(true);
            service.refreshCodex();
            QVERIFY2(entered->tryAcquire(1, 3000), qPrintable(action));
            service.setPaused(true);
            if (action == "cookie") QVERIFY(service.setCookie(""));
            else if (action == "home") service.setCodexHome(dir.filePath("other"));
            else service.setCodexSource("oauth-api");
            release->release();
            QTRY_VERIFY(!service.codex("").fetching);
            QCOMPARE(calls->load(), 1);
            if (action == "rotate") {
                const auto updated = codexauth::parseCredentials(codexauth::readAuthData(path));
                QVERIFY(updated && updated->refreshToken == "new");
            }
        }
    }
};

int main(int argc, char **argv) {
    QCoreApplication app(argc, argv);
    const QString marker = qEnvironmentVariable("ASB_TEST_CLAUDE_READY");
    if (argc == 2 && QByteArray(argv[1]) == "--version" && !marker.isEmpty()
        && QFileInfo(app.applicationFilePath()).baseName() == "claude") {
        // The parent can create the marker only if its GUI event loop remains responsive.
        for (int i = 0; i < 100; ++i) {
            if (QFileInfo::exists(marker)) {
                QTextStream(stdout) << "99.1.2 (fixture)\n";
                return 0;
            }
            QThread::msleep(20);
        }
        return 1;
    }
    CodexTest tests;
    QTEST_SET_MAIN_SOURCE_PATH
    return QTest::qExec(&tests, argc, argv);
}
#include "tst_codex.moc"
