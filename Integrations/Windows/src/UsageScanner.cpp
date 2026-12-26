#include "UsageScanner.h"

#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonArray>
#include <QSet>
#include <QTimeZone>
#include <algorithm>
#include <cmath>
#include <limits>
#ifdef Q_OS_WIN
#include <io.h>
#include <windows.h>
#endif

namespace asb::usage {
namespace {

constexpr qint64 kCodexMaxLineBytes = 8 * 1024 * 1024;
constexpr qint64 kClaudeMaxLineBytes = 8 * 1024 * 1024;
constexpr double kCostScale = 1'000'000'000.0;

// A bounded JSON prefix may end in a large prompt or a writer's unfinished
// record. Only read complete direct members, never fields embedded in content.
struct JsonPrefix {
    const QByteArray &bytes;
    qsizetype skip(qsizetype i) const {
        while (i < bytes.size() && (bytes[i] == ' ' || bytes[i] == '\r' || bytes[i] == '\t')) ++i;
        return i;
    }
    qsizetype stringEnd(qsizetype i) const {
        for (++i; i < bytes.size(); ++i) {
            if (bytes[i] == '\\') ++i;
            else if (bytes[i] == '"') return i;
        }
        return -1;
    }
    qsizetype field(qsizetype object, QByteArrayView key) const {
        if (object < 0 || object >= bytes.size() || bytes[object] != '{') return -1;
        int depth = 1;
        for (auto i = object + 1; i < bytes.size(); ++i) {
            if (bytes[i] == '{' || bytes[i] == '[') ++depth;
            else if (bytes[i] == '}' || bytes[i] == ']') {
                if (--depth == 0) break;
            } else if (bytes[i] == '"') {
                const auto end = stringEnd(i);
                if (end < 0) return -1;
                if (depth == 1 && QByteArrayView(bytes).sliced(i + 1, end - i - 1) == key) {
                    const auto colon = skip(end + 1);
                    if (colon < bytes.size() && bytes[colon] == ':') return skip(colon + 1);
                }
                i = end;
            }
        }
        return -1;
    }
    QString text(qsizetype object, QByteArrayView key) const {
        const auto value = field(object, key);
        if (value < 0 || value >= bytes.size() || bytes[value] != '"') return {};
        const auto end = stringEnd(value);
        if (end < 0) return {};
        const auto token = QJsonDocument::fromJson("[" + bytes.mid(value, end - value + 1) + "]").array();
        return token.isEmpty() ? QString() : token.at(0).toString();
    }
    enum class Tail { Other, Undetermined, Usage };

    Tail tailKind() const {
        const auto root = skip(0);
        if (root == bytes.size() || bytes[root] != '{') return Tail::Other;
        const auto type = text(root, "type");
        const auto payload = field(root, "payload");
        if (type == "event_msg" || (type.isEmpty() && payload >= 0)) {
            const auto event = text(payload, "type");
            if (event == "token_count") return Tail::Usage;
            if (!event.isEmpty()) return Tail::Other;
            // A JSON writer can emit info before either of the type fields.
            const auto info = field(payload, "info");
            if (field(info, "total_token_usage") >= 0 || field(info, "last_token_usage") >= 0)
                return Tail::Usage;
            return Tail::Undetermined;
        }
        const auto message = field(root, "message");
        if (type == "assistant" || (type.isEmpty() && message >= 0)) {
            if (field(message, "usage") >= 0) return Tail::Usage;
            if (!type.isEmpty() && field(message, "content") >= 0) return Tail::Other;
            return Tail::Undetermined;
        }
        if (type == "token_count" || field(root, "usage") >= 0) return Tail::Usage;
        return type.isEmpty() && field(root, "content") < 0 ? Tail::Undetermined : Tail::Other;
    }
};

// A partial append can coexist with other newly completed records. Publish
// those only when the full set of previously confirmed rows survives in order.
template <typename Row, typename Same>
bool retainsRows(const QList<Row> &before, const QList<Row> &after, const DayRange &range, Same same) {
    if (before.isEmpty() || after.isEmpty()) return false;
    auto cursor = after.cbegin();
    for (const auto &row : before) {
        // Applying the same request to a later window legitimately removes
        // rows outside its scan interval. Verify all remaining rows in order.
        if (!range.inScan(row.day)) continue;
        cursor = std::find_if(cursor, after.cend(), [&](const Row &candidate) { return same(row, candidate); });
        if (cursor == after.cend()) return false;
        ++cursor;
    }
    return true;
}

// Beyond the per-line limit, inspect only the top-level type. The key
// can follow a large content block. Never match text inside a tool result.
struct ClaudeLargeLine {
    qint64 depth = 0;
    bool quoted = false, escaped = false, typeValue = false, done = false;
    QByteArray token;

    bool assistant(QByteArrayView part) {
        if (done) return false;
        for (const char ch : part) {
            if (quoted) {
                if (escaped) escaped = false;
                else if (ch == '\\') escaped = true;
                else if (ch == '"') {
                    quoted = false;
                    // JSON keys and values can use Unicode escapes. Decode
                    // only the bounded token, never the discarded message.
                    if (depth == 1 && token.contains('\\')) {
                        const auto string = QJsonDocument::fromJson("[\"" + token + "\"]").array();
                        token = string.isEmpty() ? QByteArray() : string.first().toString().toUtf8();
                    }
                    if (depth == 1 && typeValue) {
                        done = true;
                        return token == "assistant";
                    }
                    continue;
                }
                if (depth == 1 && token.size() < 64) token.append(ch);
            } else if (ch == '"') {
                quoted = true;
                token.clear();
            } else if (ch == '{' || ch == '[') ++depth;
            else if (ch == '}' || ch == ']') --depth;
            else if (depth == 1 && ch == ':') typeValue = token == "type";
            else if (depth == 1 && ch == ',') typeValue = false;
        }
        return false;
    }
};

// Oversized Codex records may put their type or session id after a large
// instructions block. Retain only small direct identity and context strings.
// Never turn a number from a clipped event into a billable counter.
struct CodexLargeLine {
    enum Scope { Ignore, Root, Payload, Info, Settings };
    Scope scopes[4]{};
    QJsonObject fields[5];
    qint64 depth = 0;
    bool quoted = false, escaped = false, ignored = false, sawCounters = false;
    QByteArray token, key;

