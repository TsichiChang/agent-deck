import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import Combine
import ServiceManagement
import SwiftUI

public enum SettingsPane: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general
    case harnesses
    case workspaces
    case commands
    case macMenuBar
    case made90
    case profiles
    case permissions

    public var id: String { rawValue }

    struct SidebarGroup: Sendable {
        let title: String
        let panes: [SettingsPane]
    }

    static let groups = [
        SidebarGroup(title: "常规与接入", panes: [.general, .harnesses]),
        SidebarGroup(title: "工作区与命令", panes: [.workspaces, .commands]),
        SidebarGroup(title: "灯光", panes: [.macMenuBar, .made90]),
        SidebarGroup(title: "系统", panes: [.profiles, .permissions])
    ]
    public static let allCases = groups.flatMap(\.panes)

    public var title: String { details.title }
    public var subtitle: String { details.subtitle }
    public var icon: String { details.icon }

    private var details: (title: String, subtitle: String, icon: String) {
        switch self {
        case .general: ("通用与更新", "外观、菜单栏、启动、通知与软件更新", "gearshape.fill")
        case .harnesses: ("接入 Agent", "配置会话监控、只读插件和 T3 集成", "point.3.connected.trianglepath.dotted")
        case .workspaces: ("工作区与快捷键", "管理工作区、快捷入口与全局快捷键", "folder.fill")
        case .commands: ("快捷命令", "编辑 C1–C7 的名称和正文，录制快捷键", "command")
        case .macMenuBar: ("Mac 顶部灯带", "选择显示屏幕，设置灯效和状态优先级", "rectangle.topthird.inset.filled")
        case .made90: ("MADE90 键盘", "设置顶部 201 颗光幕和 97 键背光", "keyboard.fill")
        case .profiles: ("配置方案", "保存或切换命令和灯光设置", "tray.full.fill")
        case .permissions: ("权限与安全", "管理辅助功能和通知权限", "checkmark.shield.fill")
        }
    }

    public var shortcutNumber: Int {
        (Self.allCases.firstIndex(of: self) ?? 0) + 1
    }
}

enum SettingsWindowShortcut {
    case search
    case pane(SettingsPane)

    init?(keyCode: UInt16, modifiers: HotkeyModifiers, characters: String? = nil) {
        guard modifiers == .command, !HotkeyShortcut.isNumpadKeyCode(keyCode) else { return nil }
        let key = characters ?? HotkeyShortcut.keyDisplayLabel(for: keyCode)
        if key.lowercased() == "f" {
            self = .search
        } else if let pane = SettingsPane.allCases.first(where: { String($0.shortcutNumber) == key }) {
            self = .pane(pane)
        } else {
            return nil
        }
    }

    static func matches(_ event: HotkeyRecordedKeyEvent) -> Bool {
        Self(keyCode: event.keyCode, modifiers: event.modifierFlags, characters: event.charactersIgnoringModifiers) != nil
    }
}

public struct SettingsSearchEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let pane: SettingsPane
    public let title: String
    public let subtitle: String
    public let keywords: [String]
    public let requiresT3: Bool
    private let searchableText: String

    public init(
        id: String,
        pane: SettingsPane,
        title: String,
        subtitle: String,
        keywords: [String],
        requiresT3: Bool = false
    ) {
        self.id = id
        self.pane = pane
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.requiresT3 = requiresT3
        let compactTitle = title.filter { !$0.isWhitespace }
        self.searchableText = ([title, compactTitle, subtitle, pane.title] + keywords)
            .joined(separator: " ").lowercased()
    }

    public func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let tokens = trimmed.lowercased().split(whereSeparator: \.isWhitespace)
        return tokens.allSatisfy { searchableText.contains($0) }
    }
}

