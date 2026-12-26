#include "QuotaService.h"

#include "CodexAccounts.h"
#include "Secrets.h"

#include <QCoreApplication>
#include <QDateTime>
#include <QDesktopServices>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QProcess>
#include <QProcessEnvironment>
#include <QRegularExpression>
#include <QStandardPaths>
#include <QThreadPool>
#include <QUuid>

namespace {

constexpr qint64 kFetchIntervalMs = 60'000; // CodexRateLimitFetcher / ClaudeSupportModel throttle
constexpr int kLoginTimeoutMs = 120'000;

qint64 nowMs() { return QDateTime::currentMSecsSinceEpoch(); }

asb::quota::Http httpForGeneration(const asb::quota::Http &http,
                                   const std::shared_ptr<std::atomic<quint64>> &current, quint64 generation) {
    return [http, current, generation](const asb::quota::HttpRequest &request) {
        if (current->load() != generation) return asb::quota::HttpResponse{};
        // Let an already dispatched refresh return its rotated token for
        // fingerprint-checked persistence. Only new dispatches are suppressed.
        return http(request);
    };
}

bool authenticationRejected(const asb::quota::ClaudeResult &result) {
    return result.error == "loginRequired" || result.error == "unauthorized";
}

QString firstExisting(const QStringList &candidates) {
    for (const QString &path : candidates) {
        if (!path.isEmpty() && QFileInfo(path).isFile()) return QDir::cleanPath(path);
    }
    return QString();
}

} // namespace

QuotaService::QuotaService(QString dataDir, QString home, QObject *parent, asb::quota::Http http, ClaudeReader reader)
    : QObject(parent), m_dataDir(std::move(dataDir)), m_home(std::move(home)), m_http(std::move(http)),
      m_claudeReader(std::move(reader)) {
    setCodexHome(qEnvironmentVariable("CODEX_HOME"));
    if (const auto cookie = asb::secrets::readProtected(m_dataDir + "/secrets/openai-cookie.bin"))
        m_cookie = QString::fromUtf8(*cookie);
    if (const auto session = asb::secrets::readProtected(m_dataDir + "/secrets/claude-session.bin"))
        m_sessionKey = QString::fromUtf8(*session);
    m_codexCli = findCodexCli();
    connect(&m_timer, &QTimer::timeout, this, &QuotaService::tick);
}

QuotaService::~QuotaService() {
    m_codexGeneration->fetch_add(1);
    m_claudeGeneration->fetch_add(1);
    if (m_login) m_login->kill();
}

void QuotaService::setCodexHome(const QString &codexHomeEnv) {
    const QString path = asb::codexauth::authFilePath(m_home, codexHomeEnv);
    if (path == m_authPath) return;
    m_authPath = path;
    m_configPath = QFileInfo(m_authPath).absolutePath() + "/config.toml";
    m_accounts = std::make_unique<asb::codexauth::AccountStore>(m_dataDir, m_authPath);
    if (m_started) codexAccountChanged();
}

void QuotaService::start(bool network) {
    m_started = true;
    m_network = network;
    m_timer.start(2000); // the macOS poll timer; fetches stay throttled to one a minute
    QTimer::singleShot(0, this, &QuotaService::tick);
}

void QuotaService::setPaused(bool paused) {
    m_paused = paused;
    if (!paused) tick();
}

void QuotaService::tick() {
    if (!m_started || !m_network) return;
    // Catch logins and sign-outs done outside the app, including while monitoring is paused.
    const QString fingerprint = asb::codexauth::fingerprint(asb::codexauth::readAuthData(m_authPath));
    if (fingerprint != m_codexAuthFingerprint) {
        m_codexGeneration->fetch_add(1);
        m_codexAuthFingerprint = fingerprint;
        invalidateCodexResult();
        m_codexPending = true;
        emit changed();
    }
    const auto claudeCredentials = readClaudeOAuthCredentials();
    if (syncClaudeOAuthIdentity(claudeCredentials ? claudeCredentials->identity : QString()))
        emit changed();
    const qint64 now = nowMs();
    m_claudeRetryByOwner.removeIf([now](QHash<QString, qint64>::iterator it) { return it.value() <= now; });
    const QString webOwner = claudeWebLimitOwner();
    m_claude.retryAfterMs = m_claudeRetryByOwner.value(m_claudeOAuthIdentity);
    if (!claudeCredentials || m_lastClaudeLimitOwner == webOwner)
        m_claude.retryAfterMs = std::max(m_claude.retryAfterMs, m_claudeRetryByOwner.value(webOwner));
    if (m_claude.retryAfterMs > now) m_claude.error = QStringLiteral("rateLimited");
    else if (m_claude.error == "rateLimited") m_claude.error.clear();
    if (m_paused) return;
    if (!m_codex.fetching && (m_codexPending || now - m_codexFetchedAtMs >= kFetchIntervalMs)) startCodexFetch();
    if (!m_claude.fetching && m_claude.retryAfterMs <= now
        && (m_claudePending || now - m_claudeFetchedAtMs >= kFetchIntervalMs))
        startClaudeFetch(claudeCredentials);
}