    void consume(QByteArrayView part) {
        if (ignored) return;
        for (const auto ch : part) {
            const auto scope = depth > 0 && depth < 4 ? scopes[depth] : Ignore;
            if (quoted) {
                if (escaped) escaped = false;
                else if (ch == '\\') escaped = true;
                else if (ch == '"') {
                    quoted = false;
                    if (scope == Ignore || token.size() > 4096) { token.clear(); continue; }
                    if (token.contains('\\')) {
                        const auto value = QJsonDocument::fromJson("[\"" + token + "\"]").array();
                        token = value.isEmpty() ? QByteArray() : value.first().toString().toUtf8();
                    }
                    if (key.isEmpty()) continue;
                    if (scope == Root && key == "type" && (token == "response_item" || token == "compacted")) {
                        ignored = true;
                        return;
                    }
                    static const QSet<QByteArray> selected = {
                        "type","timestamp","id","session_id","sessionId","cwd","forked_from_id","forkedFromId",
                        "parent_session_id","parentSessionId","turn_id","turnId","thread_id","model","model_name","service_tier"
                    };
                    if (selected.contains(key)) fields[scope].insert(QString::fromLatin1(key),QString::fromUtf8(token));
                    continue;
                }
                if (scope != Ignore && token.size() <= 4096) token.append(ch);
            } else if (ch == '"') {
                quoted = true;
                token.clear();
            } else if (ch == '{' || ch == '[') {
                Scope next = Ignore;
                if (ch == '{') {
                    if (depth == 0) next = Root;
                    else if (scope == Root && key == "payload") next = Payload;
                    else if (scope == Payload && key == "info") next = Info;
                    else if (scope == Payload && key == "thread_settings") next = Settings;
                }
                if (++depth > 0 && depth < 4) scopes[depth] = next;
                key.clear();
            } else if (ch == '}' || ch == ']') {
                --depth;
                key.clear();
            } else if (scope != Ignore && ch == ':') {
                key = token;
                if (scope == Info && (key == "total_token_usage" || key == "last_token_usage")) sawCounters = true;
            } else if (ch == ',') key.clear();
            else if (scope != Ignore && ch == 'n' && key == "service_tier")
                fields[scope].insert("service_tier",QJsonValue::Null);
        }
    }
    QByteArray envelope() {
        if (ignored) return {};
        // An interrupted writer may put both type fields after the counts.
        // Route only a direct counter to the gap handler, without any values.
        const auto root = fields[Root].value("type").toString();
        const auto event = fields[Payload].value("type").toString();
        if ((root.isEmpty() || root == "event_msg") && (event == "token_count" || (sawCounters && event.isEmpty()))) {
            fields[Root].insert("type","event_msg");
            fields[Payload].insert("type","token_count");
        }
        if (fields[Root].isEmpty()) return {};
        if (!fields[Info].isEmpty()) fields[Payload].insert("info",fields[Info]);
        if (!fields[Settings].isEmpty()) fields[Payload].insert("thread_settings",fields[Settings]);
        fields[Root].insert("payload",fields[Payload]);
        return QJsonDocument(fields[Root]).toJson(QJsonDocument::Compact);
    }
};

// CostUsageJsonl.scan: every line, with lines longer than `maxLineBytes` cut to that length and
// flagged. `onLine` returns false to stop. False when the file cannot be opened or a read fails
// part way (a file locked mid-write, say): the caller must not cache what it got.
// Only billing passes request a tail check. Metadata discovery must not
// report an interrupted usage row as a separate file I/O failure.
bool forEachLine(const QString &path, qint64 maxLineBytes, const std::function<bool(const QByteArray &, bool)> &onLine,
                 bool *incompleteTail = nullptr, bool *oversizedAssistant = nullptr) {
    if (incompleteTail) *incompleteTail = false;
    if (oversizedAssistant) *oversizedAssistant = false;
    ClaudeLargeLine probe;
    CodexLargeLine codex;
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) return false;
    QByteArray pending;
    QByteArray lastLine;
    bool truncated = false;
    const auto emitLine = [&]() {
        if (pending.endsWith('\r')) pending.chop(1);
        if (incompleteTail && !pending.trimmed().isEmpty()) lastLine = truncated ? QByteArray() : pending;
        if (truncated && !oversizedAssistant) {
            pending = codex.envelope();
            codex = {};
        }
        const bool go = onLine(pending, truncated);
        pending.clear();
        if (truncated && oversizedAssistant) {
            // The writer may not have reached the final type field yet.
            if (!probe.done) *oversizedAssistant = true;
            probe = {};
        }
        truncated = false;
        return go;
    };
    while (true) {
        const QByteArray chunk = file.read(1 << 20);
        if (chunk.isEmpty()) {
            if (file.error() != QFileDevice::NoError) return false;
            break;
        }
        qsizetype start = 0;
        while (start < chunk.size()) {
            const qsizetype newline = chunk.indexOf('\n', start);
            const qsizetype end = newline < 0 ? chunk.size() : newline;
            const qsizetype length = end - start;
            // CRLF is one delimiter, even if the two bytes span chunks.
            // Retain a possible CR until the next byte confirms the ending.
            const bool lastCR = length > 0 ? chunk[end - 1] == '\r' : pending.endsWith('\r');
            const bool exceeds = pending.size() + length - (lastCR ? 1 : 0) > maxLineBytes;
            if (oversizedAssistant && !*oversizedAssistant && (truncated || exceeds)) {
                *oversizedAssistant = (!truncated && probe.assistant(pending))
                    || probe.assistant(QByteArrayView(chunk).sliced(start, length));
            }
            if (!oversizedAssistant && (truncated || exceeds)) {
                if (!truncated) codex.consume(pending);
                codex.consume(QByteArrayView(chunk).sliced(start, length));
            }
            if (!truncated) {
                if (exceeds) {
                    if (pending.size() > maxLineBytes) pending.truncate(maxLineBytes);
                    pending.append(chunk.constData() + start, maxLineBytes - pending.size());
                    truncated = true;
                } else {
                    pending.append(chunk.constData() + start, length);
                }
            }
            if (newline < 0) break;
            if (!emitLine()) return true;
            start = newline + 1;
        }
    }
    if (!pending.isEmpty() || truncated) emitLine();
    // A final JSON object can be valid without a trailing newline. A broken
    // usage record cannot establish a zero total. Recheck only the last row
    // so a permanently malformed middle line will not block newer results.
    if (incompleteTail && !lastLine.isEmpty() && !QJsonDocument::fromJson(lastLine).isObject()) {
        const auto kind = JsonPrefix{lastLine}.tailKind();
        // An unidentified prefix is harmless on a new file. A previous
        // confirmed ledger, if any, must still be present before publishing.
        *incompleteTail = kind != JsonPrefix::Tail::Other;
        return kind != JsonPrefix::Tail::Usage;
    }
    return true;
}

QJsonObject parseObject(const QByteArray &line) {
    QJsonParseError error;
    const QJsonDocument document = QJsonDocument::fromJson(line, &error);
    return error.error == QJsonParseError::NoError && document.isObject() ? document.object() : QJsonObject();
}

// JSON consumers also read these counters as doubles. Keep only exact, nonnegative integers.
std::optional<qint64> counter(const QJsonValue &value) {
    constexpr qint64 maxExact = (qint64(1) << 53) - 1;
    const qint64 count = value.toInteger(-1);
    if (count < 0 || count > maxExact) return std::nullopt;
    return count;
}

QString trimmedString(const QJsonObject &object, std::initializer_list<const char *> keys) {
    for (const char *key : keys) {
        const QString value = object.value(QLatin1String(key)).toString().trimmed();
        if (!value.isEmpty()) return value;
    }
    return QString();
}

// codexSessionId(from:payload:): payload first, then the line itself.
QString codexSessionId(const QJsonObject &object, const QJsonObject &payload) {
    for (const QJsonObject *container : {&payload, &object}) {
        const QString id = trimmedString(*container, {"id", "session_id", "sessionId"});
        if (!id.isEmpty()) return id;
    }
    return QString();
}

QString codexForkParentId(const QJsonObject &payload) {
    return trimmedString(payload, {"forked_from_id", "forkedFromId", "parent_session_id", "parentSessionId"});
}

struct CounterGaps {
    bool input = false, cached = false, output = false;
    qint64 deferredCached = 0;

    qint64 attributeCached(const CodexTotals &delta) {
        const auto immediate = std::min(delta.cached, delta.input);
        const auto recovered = std::min(deferredCached, delta.input - immediate);
        deferredCached -= recovered;
        if (input) deferredCached += delta.cached - immediate;
        return immediate + recovered;
    }
};

struct LoggedCounters {
    std::optional<qint64> input, cached, output, total;

    explicit LoggedCounters(const QJsonObject &usage)
        : input(counter(usage.value("input_tokens"))), cached(counter(usage.value("cached_input_tokens"))),
          output(counter(usage.value("output_tokens"))), total(counter(usage.value("total_tokens"))) {
        if (!cached) cached = counter(usage.value("cache_read_input_tokens"));
    }

    std::optional<CodexTotals> resolved(const std::optional<CodexTotals> &baseline = {},
                                        const std::optional<CodexTotals> &last = {},
                                        const std::optional<CodexTotals> &inherited = {}) const {
        if (!input && !output) {
            if (total) return CodexTotals{0, 0, 0, *total};
            if (!cached) return std::nullopt;
        }
        // An absent cumulative field keeps its baseline and any known turn delta.
        const auto carried = [&](qint64 CodexTotals::*field) {
            return (baseline ? (*baseline).*field : 0) + (inherited ? (*inherited).*field : 0)
                 + (last ? (*last).*field : 0);
        };
        return CodexTotals{input.value_or(carried(&CodexTotals::input)),
                           cached.value_or(carried(&CodexTotals::cached)),
                           output.value_or(carried(&CodexTotals::output))};
    }

    // After an oversized event, omitted fields have no trustworthy baseline.
    // An aggregate can anchor the count but cannot recover its token prices.
    std::optional<CodexTotals> checkpoint() const {
        if (input && cached && output) return CodexTotals{*input, *cached, *output};
        if (input && output) return CodexTotals{0, 0, 0, *input + *output};
        if (total && *total >= input.value_or(0) + output.value_or(0)) return CodexTotals{0, 0, 0, *total};
        return std::nullopt;
    }

