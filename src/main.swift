import AppKit
import CoreGraphics
import Foundation

// MARK: - 常量

let kOverridesRoot = "/Library/Displays/Contents/Resources/Overrides"
let kWindowServerDomain = "/Library/Preferences/com.apple.windowserver"

// MARK: - 私有 CGS API 桥
// macOS 的 WindowServer 模式表里其实带着 GPU 缩放的 HiDPI 模式，只是公开的
// CGDisplayCopyAllDisplayModes 不返回它们。这里通过 CoreGraphics 框架里的
// 私有符号直接枚举并按 modeNumber 切换，无需写配置文件、无需重启。

final class CGSBridge {
    static let shared = CGSBridge()
    typealias NumFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> Int32
    typealias DescFn = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutableRawPointer, Int32) -> Int32
    typealias ConfigFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Int32) -> Int32

    private var numFn: NumFn?
    private var descFn: DescFn?
    private(set) var configureFn: ConfigFn?

    private init() {
        let paths = ["/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
                     "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"]
        for p in paths {
            guard let h = dlopen(p, RTLD_LAZY) else { continue }
            if numFn == nil, let s = dlsym(h, "CGSGetNumberOfDisplayModes") {
                numFn = unsafeBitCast(s, to: NumFn.self)
            }
            if descFn == nil, let s = dlsym(h, "CGSGetDisplayModeDescriptionOfLength") {
                descFn = unsafeBitCast(s, to: DescFn.self)
            }
            if configureFn == nil, let s = dlsym(h, "CGSConfigureDisplayMode") {
                configureFn = unsafeBitCast(s, to: ConfigFn.self)
            }
        }
    }

    /// CGSDisplayModeDescription 的布局（212 字节，偏移量已在本机 macOS 27 上核对）：
    /// modeNumber@0, flags@4(bit 0x40000000 = 不可用), width@8, height@12,
    /// freq@190(UInt16), density@208(Float, 2.0 = HiDPI)
    struct RawMode {
        let modeNumber: UInt32
        let width: Int
        let height: Int
        let freq: Int
        let density: Float
        let usable: Bool
    }

    func rawModes(for did: CGDirectDisplayID) -> [RawMode] {
        guard let numFn = numFn, let descFn = descFn else { return [] }
        var count: Int32 = 0
        guard numFn(did, &count) == 0, count > 0 else { return [] }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: 212, alignment: 8)
        defer { buf.deallocate() }
        var out: [RawMode] = []
        for i in 0..<count {
            memset(buf, 0, 212)
            guard descFn(did, i, buf, 212) == 0 else { continue }
            let id = buf.load(fromByteOffset: 0, as: UInt32.self)
            let flags = buf.load(fromByteOffset: 4, as: UInt32.self)
            let w = Int(buf.load(fromByteOffset: 8, as: UInt32.self))
            let h = Int(buf.load(fromByteOffset: 12, as: UInt32.self))
            let f = Int(buf.load(fromByteOffset: 190, as: UInt16.self))
            let den = buf.load(fromByteOffset: 208, as: Float.self)
            out.append(RawMode(modeNumber: id, width: w, height: h, freq: f,
                               density: den, usable: (flags & 0x40000000) == 0))
        }
        return out
    }
}

// MARK: - 数据模型

struct DisplayInfo {
    let id: CGDirectDisplayID
    let name: String
    let isBuiltin: Bool
    let current: CurrentState?
    let nativeW: Int
    let nativeH: Int
    let vendor: UInt32
    let model: UInt32
}

struct CurrentState {
    let width: Int
    let height: Int
    let hz: Int
    let isHiDPI: Bool
}

struct ModeItem {
    let width: Int
    let height: Int
    let hz: Int
    let isHiDPI: Bool
    let cgsID: Int32?
    let cgMode: CGDisplayMode?

