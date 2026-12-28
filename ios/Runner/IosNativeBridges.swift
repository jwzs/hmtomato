import Flutter
import Foundation
import UIKit

// MARK: - 屏幕常亮桥 (fqapp/ios_screen)

final class IosScreenBridge {
  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "fqapp/ios_screen", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "setKeepScreenOn" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any] ?? [:]
      let on = args["on"] as? Bool ?? false
      DispatchQueue.main.async {
        UIApplication.shared.isIdleTimerDisabled = on
        result(nil)
      }
    }
  }
}

// MARK: - 嵌入式 CPython 桥 (juhe/pybridge)

final class IosPyBridge {
  private static let queue = DispatchQueue(
    label: "fqapp.ios.pybridge",
    qos: .userInitiated,
    attributes: .concurrent
  )

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "juhe/pybridge", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "status":
        queue.async {
          let available = IosPyRuntime.isAvailable()
          let payload: [String: Any] = available
            ? ["available": true, "python": IosPyRuntime.pythonVersion()]
            : ["available": false, "python": "", "detail": IosPyRuntime.lastErrorMessage()]
          let json = encodeJson(payload) ?? "{\"available\":false}"
          DispatchQueue.main.async { result(json) }
        }
      case "validate":
        guard let source = args["source"] as? String else {
          result(FlutterError(code: "invalid_argument", message: "缺少蜘蛛源码", details: nil))
          return
        }
        runHost(result: result, function: "validate_source_json", args: [source])
      case "call":
        guard let path = args["path"] as? String,
              let request = args["request"] as? String
        else {
          result(FlutterError(code: "invalid_argument", message: "缺少蜘蛛路径或请求", details: nil))
          return
        }
        runHost(result: result, function: "handle", args: [path, request])
      case "runScript":
        guard let source = args["source"] as? String else {
          result(FlutterError(code: "invalid_argument", message: "缺少脚本源码", details: nil))
          return
        }
        let name = args["name"] as? String ?? "script.py"
        let workDir = args["workDir"] as? String ?? ""
        let scriptArgs = encodeJson(args["args"] as? [String] ?? []) ?? "[]"
        let extraPaths = encodeJson(args["extraPaths"] as? [String] ?? []) ?? "[]"
        let logFile = args["logFile"] as? String ?? ""
        runHost(
          result: result,
          function: "run_generic_script_json",
          args: [name, source, workDir, scriptArgs, extraPaths, logFile]
        )
      case "dispose":
        guard let path = args["path"] as? String else {
          result(FlutterError(code: "invalid_argument", message: "缺少蜘蛛路径", details: nil))
          return
        }
        runHost(result: result, function: "dispose", args: [path])
      case "disposeAll":
        runHost(result: result, function: "dispose_all", args: [])
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func runHost(
    result: @escaping FlutterResult,
    function: String,
    args: [String]
  ) {
    queue.async {
      do {
        let out = try IosPyRuntime.callModule(
          "py_spider_host",
          function: function,
          args: args
        )
        DispatchQueue.main.async { result(out) }
      } catch {
        let message = error.localizedDescription.isEmpty
          ? IosPyRuntime.lastErrorMessage()
          : error.localizedDescription
        DispatchQueue.main.async {
          result(FlutterError(code: "py_runtime_error", message: message, details: nil))
        }
      }
    }
  }

  static func cfFetchSync(
    url: String,
    headersJson: String,
    method: String,
    body: String
  ) -> String? {
    return try? IosPyRuntime.callModule(
      "py_spider_host",
      function: "cf_fetch",
      args: [url, headersJson, method, body]
    )
  }

  static func cfFetchBytesSync(url: String, headersJson: String) -> String? {
    return try? IosPyRuntime.callModule(
      "py_spider_host",
      function: "cf_fetch_bytes",
      args: [url, headersJson]
    )
  }

  static func htmlSelectSync(function: String, argJson: String) -> String? {
    return try? IosPyRuntime.callModule(
      "ios_py_shims",
      function: function,
      args: [argJson]
    )
  }

