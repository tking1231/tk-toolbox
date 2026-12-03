import Cocoa
import ApplicationServices

final class DockClickManager {
    private static let weChatSubAppBundleIDs: Set<String> = [
        "com.tencent.flue.WeChatAppEx",
        "com.tencent.flue.WeApp"
    ]

    private struct DockIconContext {
        let dockItem: AXUIElement
        let dockSlot: Int
        let sameURLDockItemCount: Int
        let itemURL: URL?
        let matchedApps: [NSRunningApplication]
    }

    private enum ClickIntent {
        case hideApp(app: NSRunningApplication, delay: TimeInterval, shouldSwallow: Bool)
        case focusSlot(hostApp: NSRunningApplication, targetWindows: [AXUIElement])
        case ensureUnhide(app: NSRunningApplication)
        case resolveMultiProcess(
            matchedApps: [NSRunningApplication],
            prevFrontApp: NSRunningApplication?,
            prevFrontWasInGroup: Bool,
            prevFrontWasFullScreen: Bool,
            prevFrontOnScreen: Bool
        )
        case ignore
    }

    private struct PendingClick {
        let mouseDownLocation: CGPoint
        let mouseDownTime: CFAbsoluteTime
        let shouldSwallowEvent: Bool
        let intent: ClickIntent
    }

    private(set) var isRunning = false

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var cachedDockPid: pid_t = 0
    private var cachedDockElement: AXUIElement?
    private var pendingClick: PendingClick?
    private var swallowNextMouseUp = false
    private var swallowStartTime: CFAbsoluteTime = 0
    private var lastActionTime: CFAbsoluteTime = 0
    private var lastActionKey: String = ""

    deinit {
        stop()
    }

    @discardableResult
    func start() -> Bool {
        if isRunning, let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }

        guard AXIsProcessTrusted() else {
            return false
        }

        let mask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, userInfo in
                guard let userInfo else {
                    return Unmanaged.passUnretained(event)
                }
                let manager = Unmanaged<DockClickManager>.fromOpaque(userInfo).takeUnretainedValue()
                return manager.handleEvent(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            NSLog("[DockToggle] 创建 CGEventTap 失败")
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            NSLog("[DockToggle] 创建 RunLoopSource 失败")
            return false
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        self.isRunning = true
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        pendingClick = nil
        swallowNextMouseUp = false
        isRunning = false
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            swallowNextMouseUp = false
            pendingClick = nil
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .leftMouseDown:
            swallowNextMouseUp = false
            handleLeftMouseDown(event: event)
            if pendingClick?.shouldSwallowEvent == true {
                swallowNextMouseUp = true
                swallowStartTime = CFAbsoluteTimeGetCurrent()
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseUp:
            let shouldSwallow = swallowNextMouseUp && (CFAbsoluteTimeGetCurrent() - swallowStartTime < 2.0)
            swallowNextMouseUp = false
            handleLeftMouseUp(event: event)
            return shouldSwallow ? nil : Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleLeftMouseDown(event: CGEvent) {
        pendingClick = nil

        let modifierFlags: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        guard event.flags.intersection(modifierFlags).isEmpty else {
            return
        }

        let location = event.location
        guard isPointNearScreenEdge(quartzPoint: location) else {
            return
        }

        guard let dockElement = currentDockElement(),
              let dockItem = findApplicationDockItem(at: location, in: dockElement),
              isDockItemRunning(dockItem),
              let context = buildDockIconContext(for: dockItem),
              !context.matchedApps.isEmpty else {
            return
        }

        let intent = determineIntent(for: context)
        let shouldSwallow: Bool
        switch intent {
        case .hideApp(_, _, let swallow):
            shouldSwallow = swallow
        case .focusSlot:
            shouldSwallow = true
        case .ensureUnhide, .resolveMultiProcess:
            shouldSwallow = false
        case .ignore:
            return
        }

        pendingClick = PendingClick(
            mouseDownLocation: location,
            mouseDownTime: CFAbsoluteTimeGetCurrent(),
            shouldSwallowEvent: shouldSwallow,
            intent: intent
        )
    }

    private func handleLeftMouseUp(event: CGEvent) {
        guard let click = pendingClick else {
            return
        }
        pendingClick = nil

        let upLocation = event.location
        let distance = hypot(upLocation.x - click.mouseDownLocation.x, upLocation.y - click.mouseDownLocation.y)
        let duration = CFAbsoluteTimeGetCurrent() - click.mouseDownTime

        // 排除拖拽排序图标或长按呼出 Dock 菜单
        guard distance <= 10.0, duration <= 0.45 else {
            return
        }

        let debounceKey = intentDebounceKey(click.intent)
        let now = CFAbsoluteTimeGetCurrent()
        if debounceKey == lastActionKey && now - lastActionTime < 0.08 {
            return
        }
        lastActionKey = debounceKey
        lastActionTime = now

        switch click.intent {
        case .hideApp(let app, let delay, _):
            if delay <= 0 {
                if !app.isTerminated && !app.isHidden {
                    app.hide()
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    if !app.isTerminated && !app.isHidden {
                        app.hide()
                    }
                }
            }

        case .focusSlot(let hostApp, let targetWindows):
            performFocusSlot(hostApp: hostApp, targetWindows: targetWindows)

        case .ensureUnhide(let app):
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                if !app.isTerminated && app.isHidden {
                    app.unhide()
                    app.activate(options: [])
                }
            }

        case .resolveMultiProcess(
            let matchedApps,
            let prevFrontApp,
            let prevFrontWasInGroup,
            let prevFrontWasFullScreen,
            let prevFrontOnScreen
        ):
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                self.performResolveMultiProcess(
                    matchedApps: matchedApps,
                    prevFrontApp: prevFrontApp,
                    prevFrontWasInGroup: prevFrontWasInGroup,
                    prevFrontWasFullScreen: prevFrontWasFullScreen,
                    prevFrontOnScreen: prevFrontOnScreen
                )
            }

        case .ignore:
            break
        }
    }