package enum SettingsSearchID {
    static let made90Ambient = "made90-ambient"
    static let made90KeyMatrix = "made90-key-matrix"
    static let appearance = "appearance"
    static let menuBarStyle = "menubar-style"
    static let launchWindow = "launch-window"
    static let loginItem = "login-item"
    static let notifications = "notifications"
    package static let softwareUpdates = "software-updates"
    static let sessionColors = "session-colors"
    static let menuBarLight = "menubar-light"
    static let menuBarLightHeight = "menubar-light-height"
    static let menuBarLightFullScreen = "menubar-light-full-screen"
    static let menuBarLightDisplays = "menubar-light-displays"
    static let menuBarLightRules = "menubar-light-rules"
    static let menuBarLightTransition = "menubar-light-transition"
    static let harnessOnboarding = "harness-onboarding"
    static let t3HostIntegration = "t3-host-integration"
    static let watchAllT3 = "watch-all-t3"
    static let manualProjects = "manual-projects"
    static let anchors = "anchors"
    static let globalHotkeys = "global-hotkeys"
    static let quickSwitcher = "quick-switcher"
    static let t3SidebarHotkeys = "t3-sidebar-hotkeys"
    static let profilesSave = "profiles-save"
    static let permAccessibility = "perm-accessibility"
    static let permNotifications = "perm-notifications"
    static let permTccReset = "perm-tcc-reset"
    static let quickCommands = "quick-commands"
    static let commandHotkeys = "command-hotkeys"

    static func command(_ base: String, number: Int) -> String {
        number == 1 ? base : "\(base)-c\(number)"
    }
}

public enum SettingsSearchIndex {
    private static let commandLabels = DeckCommand.defaults.indices.map { "C\($0 + 1)" }

    public static var all: [SettingsSearchEntry] {
        entries(catalog: .bundledDefault)
    }

