#include "UsageService.h"

#include <QCoreApplication>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QPointer>
#include <QSaveFile>
#include <QThreadPool>
#include <algorithm>
#include <cmath>
#include <utility>
#ifdef Q_OS_WIN
#include <QWinEventNotifier>
#include <windows.h>
#endif

namespace {

constexpr int kHistoryDays = 30;
constexpr qint64 kActiveIntervalMs = 60'000;   // tokenActivityRefreshInterval
constexpr qint64 kIdleIntervalMs = 300'000;    // tokenActivityIdleRefreshInterval
constexpr qint64 kCatalogTtlMs = 24 * 3600'000; // ModelsDevCache.ttlSeconds
constexpr qint64 kRetryMs = 3600'000;
constexpr qint64 kCatalogMaxBytes = 32 * 1024 * 1024;
constexpr qint64 kRatesMaxBytes = 128 * 1024;

qint64 nowMs() { return QDateTime::currentMSecsSinceEpoch(); }

bool writeAtomically(const QString &path, const QByteArray &data) {
    QDir().mkpath(QFileInfo(path).absolutePath());
    QSaveFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(data) == data.size() && file.commit();
}

QByteArray readFile(const QString &path, qint64 maxBytes) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly) || file.size() > maxBytes) return QByteArray();
    return file.readAll();
}

} // namespace

UsageService::UsageService(QObject *parent) : QObject(parent) {
    connect(&m_timer, &QTimer::timeout, this, &UsageService::tick);
    m_readRetry.setSingleShot(true);
    connect(&m_readRetry, &QTimer::timeout, this, [this] { requestScan(); });
#ifdef Q_OS_WIN
    m_historyTimer.setSingleShot(true);
    connect(&m_historyTimer, &QTimer::timeout, this, &UsageService::checkHistoryChanges);
    m_missingRootTimer.setInterval(1500);
    connect(&m_missingRootTimer, &QTimer::timeout, this, [this] {
        if (m_paused || m_scanning) return;
        for (const auto &root : std::as_const(m_missingRoots)) {
            if (!QFileInfo::exists(root)) continue;
            m_missingRootTimer.stop();
            requestScan();
            break;
        }
    });
#endif
}

void UsageService::setLowPower(bool lowPower) {
    m_lowPower = lowPower;
#ifdef Q_OS_WIN
    m_missingRootTimer.setInterval(lowPower ? 5000 : 1500);
#endif
}

UsageService::~UsageService() {
#ifdef Q_OS_WIN
    updateHistoryWatches({});
#endif
}

#ifdef Q_OS_WIN
// A single recursive notification per root also sees new date/project folders.
// It only invalidates local scanner data. No credential or network work here.
void UsageService::updateHistoryWatches(const QStringList &roots) {
    QStringList folders;
    m_missingRoots.clear();
    for (const QString &raw : roots) {
        QString root = QDir::fromNativeSeparators(raw);
        // A local drive may already have an extended prefix. Keep UNC and
        // other device namespaces outside this local filesystem watcher.
        if (root.startsWith("//?/") && root.size() >= 7 && root.at(4).isLetter()
            && root.mid(5, 2) == ":/") root.remove(0, 4);
        if (root.isEmpty() || root.startsWith("//")) continue;
        const QFileInfo info(root);
        if (!info.exists()) {
            // First launch can precede the first session. Check only these
            // exact names until they exist, without watching parent folders.
            if (m_missingRoots.size() < 16 && !m_missingRoots.contains(root)) m_missingRoots.append(root);
            continue;
        }
        const QString path = info.isFile() ? info.absolutePath() : info.absoluteFilePath();
        if (!path.isEmpty() && !folders.contains(path)) folders.append(path);
        // A desktop archive can contain thousands of individual audit logs.
        // Keep a bounded set of watches. Polling covers the rest and missing paths.
        if (folders.size() >= 48) break;
    }
    if (m_missingRoots.isEmpty() || m_paused) m_missingRootTimer.stop();
    else if (!m_missingRootTimer.isActive()) m_missingRootTimer.start();
    for (const QString &path : m_historyWatches.keys()) {
        if (folders.contains(path)) continue;
        auto *watch = m_historyWatches.take(path);
        watch->setEnabled(false);
        const HANDLE handle = watch->handle();
        delete watch;
        FindCloseChangeNotification(handle);
    }
    for (const QString &path : std::as_const(folders)) {
        if (m_historyWatches.contains(path)) continue;
        // Qt can enumerate long paths even when the process has no
        // longPathAware manifest. Use an absolute, normalized Win32 path.
        auto native = QDir::toNativeSeparators(QDir::cleanPath(path));
        if (native.size() >= MAX_PATH - 1 && native.at(1) == ':' && native.at(2) == '\\')
            native.prepend(QStringLiteral("\\\\?\\"));
        const HANDLE handle = FindFirstChangeNotificationW(native.toStdWString().c_str(), TRUE,
            FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_LAST_WRITE);
        if (handle == INVALID_HANDLE_VALUE) continue;
        auto *watch = new QWinEventNotifier(handle, this);
        m_historyWatches.insert(path, watch);
        connect(watch, &QWinEventNotifier::activated, this, [this, watch, path, handle] {
            watch->setEnabled(false);
            if (FindNextChangeNotification(handle)) {
                watch->setEnabled(true);
            } else {
                m_historyWatches.remove(path);
                watch->deleteLater();
                FindCloseChangeNotification(handle);
            }
            scheduleHistoryCheck();
        });
    }
}

