import Foundation

/// 轻量线路熔断器：某条线路失败/超时后短时熔断，避免无代理或节点异常时反复空等超时
private actor EndpointCircuitBreaker {
    static let shared = EndpointCircuitBreaker()

    private var openUntil: [String: Date] = [:]
    private let cooldownSeconds: TimeInterval = 90

    func isAvailable(_ key: String) -> Bool {
        guard let until = openUntil[key] else { return true }
        if Date() >= until {
            openUntil.removeValue(forKey: key)
            return true
        }
        return false
    }

    func recordFailure(_ key: String) {
        openUntil[key] = Date().addingTimeInterval(cooldownSeconds)
    }

    func recordSuccess(_ key: String) {
        openUntil.removeValue(forKey: key)
    }
}

/// 多路免 Key 在线翻译引擎（连接复用 + 熔断保护 + 并发竞速 + 限流兜底）
enum MultiSourceTranslator {

    struct TargetLanguageOption {
        let code: String
        let title: String
    }

    static let targetLanguages: [TargetLanguageOption] = [
        TargetLanguageOption(code: "zh-CN", title: "简体中文"),
        TargetLanguageOption(code: "zh-TW", title: "繁體中文"),
        TargetLanguageOption(code: "en", title: "英语 (English)"),
        TargetLanguageOption(code: "ja", title: "日语 (日本語)")
    ]

    static var currentTargetLanguage: String {
        get { UserDefaults.standard.string(forKey: "target_language_code") ?? "zh-CN" }
        set { UserDefaults.standard.set(newValue, forKey: "target_language_code") }
    }