    func matches(_ s: CurrentState) -> Bool {
        return s.width == width && s.height == height && s.isHiDPI == isHiDPI && abs(s.hz - hz) <= 1
    }
}

final class ModeChoice: NSObject {
    let displayID: CGDirectDisplayID
    let item: ModeItem
    init(displayID: CGDirectDisplayID, item: ModeItem) {
        self.displayID = displayID
        self.item = item
    }
}

final class DisplayChoice: NSObject {
    let displayID: CGDirectDisplayID
    init(displayID: CGDirectDisplayID) { self.displayID = displayID }
}

// MARK: - 工具函数

func shq(_ s: String) -> String {
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func overrideDir(for d: DisplayInfo) -> String {
    return kOverridesRoot + "/DisplayVendorID-" + String(format: "%x", d.vendor)
}

func overrideFile(for d: DisplayInfo) -> String {
    return overrideDir(for: d) + "/DisplayProductID-" + String(format: "%x", d.model)
}

func overrideInstalled(for d: DisplayInfo) -> Bool {
    return FileManager.default.fileExists(atPath: overrideFile(for: d))
}

func currentState(_ did: CGDirectDisplayID) -> CurrentState? {
    guard let m = CGDisplayCopyDisplayMode(did) else { return nil }
    return CurrentState(width: Int(m.width), height: Int(m.height),
                        hz: Int(m.refreshRate.rounded()), isHiDPI: m.pixelWidth > m.width)
}

func allDisplays() -> [DisplayInfo] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &count)
    var result: [DisplayInfo] = []
    for id in ids.prefix(Int(count)) {
        let opts: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
        var name = "显示器"
        for s in NSScreen.screens {
            if let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               num.uint32Value == id {
                name = s.localizedName
                break
            }
        }
        var nw = 0, nh = 0
        for m in modes where m.pixelWidth == m.width {
            if m.pixelWidth > nw { nw = m.pixelWidth; nh = m.pixelHeight }
        }
        if nw == 0 {
            for m in modes where m.pixelWidth > nw { nw = m.pixelWidth; nh = m.pixelHeight }
        }
        if nw == 0, let c = CGDisplayCopyDisplayMode(id) { nw = c.pixelWidth; nh = c.pixelHeight }
        result.append(DisplayInfo(id: id, name: name, isBuiltin: CGDisplayIsBuiltin(id) != 0,
                                  current: currentState(id), nativeW: nw, nativeH: nh,
                                  vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id)))
    }
    return result.sorted { ($0.isBuiltin ? 0 : 1) < ($1.isBuiltin ? 0 : 1) }
}

/// 汇总公开 CG 模式 + CGS 私有模式表里隐藏的 HiDPI 模式；同一 (宽,高,是否 HiDPI) 只保留刷新率最高的一档。
func modesFor(_ d: DisplayInfo) -> [ModeItem] {
    var best: [String: ModeItem] = [:]
    func key(_ w: Int, _ h: Int, _ hi: Bool) -> String { "\(w)x\(h)-\(hi ? "hi" : "lo")" }
    let nativeAspect = Double(d.nativeW) / Double(max(1, d.nativeH))

    // 1) 公开 API 可见的模式
    let opts: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
    if let raw = CGDisplayCopyAllDisplayModes(d.id, opts) as? [CGDisplayMode] {
        for m in raw where m.isUsableForDesktopGUI() {
            let w = Int(m.width), h = Int(m.height)
            let hi = m.pixelWidth > w
            let hz = Int(m.refreshRate.rounded())
            if w < 1024 || h < 576 { continue }
            if nativeAspect > 0, abs(Double(w) / Double(h) - nativeAspect) / nativeAspect >= 0.02 { continue }
            let k = key(w, h, hi)
            if let old = best[k], old.hz >= hz { continue }
            best[k] = ModeItem(width: w, height: h, hz: hz, isHiDPI: hi, cgsID: nil, cgMode: m)
        }
    }

    // 2) CGS 私有模式表：补充 CG 隐藏的 GPU 缩放 HiDPI 档
    for r in CGSBridge.shared.rawModes(for: d.id) {
        guard r.usable, r.width >= 1024, r.height >= 576 else { continue }
        let a = Double(r.width) / Double(r.height)
        guard nativeAspect > 0, abs(a - nativeAspect) / nativeAspect < 0.02 else { continue }
        let hi = r.density >= 1.5
        let k = key(r.width, r.height, hi)
        if let old = best[k], old.hz >= r.freq { continue }
        best[k] = ModeItem(width: r.width, height: r.height, hz: r.freq, isHiDPI: hi,
                           cgsID: Int32(bitPattern: r.modeNumber), cgMode: nil)
    }

    return best.values.sorted { a, b in
        if a.isHiDPI != b.isHiDPI { return !a.isHiDPI }   // 1× 排前面
        if a.width != b.width { return a.width < b.width }
        return a.hz > b.hz
    }
}