void UsageService::scheduleHistoryCheck() {
    if (m_paused || m_historyTimer.isActive()) return;
    // Do not postpone every time another event arrives during a long response.
    const qint64 gap = m_lowPower ? 5000 : 1000;
    const qint64 elapsed = std::max<qint64>(0, nowMs() - m_completedAtMs);
    m_historyTimer.start(int(std::max<qint64>(250, gap - elapsed)));
}
#endif

void UsageService::start(const QStringList &codexRoots, std::function<QStringList()> claudeRoots,
                         const QString &cacheDir, bool network) {
    m_codexScanner = std::make_shared<asb::usage::CodexScanner>(codexRoots);
    m_claudeScanner = std::make_shared<asb::usage::ClaudeScanner>(std::move(claudeRoots));
    m_cacheDir = cacheDir;
    if (network) m_network = new QNetworkAccessManager(this);
    m_started = true;
    loadCatalog();
    loadRates();
    m_timer.start(15'000);
    QTimer::singleShot(0, this, &UsageService::tick);
}

void UsageService::setCodexRoots(const QStringList &roots) {
    if (!m_started) return;
    m_codexScanner = std::make_shared<asb::usage::CodexScanner>(roots);
    m_codex = {};
    m_completedAtMs = 0;
    m_lastInventoryMs = 0;
    m_readFailures = 0;
    const bool deferred = m_paused || m_scanning || m_checkingHistory;
    requestScan();
    if (deferred) emit changed();
}

void UsageService::setPaused(bool paused) {
    if (m_paused == paused) return;
    m_paused = paused;
    if (paused) m_readRetry.stop();
#ifdef Q_OS_WIN
    if (paused) {
        m_historyTimer.stop();
        m_missingRootTimer.stop();
    }
#endif
    if (!paused) {
        m_rescanPending = true;
        tick();
    }
}

void UsageService::setCurrency(const QString &code) {
    m_currency = code.trimmed().toUpper();
    if (m_started) tick();
    emit changed();
}

void UsageService::requestScan(bool rebuild) {
    m_rebuildPending |= rebuild;
    if (!m_started) return;
    m_rescanPending = true;
    if (!m_paused && !m_scanning && !m_checkingHistory) startScan();
}

void UsageService::checkHistoryChanges() {
    if (!m_started || m_paused) return;
    if (m_scanning || m_checkingHistory) {
        m_historyCheckPending = true;
        return;
    }
    m_historyCheckPending = false;
    // A readable, unfinished line has a comparable revision even before
    // there are usable totals. A lock or other I/O failure does not.
    const auto now = nowMs();
    if (!m_lastInventoryMs || m_rescanPending || now - m_lastInventoryMs > 8000) {
        requestScan();
        return;
    }
    m_checkingHistory = true;
    // Serialize access to scanner memo tables. Requests arriving during this
    // check are retained, even if the inventory appears unchanged.
    QPointer<UsageService> self(this);
    const auto codex = m_codexScanner;
    const auto claude = m_claudeScanner;
    const auto previousRoots = m_claude.sourceRoots;
    QThreadPool::globalInstance()->start([self, codex, claude, previousRoots, now] {
        const bool same = codex->matchesLastScan(now, kHistoryDays)
            && claude->matchesLastScan(now, kHistoryDays, previousRoots);
        QMetaObject::invokeMethod(QCoreApplication::instance(), [self, same] {
            if (!self) return;
            self->m_checkingHistory = false;
            if (self->m_paused) return;
            if (!same || self->m_rescanPending) self->requestScan();
            else if (self->m_historyCheckPending) self->checkHistoryChanges();
        }, Qt::QueuedConnection);
    });
}

void UsageService::tick() {
    if (!m_started || m_paused) return;
    const qint64 now = nowMs();
    if (m_network) {
        if ((m_catalogFetchedAtMs == 0 || now - m_catalogFetchedAtMs > kCatalogTtlMs)
            && now - m_lastCatalogAttemptMs > kRetryMs)
            fetchCatalog();
        if (m_currency != "USD" && (m_rates.isEmpty() || now >= m_ratesNextUpdateMs) && now - m_lastRatesAttemptMs > kRetryMs)
            fetchRates();
    }
    if (m_scanning || m_checkingHistory) return;
    qint64 interval = m_activity ? kActiveIntervalMs : kIdleIntervalMs;
    if (m_lowPower) interval *= 2;
    // A failed initial read already has its own retry schedule. The 15 s
    // heartbeat must not bypass the longer low-power backoff.
    if (m_rescanPending || (!m_readRetry.isActive() && (m_completedAtMs == 0 || now - m_lastScanMs >= interval)))
        startScan();
}

void UsageService::startScan() {
    m_readRetry.stop();
#ifdef Q_OS_WIN
    m_historyTimer.stop();
#endif
    m_rescanPending = false;
    m_scanning = true;
    emit changed();
#ifdef Q_OS_WIN
    // Opening usage just after a write can queue both a view request and
    // directory notifications. Merge that burst before taking the inventory.
    // Never delay the initial scan or drop events after the worker starts.
    if (m_rebuildPending || hasResult() || hasResult(true)) {
        QTimer::singleShot(45, this, &UsageService::launchScan);
        return;
    }
#endif
    launchScan();
}

void UsageService::launchScan() {
    if (m_paused) {
        m_scanning = false;
        m_rescanPending = true;
        emit changed();
        return;
    }
#ifdef Q_OS_WIN
    m_historyTimer.stop();
#endif
    m_rescanPending = false;
    m_historyCheckPending = false;
    m_activity = false;
    m_lastScanMs = nowMs();
    QPointer<UsageService> self(this);
    auto codex = m_codexScanner;
    auto claude = m_claudeScanner;
    auto catalog = m_catalog;
    const qint64 now = m_lastScanMs;
    const bool rebuild = m_rebuildPending;
    m_rebuildPending = false;
    QThreadPool::globalInstance()->start([self, codex, claude, catalog, now, rebuild] {
        if (rebuild) {
            codex->clearMemo();
            claude->clearMemo();
        }
        const asb::usage::Report codexReport = codex->scan(now, kHistoryDays, catalog.get());
        const asb::usage::Report claudeReport = claude->scan(now, kHistoryDays, catalog.get());
        QMetaObject::invokeMethod(self.data(), [self, codex, codexReport, claudeReport] {
            if (!self) return;
            if (self->m_paused) {
                self->m_scanning = false;
                self->m_rescanPending = true;
                emit self->changed();
                return;
            }
            // Even a manual rebuild can race a writer with an exclusive lock.
            // Commit each provider separately, preserving the last successful
            // report and its original timestamp when any file was unreadable.
            const auto completed = nowMs();
            // Inspect the actual read, not a retained report that may still
            // carry an earlier incomplete-tail warning after a lock.
            const bool comparable = self->m_codexScanner == codex
                && (!codexReport.readFailed || codexReport.incompleteTail)
                && (!claudeReport.readFailed || claudeReport.incompleteTail);
            self->m_lastInventoryMs = comparable ? completed : 0;
            const auto publish = [completed](const asb::usage::Report &next, asb::usage::Report &current,
                                              qint64 &completedAt) {
                // An abandoned final record must not freeze other sessions.
                // Never turn a lone unfinished record into a confirmed zero.
                if (next.readFailed && (!next.incompleteTail || next.sessions.isEmpty())) {
                    // Never reuse a prior snapshot after a confirmed identity change.
                    if (next.replacedSession) {
                        current = {};
                        completedAt = 0;
                    }
                    current.readFailed = true;
                    current.incompleteTail |= next.incompleteTail;
                    current.sourceRoots = next.sourceRoots;
                    return;
                }
                current = next;
                completedAt = completed;
            };
            if (self->m_codexScanner == codex) publish(codexReport, self->m_codex, self->m_completedAtMs);
            publish(claudeReport, self->m_claude, self->m_claudeCompletedAtMs);
#ifdef Q_OS_WIN
            self->updateHistoryWatches(self->m_codex.sourceRoots + self->m_claude.sourceRoots);
#endif
            self->m_scanning = false;
            if (self->m_codex.readFailed || self->m_claude.readFailed) {
                // Unlocking a file need not produce a file change. Back off,
                // but do not wait the full idle interval after a prolonged lock.
                const int limit = self->m_lowPower ? 30000 : 15000;
                self->m_readRetry.start(std::min(limit, 2000 << self->m_readFailures));
                self->m_readFailures = std::min(4, self->m_readFailures + 1);
            } else {
                self->m_readFailures = 0;
            }
            emit self->changed();
            if (self->m_rescanPending) self->requestScan();
            else if (self->m_historyCheckPending) self->checkHistoryChanges();
        }, Qt::QueuedConnection);
    });
}

double UsageService::roundedDisplayAmount(double value, int decimals) {
    // Match CostCurrencyStore. Keep raw USD totals intact and round only at display.
    const double scale = decimals == 0 ? 1.0 : 100.0;
    const double nanos = std::round(value * 1'000'000'000.0);
    return std::isfinite(nanos) ? std::round(nanos / (1'000'000'000.0 / scale)) / scale : value;
}

QString UsageService::moneyText(std::optional<double> amount, const QString &currency, const QLocale &locale,
                                bool partial) {
    if (!amount || !std::isfinite(*amount)) return QStringLiteral("—");
    const QString code = currency.trimmed().toUpper();
    if (code.isEmpty()) return QStringLiteral("—");
    const int decimals = code == "JPY" || code == "KRW" ? 0 : 2;
    const double value = roundedDisplayAmount(*amount, decimals);
    if (!std::isfinite(value)) return QStringLiteral("—");
    return (partial ? QStringLiteral("≥ ") : QString()) + code + ' ' + locale.toString(value, 'f', decimals);
}

QString UsageService::creditText(std::optional<double> amount, const QLocale &locale) {
    if (!amount || !std::isfinite(*amount) || *amount < 0) return QStringLiteral("—");
    // Keep fractional credits, with the same precision as CodexCreditsDisplay.number.
    if (*amount > 0 && *amount < 0.000001) return "<" + locale.toString(0.000001, 'f', 6);
    const auto formatted = [&](int digits) {
        QString value = locale.toString(*amount, 'f', digits);
        const auto zero = locale.zeroDigit();
        for (int i = 0; i < digits && value.endsWith(zero); ++i) value.chop(zero.size());
        if (value.endsWith(locale.decimalPoint())) value.chop(locale.decimalPoint().size());
        return value;
    };
    const QString ordinary = formatted(6);
    const double next = std::ceil(*amount);
    if (next <= *amount || next - *amount >= 0.000001 || ordinary != locale.toString(next, 'f', 0))
        return ordinary;
    const QString precise = formatted(12);
    return precise == ordinary ? "<" + ordinary : precise;
}

QString UsageService::creditBadge(double amount) {
    if (!std::isfinite(amount) || amount < 0) return QStringLiteral("—");
    if (amount >= 1'000) {
        // Match CodexCreditsDisplay: exact ties go to the even tenth.
        const bool millions = amount >= 999'950;
        const double raw = amount / (millions ? 100'000.0 : 100.0);
        const double base = std::floor(raw);
        const double tenths = raw - base == 0.5 && std::fmod(base, 2.0) == 0 ? base : std::round(raw);
        return QString::number(tenths / 10, 'f', 1) + (millions ? "Mc" : "Kc");
    }
    if (amount > 0 && amount < 1) return QStringLiteral("<1c");
    return QString::number(int(amount)) + 'c';
}

std::pair<double, QString> UsageService::rate(const QString &code) const {
    const QString wanted = code.trimmed().toUpper();
    if (wanted != "USD" && m_rates.contains(wanted)) return {m_rates.value(wanted), wanted};
    return {1.0, QStringLiteral("USD")};
}

// --- models.dev ------------------------------------------------------------------------------

void UsageService::loadCatalog() {
    const QString path = m_cacheDir + "/models-dev.json";
    const QByteArray data = readFile(path, kCatalogMaxBytes);
    if (data.isEmpty()) return;
    if (auto catalog = asb::usage::ModelsDevCatalog::fromJson(data); catalog && catalog->isPlausible()) {
        m_catalog = std::make_shared<const asb::usage::ModelsDevCatalog>(std::move(*catalog));
        m_catalogFetchedAtMs = QFileInfo(path).lastModified().toMSecsSinceEpoch();
    }
}

void UsageService::fetchCatalog() {
    m_lastCatalogAttemptMs = nowMs();
    QNetworkRequest request(QUrl(QStringLiteral("https://models.dev/api.json")));
    request.setTransferTimeout(20'000);
    QNetworkReply *reply = m_network->get(request);
    connect(reply, &QNetworkReply::finished, this, [this, reply] {
        reply->deleteLater();
        if (reply->error() != QNetworkReply::NoError
            || reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() != 200)
            return;
        const QByteArray data = reply->read(kCatalogMaxBytes + 1);
        if (data.size() > kCatalogMaxBytes) return;
        auto catalog = asb::usage::ModelsDevCatalog::fromJson(data);
        // An empty or partial response must not replace a good cache.
        if (!catalog || !catalog->isPlausible()) return;
        writeAtomically(m_cacheDir + "/models-dev.json", data);
        m_catalog = std::make_shared<const asb::usage::ModelsDevCatalog>(std::move(*catalog));
        m_catalogFetchedAtMs = nowMs();
        requestScan(); // re-price with the new catalog
    });
}

// --- Exchange rates --------------------------------------------------------------------------

bool UsageService::parseRates(const QByteArray &json, qint64 now, QHash<QString, double> *rates, qint64 *updatedAtMs,
                              qint64 *nextUpdateAtMs) {
    if (json.size() > kRatesMaxBytes) return false;
    const QJsonObject root = QJsonDocument::fromJson(json).object();
    if (root.value("result").toString() != "success" || root.value("base_code").toString() != "USD") return false;
    const qint64 updated = qint64(root.value("time_last_update_unix").toDouble() * 1000);
    const qint64 next = qint64(root.value("time_next_update_unix").toDouble() * 1000);
    const QJsonObject values = root.value("rates").toObject();
    QHash<QString, double> parsed;
    for (auto it = values.constBegin(); it != values.constEnd(); ++it) {
        const QString code = it.key();
        const double value = it.value().toDouble();
        const bool upper = code.size() == 3 && std::all_of(code.cbegin(), code.cend(), [](QChar c) {
            return c >= 'A' && c <= 'Z';
        });
        if (!upper || !std::isfinite(value) || value <= 0) return false;
        parsed.insert(code, value);
    }
    // CurrencyRateSnapshot.isValid
    if (updated <= 0 || updated > now + 300'000 || next <= updated || next - updated > 172'800'000
        || parsed.value("USD") != 1.0 || parsed.size() < 2)
        return false;
    *rates = parsed;
    *updatedAtMs = updated;
    *nextUpdateAtMs = next;
    return true;
}

void UsageService::loadRates() {
    const QByteArray data = readFile(m_cacheDir + "/currency-rates.json", kRatesMaxBytes);
    QHash<QString, double> rates;
    qint64 updated = 0, next = 0;
    if (!data.isEmpty() && parseRates(data, nowMs(), &rates, &updated, &next)) {
        m_rates = rates;
        m_ratesUpdatedAtMs = updated;
        m_ratesNextUpdateMs = next;
    }
}

void UsageService::fetchRates() {
    m_lastRatesAttemptMs = nowMs();
    QNetworkRequest request(QUrl(QStringLiteral("https://open.er-api.com/v6/latest/USD")));
    request.setTransferTimeout(20'000);
    QNetworkReply *reply = m_network->get(request);
    connect(reply, &QNetworkReply::finished, this, [this, reply] {
        reply->deleteLater();
        if (reply->error() != QNetworkReply::NoError
            || reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() != 200)
            return;
        const QByteArray data = reply->read(kRatesMaxBytes + 1);
        QHash<QString, double> rates;
        qint64 updated = 0, next = 0;
        if (!parseRates(data, nowMs(), &rates, &updated, &next)) return;
        writeAtomically(m_cacheDir + "/currency-rates.json", data);
        m_rates = rates;
        m_ratesUpdatedAtMs = updated;
        m_ratesNextUpdateMs = next;
        emit changed();
    });
}