    public static func entries(catalog: HarnessCatalog = .bundledDefault) -> [SettingsSearchEntry] {
        [
            // MADE90 keyboard — keep “背光” ahead of legacy screen-light aliases.
            SettingsSearchEntry(id: SettingsSearchID.made90Ambient, pane: .made90, title: "MADE90 顶部光幕", subtitle: "调整 MelGeek MADE90 顶部 201 颗灯的亮度和同步灯效", keywords: ["made90", "201", "MADE90 顶部 201 颗灯带", "MADE90顶部201颗灯带", "led", "ambient", "0xff60", "light", "rgb", "氛围灯", "光幕", "灯光", "灯箱", "灯控", "硬件", "灯效", "同步", "颜色", "键盘灯光", "灯光工作室"]),
            SettingsSearchEntry(id: SettingsSearchID.made90KeyMatrix, pane: .made90, title: "MADE90 97 键背光", subtitle: "用按键显示状态，设置其他按键的静默底色", keywords: ["made90", "97", "按键背光", "97 键按键背光", "97键按键背光", "key", "matrix", "backlight", "background", "0xff60", "按键灯", "矩阵", "底色", "背光", "指示灯", "状态指示键", "灯控", "硬件", "状态灯", "97 键", "键盘灯光", "灯光工作室"]),

            // General & Updates (including Menu Bar Style & Notifications)
            SettingsSearchEntry(id: SettingsSearchID.appearance, pane: .general, title: "外观", subtitle: "跟随系统、浅色或深色", keywords: ["theme", "dark", "light", "appearance", "暗黑", "深色", "浅色", "主题"]),
            SettingsSearchEntry(id: SettingsSearchID.menuBarStyle, pane: .general, title: "菜单栏图标", subtitle: "显示或隐藏菜单栏图标，选择图标样式", keywords: ["menubar", "menu bar", "status", "icon", "badge", "hide", "隐藏菜单栏", "菜单栏图标", "光点"]),
            SettingsSearchEntry(id: SettingsSearchID.launchWindow, pane: .general, title: "启动时打开控制台", subtitle: "关闭后仅在后台运行或显示菜单栏图标", keywords: ["startup", "launch", "window", "silent", "静默", "启动", "窗口", "主控制台"]),
            SettingsSearchEntry(id: SettingsSearchID.loginItem, pane: .general, title: "登录时自动启动", subtitle: "登录 Mac 后启动 AgentDeck", keywords: ["login", "autostart", "boot", "smappservice", "开机", "自启", "登录"]),
            SettingsSearchEntry(id: SettingsSearchID.notifications, pane: .general, title: "系统通知", subtitle: "在需要回复、完成或异常时提醒", keywords: ["notification", "alert", "banner", "privacy", "通知", "提醒", "推送", "隐私", "横幅", "异常"]),
            SettingsSearchEntry(id: SettingsSearchID.softwareUpdates, pane: .general, title: "软件更新", subtitle: "通过 GitHub Releases 自动检查并安装新版本", keywords: ["update", "upgrade", "release", "github", "version", "auto", "更新", "升级", "版本", "自动更新", "检查更新"]),
            SettingsSearchEntry(id: SettingsSearchID.sessionColors, pane: .general, title: "会话状态颜色", subtitle: "调整会话卡片底部色条和键盘状态按键的配色", keywords: ["外观", "状态色", "状态未知", "同步", "session", "color"]),

            // Mac 顶部灯带
            SettingsSearchEntry(id: SettingsSearchID.menuBarLight, pane: .macMenuBar, title: "Mac 顶部灯带", subtitle: "开关屏幕顶部灯带，调整整体亮度和灯效预设", keywords: ["mac", "menubar", "menu bar", "light", "lightbar", "notch", "顶部灯带", "菜单栏灯带", "屏幕顶部", "屏幕灯带", "菜单栏与屏幕灯带", "灯箱", "背光", "灯光", "亮度", "预设", "灯光工作室"]),
            SettingsSearchEntry(id: SettingsSearchID.menuBarLightHeight, pane: .macMenuBar, title: "Mac 顶部灯带高度", subtitle: "统一调整各屏幕顶边的灯带高度，默认 24 pt", keywords: ["height", "light", "屏幕顶部", "贴顶", "厚度"]),
            SettingsSearchEntry(id: SettingsSearchID.menuBarLightFullScreen, pane: .macMenuBar, title: "全屏时隐藏灯带", subtitle: "只在全屏应用所在屏幕上隐藏 Mac 顶部灯带", keywords: ["fullscreen", "full screen", "演示", "视频"]),
            SettingsSearchEntry(id: SettingsSearchID.menuBarLightDisplays, pane: .macMenuBar, title: "Mac 顶部灯带显示屏幕", subtitle: "选择「跟随主屏幕」「所有屏幕」或「指定屏幕」，在选中屏幕试灯", keywords: ["mac", "menubar", "display", "screen", "monitor", "multi", "primary", "屏幕试灯", "试灯", "多屏", "多显示器", "显示器", "屏幕", "主显示器", "副屏", "外接", "断开", "未连接", "离线", "重连", "主屏幕临时接替", "手动取消", "移除", "灯光工作室"]),
            SettingsSearchEntry(id: SettingsSearchID.menuBarLightRules, pane: .macMenuBar, title: "Mac 顶部灯带状态优先级", subtitle: "调整各状态的优先级、颜色和动效，在窗口内预览灯效", keywords: ["mac", "menubar", "priority", "color", "rule", "顶部灯带", "优先级", "颜色", "动效", "闪烁", "呼吸", "窗口预览", "异常", "等待输入", "待验收", "工作中", "灯光工作室"]),
            SettingsSearchEntry(id: SettingsSearchID.menuBarLightTransition, pane: .macMenuBar, title: "Mac 顶部灯带颜色过渡", subtitle: "调整屏幕顶部灯带切换颜色时的渐变时长", keywords: ["mac", "menubar", "transition", "fade", "过渡", "渐变", "时长", "灯光工作室"]),

            // Harnesses (Integration Health & Onboarding + T3 Host Integration)
            SettingsSearchEntry(id: SettingsSearchID.harnessOnboarding, pane: .harnesses, title: "接入 Agent", subtitle: "检查接入状态，配置或移除只读插件", keywords: ["harness", "hook", "extension", "setup", "uninstall", "backup", "agent-monitor", "接入", "健康", "备份", "卸载", "预览", "插件"] + catalog.definitions.flatMap { [$0.id.rawValue, $0.displayName, catalog.shortLabel(for: $0.id)] }),
            SettingsSearchEntry(id: SettingsSearchID.t3HostIntegration, pane: .harnesses, title: "T3 集成", subtitle: "在 T3 中打开会话、发送指令或新建会话", keywords: ["t3", "t3code", "host", "deep link", "sqlite", "action", "宿主", "集成", "开关", "自动探测", "cli", "自动检测"]),

            // Workspaces, Anchors & Hotkeys
            SettingsSearchEntry(id: SettingsSearchID.watchAllT3, pane: .workspaces, title: "自动发现 T3 工作区", subtitle: "显示本机 T3 的所有工作区", keywords: ["t3", "project", "auto", "discover", "workspace", "自动发现", "项目", "目录", "工程", "监听"], requiresT3: true),
            SettingsSearchEntry(id: SettingsSearchID.manualProjects, pane: .workspaces, title: "本地工作区", subtitle: "添加或移除文件夹", keywords: ["folder", "path", "add", "remove", "文件夹", "路径", "添加", "项目", "目录", "手动"]),
            SettingsSearchEntry(id: SettingsSearchID.anchors, pane: .workspaces, title: "快捷入口", subtitle: "用快捷键打开工作区或常用会话", keywords: ["anchor", "workspace", "session", "pin", "f13", "f20", "t3 app", "codex app", "锚点", "工作区", "钉住", "新建", "空间锚点", "固定", "按键灯", "97"]),
            SettingsSearchEntry(id: SettingsSearchID.globalHotkeys, pane: .workspaces, title: "全局快捷键", subtitle: "打开控制台或下一条待处理会话", keywords: ["hotkey", "shortcut", "global", "f13", "f14", "f15", "f16", "f17", "f18", "f19", "f20", "f21", "f22", "f23", "f24", "attention", "quick switcher", "快捷键", "热键", "录制", "待处理", "速切", "attention queue", "anchor", "组合键", "单键"]),
            SettingsSearchEntry(id: SettingsSearchID.quickSwitcher, pane: .workspaces, title: "搜索会话", subtitle: "用快捷键打开搜索，按回车跳转", keywords: ["quick", "switcher", "panel", "search", "jump", "速切", "浮窗", "检索", "跳转", "速切浮窗", "quick switcher"]),
            SettingsSearchEntry(id: SettingsSearchID.t3SidebarHotkeys, pane: .workspaces, title: "T3 侧边栏导航", subtitle: "用快捷键切换 T3 侧边栏会话", keywords: ["t3", "cmd", "1", "9", "sidebar", "T3快捷键", "侧边栏快捷键", "转发", "快切"], requiresT3: true),

            SettingsSearchEntry(id: SettingsSearchID.quickCommands, pane: .commands, title: "快捷命令", subtitle: "编辑名称和正文，恢复默认命令", keywords: ["command", "prompt", "预设消息", "编辑命令", "指令"] + commandLabels),
            SettingsSearchEntry(id: SettingsSearchID.commandHotkeys, pane: .commands, title: "录制命令快捷键", subtitle: "在 C1–C7 卡片上录制、更换或解除按键", keywords: ["command", "hotkey", "shortcut", "host action", "命令录制", "快捷命令快捷键", "录制快捷键", "录制快捷命令", "T3 命令", "绑定", "冲突"] + commandLabels),

            // Profiles
            SettingsSearchEntry(id: SettingsSearchID.profilesSave, pane: .profiles, title: "配置方案", subtitle: "保存或切换命令、配色和灯效", keywords: ["profile", "preset", "snapshot", "backup", "配置档", "快照", "方案", "光幕", "应用"]),

            // Permissions
            SettingsSearchEntry(id: SettingsSearchID.permAccessibility, pane: .permissions, title: "辅助功能", subtitle: "使用快捷键切换 T3 侧边栏会话时需要", keywords: ["accessibility", "ax", "privacy", "辅助功能", "权限", "快切", "⌘1"]),
            SettingsSearchEntry(id: SettingsSearchID.permNotifications, pane: .permissions, title: "通知权限", subtitle: "允许 AgentDeck 发送系统通知", keywords: ["notification", "permission", "通知权限", "系统通知", "横幅"]),
            SettingsSearchEntry(id: SettingsSearchID.permTccReset, pane: .permissions, title: "签名与授权排查", subtitle: "重置辅助功能授权或重启应用", keywords: ["tcc", "tccutil", "sign", "codesign", "relaunch", "finder", "清理", "签名", "重启", "访达", "缓存", "旧授权"])
        ]
    }