    std::optional<CodexTotals> cumulative(const std::optional<CodexTotals> &baseline,
                                          std::optional<CodexTotals> &last, CounterGaps &gaps,
                                          const std::optional<CodexTotals> &inherited = {}) const {
        const auto counts = resolved(baseline, last, inherited);
        if (!counts) return std::nullopt;
        if (counts->unclassified) {
            gaps = {};
            return counts;
        }
        if (!baseline || baseline->unclassified) {
            gaps = {!input, !cached, !output};
            return counts;
        }
        if (counts->input < baseline->input || counts->cached < baseline->cached) gaps.deferredCached = 0;
        // When a counter returns, the latest turn alone may omit growth during the gap.
        const auto reconcile = [&](const std::optional<qint64> &value, qint64 CodexTotals::*field, bool &gap) {
            if (gap && value && last && !last->unclassified) {
                const auto growth = *value - (*baseline).*field - (inherited ? (*inherited).*field : 0);
                (*last).*field = std::max((*last).*field, growth);
            }
            gap = !value;
        };
        reconcile(input, &CodexTotals::input, gaps.input);
        reconcile(cached, &CodexTotals::cached, gaps.cached);
        reconcile(output, &CodexTotals::output, gaps.output);
        return counts;
    }
};

CodexTotals add(const CodexTotals &a, const CodexTotals &b) {
    return {a.input + b.input, a.cached + b.cached, a.output + b.output, a.unclassified + b.unclassified};
}
CodexTotals minTotals(const CodexTotals &a, const CodexTotals &b) {
    if (a.unclassified || b.unclassified) return a.count() <= b.count() ? a : b;
    return {std::min(a.input, b.input), std::min(a.cached, b.cached), std::min(a.output, b.output)};
}
bool atLeast(const CodexTotals &a, const CodexTotals &b) {
    if (a.unclassified || b.unclassified) return a.count() >= b.count();
    return a.input >= b.input && a.cached >= b.cached && a.output >= b.output;
}
bool atMost(const CodexTotals &a, const CodexTotals &b) {
    if (a.unclassified || b.unclassified) return a.count() <= b.count();
    return a.input <= b.input && a.cached <= b.cached && a.output <= b.output;
}
bool totalsEqual(const std::optional<CodexTotals> &a, const std::optional<CodexTotals> &b) {
    if (a && b && (a->unclassified || b->unclassified)) return a->count() == b->count();
    return a.has_value() == b.has_value() && (!a || *a == *b);
}
CodexTotals totalDelta(const std::optional<CodexTotals> &baseline, const CodexTotals &current) {
    const CodexTotals b = baseline.value_or(CodexTotals{});
    if (b.unclassified || current.unclassified)
        return {0, 0, 0, std::max<qint64>(0, current.count() - b.count())};
    return {std::max<qint64>(0, current.input - b.input), std::max<qint64>(0, current.cached - b.cached),
            std::max<qint64>(0, current.output - b.output)};
}
CodexTotals divergentTotalDelta(const std::optional<CodexTotals> &rawBaseline,
                                const std::optional<CodexTotals> &countedBaseline, const CodexTotals &current) {
    const CodexTotals raw = rawBaseline.value_or(CodexTotals{});
    const CodexTotals counted = countedBaseline.value_or(CodexTotals{});
    const auto delta = [](qint64 r, qint64 c, qint64 now) {
        return now >= r ? std::max<qint64>(0, now - r) : std::max<qint64>(0, now - c);
    };
    if (raw.unclassified || counted.unclassified || current.unclassified)
        return {0, 0, 0, delta(raw.count(), counted.count(), current.count())};
    return {delta(raw.input, counted.input, current.input), delta(raw.cached, counted.cached, current.cached),
            delta(raw.output, counted.output, current.output)};
}
bool shouldPreferTotalDelta(const std::optional<CodexTotals> &rawBaseline, const CodexTotals &currentTotal,
                            const CodexTotals &totalDeltaValue, const CodexTotals &lastDelta, bool sawDivergent) {
    if (sawDivergent || !rawBaseline) return false;
    if (totalDeltaValue.unclassified && totalDeltaValue.count() == lastDelta.count()) return false;
    return atLeast(currentTotal, *rawBaseline) && atMost(totalDeltaValue, lastDelta);
}
CodexTotals subtractInherited(const CodexTotals &raw, const std::optional<CodexTotals> &inherited) {
    return inherited ? totalDelta(inherited, raw) : raw;
}

bool contains(const QByteArray &line, const char *needle) { return line.contains(needle); }

struct CodexMeta {
    QString sessionId;
    QString forkedFromId;
    QString forkTimestamp;
    QString cwd; // from the first line only, as CodexUsageDetails.readProjectPath
};

// parseCodexSessionMetadata: the first session_meta line anywhere in the file. `readOk` is false
// when the file could not be read.
CodexMeta readCodexMeta(const QString &path, bool *readOk = nullptr) {
    CodexMeta meta;
    bool firstLine = true;
    const bool ok = forEachLine(path, kCodexMaxLineBytes, [&](const QByteArray &line, bool) {
        const bool isFirst = firstLine;
        firstLine = false;
        if (!contains(line, "session_meta") && !contains(line, "\\u")) return true;
        const QJsonObject object = parseObject(line);
        if (object.value("type").toString() != "session_meta") return true;
        const QJsonObject payload = object.value("payload").toObject();
        meta.sessionId = codexSessionId(object, payload);
        meta.forkedFromId = codexForkParentId(payload);
        meta.forkTimestamp = payload.value("timestamp").toString(object.value("timestamp").toString());
        const QString cwd = payload.value("cwd").toString();
        const auto matchesSession = [&](const QJsonObject &source, bool isPayload) {
            // A fork's session_id can name its root. Its own payload.id
            // still identifies the child, just as in codexSessionId().
            const bool hasOwnID = isPayload && !source.value("id").toString().trimmed().isEmpty();
            for (const char *key : {"id", "session_id", "sessionId"}) {
                if (hasOwnID && QLatin1String(key) == QLatin1String("session_id")) continue;
                const QString id = source.value(QLatin1String(key)).toString().trimmed();
                if (!id.isEmpty() && id != meta.sessionId) return false;
            }
            return true;
        };
        if (isFirst && QDir::isAbsolutePath(cwd) && !cwd.contains(QChar(0))
            && matchesSession(payload, true) && matchesSession(object, false))
            meta.cwd = QDir::toNativeSeparators(QDir::cleanPath(cwd));
        return false;
    });
    if (readOk) *readOk = ok;
    return meta;
}

struct TimestampedTotals {
    QString timestamp;
    std::optional<qint64> ms;
    CodexTotals totals;
    bool unknown = false;
};

// parseCodexTokenSnapshots: the counted cumulative totals after each token event of a parent.
QList<TimestampedTotals> readCodexSnapshots(const QString &path, QString *sessionId) {
    QList<TimestampedTotals> snapshots;
    std::optional<CodexTotals> previous, rawBaseline;
    CounterGaps gaps;
    bool sawDivergent = false, missingCounter = false;
    forEachLine(path, kCodexMaxLineBytes, [&](const QByteArray &line, bool truncated) {
        if (line.isEmpty()) return true;
        if (!contains(line, "session_meta") && !contains(line, "token_count") && !contains(line, "\\u")) return true;
        const QJsonObject object = parseObject(line);
        const QString type = object.value("type").toString();
        if (type == "session_meta") {
            if (sessionId->isEmpty()) *sessionId = codexSessionId(object, object.value("payload").toObject());
            return true;
        }
        if (type != "event_msg") return true;
        const QJsonObject payload = object.value("payload").toObject();
        if (payload.value("type").toString() != "token_count") return true;
        const QString timestamp = object.value("timestamp").toString();
        if (timestamp.isEmpty() && !truncated) return true;
        if (truncated) {
            snapshots.append({timestamp, msFromTimestamp(timestamp), {}, true});
            missingCounter = true;
            previous.reset();
            rawBaseline.reset();
            gaps = {};
            sawDivergent = false;
            return true;
        }
        const QJsonObject info = payload.value("info").toObject();
        auto last = LoggedCounters(info.value("last_token_usage").toObject()).resolved();
        const LoggedCounters counters(info.value("total_token_usage").toObject());
        const auto total = missingCounter ? counters.checkpoint() : counters.cumulative(rawBaseline, last, gaps);
        if (missingCounter) {
            if (!total) return true;
            missingCounter = false;
            last.reset();
        }
        if (last) {
            const CodexTotals base = previous.value_or(CodexTotals{});
            CodexTotals counted = *last;
            if (total) {
                const CodexTotals byTotal = totalDelta(rawBaseline, *total);
                if (shouldPreferTotalDelta(rawBaseline, *total, byTotal, *last, sawDivergent)) counted = byTotal;
                const CodexTotals next = add(base, counted);
                previous = next;
                rawBaseline = *total;
                if (!totalsEqual(total, next)) sawDivergent = true;
            } else {
                previous = add(base, counted);
                rawBaseline = previous;
            }
            snapshots.append({timestamp, msFromTimestamp(timestamp), *previous});
        } else if (total) {
            const CodexTotals delta = sawDivergent ? divergentTotalDelta(rawBaseline, previous, *total)
                                                   : totalDelta(rawBaseline, *total);
            const CodexTotals counted = add(previous.value_or(CodexTotals{}), delta);
            previous = counted;
            rawBaseline = *total;
            if (!(*total == counted)) sawDivergent = true;
            snapshots.append({timestamp, msFromTimestamp(timestamp), counted});
        }
        return true;
    });
    return snapshots;
}

// Content of `shorter` is a byte prefix of `longer` (codexFilePrefixRelationship).
bool isBytePrefix(const QString &shorter, const QString &longer) {
    QFile a(shorter), b(longer);
    if (!a.open(QIODevice::ReadOnly) || !b.open(QIODevice::ReadOnly) || a.size() > b.size()) return false;
    while (!a.atEnd()) {
        const QByteArray x = a.read(1 << 20);
        if (x.isEmpty() || b.read(x.size()) != x) return false;
    }
    return true;
}

enum class Contribution { None, Usage, Unresolved };

Contribution contribution(const QFileInfo &info, const CodexMeta &expected) {
    QFile file(info.absoluteFilePath());
    if (!file.open(QIODevice::ReadOnly)) return Contribution::Unresolved;
    bool sawMetadata = false;
    while (!file.atEnd()) {
        const QByteArray line = file.readLine(kCodexMaxLineBytes + 3);
        if (!line.endsWith('\n') || line.size() - (line.endsWith("\r\n") ? 2 : 1) > kCodexMaxLineBytes)
            return Contribution::Unresolved;
        if (line.trimmed().isEmpty()) continue;
        const auto object = parseObject(line);
        const auto type = object.value("type").toString();
        const auto payload = object.value("payload").toObject();
        if (type == "session_meta") {
            if (sawMetadata || codexSessionId(object, payload) != expected.sessionId
                || codexForkParentId(payload) != expected.forkedFromId
                || payload.value("timestamp").toString(object.value("timestamp").toString()) != expected.forkTimestamp)
                return Contribution::Unresolved;
            sawMetadata = true;
        }
        if (!sawMetadata || type.isEmpty() || type == "token_count") return Contribution::Unresolved;
        if (payload.value("type").toString() != "token_count") continue;
        if (type != "event_msg") return Contribution::Unresolved;
        const auto counts = payload.value("info");
        if (counts.isNull() || counts.isUndefined()) continue;
        if (!counts.isObject()) return Contribution::Unresolved;
        for (const char *key : {"total_token_usage", "last_token_usage"}) {
            const auto value = counts.toObject().value(QLatin1String(key));
            if (value.isNull() || value.isUndefined()) continue;
            const auto usage = value.toObject();
            for (const char *field : {"input_tokens", "cached_input_tokens", "output_tokens", "total_tokens"})
                if (usage.value(QLatin1String(field)).isDouble()) return Contribution::Usage;
            return Contribution::Unresolved;
        }
    }
    return sawMetadata && file.error() == QFileDevice::NoError ? Contribution::None : Contribution::Unresolved;
}

QString canonicalCodexFile(QList<QFileInfo> copies) {
    if (copies.isEmpty()) return {};
    if (copies.size() == 1) return copies.first().absoluteFilePath();
    std::stable_sort(copies.begin(), copies.end(), [](const auto &a, const auto &b) { return a.size() > b.size(); });
    const auto coveringCopy = [](const QList<QFileInfo> &group) -> QString {
        if (group.isEmpty()) return {};
        const QString owner = group.first().absoluteFilePath();
        for (qsizetype i = 1; i < group.size(); ++i)
            if (!isBytePrefix(group.at(i).absoluteFilePath(), owner)) return {};
        return owner;
    };
    QString owner = coveringCopy(copies);
    if (owner.isEmpty()) {
        const auto first = readCodexMeta(copies.first().absoluteFilePath());
        QList<QFileInfo> contributing;
        for (const auto &copy : std::as_const(copies)) {
            const auto meta = readCodexMeta(copy.absoluteFilePath());
            if (meta.sessionId.isEmpty() || meta.sessionId != first.sessionId || meta.forkedFromId != first.forkedFromId
                || (!meta.forkedFromId.isEmpty() && (meta.forkTimestamp.isEmpty() || meta.forkTimestamp != first.forkTimestamp)))
                return {};
            switch (contribution(copy, meta)) {
            case Contribution::Unresolved: return {};
            case Contribution::Usage: contributing.append(copy); break;
            case Contribution::None: break;
            }
        }
        owner = coveringCopy(contributing);
    }
    for (const auto &copy : std::as_const(copies)) {
        const QFileInfo current(copy.absoluteFilePath());
        if (!current.isFile() || current.size() != copy.size() || current.lastModified() != copy.lastModified()) return {};
    }
    return owner;
}

QString nonblank(const QString &value) { return value.trimmed().isEmpty() ? QString() : value; }

// Match project paths and usage rows using the same session identity.
QString claudeSessionId(const QJsonObject &object) {
    if (auto id = nonblank(object.value("sessionId").toString()); !id.isEmpty()) return id;
    if (auto id = nonblank(object.value("session_id").toString()); !id.isEmpty()) return id;
    if (auto id = nonblank(object.value("metadata").toObject().value("sessionId").toString()); !id.isEmpty()) return id;
    return nonblank(object.value("message").toObject().value("metadata").toObject().value("sessionId").toString());
}

QString projectFromClaudeHeader(const QString &path, const QString &sessionId) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) return QString();
    const QByteArray data = file.read(65'536);
    for (const QByteArray &line : data.split('\n')) {
        const QJsonObject object = parseObject(line);
        if (object.isEmpty()) continue;
        // Anonymous rows form a separate file group and cannot borrow a named session's cwd.
        if (claudeSessionId(object) != sessionId) continue;
        const QString cwd = object.value("cwd").toString();
        if (QDir::isAbsolutePath(cwd) && !cwd.contains(QChar(0))) return QDir::toNativeSeparators(QDir::cleanPath(cwd));
    }
    return QString();
}