// --- Codex -----------------------------------------------------------------------------------

QuotaService::CodexState QuotaService::codex(const QString &authFingerprint) const {
    if (authFingerprint == m_codexAuthFingerprint) return m_codex;
    CodexState state;
    state.fetching = m_codex.fetching;
    return state;
}

void QuotaService::setCodexSource(const QString &source) {
    if (source == m_codexSource) return;
    m_codexSource = source;
    codexAccountChanged();
}

void QuotaService::setCookieMode(const QString &mode) {
    if (mode == m_cookieMode) return;
    m_cookieMode = mode;
    codexAccountChanged();
}

bool QuotaService::setCookie(const QString &pasted) {
    const QString path = m_dataDir + "/secrets/openai-cookie.bin";
    const QString previous = m_cookie;
    if (pasted.trimmed().isEmpty()) {
        if (!asb::secrets::removeProtected(path)) return false;
        m_cookie.clear();
    } else {
        const QString cookie = asb::quota::sanitizeCookieHeader(pasted);
        if (cookie.isEmpty() || !asb::secrets::writeProtected(path, cookie.toUtf8())) return false;
        m_cookie = cookie;
    }
    if (m_cookie != previous && m_codexSource == "automatic" && m_cookieMode == "manual")
        codexAccountChanged();
    else
        refreshCodex();
    return true;
}

void QuotaService::refreshCodex() {
    m_codexPending = true;
    tick();
    emit changed();
}

void QuotaService::startCodexFetch() {
    m_codexPending = false;
    m_codex.fetching = true;
    m_codexFetchedAtMs = nowMs();
    const quint64 generation = m_codexGeneration->load();
    emit changed();
    asb::quota::CodexOptions options;
    options.authPath = m_authPath;
    options.configPath = m_configPath;
    if (m_codexSource == "automatic" && m_cookieMode == "manual") options.cookieHeader = m_cookie;
    const QString dataDir = m_dataDir;
    const QString authPath = m_authPath;
    options.persistRefreshed = [dataDir, authPath](const QString &oldFingerprint, const QByteArray &data) {
        asb::codexauth::AccountStore(dataDir, authPath).persistRefreshed(oldFingerprint, data);
    };
    QPointer<QuotaService> self(this);
    QThreadPool::globalInstance()->start([self, options, generation,
                                          http = httpForGeneration(m_http, m_codexGeneration, generation)] {
        const asb::quota::CodexResult result = asb::quota::fetchCodex(options, http, nowMs());
        QMetaObject::invokeMethod(QCoreApplication::instance(), [self, result, generation] {
            if (!self) return;
            CodexState &state = self->m_codex;
            state.fetching = false;
            // Started for an account (or source) that is no longer current: its numbers or errors
            // belong to that account, so drop them and fetch again for the current one.
            if (generation != self->m_codexGeneration->load()) {
                emit self->changed();
                self->tick();
                return;
            }
            const QString fingerprint = asb::codexauth::fingerprint(asb::codexauth::readAuthData(self->m_authPath));
            if (fingerprint != self->m_codexAuthFingerprint) {
                self->m_codexAuthFingerprint = fingerprint;
                self->invalidateCodexResult();
            }
            if (result.authFingerprint != fingerprint) {
                self->refreshCodex();
                return;
            }
            state.error = result.ok ? QString() : result.error;
            if (result.ok) {
                state.result = result;
                state.hasResult = true;
                state.updatedAtMs = nowMs();
            } else if (result.error == "noCredentials" || result.error == "apiKey" || result.error == "unauthorized"
                       || result.error == "refreshRejected") {
                // An auth failure makes the old numbers someone else's: drop them (as macOS does).
                self->invalidateCodexResult();
                state.error = result.error;
            }
            emit self->changed();
            if (self->m_codexPending) self->tick();
        }, Qt::QueuedConnection);
    });
}

void QuotaService::saveCurrentAccount() {
    QString error;
    m_accountMessage = m_accounts->saveCurrent(&error) ? tr("saved") : error;
    emit changed();
}

