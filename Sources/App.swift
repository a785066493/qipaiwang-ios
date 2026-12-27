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
    /// 记住上次用户选的方向（1 = 竖屏，0 = 横屏），启动时直接用，避免先横再转的错闪
    static var portrait: Bool = (UserDefaults.standard.object(forKey: "pk_orient") as? Int) == 1
    static var mask: UIInterfaceOrientationMask { portrait ? .portrait : .landscape }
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

    private var pageReady = false
    /// 转屏请求序号：连续点按只认最后一次，旧的重试自动作废
    private var orientGen = 0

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
        PKNet.shared.webView = webView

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
            // 转屏后页面要按新尺寸重排（不知道准确的落定时刻，错开多推几次）
            for t in [0.1, 0.3, 0.6] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    self.webView.frame = self.view.bounds
                    self.pushViewportToPage()
                }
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

    /// 对应安卓 AndroidApp.setOrientation(n)：**n == 1 是竖屏，n == 0 是横屏**（游戏里就是这么传的）
    func setOrientation(_ n: Int) {
        let portrait = (n == 1)
        PKOrientation.portrait = portrait
        UserDefaults.standard.set(portrait ? 1 : 0, forKey: "pk_orient")
        orientGen += 1
        applyOrientation(portrait: portrait, gen: orientGen, attempt: 0)

        // 转屏结束后把新视口推给网页（多点几次，部分机型转屏回调来得晚）
        for t in [0.15, 0.4, 0.8, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                self.webView.frame = self.view.bounds
                self.pushViewportToPage()
            }
        }
    }

    /// 一次性把方向拧过去：窗口级掩码 + 几何更新请求；系统偶尔会忽略第一次请求，所以失败就错开重试
    private func applyOrientation(portrait: Bool, gen: Int, attempt: Int) {
        guard gen == orientGen else { return }
        PKOrientation.portrait = portrait

        if #available(iOS 16.0, *) { setNeedsUpdateOfSupportedInterfaceOrientations() }
        UIViewController.attemptRotationToDeviceOrientation()

        guard #available(iOS 16.0, *) else { return }
        guard let scene = activeScene() else { return }
        // 请求一个“具体方向”比请求掩码更管用；横屏时保留当前那一侧，避免莫名翻转 180°
        var target: UIInterfaceOrientationMask = .portrait
        if !portrait {
            let cur = scene.interfaceOrientation
            target = (cur == .landscapeLeft) ? .landscapeLeft : .landscapeRight
        }
        if portrait && scene.interfaceOrientation == .portrait { return }
        if !portrait && scene.interfaceOrientation.isLandscape { return }

        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { [weak self] err in
            guard let self = self, gen == self.orientGen else { return }
            if attempt < 4 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    self.applyOrientation(portrait: portrait, gen: gen, attempt: attempt + 1)
                }
            } else {
                print("[orient] 转屏失败:", err)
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
        // 页面自己的脚本可能会覆盖 AndroidNet，这里再装一次（联机必须用本机 TCP/UDP 实现）
        webView.evaluateJavaScript("window.__pkInstallNet&&window.__pkInstallNet();", completionHandler: nil)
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
      window.__pkNetImpl = {
        info: function () {
          var r = rpc('netInfo', []);
          if (typeof r === 'string') { try { r = JSON.parse(r); } catch (e) { r = null; } }
          return r || { ips: [], bt: false, btOn: false, btPerm: false, lanPerm: true, web: 0 };
        },
        lanRequest: function () { rpc('netLanPerm', []); },
        btRequest: function () { rpc('netBtPerm', []); },
        btEnable: function () { rpc('netBtEnable', []); },
        btDiscoverable: function (sec) { rpc('netBtVis', [sec || 300]); },
        hostStart: function (kind, name) { rpc('netHostStart', [kind || 'lan', name || '']); },
        hostClose: function (kind) { rpc('netHostClose', [kind || 'lan']); },
        hostStop: function () { rpc('netHostStop', []); },
        hostSend: function (cid, msg) { rpc('netHostSend', [String(cid), String(msg)]); },
        hostKick: function (cid) { rpc('netHostKick', [String(cid)]); },
        discover: function (kind) { rpc('netDiscover', [kind || 'lan']); },
        connect: function (kind, addr) { rpc('netConnect', [kind || 'lan', String(addr)]); },
        clientSend: function (msg) { rpc('netClientSend', [String(msg)]); },
        clientClose: function () { rpc('netClientClose', []); },
        clientBye: function (msg) { rpc('netClientBye', [String(msg)]); },
        start: function () { return 1; },
        stop: function () { rpc('netHostStop', []); },
        scan: function () { rpc('netDiscover', ['lan']); },
        send: function (msg) { rpc('netClientSend', [String(msg)]); },
        list: function () { return ''; }
      };
      window.__pkInstallNet = function () { window.AndroidNet = window.__pkNetImpl; };
      window.__pkInstallNet();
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
        case "netInfo":
            result = PKNet.shared.infoJSON()
        case "netLanPerm":
            let js = "window.__pkLanPerm&&window.__pkLanPerm(true);"
            DispatchQueue.main.async { [weak self] in self?.webView?.evaluateJavaScript(js, completionHandler: nil) }
            result = NSNull()
        case "netBtPerm":
            PKNet.shared.setupBle()
            PKBle.shared.boot()
            PKNet.shared.emit(["t": "perm", "ok": true])
            result = NSNull()
        case "netBtEnable":
            PKNet.shared.setupBle()
            PKBle.shared.whenOn(timeout: 3.0) { on in
                PKNet.shared.emit(["t": "bt_on", "ok": on])
                if !on {
                    let st = PKBle.shared.stateText
                    if st == "denied" {
                        PKNet.shared.emit(["t": "error", "msg": "没有蓝牙权限：到 设置 → 隐私与安全性 → 蓝牙 里打开"])
                    } else if st == "off" {
                        PKNet.shared.emit(["t": "error", "msg": "蓝牙没打开：到控制中心把蓝牙开起来"])
                    } else {
                        PKNet.shared.emit(["t": "error", "msg": "蓝牙没有就绪，稍后再试一次"])
                    }
                }
            }
            result = NSNull()
        case "netBtVis":
            PKNet.shared.setupBle()
            let sec = i(0) > 0 ? i(0) : 300
            PKBle.shared.whenOn(timeout: 3.0) { on in
                if on { PKBle.shared.startAdvertise(name: "") }
                PKNet.shared.emit(["t": "bt_visible", "ok": on, "sec": on ? sec : 0])
            }
            result = NSNull()
        case "netHostStart":
            PKNet.shared.hostStart(kind: s(0), name: s(1))
            result = NSNull()
        case "netHostClose":
            PKNet.shared.hostClose(kind: s(0))
            result = NSNull()
        case "netHostStop":
            PKNet.shared.hostStop()
            result = NSNull()
        case "netHostSend":
            PKNet.shared.hostSend(cid: s(0), msg: s(1))
            result = NSNull()
        case "netHostKick":
            PKNet.shared.hostKick(cid: s(0))
            result = NSNull()
        case "netDiscover":
            PKNet.shared.discover(kind: s(0))
            result = NSNull()
        case "netConnect":
            PKNet.shared.connect(kind: s(0), addr: s(1))
            result = NSNull()
        case "netClientSend":
            PKNet.shared.clientSend(s(0))
            result = NSNull()
        case "netClientClose":
            PKNet.shared.clientClose()
            result = NSNull()
        case "netClientBye":
            PKNet.shared.clientBye(s(0))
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

// MARK: - 联机（对应安卓 AndroidNet：热点/WiFi 走 TCP 47231 + UDP 广播 47232）
/// 安卓端协议：房主 TCP 监听 47231（行分帧 JSON + '\n'），每秒往 UDP 47232 广播 "PKHOLDEM1|房间名|端口"；
/// 客人在 47232 被动收 16 秒。这里用 Network.framework 做 TCP、BSD socket 做广播收发，事件经 window.__pkNet 回传。
final class PKNet {

    static let shared = PKNet()

    weak var webView: WKWebView?

    private let q = DispatchQueue(label: "pk.net")
    private let lk = NSLock()

    private let TCP_PORTS = [47231, 47233, 47234, 47235, 47236, 47237]
    private let UDP_PORT: UInt16 = 47232
    private let SCAN_SEC: Double = 16
    private let RECV_TIMEOUT: Double = 30

    private final class Peer {
        let conn: NWConnection
        var last = Date()
        var buf = Data()
        init(_ c: NWConnection) { conn = c }
    }

    private var listener: NWListener?
    private var tcpPort = 0
    private var hostName = "玩家"
    private var kinds: Set<String> = []
    private var peers: [Int: Peer] = [:]
    private var seq = 0
    private var beacon: DispatchSourceTimer?
    private var sweeper: DispatchSourceTimer?
    private var ipCache: (Date, [String]) = (.distantPast, [])

    private var scanSock: Int32 = -1
    private var seenAddr: [String: Int] = [:]

    private var cconn: NWConnection?
    private var cAlive = false
    private var cToken = UUID()
    private var cTimeout: DispatchWorkItem?
    private var cKind = "lan"
    private var bleWired = false

    // MARK: 蓝牙通道接线（BLE 事件 → JS）

    func setupBle() {
        if bleWired { return }
        bleWired = true
        let b = PKBle.shared
        b.onHostJoin = { [weak self] id in self?.emit(["t": "join", "id": id]) }
        b.onHostLine = { [weak self] id, line in self?.emit(["t": "msg", "id": id, "data": line]) }
        b.onHostLeave = { [weak self] id, why in self?.emit(["t": "leave", "id": id, "why": why]) }
        b.onFound = { [weak self] addr, name in
            self?.emit(["t": "found", "kind": "bt", "addr": addr, "name": name, "paired": true])
        }
        b.onScanEnd = { [weak self] in self?.emit(["t": "discover_end", "kind": "bt"]) }
        b.onConnected = { [weak self] in
            guard let self = self else { return }
            self.cKind = "bt"
            self.cAlive = true
            self.emit(["t": "connected"])
        }
        b.onConnectFail = { [weak self] msg in self?.emit(["t": "connect_fail", "msg": msg]) }
        b.onClientLine = { [weak self] line in self?.emit(["t": "cmsg", "data": line]) }
        b.onClientLost = { [weak self] why in
            guard let self = self else { return }
            self.cAlive = false
            self.emit(["t": "disconnected", "why": why])
        }
    }

    // MARK: 事件回 JS

    func emit(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return }
        let js = "window.__pkNet&&window.__pkNet(\(s));"
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func infoJSON() -> String {
        setupBle()
        let d: [String: Any] = [
            "ips": localIPs(),
            "bt": true,
            "btOn": PKBle.shared.isOn,
            "btPerm": true,
            "lanPerm": true,
            "web": 0
        ]
        guard let j = try? JSONSerialization.data(withJSONObject: d),
              let s = String(data: j, encoding: .utf8) else { return "{}" }
        return s
    }

    // MARK: 网卡

    private func localIPs() -> [String] {
        if Date().timeIntervalSince(ipCache.0) < 3 { return ipCache.1 }
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = ptr {
                let f = cur.pointee
                if let a = f.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) {
                    let nm = String(cString: f.ifa_name)
                    if !(nm == "lo0" || nm.hasPrefix("utun") || nm.hasPrefix("ipsec")) {
                        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                            let ip = String(cString: host)
                            if !ip.isEmpty, ip != "0.0.0.0", !out.contains(ip) { out.append(ip) }
                        }
                    }
                }
                ptr = f.ifa_next
            }
            freeifaddrs(ifaddr)
        }
        ipCache = (Date(), out)
        return out
    }

    private func broadcastAddrs() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = ptr {
                let f = cur.pointee
                if let a = f.ifa_addr, let m = f.ifa_netmask, a.pointee.sa_family == UInt8(AF_INET) {
                    let nm = String(cString: f.ifa_name)
                    if !(nm == "lo0" || nm.hasPrefix("utun") || nm.hasPrefix("ipsec")) {
                        var ip = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                        var mask = m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                        ip = UInt32(bigEndian: ip); mask = UInt32(bigEndian: mask)
                        let bc = (ip & mask) | (~mask & 0xFFFF_FFFF)
                        let s = "\( (bc >> 24) & 0xFF ).\( (bc >> 16) & 0xFF ).\( (bc >> 8) & 0xFF ).\( bc & 0xFF )"
                        if !out.contains(s) { out.append(s) }
                    }
                }
                ptr = f.ifa_next
            }
            freeifaddrs(ifaddr)
        }
        return out
    }

    // MARK: 房主

    func hostStart(kind: String, name: String) {
        setupBle()
        if kind == "bt" {
            q.async {
                self.kinds.insert("bt")
                let n = name.isEmpty ? "玩家" : name
                self.hostName = n
                PKBle.shared.startAdvertise(name: n)
                self.emit(["t": "host_ready", "kind": "bt", "ips": self.localIPs(), "web": 0, "name": n])
            }
            return
        }
        q.async {
            if self.listener != nil {
                self.kinds.insert(kind)
                if !name.isEmpty { self.hostName = name }
                self.emit(["t": "host_ready", "kind": kind, "ips": self.localIPs(), "web": 0, "name": self.hostName])
                return
            }
            self.hostName = name.isEmpty ? "玩家" : name
            self.tryListen(index: 0, kind: kind)
        }
    }

    private func tryListen(index: Int, kind: String) {
        guard index < TCP_PORTS.count else {
            emit(["t": "error", "msg": "端口都被占用了，开不了房间"])
            return
        }
        guard let p = NWEndpoint.Port(rawValue: UInt16(TCP_PORTS[index])) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        do {
            let l = try NWListener(using: params, on: p)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { [weak self] st in
                guard let self = self else { return }
                switch st {
                case .ready:
                    self.tcpPort = self.TCP_PORTS[index]
                    self.kinds.insert(kind)
                    self.startBeacon()
                    self.startSweep()
                    self.emit(["t": "host_ready", "kind": kind, "ips": self.localIPs(), "web": 0, "name": self.hostName])
                case .failed:
                    if self.tcpPort == 0 {
                        self.listener = nil
                        self.tryListen(index: index + 1, kind: kind)
                    } else {
                        self.hostStop()
                        self.emit(["t": "host_closed", "kind": kind])
                    }
                default:
                    break
                }
            }
            listener = l
            l.start(queue: q)
        } catch {
            tryListen(index: index + 1, kind: kind)
        }
    }

    private func accept(_ conn: NWConnection) {
        seq += 1
        let id = seq
        let peer = Peer(conn)
        peers[id] = peer
        conn.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.emit(["t": "join", "id": id])
            case .failed, .cancelled:
                self.dropPeer(id, why: "连接断开")
            default:
                break
            }
        }
        conn.start(queue: q)
        pumpHost(id)
    }

    private func pumpHost(_ id: Int) {
        guard let peer = peers[id] else { return }
        peer.conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, err in
            guard let self = self, let peer = self.peers[id] else { return }
            peer.last = Date()
            if let d = data, !d.isEmpty {
                peer.buf.append(d)
                let nl = Data([0x0A])
                while let r = peer.buf.range(of: nl) {
                    let chunk = peer.buf.subdata(in: peer.buf.startIndex..<r.lowerBound)
                    peer.buf.removeSubrange(peer.buf.startIndex...r.lowerBound)
                    var line = String(data: chunk, encoding: .utf8) ?? ""
                    if line.hasSuffix("\r") { line.removeLast() }
                    if line.isEmpty || line == "\u{01}" { continue }
                    self.emit(["t": "msg", "id": id, "data": line])
                }
                if peer.buf.count > 8 * 1024 * 1024 { peer.buf = Data() }
            }
            if isDone || err != nil {
                self.dropPeer(id, why: "连接断开")
                return
            }
            self.pumpHost(id)
        }
    }

    private func dropPeer(_ id: Int, why: String) {
        guard let p = peers.removeValue(forKey: id) else { return }
        p.conn.cancel()
        emit(["t": "leave", "id": id, "why": why])
    }

    func hostSend(cid: String, msg: String) {
        setupBle()
        if let id = Int(cid), id >= 1000 {
            PKBle.shared.hostSend(id: id, line: msg)
            return
        }
        q.async {
            guard let id = Int(cid), let p = self.peers[id] else { return }
            let data = Data((msg + "\n").utf8)
            p.conn.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    func hostKick(cid: String) {
        setupBle()
        if let id = Int(cid), id >= 1000 {
            PKBle.shared.kick(id: id)
            return
        }
        q.async {
            guard let id = Int(cid), let p = self.peers.removeValue(forKey: id) else { return }
            p.conn.send(content: Data("{\"t\":\"kick\"}\n".utf8), completion: .contentProcessed { _ in })
            self.q.asyncAfter(deadline: .now() + 0.2) { p.conn.cancel() }
        }
    }

    func hostClose(kind: String) {
        q.async {
            self.kinds.remove(kind)
            if kind == "bt" { PKBle.shared.stopAdvertise() }
            self.emit(["t": "host_closed", "kind": kind])
            if self.kinds.isEmpty { self.stopHost() }
        }
    }

    func hostStop() {
        q.async { self.stopHost() }
    }

    private func stopHost() {
        PKBle.shared.stopAdvertise()
        beacon?.cancel(); beacon = nil
        sweeper?.cancel(); sweeper = nil
        listener?.cancel(); listener = nil
        tcpPort = 0
        kinds.removeAll()
        let ids = Array(peers.keys)
        for id in ids { dropPeer(id, why: "房主关闭了房间") }
    }

    private func startSweep() {
        guard sweeper == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let now = Date()
            let dead = self.peers.filter { now.timeIntervalSince($0.value.last) > self.RECV_TIMEOUT }.map { $0.key }
            for id in dead { self.dropPeer(id, why: "长时间没有响应") }
        }
        sweeper = t
        t.resume()
    }

    // MARK: 广播

    private func startBeacon() {
        guard beacon == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 1.0)
        t.setEventHandler { [weak self] in self?.sendBeacon() }
        beacon = t
        t.resume()
    }

    private func sendBeacon() {
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return }
        defer { close(sock) }
        var on: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        var name = hostName.replacingOccurrences(of: "|", with: " ")
        name = name.replacingOccurrences(of: "\n", with: " ")
        if name.isEmpty { name = "玩家" }
        let text = "PKHOLDEM1|\(name)|\(tcpPort)"
        guard let data = text.data(using: .utf8) else { return }
        var targets = ["255.255.255.255"]
        for b in broadcastAddrs() where !targets.contains(b) { targets.append(b) }
        for ip in targets {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UDP_PORT.bigEndian
            inet_pton(AF_INET, ip, &addr.sin_addr)
            _ = withUnsafePointer(to: &addr) { p -> Int in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                    data.withUnsafeBytes { buf -> Int in
                        Int(sendto(sock, buf.baseAddress, data.count, 0, sp, socklen_t(MemoryLayout<sockaddr_in>.size)))
                    }
                }
            }
        }
    }

    // MARK: 搜索

    func discover(kind: String) {
        setupBle()
        if kind == "bt" {
            PKBle.shared.startScan(sec: 10)
            return
        }
        q.async {
            if self.scanSock >= 0 { close(self.scanSock); self.scanSock = -1 }
            let sock = socket(AF_INET, SOCK_DGRAM, 0)
            guard sock >= 0 else {
                self.emit(["t": "discover_end", "kind": kind])
                return
            }
            var on: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = self.UDP_PORT.bigEndian
            addr.sin_addr.s_addr = inet_addr("0.0.0.0")
            let br = withUnsafePointer(to: &addr) { p -> Int32 in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                    bind(sock, sp, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if br != 0 {
                close(sock)
                self.emit(["t": "error", "msg": "搜索端口被占用，先关掉再试一次"])
                self.emit(["t": "discover_end", "kind": kind])
                return
            }
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            self.lk.lock(); self.scanSock = sock; self.seenAddr = [:]; self.lk.unlock()
            let deadline = Date().addingTimeInterval(self.SCAN_SEC)
            DispatchQueue.global(qos: .userInitiated).async {
                var buf = [UInt8](repeating: 0, count: 4096)
                while Date() < deadline {
                    self.lk.lock(); let cur = self.scanSock; self.lk.unlock()
                    if cur != sock { break }
                    var from = sockaddr_in()
                    var flen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = withUnsafeMutablePointer(to: &from) { p -> Int in
                        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                            Int(recvfrom(sock, &buf, buf.count, 0, sp, &flen))
                        }
                    }
                    if n <= 0 { continue }
                    guard let text = String(bytes: buf[0..<n], encoding: .utf8) else { continue }
                    let parts = text.components(separatedBy: "|")
                    guard parts.count >= 1, parts[0] == "PKHOLDEM1" else { continue }
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    var a = from.sin_addr
                    inet_ntop(AF_INET, &a, &host, socklen_t(NI_MAXHOST))
                    let ip = String(cString: host)
                    if ip.isEmpty || ip == "127.0.0.1" { continue }
                    let name = parts.count > 1 ? parts[1] : ip
                    let port = parts.count > 2 ? (Int(parts[2]) ?? 0) : 0
                    self.lk.lock()
                    let last = self.seenAddr[ip] ?? 0
                    let now = Int(Date().timeIntervalSince1970)
                    if now - last < 1 { self.lk.unlock(); continue }
                    self.seenAddr[ip] = now
                    self.lk.unlock()
                    let addrText = (port != 0 && port != 47231) ? "\(ip):\(port)" : ip
                    self.emit(["t": "found", "kind": kind, "addr": addrText, "name": name, "paired": false])
                }
                self.lk.lock()
                if self.scanSock == sock { self.scanSock = -1; close(sock) }
                self.lk.unlock()
                self.emit(["t": "discover_end", "kind": kind])
            }
        }
    }

    // MARK: 客人

    func connect(kind: String, addr: String) {
        setupBle()
        if kind == "bt" {
            q.async {
                self.closeClient(quiet: true)
                self.cKind = "bt"
                self.cAlive = false
                PKBle.shared.connect(addr: addr.trimmingCharacters(in: .whitespaces))
            }
            return
        }
        q.async {
            self.closeClient(quiet: true)
            self.cKind = "lan"
            var host = addr.trimmingCharacters(in: .whitespaces)
            host = host.replacingOccurrences(of: "http://", with: "")
            host = host.replacingOccurrences(of: "https://", with: "")
            if host.hasSuffix("/") { host.removeLast() }
            var port = 0
            if let i = host.firstIndex(of: ":") {
                port = Int(host[host.index(after: i)...]) ?? 0
                host = String(host[host.startIndex..<i])
            }
            if port == 0 { port = 47231 }
            if host.isEmpty || UInt16(port) == nil {
                self.emit(["t": "connect_fail", "msg": "地址不对：\(addr)"])
                return
            }
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            guard let p = NWEndpoint.Port(rawValue: UInt16(port)) else { return }
            let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: params)
            self.cconn = c
            let token = UUID()
            self.cToken = token
            self.cAlive = false
            let to = DispatchWorkItem { [weak self] in
                guard let self = self, self.cToken == token, !self.cAlive else { return }
                c.cancel()
                self.cconn = nil
                self.emit(["t": "connect_fail", "msg": "连接超时：\(host):\(port)"])
            }
            self.cTimeout = to
            self.q.asyncAfter(deadline: .now() + 6, execute: to)
            c.stateUpdateHandler = { [weak self] st in
                guard let self = self, self.cToken == token else { return }
                switch st {
                case .ready:
                    self.cAlive = true
                    self.cTimeout?.cancel()
                    self.emit(["t": "connected"])
                    self.pumpClient(c)
                case .failed:
                    self.cTimeout?.cancel()
                    if self.cAlive {
                        self.cAlive = false
                        self.cconn = nil
                        self.emit(["t": "disconnected", "why": "连接断开"])
                    } else {
                        self.cconn = nil
                        self.emit(["t": "connect_fail", "msg": "连不上 \(host)：确认对方开着房间，而且两台设备在同一个 WiFi / 热点"])
                    }
                case .cancelled:
                    if self.cAlive {
                        self.cAlive = false
                        self.emit(["t": "disconnected", "why": "连接断开"])
                    }
                default:
                    break
                }
            }
            c.start(queue: self.q)
        }
    }

    private func pumpClient(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, err in
            guard let self = self else { return }
            if let d = data, !d.isEmpty {
                var buf = d
                let nl = Data([0x0A])
                while let r = buf.range(of: nl) {
                    let chunk = buf.subdata(in: buf.startIndex..<r.lowerBound)
                    buf.removeSubrange(buf.startIndex...r.lowerBound)
                    var line = String(data: chunk, encoding: .utf8) ?? ""
                    if line.hasSuffix("\r") { line.removeLast() }
                    if line.isEmpty || line == "\u{01}" { continue }
                    self.emit(["t": "cmsg", "data": line])
                }
            }
            if isDone || err != nil {
                if self.cAlive {
                    self.cAlive = false
                    self.cconn = nil
                    self.emit(["t": "disconnected", "why": "与房主的连接断开了"])
                }
                return
            }
            self.pumpClient(c)
        }
    }

    func clientSend(_ msg: String) {
        if cKind == "bt" {
            PKBle.shared.clientSend(line: msg)
            return
        }
        q.async {
            guard let c = self.cconn, self.cAlive else { return }
            c.send(content: Data((msg + "\n").utf8), completion: .contentProcessed { _ in })
        }
    }

    func clientBye(_ msg: String) {
        if cKind == "bt" {
            let bye = msg.isEmpty ? "{\"t\":\"bye\"}" : msg
            PKBle.shared.clientBye(bye)
            cAlive = false
            return
        }
        q.async {
            guard let c = self.cconn else { return }
            let bye = msg.isEmpty ? "{\"t\":\"bye\"}" : msg
            c.send(content: Data((bye + "\n").utf8), completion: .contentProcessed { _ in })
            self.q.asyncAfter(deadline: .now() + 0.15) { c.cancel() }
            self.cconn = nil
            self.cAlive = false
        }
    }

    func clientClose() {
        if cKind == "bt" {
            PKBle.shared.clientClose(quiet: true)
            cAlive = false
            return
        }
        q.async { self.closeClient(quiet: true) }
    }

    private func closeClient(quiet: Bool) {
        cTimeout?.cancel()
        cToken = UUID()          // 让旧的 stateUpdateHandler 失效
        if let c = cconn {
            c.stateUpdateHandler = nil
            c.cancel()
        }
        let was = cAlive
        cconn = nil
        cAlive = false
        if was && !quiet { emit(["t": "disconnected", "why": "已离开房间"]) }
    }
}