QList<QFileInfo> jsonlFiles(const QStringList &roots, qint64 modifiedSinceMs, bool claude = false) {
    QList<QFileInfo> out;
    QSet<QString> seen;
    for (const QString &root : roots) {
        const QFileInfo rootInfo(root);
        if (rootInfo.isFile()) {
            if (rootInfo.lastModified().toMSecsSinceEpoch() >= modifiedSinceMs && !seen.contains(rootInfo.absoluteFilePath())) {
                seen.insert(rootInfo.absoluteFilePath());
                out.append(rootInfo);
            }
            continue;
        }
        if (!rootInfo.isDir()) continue;
        QDirIterator it(root, {"*.jsonl"}, QDir::Files, QDirIterator::Subdirectories);
        while (it.hasNext()) {
            it.next();
            const QFileInfo info = it.fileInfo();
            const QString key = QDir::cleanPath(info.absoluteFilePath());
            if (seen.contains(key) || info.lastModified().toMSecsSinceEpoch() < modifiedSinceMs) continue;
            if (claude) {
                const auto relative = "/" + QDir(root).relativeFilePath(key);
                if (info.isSymLink() || relative.contains("/outputs/") || relative.contains("/node_modules/")
                    || relative.contains("/.git/")) continue;
            }
            seen.insert(key);
            out.append(info);
        }
    }
    std::sort(out.begin(), out.end(), [](const QFileInfo &a, const QFileInfo &b) { return a.filePath() < b.filePath(); });
    return out;
}

void finishDay(Day &day, bool claude) {
    day.totalTokens = 0;
    day.cost.reset();
    day.partial = false;
    day.incomplete = 0;
    for (const ModelDay &m : std::as_const(day.models)) {
        day.totalTokens += m.totalTokens;
        day.incomplete += m.incomplete;
        if (m.cost) day.cost = day.cost.value_or(0) + *m.cost;
        if (m.unpricedTokens > 0 || (m.totalTokens > 0 && !m.cost)) day.partial = true;
    }
    if (claude && day.incomplete > 0) day.partial = true;
}

} // namespace

// --- Days ------------------------------------------------------------------------------------

DayRange DayRange::lastDays(qint64 nowMs, int days) {
    const QDate today = QDateTime::fromMSecsSinceEpoch(nowMs).toLocalTime().date();
    const QDate since = today.addDays(-(std::max(1, days) - 1));
    const QDate scanSince = since.addDays(-1);
    DayRange range;
    range.sinceKey = since.toString("yyyy-MM-dd");
    range.untilKey = today.toString("yyyy-MM-dd");
    range.scanSinceKey = scanSince.toString("yyyy-MM-dd");
    range.scanUntilKey = today.addDays(1).toString("yyyy-MM-dd");
    range.scanSinceMs = QDateTime(scanSince, QTime(0, 0)).toMSecsSinceEpoch();
    return range;
}

namespace {
QDateTime parseTimestamp(const QString &text) {
    if (text.size() < 20) return QDateTime();
    QDateTime dt = QDateTime::fromString(text, Qt::ISODateWithMs);
    if (!dt.isValid()) dt = QDateTime::fromString(text, Qt::ISODate);
    // A zone is required (Z or an offset), as in dayKeyFromTimestamp.
    if (!dt.isValid() || dt.timeSpec() == Qt::LocalTime) return QDateTime();
    return dt;
}
} // namespace

QString dayKeyFromTimestamp(const QString &timestamp) {
    const QDateTime dt = parseTimestamp(timestamp);
    return dt.isValid() ? dt.toLocalTime().date().toString("yyyy-MM-dd") : QString();
}

std::optional<qint64> msFromTimestamp(const QString &timestamp) {
    const QDateTime dt = parseTimestamp(timestamp);
    return dt.isValid() ? std::optional<qint64>(dt.toMSecsSinceEpoch()) : std::nullopt;
}

// --- Codex -----------------------------------------------------------------------------------

// A sync or restore may keep the length and LastWriteTime while changing
// a counter between sample blocks. Qt's metadataChangeTime can be invalid
// on Windows. Read the change time and file identity from this open file.
#ifdef Q_OS_WIN
static bool addWindowsRevision(QFile &file, QCryptographicHash &hash) {
    const int fd = file.handle();
    if (fd < 0) return false;
    const auto handle = reinterpret_cast<HANDLE>(_get_osfhandle(fd));
    FILE_BASIC_INFO times{};
    BY_HANDLE_FILE_INFORMATION id{};
    if (handle == INVALID_HANDLE_VALUE
        || !GetFileInformationByHandleEx(handle, FileBasicInfo, &times, sizeof(times))
        || times.ChangeTime.QuadPart <= 0
        || !GetFileInformationByHandle(handle, &id)) return false;
    hash.addData(QByteArray::number(times.ChangeTime.QuadPart) + ':'
                 + QByteArray::number(times.LastWriteTime.QuadPart) + ':'
                 + QByteArray::number(quint64(id.dwVolumeSerialNumber)) + ':'
                 + QByteArray::number((quint64(id.nFileIndexHigh) << 32) | id.nFileIndexLow) + ':');
    return true;
}
#endif

static QByteArray fileRevision(const QFileInfo &info) {
    QFile file(info.absoluteFilePath());
    if (!file.open(QIODevice::ReadOnly)) return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    hash.addData(QByteArray::number(info.lastModified().toMSecsSinceEpoch()));
    hash.addData(QByteArray::number(info.metadataChangeTime().toMSecsSinceEpoch()));
    constexpr qint64 part = 4096;
    const qint64 size = info.size();
#ifdef Q_OS_WIN
    // If the volume cannot provide this information, compare all the bytes
    // instead of assuming a large file is unchanged. Bound memory per read.
    if (size > 3 * part && !addWindowsRevision(file, hash)) {
        qint64 remaining = size;
        while (remaining > 0) {
            const auto block = file.read(std::min<qint64>(remaining, 64 * 1024));
            if (block.isEmpty()) return {};
            hash.addData(block);
            remaining -= block.size();
        }
        return hash.result();
    }
#endif
    const auto sample = [&](qint64 offset, qint64 length) {
        if (!file.seek(offset)) return false;
        const QByteArray bytes = file.read(length);
        if (bytes.size() != length) return false;
        hash.addData(bytes);
        return true;
    };
    if (size <= 3 * part) {
        if (!sample(0, size)) return {};
    } else if (!sample(0, part) || !sample((size - part) / 2, part) || !sample(size - part, part)) {
        return {};
    }
    return hash.result();
}

struct CodexScanner::Memo {
    struct FileEntry {
        qint64 size = -1;
        QByteArray revision;
        QString rangeKey;
        FileResult result;
        QString parentRevision;
        bool incompleteTail = false;
        bool retryTail = false;
    };
    struct MetaEntry {
        qint64 size = -1;
        QByteArray revision;
        CodexMeta meta;
    };
    QHash<QString, FileEntry> files;
    QHash<QString, MetaEntry> meta;

    CodexMeta metaFor(const QFileInfo &info) {
        const QString path = info.absoluteFilePath();
        MetaEntry &entry = meta[path];
        const QByteArray revision = fileRevision(info);
        if (entry.size != info.size() || revision.isEmpty() || entry.revision != revision) {
            bool ok = true;
            CodexMeta read = readCodexMeta(path, &ok);
            if (ok) {
                entry = {info.size(), revision, std::move(read)};
            } else {
                // A failed read is not cached: the last good metadata (else what was read) stands
                // in, and size -1 makes the next scan read the file again.
                if (entry.meta.sessionId.isEmpty()) entry.meta = std::move(read);
                entry.size = -1;
            }
        }
        return entry.meta;
    }
};

// Directory creation can produce another notification after the corresponding
// log has already been scanned. Compare the same revisions as the normal scan
// without rebuilding model, session and daily totals for unmodified inputs.
template <typename Entries>
static bool sameInventory(const QStringList &roots, const DayRange &range, const Entries &entries, bool claude) {
    const auto files = jsonlFiles(roots, range.scanSinceMs, claude);
    if (files.size() != entries.size()) return false;
    const auto key = range.scanSinceKey + '|' + range.scanUntilKey;
    for (const auto &info : files) {
        const auto it = entries.constFind(info.absoluteFilePath());
        if (it == entries.cend() || it->size != info.size() || it->rangeKey != key || it->revision.isEmpty()
            || it->revision != fileRevision(info)) return false;
    }
    return true;
}

bool CodexScanner::matchesLastScan(qint64 nowMs, int days) const {
    // A fork may depend on parent files outside the current scan window.
    for (const auto &file : std::as_const(m_memo->files))
        if (!file.result.forkedFromId.isEmpty()) return false;
    return sameInventory(m_roots, DayRange::lastDays(nowMs, days), m_memo->files, false);
}

