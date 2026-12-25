import UIKit
import WebKit

final class WebViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private var webView: WKWebView!
    private let speech = NativeSpeech()
    private let homeHost = "speakdaily-qwen.app.workbuddy.host"
    private let startURL = URL(string: "https://speakdaily-qwen.app.workbuddy.host/?sharecode=TICEGSSDSN")!

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.973, green: 0.965, blue: 0.937, alpha: 1)

        let controller = WKUserContentController()
        controller.add(self, name: "miaSpeech")
        controller.addUserScript(WKUserScript(source: Self.speechShim, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = view.backgroundColor
        webView.scrollView.backgroundColor = view.backgroundColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        speech.attach(webView: webView)
        NativeSpeech.configurePlaybackSession()
        webView.load(URLRequest(url: startURL))
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .darkContent }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "miaSpeech", let body = message.body as? [String: Any] else { return }
        let command = body["cmd"] as? String ?? ""
        switch command {
        case "start":
            let lang = body["lang"] as? String ?? "en-US"
            let continuous = body["continuous"] as? Bool ?? true
            speech.start(lang: lang, continuous: continuous)
        case "stop":
            speech.stop()
        case "abort":
            speech.abort()
        default:
            break
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let host = navigationAction.request.url?.host, host == homeHost {
            decisionHandler(.allow)
            return
        }
        if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    @available(iOS 15.0, *)
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.grant)
    }

    private static let speechShim = """
    (function () {
      window.SpeakDailyNative = true;
      var current = null;

      function post(message) {
        try {
          window.webkit.messageHandlers.miaSpeech.postMessage(message);
          return true;
        } catch (error) {
          return false;
        }
      }

      function fail(session, code) {
        if (session && typeof session.onerror === "function") {
          session.onerror({ error: code || "audio-capture", message: "" });
        }
        if (current === session) current = null;
        if (session && typeof session.onend === "function") session.onend({});
      }

      window.__miaNativeSpeechEvent = function (event) {
        var session = current;
        if (!session || !event) return;
        if (event.type === "start") {
          if (typeof session.onstart === "function") session.onstart({});
        } else if (event.type === "audiostart") {
          if (typeof session.onaudiostart === "function") session.onaudiostart({});
        } else if (event.type === "result") {
          var item = {
            0: { transcript: event.text || "", confidence: typeof event.confidence === "number" ? event.confidence : 0.9 },
            length: 1,
            isFinal: Boolean(event.isFinal)
          };
          if (typeof session.onresult === "function") {
            session.onresult({ results: [item], resultIndex: 0 });
          }
        } else if (event.type === "error") {
          if (typeof session.onerror === "function") {
            session.onerror({ error: event.error || "audio-capture", message: event.message || "" });
          }
        } else if (event.type === "end") {
          current = null;
          if (typeof session.onend === "function") session.onend({});
        }
      };

      function NativeSpeechRecognition() {
        this.lang = "en-US";
        this.continuous = true;
        this.interimResults = true;
        this.maxAlternatives = 1;
        this.onresult = null;
        this.onerror = null;
        this.onend = null;
        this.onstart = null;
        this.onaudiostart = null;
      }

      NativeSpeechRecognition.prototype.start = function () {
        current = this;
        var started = post({
          cmd: "start",
          lang: this.lang || "en-US",
          continuous: Boolean(this.continuous),
          interim: Boolean(this.interimResults)
        });
        if (!started) {
          var self = this;
          setTimeout(function () { fail(self, "not-allowed"); }, 0);
        }
      };

      NativeSpeechRecognition.prototype.stop = function () {
        if (current !== this) return;
        post({ cmd: "stop" });
      };

      NativeSpeechRecognition.prototype.abort = function () {
        if (current !== this) return;
        post({ cmd: "abort" });
      };

      window.SpeechRecognition = NativeSpeechRecognition;
      window.webkitSpeechRecognition = NativeSpeechRecognition;
    })();
    """
}
