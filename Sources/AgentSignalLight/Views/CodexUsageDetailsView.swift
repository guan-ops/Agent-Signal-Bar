import SwiftUI

struct UsageDetailsSearch {
    let query: String
    let unknownProject: String

    init(_ input: String, unknownProject: String) {
        query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        self.unknownProject = unknownProject
    }

    func matchesProject(_ path: String?) -> Bool {
        query.isEmpty || ((path?.isEmpty == false ? path : nil) ?? unknownProject).localizedStandardContains(query)
    }

    func matchesSession(_ session: CodexUsageDetails.Session, selectedProject: String?) -> Bool {
        if let selectedProject, (session.projectPath ?? "") != selectedProject { return false }
        if matchesProject(session.projectPath) || session.id.localizedStandardContains(query)
            || Self.shortID(session.id).localizedStandardContains(query) { return true }
        return session.models.contains { name in
            name.localizedStandardContains(query)
                || CodexModelPresentation.forModel(name).displayName.localizedStandardContains(query)
        }
    }

    static func shortID(_ id: String) -> String {
        id.count > 24 ? "\(id.prefix(8))…\(id.suffix(8))" : id
    }
}

struct CodexUsageDetailsView: View {
    let details: CodexUsageDetails?
    let isLoading: Bool
    let text: (String, String) -> String
    let tokens: (Int) -> String
    let formatCost: (Double?, Bool) -> String
    var provider: UsageMenuNavigation.Provider = .codex
    @State private var query = ""
    @State private var selectedProject: String?
    @State private var projectsExpanded = false
    @State private var sessionsExpanded = false
    @State private var projectLimit = 3
    @State private var sessionLimit = 5

    private var search: UsageDetailsSearch {
        UsageDetailsSearch(query, unknownProject: text("未识别项目", "Unknown project"))
    }

    private var projects: [CodexUsageDetails.Project] {
        let filter = search
        return (details?.projects ?? []).filter { filter.matchesProject($0.path) }
    }