CodexScanner::CodexScanner(QStringList roots) : m_roots(std::move(roots)), m_memo(std::make_shared<Memo>()) {}

CodexScanner::FileResult CodexScanner::parseFile(const QString &path, const DayRange &range, const Resolver &resolver,
                                                 bool *readOk, bool *incompleteTail) {
    FileResult result;
    QString currentModel, turnTier, configuredTier, currentTurn;
    QHash<QString, QString> acceleratedTurns, turnModels;
    const auto tierName = [](const QJsonValue &value) {
        const auto name = value.toString().trimmed().toLower();
        if (name == "fast" || name == "priority" || name == "ultrafast") return name;
        return QString();
    };
    const auto turnID = [](const QJsonObject &payload) {
        const auto key = trimmedString(payload, {"turn_id","turnId","id"});
        return !key.isEmpty() ? key : trimmedString(payload.value("info").toObject(), {"turn_id","turnId","id"});
    };
    const auto beginTurn = [&](const QString &turn) {
        currentTurn = turn;
        turnTier = configuredTier;
        if (turn.isEmpty()) return;
        if (turnTier.isEmpty()) acceleratedTurns.remove(turn);
        else acceleratedTurns.insert(turn, turnTier);
    };
    std::optional<CodexTotals> previousTotals, rawTotalsBaseline, inheritedTotals, remainingInherited,
        unresolvedForkWatermark;
    bool forkBaselineResolved = false, hasUnresolvedForkBaseline = false, sawDivergent = false;
    CounterGaps gaps;
    QList<qsizetype> pendingCacheRows;

    const auto resolveForkBaseline = [&](const QString &parent, const QString &forkedAt) {
        if (forkBaselineResolved || !resolver) return;
        forkBaselineResolved = true;
        const ForkBaseline baseline = resolver(parent, forkedAt);
        result.oversized |= baseline.oversized;
        if (baseline.resolved) {
            inheritedTotals = baseline.totals;
            remainingInherited = baseline.totals;
            hasUnresolvedForkBaseline = false;
        } else {
            hasUnresolvedForkBaseline = true;
            if (baseline.parentMissing) result.missingForkParent = parent;
        }
    };

    bool metaOk = true;
    const CodexMeta meta = readCodexMeta(path, &metaOk);
    result.sessionId = meta.sessionId;
    result.forkedFromId = meta.forkedFromId;
    if (!meta.forkedFromId.isEmpty() && !inheritedTotals) resolveForkBaseline(meta.forkedFromId, meta.forkTimestamp);

    const auto handleTokenCount = [&](const QString &timestamp, const QString &dayKey, const QString &recordModel,
                                      const std::optional<CodexTotals> &total, const std::optional<CodexTotals> &last,
                                      const std::optional<qint64> &turnCached, const QString &serviceTier) {
        CodexTotals delta;
        const auto adjustedLastDelta = [&](const CodexTotals &raw) {
            if (!remainingInherited) return raw;
            CodexTotals remaining = *remainingInherited;
            const CodexTotals adjusted = totalDelta(remaining, raw);
            remaining = totalDelta(raw, remaining);
            if (remaining == CodexTotals{}) remainingInherited.reset();
            else remainingInherited = remaining;
            return adjusted;
        };

        const bool handledUnresolvedForkTotal = hasUnresolvedForkBaseline && total.has_value();
        if (handledUnresolvedForkTotal) {
            const CodexTotals currentRaw = *total;
            if (!last) {
                unresolvedForkWatermark = currentRaw;
                return;
            }
            // The parent is unavailable, but last_token_usage is still the child's own turn.
            const CodexTotals adjusted = unresolvedForkWatermark
                ? minTotals(*last, totalDelta(unresolvedForkWatermark, currentRaw)) : *last;
            delta = adjusted;
            previousTotals = add(previousTotals.value_or(CodexTotals{}), adjusted);
            rawTotalsBaseline = previousTotals;
            unresolvedForkWatermark = currentRaw;
        }

        if (!handledUnresolvedForkTotal && total && !result.forkedFromId.isEmpty() && !hasUnresolvedForkBaseline) {
            const CodexTotals current = subtractInherited(*total, inheritedTotals);
            delta = sawDivergent ? divergentTotalDelta(rawTotalsBaseline, previousTotals, current)
                                 : totalDelta(rawTotalsBaseline, current);
            previousTotals = add(previousTotals.value_or(CodexTotals{}), delta);
            rawTotalsBaseline = current;
            if (!totalsEqual(rawTotalsBaseline, previousTotals)) sawDivergent = true;
            remainingInherited.reset();
        } else if (!handledUnresolvedForkTotal && last) {
            const bool hadRemaining = remainingInherited.has_value();
            CodexTotals adjusted = adjustedLastDelta(*last);
            delta = adjusted;
            const CodexTotals prev = previousTotals.value_or(CodexTotals{});
            if (total && !hasUnresolvedForkBaseline) {
                const CodexTotals current = subtractInherited(*total, inheritedTotals);
                const CodexTotals byTotal = totalDelta(rawTotalsBaseline, current);
                if (!hadRemaining && shouldPreferTotalDelta(rawTotalsBaseline, current, byTotal, *last, sawDivergent)) {
                    adjusted = byTotal;
                    delta = adjusted;
                    remainingInherited.reset();
                }
                const CodexTotals counted = add(prev, adjusted);
                previousTotals = counted;
                rawTotalsBaseline = current;
                if (!totalsEqual(current, counted)) sawDivergent = true;
            } else {
                const CodexTotals counted = add(prev, adjusted);
                previousTotals = counted;
                rawTotalsBaseline = counted;
            }
        } else if (!handledUnresolvedForkTotal && total) {
            const CodexTotals current = subtractInherited(*total, inheritedTotals);
            delta = sawDivergent ? divergentTotalDelta(rawTotalsBaseline, previousTotals, current)
                                 : totalDelta(rawTotalsBaseline, current);
            previousTotals = add(previousTotals.value_or(CodexTotals{}), delta);
            rawTotalsBaseline = current;
            if (!totalsEqual(rawTotalsBaseline, previousTotals)) sawDivergent = true;
            remainingInherited.reset();
        } else if (!handledUnresolvedForkTotal) {
            return;
        }

        // Assign cache growth that cannot belong to this turn back to the
        // earlier rows lacking a cache count. Pricing happens after this pass.
        if (!gaps.cached && !pendingCacheRows.isEmpty()) {
            const auto knownThisTurn = std::min(delta.input, turnCached.value_or(delta.input));
            auto backfill = std::max<qint64>(0, delta.cached - knownThisTurn);
            for (auto it = pendingCacheRows.crbegin(); it != pendingCacheRows.crend() && backfill > 0; ++it) {
                auto &earlier = result.rows[*it];
                const auto assigned = std::min(backfill, earlier.input - earlier.cached);
                earlier.cached += assigned;
                delta.cached -= assigned;
                backfill -= assigned;
            }
            pendingCacheRows.clear();
        }
        const auto cached = gaps.attributeCached(delta);
        if (delta.count() == 0 || !range.inScan(dayKey)) return;
        Row row;
        row.cacheWasMissing = gaps.cached && !turnCached && delta.input > cached;
        if (row.cacheWasMissing) pendingCacheRows.append(result.rows.size());
        row.day = dayKey;
        row.model = recordModel.isEmpty() ? QStringLiteral("unknown") : normalizeCodexModel(recordModel);
        row.input = delta.input;
        row.cached = cached;
        row.output = delta.output;
        row.unclassified = delta.unclassified;
        row.timestampMs = msFromTimestamp(timestamp).value_or(0);
        row.isFast = serviceTier == "fast" || serviceTier == "priority";
        row.isUltrafast = serviceTier == "ultrafast";
        result.rows.append(row);
    };

    const auto applyTurnModel = [&](const QJsonObject &payload) {
        auto model = trimmedString(payload, {"model", "model_name"});
        if (model.isEmpty()) model = trimmedString(payload.value("info").toObject(), {"model", "model_name"});
        if (model.isEmpty()) return;
        currentModel = model;
        if (!currentTurn.isEmpty()) turnModels.insert(currentTurn, model);
    };
    const auto applyContext = [&](const QJsonObject &payload) {
        const auto info = payload.value("info").toObject();
        if (payload.contains("service_tier")) configuredTier = tierName(payload.value("service_tier"));
        else if (info.contains("service_tier")) configuredTier = tierName(info.value("service_tier"));
        const auto turn = trimmedString(payload, {"turn_id", "turnId"});
        beginTurn(turn.isEmpty() ? currentTurn : turn);
        applyTurnModel(payload);
    };
    bool unfinished = false, missingCounter = false;
    const bool linesOk = forEachLine(path, kCodexMaxLineBytes, [&](const QByteArray &line, bool truncated) {
        if (line.isEmpty()) return true;
        if (!contains(line, "\"turn_context\"") && !contains(line, "\"session_meta\"")
            && !contains(line, "\"token_count\"") && !contains(line, "\"task_started\"")
            && !contains(line, "\"thread_settings_applied\"") && !contains(line, "\\u")) return true;

        const QJsonObject object = parseObject(line);
        const QString type = object.value("type").toString();
        if (type == "session_meta") {
            const QJsonObject payload = object.value("payload").toObject();
            result.oversized |= truncated;
            if (result.sessionId.isEmpty()) result.sessionId = codexSessionId(object, payload);
            if (result.forkedFromId.isEmpty()) result.forkedFromId = codexForkParentId(payload);
            if (!result.forkedFromId.isEmpty())
                resolveForkBaseline(result.forkedFromId,
                                    payload.value("timestamp").toString(object.value("timestamp").toString()));
            return true;
        }
        const QJsonObject payload = object.value("payload").toObject();
        const QString event = type == "event_msg" ? payload.value("type").toString() : type;
        if (event == "thread_settings_applied") {
            // Settings apply to the next task, never retrospectively to the
            // current one. These locals belong to just this session file.
            const QString owner = payload.value("thread_id").toString();
            if (!owner.isEmpty() && !result.sessionId.isEmpty() && owner != result.sessionId) return true;
            const auto settings = payload.value("thread_settings");
            if (settings.isObject()) configuredTier = tierName(settings.toObject().value("service_tier"));
            return true;
        }
        if (event == "task_started") {
            beginTurn(turnID(payload));
            applyTurnModel(payload);
            return true;
        }
        if (type == "turn_context") {
            applyContext(payload);
            return true;
        }
        if (type != "event_msg" || payload.value("type").toString() != "token_count") return true;
        const QString timestamp = object.value("timestamp").toString();
        const QString dayKey = dayKeyFromTimestamp(timestamp);
        if (truncated) {
            result.oversized |= dayKey.isEmpty() || range.inReport(dayKey);
            missingCounter = true;
            gaps = {};
            pendingCacheRows.clear();
            rawTotalsBaseline.reset();
            return true;
        }
        if (dayKey.isEmpty()) return true;
        const QJsonObject info = payload.value("info").toObject();
        const auto turnKey = turnID(payload);
        const auto owner = turnKey.isEmpty() ? currentTurn : turnKey;
        const bool delayed = !turnKey.isEmpty() && !currentTurn.isEmpty() && turnKey != currentTurn;
        // Explicit request metadata wins. A delayed event must never borrow
        // the current turn's model when its own model was not observed.
        auto recordModel = trimmedString(info, {"model", "model_name"});
        if (recordModel.isEmpty()) recordModel = trimmedString(payload, {"model", "model_name"});
        if (recordModel.isEmpty()) recordModel = trimmedString(object, {"model", "model_name"});
        if (recordModel.isEmpty()) recordModel = turnModels.value(owner);
        if (recordModel.isEmpty() && !delayed) recordModel = currentModel;
        if (!owner.isEmpty() && !recordModel.isEmpty() && !turnModels.contains(owner))
            turnModels.insert(owner, recordModel);
        const LoggedCounters turn(info.value("last_token_usage").toObject());
        auto last = turn.resolved();
        const LoggedCounters counters(info.value("total_token_usage").toObject());
        const auto total = missingCounter ? counters.checkpoint() : counters.cumulative(
            hasUnresolvedForkBaseline ? unresolvedForkWatermark : rawTotalsBaseline, last, gaps, inheritedTotals);
        const auto tier = info.contains("service_tier") ? tierName(info.value("service_tier"))
                        : payload.contains("service_tier") ? tierName(payload.value("service_tier"))
                        : delayed ? acceleratedTurns.value(turnKey) : turnTier;
        if (missingCounter) {
            // Never move an earlier unmeasured increment to a later day or model.
            // Only a logged last turn can be billed until the next checkpoint.
            if (last) handleTokenCount(timestamp, dayKey, recordModel, {}, last, turn.cached, tier);
            else result.oversized |= total.has_value() && range.inReport(dayKey);
            if (total) {
                previousTotals = rawTotalsBaseline = subtractInherited(*total, inheritedTotals);
                if (hasUnresolvedForkBaseline) unresolvedForkWatermark = total;
                remainingInherited.reset();
                sawDivergent = missingCounter = false;
            }
            return true;
        }
        handleTokenCount(timestamp, dayKey, recordModel, total, last, turn.cached, tier);
        return true;
    }, &unfinished);
    if (incompleteTail) *incompleteTail = metaOk && unfinished;
    if (readOk) *readOk = metaOk && linesOk;
    return result;
}