    public static func search(_ query: String, includeT3: Bool = true, catalog: HarnessCatalog = .bundledDefault) -> [SettingsSearchEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let matches = entries(catalog: catalog).filter { entry in
            (includeT3 || !entry.requiresT3) && entry.matches(trimmed)
        }
        let tokens = trimmed.uppercased().split(whereSeparator: \.isWhitespace)
        guard let index = commandLabels.firstIndex(where: { tokens.contains(Substring($0)) }) else { return matches }
        return matches.map { entry in
            guard entry.pane == .commands else { return entry }
            return SettingsSearchEntry(
                id: SettingsSearchID.command(entry.id, number: index + 1), pane: entry.pane,
                title: "\(entry.title) \(commandLabels[index])", subtitle: entry.subtitle, keywords: entry.keywords
            )
        }
    }
}

@MainActor
final class SettingsNavigationState: ObservableObject {
    @Published private(set) var selectedPane: SettingsPane = .general
    @Published var searchQuery: String = ""
    @Published var highlightedEntryID: String?
    @Published private(set) var scrollRequestID = 0
    @Published var isSearchFocused: Bool = false
    @Published var focusSearchTrigger: Int = 0
    @Published var blurSearchTrigger: Int = 0
    @Published var inlineNotice: String?
    private var highlightTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

