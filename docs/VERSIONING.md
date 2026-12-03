# 分支与版本号管理

本文件是 Agent Signal Bar 分支命名和版本号的唯一规则。发版的打包、验证和发布草稿见
[GITHUB_RELEASES.md](GITHUB_RELEASES.md) 与 [RELEASE_CHECKLIST.md](RELEASE_CHECKLIST.md)。

## 分支

日常只用 `main`、`feature/*`、`fix/*` 三种。`release/*` 和 `hotfix/*` 只在发版和紧急修复时短暂存在。不设 `develop`：
个人开发阶段 `main` 本身就是“下一版本开发”的汇合点，正式版本由 `main` 上的 `vX.Y.Z` 标签标记。

| 分支 | 用途 | 从哪里切出 | 合并到 | 影响版本号 |
| --- | --- | --- | --- | --- |
| `main` | 所有已完成工作的汇合点；每个正式版本都是 `main` 上的一个标签 | — | — | — |
| `feature/xxx` | 新功能、新设置、新的 Agent 支持、明显的界面改版 | `main` | `main`（PR） | 下一版至少升 **次版本号** |
| `fix/xxx` | 常规错误修复，以及只改文档、截图、CI 的改动 | `main` | `main`（PR） | 下一版升 **修订号** |
| `release/X.Y.Z` | 发布前准备：改 `VERSION`、写发布说明、加 CHANGELOG 行 | `main` | `main`（PR） | 写入新版本号 |
| `hotfix/xxx` | 正式版本的紧急修复，且 `main` 上已有不想一起发布的新功能 | 最新的 `vX.Y.Z` 标签 | 先在分支上打标签发布，再合并回 `main`（PR） | 升 **修订号** 并立即发布 |

命名：前缀后用小写英文和连字符，例如 `feature/usage-history-chart`、`fix/floating-badge-ring`、`release/1.8.0`。
`release/` 后面不加 `v`，标签才加 `v`。

现有的其他前缀不再新建：`docs/*`、`ui/*` 改用 `fix/*` 或 `feature/*`；`codex/*`、`claude/*` 是 AI 工具自动起的名字，
开 PR 前尽量改成 `feature/*` 或 `fix/*`；`dependabot/*` 由机器人创建，按 `fix/*` 对待。

## 版本号

根目录的 `VERSION` 文件是唯一来源，macOS 打包脚本和 Windows `package.ps1` 都读它：

```text
VERSION=1.7.1   # 用户看到的版本 MAJOR.MINOR.PATCH
BUILD=25        # 内部构建号
```

上一次发布以来合并进 `main` 的分支，决定下一个版本号：

| 情况 | 升级 | 例子 |
| --- | --- | --- |
| 有不兼容变化：提高最低 macOS / Windows 版本、状态文件或 Hook 配置需要用户手动迁移、移除功能或 CLI 命令 | `MAJOR` | 1.7.1 → 2.0.0 |
| 合并过至少一个 `feature/*` | `MINOR` | 1.7.1 → 1.8.0 |
| 只合并了 `fix/*`、`hotfix/*`、`dependabot/*` | `PATCH` | 1.7.1 → 1.7.2 |

规则：

- 只能升到最新标签之后紧接着的版本（1.7.1 之后只能是 1.7.2、1.8.0 或 2.0.0），不跳号，也不能比最新标签旧。
- `BUILD` 每次发布加 1，永不清零、永不复用。Sparkle 比较的是它（macOS `CFBundleVersion`、Windows `sparkle:version`），
  版本号变了而 `BUILD` 没变，已安装的应用不会更新。
- 标签一经推送就当作永久占用：仓库开启了不可变发布，发布过的标签即使删除也不能再用。出了问题发一个新的修订号。
- `feature/*` 和 `fix/*` 分支里不改 `VERSION`，只在 `release/*` 或 `hotfix/*` 里改，避免多个分支同时改出冲突。

## 日常开发

```bash
git switch main && git pull --ff-only
git switch -c feature/xxx        # 或 fix/xxx
# 开发、提交、推送，开 PR 到 main，CI 通过后合并，然后删除分支
```

## 发版

