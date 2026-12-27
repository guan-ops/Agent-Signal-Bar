#include "I18n.h"

#include <QFile>
#include <QHash>
#include <QJsonDocument>
#include <QJsonObject>
#include <algorithm>

namespace asb::i18n {
namespace {

QString g_language = QStringLiteral("en");
QString g_tablePath = QStringLiteral(":/translations.json");
bool g_loaded = false;
QHash<QString, QHash<QString, QString>> g_tables; // code -> English -> translation

const QHash<QString, QHash<QString, QString>> &tables() {
    if (!g_loaded) {
        g_loaded = true;
        QFile file(g_tablePath);
        if (file.open(QIODevice::ReadOnly)) {
            const QJsonObject root = QJsonDocument::fromJson(file.readAll()).object();
            for (auto it = root.constBegin(); it != root.constEnd(); ++it) {
                QHash<QString, QString> &table = g_tables[it.key()];
                const QJsonObject entries = it.value().toObject();
                for (auto e = entries.constBegin(); e != entries.constEnd(); ++e) table.insert(e.key(), e.value().toString());
            }
        }
    }
    return g_tables;
}

} // namespace

QString systemLanguage(const QStringList &uiLanguages) {
    for (const QString &identifier : uiLanguages) {
        const QString n = QString(identifier).replace('_', '-').toLower();
        if (n.startsWith("zh-hant") || n.startsWith("zh-tw") || n.startsWith("zh-hk") || n.startsWith("zh-mo"))
            return QStringLiteral("zh-Hant");
        if (n.startsWith("zh")) return QStringLiteral("zh-Hans");
        for (const char *code : {"ja", "ko", "es", "fr", "de", "pt", "en"}) {
            if (n.startsWith(QLatin1String(code))) return QString::fromLatin1(code);
        }
    }
    return QStringLiteral("en");
}

QString resolve(const QString &preference, const QStringList &uiLanguages) {
    static const QStringList supported = {"zh-Hans", "zh-Hant", "en", "ja", "ko", "es", "fr", "de", "pt"};
    if (preference == "system" || preference.isEmpty()) return systemLanguage(uiLanguages);
    return supported.contains(preference) ? preference : QStringLiteral("en");
}

void setLanguage(const QString &code) { g_language = code; }
QString language() { return g_language; }

QString translate(const QString &english) {
    if (g_language == "en" || g_language == "zh-Hans") return english;
    const auto table = tables().constFind(g_language);
    if (table == tables().constEnd()) return english;
    return table->value(english, english);
}

QString text(const QString &zhHans, const QString &english) {
    return g_language == "zh-Hans" ? zhHans : translate(english);
}

QVariantMap table(const QString &code) {
    QVariantMap map;
    const auto table = tables().constFind(code);
    if (table == tables().constEnd()) return map;
    for (auto it = table->cbegin(); it != table->cend(); ++it) map.insert(it.key(), it.value());
    return map;
}

void loadTable(const QString &path) {
    g_tablePath = path;
    g_loaded = false;
    g_tables.clear();
}

bool usesChineseNumbers() { return g_language == "zh-Hans" || g_language == "zh-Hant"; }

QLocale locale() {
    if (g_language == "zh-Hans") return QLocale(QLocale::Chinese, QLocale::SimplifiedChineseScript, QLocale::China);
    if (g_language == "zh-Hant") return QLocale(QLocale::Chinese, QLocale::TraditionalChineseScript, QLocale::Taiwan);
    return QLocale(g_language);
}

QString quotaWindowTitle(int minutes) {
    if (minutes <= 0 || minutes == 300) return text("5 小时", "5 hours");
    if (minutes == 7 * 24 * 60) return text("一周", "1 week");
    if (minutes % (24 * 60) == 0) return text("%1 天", "%1d").arg(minutes / (24 * 60));
    if (minutes % 60 == 0)
        return text("%1 小时", minutes == 60 ? "%1 hour" : "%1 hours").arg(minutes / 60);
    return text("%1 分钟", minutes == 1 ? "%1 minute" : "%1 minutes").arg(minutes);
}

namespace {
// All steps are even. Adding half a step to count would overflow at INT64_MAX.
qint64 roundedSteps(qint64 count, qint64 step) {
    return count / step + (count % step >= step / 2);
}
} // namespace

QString compactTokenCount(qint64 count) {
    const qint64 value = std::max<qint64>(0, count);
    const QLocale format = locale();
    const auto scaled = [&](qint64 unit, const char *suffix) {
        const qint64 hundredths = roundedSteps(value, unit / 100);
        const QString fraction = format.toString(hundredths % 100).rightJustified(2, format.zeroDigit().front());
        return format.toString(hundredths / 100) + format.decimalPoint() + fraction + QString::fromUtf8(suffix);
    };
    // Switch units when rounding the smaller unit would reach the next one.
    if (usesChineseNumbers()) {
        const bool traditional = language() == "zh-Hant";
        if (value >= 100'000'000 - 50) return scaled(100'000'000, traditional ? "億" : "亿");
        if (value >= 10'000) return scaled(10'000, traditional ? "萬" : "万");
    } else {
        if (value >= 1'000'000'000 - 5'000) return scaled(1'000'000'000, "B");
        if (value >= 1'000'000 - 5) return scaled(1'000'000, "M");
        if (value >= 1'000) return scaled(1'000, "K");
    }
    return format.toString(value);
}

QString compactTokenBadge(qint64 count) {
    const qint64 value = std::max<qint64>(0, count);
    if (value < 1'000) return QString::number(value);
    const QLocale format = locale();
    const auto badge = [&](qint64 unit, QChar suffix) {
        if (value >= 10 * unit) return format.toString(roundedSteps(value, unit)) + suffix;
        const qint64 tenths = roundedSteps(value, unit / 10);
        QString text = format.toString(tenths / 10);
        if (tenths % 10 != 0) text += format.decimalPoint() + format.toString(tenths % 10);
        return text + suffix;
    };
    if (value >= 999'500'000) return badge(1'000'000'000, 'B');
    if (value >= 999'500) return badge(1'000'000, 'M');
    return badge(1'000, 'K');
}

} // namespace asb::i18n