    private func intentDebounceKey(_ intent: ClickIntent) -> String {
        switch intent {
        case .hideApp(let app, _, _):
            return "pid:\(app.processIdentifier)"
        case .focusSlot(let app, _):
            return "focus:\(app.processIdentifier)"
        case .ensureUnhide(let app):
            return "unhide:\(app.processIdentifier)"
        case .resolveMultiProcess(let apps, _, _, _, _):
            let pids = apps.map { "\($0.processIdentifier)" }.sorted().joined(separator: ",")
            return "multi:\(pids)"
        case .ignore:
            return "ignore"
        }
    }

    // MARK: - 坐标粗筛与 Dock 上下文识别

    private func isPointNearScreenEdge(quartzPoint: CGPoint) -> Bool {
        let screens = NSScreen.screens
        guard let primaryMaxY = screens.first?.frame.maxY else {
            return true
        }

        let cocoaPoint = CGPoint(x: quartzPoint.x, y: primaryMaxY - quartzPoint.y)
        let edgeThreshold: CGFloat = 220.0

        for screen in screens {
            let frame = screen.frame
            guard frame.insetBy(dx: -4, dy: -4).contains(cocoaPoint) else {
                continue
            }
            let distLeft = cocoaPoint.x - frame.minX
            let distRight = frame.maxX - cocoaPoint.x
            let distBottom = cocoaPoint.y - frame.minY
            if min(distLeft, min(distRight, distBottom)) <= edgeThreshold {
                return true
            }
        }
        return false
    }

