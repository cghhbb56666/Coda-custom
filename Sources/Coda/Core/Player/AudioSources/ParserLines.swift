import Foundation

/// 解析线（2026-12-22 用户要求：把 Beans 的解析搬进 Coda，试播放会不会
/// 更流畅；网盘不搬）。与 Beans `PublicMasterLines` 同一套公开线路：
/// - QQ：api.vkeys.cn 公开接口 quality=14（RS01 母带档），无登录也能拿。
/// - 网易云：haitangw 解析线 level=jymaster，双 host 并行，校验 quality
///   含「母带」且码率达标才认，防试听片段冒充。
/// - 酷狗/酷我：haitangw 解析线，封顶无损；酷我实测可能回 aac，
///   没标明无损/FLAC 时只按极高档报，不冒充无损。
/// - 汽水：seo_track 匿名线，high 封顶，只认完整时长。
/// - 咪咕：官方 listen-url，SQ 封顶。Coda 的平台由插件带来，用户装了
///   咪咕插件就有咪咕歌曲（2026-12-22 用户纠正），不能按内置平台清单漏掉。
/// 只解析歌曲自己平台的 ID，作为竞速里的一条线与官方/其他平台/自定义
/// 音源同时出发，按实际档位竞争，绝不降音质凑数。
enum ParserLines {

    /// The parser line for the track's own platform, when it has one.
    static func stream(for query: AudioSourceQuery) async -> AudioSourceStream? {
        if query.origin == .netease {
            guard let id = query.neteaseID else { return nil }
            return await neteaseMaster(id: id)
        }
        if query.origin == .qq {
            var ids: [String] = []
            if let mid = query.qq?.mid, !mid.isEmpty { ids.append(mid) }
            if let numeric = query.platformSongID, numeric > 0 { ids.append(String(numeric)) }
            guard !ids.isEmpty else { return nil }
            return await qqMaster(ids: ids)
        }
        if query.origin == .kugou {
            guard let hash = query.kugou?.hash, !hash.isEmpty else { return nil }
            return await kugouLossless(hash: hash)
        }
        if query.origin == .qishui {
            guard let id = query.qishuiID, !id.isEmpty else { return nil }
            return await qishuiSeo(trackID: id)
        }
        if query.origin == .bodian || query.origin.rawValue == "kuwo" {
            // Bodian serves Kuwo's catalog under the same music IDs.
            let id = query.kuwoID ?? query.reference?.pluginData?[PluginData.handleKey]?.string
            guard let id, !id.isEmpty else { return nil }
            return await kuwo(id: id)
        }
        if query.origin.rawValue == "migu" {
            guard let ids = miguIDs(query) else { return nil }
            return await migu(copyrightID: ids.copyrightID, contentID: ids.contentID)
        }
        return nil
    }

    /// 咪咕插件歌曲的 copyrightId / contentId：插件 data 里有就用，
    /// 没有就拿插件歌曲 id 当 copyrightId（与 Beans 同一兜底）。
    private static func miguIDs(_ query: AudioSourceQuery) -> (copyrightID: String, contentID: String?)? {
        let data = query.reference?.pluginData
        let handle = data?[PluginData.handleKey]?.string
        let copyrightID = [data?["copyrightId"]?.string, data?["copyrightID"]?.string, handle]
            .compactMap { $0 }.first { !$0.isEmpty }
        guard let copyrightID else { return nil }
        let contentID = [data?["contentId"]?.string, data?["contentID"]?.string]
            .compactMap { $0 }.first { !$0.isEmpty }
        return (copyrightID, contentID)
    }

    /// Whether a parser line exists for this track at all.
    static func applies(to query: AudioSourceQuery) -> Bool {
        if query.origin == .netease { return query.neteaseID != nil }
        if query.origin == .qq { return query.qq?.mid?.isEmpty == false || (query.platformSongID ?? 0) > 0 }
        if query.origin == .kugou { return query.kugou?.hash?.isEmpty == false }
        if query.origin == .qishui { return query.qishuiID?.isEmpty == false }
        if query.origin == .bodian || query.origin.rawValue == "kuwo" {
            return query.kuwoID?.isEmpty == false
                || query.reference?.pluginData?[PluginData.handleKey]?.string?.isEmpty == false
        }
        if query.origin.rawValue == "migu" { return miguIDs(query) != nil }
        return false
    }