    func navigate(to pane: SettingsPane, highlight entryID: String? = nil) {
        searchQuery = ""
        select(pane, highlight: entryID)
    }

    func activate(_ entry: SettingsSearchEntry) {
        select(entry.pane, highlight: entry.id)
    }

    private func select(_ pane: SettingsPane, highlight entryID: String?) {
        clearSearchFocus()
        selectedPane = pane
        highlightTask?.cancel()
        highlightTask = nil
        if let entryID {
            highlightedEntryID = entryID
            scrollRequestID &+= 1
            highlightTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2.0))
                guard !Task.isCancelled, let self, self.highlightedEntryID == entryID else { return }
                self.highlightedEntryID = nil
            }
        } else {
            highlightedEntryID = nil
        }
    }

    func requestSearchFocus() {
        focusSearchTrigger &+= 1
    }

    func clearSearchFocus() {
        if isSearchFocused {
            isSearchFocused = false
        }
        blurSearchTrigger &+= 1
    }

    func showNotice(_ text: String) {
        noticeTask?.cancel()
        inlineNotice = text
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled, let self, self.inlineNotice == text else { return }
            self.inlineNotice = nil
        }
    }
}

@MainActor
final class LaunchAtLoginManager: ObservableObject {
    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var requiresApproval: Bool = false
    @Published private var registrationError: String?
    var statusNote: String? {
        registrationError ?? (requiresApproval ? "请在「系统设置 → 通用 → 登录项」中允许 AgentDeck。" : nil)
    }

    private let statusProvider: () -> SMAppService.Status
    private let mutationEnabled: Bool

    init(
        statusProvider: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
        mutationEnabled: Bool = true
    ) {
        self.statusProvider = statusProvider
        self.mutationEnabled = mutationEnabled
    }

    func refresh() {
        guard mutationEnabled else {
            if isEnabled { isEnabled = false }
            if requiresApproval { requiresApproval = false }
            return
        }
        let status = statusProvider()
        let nextEnabled: Bool
        let nextRequiresApproval: Bool
        switch status {
        case .enabled:
            nextEnabled = true
            nextRequiresApproval = false
        case .requiresApproval:
            nextEnabled = true
            nextRequiresApproval = true
        default:
            nextEnabled = false
            nextRequiresApproval = false
        }
        if isEnabled != nextEnabled || requiresApproval != nextRequiresApproval { registrationError = nil }
        if isEnabled != nextEnabled {
            isEnabled = nextEnabled
        }
        if requiresApproval != nextRequiresApproval {
            requiresApproval = nextRequiresApproval
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard mutationEnabled else {
            isEnabled = false
            requiresApproval = false
            registrationError = "独立配置模式已禁用登录项修改。"
            return
        }
        registrationError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refresh()
        } catch {
            refresh()
            registrationError = "未能修改登录项：\(error.localizedDescription)（请确认 AgentDeck.app 位于「应用程序」目录后重试）"
        }
    }

