// 棋牌王 iOS 外壳
// 结构：WKWebView 指向本机 127.0.0.1:47233 的本地 HTTP 服务，
//      /__api 走同步 JSON-RPC，等价安卓端的 AndroidApp / AndroidNet / AndroidPkf 桥。

import UIKit
import WebKit
import Network
import AVFoundation

let kPort: UInt16 = 47233

// MARK: - App 入口

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = GameViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

// MARK: - 主界面

final class GameViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {

    private var webView: WKWebView!
    private let server = PKServer()
    private let bridge = PKBridge()

    /// 当前允许的方向（对应安卓 setRequestedOrientation）
    /// 1 = 锁横屏（SCREEN_ORIENTATION_SENSOR_LANDSCAPE），0 = 跟随传感器（SCREEN_ORIENTATION_SENSOR）
    private var orientMask: UIInterfaceOrientationMask = .landscape

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }

        let shim = WKUserScript(source: PKBridge.jsShim,
                                injectionTime: .atDocumentStart,
                                forMainFrameOnly: true)
        cfg.userContentController.addUserScript(shim)
        cfg.userContentController.add(self, name: "pklog")

        webView = WKWebView(frame: view.bounds, configuration: cfg)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.contentInset = .zero
        webView.scrollView.scrollIndicatorInsets = .zero
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        view.addSubview(webView)

        server.bridge = bridge
        bridge.webView = webView
        bridge.host = self

        server.start { ok in
            DispatchQueue.main.async {
                if ok {
                    let url = URL(string: "http://127.0.0.1:\(kPort)/index.html")!
                    self.webView.load(URLRequest(url: url))
                } else {
                    self.showFatal("本地服务启动失败（端口 \(kPort)）")
                }
            }
        }
    }

    private func showFatal(_ msg: String) {
        let lb = UILabel(frame: view.bounds)
        lb.text = msg
        lb.textColor = .white
        lb.numberOfLines = 0
        lb.textAlignment = .center
        view.addSubview(lb)
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { orientMask }
    override var shouldAutorotate: Bool { true }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if webView != nil { webView.frame = view.bounds }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 启动时按当前掩码把界面转正（默认横屏），防止先以竖屏视口渲染
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: orientMask)) { _ in }
        } else {
            UIDevice.current.setValue(UIInterfaceOrientation.landscapeRight.rawValue, forKey: "orientation")
            UINavigationController.attemptRotationToDeviceOrientation()
        }
    }

    /// 对应安卓 AndroidApp.setOrientation(n)：1 = 锁横屏，0 = 跟随传感器
    func setOrientation(_ n: Int) {
        let mask: UIInterfaceOrientationMask = (n == 1) ? .landscape : .allButUpsideDown
        orientMask = mask

        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            if let scene = view.window?.windowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { err in
                    print("[orient] geometry error:", err)
                }
                // 部分系统要连窗口根控制器一起刷新
                if let root = scene.windows.first?.rootViewController {
                    root.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
            }
        } else {
            let raw = (mask == .landscape) ? UIInterfaceOrientation.landscapeRight.rawValue
                                           : UIInterfaceOrientation.portrait.rawValue
            UIDevice.current.setValue(raw, forKey: "orientation")
            UINavigationController.attemptRotationToDeviceOrientation()
        }

        // 等转屏动画结束再把新尺寸推给网页，避免游戏按旧视口排版
        for t in [0.25, 0.5, 0.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                self.webView.frame = self.view.bounds
                self.webView.evaluateJavaScript(
                    "window.dispatchEvent(new Event('resize'));" +
                    "window.dispatchEvent(new Event('orientationchange'));",
                    completionHandler: nil)
            }
        }
    }

    // MARK: 页面回调

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // 本地服务偶尔还在起，重试一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if let u = URL(string: "http://127.0.0.1:\(kPort)/index.html") {
                webView.load(URLRequest(url: u))
            }
        }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        a.addTextField { $0.text = defaultText }
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(a.textFields?.first?.text)
        })
        present(a, animated: true)
    }

    /// 供原生层反向推事件到 JS
    func eval(_ js: String) {
        DispatchQueue.main.async { self.webView.evaluateJavaScript(js, completionHandler: nil) }
    }
}

extension GameViewController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        print("[js]", message.body)
    }
}

// MARK: - 本地 HTTP 服务

final class PKServer {