```bash
git switch main && git pull --ff-only
git log --oneline "$(git describe --tags --abbrev=0)"..HEAD   # 看上次发布以来合并了什么
./script/bump_version.sh minor --dry-run                       # 先确认 patch / minor / major
git switch -c release/1.8.0
./script/bump_version.sh minor                                 # 改 VERSION 和 BUILD，加 CHANGELOG 行，生成发布说明模板
# 填写 docs/releases/v1.8.0.md（中英双语，删掉所有 TODO），提交，开 PR 到 main 并合并
git switch main && git pull --ff-only
./script/check_release_tag.sh v1.8.0 --local                   # 打标签前的最后检查
git tag v1.8.0 && git push origin v1.8.0
```

推送标签后 `release.yml` 会先运行同一个 `check_release_tag.sh`，不通过就不打包、不建草稿。之后按
[GITHUB_RELEASES.md](GITHUB_RELEASES.md#publishing-the-draft) 检查并发布草稿。

## 紧急修复

`main` 上没有未发布的新功能时，紧急修复就是普通的 `fix/*` 加一次修订号发版。

`main` 上已经有不想发布的新功能时，用 `hotfix/*`：

```bash
git switch -c hotfix/xxx v1.7.1          # 从当前正式版本切出，不带 main 上未发布的功能
git checkout origin/main -- script/bump_version.sh script/check_release_tag.sh
                                         # 只在该标签还没有这两个脚本时需要（v1.7.1 及更早）
# 修复、提交
./script/bump_version.sh patch           # 1.7.2，BUILD 加 1；填写发布说明、删掉 TODO，提交
git push -u origin hotfix/xxx            # 先推分支：发布流程要在远端看到 hotfix/xxx
git fetch origin
./script/check_release_tag.sh v1.7.2 --local
git tag v1.7.2 && git push origin v1.7.2 # 标签打在 hotfix 分支上，直接发布
# 然后开 PR 把 hotfix/xxx 合并（squash）回 main，合并后再删除分支
```

从 v1.7.1 及更早的标签切出时，标签里还没有这两个脚本，第二行把它们从 `main` 带过来，随 hotfix 一起提交即可。
这些标签里的 `release.yml` 也还没有标签检查这一步，所以那时 `--local` 检查是唯一的关卡，不要跳过。

仓库只允许 squash 和 rebase 合并，hotfix 的提交不会原样出现在 `main` 上，所以 `check_release_tag.sh`
也接受 hotfix 标签：分支还在时看 `hotfix/*` 分支；分支删掉后，只要 hotfix 改过的每个文件都以相同内容进了
`main`（也就是已经 squash 合并，CHANGELOG 除外），重跑发布流程也能通过；带有 `main` 没收到的代码的提交不算。hotfix 必须在下一次正式发布之前打标签，
否则版本号比最新标签旧，检查会失败。合并回 `main` 后，`main` 的 `VERSION` 也会变成 1.7.2，
下一次带新功能的发布照常升到 1.8.0。如果合并时 `VERSION` 或 CHANGELOG 有冲突，保留 1.7.2 这一行和更大的 `BUILD`。

## 工具

| 命令 | 作用 |
| --- | --- |
| `./script/bump_version.sh patch\|minor\|major\|X.Y.Z [--dry-run] [--date YYYY-MM-DD]` | 改 `VERSION`（`BUILD` 自动加 1），加 CHANGELOG 行，没有发布说明时生成双语模板。不提交、不打标签 |
| `./script/check_release_tag.sh vX.Y.Z [--local] [--main-ref <ref>]` | 检查标签格式、`VERSION` 与标签一致、提交在 `main` 或 `hotfix/*` 上、紧接最新标签、`BUILD` 高于所有已有标签、CHANGELOG 有记录、发布说明存在且没有 TODO |
| `script/test_version_scripts.py` | 上面两个脚本的回归测试，在临时 git 仓库里运行，CI 会跑 |

检查以“当前最新的标签”为准，所以它只对还没被更新版本超过的标签有意义：现在的最新标签 v1.7.1 能通过，
更早的标签有了更新版本后再检查会失败，这是预期行为。
