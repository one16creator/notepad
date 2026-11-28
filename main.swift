import Cocoa
import WebKit
import UniformTypeIdentifiers

// MARK: - Мост между страницей и системой

final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
    var handler: ((String, [Any], @escaping (Any?, String?) -> Void) -> Void)?
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else {
            replyHandler(nil, "bad message")
            return
        }
        handler?(cmd, body["args"] as? [Any] ?? [], replyHandler)
    }
}

let shimJS = #"""
(function () {
  const call = function (cmd) {
    const args = Array.prototype.slice.call(arguments, 1);
    return window.webkit.messageHandlers.native.postMessage({ cmd: cmd, args: args });
  };
  const api = {
    native: true,
    fs: {
      mkdir: function (p) { return call('fs.mkdir', p); },
      exists: function (p) { return call('fs.exists', p); },
      readdir: function (p) { return call('fs.readdir', p); },
      stat: function (p) { return call('fs.stat', p); },
      readFile: function (p) { return call('fs.readFile', p); },
      writeFile: function (p, d) { return call('fs.writeFile', p, d); },
      rename: function (a, b) { return call('fs.rename', a, b); }
    },
    os: {
      homedir: function () { return call('os.homedir'); },
      dataDir: function () { return call('os.dataDir'); }
    },
    shell: {
      openPath: function (p) { return call('shell.open', p); },
      showItemInFolder: function (p) { return call('shell.reveal', p); },
      trashItem: function (p) { return call('shell.trash', p); }
    },
    Menu: {
      popup: async function (items) {
        const list = items.map(function (x) { return { label: x.label, checked: !!x.checked }; });
        const i = await call('menu.popup', list);
        if (typeof i === 'number' && items[i] && items[i].click) items[i].click();
      }
    },
    app: { dock: { setIcon: async function () { return {}; } } },
    window: { setOptions: async function () { return {}; } },
    dialog: {
      save: function (o) { return call('dialog.save', o.dir || '', o.name || '', o.fmt || 'md'); },
      open: function (o) { return call('dialog.open', o.dir || ''); }
    },
    update: { apply: function (t) { return call('update.apply', t); } },
    install: { state: async function () { return 'installed'; } }
  };
  window.claude = { use: async function (n) { return n === 'desktop' ? api : null; } };
  document.addEventListener('mousedown', function (e) {
    if (e.button !== 0) return;
    const t = e.target;
    if (!t || !t.closest || !t.closest('.top')) return;
    if (t.closest('button, .tab, input, .x')) return;
    call('drag');
  }, true);
})();
"""#

// MARK: - Выбор формата в окне «Сохранить»

final class FormatPicker: NSObject {
    let panel: NSSavePanel
    let popup = NSPopUpButton(frame: NSRect(x: 84, y: 6, width: 220, height: 26), pullsDown: false)
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 40))
    let exts = ["md", "txt", "html"]

    init(panel: NSSavePanel, fmt: String) {
        self.panel = panel
        super.init()
        popup.addItems(withTitles: ["Markdown (.md)", "Простой текст (.txt)", "Веб-страница (.html)"])
        let label = NSTextField(labelWithString: "Формат:")
        label.frame = NSRect(x: 8, y: 10, width: 70, height: 18)
        label.alignment = .right
        view.addSubview(label)
        view.addSubview(popup)
        popup.target = self
        popup.action = #selector(changed(_:))
        var idx = 0
        if fmt == "txt" || fmt == "text" { idx = 1 }
        if fmt == "html" || fmt == "htm" { idx = 2 }
        popup.selectItem(at: idx)
        apply(idx)
    }

    @objc func changed(_ sender: Any?) {
        apply(popup.indexOfSelectedItem)
    }

    func apply(_ idx: Int) {
        let ext = exts[idx]
        let base = (panel.nameFieldStringValue as NSString).deletingPathExtension
        panel.nameFieldStringValue = base + "." + ext
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? UTType.plainText]
    }
}

final class MenuPicker: NSObject {
    var chosen: Int? = nil
    @objc func pick(_ sender: NSMenuItem) {
        chosen = sender.tag
    }
}

// MARK: - Приложение

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var web: WKWebView!
    let bridge = Bridge()
    var formatPicker: FormatPicker?
    let fm = FileManager.default
    var zoom: Double = 1.0

    var dataDir: String { return NSHomeDirectory() + "/Library/Application Support/Блокнот" }
    var overridePath: String { return dataDir + "/app/index.html" }
    var bundledPath: String { return (Bundle.main.resourcePath ?? "") + "/index.html" }

    func version(of path: String) -> Int {
        guard let d = fm.contents(atPath: path) else { return 0 }
        let head = String(decoding: d.prefix(600), as: UTF8.self)
        guard let r = head.range(of: "blocknot-version:") else { return 0 }
        let digits = head[r.upperBound...].prefix(while: { $0.isNumber })
        return Int(String(digits)) ?? 0
    }

    func pagePath() -> String {
        return version(of: overridePath) > version(of: bundledPath) ? overridePath : bundledPath
    }

    func load() {
        let url = URL(fileURLWithPath: pagePath())
        web.loadFileURL(url, allowingReadAccessTo: URL(fileURLWithPath: "/"))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let saved = UserDefaults.standard.double(forKey: "zoom")
        if saved > 0 { zoom = saved }
        buildMenu()

        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.addScriptMessageHandler(bridge, contentWorld: WKContentWorld.page, name: "native")
        ucc.addUserScript(WKUserScript(source: shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController = ucc
        bridge.handler = { [weak self] cmd, args, reply in
            self?.handle(cmd, args, reply)
        }

        web = WKWebView(frame: .zero, configuration: cfg)
        web.pageZoom = CGFloat(zoom)

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 700),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 760, height: 480)
        window.contentView = web
        window.center()
        window.setFrameAutosaveName("BlocknotMain")

        load()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    // MARK: меню

    func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "О программе «Блокнот»", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        let upd = appMenu.addItem(withTitle: "Проверить обновления…", action: #selector(checkUpdates), keyEquivalent: "u")
        upd.target = self
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Скрыть Блокнот", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Выйти из Блокнота", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Правка")
        editItem.submenu = edit
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(NSMenuItem.separator())
        edit.addItem(withTitle: "Вырезать", action: Selector(("cut:")), keyEquivalent: "x")
        edit.addItem(withTitle: "Копировать", action: Selector(("copy:")), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: Selector(("paste:")), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать всё", action: Selector(("selectAll:")), keyEquivalent: "a")

        let viewItem = NSMenuItem()
        main.addItem(viewItem)
        let view = NSMenu(title: "Вид")
        viewItem.submenu = view
        let zin = view.addItem(withTitle: "Масштаб крупнее", action: #selector(zoomIn), keyEquivalent: "=")
        zin.keyEquivalentModifierMask = [.command, .option]
        zin.target = self
        let zout = view.addItem(withTitle: "Масштаб мельче", action: #selector(zoomOut), keyEquivalent: "-")
        zout.keyEquivalentModifierMask = [.command, .option]
        zout.target = self
        let zres = view.addItem(withTitle: "Обычный масштаб", action: #selector(zoomReset), keyEquivalent: "0")
        zres.keyEquivalentModifierMask = [.command, .option]
        zres.target = self
        view.addItem(NSMenuItem.separator())
        let full = view.addItem(withTitle: "На весь экран", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]

        let winItem = NSMenuItem()
        main.addItem(winItem)
        let win = NSMenu(title: "Окно")
        winItem.submenu = win
        win.addItem(withTitle: "Свернуть", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Закрыть", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        NSApp.mainMenu = main
        NSApp.windowsMenu = win
    }

    @objc func zoomIn() { setZoom(zoom + 0.1) }
    @objc func zoomOut() { setZoom(zoom - 0.1) }
    @objc func zoomReset() { setZoom(1.0) }

    func setZoom(_ z: Double) {
        zoom = max(0.6, min(2.0, (z * 100).rounded() / 100))
        web.pageZoom = CGFloat(zoom)
        UserDefaults.standard.set(zoom, forKey: "zoom")
    }

    // MARK: команды от страницы

    func pathOrNull(_ u: URL?) -> Any {
        if let u = u { return u.path }
        return NSNull()
    }

    func handle(_ cmd: String, _ a: [Any], _ reply: @escaping (Any?, String?) -> Void) {
        func s(_ i: Int) -> String {
            if i < a.count, let v = a[i] as? String { return v }
            return ""
        }
        do {
            switch cmd {
            case "fs.mkdir":
                try fm.createDirectory(atPath: s(0), withIntermediateDirectories: true)
                reply(NSNull(), nil)
            case "fs.exists":
                reply(fm.fileExists(atPath: s(0)), nil)
            case "fs.readdir":
                let list = try fm.contentsOfDirectory(atPath: s(0))
                reply(list, nil)
            case "fs.stat":
                let at = try fm.attributesOfItem(atPath: s(0))
                let d = (at[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                let sz = (at[.size] as? NSNumber)?.doubleValue ?? 0
                let out: [String: Any] = ["mtimeMs": d * 1000, "size": sz]
                reply(out, nil)
            case "fs.readFile":
                let text = try String(contentsOfFile: s(0), encoding: .utf8)
                reply(text, nil)
            case "fs.writeFile":
                try s(1).write(toFile: s(0), atomically: true, encoding: .utf8)
                reply(NSNull(), nil)
            case "fs.rename":
                try fm.moveItem(atPath: s(0), toPath: s(1))
                reply(NSNull(), nil)
            case "os.homedir":
                reply(NSHomeDirectory(), nil)
            case "os.dataDir":
                reply(dataDir, nil)
            case "shell.open":
                NSWorkspace.shared.open(URL(fileURLWithPath: s(0)))
                reply(NSNull(), nil)
            case "shell.reveal":
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s(0))])
                reply(NSNull(), nil)
            case "shell.trash":
                try fm.trashItem(at: URL(fileURLWithPath: s(0)), resultingItemURL: nil)
                reply(NSNull(), nil)
            case "drag":
                if let e = NSApp.currentEvent { window.performDrag(with: e) }
                reply(NSNull(), nil)
            case "menu.popup":
                popupMenu(a.first as? [[String: Any]] ?? [], reply)
            case "dialog.save":
                saveDialog(s(0), s(1), s(2), reply)
            case "dialog.open":
                openDialog(s(0), reply)
            case "update.apply":
                applyUpdate(s(0), reply)
            default:
                reply(nil, "unknown command " + cmd)
            }
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    func popupMenu(_ items: [[String: Any]], _ reply: @escaping (Any?, String?) -> Void) {
        let picker = MenuPicker()
        let menu = NSMenu()
        for (i, it) in items.enumerated() {
            let title = it["label"] as? String ?? ""
            let mi = NSMenuItem(title: title, action: #selector(MenuPicker.pick(_:)), keyEquivalent: "")
            mi.target = picker
            mi.tag = i
            mi.state = (it["checked"] as? Bool ?? false) ? .on : .off
            menu.addItem(mi)
        }
        let p = web.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        menu.popUp(positioning: nil, at: p, in: web)
        if let c = picker.chosen { reply(c, nil) } else { reply(NSNull(), nil) }
    }

    func saveDialog(_ dir: String, _ name: String, _ fmt: String, _ reply: @escaping (Any?, String?) -> Void) {
        let panel = NSSavePanel()
        panel.title = "Сохранить как"
        panel.canCreateDirectories = true
        panel.allowsOtherFileTypes = true
        if !dir.isEmpty { panel.directoryURL = URL(fileURLWithPath: dir) }
        panel.nameFieldStringValue = name
        let picker = FormatPicker(panel: panel, fmt: fmt)
        formatPicker = picker
        panel.accessoryView = picker.view
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard let self = self else { return }
            self.formatPicker = nil
            let u: URL? = (resp == .OK) ? panel.url : nil
            reply(self.pathOrNull(u), nil)
        }
    }

    func openDialog(_ dir: String, _ reply: @escaping (Any?, String?) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Открыть"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if !dir.isEmpty { panel.directoryURL = URL(fileURLWithPath: dir) }
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard let self = self else { return }
            let u: URL? = (resp == .OK) ? panel.url : nil
            reply(self.pathOrNull(u), nil)
        }
    }

    // Обновление только по просьбе пользователя: меню «Блокнот» → «Проверить обновления…» (⌘U).
    @objc func checkUpdates() {
        guard let u = URL(string: "https://raw.githubusercontent.com/one16creator/notepad/main/index.html?t=\(Int(Date().timeIntervalSince1970))") else { return }
        var req = URLRequest(url: u)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let alert = NSAlert()
                guard let data = data, let http = resp as? HTTPURLResponse, http.statusCode == 200,
                      let txt = String(data: data, encoding: .utf8) else {
                    alert.messageText = "Не удалось проверить обновления"
                    alert.informativeText = "Проверьте подключение к интернету и попробуйте ещё раз."
                    alert.runModal()
                    return
                }
                self.applyUpdate(txt) { res, _ in
                    let d = res as? [String: Any]
                    if (d?["ok"] as? Bool) == true {
                        alert.messageText = "Блокнот обновлён"
                        alert.informativeText = "Новая версия: \(d?["version"] ?? "")"
                    } else {
                        alert.messageText = "Обновлений нет"
                        alert.informativeText = (d?["msg"] as? String) ?? ""
                    }
                    alert.runModal()
                }
            }
        }.resume()
    }

    func applyUpdate(_ txt: String, _ reply: @escaping (Any?, String?) -> Void) {
        let head = String(txt.prefix(600))
        guard let r = head.range(of: "blocknot-version:"), txt.lowercased().contains("<html") else {
            let bad: [String: Any] = ["ok": false, "msg": "Это не файл обновления Блокнота"]
            reply(bad, nil)
            return
        }
        let v = Int(String(head[r.upperBound...].prefix(while: { $0.isNumber }))) ?? 0
        let cur = version(of: pagePath())
        if v <= cur {
            let old: [String: Any] = ["ok": false, "msg": "У вас уже версия \(cur) или новее"]
            reply(old, nil)
            return
        }
        do {
            let folder = (overridePath as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try txt.write(toFile: overridePath, atomically: true, encoding: .utf8)
        } catch {
            let err: [String: Any] = ["ok": false, "msg": error.localizedDescription]
            reply(err, nil)
            return
        }
        let ok: [String: Any] = ["ok": true, "version": v]
        reply(ok, nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.load()
        }
    }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
