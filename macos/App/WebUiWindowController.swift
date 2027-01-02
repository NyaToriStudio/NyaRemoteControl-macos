import AppKit
import ServiceManagement
import WebKit
import NyaMacCore

/// Serves embedded `common/web/dist` files over `nya://localhost/...`.
final class NyaWebSchemeHandler: NSObject, WKURLSchemeHandler {
    private let webRoot: URL

    init(webRoot: URL) {
        self.webRoot = webRoot
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        var rel = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if rel.isEmpty { rel = "client.html" }
        let fileUrl = webRoot.appendingPathComponent(rel)
        guard let data = try? Data(contentsOf: fileUrl) else {
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didFinish()
            return
        }
        let mime = Self.mimeType(for: rel)
        let resp = URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: "utf-8")
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private static func mimeType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html": return "text/html"
        case "js", "mjs": return "text/javascript"
        case "css": return "text/css"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "ico": return "image/x-icon"
        case "json": return "application/json"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}

/// Main launcher window hosting `common/web` inside `WKWebView`.
final class WebUiWindowController: NSWindowController, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private let appClient: NyaAppClient
    private let webView: WKWebView
    var onConnectRequest: ((String, String?) -> Void)?
    var onCancelConnect: (() -> Void)?
    var onSubmitPairingCode: ((String?) -> Void)?
    var onAcceptFingerprint: ((Bool) -> Void)?
    var onInviteConfirm: ((Bool) -> Void)?
    var onPinChangedRetry: ((Bool) -> Void)?
    var onFocusHost: ((String) -> Void)?
    var onDisconnectHost: ((String) -> Void)?
    var onTabbedSessionsChanged: ((Bool) -> Void)?
    var onHostCommand: ((String, [String: Any], @escaping (Result<Any, Error>) -> Void) -> Void)?
    var onElevateRequest: ((@escaping (Result<Void, Error>) -> Void) -> Void)?
    var onWindowHiddenOrClosed: (() -> Void)?
    var closeToTray: Bool = true
    private var initialStartPage: String? = {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--page"), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }()

    init(appClient: NyaAppClient, webRoot: URL) {
        self.appClient = appClient
        let config = WKWebViewConfiguration()
        let contentController = WKUserContentController()
        // Inject `window.ipc.postMessage` matching `common/web/src/lib/ipc.ts`
        let shim = """
        window.ipc = {
            postMessage: function(msg) {
                window.webkit.messageHandlers.nya.postMessage(msg);
            }
        };
        """
        contentController.addUserScript(WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController = contentController
        config.setURLSchemeHandler(NyaWebSchemeHandler(webRoot: webRoot), forURLScheme: "nya")

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "NyaRemoteControl"
        win.minSize = NSSize(width: 760, height: 520)
        win.tabbingMode = .disallowed
        win.center()

        self.webView = WKWebView(frame: win.contentView!.bounds, configuration: config)
        self.webView.autoresizingMask = [.width, .height]
        win.contentView?.addSubview(self.webView)

        super.init(window: win)
        win.delegate = self
        contentController.add(self, name: "nya")
        self.webView.navigationDelegate = self

        if let dev = ProcessInfo.processInfo.environment["NYA_WEB_DEV"], !dev.isEmpty,
           let devUrl = URL(string: "\(dev.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/client.html") {
            webView.load(URLRequest(url: devUrl))
        } else if let url = URL(string: "nya://localhost/client.html") {
            webView.load(URLRequest(url: url))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onWindowHiddenOrClosed?()
        if closeToTray {
            sender.orderOut(nil)
            return false
        }
        return true
    }

    private static func jsonString(_ value: Any) -> String {
        if value is NSNull {
            return "null"
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        // Wrap scalar (String / Number / Bool) in a 1-element array so NSJSONSerialization
        // safely escapes it without throwing NSInvalidArgumentException.
        if JSONSerialization.isValidJSONObject([value]),
           let data = try? JSONSerialization.data(withJSONObject: [value]),
           let arr = String(data: data, encoding: .utf8),
           arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "null"
    }

    func emit(event: String, payload: Any) {
        let nameJson = Self.jsonString(event)
        let payloadJson = Self.jsonString(payload)
        DispatchQueue.main.async {
            self.webView.evaluateJavaScript("window.__nya && window.__nya.event(\(nameJson), \(payloadJson))")
        }
    }

    func reply(id: Int64, ok: Bool, data: Any? = nil, error: String? = nil) {
        var msg: [String: Any] = ["id": id, "ok": ok]
        if let d = data { msg["data"] = d }
        if let e = error { msg["error"] = e }
        let json = Self.jsonString(msg)
        DispatchQueue.main.async {
            self.webView.evaluateJavaScript("window.__nya && window.__nya.reply(\(json))")
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? String,
              let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["id"] as? Int64,
              let cmd = obj["cmd"] as? String else { return }
        let args = obj["args"] ?? NSNull()

        if cmd.hasPrefix("host.") {
            let sub = String(cmd.dropFirst(5))
            if let handler = onHostCommand {
                handler(sub, (args as? [String: Any]) ?? [:]) { [weak self] result in
                    switch result {
                    case .success(let val): self?.reply(id: id, ok: true, data: val)
                    case .failure(let err): self?.reply(id: id, ok: false, error: err.localizedDescription)
                    }
                }
            } else {
                reply(id: id, ok: false, error: "本机被控服务未连接")
            }
            return
        }

        switch cmd {
        case "start_page":
            let p = initialStartPage
            initialStartPage = nil
            reply(id: id, ok: true, data: p ?? NSNull())
        case "relaunch_elevated":
            if let elevate = onElevateRequest {
                elevate { [weak self] res in
                    switch res {
                    case .success:
                        self?.reply(id: id, ok: true, data: NSNull())
                    case .failure(let err):
                        self?.reply(id: id, ok: false, error: err.localizedDescription)
                    }
                }
            } else {
                reply(id: id, ok: false, error: "当前不支持解锁操作")
            }
        case "connect":
            if let dict = args as? [String: Any], let addr = dict["address"] as? String {
                onConnectRequest?(addr, dict["name"] as? String)
                reply(id: id, ok: true, data: NSNull())
            } else {
                reply(id: id, ok: false, error: "缺少被控端地址")
            }
        case "cancel_connect":
            onCancelConnect?()
            reply(id: id, ok: true, data: NSNull())
        case "pair":
            let code = (args as? [String: Any])?["code"] as? String
            onSubmitPairingCode?(code)
            reply(id: id, ok: true, data: NSNull())
        case "fingerprint_ok":
            let ok = (args as? [String: Any])?["ok"] as? Bool ?? false
            onAcceptFingerprint?(ok)
            reply(id: id, ok: true, data: NSNull())
        case "invite_ok":
            let ok = (args as? [String: Any])?["ok"] as? Bool ?? false
            onInviteConfirm?(ok)
            reply(id: id, ok: true, data: NSNull())
        case "pin_changed":
            let retry = (args as? [String: Any])?["retry"] as? Bool ?? false
            onPinChangedRetry?(retry)
            reply(id: id, ok: true, data: NSNull())
        case "focus_host":
            if let addr = (args as? [String: Any])?["address"] as? String {
                onFocusHost?(addr)
            }
            reply(id: id, ok: true, data: NSNull())
        case "disconnect_host":
            if let addr = (args as? [String: Any])?["address"] as? String {
                onDisconnectHost?(addr)
            }
            forwardToAppClient(id: id, cmd: "state", args: NSNull())
        case "set_tabbed_sessions":
            let on = (args as? [String: Any])?["on"] as? Bool ?? false
            forwardToAppClient(id: id, cmd: cmd, args: args)
            onTabbedSessionsChanged?(on)
        case "set_close_to_tray":
            let on = (args as? [String: Any])?["on"] as? Bool ?? true
            self.closeToTray = on
            forwardToAppClient(id: id, cmd: cmd, args: args)
        case "set_autostart":
            let on = (args as? [String: Any])?["on"] as? Bool ?? false
            if #available(macOS 13.0, *) {
                do {
                    if on {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                    ClientLogger.log("[Autostart] SMAppService set to \(on)")
                } catch {
                    ClientLogger.log("[Autostart] SMAppService error: \(error.localizedDescription)")
                }
            }
            forwardToAppClient(id: id, cmd: cmd, args: args)
        case "clipboard_link":
            if let str = NSPasteboard.general.string(forType: .string),
               NyaAppClient.parseInvite(str) != nil {
                reply(id: id, ok: true, data: str.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                reply(id: id, ok: true, data: NSNull())
            }
        case "pick_folder":
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            if panel.runModal() == .OK, let url = panel.url {
                reply(id: id, ok: true, data: ["path": url.path, "name": url.lastPathComponent])
            } else {
                reply(id: id, ok: true, data: NSNull())
            }
        case "open_url":
            if let dict = args as? [String: Any], let s = dict["url"] as? String, let u = URL(string: s) {
                NSWorkspace.shared.open(u)
            }
            reply(id: id, ok: true, data: NSNull())
        case "open_logs":
            let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/NyaRemoteControl")
            try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            NSWorkspace.shared.open(logs)
            reply(id: id, ok: true, data: NSNull())
        case "set_relays", "refresh_discovery", "state":
            let argsDict = (args as? [String: Any]) ?? [:]
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                self.forwardToAppClient(id: id, cmd: cmd, args: args)
                if cmd == "set_relays" {
                    self.onHostCommand?("sync_client_relays", argsDict) { _ in }
                }
            }
        case "sync_relays_to_host":
            var argsDict = (args as? [String: Any]) ?? [:]
            argsDict["force"] = true
            guard let onHost = self.onHostCommand else {
                reply(id: id, ok: false, error: "本机被控端桥接未就绪")
                return
            }
            onHost("sync_client_relays", argsDict) { [weak self] res in
                switch res {
                case .success:
                    self?.reply(id: id, ok: true, data: "已同步至本机被控服务，并设为自动跟随客户端中继配置")
                case .failure(let err):
                    self?.reply(id: id, ok: false, error: err.localizedDescription)
                }
            }
        default:
            forwardToAppClient(id: id, cmd: cmd, args: args)
        }
    }

    private func forwardToAppClient(id: Int64, cmd: String, args: Any) {
        let argsJson = Self.jsonString(args)
        let raw = appClient.call(cmd: cmd, argsJson: argsJson)
        if let rData = raw.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: rData) as? [String: Any] {
            let ok = parsed["ok"] as? Bool ?? false
            reply(id: id, ok: ok, data: parsed["data"], error: parsed["error"] as? String)
        } else {
            reply(id: id, ok: false, error: "内部响应解析失败")
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url {
            let s = url.absoluteString
            if s.hasPrefix("nya://") || s.hasPrefix("http://localhost") {
                decisionHandler(.allow)
                return
            }
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }
}