    // MARK: - QQ 公开线

    private static func qqMaster(ids: [String]) async -> AudioSourceStream? {
        // vkeys 的 id 接受 songmid，也接受数字 id；两个并行试，先到先得。
        let result = await withTaskGroup(of: AudioSourceStream?.self) { group in
            for id in ids {
                group.addTask { await qqPublicLink(id: id) }
            }
            var found: AudioSourceStream?
            for await value in group {
                if let value { found = value; group.cancelAll(); break }
            }
            return found
        }
        if result != nil {
            PlaybackDiagnostics.note("  parser qq master hit")
        }
        return result
    }

    private static func qqPublicLink(id: String) async -> AudioSourceStream? {
        var components = URLComponents(string: "https://api.vkeys.cn/music/tencent/song/link")
        components?.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "quality", value: "14"),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 0,
              let payload = json["data"] as? [String: Any],
              let address = payload["url"] as? String,
              address.hasPrefix("http"),
              let streamURL = URL(string: address) else {
            return nil
        }
        // kbps 近乎静音的是试听桩，不认。
        var bitrate: Int?
        if let kbps = payload["kbps"] as? String,
           let value = Int(kbps.filter(\.isNumber)), value > 0 {
            guard value >= 48 else { return nil }
            bitrate = value * 1000
        }
        return AudioSourceStream(url: streamURL, quality: .jymaster,
                                 bitrate: bitrate, title: "母带 · 解析线")
    }

    // MARK: - 网易云 jymaster 解析线

    private static func neteaseMaster(id: Int) async -> AudioSourceStream? {
        let hosts = ["music.haitangw.cc", "musicapi.haitangw.net"]
        let result = await withTaskGroup(of: AudioSourceStream?.self) { group in
            for host in hosts {
                group.addTask { await neteaseParserLink(host: host, id: id) }
            }
            var found: AudioSourceStream?
            for await value in group {
                if let value { found = value; group.cancelAll(); break }
            }
            return found
        }
        if result != nil {
            PlaybackDiagnostics.note("  parser netease jymaster hit id=\(id)")
        }
        return result
    }

    private static func neteaseParserLink(host: String, id: Int) async -> AudioSourceStream? {
        var components = URLComponents(string: "https://\(host)/music/wy_song_kw.php")
        components?.queryItems = [
            URLQueryItem(name: "type", value: "json"),
            URLQueryItem(name: "id", value: String(id)),
            URLQueryItem(name: "level", value: "jymaster"),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 200,
              let payload = json["data"] as? [String: Any],
              let address = payload["url"] as? String,
              address.hasPrefix("http"),
              let streamURL = URL(string: address) else {
            return nil
        }
        // 只认真母带：quality 必须写明母带；有大小/时长时码率须 >=400kbps。
        let quality = payload["quality"] as? String ?? ""
        guard quality.contains("母带") else { return nil }
        var bitrate: Int?
        if let durationMS = parseDurationMS(payload["duration"] as? String),
           let bytes = parseByteCount(payload["size"] as? String),
           durationMS > 0 {
            let bps = bytes * 8 / (Double(durationMS) / 1000)
            guard bps >= 400_000 else { return nil }
            bitrate = Int(bps)
        }
        return AudioSourceStream(url: streamURL, quality: .jymaster,
                                 bitrate: bitrate, title: "母带 · 解析线")
    }

    // MARK: - 酷狗 / 酷我解析线（封顶无损）

    /// 酷狗：haitangw kg_song_kw 按 hash 取无损；只认标明无损/FLAC 的结果。
    private static func kugouLossless(hash: String) async -> AudioSourceStream? {
        let result = await parserRace(path: "/music/kg_song_kw.php", id: hash, level: "lossless")
        guard let result, isLossless(result) else { return nil }
        PlaybackDiagnostics.note("  parser kugou lossless hit")
        return AudioSourceStream(url: result.url, quality: .lossless, title: "无损 · 解析线")
    }

    /// 酷我：haitangw kw.php 按 rid 取 lossless 档（实测可能回 aac，
    /// 没标明无损时只按极高档报）。
    private static func kuwo(id: String) async -> AudioSourceStream? {
        guard let result = await parserRace(path: "/music/kw.php", id: id, level: "lossless") else {
            return nil
        }
        let lossless = isLossless(result)
        PlaybackDiagnostics.note("  parser kuwo hit lossless=\(lossless)")
        return AudioSourceStream(url: result.url,
                                 quality: lossless ? .lossless : .exhigh,
                                 title: lossless ? "无损 · 解析线" : "极高 · 解析线")
    }

    private struct ParserHit: Sendable {
        let url: URL
        let qualityText: String
    }

    private static func isLossless(_ hit: ParserHit) -> Bool {
        hit.qualityText.contains("无损") || hit.qualityText.uppercased().contains("FLAC")
            || hit.url.absoluteString.lowercased().contains(".flac")
    }

    private static func parserRace(path: String, id: String, level: String) async -> ParserHit? {
        let hosts = ["music.haitangw.cc", "musicapi.haitangw.net"]
        return await withTaskGroup(of: ParserHit?.self) { group in
            for host in hosts {
                group.addTask {
                    var components = URLComponents(string: "https://\(host)\(path)")
                    components?.queryItems = [
                        URLQueryItem(name: "type", value: "json"),
                        URLQueryItem(name: "id", value: id),
                        URLQueryItem(name: "level", value: level),
                    ]
                    guard let url = components?.url else { return nil }
                    var request = URLRequest(url: url, timeoutInterval: 4)
                    request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    guard let (data, _) = try? await URLSession.shared.data(for: request),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          (json["code"] as? Int) == 200,
                          let payload = json["data"] as? [String: Any],
                          let address = payload["url"] as? String,
                          address.hasPrefix("http"),
                          let streamURL = URL(string: address) else {
                        return nil
                    }
                    return ParserHit(url: streamURL, qualityText: payload["quality"] as? String ?? "")
                }
            }
            var found: ParserHit?
            for await value in group {
                if let value { found = value; group.cancelAll(); break }
            }
            return found
        }
    }

    // MARK: - 咪咕官方线（SQ 封顶）

    /// 与 Beans 同一套阶梯：SQ:E -> HQ:2 -> PQ:2，高档拒绝才降。
    /// SQ 回 flac 才报无损，其余只报极高，不冒充无损。
    private static func migu(copyrightID: String, contentID: String?) async -> AudioSourceStream? {
        for (toneFlag, resourceType) in [("SQ", "E"), ("HQ", "2"), ("PQ", "2")] {
            var components = URLComponents(
                string: "https://app.c.nf.migu.cn/MIGUM2.0/v2.0/content/listen-url")
            var items = [
                URLQueryItem(name: "copyrightId", value: copyrightID),
                URLQueryItem(name: "resourceType", value: resourceType),
                URLQueryItem(name: "netType", value: "01"),
                URLQueryItem(name: "toneFlag", value: toneFlag),
            ]
            if let contentID, !contentID.isEmpty {
                items.append(URLQueryItem(name: "contentId", value: contentID))
            }
            components?.queryItems = items
            guard let url = components?.url else { continue }
            var request = URLRequest(url: url, timeoutInterval: 3)
            request.setValue("https://music.migu.cn/", forHTTPHeaderField: "Referer")
            request.setValue("0146921", forHTTPHeaderField: "channel")
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 9_1 like Mac OS X) AppleWebKit/601.1.46",
                forHTTPHeaderField: "User-Agent")
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = json["data"] as? [String: Any],
                  let address = (payload["url"] as? String)
                      ?? (payload["playUrl"] as? String)
                      ?? (payload["listenUrl"] as? String)
                      ?? (json["url"] as? String),
                  address.hasPrefix("http"),
                  let streamURL = URL(string: address) else {
                continue
            }
            let lossless = toneFlag == "SQ"
                && address.lowercased().contains(".flac")
            PlaybackDiagnostics.note("  parser migu hit \(toneFlag)")
            return AudioSourceStream(url: streamURL,
                                     quality: lossless ? .lossless : .exhigh,
                                     title: lossless ? "无损 · 解析线" : "极高 · 解析线")
        }
        return nil
    }

    // MARK: - 汽水 seo 线（high 封顶）

    /// 匿名 seo_track 只认完整时长（试听片段拒绝），取最高码率 https 地址。
    private static func qishuiSeo(trackID: String) async -> AudioSourceStream? {
        var components = URLComponents(string: "https://beta-luna.douyin.com/luna/h5/seo_track")
        components?.queryItems = [
            URLQueryItem(name: "track_id", value: trackID),
            URLQueryItem(name: "device_platform", value: "web"),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let seo = json["seo_track"] as? [String: Any] ?? [:]
        let track = seo["track"] as? [String: Any] ?? [:]
        let fullMS = (track["duration"] as? NSNumber)?.doubleValue ?? 0
        let range = track["playable_range"] as? [String: Any] ?? [:]
        let playableMS = (range["duration"] as? NSNumber)?.doubleValue ?? 0
        let rangeStart = (range["start"] as? NSNumber)?.doubleValue ?? -1
        guard fullMS > 0, rangeStart == 0,
              playableMS == 0 || playableMS >= fullMS - 1000 else {
            return nil
        }
        var model: Any? = track["video_model"] ?? (json["track_player"] as? [String: Any])?["video_model"]
        for _ in 0..<3 {
            guard let text = model as? String,
                  let modelData = text.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: modelData) else { break }
            model = parsed
        }
        let list = (model as? [String: Any])?["video_list"] as? [[String: Any]] ?? []
        let sorted = list.sorted { lhs, rhs in
            let left = ((lhs["video_meta"] as? [String: Any])?["bitrate"] as? NSNumber)?.doubleValue ?? 0
            let right = ((rhs["video_meta"] as? [String: Any])?["bitrate"] as? NSNumber)?.doubleValue ?? 0
            return left > right
        }
        for entry in sorted {
            if let address = (entry["main_url"] as? String) ?? (entry["backup_url"] as? String),
               address.hasPrefix("https://"),
               let streamURL = URL(string: address) {
                let bitrate = ((entry["video_meta"] as? [String: Any])?["bitrate"] as? NSNumber)?.intValue
                PlaybackDiagnostics.note("  parser qishui seo hit")
                return AudioSourceStream(url: streamURL, quality: .exhigh,
                                         bitrate: bitrate, title: "极高 · 解析线")
            }
        }
        return nil
    }

    // MARK: - Helpers

    private static func parseDurationMS(_ text: String?) -> Int? {
        guard let text else { return nil }
        var seconds = 0
        var found = false
        let pattern = "(\\d+)\\s*(时|分|秒)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let valueRange = Range(match.range(at: 1), in: text),
                  let unitRange = Range(match.range(at: 2), in: text),
                  let value = Int(text[valueRange]) else { continue }
            switch text[unitRange] {
            case "时": seconds += value * 3600
            case "分": seconds += value * 60
            default: seconds += value
            }
            found = true
        }
        return found && seconds > 0 ? seconds * 1000 : nil
    }

    private static func parseByteCount(_ text: String?) -> Double? {
        guard let text else { return nil }
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard let first = parts.first, let value = Double(first), value > 0 else { return nil }
        let unit = parts.count > 1 ? parts[1].uppercased() : "B"
        switch unit {
        case "KB": return value * 1024
        case "MB": return value * 1024 * 1024
        case "GB": return value * 1024 * 1024 * 1024
        default: return value
        }
    }
}
