// Installs, checks and removes the Claude Code hooks in <claude root>/settings.json. Port of
// the Claude half of NativeHookInstaller.swift:
// - only commands that run agent-signal are touched; every other setting and hook survives;
// - an existing registration that already runs this exe for all tools is kept in place;
// - missing events get one block {"matcher": "", "hooks": [{type, command, args, timeout}]};
// - the file is backed up (newest 5 backups created by this installer kept) and replaced atomically;
// - a file that does not parse, is not an object, or is a symbolic link is left untouched.
//
// Windows hook entries use the exec form (`command` = the exe, `args` = ["claude-hook"]), so
// no shell parses the path. The command string has forward slashes and, on Windows, no
// spaces (8.3 short path), so a Claude Code version that ignores `args` and runs the string
// through Git Bash or PowerShell still starts the exe; agent-signal treats "no arguments,
// piped stdin" as claude-hook.
//
// Target::Codex writes <codex home>/hooks.json the same way for Codex's six events, as on macOS
// with matcher "*". Its entries run `<exe> codex-hook <event>` as one command string (the macOS
// wrapper script takes the event as its argument), again with an 8.3 path free of spaces.
#pragma once

#include <QString>
#include <QStringList>

namespace asb::hooks {

struct HookReport {
    bool ok = false;          // false: could not read or write (see error)
    QString error;
    QString settingsPath;
    bool configured = false;  // every event runs the current exe
    QStringList missing;      // events without a current registration
    QStringList stale;        // events with an owned registration that is not current
    bool changed = false;     // install/uninstall wrote the file
    bool wouldChange = false; // the file differs from what this action wants (also for previews)
    QStringList added;        // events given a new registration
    QStringList removed;      // events that lost an owned registration (sorted)
    QString backup;
};

class ClaudeHookInstaller {
public:
    enum class Target { Claude, Codex };
    // `root`: the Claude config folder, or the Codex home for Target::Codex.
    ClaudeHookInstaller(QString root, QString hookExe, Target target = Target::Claude);

    // CLAUDE_CONFIG_DIR, else <home>/.claude.
    static QString defaultClaudeRoot(const QString &home, const QString &configDirEnv);
    // The string written as the hook's `command`.
    static QString commandPath(const QString &hookExe);
    // True when hooks pointing at this exe would break later (it runs from a temp folder).
    static bool isTemporaryLocation(const QString &hookExe);

    HookReport check() const;
    HookReport install() const;
    HookReport uninstall() const;
    // What install (or, with `remove`, uninstall) would do, without writing (`--dry-run`).
    HookReport preview(bool remove) const { return run(false, remove); }

    static constexpr int kRetainedBackups = 5;
    // Tests keep their fake exe in a temporary directory.
    void allowTemporaryLocationForTests() { m_allowTemporary = true; }

private:
    HookReport run(bool write, bool remove) const;

    QString m_root;
    QString m_exe;
    Target m_target;
    bool m_allowTemporary = false;
};

using HookInstaller = ClaudeHookInstaller;

} // namespace asb::hooks
