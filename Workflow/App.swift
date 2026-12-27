import SwiftUI
import UserNotifications
import BackgroundTasks

// MARK: - Models

struct RepoItem: Codable, Identifiable, Hashable, Sendable {
    var owner: String
    var name: String
    var id: String { "\(owner)/\(name)" }
    var displayName: String {
        switch name {
        case "imusic": return "imusic"
        case "hongguo": return "红果"
        case "yuedu": return "阅读"
        case "github-store-ios": return "GitHub 商店"
        case "telegram-lite-ios": return "小飞机"
        case "workflow-ios": return "工作流"
        default: return name
        }
    }
}

struct RunItem: Identifiable, Hashable, Sendable {
    var id: Int64
    var repoID: String
    var title: String
    var workflowName: String
    var status: String          // queued / in_progress / completed
    var conclusion: String?     // success / failure / cancelled ...
    var htmlURL: String
    var createdAt: Date
    var runNumber: Int
    var branch: String

    var stateKey: String { status + "|" + (conclusion ?? "") }
    var isActive: Bool { status == "queued" || status == "in_progress" || status == "waiting" || status == "requested" || status == "pending" }

    var statusText: String {
        switch status {
        case "queued", "waiting", "requested", "pending": return "排队中"
        case "in_progress": return "构建中"
        case "completed":
            switch conclusion {
            case "success": return "成功"
            case "failure": return "失败"
            case "cancelled": return "已取消"
            case "skipped": return "已跳过"
            case "timed_out": return "超时"
            case "action_required": return "需处理"
            default: return conclusion ?? "已完成"
            }
        default: return status
        }
    }

    var notifyText: String {
        switch status {
        case "queued", "waiting", "requested", "pending": return "开始排队"
        case "in_progress": return "开始构建"
        case "completed":
            switch conclusion {
            case "success": return "构建成功 ✅"
            case "failure": return "构建失败 ❌"
            case "cancelled": return "构建已取消"
            default: return "构建" + statusText
            }
        default: return statusText
        }
    }

    var iconName: String {
        switch status {
        case "queued", "waiting", "requested", "pending": return "clock.fill"
        case "in_progress": return "hammer.fill"
        case "completed":
            switch conclusion {
            case "success": return "checkmark.circle.fill"
            case "failure": return "xmark.circle.fill"
            case "cancelled": return "slash.circle.fill"
            default: return "circle.fill"
            }
        default: return "circle.fill"
        }
    }

    var color: Color {
        switch status {
        case "queued", "waiting", "requested", "pending": return .orange
        case "in_progress": return .blue
        case "completed":
            switch conclusion {
            case "success": return .green
            case "failure": return .red
            default: return .gray
            }
        default: return .gray
        }
    }
}

private struct RunsResponse: Decodable {
    struct Run: Decodable {
        var id: Int64
        var name: String?
        var display_title: String?
        var status: String
        var conclusion: String?
        var html_url: String
        var created_at: String
        var run_number: Int
        var head_branch: String?
    }
    var workflow_runs: [Run]
}

// MARK: - Store