    func openLoginItemsSettings() {
        guard mutationEnabled else { return }
        SMAppService.openSystemSettingsLoginItems()
    }
}

extension LaunchAtLoginManager: OnboardingLoginManaging {}

@MainActor
package final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let store: DeckStore
    private let permissions: DeckPermissionsMonitor
    private let hotkeyCenter: HotkeyCenter
    let navigation: SettingsNavigationState
    private let loginManager: LaunchAtLoginManager
    private let harnessOnboarding: HarnessOnboardingController
    private let updater: AppUpdater
    private let visibility = DeckWindowVisibility(isVisible: false)
    private let screenInventory: ScreenInventoryMonitor
    private let onOpenQuickSwitcher: () -> Void
    private var appDidBecomeActiveCancellable: AnyCancellable?
    private let frameAutosaveName: String
    private let userDefaults: UserDefaults
    private let presentWindow: (NSWindow) -> Void
    private var window: NSWindow?
    package var onVisibilityChanged: ((Bool) -> Void)?

    var currentPane: SettingsPane { navigation.selectedPane }
    var settingsWindow: NSWindow? { window }

    package convenience init(
        store: DeckStore,
        permissions: DeckPermissionsMonitor,
        hotkeyCenter: HotkeyCenter,
        harnessOnboarding: HarnessOnboardingController,
        updater: AppUpdater,
        screenInventory: ScreenInventoryMonitor,
        userDefaults: UserDefaults = .standard,
        frameAutosaveName: String = "AgentDeckSettingsWindow",
        loginItemMutationEnabled: Bool = true,
        onOpenQuickSwitcher: @escaping () -> Void = {}
    ) {
        self.init(
            store: store,
            permissions: permissions,
            hotkeyCenter: hotkeyCenter,
            harnessOnboarding: harnessOnboarding,
            updater: updater,
            screenInventory: screenInventory,
            navigation: SettingsNavigationState(),
            loginManager: LaunchAtLoginManager(mutationEnabled: loginItemMutationEnabled),
            notificationCenter: .default,
            frameAutosaveName: frameAutosaveName,
            userDefaults: userDefaults,
            onOpenQuickSwitcher: onOpenQuickSwitcher
        )
    }

    init(
        store: DeckStore,
        permissions: DeckPermissionsMonitor,
        hotkeyCenter: HotkeyCenter,
        harnessOnboarding: HarnessOnboardingController,
        updater: AppUpdater,
        screenInventory: ScreenInventoryMonitor,
        navigation: SettingsNavigationState = SettingsNavigationState(),
        loginManager: LaunchAtLoginManager,
        notificationCenter: NotificationCenter = .default,
        frameAutosaveName: String = "AgentDeckSettingsWindow",
        userDefaults: UserDefaults = .standard,
        onOpenQuickSwitcher: @escaping () -> Void = {},
        presentWindow: ((NSWindow) -> Void)? = nil
    ) {
        self.store = store
        self.permissions = permissions
        self.hotkeyCenter = hotkeyCenter
        self.harnessOnboarding = harnessOnboarding
        self.updater = updater
        self.screenInventory = screenInventory
        self.navigation = navigation
        self.loginManager = loginManager
        self.frameAutosaveName = frameAutosaveName
        self.userDefaults = userDefaults
        self.onOpenQuickSwitcher = onOpenQuickSwitcher
        self.presentWindow = presentWindow ?? { window in
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        super.init()
        appDidBecomeActiveCancellable = notificationCenter
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.handleApplicationDidBecomeActive()
            }
    }

    private func handleApplicationDidBecomeActive() {
        guard let window, window.isVisible, !window.isMiniaturized else { return }
        loginManager.refresh()
    }

    package var isVisible: Bool { visibility.isVisible }

    package func bindLoginManager(to coordinator: OnboardingCoordinator) {
        coordinator.bindLoginManager(loginManager)
    }

    package func open(pane: SettingsPane? = nil, highlight entryID: String? = nil) {
        if let pane {
            navigation.navigate(to: pane, highlight: entryID)
        } else {
            navigation.clearSearchFocus()
        }
        ensureWindow()
        permissions.refresh()
        loginManager.refresh()
        Task { await harnessOnboarding.refresh() }
        if let window {
            presentWindow(window)
        }
        syncVisibility()
    }

    package func close() {
        window?.close()
    }

    func ensureWindow() {
        guard window == nil else { return }
        let rootView = SettingsWindowView(
            store: store,
            permissions: permissions,
            hotkeyCenter: hotkeyCenter,
            navigation: navigation,
            loginManager: loginManager,
            harnessOnboarding: harnessOnboarding,
            updater: updater,
            visibility: visibility,
            screenInventory: screenInventory,
            openQuickSwitcher: { [weak self] in self?.onOpenQuickSwitcher() }
        )
        // The sidebar leaves space for the window buttons. Keep the title bar inside
        // the SwiftUI layout so its height isn't added to the 560 pt minimum.
        let hosting = NSHostingController(rootView: rootView.defaultAppStorage(userDefaults))
        hosting.safeAreaRegions = []
        let win = NSWindow(contentViewController: hosting)
        win.delegate = self
        win.title = "AgentDeck 设置"
        win.setAccessibilityIdentifier(DeckAccessibilityID.settingsWindow)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.titlebarSeparatorStyle = .none
        win.standardWindowButton(.zoomButton)?.isEnabled = false
        win.standardWindowButton(.miniaturizeButton)?.isEnabled = false
        win.setContentSize(NSSize(width: 960, height: 720))
        win.minSize = NSSize(width: 740, height: 560)
        win.maxSize = NSSize(width: 1120, height: 880)
        win.isReleasedWhenClosed = false
        if !frameAutosaveName.isEmpty {
            win.setFrameAutosaveName(frameAutosaveName)
        }
        if win.frame.origin == .zero {
            win.center()
        }
        window = win
    }

    private func syncVisibility() {
        let wasVisible = visibility.isVisible
        guard let window else {
            visibility.update(false)
            if wasVisible { onVisibilityChanged?(false) }
            return
        }
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible) && !NSApp.isHidden
        visibility.update(visible)
        if visible != wasVisible {
            onVisibilityChanged?(visible)
        }
    }

    package func windowDidChangeOcclusionState(_ notification: Notification) { syncVisibility() }
    private func releaseKeyboard() {
        hotkeyCenter.handleWindowShortcut = nil
        hotkeyCenter.endRecording()
    }

    package func windowWillClose(_ notification: Notification) {
        releaseKeyboard()
        navigation.clearSearchFocus()
        let wasVisible = visibility.isVisible
        visibility.update(false)
        if wasVisible { onVisibilityChanged?(false) }
    }
    package func windowDidMiniaturize(_ notification: Notification) {
        releaseKeyboard()
        navigation.clearSearchFocus()
        let wasVisible = visibility.isVisible
        visibility.update(false)
        if wasVisible { onVisibilityChanged?(false) }
    }
    package func windowDidDeminiaturize(_ notification: Notification) { syncVisibility() }
    package func windowDidResignKey(_ notification: Notification) {
        releaseKeyboard()
    }

    package func windowDidBecomeKey(_ notification: Notification) {
        hotkeyCenter.handleWindowShortcut = { [weak navigation] shortcut in
            guard let navigation, let action = SettingsWindowShortcut(
                keyCode: shortcut.keyCode, modifiers: shortcut.modifiers
            ) else { return false }
            switch action {
            case .search: navigation.requestSearchFocus()
            case .pane(let pane): navigation.navigate(to: pane)
            }
            return true
        }
        loginManager.refresh()
        syncVisibility()
    }
}