    var bridge: PKBridge?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "pk.http", qos: .userInitiated)
    private var conns: [ObjectIdentifier: NWConnection] = [:]

    func start(done: @escaping (Bool) -> Void) {
        do {
            let p = NWParameters.tcp
            p.allowLocalEndpointReuse = true
            listener = try NWListener(using: p, on: NWEndpoint.Port(rawValue: kPort)!)
        } catch {
            done(false); return
        }
        var reported = false
        listener?.stateUpdateHandler = { st in
            switch st {
            case .ready: if !reported { reported = true; done(true) }
            case .failed, .cancelled: if !reported { reported = true; done(false) }
            default: break
            }
        }
        listener?.newConnectionHandler = { [weak self] conn in
            guard let self = self else { return }
            self.conns[ObjectIdentifier(conn)] = conn
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready: self.read(conn, buf: Data())
                case .failed, .cancelled: self.conns.removeValue(forKey: ObjectIdentifier(conn))
                default: break
                }
            }
            conn.start(queue: self.queue)
        }
        listener?.start(queue: queue)
    }

    private func read(_ conn: NWConnection, buf: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { data, _, isDone, err in
            var acc = buf
            if let d = data { acc.append(d) }
            if let req = self.parse(acc) {
                self.respond(conn, req)
                return
            }
            if err != nil || isDone || acc.count > 8 * 1024 * 1024 {
                conn.cancel(); return
            }
            self.read(conn, buf: acc)
        }
    }

    private struct Req {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data
    }

    private func parse(_ d: Data) -> Req? {
        guard let sep = d.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headStr = String(decoding: d[..<sep.lowerBound], as: UTF8.self)
        let lines = headStr.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") {
                let k = l[..<i].lowercased().trimmingCharacters(in: .whitespaces)
                let v = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let need = Int(headers["content-length"] ?? "0") ?? 0
        let bodyAll = d[sep.upperBound...]
        if bodyAll.count < need { return nil }

        var path = parts[1]
        var query: [String: String] = [:]
        if let qi = path.firstIndex(of: "?") {
            let qs = String(path[path.index(after: qi)...])
            path = String(path[..<qi])
            for kv in qs.split(separator: "&") {
                let kvp = kv.split(separator: "=", maxSplits: 1).map(String.init)
                let k = kvp[0].removingPercentEncoding ?? kvp[0]
                let v = kvp.count > 1 ? (kvp[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? kvp[1]) : ""
                query[k] = v
            }
        }
        return Req(method: parts[0], path: path, query: query, headers: headers,
                   body: Data(bodyAll.prefix(need)))
    }

    private func respond(_ conn: NWConnection, _ req: Req) {
        if req.path == "/__api" {
            let json = bridge?.handle(body: req.body) ?? Data("{\"ok\":false}".utf8)
            send(conn, status: 200, headers: ["Content-Type": "application/json; charset=utf-8"],
                 body: json, req: req)
            return
        }
        serveFile(conn, req)
    }

    private func send(_ conn: NWConnection, status: Int, headers: [String: String], body: Data, req: Req) {
        var h = "HTTP/1.1 \(status) \(status == 200 ? "OK" : status == 206 ? "Partial Content" : "Not Found")\r\n"
        h += "Connection: close\r\n"
        h += "Cache-Control: no-store\r\n"
        for (k, v) in headers { h += "\(k): \(v)\r\n" }
        h += "Content-Length: \(body.count)\r\n\r\n"
        var out = Data(h.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private var webRoot: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("web")
    }

    private func mime(_ p: String) -> String {
        switch (p as NSString).pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "ogg": return "audio/ogg"
        case "wav": return "audio/wav"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "wasm": return "application/wasm"
        case "nnue": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }

    private func serveFile(_ conn: NWConnection, _ req: Req) {
        guard let root = webRoot else {
            send(conn, status: 404, headers: ["Content-Type": "text/plain"], body: Data("no web root".utf8), req: req)
            return
        }
        var rel = req.path
        if rel == "/" { rel = "/index.html" }
        rel = rel.removingPercentEncoding ?? rel
        while rel.hasPrefix("/") { rel.removeFirst() }
        if rel.contains("..") {
            send(conn, status: 404, headers: [:], body: Data(), req: req)
            return
        }
        let file = root.appendingPathComponent(rel)
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            send(conn, status: 404, headers: ["Content-Type": "text/plain"], body: Data("404".utf8), req: req)
            return
        }
        var headers = ["Content-Type": mime(rel), "Accept-Ranges": "bytes"]
        // Range 支持（音频拖动 / 大文件）
        if let range = req.headers["range"], range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: "-").map(String.init)
            let total = data.count
            var start = Int(spec[0]) ?? 0
            var end = spec.count > 1 ? (Int(spec[1]) ?? total - 1) : total - 1
            if start < 0 { start = 0 }
            if end >= total { end = total - 1 }
            if start <= end {
                let sub = data.subdata(in: start..<(end + 1))
                headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
                send(conn, status: 206, headers: headers, body: sub, req: req)
                return
            }
        }
        send(conn, status: 200, headers: headers, body: data, req: req)
    }
}