    private func currentDockElement() -> AXUIElement? {
        guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return nil
        }
        let pid = dockApp.processIdentifier
        if pid != cachedDockPid || cachedDockElement == nil {
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.12)
            cachedDockPid = pid
            cachedDockElement = element
        }
        return cachedDockElement
    }

    private func findApplicationDockItem(at point: CGPoint, in dockElement: AXUIElement) -> AXUIElement? {
        var hitRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(dockElement, Float(point.x), Float(point.y), &hitRef)
        guard err == .success, var current = hitRef else {
            return nil
        }

        for _ in 0..<3 {
            if axStringAttribute(current, attribute: kAXSubroleAttribute) == "AXApplicationDockItem" {
                return current
            }
            guard let parent: AXUIElement = axElementAttribute(current, attribute: kAXParentAttribute) else {
                break
            }
            current = parent
        }
        return nil
    }

    private func isDockItemRunning(_ dockItem: AXUIElement) -> Bool {
        axBoolAttribute(dockItem, attribute: "AXIsApplicationRunning") == true
    }

    private func buildDockIconContext(for dockItem: AXUIElement) -> DockIconContext? {
        let itemURL = normalizedDockItemURL(dockItem)
        let itemTitle = axStringAttribute(dockItem, attribute: kAXTitleAttribute)
        let matchedApps = resolveRunningApplications(itemURL: itemURL, title: itemTitle)
        guard !matchedApps.isEmpty else {
            return nil
        }

        var dockSlot = 0
        var sameURLCount = 1

        if let parent: AXUIElement = axElementAttribute(dockItem, attribute: kAXParentAttribute) {
            let siblings = axElementArrayAttribute(parent, attribute: kAXChildrenAttribute)
            let targetPos = axPointAttribute(dockItem, attribute: kAXPositionAttribute)

            let sameGroupItems = siblings.filter { sibling in
                guard axStringAttribute(sibling, attribute: kAXSubroleAttribute) == "AXApplicationDockItem",
                      isDockItemRunning(sibling) else {
                    return false
                }
                if let itemURL {
                    return normalizedDockItemURL(sibling) == itemURL
                }
                if let itemTitle {
                    return axStringAttribute(sibling, attribute: kAXTitleAttribute) == itemTitle
                }
                return false
            }

            if !sameGroupItems.isEmpty {
                sameURLCount = sameGroupItems.count
                if let exactIdx = sameGroupItems.firstIndex(where: { CFEqual($0, dockItem) }) {
                    dockSlot = exactIdx
                } else if let targetPos,
                          let posIdx = sameGroupItems.firstIndex(where: { sibling in
                              guard let sibPos = axPointAttribute(sibling, attribute: kAXPositionAttribute) else {
                                  return false
                              }
                              return hypot(sibPos.x - targetPos.x, sibPos.y - targetPos.y) < 2.0
                          }) {
                    dockSlot = posIdx
                }
            }
        }

        return DockIconContext(
            dockItem: dockItem,
            dockSlot: dockSlot,
            sameURLDockItemCount: sameURLCount,
            itemURL: itemURL,
            matchedApps: matchedApps
        )
    }

    private func normalizedDockItemURL(_ dockItem: AXUIElement) -> URL? {
        axURLAttribute(dockItem, attribute: kAXURLAttribute)?
            .resolvingSymlinksInPath()
            .standardizedFileURL
    }

    private func resolveRunningApplications(itemURL: URL?, title: String?) -> [NSRunningApplication] {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let candidates = NSWorkspace.shared.runningApplications.filter { app in
            !app.isTerminated &&
            app.processIdentifier != selfPid &&
            app.bundleIdentifier != "com.apple.dock"
        }

        if let itemURL {
            let byURL = candidates.filter {
                $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == itemURL
            }
            if !byURL.isEmpty {
                return byURL
            }

            if let bundleID = Bundle(url: itemURL)?.bundleIdentifier {
                let byBundleID = candidates.filter { $0.bundleIdentifier == bundleID }
                if !byBundleID.isEmpty {
                    return byBundleID
                }
            }
        }

        if let title, !title.isEmpty {
            if title == "Finder" || title == "访达" {
                let finders = candidates.filter { $0.bundleIdentifier == "com.apple.finder" }
                if !finders.isEmpty {
                    return finders
                }
            }

            let regularMatches = candidates.filter {
                $0.localizedName == title && $0.activationPolicy == .regular
            }
            if !regularMatches.isEmpty {
                return regularMatches
            }

            return candidates.filter { $0.localizedName == title }
        }

        return []
    }

    // MARK: - 3 条点击意图判定路径（统一 Cmd + H 隐藏）

    private func determineIntent(for context: DockIconContext) -> ClickIntent {
        // 先检测微信跨子 App 共享宿主（WeChat.app + 空壳 WeChatAppEx.app / WeApp.app）
        if let weChatSlot = resolveWeChatSharedHost(for: context) {
            return determineSharedHostSlotIntent(
                dockSlot: weChatSlot.dockSlot,
                hostApp: weChatSlot.hostApp,
                matchedPids: weChatSlot.matchedPids,
                allHostWindows: weChatSlot.allHostWindows
            )
        }

        let apps = context.matchedApps
        let windowsByPid: [pid_t: [AXUIElement]] = Dictionary(
            uniqueKeysWithValues: apps.map { ($0.processIdentifier, standardWindows(of: $0)) }
        )
        let appsWithWindows = apps.filter { !(windowsByPid[$0.processIdentifier]?.isEmpty ?? true) }

        // 路径 B：空壳代理多图标共享单宿主进程（例如 企业微信本体 + 企微文档）
        let isSharedHostMultiIcon = context.sameURLDockItemCount >= 2 &&
            (appsWithWindows.count == 1 || (apps.count >= 2 && appsWithWindows.count < apps.count))

        if isSharedHostMultiIcon,
           let hostApp = appsWithWindows.max(by: {
               (windowsByPid[$0.processIdentifier]?.count ?? 0) < (windowsByPid[$1.processIdentifier]?.count ?? 0)
           }) {
            return determineSharedHostSlotIntent(
                dockSlot: context.dockSlot,
                hostApp: hostApp,
                matchedPids: Set(apps.map { $0.processIdentifier }),
                allHostWindows: windowsByPid[hostApp.processIdentifier] ?? []
            )
        }

        // 路径 C：同 URL 多独立进程（如双开软件或独立子进程）
        if apps.count >= 2 {
            return determineMultiProcessIntent(matchedApps: apps)
        }

        // 路径 A：普通单图标单进程
        guard let targetApp = apps.first else {
            return .ignore
        }
        return determineSingleProcessIntent(for: targetApp)
    }

    private func resolveWeChatSharedHost(
        for context: DockIconContext
    ) -> (hostApp: NSRunningApplication, dockSlot: Int, matchedPids: Set<pid_t>, allHostWindows: [AXUIElement])? {
        let allRunning = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        guard let wechatMainApp = allRunning.first(where: { $0.bundleIdentifier == "com.tencent.xinWeChat" }) else {
            return nil
        }

        let collectGroupPids = { () -> Set<pid_t> in
            var pids: Set<pid_t> = [wechatMainApp.processIdentifier]
            for app in allRunning where app.bundleIdentifier == "com.tencent.xinWeChat" || self.isWeChatSubApp(app) {
                pids.insert(app.processIdentifier)
            }
            return pids
        }

        // 情况 1：点的是右侧微信子图标（WeChatAppEx.app / WeApp.app）
        let clickedIsSubApp = context.matchedApps.contains(where: { isWeChatSubApp($0) }) ||
            (context.itemURL.map { isWeChatSubAppURL($0) } ?? false)
        if clickedIsSubApp {
            let subHasOwnStandardWindows = context.matchedApps.contains { !standardWindows(of: $0).isEmpty }
            guard !subHasOwnStandardWindows else {
                return nil
            }
            return (
                hostApp: wechatMainApp,
                dockSlot: 1,
                matchedPids: collectGroupPids(),
                allHostWindows: standardWindows(of: wechatMainApp)
            )
        }

        // 情况 2：点的是左侧微信本体图标（WeChat.app）
        let clickedIsWeChatMain = context.matchedApps.contains(where: { $0.bundleIdentifier == "com.tencent.xinWeChat" })
        guard clickedIsWeChatMain,
              let parent: AXUIElement = axElementAttribute(context.dockItem, attribute: kAXParentAttribute) else {
            return nil
        }

        let siblings = axElementArrayAttribute(parent, attribute: kAXChildrenAttribute)
        let hasEmptySubAppDockItem = siblings.contains { sibling in
            guard axStringAttribute(sibling, attribute: kAXSubroleAttribute) == "AXApplicationDockItem",
                  isDockItemRunning(sibling),
                  let url = normalizedDockItemURL(sibling),
                  isWeChatSubAppURL(url) else {
                return false
            }
            let subApps = resolveRunningApplications(itemURL: url, title: nil)
            return subApps.allSatisfy { standardWindows(of: $0).isEmpty }
        }
        guard hasEmptySubAppDockItem else {
            return nil
        }

        let allHostWins = standardWindows(of: wechatMainApp)
        guard allHostWins.count >= 2 else {
            return nil
        }

        return (
            hostApp: wechatMainApp,
            dockSlot: 0,
            matchedPids: collectGroupPids(),
            allHostWindows: allHostWins
        )
    }

    // 路径 A：普通单图标单进程
    private func determineSingleProcessIntent(for targetApp: NSRunningApplication) -> ClickIntent {
        let pid = targetApp.processIdentifier
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let isFrontmost = (frontPid == pid)

        guard isFrontmost,
              !targetApp.isHidden,
              hasOnScreenWindow(pid: pid),
              !isAppFocusedWindowFullScreen(app: targetApp) else {
            return .ignore
        }

        return .hideApp(app: targetApp, delay: 0.01, shouldSwallow: false)
    }

    // 路径 B：空壳代理多图标共享单宿主进程（企微本体 + 企微文档 / 微信本体 + 公众号文章）
    private func determineSharedHostSlotIntent(
        dockSlot: Int,
        hostApp: NSRunningApplication,
        matchedPids: Set<pid_t>,
        allHostWindows: [AXUIElement]
    ) -> ClickIntent {
        // 已隐藏时放行给系统原生恢复（微信右侧空壳子图标补充兜底 unhide）
        if hostApp.isHidden {
            if hostApp.bundleIdentifier == "com.tencent.xinWeChat" && dockSlot >= 1 {
                return .ensureUnhide(app: hostApp)
            }
            return .ignore
        }

        let slotAll = slotWindows(for: dockSlot, hostApp: hostApp, allWindows: allHostWindows)
        let slotVisible = visibleWindows(from: slotAll)
        guard !slotVisible.isEmpty else {
            return .ignore
        }

        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let frontInGroup = frontPid.map { matchedPids.contains($0) } ?? false
        let prevActiveWin = currentMainWindow(of: hostApp)

        // 分支 1：当前已在看这个槽位 -> 收起隐藏
        if frontInGroup,
           !isAppFocusedWindowFullScreen(app: hostApp),
           let prevActiveWin,
           slotVisible.contains(where: { CFEqual($0, prevActiveWin) }) {
            let isChildSlot = dockSlot >= 1
            return .hideApp(
                app: hostApp,
                delay: isChildSlot ? 0.0 : 0.02,
                shouldSwallow: isChildSlot
            )
        }

        // 分支 2：在 Chrome 等其他软件后面，或当前在看另一槽位 -> 与 AltTab 一致，仅单窗抽牌置前
        return .focusSlot(hostApp: hostApp, targetWindows: slotVisible)
    }

    private func performFocusSlot(hostApp: NSRunningApplication, targetWindows: [AXUIElement]) {
        guard !hostApp.isTerminated, !hostApp.isHidden, let mainWin = targetWindows.first else {
            return
        }

        let pid = hostApp.processIdentifier
        for window in targetWindows.dropFirst().reversed() {
            if !SingleWindowFocuser.focusSingleWindow(pid: pid, window: window) {
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            }
        }

        if SingleWindowFocuser.focusSingleWindow(pid: pid, window: mainWin) {
            return
        }

        // 动态加载失败时的极端降级回退
        for window in targetWindows.reversed() {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        hostApp.activate(options: [])
        AXUIElementPerformAction(mainWin, kAXRaiseAction as CFString)
    }

    // 路径 C：同 URL 多独立进程
    private func determineMultiProcessIntent(matchedApps: [NSRunningApplication]) -> ClickIntent {
        let prevFrontApp = NSWorkspace.shared.frontmostApplication
        let matchedPids = Set(matchedApps.map { $0.processIdentifier })
        let prevFrontWasInGroup = prevFrontApp.map { matchedPids.contains($0.processIdentifier) } ?? false

        var prevFrontWasFullScreen = false
        var prevFrontOnScreen = false

        if prevFrontWasInGroup, let frontApp = prevFrontApp {
            prevFrontWasFullScreen = isAppFocusedWindowFullScreen(app: frontApp)
            prevFrontOnScreen = hasOnScreenWindow(pid: frontApp.processIdentifier)
        }

        return .resolveMultiProcess(
            matchedApps: matchedApps,
            prevFrontApp: prevFrontApp,
            prevFrontWasInGroup: prevFrontWasInGroup,
            prevFrontWasFullScreen: prevFrontWasFullScreen,
            prevFrontOnScreen: prevFrontOnScreen
        )
    }

    private func performResolveMultiProcess(
        matchedApps: [NSRunningApplication],
        prevFrontApp: NSRunningApplication?,
        prevFrontWasInGroup: Bool,
        prevFrontWasFullScreen: Bool,
        prevFrontOnScreen: Bool
    ) {
        let afterFrontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let prevPid = prevFrontApp?.processIdentifier

        // Dock 把焦点切去了另一个独立进程，不隐藏原前台
        guard afterFrontPid == prevPid,
              prevFrontWasInGroup,
              let target = prevFrontApp,
              !target.isTerminated,
              !target.isHidden,
              prevFrontOnScreen,
              !prevFrontWasFullScreen else {
            return
        }

        target.hide()
    }

    // MARK: - 槽位与窗口识别

    private func slotWindows(
        for dockSlot: Int,
        hostApp: NSRunningApplication,
        allWindows: [AXUIElement]
    ) -> [AXUIElement] {
        if hostApp.bundleIdentifier == "com.tencent.WeWorkMac" {
            if dockSlot == 0 {
                return allWindows.filter { isWeComMainWindow($0) }
            } else {
                return allWindows.filter { !isWeComMainWindow($0) }
            }
        }

        if hostApp.bundleIdentifier == "com.tencent.xinWeChat" {
            if dockSlot == 0 {
                return allWindows.filter { isWeChatMainWindow($0) }
            } else {
                return allWindows.filter { !isWeChatMainWindow($0) }
            }
        }

        if let mainWin = currentMainWindow(of: hostApp) {
            return [mainWin]
        }
        return []
    }

    private func isWeComMainWindow(_ window: AXUIElement) -> Bool {
        if let title = axStringAttribute(window, attribute: kAXTitleAttribute),
           title == "企业微信" || title == "WeCom" {
            return true
        }
        let children = axElementArrayAttribute(window, attribute: kAXChildrenAttribute)
        return children.contains { axStringAttribute($0, attribute: kAXRoleAttribute) == "AXSplitGroup" }
    }

    private func isWeChatMainWindow(_ window: AXUIElement) -> Bool {
        if let title = axStringAttribute(window, attribute: kAXTitleAttribute) {
            return title == "微信" || title == "WeChat"
        }
        return false
    }

    private func isWeChatSubApp(_ app: NSRunningApplication) -> Bool {
        if let bid = app.bundleIdentifier, Self.weChatSubAppBundleIDs.contains(bid) {
            return true
        }
        if let path = app.bundleURL?.path, path.contains("/WeChat.app/Contents/") {
            return true
        }
        return false
    }

    private func isWeChatSubAppURL(_ url: URL) -> Bool {
        if url.path.contains("/WeChat.app/Contents/") {
            return true
        }
        if let bid = Bundle(url: url)?.bundleIdentifier, Self.weChatSubAppBundleIDs.contains(bid) {
            return true
        }
        return false
    }

    private func standardWindows(of app: NSRunningApplication) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        let rawWindows = axElementArrayAttribute(appElement, attribute: kAXWindowsAttribute)

        var stdWindows: [AXUIElement] = []
        var fallbackDialogs: [AXUIElement] = []

        for window in rawWindows {
            guard axStringAttribute(window, attribute: kAXRoleAttribute) == "AXWindow" else {
                continue
            }
            let subrole = axStringAttribute(window, attribute: kAXSubroleAttribute)
            if subrole == "AXStandardWindow" {
                stdWindows.append(window)
            } else if subrole == "AXDialog" {
                let title = (axStringAttribute(window, attribute: kAXTitleAttribute) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty,
                   let size = axSizeAttribute(window, attribute: kAXSizeAttribute),
                   size.width >= 200 && size.height >= 150 {
                    fallbackDialogs.append(window)
                }
            }
        }

        return stdWindows.isEmpty ? fallbackDialogs : stdWindows
    }

    private func visibleWindows(from windows: [AXUIElement]) -> [AXUIElement] {
        windows.filter { window in
            guard axBoolAttribute(window, attribute: kAXMinimizedAttribute) != true,
                  axBoolAttribute(window, attribute: "AXFullScreen") != true else {
                return false
            }
            if let size = axSizeAttribute(window, attribute: kAXSizeAttribute),
               size.width < 40 || size.height < 40 {
                return false
            }
            return true
        }
    }

    private func currentMainWindow(of app: NSRunningApplication) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.25)

        if let focusedWin: AXUIElement = axElementAttribute(appElement, attribute: kAXFocusedWindowAttribute),
           axBoolAttribute(focusedWin, attribute: kAXMinimizedAttribute) != true {
            return focusedWin
        }
        if let mainWin: AXUIElement = axElementAttribute(appElement, attribute: kAXMainWindowAttribute),
           axBoolAttribute(mainWin, attribute: kAXMinimizedAttribute) != true {
            return mainWin
        }
        return standardWindows(of: app).first {
            axBoolAttribute($0, attribute: kAXMinimizedAttribute) != true
        }
    }

    private func isAppFocusedWindowFullScreen(app: NSRunningApplication) -> Bool {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.2)
        if let focusedWin: AXUIElement = axElementAttribute(appElement, attribute: kAXFocusedWindowAttribute),
           axBoolAttribute(focusedWin, attribute: "AXFullScreen") == true {
            return true
        }
        return false
    }

    private func hasOnScreenWindow(pid: pid_t) -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        for info in windowList {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPid == pid else {
                continue
            }
            let layer = info[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else {
                continue
            }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 0.0
            guard alpha > 0.0 else {
                continue
            }
            if let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
               let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                if bounds.width >= 40 && bounds.height >= 40 {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - AX 属性读取工具

    private func axStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func axBoolAttribute(_ element: AXUIElement, attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        if let boolNum = value as? NSNumber {
            return boolNum.boolValue
        }
        return nil
    }

    private func axURLAttribute(_ element: AXUIElement, attribute: String) -> URL? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        if let url = value as? URL {
            return url
        }
        if let str = value as? String {
            return URL(string: str) ?? URL(fileURLWithPath: str)
        }
        return nil
    }

    private func axElementAttribute(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let ref = value,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(ref, to: AXUIElement.self)
    }

    private func axElementArrayAttribute(_ element: AXUIElement, attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let array = value as? [AXUIElement] else {
            return []
        }
        return array
    }

    private func axPointAttribute(_ element: AXUIElement, attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let ref = value,
              CFGetTypeID(ref) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeBitCast(ref, to: AXValue.self)
        var point = CGPoint.zero
        if AXValueGetValue(axVal, .cgPoint, &point) {
            return point
        }
        return nil
    }

    private func axSizeAttribute(_ element: AXUIElement, attribute: String) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let ref = value,
              CFGetTypeID(ref) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeBitCast(ref, to: AXValue.self)
        var size = CGSize.zero
        if AXValueGetValue(axVal, .cgSize, &size) {
            return size
        }
        return nil
    }
}