void CodexScanner::clearMemo() {
    // Force parsing, but keep the last verified rows as a rollback point.
    m_memo = std::make_shared<Memo>(*m_memo);
    m_memo->meta.clear();
    for (auto &entry : m_memo->files) entry.revision.clear();
}

Report CodexScanner::scan(qint64 nowMs, int days, const ModelsDevCatalog *catalog) {
    const DayRange range = DayRange::lastDays(nowMs, days);
    const QString rangeKey = range.scanSinceKey + '|' + range.scanUntilKey;
    const QList<QFileInfo> files = jsonlFiles(m_roots, range.scanSinceMs);
    Memo &memo = *m_memo;

    // CodexSessionFileIndex: scanned files first, then every log under the roots.
    QHash<QString, QList<QFileInfo>> parentCopies;
    QHash<QString, QString> resolvedFiles;
    bool indexedRecent = false, indexedOlder = false;
    QHash<QString, QList<TimestampedTotals>> snapshotsBySession;
    QSet<QString> missingParents;
    const auto indexFiles = [&](const QList<QFileInfo> &entries) {
        for (const auto &info : entries) {
            const QString id = memo.metaFor(info).sessionId;
            if (!id.isEmpty()) parentCopies[id].append(info);
        }
    };
    const auto fileForSession = [&](const QString &id) -> QString {
        if (const auto it = resolvedFiles.constFind(id); it != resolvedFiles.cend()) return *it;
        if (!indexedRecent) { indexFiles(files); indexedRecent = true; }
        if (!parentCopies.contains(id) && !indexedOlder) {
            auto all = jsonlFiles(m_roots, 0);
            all.removeIf([&](const QFileInfo &info) { return info.lastModified().toMSecsSinceEpoch() >= range.scanSinceMs; });
            indexFiles(all);
            indexedOlder = true;
        }
        const QString path = canonicalCodexFile(parentCopies.value(id));
        resolvedFiles.insert(id, path);
        return path;
    };
    const auto parentRevision = [&](const QString &id) -> QString {
        if (id.isEmpty()) return {};
        const QString path = fileForSession(id);
        if (path.isEmpty()) return {};
        const QFileInfo parent(path);
        return path + '/' + QString::number(parent.size()) + '/' + QString::fromLatin1(fileRevision(parent).toHex());
    };
    // CodexInheritedTotalsResolver.inheritedTotals(for:atOrBefore:)
    const Resolver resolver = [&](const QString &parent, const QString &forkedAt) -> ForkBaseline {
        const ForkBaseline missing{false, true, std::nullopt};
        if (forkedAt.isEmpty()) return {};
        if (missingParents.contains(parent)) return missing;
        if (!snapshotsBySession.contains(parent)) {
            const QString path = fileForSession(parent);
            QString parsedId;
            const QList<TimestampedTotals> snapshots = path.isEmpty() ? QList<TimestampedTotals>()
                                                                      : readCodexSnapshots(path, &parsedId);
            if (path.isEmpty() || parsedId != parent) {
                missingParents.insert(parent);
                return missing;
            }
            snapshotsBySession.insert(parent, snapshots);
        }
        const std::optional<qint64> cutoff = msFromTimestamp(forkedAt);
        ForkBaseline baseline{true, false, std::nullopt};
        for (const TimestampedTotals &s : snapshotsBySession.value(parent)) {
            const bool atOrBefore = s.ms && cutoff ? *s.ms <= *cutoff : s.timestamp <= forkedAt;
            if (atOrBefore) {
                baseline.resolved = !s.unknown;
                baseline.oversized = s.unknown;
                baseline.totals = s.totals;
            }
        }
        return baseline;
    };

    struct Owner {
        QFileInfo info;
        FileResult result;
    };
    QList<Owner> parsed;
    QSet<QString> live, interruptedSessions;
    bool replacedSession = false;
    bool readFailed = false, ioFailed = false, incompleteTail = false;
    for (const QFileInfo &info : files) {
        const QString path = info.absoluteFilePath();
        live.insert(path);
        Memo::FileEntry &entry = memo.files[path];
        const QByteArray revision = fileRevision(info);
        const bool changed = entry.retryTail || entry.size != info.size() || revision.isEmpty()
            || entry.revision != revision || entry.rangeKey != rangeKey;
        if (changed || entry.parentRevision != parentRevision(entry.result.forkedFromId)) {
            bool ok = true;
            bool unfinished = false;
            FileResult result = parseFile(path, range, resolver, &ok, &unfinished);
            if ((ok || unfinished) && entry.size >= 0 && !entry.result.sessionId.isEmpty()
                && !result.sessionId.isEmpty() && entry.result.sessionId != result.sessionId) {
                // A reused path is not evidence that these sessions share history.
                entry = {};
                replacedSession = true;
            }
            const bool interruptedCounter = unfinished && !ok;
            if ((unfinished || result.oversized) && entry.size >= 0 && !entry.result.rows.isEmpty()) {
                const bool retained = entry.result.sessionId == result.sessionId && entry.result.forkedFromId == result.forkedFromId
                    && retainsRows(entry.result.rows, result.rows, range, [](const Row &old, Row candidate) {
                        // A later cumulative counter can supply a missing cache breakdown.
                        if (old.cacheWasMissing && candidate.cached >= old.cached) candidate.cached = old.cached;
                        return old == candidate;
                    });
                if (result.oversized && ok && !retained) {
                    result = entry.result;
                    result.oversized = true;
                } else if (unfinished) ok = retained;
            }
            readFailed |= !ok;
            ioFailed |= !ok && !unfinished;
            const QString parent = parentRevision(result.forkedFromId);
            // Preserve verified rows on an interrupted rewrite. Remember
            // the observed version for passive duplicate checks only. A
            // scheduled retry or explicit scan must still parse this file.
            if (ok) entry = {info.size(), revision, rangeKey, std::move(result), parent};
            else {
                if (entry.size < 0 || entry.result.rows.isEmpty()) entry = {-1, {}, rangeKey, std::move(result), parent};
                if (unfinished) {
                    // This is the observed inventory, even if we kept yesterday's
                    // confirmed rows. retryTail still forces the scheduled read.
                    entry.size = info.size();
                    entry.rangeKey = rangeKey;
                }
                entry.revision = unfinished ? revision : QByteArray();
            }
            entry.retryTail = unfinished && !ok;
            entry.incompleteTail = interruptedCounter || entry.retryTail;
        }
        if (entry.incompleteTail) {
            incompleteTail = true;
            if (!entry.result.sessionId.isEmpty()) interruptedSessions.insert(entry.result.sessionId);
        }
        incompleteTail |= entry.result.oversized;
        parsed.append({info, entry.result});
    }
    for (auto it = memo.files.begin(); it != memo.files.end();) {
        if (live.contains(it.key())) ++it;
        else it = memo.files.erase(it);
    }

    // One owner per session: the copy every other copy is a byte prefix of.
    Report report;
    report.files = int(files.size());
    report.sourceRoots = m_roots;
    report.replacedSession = replacedSession;
    report.readFailed = readFailed;
    report.incompleteTail = incompleteTail && !ioFailed;
    QHash<QString, QList<int>> bySession;
    QList<int> owners;
    for (int i = 0; i < parsed.size(); ++i) {
        if (parsed[i].result.sessionId.isEmpty()) owners.append(i);
        else bySession[parsed[i].result.sessionId].append(i);
    }
    // A broken parent or competing copy can affect another file's totals.
    // Keep the whole prior report when the affected rows cannot be isolated.
    if (report.incompleteTail) {
        for (const auto &owner : std::as_const(parsed)) {
            if (interruptedSessions.contains(owner.result.forkedFromId)
                || (interruptedSessions.contains(owner.result.sessionId)
                    && bySession.value(owner.result.sessionId).size() > 1)) {
                report.incompleteTail = false;
                report.readFailed = true;
                break;
            }
        }
    }
    for (auto it = bySession.cbegin(); it != bySession.cend(); ++it) {
        QList<int> copies = it.value();
        if (copies.size() == 1) {
            owners.append(copies.first());
            continue;
        }
        QList<QFileInfo> infos;
        for (int index : copies) infos.append(parsed[index].info);
        const QString owner = canonicalCodexFile(infos);
        const auto chosen = std::find_if(copies.cbegin(), copies.cend(),
            [&](int index) { return parsed[index].info.absoluteFilePath() == owner; });
        if (chosen != copies.cend()) owners.append(*chosen);
        else ++report.excludedSessions;
    }

    QMap<QString, Day> daysByKey;
    for (int index : owners) {
        const Owner &owner = parsed[index];
        Session session;
        session.id = owner.result.sessionId.isEmpty() ? owner.info.absoluteFilePath() : owner.result.sessionId;
        QSet<QString> models;
        for (const Row &row : owner.result.rows) {
            if (!range.inReport(row.day)) continue;
            const qint64 tokens = row.input + row.output + row.unclassified;
            const auto cost = row.unclassified > 0 || row.model == "unknown"
                ? std::nullopt
                : row.isUltrafast ? codexUltrafastCostUSD(row.model, row.input, row.cached, row.output, row.timestampMs)
                : row.isFast ? codexPriorityCostUSD(row.model, row.input, row.cached, row.output, row.day)
                             : codexCostUSD(row.model, row.input, row.cached, row.output, catalog, row.day);
            Day &day = daysByKey[row.day];
            day.key = row.day;
            ModelDay &m = day.models[row.model];
            m.input += row.input;
            m.cached += row.cached;
            m.output += row.output;
            m.totalTokens += tokens;
            ++m.requests;
            if (cost) m.cost = m.cost.value_or(0) + *cost;
            else m.unpricedTokens += tokens;

            session.totalTokens += tokens;
            if (cost) session.cost = session.cost.value_or(0) + *cost;
            else session.partial = true;
            session.lastActivityMs = std::max(session.lastActivityMs, row.timestampMs);
            models.insert(row.model);
        }
        if (session.totalTokens <= 0) continue;
        session.models = QStringList(models.cbegin(), models.cend());
        session.models.sort();
        session.projectPath = memo.metaFor(owner.info).cwd;
        report.sessions.append(session);
    }
    for (Day &day : daysByKey) {
        finishDay(day, false);
        report.days.append(day);
    }
    std::sort(report.sessions.begin(), report.sessions.end(), [](const Session &a, const Session &b) {
        return a.lastActivityMs != b.lastActivityMs ? a.lastActivityMs > b.lastActivityMs : a.id < b.id;
    });
    return report;
}