    // 复用长连接会话池，避免反复创建 URLSession 导致的内存与文件描述符泄漏
    private static let sharedDefaultSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.5
        cfg.timeoutIntervalForResource = 7.0
        cfg.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: cfg)
    }()

    private static let sharedDirectSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.2
        cfg.timeoutIntervalForResource = 5.0
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg)
    }()

    /// 批量翻译所有文本块，保持与输入数组 1:1 严格对齐
    static func translateBlocks(_ texts: [String], targetLang: String = currentTargetLanguage) async throws -> [String] {
        guard !texts.isEmpty else { return [] }

        var indicesToTranslate: [Int] = []
        var cleanInputs: [String] = []
        var results = texts

        for (i, raw) in texts.enumerated() {
            let oneLine = raw
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if shouldSkipTranslation(oneLine, targetLang: targetLang) {
                results[i] = oneLine
            } else {
                indicesToTranslate.append(i)
                cleanInputs.append(oneLine)
            }
        }

        guard !cleanInputs.isEmpty else { return results }

        // 1. 优先批量多路并发竞速
        if let fastBatch = try? await raceBatchTranslate(cleanInputs, targetLang: targetLang),
           fastBatch.count == cleanInputs.count {
            for (offset, originalIdx) in indicesToTranslate.enumerated() {
                let t = fastBatch[offset].trimmingCharacters(in: .whitespacesAndNewlines)
                results[originalIdx] = t.isEmpty ? cleanInputs[offset] : t
            }
            return results
        }

        // 2. 兜底：限流并发逐条翻译（最多 5 并发，防止大屏截屏触发 429 限流）
        let maxConcurrency = 5
        let individualTranslated = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var map: [Int: String] = [:]
            var nextIndex = 0

            while nextIndex < min(maxConcurrency, cleanInputs.count) {
                let offset = nextIndex
                let text = cleanInputs[offset]
                group.addTask {
                    let translated = try await raceTranslateText(text, targetLang: targetLang)
                    return (offset, translated.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                nextIndex += 1
            }

            for try await (offset, val) in group {
                map[offset] = val
                if nextIndex < cleanInputs.count {
                    let nextOffset = nextIndex
                    let text = cleanInputs[nextOffset]
                    group.addTask {
                        let translated = try await raceTranslateText(text, targetLang: targetLang)
                        return (nextOffset, translated.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    nextIndex += 1
                }
            }
            return map
        }

        for (offset, originalIdx) in indicesToTranslate.enumerated() {
            if let val = individualTranslated[offset], !val.isEmpty {
                results[originalIdx] = val
            }
        }
        return results
    }

    /// 判断纯数字/标点或无需翻译的文本（注意：繁體中文 zh-TW 不应跳过简体汉字）
    private static func shouldSkipTranslation(_ text: String, targetLang: String) -> Bool {
        if text.isEmpty { return true }
        let hasLetters = text.unicodeScalars.contains { CharacterSet.letters.contains($0) }
        if !hasLetters { return true }

        // 仅当目标语言为简体中文时，跳过纯汉字段落；繁體中文允许简体转繁
        if targetLang == "zh-CN" {
            var hasForeignLetter = false
            for s in text.unicodeScalars {
                let v = s.value
                if CharacterSet.letters.contains(s) {
                    let isHan = (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
                    if !isHan {
                        hasForeignLetter = true
                        break
                    }
                }
            }
            if !hasForeignLetter { return true }
        }
        return false
    }

    /// 批量多路竞速
    static func raceBatchTranslate(_ cleanInputs: [String], targetLang: String) async throws -> [String] {
        let tencentReady = await EndpointCircuitBreaker.shared.isAvailable("tencent")
        let allowTencent = (targetLang != "zh-TW") && tencentReady

        return try await withThrowingTaskGroup(of: [String].self, returning: [String].self) { group in
            // 线路 A：腾讯 TranSmart 原生数组接口（仅对非 zh-TW 且未熔断时启用）
            if allowTencent {
                group.addTask {
                    do {
                        let res = try await translateBatchViaTencent(cleanInputs, targetLang: targetLang)
                        await EndpointCircuitBreaker.shared.recordSuccess("tencent")
                        return res
                    } catch {
                        await EndpointCircuitBreaker.shared.recordFailure("tencent")
                        throw error
                    }
                }
            }

            // 线路 B：Google AT 多行接口
            group.addTask {
                let joined = cleanInputs.joined(separator: "\n")
                let res = try await translateViaGoogleSingle(
                    host: "https://translate.google.com",
                    client: "at",
                    text: joined,
                    targetLang: targetLang
                )
                let lines = res.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
                guard lines.count == cleanInputs.count else { throw URLError(.cannotParseResponse) }
                return lines
            }

            // 线路 C：Google GTX 多行接口
            group.addTask {
                let joined = cleanInputs.joined(separator: "\n")
                let res = try await translateViaGoogleSingle(
                    host: "https://translate.googleapis.com",
                    client: "gtx",
                    text: joined,
                    targetLang: targetLang
                )
                let lines = res.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
                guard lines.count == cleanInputs.count else { throw URLError(.cannotParseResponse) }
                return lines
            }

            var lastErr: Error?
            while let next = await group.nextResult() {
                switch next {
                case .success(let list) where list.count == cleanInputs.count:
                    group.cancelAll()
                    return list
                case .failure(let err):
                    lastErr = err
                default:
                    break
                }
            }
            throw lastErr ?? URLError(.badServerResponse)
        }
    }

    /// 单条多路引擎竞速 + 自动降级容灾
    static func raceTranslateText(_ text: String, targetLang: String) async throws -> String {
        let tencentReady = await EndpointCircuitBreaker.shared.isAvailable("tencent")
        let allowTencent = (targetLang != "zh-TW") && tencentReady

        let raced = try? await withThrowingTaskGroup(of: String.self, returning: String.self) { group in
            if allowTencent {
                group.addTask {
                    do {
                        let arr = try await translateBatchViaTencent([text], targetLang: targetLang)
                        guard let first = arr.first, !first.isEmpty else { throw URLError(.zeroByteResource) }
                        await EndpointCircuitBreaker.shared.recordSuccess("tencent")
                        return first
                    } catch {
                        await EndpointCircuitBreaker.shared.recordFailure("tencent")
                        throw error
                    }
                }
            }
            group.addTask {
                try await translateViaGoogleSingle(
                    host: "https://translate.google.com",
                    client: "at",
                    text: text,
                    targetLang: targetLang
                )
            }
            group.addTask {
                try await translateViaGoogleSingle(
                    host: "https://translate.googleapis.com",
                    client: "gtx",
                    text: text,
                    targetLang: targetLang
                )
            }

            var firstError: Error?
            while let next = await group.nextResult() {
                switch next {
                case .success(let value) where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                    group.cancelAll()
                    return value
                case .failure(let err):
                    firstError = err
                default:
                    break
                }
            }
            throw firstError ?? URLError(.badServerResponse)
        }
        if let fastResult = raced {
            return fastResult
        }

        // 第二梯队兜底：Google Clients5 接口
        if let backup1 = try? await translateViaGoogleClients5(text: text, targetLang: targetLang),
           !backup1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return backup1
        }

        // 第三梯队终极兜底：MyMemory 免费翻译 API
        return try await translateViaMyMemory(text: text, targetLang: targetLang)
    }

    /// 线路 0: 腾讯交互翻译 TranSmart 原生数组免 Key 接口（仅支持简体 zh / en / ja）
    private static func translateBatchViaTencent(_ texts: [String], targetLang: String) async throws -> [String] {
        guard let url = URL(string: "https://transmart.qq.com/api/imt") else {
            throw URLError(.badURL)
        }
        let mappedTarget: String
        if targetLang == "zh-CN" {
            mappedTarget = "zh"
        } else if targetLang.hasPrefix("ja") {
            mappedTarget = "ja"
        } else if targetLang.hasPrefix("en") {
            mappedTarget = "en"
        } else {
            mappedTarget = targetLang
        }

        let payload: [String: Any] = [
            "header": [
                "fn": "auto_translation",
                "client_key": "browser-chrome-120.0.0-Mac OS-df4bd4c5-a65d-44b2-a40f-42f34f3535f2-\(Int(Date().timeIntervalSince1970 * 1000))"
            ],
            "type": "plain",
            "model_category": "normal",
            "source": [
                "text_list": texts
            ],
            "target": [
                "lang": mappedTarget
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 2.8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        // 直连优先，超时 2.8s 快速失败交由熔断器接管，不再额外二次等待代理
        let (data, resp) = try await sharedDirectSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["auto_translation"] as? [String],
              list.count == texts.count else {
            throw URLError(.cannotParseResponse)
        }
        return list
    }

    /// 线路 1 & 2: Google translate_a/single（自动对长文本切 POST 避免 414 URI Too Long）
    private static func translateViaGoogleSingle(host: String, client: String, text: String, targetLang: String) async throws -> String {
        var comps = URLComponents(string: "\(host)/translate_a/single")!
        let usePost = text.utf8.count > 1200

        var queryItems = [
            URLQueryItem(name: "client", value: client),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: targetLang),
            URLQueryItem(name: "dt", value: "t")
        ]
        if !usePost {
            queryItems.append(URLQueryItem(name: "q", value: text))
        }
        comps.queryItems = queryItems
        guard let url = comps.url else { throw URLError(.badURL) }

        var req = URLRequest(url: url)
        req.timeoutInterval = 4.5
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

        if usePost {
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            var bodyComps = URLComponents()
            bodyComps.queryItems = [URLQueryItem(name: "q", value: text)]
            req.httpBody = bodyComps.percentEncodedQuery?.data(using: .utf8)
        }

        let (data, resp) = try await sharedDefaultSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [Any],
              let sentences = root.first as? [Any] else {
            throw URLError(.cannotParseResponse)
        }

        var output = ""
        for item in sentences {
            if let arr = item as? [Any], let seg = arr.first as? String {
                output += seg
            }
        }
        if output.isEmpty { throw URLError(.zeroByteResource) }
        return output
    }

    /// 线路 3: Google clients5 dict-chrome-ex
    private static func translateViaGoogleClients5(text: String, targetLang: String) async throws -> String {
        var comps = URLComponents(string: "https://clients5.google.com/translate_a/t")!
        comps.queryItems = [
            URLQueryItem(name: "client", value: "dict-chrome-ex"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: targetLang),
            URLQueryItem(name: "q", value: text)
        ]
        guard let url = comps.url else { throw URLError(.badURL) }

        var req = URLRequest(url: url)
        req.timeoutInterval = 4.5
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await sharedDefaultSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let json = try JSONSerialization.jsonObject(with: data)
        if let outer = json as? [[Any]], let first = outer.first, let translated = first.first as? String {
            return translated
        }
        if let arr = json as? [String], let first = arr.first {
            return first
        }
        throw URLError(.cannotParseResponse)
    }

    /// 线路 4: MyMemory 免费兜底接口
    private static func translateViaMyMemory(text: String, targetLang: String) async throws -> String {
        let lines = text.components(separatedBy: "\n")
        var outLines: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                outLines.append("")
                continue
            }
            var comps = URLComponents(string: "https://api.mymemory.translated.net/get")!
            comps.queryItems = [
                URLQueryItem(name: "q", value: String(trimmed.prefix(480))),
                URLQueryItem(name: "langpair", value: "autodetect|\(targetLang)")
            ]
            guard let url = comps.url else { throw URLError(.badURL) }
            var req = URLRequest(url: url)
            req.timeoutInterval = 6.0
            let (data, resp) = try await sharedDefaultSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let respData = dict["responseData"] as? [String: Any],
                  let translated = respData["translatedText"] as? String else {
                throw URLError(.cannotParseResponse)
            }
            outLines.append(translated)
        }
        return outLines.joined(separator: "\n")
    }
}