void QuotaService::switchAccount(const QString &id) {
    QString error;
    m_accountMessage = m_accounts->switchTo(id, &error) ? QString() : error;
    codexAccountChanged();
}

void QuotaService::removeAccount(const QString &id) {
    QString error;
    m_accountMessage = m_accounts->remove(id, &error) ? QString() : error;
    codexAccountChanged();
}

void QuotaService::invalidateCodexResult() {
    m_codex.hasResult = false;
    m_codex.result = {};
    m_codex.updatedAtMs = 0;
    m_codex.error.clear();
}

void QuotaService::codexAccountChanged() {
    m_codexGeneration->fetch_add(1);
    m_codexAuthFingerprint = asb::codexauth::fingerprint(asb::codexauth::readAuthData(m_authPath));
    invalidateCodexResult();
    refreshCodex();
}

QString QuotaService::findCodexCli() const {
    // CodexExecutableResolver: explicit variables, PATH (with PATHEXT), then the npm / bun / local
    // install folders.
    for (const char *name : {"CODEX_BINARY", "CODEX_CLI_PATH"}) {
        const QString explicitPath = qEnvironmentVariable(name).trimmed();
        if (QFileInfo(explicitPath).isFile()) return explicitPath;
    }
    const QString onPath = QStandardPaths::findExecutable("codex");
    if (!onPath.isEmpty()) return onPath;
    const QString appData = qEnvironmentVariable("APPDATA");
    return firstExisting({appData + "/npm/codex.cmd", m_home + "/.local/bin/codex.exe", m_home + "/.bun/bin/codex.exe",
                          qEnvironmentVariable("LOCALAPPDATA") + "/Programs/codex/codex.exe"});
}

void QuotaService::addAccount() {
    if (m_login) return;
    if (m_codexCli.isEmpty()) m_codexCli = findCodexCli();
    if (m_codexCli.isEmpty()) {
        m_accountMessage = QStringLiteral("codexCliMissing");
        emit changed();
        return;
    }
    // A throwaway CODEX_HOME: the current login stays untouched until the new one is saved.
    m_loginHome = m_dataDir + "/managed-codex-homes/" + QUuid::createUuid().toString(QUuid::WithoutBraces);
    QDir().mkpath(m_loginHome);
    auto *process = new QProcess(this);
    QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
    env.insert("CODEX_HOME", QDir::toNativeSeparators(m_loginHome));
    process->setProcessEnvironment(env);
    process->setProcessChannelMode(QProcess::MergedChannels);
    if (m_codexCli.endsWith(".cmd", Qt::CaseInsensitive) || m_codexCli.endsWith(".bat", Qt::CaseInsensitive)) {
        process->setProgram("cmd.exe");
        process->setArguments({"/d", "/c", QDir::toNativeSeparators(m_codexCli), "login"});
    } else {
        process->setProgram(m_codexCli);
        process->setArguments({"login"});
    }
    m_login = process;
    m_accountMessage = QStringLiteral("loginStarted");
    auto opened = std::make_shared<bool>(false);
    connect(process, &QProcess::readyRead, this, [process, opened] {
        static const QRegularExpression url("https://auth\\.openai\\.com/[^\\s\"'<>)]+");
        const auto match = url.match(QString::fromUtf8(process->peek(1 << 20)));
        if (match.hasMatch() && !*opened) {
            *opened = true;
            QDesktopServices::openUrl(QUrl(match.captured(0)));
        }
    });
    // Runs once: after `finished`, or after FailedToStart, which never emits `finished`.
    const auto finish = [this, process](bool ok, const QString &message) {
        if (m_login != process) return;
        m_accountMessage = message;
        QDir(m_loginHome).removeRecursively();
        process->deleteLater();
        m_login = nullptr;
        if (ok) codexAccountChanged();
        else emit changed();
    };
    connect(process, &QProcess::finished, this, [this, finish](int code, QProcess::ExitStatus status) {
        QString error;
        const bool ok = status == QProcess::NormalExit && code == 0
            && m_accounts->addFromFile(m_loginHome + "/auth.json", &error).has_value();
        finish(ok, ok ? QStringLiteral("accountAdded") : (error.isEmpty() ? QStringLiteral("loginFailed") : error));
    });
    connect(process, &QProcess::errorOccurred, this, [this, finish](QProcess::ProcessError error) {
        if (error != QProcess::FailedToStart) return; // the other errors are followed by `finished`
        m_codexCli.clear(); // the cached path may be stale (a CLI update): look it up again next time
        finish(false, QStringLiteral("loginFailed"));
    });
    QTimer::singleShot(kLoginTimeoutMs, process, [process] { process->kill(); });
    process->start();
    emit changed();
}