@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    @Published var repos: [RepoItem] = []
    @Published var runsByRepo: [String: [RunItem]] = [:]
    @Published var isRefreshing = false
    @Published var lastRefresh: Date?
    @Published var secondsLeft = 30
    @Published var errorText: String?
    @Published var notificationsAuthorized = false
    @Published var token: String = "" {
        didSet { UserDefaults.standard.set(token, forKey: "ghToken") }
    }

    private var lastStates: [String: String] = [:]
    private var etags: [String: String] = [:]
    private var baselineDone = false
    private var suppressRepos: Set<String> = []

    static let defaultRepos: [RepoItem] = [
        RepoItem(owner: "dlyuanfen", name: "workflow-ios"),
        RepoItem(owner: "dlyuanfen", name: "telegram-lite-ios"),
        RepoItem(owner: "dlyuanfen", name: "imusic"),
        RepoItem(owner: "dlyuanfen", name: "hongguo"),
        RepoItem(owner: "dlyuanfen", name: "yuedu"),
        RepoItem(owner: "dlyuanfen", name: "github-store-ios"),
    ]

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "repos"),
           let saved = try? JSONDecoder().decode([RepoItem].self, from: data), !saved.isEmpty {
            repos = saved
        } else {
            repos = Self.defaultRepos
        }
        lastStates = defaults.dictionary(forKey: "lastStates") as? [String: String] ?? [:]
        etags = defaults.dictionary(forKey: "etags") as? [String: String] ?? [:]
        baselineDone = defaults.bool(forKey: "baselineDone")
        token = defaults.string(forKey: "ghToken") ?? ""
    }

    func saveRepos() {
        if let data = try? JSONEncoder().encode(repos) {
            UserDefaults.standard.set(data, forKey: "repos")
        }
    }

    func addRepo(_ text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://github.com/", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty else { return }
        let parts = cleaned.split(separator: "/").map(String.init)
        let repo: RepoItem
        if parts.count >= 2 {
            repo = RepoItem(owner: parts[0], name: parts[1])
        } else {
            repo = RepoItem(owner: "dlyuanfen", name: parts[0])
        }
        guard !repos.contains(repo) else { return }
        repos.insert(repo, at: 0)
        suppressRepos.insert(repo.id)
        saveRepos()
        Task { await refresh() }
    }

    func removeRepo(_ repo: RepoItem) {
        repos.removeAll { $0 == repo }
        runsByRepo[repo.id] = nil
        saveRepos()
    }

    // Sorted: active (building/queued) first, then newest run first.
    var sortedRepos: [RepoItem] {
        repos.sorted { a, b in
            let ra = runsByRepo[a.id]?.first
            let rb = runsByRepo[b.id]?.first
            let activeA = ra?.isActive ?? false
            let activeB = rb?.isActive ?? false
            if activeA != activeB { return activeA }
            return (ra?.createdAt ?? .distantPast) > (rb?.createdAt ?? .distantPast)
        }
    }

    func tick() {
        if secondsLeft > 0 {
            secondsLeft -= 1
        } else {
            Task { await refresh() }
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        secondsLeft = 30
        defer { isRefreshing = false }

        let currentRepos = repos
        let currentToken = token
        let currentEtags = etags

        typealias FetchResult = (repo: RepoItem, runs: [RunItem]?, etag: String?, error: String?)
        let results: [FetchResult] = await withTaskGroup(of: FetchResult.self) { group in
            for repo in currentRepos {
                group.addTask {
                    await Self.fetch(repo: repo, token: currentToken, etag: currentEtags[repo.id])
                }
            }
            var collected: [FetchResult] = []
            for await result in group { collected.append(result) }
            return collected
        }

        var firstError: String?
        for result in results {
            if let runs = result.runs {
                runsByRepo[result.repo.id] = runs
                detectChanges(repo: result.repo, runs: runs)
            }
            if let etag = result.etag {
                etags[result.repo.id] = etag
            }
            if let error = result.error, firstError == nil {
                firstError = error
            }
        }
        errorText = firstError
        lastRefresh = Date()
        if !baselineDone {
            baselineDone = true
            UserDefaults.standard.set(true, forKey: "baselineDone")
        }
        suppressRepos.removeAll()
        UserDefaults.standard.set(lastStates, forKey: "lastStates")
        UserDefaults.standard.set(etags, forKey: "etags")
    }

    private func detectChanges(repo: RepoItem, runs: [RunItem]) {
        let suppress = !baselineDone || suppressRepos.contains(repo.id)
        for run in runs.prefix(3) {
            let key = "\(repo.id)#\(run.id)"
            let previous = lastStates[key]
            if !suppress, previous != run.stateKey {
                // Only notify for reasonably recent runs to avoid a burst after long absence.
                if Date().timeIntervalSince(run.createdAt) < 6 * 3600 {
                    Self.notify(title: "\(repo.displayName)：\(run.notifyText)",
                                body: "#\(run.runNumber) \(run.title)")
                }
            }
            lastStates[key] = run.stateKey
        }
        // Prune old keys for this repo.
        let validKeys = Set(runs.map { "\(repo.id)#\($0.id)" })
        lastStates = lastStates.filter { !$0.key.hasPrefix(repo.id + "#") || validKeys.contains($0.key) }
    }

    private nonisolated static func fetch(repo: RepoItem, token: String, etag: String?) async -> (repo: RepoItem, runs: [RunItem]?, etag: String?, error: String?) {
        guard let url = URL(string: "https://api.github.com/repos/\(repo.owner)/\(repo.name)/actions/runs?per_page=5") else {
            return (repo, nil, nil, "地址错误")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return (repo, nil, nil, "网络异常")
            }
            if http.statusCode == 304 {
                return (repo, nil, etag, nil) // unchanged; does not count against rate limit
            }
            if http.statusCode == 403 || http.statusCode == 429 {
                return (repo, nil, nil, "GitHub 限流了，在设置里填 Token 可解除")
            }
            if http.statusCode == 404 {
                return (repo, nil, nil, "\(repo.id) 不存在或无权访问")
            }
            guard http.statusCode == 200 else {
                return (repo, nil, nil, "GitHub 返回 \(http.statusCode)")
            }
            let decoded = try JSONDecoder().decode(RunsResponse.self, from: data)
            let formatter = ISO8601DateFormatter()
            let runs = decoded.workflow_runs.map { run in
                RunItem(id: run.id,
                        repoID: repo.id,
                        title: run.display_title ?? run.name ?? "构建",
                        workflowName: run.name ?? "",
                        status: run.status,
                        conclusion: run.conclusion,
                        htmlURL: run.html_url,
                        createdAt: formatter.date(from: run.created_at) ?? Date(),
                        runNumber: run.run_number,
                        branch: run.head_branch ?? "")
            }
            return (repo, runs, http.value(forHTTPHeaderField: "ETag"), nil)
        } catch {
            return (repo, nil, nil, "网络不通，稍后自动重试")
        }
    }

    // MARK: Notifications

    func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            Task { @MainActor in self?.notificationsAuthorized = granted }
        }
    }

    func checkNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            Task { @MainActor in
                self?.notificationsAuthorized = settings.authorizationStatus == .authorized
            }
        }
    }

    nonisolated static func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: Background refresh

    nonisolated static func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: "com.dlyuanfen.workflow.refresh")
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}