private enum SingleWindowFocuser {
    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> OSStatus
    private typealias SLPSSetFrontProcessWithOptionsFn = @convention(c) (UnsafeMutableRawPointer, CGWindowID, UInt32) -> CGError
    private typealias SLPSPostEventRecordToFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> CGError

    private struct ResolvedSymbols {
        let axGetWindow: AXUIElementGetWindowFn
        let getProcessForPID: GetProcessForPIDFn
        let setFrontProcessWithOptions: SLPSSetFrontProcessWithOptionsFn
        let postEventRecordTo: SLPSPostEventRecordToFn
    }

    private static let symbols: ResolvedSymbols? = {
        guard let axLib = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let skyLib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let pAXGetWindow = dlsym(axLib, "_AXUIElementGetWindow"),
              let pGetProcessForPID = dlsym(axLib, "GetProcessForPID"),
              let pSetFront = dlsym(skyLib, "_SLPSSetFrontProcessWithOptions"),
              let pPostEvent = dlsym(skyLib, "SLPSPostEventRecordTo") else {
            return nil
        }

        return ResolvedSymbols(
            axGetWindow: unsafeBitCast(pAXGetWindow, to: AXUIElementGetWindowFn.self),
            getProcessForPID: unsafeBitCast(pGetProcessForPID, to: GetProcessForPIDFn.self),
            setFrontProcessWithOptions: unsafeBitCast(pSetFront, to: SLPSSetFrontProcessWithOptionsFn.self),
            postEventRecordTo: unsafeBitCast(pPostEvent, to: SLPSPostEventRecordToFn.self)
        )
    }()

