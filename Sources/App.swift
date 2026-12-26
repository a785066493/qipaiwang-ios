// 棋牌王 iOS 外壳
// 结构：WKWebView 指向本机 127.0.0.1:47233 的本地 HTTP 服务，
//      /__api 走同步 JSON-RPC，等价安卓端的 AndroidApp / AndroidNet / AndroidPkf 桥。

import UIKit
import WebKit
import Network
import AVFoundation

let kPort: UInt16 = 47233

// MARK: - App 入口

/// 全局方向锁：UIApplicationDelegate 的 window 级回调最可靠，
/// 控制器里的 supportedInterfaceOrientations 在部分系统上会被忽略
enum PKOrientation {
    static var mask: UIInterfaceOrientationMask = .landscape
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = GameViewController()
        w.makeKeyAndVisible()
        window = w
        // 迁移：之前自定义小游戏是塞 localStorage（iOS 只有 ~5MB，装到第 2 个就满）
        // 改成走文件桥后，需要清掉 cgpreset 版本标记，才会重新往新存储里装一遍
        let d = UserDefaults.standard
        if !d.bool(forKey: "pk_cgfiles_migrated") {
            d.removeObject(forKey: "pk_cgpreset")
            d.set(true, forKey: "pk_cgfiles_migrated")
        }
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        return PKOrientation.mask
    }
}

// MARK: - 主界面

final class GameViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {

    private var webView: WKWebView!
    private let server = PKServer()
    private let bridge = PKBridge()