// MARK: - JS 桥（对应安卓 AndroidApp / AndroidNet / AndroidPkf）

final class PKBridge {

    weak var webView: WKWebView?
    weak var host: GameViewController?
    private let synth = AVSpeechSynthesizer()

    static let jsShim = """
    (function () {
      if (window.__pkInstalled) return; window.__pkInstalled = 1;
      function rpc(fn, args) {
        try {
          var x = new XMLHttpRequest();
          x.open('POST', '/__api', false);
          x.setRequestHeader('Content-Type', 'application/json');
          x.send(JSON.stringify({ fn: fn, args: args || [] }));
          var r = JSON.parse(x.responseText || '{}');
          return r.result;
        } catch (e) { return null; }
      }
      window.__pkRPC = rpc;
      function arg(a) { return a; }
      window.AndroidApp = {
        save: function (k, v) { rpc('save', [k, v]); },
        load: function (k) { var r = rpc('load', [k]); return r === null ? null : r; },
        sig: function () { return rpc('sig', []); },
        refreshRates: function () { return rpc('rates', []); },
        setRefreshRate: function (n) { rpc('setRate', [n]); },
        setOrientation: function (n) { rpc('setOrient', [n]); },
        cutout: function () { return rpc('cutout', []); },
        rotCover: function (n) { rpc('rotCover', [n]); },
        vibrate: function (n) { rpc('vibrate', [n]); },
        speak: function (t, l, r, p) { rpc('speak', [t, l, r, p]); },
        stopSpeak: function () { rpc('stopSpeak', []); },
        hasVoice: function () { return rpc('hasVoice', []); },
        setPtAll: function (n) { rpc('setPtAll', [n]); },
        exit: function () { rpc('exit', []); }
      };
      window.AndroidNet = window.AndroidNet || {
        start: function () { return rpc('netStart', []); },
        stop: function () { rpc('netStop', []); },
        scan: function () { return rpc('netScan', []); },
        connect: function (h) { return rpc('netConnect', [h]); },
        send: function (s) { return rpc('netSend', [s]); },
        list: function () { return rpc('netList', []); }
      };
      window.AndroidPkf = window.AndroidPkf || {
        init: function () { return rpc('pkfInit', []); },
        move: function (f) { return rpc('pkfMove', [f]); }
      };
      window.__PK_IOS = 1;
    })();
    """

    func handle(body: Data) -> Data {
        guard
            let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let fn = obj["fn"] as? String
        else { return json(["ok": false, "result": NSNull()]) }

        let a = (obj["args"] as? [Any]) ?? []
        let s: (Int) -> String = { i in i < a.count ? String(describing: a[i]) : "" }
        let i: (Int) -> Int = { idx in idx < a.count ? (a[idx] as? Int ?? Int(String(describing: a[idx])) ?? 0) : 0 }

        var result: Any = NSNull()

        switch fn {
        case "save":
            UserDefaults.standard.set(s(1), forKey: "pk_" + s(0))
            result = NSNull()
        case "load":
            let v = UserDefaults.standard.string(forKey: "pk_" + s(0))
            result = v ?? NSNull()
        case "sig":
            result = ""
        case "rates":
            result = "60"
        case "setRate", "setPtAll", "rotCover":
            result = NSNull()
        case "setOrient":
            let n = i(0)
            DispatchQueue.main.async { self.host?.setOrientation(n) }
            result = NSNull()
        case "cutout":
            result = "0,0,0,0"
        case "vibrate":
            let style: UIImpactFeedbackGenerator.FeedbackStyle = .light
            DispatchQueue.main.async { UIImpactFeedbackGenerator(style: style).impactOccurred() }
            result = NSNull()
        case "speak":
            let text = s(0)
            DispatchQueue.main.async {
                let u = AVSpeechUtterance(string: text)
                u.voice = AVSpeechSynthesisVoice(language: "zh-CN")
                let rate = Float(s(2)) ?? 0.5
                u.rate = min(max(rate, 0.1), 1.0)
                self.synth.speak(u)
            }
            result = NSNull()
        case "stopSpeak":
            synth.stopSpeaking(at: .immediate)
            result = NSNull()
        case "hasVoice":
            result = "1"
        case "exit":
            DispatchQueue.main.async { exit(0) }
            result = NSNull()
        default:
            // 未实现（二期联机等）统一返回空串，避免 JS 侧报错
            print("[bridge] 未实现:", fn)
            result = ""
        }
        return json(["ok": true, "result": result])
    }

    private func json(_ d: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: d)) ?? Data("{}".utf8)
    }
}