void QuotaService::cancelAddAccount() {
    if (m_login) m_login->kill();
}

// --- Claude ----------------------------------------------------------------------------------

void QuotaService::invalidateClaudeResult(bool keepOrganizations) {
    const auto organizations = keepOrganizations ? m_claude.result.organizations : QStringList();
    m_claude.hasResult = false;
    m_claude.result = {};
    m_claude.result.organizations = organizations;
    m_claude.updatedAtMs = 0;
}

void QuotaService::setClaudeConsent(bool allowed) {
    if (allowed == m_claudeConsent) return;
    m_claudeConsent = allowed;
    if (!allowed && m_claudeSource != "web") {
        m_claudeGeneration->fetch_add(1);
        invalidateClaudeResult();
    }
    refreshClaude();
}

void QuotaService::setClaudeSource(const QString &source) {
    if (source == m_claudeSource) return;
    m_claudeSource = source;
    m_claudeGeneration->fetch_add(1);
    invalidateClaudeResult();
    m_claude.error.clear();
    m_lastClaudeLimitOwner.clear();
    refreshClaude();
}

void QuotaService::setClaudeOrganization(const QString &uuid) {
    if (uuid == m_claudeOrganization) return;
    m_claudeOrganization = uuid;
    if (m_claudeSource != "oauth") {
        // Another organization's quota and billing: the old one's must not show, and a request
        // still in flight for it must not publish. The organization choices stay for the picker.
        m_claudeGeneration->fetch_add(1);
        invalidateClaudeResult(true);
        m_claude.error.clear();
    }
    refreshClaude();
}

bool QuotaService::setClaudeSession(const QString &pasted) {
    const QString path = m_dataDir + "/secrets/claude-session.bin";
    if (pasted.trimmed().isEmpty()) {
        if (!asb::secrets::removeProtected(path)) return false;
        if (m_sessionKey.isEmpty()) return true;
        m_sessionKey.clear();
        claudeSessionChanged();
        return true;
    }
    const QString key = asb::quota::sanitizeClaudeSessionKey(pasted);
    if (key.isEmpty() || !asb::secrets::writeProtected(path, key.toUtf8())) return false;
    if (m_sessionKey == key) return true;
    m_sessionKey = key;
    claudeSessionChanged();
    return true;
}

void QuotaService::claudeSessionChanged() {
    if (m_claudeSource != "oauth") {
        // Possibly another claude.ai account: its quota, billing and organizations must not show,
        // and a request still in flight for the old session must not publish (or re-arm a back-off).
        m_claudeGeneration->fetch_add(1);
        invalidateClaudeResult();
        m_claude.error.clear();
    }
    refreshClaude();
}

QString QuotaService::claudeWebLimitOwner() const {
    if (m_sessionKey.isEmpty() || m_claudeSource == "oauth") return {};
    return "web/" + asb::codexauth::fingerprint(m_sessionKey.toUtf8()) + '/' + m_claudeOrganization;
}

std::optional<asb::quota::ClaudeCredentials> QuotaService::readClaudeOAuthCredentials() const {
    if (!m_claudeConsent || m_claudeSource == "web") return std::nullopt;
    return m_claudeReader(m_home, qEnvironmentVariable("CLAUDE_CONFIG_DIR"));
}

bool QuotaService::syncClaudeOAuthIdentity(const QString &identity) {
    if (identity == m_claudeOAuthIdentity) return false;
    m_claudeOAuthIdentity = identity;
    m_claudeGeneration->fetch_add(1);
    const bool fetching = m_claude.fetching;
    m_claude = {};
    m_claude.fetching = fetching;
    m_lastClaudeLimitOwner.clear();
    m_claudePending = true;
    return true;
}

void QuotaService::refreshClaude() {
    m_claudePending = true;
    tick();
    emit changed();
}

namespace {

QString claudeCliVersion(const QString &home) {
    QString exe = QStandardPaths::findExecutable("claude");
    if (exe.isEmpty())
        exe = firstExisting({home + "/.local/bin/claude.exe", qEnvironmentVariable("APPDATA") + "/npm/claude.cmd"});
    if (exe.isEmpty()) return {};
    QProcess process;
    if (exe.endsWith(".cmd", Qt::CaseInsensitive)) process.start("cmd.exe", {"/d", "/c", QDir::toNativeSeparators(exe), "--version"});
    else process.start(exe, {"--version"});
    if (process.waitForFinished(5000)) {
        static const QRegularExpression version("(\\d+\\.\\d+\\.\\d+)");
        const auto match = version.match(QString::fromUtf8(process.readAllStandardOutput()));
        if (match.hasMatch()) return match.captured(1);
    } else {
        process.kill();
    }
    return {};
}

} // namespace

