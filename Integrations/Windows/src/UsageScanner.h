// Local token usage and cost, ported from AgentSignalCostUsage (CostUsageScanner,
// CostUsageScanner+Claude, CodexUsageDetails). Read-only: it reads session logs, never writes
// them, and keeps only token counts, model names, session ids and project paths.
//
// Codex (<Codex home>\sessions, archived_sessions and the other activity roots): each
// event_msg/token_count adds the growth of the cumulative `total_token_usage` (or its
// `last_token_usage`) to the current model on the event's local day, with the macOS rules for
// divergent totals and for forked sessions, whose inherited parent totals are subtracted.
// Every token event is priced on its own, so long-context rates apply per request. Copies of
// one session (an archived copy, a file that is a byte prefix of another) count once; copies
// that disagree are left out and reported, as on macOS.
//
// Claude (CLAUDE_CONFIG_DIR\projects, ~/.claude/projects, ~/.config/claude/projects and Claude
// desktop's session folders): assistant messages with usage; streaming chunks of one message
// keep the last; a message logged by both a parent and a subagent file counts once.
//
// Simplified from macOS: no incremental append parsing or on-disk cache (unchanged files are
// memoized in memory), no paginated-history recovery, Codex Fast mode only from explicit
// service tiers in JSONL (no trace database lookup), and no Pi sessions.
#pragma once

#include "UsagePricing.h"

#include <QHash>
#include <QList>
#include <QMap>
#include <QString>
#include <QStringList>
#include <functional>
#include <memory>
#include <optional>

namespace asb::usage {

// CostUsageDayRange: report days [since, until]; events are read one day further each way.
struct DayRange {
    QString sinceKey, untilKey, scanSinceKey, scanUntilKey;
    qint64 scanSinceMs = 0; // local midnight of scanSinceKey
    static DayRange lastDays(qint64 nowMs, int days);
    bool inScan(const QString &day) const { return day >= scanSinceKey && day <= scanUntilKey; }
    bool inReport(const QString &day) const { return day >= sinceKey && day <= untilKey; }
};

// The local day ("yyyy-MM-dd") of an ISO 8601 timestamp that carries a time zone; "" otherwise.
QString dayKeyFromTimestamp(const QString &timestamp);
std::optional<qint64> msFromTimestamp(const QString &timestamp);

struct ModelDay {
    qint64 input = 0;         // Codex: input including cached; Claude: uncached input
    qint64 cached = 0;        // Codex cached input; Claude cache reads
    qint64 cacheCreation = 0; // Claude only
    qint64 output = 0;
    qint64 totalTokens = 0;   // Codex input + output; Claude all four
    std::optional<double> cost;
    qint64 unpricedTokens = 0;
    int requests = 0;
    int incomplete = 0;       // Claude requests whose usage was cut off
};

struct Day {
    QString key;
    QMap<QString, ModelDay> models;
    qint64 totalTokens = 0;
    std::optional<double> cost;
    bool partial = false; // some usage has no price
    int incomplete = 0;
};

struct Session {
    QString id;
    QString projectPath;
    qint64 lastActivityMs = 0;
    qint64 totalTokens = 0;
    std::optional<double> cost;
    bool partial = false;
    QStringList models;
};

struct Report {
    QList<Day> days; // report range only, oldest first
    QList<Session> sessions; // newest activity first
    int files = 0;
    int excludedSessions = 0; // Codex copies that disagree
    QStringList sourceRoots; // internal only, used for local change notifications
    bool readFailed = false;
    bool replacedSession = false; // a known Codex session id changed at the same path
    // A readable file ended mid-record or contains an oversized usage row.
    // Confirmed rows can be shown with a
    // warning only if no file I/O error or ambiguous session is involved.
    bool incompleteTail = false;
};

struct CodexTotals {
    qint64 input = 0, cached = 0, output = 0;
    qint64 unclassified = 0; // a total was logged without its component counts
    qint64 count() const { return input + output + unclassified; }
    bool operator==(const CodexTotals &) const = default;
};

class CodexScanner {
public:
    struct Row {
        QString day;
        QString model;
        qint64 input = 0, cached = 0, output = 0;
        qint64 timestampMs = 0;
        qint64 unclassified = 0;
        bool isFast = false;
        bool isUltrafast = false;
        bool cacheWasMissing = false;
        bool operator==(const Row &) const = default;
    };
    struct FileResult {
        QString sessionId;
        QString forkedFromId;
        QList<Row> rows;
        // A fork whose parent log was not found: scan() parses it again once the parent shows up.
        QString missingForkParent;
        bool oversized = false; // readable line, but beyond the billing parser's limit
    };
    struct ForkBaseline {
        bool resolved = false;
        bool parentMissing = false; // no log of the parent session (vs. no fork time to look up)
        std::optional<CodexTotals> totals;
        bool oversized = false;
    };
    using Resolver = std::function<ForkBaseline(const QString &parentId, const QString &forkedAt)>;

    // `roots`: folders holding rollout-*.jsonl files (searched recursively).
    explicit CodexScanner(QStringList roots);
    void clearMemo();
    bool matchesLastScan(qint64 nowMs, int days) const;
    Report scan(qint64 nowMs, int days, const ModelsDevCatalog *catalog);

    // An interrupted counter sets readOk to false. An unidentified final
    // object also sets incompleteTail so scan() can check for lost rows.
    static FileResult parseFile(const QString &path, const DayRange &range, const Resolver &resolver = {},
                                bool *readOk = nullptr, bool *incompleteTail = nullptr);

private:
    struct Memo;
    QStringList m_roots;
    std::shared_ptr<Memo> m_memo;
};

class ClaudeScanner {
public:
    struct Row {
        QString day;
        QString model;
        QString sessionId, messageId, requestId;
        qint64 timestampMs = 0;
        bool sidechain = false;
        bool subagent = false;
        qint64 input = 0, cacheRead = 0, cacheCreate = 0, cacheCreate1h = 0, output = 0;
        qint64 costNanos = 0;
        bool costPriced = false;
        bool incomplete = false;
        bool isFast = false;
        bool operator==(const Row &) const = default;
    };

    // `roots`: projects folders (searched recursively) or single .jsonl files.
    explicit ClaudeScanner(QStringList roots);
    // Roots looked up again on every scan, so history folders created later (a new Claude desktop
    // session) are found. Called on the scanning thread.
    explicit ClaudeScanner(std::function<QStringList()> roots);
    void clearMemo();
    bool matchesLastScan(qint64 nowMs, int days, const QStringList &previousRoots) const;
    Report scan(qint64 nowMs, int days, const ModelsDevCatalog *catalog);

    static QList<Row> parseFile(const QString &path, const DayRange &range, const ModelsDevCatalog *catalog,
                                bool *readOk = nullptr, bool *incompleteTail = nullptr,
                                bool *oversizedAssistant = nullptr);
    // ClaudeHistoryRoots.projects for Windows (%APPDATA%\Claude stands in for Application Support).
    static QStringList defaultRoots(const QString &home, const QString &configDirEnv, const QString &appData);

private:
    struct Memo;
    QStringList m_roots;
    std::function<QStringList()> m_rootsProvider;
    std::shared_ptr<Memo> m_memo;
};

} // namespace asb::usage