  private static func encodeJson(_ object: Any) -> String? {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object)
    else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

// MARK: - 取流过盾桥 (fqapp/cf_fetch)

final class IosCfFetchBridge {
  private static let queue = DispatchQueue(
    label: "fqapp.ios.cffetch",
    qos: .userInitiated,
    attributes: .concurrent
  )

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "fqapp/cf_fetch", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "fetch" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any] ?? [:]
      guard let url = args["url"] as? String, !url.isEmpty else {
        result(nil)
        return
      }
      let headers = args["headers"] as? String ?? "{}"
      queue.async {
        let out = IosPyBridge.cfFetchBytesSync(url: url, headersJson: headers)
        DispatchQueue.main.async { result(out) }
      }
    }
  }
}

// MARK: - QuickJS 原生桥 (juhe/quickjs)

final class IosQuickJSBridge {
  private static let queue = DispatchQueue(
    label: "fqapp.ios.quickjs",
    qos: .userInitiated,
    attributes: .concurrent
  )
  private static let concurrencyGate = DispatchSemaphore(value: 3)
  private static var callbacksInstalled = false
  private static let installLock = NSLock()

  private static let defaultUA =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

  static func register(messenger: FlutterBinaryMessenger) {
    installCallbacksOnce()
    let channel = FlutterMethodChannel(name: "juhe/quickjs", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "status":
        result("{\"available\":true,\"engine\":\"QuickJS 2024-01-13 (iOS)\"}")
      case "eval":
        guard let script = args["script"] as? String else {
          result(FlutterError(code: "invalid_argument", message: "缺少 JS 脚本", details: nil))
          return
        }
        let timeoutMs = (args["timeoutMs"] as? NSNumber)?.int32Value ?? 10000
        queue.async {
          concurrencyGate.wait()
          defer { concurrencyGate.signal() }
          let rawPtr = script.withCString { cScript in
            huoyi_qjs_eval(cScript, timeoutMs)
          }
          let output: String
          if let rawPtr {
            output = String(cString: rawPtr)
            huoyi_qjs_free(rawPtr)
          } else {
            output = "{\"ok\":false,\"error\":\"QuickJS eval returned null\"}"
          }
          DispatchQueue.main.async { result(output) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func installCallbacksOnce() {
    installLock.lock()
    defer { installLock.unlock() }
    guard !callbacksInstalled else { return }
    callbacksInstalled = true

    huoyi_qjs_set_fetch { rawUrl in
      guard let rawUrl else { return nil }
      let url = String(cString: rawUrl)
      guard let body = IosQuickJSBridge.httpFetch(url: url) else { return nil }
      return strdup(body)
    }

    huoyi_qjs_set_request { rawArg in
      guard let rawArg else { return strdup("") }
      let arg = String(cString: rawArg)
      let out = IosQuickJSBridge.httpRequest(argJson: arg)
      return strdup(out)
    }

    huoyi_qjs_set_pdfa { rawArg in
      guard let rawArg else { return strdup("[]") }
      let arg = String(cString: rawArg)
      let out = IosPyBridge.htmlSelectSync(function: "pdfa_json", argJson: arg) ?? "[]"
      return strdup(out)
    }

    huoyi_qjs_set_pdfh { rawArg in
      guard let rawArg else { return strdup("") }
      let arg = String(cString: rawArg)
      let out = IosPyBridge.htmlSelectSync(function: "pdfh_json", argJson: arg) ?? ""
      return strdup(out)
    }

    huoyi_qjs_set_pd { rawArg in
      guard let rawArg else { return strdup("") }
      let arg = String(cString: rawArg)
      let out = IosPyBridge.htmlSelectSync(function: "pd_json", argJson: arg) ?? ""
      return strdup(out)
    }
  }

  private static func looksLikeCfChallenge(_ body: String, status: Int) -> Bool {
    guard !body.isEmpty else { return false }
    let head = String(body.prefix(4000)).lowercased()
    return head.contains("just a moment")
      || head.contains("cf-chl")
      || head.contains("__cf_chl")
      || head.contains("challenge-platform")
      || head.contains("attention required")
      || ((status == 403 || status == 429 || status == 503) && head.contains("cloudflare"))
  }

  private static func decodeBody(_ data: Data, contentType: String?) -> String {
    var charsetName: String?
    if let ct = contentType,
       let regex = try? NSRegularExpression(pattern: "charset\\s*=\\s*[\"']?([a-zA-Z0-9_\\-]+)", options: .caseInsensitive),
       let match = regex.firstMatch(in: ct, range: NSRange(ct.startIndex..., in: ct)),
       let range = Range(match.range(at: 1), in: ct)
    {
      charsetName = String(ct[range]).lowercased()
    }
    if charsetName == nil {
      let headBytes = data.prefix(2048)
      if let latin = String(data: headBytes, encoding: .isoLatin1),
         let regex = try? NSRegularExpression(pattern: "charset\\s*=\\s*[\"']?([a-zA-Z0-9_\\-]+)", options: .caseInsensitive),
         let match = regex.firstMatch(in: latin, range: NSRange(latin.startIndex..., in: latin)),
         let range = Range(match.range(at: 1), in: latin)
      {
        charsetName = String(latin[range]).lowercased()
      }
    }
    if let name = charsetName,
       name == "gbk" || name == "gb2312" || name == "gb18030" || name == "gb_2312-80"
    {
      let cfEnc = CFStringEncodings.GB_18030_2000.rawValue
      let nsEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEnc))
      if let decoded = String(data: data, encoding: String.Encoding(rawValue: nsEnc)) {
        return decoded
      }
    }
    return String(data: data, encoding: .utf8)
      ?? String(data: data, encoding: .isoLatin1)
      ?? ""
  }

  private static func performSyncRequest(
    urlString: String,
    method: String,
    headers: [String: String],
    bodyData: Data?,
    timeoutSec: TimeInterval,
    maxBytes: Int,
    followRedirects: Bool
  ) -> (data: Data, status: Int, headers: [String: String], finalUrl: String)? {
    guard let url = URL(string: urlString) else { return nil }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
    req.httpMethod = method
    req.setValue(defaultUA, forHTTPHeaderField: "User-Agent")
    req.setValue("*/*", forHTTPHeaderField: "Accept")
    for (k, v) in headers {
      let lk = k.lowercased()
      if lk == "accept-encoding" || lk == "connection" || lk == "host" || lk == "content-length" {
        continue
      }
      req.setValue(v, forHTTPHeaderField: k)
    }
    if method != "GET" && method != "HEAD", let bodyData {
      req.httpBody = bodyData
    }

    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeoutSec
    config.timeoutIntervalForResource = timeoutSec
    let delegate = followRedirects ? nil : NoRedirectDelegate()
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    let sem = DispatchSemaphore(value: 0)
    var outData: Data?
    var outResp: HTTPURLResponse?
    let task = session.dataTask(with: req) { data, resp, _ in
      outData = data
      outResp = resp as? HTTPURLResponse
      sem.signal()
    }
    task.resume()
    if sem.wait(timeout: .now() + timeoutSec + 2) == .timedOut {
      task.cancel()
      return nil
    }
    guard let resp = outResp else { return nil }
    let data = outData ?? Data()
    if data.count > maxBytes { return nil }
    var respHeaders: [String: String] = [:]
    for (k, v) in resp.allHeaderFields {
      respHeaders["\(k)".lowercased()] = "\(v)"
    }
    return (data, resp.statusCode, respHeaders, resp.url?.absoluteString ?? urlString)
  }

  private static func httpFetch(url: String) -> String? {
    if let res = performSyncRequest(
      urlString: url,
      method: "GET",
      headers: [:],
      bodyData: nil,
      timeoutSec: 15,
      maxBytes: 8 * 1024 * 1024,
      followRedirects: true
    ) {
      let text = decodeBody(res.data, contentType: res.headers["content-type"])
      if !looksLikeCfChallenge(text, status: res.status) {
        return text
      }
    }
    if let cfRaw = IosPyBridge.cfFetchSync(url: url, headersJson: "{}", method: "GET", body: ""),
       let data = cfRaw.data(using: .utf8),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       json["blocked"] as? Bool != true,
       let body = json["body"] as? String
    {
      return body
    }
    return nil
  }

  private static func httpRequest(argJson: String) -> String {
    guard let data = argJson.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return "" }

    let isHope = obj["__hopeEnvelope"] as? Bool == true
    let url = obj["url"] as? String ?? ""
    if url.isEmpty {
      return isHope ? "{\"ok\":false,\"error\":\"缺少请求地址\",\"status\":0}" : ""
    }
    let rawMethod = (obj["method"] as? String ?? "GET").trimmingCharacters(in: .whitespacesAndNewlines)
    let method = rawMethod.isEmpty ? "GET" : rawMethod.uppercased()
    var headers: [String: String] = [:]
    if let rawHeaders = obj["headers"] as? [String: Any] {
      for (k, v) in rawHeaders { headers[k] = "\(v)" }
    }
    let binary = obj["binary"] as? Bool == true
    let followRedirects = obj["followRedirects"] as? Bool ?? true
    let limit = max(64 * 1024, min(32 * 1024 * 1024, (obj["limit"] as? NSNumber)?.intValue ?? (8 * 1024 * 1024)))
    let timeoutMs = max(1000, min(60000, (obj["timeoutMs"] as? NSNumber)?.intValue ?? 20000))
    let bodyData: Data?
    if let b64 = obj["bodyBase64"] as? String {
      bodyData = Data(base64Encoded: b64) ?? Data()
    } else if let bodyStr = obj["body"] as? String, !bodyStr.isEmpty {
      bodyData = bodyStr.data(using: .utf8)
    } else {
      bodyData = nil
    }

    if let res = performSyncRequest(
      urlString: url,
      method: method,
      headers: headers,
      bodyData: bodyData,
      timeoutSec: Double(timeoutMs) / 1000.0,
      maxBytes: limit,
      followRedirects: followRedirects
    ) {
      let bodyText = binary ? "" : decodeBody(res.data, contentType: res.headers["content-type"])
      let blocked = !binary && looksLikeCfChallenge(bodyText, status: res.status)
      if !blocked {
        if !isHope { return bodyText }
        var out: [String: Any] = [
          "ok": true,
          "status": res.status,
          "headers": res.headers,
          "body": bodyText,
          "url": res.finalUrl,
          "blocked": false,
        ]
        if binary {
          out["bodyBase64"] = res.data.base64EncodedString()
        }
        if let outData = try? JSONSerialization.data(withJSONObject: out),
           let outStr = String(data: outData, encoding: .utf8)
        {
          return outStr
        }
      }
    }

    // Fallback via Python cloudscraper if direct fetch failed or hit CF challenge.
    let headersJson: String
    if let hd = try? JSONSerialization.data(withJSONObject: headers),
       let hs = String(data: hd, encoding: .utf8)
    {
      headersJson = hs
    } else {
      headersJson = "{}"
    }
    let bodyStr = bodyData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    if let cfRaw = IosPyBridge.cfFetchSync(url: url, headersJson: headersJson, method: method, body: bodyStr),
       let cfData = cfRaw.data(using: .utf8),
       let cfJson = try? JSONSerialization.jsonObject(with: cfData) as? [String: Any],
       cfJson["blocked"] as? Bool != true
    {
      let body = cfJson["body"] as? String ?? ""
      if !isHope { return body }
      var out: [String: Any] = [
        "ok": true,
        "status": (cfJson["status"] as? NSNumber)?.intValue ?? 200,
        "headers": [String: String](),
        "body": binary ? "" : body,
        "url": url,
        "blocked": false,
      ]
      if binary {
        out["bodyBase64"] = Data(body.utf8).base64EncodedString()
      }
      if let outData = try? JSONSerialization.data(withJSONObject: out),
         let outStr = String(data: outData, encoding: .utf8)
      {
        return outStr
      }
    }

    return isHope ? "{\"ok\":false,\"error\":\"网络请求失败\",\"status\":0}" : ""
  }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