// --- Claude ----------------------------------------------------------------------------------

namespace {

// claudeCanonicalRowKey: message + request, else message + session; length-prefixed.
QString claudeRowKey(const ClaudeScanner::Row &row) {
    const QString message = nonblank(row.messageId);
    if (message.isEmpty()) return QString();
    const QString utf8Length = QString::number(message.toUtf8().size());
    if (const QString request = nonblank(row.requestId); !request.isEmpty())
        return "r:" + utf8Length + ':' + message + request;
    if (const QString session = nonblank(row.sessionId); !session.isEmpty())
        return "s:" + utf8Length + ':' + message + session;
    return QString();
}

struct SourcedRow {
    QString path;
    ClaudeScanner::Row row;
};

// claudeRowWins(lhs: candidate, rhs: existing): complete beats incomplete, a main-chain row beats
// a sidechain one, a parent file beats a subagent file, then compare compatible chunks before the path.
bool claudeCandidateWins(const SourcedRow &candidate, const SourcedRow &existing) {
    if (candidate.row.incomplete != existing.row.incomplete) return existing.row.incomplete;
    if (candidate.row.sidechain != existing.row.sidechain) return existing.row.sidechain;
    if (candidate.row.subagent != existing.row.subagent) return existing.row.subagent;
    const auto &a = candidate.row, &b = existing.row;
    // Across equally ranked files, accept only a nondecreasing stream
    // from the same explicitly identified request and input breakdown.
    if (!a.incomplete && !a.requestId.trimmed().isEmpty() && !a.sessionId.trimmed().isEmpty()
        && a.sessionId == b.sessionId && a.messageId == b.messageId && a.requestId == b.requestId
        && a.model == b.model && a.isFast == b.isFast && a.input == b.input && a.cacheRead == b.cacheRead
        && a.cacheCreate == b.cacheCreate && a.cacheCreate1h == b.cacheCreate1h) {
        if (a.timestampMs >= b.timestampMs && a.output > b.output) return true;
        if (b.timestampMs >= a.timestampMs && b.output > a.output) return false;
    }
    return candidate.path < existing.path;
}

struct ClaudeTotals {
    QList<Day> days;
    qint64 totalTokens = 0;
    std::optional<double> cost;
    bool partial = false;
};

// Reprice reconciled rows. Retain the known subtotal if a different service
// tier of the same model has no verified price.
ClaudeTotals claudeTotals(const QList<SourcedRow> &rows, const DayRange &range, const ModelsDevCatalog *catalog) {
    QMap<QString, Day> days;
    for (const SourcedRow &sourced : rows) {
        const ClaudeScanner::Row &row = sourced.row;
        if (!range.inReport(row.day)) continue;
        Day &day = days[row.day];
        day.key = row.day;
        ModelDay &m = day.models[row.model];
        if (row.incomplete) {
            ++m.incomplete;
            continue;
        }
        m.input += row.input;
        m.cached += row.cacheRead;
        m.cacheCreation += row.cacheCreate;
        m.output += row.output;
        ++m.requests;
        const std::optional<double> current = claudeCostUSD(row.model, row.input, row.cacheRead, row.cacheCreate,
                                                            row.cacheCreate1h, row.output, row.timestampMs, catalog, row.isFast);
        std::optional<double> cost;
        if (current) cost = current;
        else if (row.costPriced) cost = double(row.costNanos) / kCostScale;
        if (cost) m.cost = m.cost.value_or(0) + *cost;
        else m.unpricedTokens += row.input + row.cacheRead + row.cacheCreate + row.output;
    }
    ClaudeTotals totals;
    for (Day &day : days) {
        for (auto it = day.models.begin(); it != day.models.end(); ++it) {
            ModelDay &m = it.value();
            m.totalTokens = m.requests > 0 ? m.input + m.cached + m.cacheCreation + m.output : 0;
        }
        finishDay(day, true);
        totals.totalTokens += day.totalTokens;
        if (day.cost) totals.cost = totals.cost.value_or(0) + *day.cost;
        if (day.partial) totals.partial = true;
        totals.days.append(day);
    }
    return totals;
}

} // namespace

struct ClaudeScanner::Memo {
    struct FileEntry {
        qint64 size = -1;
        QByteArray revision;
        QString rangeKey;
        QList<Row> rows;
        bool incompleteTail = false;
        bool retryTail = false;
    };
    QHash<QString, FileEntry> files;
};

ClaudeScanner::ClaudeScanner(QStringList roots) : m_roots(std::move(roots)), m_memo(std::make_shared<Memo>()) {}

ClaudeScanner::ClaudeScanner(std::function<QStringList()> roots)
    : m_rootsProvider(std::move(roots)), m_memo(std::make_shared<Memo>()) {}

bool ClaudeScanner::matchesLastScan(qint64 nowMs, int days, const QStringList &previousRoots) const {
    const auto roots = m_rootsProvider ? m_rootsProvider() : m_roots;
    return roots == previousRoots && sameInventory(roots, DayRange::lastDays(nowMs, days), m_memo->files, true);
}