    /// 页面加载完后是否已经因转屏重载过一次（只重载一次，避免死循环）
    private var didReloadForRotation = false
    private var pageReady = false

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
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { PKOrientation.mask }
    override var shouldAutorotate: Bool { true }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if webView != nil { webView.frame = view.bounds }
    }

    override func viewWillTransition(to size: CGSize,
                                     with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            self.webView.frame = CGRect(origin: .zero, size: size)
        }, completion: { _ in
            self.webView.frame = self.view.bounds
            self.pushViewportToPage()
            // 启动时是先按竖屏视口渲染的，转过来后让页面按横屏重新算一遍布局
            if !self.didReloadForRotation && self.pageReady {
                self.didReloadForRotation = true
                self.webView.evaluateJavaScript("location.reload();", completionHandler: nil)
            }
        })
    }

    private func pushViewportToPage() {
        let js = """
        (function(){
          var d=document.documentElement,b=document.body;
          if(d){d.style.height='100%';d.style.width='100%';}
          if(b){b.style.height='100%';b.style.width='100%';}
          window.dispatchEvent(new Event('resize'));
          window.dispatchEvent(new Event('orientationchange'));
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// 对应安卓 AndroidApp.setOrientation(n)：1 = 锁横屏，0 = 跟随传感器
    func setOrientation(_ n: Int) {
        let mask: UIInterfaceOrientationMask = (n == 1) ? .landscape : .allButUpsideDown
        PKOrientation.mask = mask

        // 1) 窗口级掩码（iOS16+ 才有主动刷新接口）
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        // 2) iOS16+ 主动请求几何更新（scene 存在时）
        if #available(iOS 16.0, *) {
            if let scene = activeScene() {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { err in
                    print("[orient] geometry error:", err)
                }
            }
        }
        // 3) 老办法兜底：强制再算一次旋转
        UIDevice.current.setValue(
            (mask == .landscape) ? UIInterfaceOrientation.landscapeRight.rawValue
                                 : UIInterfaceOrientation.portrait.rawValue,
            forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()

        // 4) 转屏动画结束后把新视口推给网页
        for t in [0.25, 0.5, 0.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                self.webView.frame = self.view.bounds
                self.pushViewportToPage()
            }
        }
    }

    private func activeScene() -> UIWindowScene? {
        if let s = view.window?.windowScene { return s }
        if let s = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) { return s }
        return UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
    }

    // MARK: 页面回调

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageReady = true
        pushViewportToPage()
    }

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
      window.AndroidFile = {
        gamesList: function () { var r = rpc('fList', []); return r === null ? '[]' : String(r); },
        gamesFiles: function (id) { var r = rpc('fFiles', [id]); return r === null ? '[]' : String(r); },
        gamesSize: function (id, p) { var r = rpc('fSize', [id, p]); return r === null ? -1 : Number(r); },
        gamesRead: function (id, p, o, n) { var r = rpc('fRead', [id, p, o || 0, n || 0]); return r === null ? '' : String(r); },
        gamesWrite: function (id, p, b64) { var r = rpc('fWrite', [id, p, b64]); return r === null ? 0 : Number(r); },
        gamesDel: function (id) { var r = rpc('fDel', [id]); return r === null ? 0 : Number(r); },
        gamesStat: function (id) { var r = rpc('fStat', [id]); return r === null ? '{}' : String(r); },
        gamesFree: function () { var r = rpc('fFree', []); return r === null ? 0 : Number(r); },
        gamesShareText: function (id) { return 0; },
        gamesShareZip: function (id) { return 0; },
        copyText: function (t) { rpc('copyText', [t]); return 1; },
        file: function (a, b) { return ''; }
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
        case "fList":
            result = PKFileStore.shared.listJSON()
        case "fFiles":
            result = PKFileStore.shared.filesJSON(s(0))
        case "fSize":
            result = PKFileStore.shared.size(s(0), s(1))
        case "fRead":
            result = PKFileStore.shared.readB64(s(0), s(1), i(2), i(3)) ?? ""
        case "fWrite":
            result = PKFileStore.shared.write(s(0), s(1), s(2)) ? 1 : 0
        case "fDel":
            result = PKFileStore.shared.remove(s(0)) ? 1 : 0
        case "fStat":
            result = PKFileStore.shared.statJSON(s(0))
        case "fFree":
            result = PKFileStore.shared.freeBytes()
        case "copyText":
            DispatchQueue.main.async { UIPasteboard.general.string = s(0) }
            result = 1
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


// MARK: - 自定义小游戏文件存储（对应安卓 AndroidFile.games*）
/// 安卓把每个自定义游戏包放在私有目录；iOS 这里放 Documents/PKGames/<id>/<相对路径>
final class PKFileStore {

    static let shared = PKFileStore()

    private let root: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let u = docs.appendingPathComponent("PKGames", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    private let fm = FileManager.default

    private func safe(_ x: String) -> String? {
        var t = x.replacingOccurrences(of: "\\", with: "/")
        while t.hasPrefix("/") { t.removeFirst() }
        let parts = t.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.isEmpty { return nil }
        for p in parts where p == ".." || p == "." { return nil }
        return parts.joined(separator: "/")
    }

    private func pkgDir(_ id: String) -> URL? {
        guard let id2 = safe(id) else { return nil }
        return root.appendingPathComponent(id2, isDirectory: true)
    }

    func listJSON() -> String {
        let items = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let ids = items.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.map { $0.lastPathComponent }.sorted()
        return jsonString(ids)
    }

    private func allFiles(_ dir: URL, base: String) -> [String] {
        var out: [String] = []
        guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return out }
        for case let u as URL in en {
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { continue }
            let full = u.path
            let rel = String(full.dropFirst(base.count + 1))
            out.append(rel)
        }
        return out.sorted()
    }

    func filesJSON(_ id: String) -> String {
        guard let d = pkgDir(id), fm.fileExists(atPath: d.path) else { return "[]" }
        return jsonString(allFiles(d, base: d.path))
    }

    private func fileURL(_ id: String, _ path: String) -> URL? {
        guard let d = pkgDir(id), let rel = safe(path) else { return nil }
        return d.appendingPathComponent(rel)
    }

    func size(_ id: String, _ path: String) -> Int {
        guard let u = fileURL(id, path),
              let a = try? fm.attributesOfItem(atPath: u.path),
              let n = a[.size] as? Int else { return -1 }
        return n
    }

    func readB64(_ id: String, _ path: String, _ off: Int, _ len: Int) -> String? {
        guard let u = fileURL(id, path), let data = try? Data(contentsOf: u) else { return nil }
        let start = max(0, min(off, data.count))
        let end = len > 0 ? min(data.count, start + len) : data.count
        return data.subdata(in: start..<end).base64EncodedString()
    }

    func write(_ id: String, _ path: String, _ b64: String) -> Bool {
        guard let u = fileURL(id, path), let data = Data(base64Encoded: b64) else { return false }
        do {
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: u, options: .atomic)
            return true
        } catch { return false }
    }

    func remove(_ id: String) -> Bool {
        guard let d = pkgDir(id) else { return false }
        do { try fm.removeItem(at: d); return true } catch { return false }
    }

    /// 每个包的文件数 + 总字节，给界面统计用
    func statJSON(_ id: String) -> String {
        guard let d = pkgDir(id), fm.fileExists(atPath: d.path) else {
            return jsonString(["files": 0, "bytes": 0])
        }
        let fs = allFiles(d, base: d.path)
        var total = 0
        for f in fs { total += max(0, size(id, f)) }
        return jsonString(["files": fs.count, "bytes": total])
    }

    func freeBytes() -> Int {
        let v = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0
        return v
    }

    private func jsonString(_ o: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o),
              let s = String(data: d, encoding: .utf8) else { return "[]" }
        return s
    }
}