/// 应用一个模式：CG 模式走公开 API；CGS 隐藏模式走私有 CGSConfigureDisplayMode
@discardableResult
func applyMode(_ item: ModeItem, did: CGDirectDisplayID, scope: CGConfigureOption) -> Bool {
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else { return false }
    if let cg = item.cgMode {
        guard CGConfigureDisplayWithDisplayMode(c, did, cg, nil) == .success else {
            CGCancelDisplayConfiguration(c)
            return false
        }
    } else if let cid = item.cgsID, let fn = CGSBridge.shared.configureFn {
        guard fn(c, did, cid) == 0 else {
            CGCancelDisplayConfiguration(c)
            return false
        }
    } else {
        CGCancelDisplayConfiguration(c)
        return false
    }
    return CGCompleteDisplayConfiguration(c, scope) == .success
}

// MARK: - 管理员命令（仅用于清理旧版配置文件）

func runAsAdmin(_ shellCommand: String) -> (ok: Bool, message: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "on run argv", "-e", "do shell script (item 1 of argv) with administrator privileges", "-e", "end run", shellCommand]
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do { try p.run() } catch { return (false, error.localizedDescription) }
    p.waitUntilExit()
    let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    if p.terminationStatus == 0 { return (true, out.trimmingCharacters(in: .whitespacesAndNewlines)) }
    let msg = err.isEmpty ? out : err
    return (false, msg.trimmingCharacters(in: .whitespacesAndNewlines))
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            if let img = NSImage(systemSymbolName: "display.2", accessibilityDescription: "HiDPI 助手") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "HD"
            }
            btn.toolTip = "HiDPI 助手"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        restoreSavedModesIfNeeded()
    }

    @objc func didWake() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.restoreSavedModesIfNeeded()
        }
    }

    /// 睡醒后 macOS 有时会把外接屏切回默认模式：若用户之前保存过选择，这里自动恢复
    func restoreSavedModesIfNeeded() {
        for d in allDisplays() where !d.isBuiltin {
            let k = "savedMode-\(d.vendor)-\(d.model)"
            guard let dict = UserDefaults.standard.dictionary(forKey: k),
                  let w = dict["w"] as? Int, let h = dict["h"] as? Int,
                  let hz = dict["hz"] as? Int, let hi = dict["hi"] as? Bool,
                  let cur = d.current else { continue }
            if cur.width == w && cur.height == h && cur.isHiDPI == hi && abs(cur.hz - hz) <= 1 { continue }
            if let item = modesFor(d).first(where: { $0.width == w && $0.height == h && $0.isHiDPI == hi && abs($0.hz - hz) <= 1 }) {
                if applyMode(item, did: d.id, scope: .forSession) {
                    statusItem.menu?.update()
                }
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let displays = allDisplays()

        let title = NSMenuItem(title: "HiDPI 助手", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())

        for d in displays {
            if d.isBuiltin {
                let desc: String
                if let c = d.current {
                    desc = "\(c.width)×\(c.height)（\(c.isHiDPI ? "2× HiDPI" : "1×")）"
                } else { desc = "" }
                let it = NSMenuItem(title: "内置屏 \(d.name) · \(desc)", action: nil, keyEquivalent: "")
                it.isEnabled = false
                menu.addItem(it)
                menu.addItem(.separator())
                continue
            }

            addExternalDisplayItems(to: menu, d: d)
            menu.addItem(.separator())
        }

        menu.addItem(makeItem("刷新显示器列表", #selector(refreshMenu), "r"))
        menu.addItem(makeItem("使用说明 / 原理", #selector(showAbout), ""))
        menu.addItem(.separator())
        menu.addItem(makeItem("退出 HiDPI 助手", #selector(quit), "q"))
    }

    func makeItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        return it
    }

    func addExternalDisplayItems(to menu: NSMenu, d: DisplayInfo) {
        let cur = d.current
        let curStr: String
        if let c = cur {
            curStr = "\(c.width)×\(c.height) @\(c.hz)Hz \(c.isHiDPI ? "· HiDPI 2×" : "· 1×（原生）")"
        } else {
            curStr = "未知"
        }
        let header = NSMenuItem(title: "外接：\(d.name) — 当前 \(curStr)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let items = modesFor(d)
        let hiItems = items.filter { $0.isHiDPI }

        if hiItems.isEmpty {
            let it = NSMenuItem(title: "未发现可用的 HiDPI 模式", action: nil, keyEquivalent: "")
            it.isEnabled = false
            menu.addItem(it)
        } else {
            let sec = NSMenuItem(title: "HiDPI 分辨率（“看起来像”，点击即切）:", action: nil, keyEquivalent: "")
            sec.isEnabled = false
            menu.addItem(sec)
            for item in hiItems {
                let f = Double(d.nativeW) / Double(item.width)
                let title = String(format: "%d×%d HiDPI @%dHz（界面 ×%.2f）", item.width, item.height, item.hz, f)
                let it = NSMenuItem(title: title, action: #selector(selectMode(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = ModeChoice(displayID: d.id, item: item)
                it.state = (cur != nil && item.matches(cur!)) ? .on : .off
                menu.addItem(it)
            }
        }

        // 原生 1× 档
        if let nat = items.first(where: { !$0.isHiDPI && $0.width == d.nativeW && $0.height == d.nativeH }) {
            let it = NSMenuItem(title: "原生 \(nat.width)×\(nat.height) @\(nat.hz)Hz（1×，不缩放）", action: #selector(selectMode(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = ModeChoice(displayID: d.id, item: nat)
            it.state = (cur != nil && nat.matches(cur!)) ? .on : .off
            menu.addItem(it)
        }

        // 早期版本写入的旧覆盖配置（新版 macOS 已不读取，留着无害但建议清掉）
        if overrideInstalled(for: d) {
            menu.addItem(.separator())
            let rm = NSMenuItem(title: "清理旧版 HiDPI 配置文件（需管理员密码）…", action: #selector(removeLegacyOverride(_:)), keyEquivalent: "")
            rm.target = self
            rm.representedObject = DisplayChoice(displayID: d.id)
            menu.addItem(rm)
        }
    }

    // MARK: 动作

    @objc func refreshMenu() {}

    @objc func quit() { NSApp.terminate(nil) }

    func displayInfo(for id: CGDirectDisplayID) -> DisplayInfo? {
        return allDisplays().first { $0.id == id }
    }

    func savePreference(_ item: ModeItem, for d: DisplayInfo) {
        let k = "savedMode-\(d.vendor)-\(d.model)"
        UserDefaults.standard.set(["w": item.width, "h": item.height, "hz": item.hz, "hi": item.isHiDPI], forKey: k)
    }

    @objc func selectMode(_ sender: NSMenuItem) {
        guard let ch = sender.representedObject as? ModeChoice,
              let d = displayInfo(for: ch.displayID) else { return }
        let did = ch.displayID
        let target = ch.item
        let prev = d.current

        // 先临时应用（不写入持久配置）；失败再退回 forSession
        var previewed = applyMode(target, did: did, scope: .forAppOnly)
        if !previewed { previewed = applyMode(target, did: did, scope: .forSession) }
        guard previewed else {
            showAlert(title: "切换失败", text: "系统拒绝了该显示模式，已保持原样。")
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "已切到 \(target.width)×\(target.height)（\(target.isHiDPI ? "HiDPI 2× 渲染" : "1× 原生")，\(target.hz)Hz）"
        a.informativeText = "画面正常吗？正常请点「保留此分辨率」；不点或点「恢复」会在 10 秒后自动回到原来的分辨率。"
        a.addButton(withTitle: "保留此分辨率")
        a.addButton(withTitle: "立即恢复")

        var timedOut = false
        let timer = Timer(timeInterval: 10, repeats: false) { _ in
            timedOut = true
            NSApp.abortModal()
        }
        RunLoop.main.add(timer, forMode: .common)
        let resp = a.runModal()
        timer.invalidate()

        if resp == .alertFirstButtonReturn && !timedOut {
            applyMode(target, did: did, scope: .permanently)
            savePreference(target, for: d)
        } else if let p = prev {
            // 恢复到切换前的模式
            if let prevItem = modesFor(d).first(where: { $0.matches(p) }) {
                applyMode(prevItem, did: did, scope: .permanently)
            }
        }
        statusItem.menu?.update()
    }

    @objc func removeLegacyOverride(_ sender: NSMenuItem) {
        guard let ch = sender.representedObject as? DisplayChoice,
              let d = displayInfo(for: ch.displayID) else { return }
        let cmd = "/bin/rm -f \(shq(overrideFile(for: d))); /bin/rmdir \(shq(overrideDir(for: d))) 2>/dev/null; " +
            "/usr/bin/defaults write \(kWindowServerDomain) DisplayResolutionEnabled -bool NO; true"
        let res = runAsAdmin(cmd)
        if !res.ok {
            if res.message.contains("-128") || res.message.lowercased().contains("cancel") { return }
            showAlert(title: "清理失败", text: res.message)
            return
        }
        showAlert(title: "已清理旧配置", text: "旧版覆盖配置已删除，不影响当前 HiDPI 设置。")
    }

    @objc func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "HiDPI 助手 · 使用说明"
        a.informativeText = """
        原理：macOS 的 WindowServer 模式表里其实已经带有 GPU 缩放的 HiDPI 模式（2× 画布渲染后缩回面板原生分辨率输出），只是系统不把它们列在“显示器”设置里。本工具调用 CoreGraphics 的 CGS 私有接口把这些隐藏模式列出来并直接切换。

        用法：
        1. 点菜单栏的双屏图标，在外接屏下面直接点选 HiDPI 分辨率（推荐 1920×1080 HiDPI，界面放大 1.33 倍且最清晰；想保持当前界面大小可选 2560×1440 HiDPI）；
        2. 切换后会先临时生效，10 秒内点「保留此分辨率」才会永久保存，否则自动回退；
        3. 不弹管理员密码、不用重启，刷新率保持 210Hz；
        4. 睡眠唤醒后如果系统把外接屏切回默认模式，本工具会自动恢复你上次保留的 HiDPI 模式。

        想完全恢复原样：点「原生 2560×1440（1×，不缩放）」。早期版本写入的 /Library/Displays 覆盖配置已无效，可用「清理旧版 HiDPI 配置文件」删除。
        """
        a.addButton(withTitle: "好")
        a.runModal()
    }

    func showAlert(title: String, text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "好")
        a.runModal()
    }
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()