QList<ClaudeScanner::Row> ClaudeScanner::parseFile(const QString &path, const DayRange &range,
                                                   const ModelsDevCatalog *catalog, bool *readOk, bool *incompleteTail,
                                                   bool *oversizedAssistant) {
    const bool subagent = QDir::fromNativeSeparators(path).contains("/subagents/");
    QMap<QString, Row> keyed;
    QList<Row> unkeyed;
    bool unfinished = false, oversized = false;
    const bool ok = forEachLine(path, kClaudeMaxLineBytes, [&](const QByteArray &line, bool truncated) {
        if (line.isEmpty() || truncated || (!contains(line, "\"usage\"") && !contains(line, "\\u"))) return true;
        const QJsonObject object = parseObject(line);
        if (object.value("type").toString() != "assistant") return true;
        const QString timestamp = object.value("timestamp").toString();
        const std::optional<qint64> ms = msFromTimestamp(timestamp);
        const QString dayKey = dayKeyFromTimestamp(timestamp);
        if (!ms || dayKey.isEmpty()) return true;
        const QJsonObject message = object.value("message").toObject();
        const QString model = message.value("model").toString();
        if (model.isEmpty() || !message.value("usage").isObject()) return true;
        const QJsonObject usage = message.value("usage").toObject();
        Row row;
        row.input = counter(usage.value("input_tokens")).value_or(0);
        const QJsonObject creation = usage.value("cache_creation").toObject();
        const qint64 hour = counter(creation.value("ephemeral_1h_input_tokens")).value_or(0);
        const qint64 five = counter(creation.value("ephemeral_5m_input_tokens")).value_or(0);
        row.cacheCreate = counter(usage.value("cache_creation_input_tokens")).value_or(hour + five);
        row.cacheCreate1h = std::min(row.cacheCreate, hour);
        row.isFast = usage.value("speed").toString() == "fast";
        row.cacheRead = counter(usage.value("cache_read_input_tokens")).value_or(0);
        row.output = counter(usage.value("output_tokens")).value_or(0);
        if (row.input == 0 && row.cacheCreate == 0 && row.cacheRead == 0 && row.output == 0) return true;
        row.incomplete = message.contains("stop_reason") && message.value("stop_reason").isNull() && row.input > 0
            && row.output == 0 && row.cacheCreate == 0 && row.cacheRead == 0;
        if (!row.incomplete) {
            const auto cost = claudeCostUSD(model, row.input, row.cacheRead, row.cacheCreate, row.cacheCreate1h,
                                            row.output, ms, catalog, row.isFast);
            const double nanos = cost.value_or(-1) * kCostScale;
            row.costPriced = nanos >= 0 && nanos < double(std::numeric_limits<qint64>::max());
            row.costNanos = row.costPriced ? qint64(std::llround(nanos)) : 0;
        }
        if (!range.inScan(dayKey)) return true;
        row.day = dayKey;
        row.model = normalizeClaudeModel(model);
        row.messageId = message.value("id").toString();
        row.requestId = object.value("requestId").toString(object.value("request_id").toString());
        row.sessionId = claudeSessionId(object);
        row.timestampMs = *ms;
        row.sidechain = object.value("isSidechain").toBool() || object.value("isSidechain").toDouble() != 0;
        row.subagent = subagent;
        // Streaming chunks share message id + request id: the final cumulative chunk wins.
        const QString key = claudeRowKey(row);
        if (key.isEmpty()) {
            unkeyed.append(row); // older logs omit ids: every line counts
        } else {
            const auto existing = keyed.constFind(key);
            if (existing == keyed.constEnd() || existing->incomplete || !row.incomplete) keyed.insert(key, row);
        }
        return true;
    }, &unfinished, &oversized);
    if (incompleteTail) *incompleteTail = unfinished || (ok && oversized);
    if (oversizedAssistant) *oversizedAssistant = oversized;
    QList<Row> rows = keyed.values(); // QMap: sorted by key, as on macOS
    rows.append(unkeyed);
    if (readOk) *readOk = ok;
    return rows;
}

QStringList ClaudeScanner::defaultRoots(const QString &home, const QString &configDirEnv, const QString &appData) {
    if (!configDirEnv.isEmpty()) return {QDir::cleanPath(configDirEnv + "/projects")};
    QStringList roots{QDir::cleanPath(home + "/.config/claude/projects"), QDir::cleanPath(home + "/.claude/projects")};
    if (appData.isEmpty()) return roots;
    // Claude desktop's Code and agent-mode sessions keep their own projects folders.
    static const QSet<QString> skipped = {".build", ".git", "build", "DerivedData", "node_modules", "outputs", "target",
                                          ".claude"};
    const QString desktop = appData + "/Claude";
    QList<QPair<QString, int>> queue{{desktop + "/local-agent-mode-sessions", 0}, {desktop + "/claude-code-sessions", 0}};
    for (qsizetype index = 0; index < queue.size() && index < 4096; ++index) {
        const auto [directory, depth] = queue.at(index);
        const QFileInfo audit(directory + "/audit.jsonl");
        if (audit.isFile() && !audit.isSymLink()) roots.append(QDir::cleanPath(audit.filePath()));
        const QFileInfo projects(directory + "/.claude/projects");
        if (projects.isDir()) roots.append(QDir::cleanPath(projects.filePath()));
        if (depth >= 4) continue;
        QFileInfoList children = QDir(directory).entryInfoList(QDir::Dirs | QDir::NoDotAndDotDot, QDir::Name);
        for (const QFileInfo &child : children) {
            if (skipped.contains(child.fileName()) || child.isSymLink() || queue.size() >= 4096) continue;
            queue.append({child.filePath(), depth + 1});
        }
    }
    return roots;
}

void ClaudeScanner::clearMemo() {
    m_memo = std::make_shared<Memo>(*m_memo);
    for (auto &entry : m_memo->files) entry.revision.clear();
}

Report ClaudeScanner::scan(qint64 nowMs, int days, const ModelsDevCatalog *catalog) {
    const DayRange range = DayRange::lastDays(nowMs, days);
    const QString rangeKey = range.scanSinceKey + '|' + range.scanUntilKey;
    const QStringList roots = m_rootsProvider ? m_rootsProvider() : m_roots;
    const QList<QFileInfo> files = jsonlFiles(roots, range.scanSinceMs, true);
    Memo &memo = *m_memo;
    QSet<QString> live;
    QList<SourcedRow> rows;
    QHash<QString, SourcedRow> winners;
    bool readFailed = false, ioFailed = false, incompleteTail = false;
    for (const QFileInfo &info : files) { // sorted by path, as cache.files.keys.sorted()
        const QString path = info.absoluteFilePath();
        live.insert(path);
        Memo::FileEntry &entry = memo.files[path];
        const QByteArray revision = fileRevision(info);
        if (entry.retryTail || entry.size != info.size() || revision.isEmpty()
            || entry.revision != revision || entry.rangeKey != rangeKey) {
            bool ok = true;
            bool unfinished = false, oversized = false;
            QList<Row> parsedRows = parseFile(path, range, catalog, &ok, &unfinished, &oversized);
            const bool interruptedCounter = unfinished && !ok;
            if (unfinished && entry.size >= 0 && !entry.rows.isEmpty()) {
                // Price estimates are derived from the catalog. A changed
                // estimate alone does not withdraw the logged request.
                const bool retained = retainsRows(entry.rows, parsedRows, range, [](const Row &old, Row candidate) {
                    candidate.costNanos = old.costNanos;
                    candidate.costPriced = old.costPriced;
                    // A final streaming chunk can supersede the previous one.
                    // Its identity, model, tier and input counters must still match.
                    if (!candidate.incomplete && candidate.timestampMs >= old.timestampMs
                        && candidate.output >= old.output && !claudeRowKey(old).isEmpty()) {
                        // The local day is derived from the timestamp. Match
                        // the copy only. The final chunk keeps its actual day.
                        candidate.day = old.day;
                        candidate.timestampMs = old.timestampMs;
                        candidate.output = old.output;
                        candidate.incomplete = old.incomplete;
                    }
                    return old == candidate;
                });
                // An over-limit line cannot improve on retry without a file change.
                // Keep earlier verified rows when it replaced a counted request.
                if (oversized && ok && !retained) parsedRows = entry.rows;
                else ok = retained;
            }
            readFailed |= !ok;
            ioFailed |= !ok && !unfinished;
            if (ok) entry = {info.size(), revision, rangeKey, std::move(parsedRows)};
            else {
                if (entry.size < 0 || entry.rows.isEmpty()) entry = {-1, {}, rangeKey, std::move(parsedRows)};
                if (unfinished) {
                    entry.size = info.size();
                    entry.rangeKey = rangeKey;
                }
                entry.revision = unfinished ? revision : QByteArray();
            }
            entry.retryTail = unfinished && !ok;
            entry.incompleteTail = oversized || interruptedCounter || entry.retryTail;
        }
        incompleteTail |= entry.incompleteTail;
        for (const Row &row : std::as_const(entry.rows)) {
            const SourcedRow candidate{path, row};
            const QString key = claudeRowKey(row);
            if (key.isEmpty()) {
                rows.append(candidate);
                continue;
            }
            const auto existing = winners.constFind(key);
            if (existing == winners.constEnd() || claudeCandidateWins(candidate, *existing)) winners.insert(key, candidate);
        }
    }
    for (auto it = memo.files.begin(); it != memo.files.end();) {
        if (live.contains(it.key())) ++it;
        else it = memo.files.erase(it);
    }
    QStringList keys = winners.keys();
    keys.sort();
    for (const QString &key : std::as_const(keys)) rows.append(winners.value(key));

    Report report;
    report.files = int(files.size());
    report.sourceRoots = roots;
    report.readFailed = readFailed;
    report.incompleteTail = incompleteTail && !ioFailed;
    report.days = claudeTotals(rows, range, catalog).days;

    // buildClaudeUsageDetails: one session per session id (else per file).
    QMap<QString, QList<SourcedRow>> groups;
    for (const SourcedRow &row : std::as_const(rows)) {
        if (range.inReport(row.row.day)) groups[row.row.sessionId.isEmpty() ? row.path : row.row.sessionId].append(row);
    }
    for (auto it = groups.cbegin(); it != groups.cend(); ++it) {
        const ClaudeTotals totals = claudeTotals(it.value(), range, catalog);
        if (totals.totalTokens <= 0) continue;
        Session session;
        session.id = it.key();
        session.totalTokens = totals.totalTokens;
        session.cost = totals.cost;
        session.partial = totals.partial;
        QSet<QString> models, projects, paths;
        for (const SourcedRow &row : it.value()) {
            models.insert(row.row.model);
            session.lastActivityMs = std::max(session.lastActivityMs, row.row.timestampMs);
            if (!paths.contains(row.path)) {
                paths.insert(row.path);
                const QString project = projectFromClaudeHeader(row.path, row.row.sessionId);
                if (!project.isEmpty()) projects.insert(project);
            }
        }
        session.models = QStringList(models.cbegin(), models.cend());
        session.models.sort();
        if (projects.size() == 1) session.projectPath = *projects.cbegin();
        report.sessions.append(session);
    }
    std::sort(report.sessions.begin(), report.sessions.end(), [](const Session &a, const Session &b) {
        return a.lastActivityMs != b.lastActivityMs ? a.lastActivityMs > b.lastActivityMs : a.id < b.id;
    });
    return report;
}

} // namespace asb::usage