void QuotaService::startClaudeFetch(const std::optional<asb::quota::ClaudeCredentials> &credentials) {
    m_claudePending = false;
    m_claudeFetchedAtMs = nowMs();
    const bool useWeb = m_claudeSource != "oauth" && !m_sessionKey.isEmpty();
    if (!credentials && !useWeb) {
        m_claude.error = m_claudeSource == "web" ? QStringLiteral("noSession")
            : !m_claudeConsent ? QStringLiteral("consentRequired") : QStringLiteral("noCredentials");
        invalidateClaudeResult();
        emit changed();
        return;
    }
    m_claude.fetching = true;
    const auto cachedVersion = m_claudeVersion;
    const QString sessionKey = useWeb ? m_sessionKey : QString();
    const QString organization = m_claudeOrganization;
    const QString webOwner = claudeWebLimitOwner();
    const qint64 webRetryAfter = m_claudeRetryByOwner.value(webOwner);
    QPointer<QuotaService> self(this);
    const quint64 generation = m_claudeGeneration->load();
    const bool hadOAuthResult = m_claude.hasResult && m_claude.result.usage.source == "Claude Code OAuth";
    emit changed();
    QThreadPool::globalInstance()->start([self, credentials, cachedVersion, sessionKey, organization, generation,
                                         webOwner, webRetryAfter, hadOAuthResult, home = m_home,
                                         http = httpForGeneration(m_http, m_claudeGeneration, generation)] {
        asb::quota::ClaudeResult result;
        auto version = cachedVersion;
        if (credentials) {
            if (!version) version = claudeCliVersion(home);
            result = asb::quota::fetchClaudeOAuth(*credentials, *version, http, nowMs());
        }
        // automatic: OAuth first, then the web session; a 429 ends the chain.
        const bool usedWeb = (!credentials || !result.ok) && !sessionKey.isEmpty() && result.error != "rateLimited";
        if (usedWeb) {
            // Do not wait for a slow Web fallback to hide a rejected OAuth
            // snapshot. Its failure code may be replaced by the Web result.
            if (hadOAuthResult && authenticationRejected(result)) {
                QMetaObject::invokeMethod(QCoreApplication::instance(), [self, generation] {
                    if (!self || generation != self->m_claudeGeneration->load()) return;
                    self->invalidateClaudeResult();
                    emit self->changed();
                }, Qt::QueuedConnection);
            }
            if (webRetryAfter > nowMs()) {
                result.error = QStringLiteral("rateLimited");
                result.retryAfterMs = webRetryAfter;
            } else {
                result = asb::quota::fetchClaudeWeb(sessionKey, organization, http);
            }
        }
        const QString owner = usedWeb ? webOwner : credentials->identity;
        QMetaObject::invokeMethod(QCoreApplication::instance(), [self, result, generation, version, owner, usedWeb] {
            if (!self) return;
            ClaudeState &state = self->m_claude;
            state.fetching = false;
            if (generation == self->m_claudeGeneration->load()) {
                const auto current = self->readClaudeOAuthCredentials();
                self->syncClaudeOAuthIdentity(current ? current->identity : QString());
            }
            if (generation != self->m_claudeGeneration->load()) { // another source, or consent withdrawn
                emit self->changed();
                self->tick();
                return;
            }
            self->m_claudeVersion = version;
            if (result.error == "rateLimited") self->m_claudeRetryByOwner.insert(owner, result.retryAfterMs);
            state.error = result.ok ? QString() : result.error;
            state.retryAfterMs = result.retryAfterMs;
            self->m_lastClaudeLimitOwner = result.error == "rateLimited" ? owner : QString();
            if (result.ok) {
                state.result = result;
                state.hasResult = true;
                state.updatedAtMs = nowMs();
            } else {
                // A rejected Web session must not leave its organization picker
                // behind. A transient failure may retain only an authorized snapshot.
                if (authenticationRejected(result)
                    || (usedWeb && result.error == "chooseOrganization" && state.result.usage.source == "claude.ai"))
                    self->invalidateClaudeResult();
                // A transient failure (offline, 5xx) keeps the organization picker it had.
                if (!result.organizations.isEmpty()) state.result.organizations = result.organizations;
            }
            emit self->changed();
            if (self->m_claudePending) self->tick();
        }, Qt::QueuedConnection);
    });
}