// MARK: - App

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    // Show banners even while the app is in the foreground.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}

@main
struct WorkflowApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: "com.dlyuanfen.workflow.refresh", using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Store.scheduleBackgroundRefresh()
            let work = Task { @MainActor in
                await Store.shared.refresh()
                refreshTask.setTaskCompleted(success: true)
            }
            refreshTask.expirationHandler = { work.cancel() }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

// MARK: - UI

struct ContentView: View {
    @StateObject private var store = Store.shared
    @State private var expanded: Set<String> = []
    @State private var showingSettings = false
    @Environment(\.scenePhase) private var scenePhase
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    header
                    if let error = store.errorText {
                        Text(error)
                            .font(.footnote)
                            .foregroundColor(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(store.sortedRepos) { repo in
                        repoCard(repo)
                    }
                    Text("每 30 秒自动刷新 · 排队 / 构建 / 成功 / 失败都会推送通知\n后台时由系统调度检查（约 15 分钟起），打开 App 时实时刷新")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("工作流")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                    }
                }
            }
            .refreshable { await store.refresh() }
            .sheet(isPresented: $showingSettings) {
                SettingsView(store: store)
            }
        }
        .task {
            store.requestNotifications()
            store.checkNotificationStatus()
            await store.refresh()
        }
        .onReceive(timer) { _ in
            if scenePhase == .active { store.tick() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                Store.scheduleBackgroundRefresh()
            } else if phase == .active {
                store.checkNotificationStatus()
                Task { await store.refresh() }
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                if let last = store.lastRefresh {
                    Text("上次刷新 \(last.formatted(date: .omitted, time: .standard))")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    Text("正在加载…")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Text(store.isRefreshing ? "刷新中…" : "\(store.secondsLeft) 秒后自动刷新")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Image(systemName: store.notificationsAuthorized ? "bell.fill" : "bell.slash.fill")
                .foregroundColor(store.notificationsAuthorized ? .green : .orange)
            Button {
                Task { await store.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(store.isRefreshing ? 360 : 0))
                    .animation(store.isRefreshing ? .linear(duration: 1).repeatForever(autoreverses: false) : .default,
                               value: store.isRefreshing)
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func repoCard(_ repo: RepoItem) -> some View {
        let runs = store.runsByRepo[repo.id] ?? []
        let latest = runs.first
        let isExpanded = expanded.contains(repo.id) || (latest?.isActive ?? false)

        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    if expanded.contains(repo.id) {
                        expanded.remove(repo.id)
                    } else {
                        expanded.insert(repo.id)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: latest?.iconName ?? "circle.dotted")
                        .foregroundColor(latest?.color ?? .gray)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(repo.displayName)
                            .font(.headline)
                            .foregroundColor(.primary)
                        Text(repo.id)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if let latest {
                        Text(latest.statusText)
                            .font(.subheadline.bold())
                            .foregroundColor(latest.color)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(latest.color.opacity(0.15))
                            .clipShape(Capsule())
                    }
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                }
                .padding(14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider().padding(.horizontal, 14)
                if runs.isEmpty {
                    Text("暂无构建记录")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .padding(14)
                } else {
                    ForEach(runs) { run in
                        runRow(run)
                        if run.id != runs.last?.id {
                            Divider().padding(.leading, 44)
                        }
                    }
                }
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
    }

    private func runRow(_ run: RunItem) -> some View {
        Button {
            if let url = URL(string: run.htmlURL) {
                UIApplication.shared.open(url)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: run.iconName)
                    .foregroundColor(run.color)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("#\(run.runNumber) \(run.title)")
                        .font(.subheadline)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text("\(run.workflowName) · \(run.branch) · \(relativeTime(run.createdAt))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(run.statusText)
                    .font(.footnote.bold())
                    .foregroundColor(run.color)
                Image(systemName: "arrow.up.right.square")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func relativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_Hans")
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

struct SettingsView: View {
    @ObservedObject var store: Store
    @State private var newRepo = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("通知") {
                    HStack {
                        Text("推送通知")
                        Spacer()
                        Text(store.notificationsAuthorized ? "已开启" : "未开启")
                            .foregroundColor(store.notificationsAuthorized ? .green : .orange)
                    }
                    if !store.notificationsAuthorized {
                        Button("开启通知权限") {
                            store.requestNotifications()
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    }
                    Button("发一条测试通知") {
                        Store.notify(title: "工作流：测试通知", body: "能收到这条，构建通知就没问题")
                    }
                }

                Section("添加仓库") {
                    HStack {
                        TextField("仓库名或 owner/仓库名", text: $newRepo)
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                        Button("添加") {
                            store.addRepo(newRepo)
                            newRepo = ""
                        }
                        .disabled(newRepo.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    Text("只填仓库名默认是 dlyuanfen 的仓库。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("仓库列表") {
                    ForEach(store.repos) { repo in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(repo.displayName)
                            Text(repo.id)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            store.removeRepo(store.repos[index])
                        }
                    }
                }

                Section("GitHub Token（可选）") {
                    SecureField("不填也能用", text: $store.token)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    Text("不填时靠缓存校验防限流，一般够用；如果经常提示限流，在 GitHub 生成一个只读 Token 填进来。Token 只存在本机。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("说明") {
                    Text("打开 App 时每 30 秒刷新一次，状态变化（排队 / 开始构建 / 成功 / 失败）立即推送本地通知。App 在后台或被划掉时，iOS 只允许系统调度检查（最早约 15 分钟一次），通知可能延迟，这是系统限制。点任意一条构建记录可打开 GitHub 页面。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