    private var sessions: [CodexUsageDetails.Session] {
        let filter = search
        return (details?.sessions ?? []).filter { filter.matchesSession($0, selectedProject: selectedProject) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(text("项目与会话 · 近 30 天", "Projects & sessions · Last 30 days")).font(.headline)
                Spacer()
                if let date = details?.updatedAt {
                    Text(date, style: .time).foregroundStyle(.secondary)
                }
            }
            Text(text("本机 \(provider.rawValue) 会话日志，按项目路径汇总；不归属于当前所选账号。仅包含已完成扫描的用量。",
                      "Local \(provider.rawValue) session logs grouped by project path, across accounts. Only confirmed scanned usage is included."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if details == nil {
                Text(isLoading ? text("正在整理项目与会话…", "Loading projects and sessions…")
                     : text("完成一次本地扫描后显示明细。", "Details appear after a local scan completes."))
                    .foregroundStyle(.secondary)
            } else if details?.sessions.isEmpty == true {
                Text(text("近 30 天没有可统计的 \(provider.rawValue) 会话。", "No \(provider.rawValue) session usage in the last 30 days."))
                    .foregroundStyle(.secondary)
            } else {
                TextField(text("搜索项目、路径、会话 ID 或模型", "Search project, path, session ID or model"), text: $query)
                    .textFieldStyle(.roundedBorder)
                DisclosureGroup(isExpanded: $projectsExpanded) {
                    projectSection.padding(.top, 6)
                } label: {
                    sectionLabel(text("项目", "Projects"), count: projects.count)
                }
                Divider()
                DisclosureGroup(isExpanded: $sessionsExpanded) {
                    sessionSection.padding(.top, 6)
                } label: {
                    sectionLabel(text("会话", "Session list"), count: sessions.count)
                }
                Text(provider == .claude
                     ? text("输入、缓存读取、缓存写入和输出分别计入总量。费用按模型价格估算，并非订阅账单；≥ 表示仍有未定价用量。",
                            "Input, cache reads, cache writes, and output count separately toward total tokens. Costs are estimates, not subscription charges; ≥ marks partially priced usage.")
                     : text("缓存 Token 已包含在输入中，不重复计入总量。费用按模型价格估算，并非订阅账单；≥ 表示仍有未定价用量。",
                            "Cached tokens are included in input, not added again. Costs are model-price estimates, not subscription charges; ≥ marks partially priced usage."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .disclosureGroupStyle(UsageDetailsDisclosureStyle(
            expandedText: text("已展开", "Expanded"), collapsedText: text("已收起", "Collapsed")))
        .padding(ASB.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .asbGroupBackground()
        .onChange(of: query) { _, value in
            projectLimit = 3
            sessionLimit = 5
            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                projectsExpanded = true
                sessionsExpanded = true
            }
        }
        .onChange(of: selectedProject) { _, value in
            sessionLimit = 5
            if value != nil { sessionsExpanded = true }
        }
        .onChange(of: projectsExpanded) { _, expanded in
            if !expanded { projectLimit = 3 }
        }
        .onChange(of: sessionsExpanded) { _, expanded in
            if !expanded { sessionLimit = 5 }
        }
    }

    private var projectSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if selectedProject != nil {
                Button(text("全部项目", "All projects")) { selectedProject = nil }
            }
            ForEach(projects.prefix(projectLimit)) { project in
                Button { selectedProject = selectedProject == project.id ? nil : project.id } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(project.path.map { URL(fileURLWithPath: $0).lastPathComponent }
                                 ?? text("未识别项目", "Unknown project"))
                                .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text("\(tokens(project.totalTokens)) Token · \(cost(project.costUSD, partial: project.hasUnpricedUsage))")
                                .monospacedDigit()
                        }
                        Text(project.path ?? text("日志中未提供项目路径", "Project path unavailable in log"))
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Text(UsageCountText.sessions(project.sessionCount, text: text))
                            .foregroundStyle(.secondary)
                    }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(selectedProject == project.id ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help(project.path ?? text("未识别项目", "Unknown project"))
            }
            if projects.count > projectLimit {
                Button(text("显示更多项目", "Show more projects")) { projectLimit += 3 }
            }
        }
    }

    private var sessionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let selectedProject {
                Text(selectedProject.isEmpty ? text("未识别项目", "Unknown project") : selectedProject)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if sessions.isEmpty {
                Text(text("没有匹配的会话。", "No matching sessions.")).foregroundStyle(.secondary)
            }
            ForEach(sessions.prefix(sessionLimit)) { session in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(text("会话 ", "Session ") + UsageDetailsSearch.shortID(session.id)).fontWeight(.medium)
                            .help(session.id)
                        Spacer()
                        Text(cost(session.costUSD, partial: session.hasUnpricedUsage)).monospacedDigit()
                    }
                    Text(session.models.map { CodexModelPresentation.forModel($0).displayName }
                        .joined(separator: " · ")).lineLimit(2).foregroundStyle(.secondary)
                    Text(text("输入 %1 · 缓存 %2 · 输出 %3", "Input %1 · Cached %2 · Output %3")
                        .replacingOccurrences(of: "%1", with: tokens(session.inputTokens))
                        .replacingOccurrences(of: "%2", with: tokens(session.cachedTokens))
                        .replacingOccurrences(of: "%3", with: tokens(session.outputTokens)))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if provider == .claude {
                        Text(text("缓存写入 %1", "Cache writes %1")
                            .replacingOccurrences(of: "%1", with: tokens(session.cacheCreationTokens)))
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        if let date = session.lastActivity {
                            Text(date, format: .dateTime.month().day().hour().minute())
                        } else {
                            Text(text("活动时间未记录", "Activity time unavailable"))
                        }
                        Spacer()
                        Text("\(tokens(session.totalTokens)) Token").monospacedDigit()
                    }.foregroundStyle(.secondary)
                }.textSelection(.enabled).padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .asbInsetTile()
            }
            if sessions.count > sessionLimit {
                Button(UsageCountText.remaining(sessions.count - sessionLimit, text: text)) { sessionLimit += 5 }
            }
        }
    }

    private func sectionLabel(_ title: String, count: Int) -> some View {
        HStack {
            Text(title).fontWeight(.semibold)
            Spacer()
            Text("\(count)").foregroundStyle(.secondary)
        }
    }

    private func cost(_ value: Double?, partial: Bool) -> String {
        formatCost(value, partial)
    }
}

/// One button owns the entire header, so the arrow and label toggle exactly once.
struct UsageDetailsDisclosureStyle: DisclosureGroupStyle {
    let expandedText: String
    let collapsedText: String

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 10)
                        .accessibilityHidden(true)
                    configuration.label
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? expandedText : collapsedText)
            if configuration.isExpanded {
                configuration.content
            }
        }
    }
}