    @discardableResult
    static func focusSingleWindow(pid: pid_t, window: AXUIElement) -> Bool {
        guard let symbols else {
            return false
        }

        var windowID: CGWindowID = 0
        guard symbols.axGetWindow(window, &windowID) == .success, windowID != 0 else {
            return false
        }

        var psn: (UInt32, UInt32) = (0, 0)
        var bytes1 = [UInt8](repeating: 0, count: 0xf8)
        bytes1[0x04] = 0xf8
        bytes1[0x08] = 0x01
        bytes1[0x3a] = 0x10
        for i in 0x20..<0x30 {
            bytes1[i] = 0xff
        }
        withUnsafeBytes(of: windowID) { rawBuf in
            for i in 0..<min(4, rawBuf.count) {
                bytes1[0x3c + i] = rawBuf[i]
            }
        }

        var bytes2 = bytes1
        bytes2[0x08] = 0x02

        let ok = withUnsafeMutableBytes(of: &psn) { psnBuf -> Bool in
            guard let psnPtr = psnBuf.baseAddress,
                  symbols.getProcessForPID(pid, psnPtr) == 0 else {
                return false
            }

            // 0x200 = kCPSUserGenerated：仅置前指定窗口，不激活同进程其他窗口
            _ = symbols.setFrontProcessWithOptions(psnPtr, windowID, 0x200)
            _ = bytes1.withUnsafeMutableBufferPointer { buf in
                symbols.postEventRecordTo(psnPtr, buf.baseAddress!)
            }
            _ = bytes2.withUnsafeMutableBufferPointer { buf in
                symbols.postEventRecordTo(psnPtr, buf.baseAddress!)
            }
            return true
        }

        guard ok else {
            return false
        }

        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        return true
    }
}
