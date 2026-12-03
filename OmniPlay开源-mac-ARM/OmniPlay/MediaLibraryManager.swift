import Foundation
import GRDB
import SwiftUI

extension Notification.Name { static let libraryUpdated = Notification.Name("OmniPlayLibraryUpdated") }

enum LibraryUpdateUserInfoKey {
    static let preferredVideoFileId = "preferredVideoFileId"
    static let metadataScrapeCompleted = "metadataScrapeCompleted"
    static let replacedMovieId = "replacedMovieId"
    static let updatedMovieId = "updatedMovieId"
}

enum MediaNameParser {
    struct EpisodeDescriptor {
        let season: Int
        let episode: Int
        let displayName: String
        let isTVShow: Bool
        let segmentIndex: Int?
        let segmentLabel: String?
        let variantTitle: String?
        let sortBucket: Int
        let variantSortKey: String
    }

    struct BluRayStreamCandidate {
        let fileName: String
        let fileSize: Int64
        let duration: Double
    }

    nonisolated static func bluRayStreamPlaybackSortKey(for fileName: String) -> (number: Int, name: String) {
        let stem = ((fileName as NSString).lastPathComponent as NSString).deletingPathExtension
        let numeric = Int(stem.trimmingCharacters(in: .whitespacesAndNewlines))
        return (numeric ?? Int.max, fileName.lowercased())
    }

    /// 蓝光包定位：返回 BDMV 目录所在的包根路径分段。同一包内 STREAM 下的多条
    /// 记录属于同一张盘，界面要合并成一个版本，不能按 m2ts 文件名分列。
    nonisolated static func bluRayPackageComponents(for relativePath: String) -> [String]? {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }
        let components = trimmed.components(separatedBy: "/")
        guard components.indices.contains(1),
              let bdmvIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("BDMV") == .orderedSame }),
              bdmvIndex > 0,
              components.indices.contains(bdmvIndex + 1),
              components[bdmvIndex + 1].caseInsensitiveCompare("STREAM") == .orderedSame else {
            return nil
        }
        return Array(components[0..<bdmvIndex])
    }

    /// 蓝光包的稳定标识，用于把同一张盘的片段归到一组
    nonisolated static func bluRayPackageKey(relativePath: String) -> String? {
        guard let package = bluRayPackageComponents(for: relativePath) else { return nil }
        return package.joined(separator: "/").lowercased()
    }

    /// 蓝光包名：取包路径最后一段目录名，保留原始大小写
    nonisolated static func bluRayPackageTitle(relativePath: String) -> String? {
        guard let package = bluRayPackageComponents(for: relativePath), let last = package.last else { return nil }
        return last
    }

    nonisolated static func selectedBluRayStreamIndices(
        from candidates: [BluRayStreamCandidate],
        includeExtras: Bool
    ) -> [Int] {
        let ordered = candidates.indices.sorted { lhs, rhs in
            let lhsKey = bluRayStreamPlaybackSortKey(for: candidates[lhs].fileName)
            let rhsKey = bluRayStreamPlaybackSortKey(for: candidates[rhs].fileName)
            if lhsKey.number != rhsKey.number { return lhsKey.number < rhsKey.number }
            return lhsKey.name < rhsKey.name
        }
        guard !includeExtras else { return ordered }
        guard !ordered.isEmpty else { return [] }

        if let bySize = selectedBluRayMainFeatureIndices(
            ordered: ordered,
            candidates: candidates,
            metric: { Double(max(0, $0.fileSize)) }
        ) {
            return bySize
        }

        if let byDuration = selectedBluRayMainFeatureIndices(
            ordered: ordered,
            candidates: candidates,
            metric: { $0.duration >= 300 ? $0.duration : 0 }
        ) {
            return byDuration
        }

        return Array(ordered.prefix(1))
    }

    nonisolated private static func selectedBluRayMainFeatureIndices(
        ordered: [Int],
        candidates: [BluRayStreamCandidate],
        metric: (BluRayStreamCandidate) -> Double
    ) -> [Int]? {
        let known = ordered.filter { metric(candidates[$0]) > 0 }
        guard !known.isEmpty else { return nil }
        let byMetric = known.sorted { lhs, rhs in
            let lhsMetric = metric(candidates[lhs])
            let rhsMetric = metric(candidates[rhs])
            if lhsMetric != rhsMetric { return lhsMetric > rhsMetric }
            let lhsKey = bluRayStreamPlaybackSortKey(for: candidates[lhs].fileName)
            let rhsKey = bluRayStreamPlaybackSortKey(for: candidates[rhs].fileName)
            if lhsKey.number != rhsKey.number { return lhsKey.number < rhsKey.number }
            return lhsKey.name < rhsKey.name
        }
        guard let largest = byMetric.first else { return nil }
        let largestMetric = metric(candidates[largest])
        guard largestMetric > 0 else { return nil }
        guard byMetric.count > 1 else { return [largest] }

        let secondMetric = metric(candidates[byMetric[1]])
        if secondMetric <= 0 || largestMetric >= secondMetric * 1.55 {
            return [largest]
        }

        let clusterThreshold = largestMetric * 0.72
        let cluster = ordered.filter { metric(candidates[$0]) >= clusterThreshold }
        return cluster.isEmpty ? [largest] : cluster
    }

    // MARK: - 蓝光主片段：以 BDMV/PLAYLIST 的播放列表为准

    /// 从一条 .mpls 里按播放顺序取出它引用的 clip 名（"00725" 这种主干，不含扩展名）。
    ///
    /// 不去硬啃 MPLS 的字段偏移：各家压制工具写出来的 PlayItem / STN 排布差别很大
    /// （黑鹰坠落这张盘的 ClipInformationFile 就只落在 STN 的 "p00725M2TS" 里，
    /// 按规范偏移取 NumberOfPlayItems 会拿到 14 而实际是 37 段），但 clip 引用一定会以
    /// "pNNNNNM2TS" / "NNNNNM2TS" 的形式出现在文件里，出现顺序就是播放顺序。
    nonisolated static func bluRayPlaylistClipNames(from data: Data) -> [String] {
        let bytes = [UInt8](data)
        guard bytes.count >= 14,
              bytes[0] == UInt8(ascii: "M"), bytes[1] == UInt8(ascii: "P"),
              bytes[2] == UInt8(ascii: "L"), bytes[3] == UInt8(ascii: "S") else { return [] }
        // 先只认 STN 里 "p00725M2TS" 这种带前缀的写法：每个 PlayItem 恰好一条，出现顺序就是播放
        // 顺序。全盘扫 "00725M2TS" 会把字幕表里重复的 clip 名也捞进来（黑鹰坠落这张盘的
        // 00095.mpls 能扫出 202 个引用），所以只在一条列表里连一个带前缀的都没有时才降级扫。
        let strict = scanBluRayPlaylistClipNames(bytes, requireClipPrefix: true)
        return strict.isEmpty ? scanBluRayPlaylistClipNames(bytes, requireClipPrefix: false) : strict
    }

    private nonisolated static func scanBluRayPlaylistClipNames(
        _ bytes: [UInt8], requireClipPrefix: Bool
    ) -> [String] {
        let digitRange = UInt8(ascii: "0")...UInt8(ascii: "9")
        func isM2TS(_ slice: ArraySlice<UInt8>) -> Bool {
            // 传进来的是 ArraySlice，下标是相对切片起点的绝对位置，必须先转成数组再按 0..3 取
            let value = Array(slice)
            guard value.count == 4 else { return false }
            return value[1] == UInt8(ascii: "2")
                && (value[0] == UInt8(ascii: "M") || value[0] == UInt8(ascii: "m"))
                && (value[2] == UInt8(ascii: "T") || value[2] == UInt8(ascii: "t"))
                && (value[3] == UInt8(ascii: "S") || value[3] == UInt8(ascii: "s"))
        }

        var names: [String] = []
        var index = 4
        while index + 5 <= bytes.count {
            let hasPrefix = bytes[index] == UInt8(ascii: "p") || bytes[index] == UInt8(ascii: "P")
            if requireClipPrefix, !hasPrefix {
                index += 1
                continue
            }
            let digitsStart = hasPrefix ? index + 1 : index
            guard digitsStart + 5 <= bytes.count,
                  (digitsStart..<(digitsStart + 5)).allSatisfy({ digitRange.contains(bytes[$0]) }),
                  digitsStart + 9 <= bytes.count,
                  isM2TS(bytes[(digitsStart + 5)..<(digitsStart + 9)]) else {
                index += 1
                continue
            }
            if let name = String(bytes: bytes[digitsStart..<(digitsStart + 5)], encoding: .ascii) {
                names.append(name)
            }
            index = digitsStart + 9
        }

        // 同一段在一条列表里可能被写很多遍，按首次出现保序去重
        var seen = Set<String>()
        var ordered: [String] = []
        for name in names where !seen.contains(name) {
            seen.insert(name)
            ordered.append(name)
        }
        return ordered
    }

    /// 多条播放列表里挑主片：引用总字节数最大的那条，返回它的 clip 顺序（重复引用只保留一次）。
    ///
    /// 为什么按引用体积而不是按段数或最大单文件：黑鹰坠落这张 2in1 盘里正片是 37 段共 84GB，
    /// 压制工具另外塞了一批只引一段的分章播放列表（6.9GB 一条），按段数会选分章列表，
    /// 按最大单文件又会只留中间那段 13.6GB 的战斗戏——正是「进度条 17 分 29 秒、从中间开始播」
    /// 的由来。引用体积把「整条片长」和「哪个版本更大」两件事一起解决了。
    nonisolated static func selectedBluRayPlaylistClipNames(
        playlists: [[String]],
        sizeOfClip: (String) -> Int64?
    ) -> [String]? {
        var bestNames: [String]?
        var bestScore: Double = 0
        for playlist in playlists {
            var seen = Set<String>()
            var ordered: [String] = []
            var totalBytes: Int64 = 0
            var usable = true
            for name in playlist where !seen.contains(name) {
                seen.insert(name)
                guard let size = sizeOfClip(name), size > 0 else {
                    usable = false
                    break
                }
                ordered.append(name)
                totalBytes += size
            }
            guard usable, ordered.count >= 2 else { continue }
            let score = bluRayPlaylistScore(clipNames: ordered, totalBytes: totalBytes)
            guard score > bestScore else { continue }
            bestScore = score
            bestNames = ordered
        }
        return bestNames
    }

    /// 播放列表打分：引用体积 × 连续性权重（0.25 ~ 1）。
    ///
    /// 正片的分段一定是连续的 clip 号（这张盘是 00725…00761），而 2in1 盘里另有一条菜单列表
    /// 把 2160p 和 1080p 两个版本混在一起引用，体积 89.8GB 比正片的 84.7GB 还大，却毫无连续性
    /// （最长连续段只有 2 段）。纯按体积会选中那条菜单列表，播成两个版本；按体积加权连续性
    /// 就能把正片挑出来。clip 号不是数字的老盘退回纯体积。
    private nonisolated static func bluRayPlaylistScore(clipNames: [String], totalBytes: Int64) -> Double {
        let numbers = clipNames.compactMap { Int($0) }
        guard numbers.count == clipNames.count, numbers.count >= 2 else { return Double(totalBytes) }
        let sorted = numbers.sorted()
        var longest = 1
        var current = 1
        for index in 1..<sorted.count {
            if sorted[index] == sorted[index - 1] + 1 {
                current += 1
                longest = max(longest, current)
            } else {
                current = 1
            }
        }
        let contiguity = Double(longest) / Double(sorted.count)
        return Double(totalBytes) * (0.25 + 0.75 * contiguity)
    }

    nonisolated static func cleanedTitleSource(from rawPath: String) -> String {
        var textToParse = rawPath
        if rawPath.contains("BDMV") || rawPath.hasSuffix(".m2ts") || rawPath.hasSuffix(".m2t") {
            let components = rawPath.components(separatedBy: "/")
            if let bdmvIndex = components.firstIndex(of: "BDMV"), bdmvIndex > 0 {
                var candidate = components[bdmvIndex - 1]
                if isGenericDiscOrVolumeFolder(candidate), bdmvIndex > 1 {
                    candidate = components[bdmvIndex - 2]
                    if bdmvIndex > 2 {
                        candidate = mergeSplitTitleSegments(previous: components[bdmvIndex - 3], current: candidate)
                    }
                }
                textToParse = candidate
            } else if let streamIndex = components.firstIndex(of: "STREAM"), streamIndex > 1 {
                var candidate = components[streamIndex - 2]
                if isGenericDiscOrVolumeFolder(candidate), streamIndex > 2 {
                    candidate = components[streamIndex - 3]
                    if streamIndex > 3 {
                        candidate = mergeSplitTitleSegments(previous: components[streamIndex - 4], current: candidate)
                    }
                }
                textToParse = candidate
            }
        } else if let packageFolder = seasonRangeSeriesFolder(from: rawPath) {
            textToParse = packageFolder
        } else {
            let nsPath = rawPath as NSString
            let fileStem = (nsPath.lastPathComponent as NSString).deletingPathExtension
            textToParse = fileStem

            let hasChineseInFileStem = fileStem.range(of: #"\p{Han}"#, options: .regularExpression) != nil
            if !hasChineseInFileStem {
                let parentPath = nsPath.deletingLastPathComponent as NSString
                let parentName = parentPath.lastPathComponent
                let hasChineseInParent = parentName.range(of: #"\p{Han}"#, options: .regularExpression) != nil
                if hasChineseInParent {
                    // 文件名是英文/编码名时，优先带上父目录中文名参与刮削。
                    textToParse = "\(parentName) \(fileStem)"
                }
            }
        }
        return textToParse
    }
    
    nonisolated static func extractSearchMetadata(from rawPath: String) -> (chineseTitle: String?, foreignTitle: String?, fullCleanTitle: String?, year: String?) {
        let originalText = cleanedTitleSource(from: rawPath)
        var textToParse = truncateBeforeReleaseMetadata(originalText)
        textToParse = textToParse.replacingOccurrences(
            of: #"[\\[\\]\\(\\)\\{\\}【】（）《》「」『』〔〕〖〗]"#,
            with: " ",
            options: .regularExpression
        )
        
        let extractedYear: String? = chooseReleaseYear(from: originalText) ?? chooseReleaseYear(from: textToParse)
        if let extractedYear {
            let removePattern = #"[ \.\-_\(\)\[\]\{\}【】（）《》「」『』〔〕〖〗]*\#(extractedYear)[ \.\-_\(\)\[\]\{\}【】（）《》「」『』〔〕〖〗]*"#
            if let cutRange = textToParse.range(of: removePattern, options: .regularExpression) {
                textToParse = String(textToParse[..<cutRange.lowerBound])
            }
        }
        
        let cleanPatterns = [
            #"(?i)\b(1080p|2160p|4k|720p|480p|blu[- ]?ray|bluray|bdrip|web[- ]?dl|webrip|remux|x264|x265|h\.?264|h\.?265|hevc|avc|vc[- ]?1|aac|dts[- ]?hd|dts|lpcm|truehd|hdr|dv)\b"#,
            #"(?i)\b[sS]\d{1,2}\s*[-–~]\s*(?:[sS])?\d{1,2}\b"#,
            #"(?i)\bseason\s*\d{1,2}\s*[-–~]\s*(?:season\s*)?\d{1,2}\b"#,
            #"(?i)\b[sS]\d{1,2}[eE][pP]?\d{1,3}\b"#,
            #"(?i)\b[sS]\d{1,2}\b"#,
            #"(?i)\b[eE][pP]?\d{1,3}\b"#,
            #"第\s*\d{1,3}\s*[集话]"#,
            #"(?i)\bseason\s*\d{1,2}\b"#,
            #"(?i)\b\d{1,2}bit\b"#,
            #"(?i)\b(aac|ac3|eac3|ddp|dts|dts[- ]?hd|truehd|lpcm|flac|mp3)\d*(\.\d+)?\b"#,
            #"(?i)\b(ma|hi10p|10bit|8bit)\b"#,
            #"(?i)\b(usa|ger|gbr|uk|jpn|jap|kor|chn|hkg|tw|fr|fra|ita|esp|rus|can|aus)\b"#,
            #"(?i)\b(bonus|extras?|featurette|behind[- ]?the[- ]?scenes|trailer|sample)\b"#,
            #"(?i)\b(disc|disk|cd|dvd)\b"#,
            #"(?i)\b(disc|disk|cd|dvd)\s*[-_ ]?\d{1,2}\b"#,
            #"(?i)\b(bdrom|bdmv)\b"#,
            #"(?i)\b(vol|volume)\s*[-_ ]?\d{1,2}([\-–]\d{1,2})?\b"#,
            #"\d{1,3}\s*周年\s*纪念版"#,
            #"(?i)\b(cctv\d*k?|cmctv)\b"#,
            #"(映画|剧场版|劇場版|電影版|电影版|完全版|总集篇|總集篇|特別篇|特别篇)"#,
            #"(?i)\b(special\s*features?|featurettes?)\b"#,
            #"(?i)\b\d{1,3}(st|nd|rd|th)\s+anniversary(\s+edition)?\b"#,
            #"(?i)\b(anniversary|edition)\b"#
        ]
        for pattern in cleanPatterns {
            textToParse = textToParse.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        
        textToParse = textToParse.replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
        textToParse = textToParse.replacingOccurrences(of: #"\[[^\]]*\]|\([^\)]*\)"#, with: " ", options: .regularExpression)
        textToParse = textToParse.replacingOccurrences(of: #"[【】（）《》「」『』〔〕〖〗]"#, with: " ", options: .regularExpression)
        textToParse = textToParse.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        let tokens = textToParse.split(separator: " ").map(String.init)
        let originalTokens = originalText
            .replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[[^\]]*\]|\([^\)]*\)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[【】（）《》「」『』〔〕〖〗]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
            .map(String.init)
        let chineseTitle = extractChineseTitle(from: tokens) ?? extractChineseTitle(from: originalTokens)
        let foreignTitle = extractForeignTitle(from: tokens)
        let fullTitle = textToParse.isEmpty ? nil : textToParse
        
        return (
            chineseTitle: chineseTitle,
            foreignTitle: foreignTitle,
            fullCleanTitle: fullTitle,
            year: extractedYear
        )
    }
    
    nonisolated static func extractParentFolderChineseTitle(from rawPath: String) -> String? {
        let parentPath = (rawPath as NSString).deletingLastPathComponent
        guard !parentPath.isEmpty, parentPath != rawPath else { return nil }
        let parentName = (parentPath as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !parentName.isEmpty else { return nil }
        guard parentName.range(of: #"\p{Han}"#, options: .regularExpression) != nil else { return nil }
        if let bracketed = extractBracketedChineseTitle(from: parentName) {
            return bracketed
        }
        let parsed = extractSearchMetadata(from: parentName)
        if let title = parsed.chineseTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return nil
    }

    nonisolated static func combinedSearchMetadata(relativePath: String, fileName: String) -> (chineseTitle: String?, parentChineseTitle: String?, foreignTitle: String?, fullCleanTitle: String?, year: String?) {
        let useFileNameFirst = isLikelyMediaServerEndpointPath(relativePath)
        let primaryRawPath = useFileNameFirst ? fileName : relativePath
        let secondaryRawPath = useFileNameFirst ? relativePath : fileName
        let primary = extractSearchMetadata(from: primaryRawPath)
        let secondary = extractSearchMetadata(from: secondaryRawPath)
        let parentChinese = useFileNameFirst ? nil : extractParentFolderChineseTitle(from: relativePath)

        return (
            chineseTitle: nonEmpty(primary.chineseTitle) ?? nonEmpty(secondary.chineseTitle),
            parentChineseTitle: nonEmpty(parentChinese),
            foreignTitle: nonEmpty(primary.foreignTitle) ?? nonEmpty(secondary.foreignTitle),
            fullCleanTitle: nonEmpty(primary.fullCleanTitle) ?? nonEmpty(secondary.fullCleanTitle),
            year: nonEmpty(primary.year) ?? nonEmpty(secondary.year)
        )
    }

    nonisolated static func bestDisplayTitle(relativePath: String, fileName: String) -> String {
        let metadata = combinedSearchMetadata(relativePath: relativePath, fileName: fileName)
        return metadata.chineseTitle
            ?? metadata.parentChineseTitle
            ?? metadata.foreignTitle
            ?? metadata.fullCleanTitle
            ?? ((fileName as NSString).deletingPathExtension)
    }

    nonisolated static func extractedDisplayTitle(relativePath: String, fileName: String) -> String? {
        let metadata = combinedSearchMetadata(relativePath: relativePath, fileName: fileName)
        for candidate in [metadata.chineseTitle, metadata.parentChineseTitle, metadata.foreignTitle, metadata.fullCleanTitle] {
            if let title = usableDisplayTitle(candidate) {
                return title
            }
        }
        return nil
    }

    nonisolated static func isUsableLibraryDisplayTitle(_ title: String) -> Bool {
        usableDisplayTitle(title) != nil && !looksLikeRawReleaseName(title)
    }

    nonisolated private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    nonisolated private static func usableDisplayTitle(_ value: String?) -> String? {
        guard let trimmed = nonEmpty(value) else { return nil }
        let normalized = trimmed
            .replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        let lower = normalized.lowercased()
        let blocked: Set<String> = ["download", "downloads", "items", "library", "libraries", "media", "movie", "movies", "film", "films", "show", "shows", "series", "tv", "video", "videos", "stream", "bdmv", "plex", "emby", "jellyfin"]
        guard !blocked.contains(lower) else { return nil }

        if normalized.allSatisfy({ $0.isNumber }) {
            let compact = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "0"))
            guard normalized.count >= 3, !compact.isEmpty else { return nil }
        }

        let hasTitleCharacter = normalized.range(of: #"[A-Za-z\p{Han}\d]"#, options: .regularExpression) != nil
        guard hasTitleCharacter else { return nil }
        return normalized
    }

    nonisolated private static func looksLikeRawReleaseName(_ value: String) -> Bool {
        value.range(
            of: #"(?i)(\b(480p|720p|1080p|2160p|4k|uhd|blu[- ]?ray|bluray|bdrip|web[- ]?dl|webrip|remux|x264|x265|h\.?264|h\.?265|hevc|truehd|atmos|dts|hdr|dv)\b|[._]{2,})"#,
            options: .regularExpression
        ) != nil
    }

    nonisolated private static func isLikelyMediaServerEndpointPath(_ relativePath: String) -> Bool {
        let normalized = relativePath
            .replacingOccurrences(of: #"^/+"#, with: "", options: .regularExpression)
            .lowercased()
        return normalized.range(of: #"^(items/[^/]+/download|library/parts/|library/metadata/|video/|videos/)"#, options: .regularExpression) != nil
    }

    nonisolated static func parseEpisodeDescriptor(from fileName: String, fallbackIndex: Int) -> EpisodeDescriptor {
        var season = 1
        var episode = fallbackIndex + 1
        var isTVShow = false
        var markerRange: Range<String.Index>?
        let fileStem = ((fileName as NSString).lastPathComponent as NSString).deletingPathExtension

        if let match = fileStem.range(of: #"[sS](\d{1,2})[eE][pP]?(\d{1,3})"#, options: .regularExpression) {
            let matched = String(fileStem[match]).uppercased()
            let normalized = matched.replacingOccurrences(of: "EP", with: "E")
            let parts = normalized.components(separatedBy: "E")
            if parts.count == 2 {
                season = Int(parts[0].replacingOccurrences(of: "S", with: "")) ?? 1
                episode = Int(parts[1]) ?? episode
            }
            isTVShow = true
            markerRange = match
        } else if let match = fileStem.range(of: #"[eE][pP]?(\d{1,3})"#, options: .regularExpression) {
            let matched = String(fileStem[match]).uppercased()
            episode = Int(matched.replacingOccurrences(of: "EP", with: "").replacingOccurrences(of: "E", with: "")) ?? episode
            isTVShow = true
            markerRange = match
        } else if let match = fileStem.range(of: #"第(\d{1,3})[集话]"#, options: .regularExpression) {
            let matched = String(fileStem[match])
            episode = Int(matched.replacingOccurrences(of: "第", with: "").replacingOccurrences(of: "集", with: "").replacingOccurrences(of: "话", with: "")) ?? episode
            isTVShow = true
            markerRange = match
        }

        guard isTVShow else {
            return EpisodeDescriptor(
                season: season,
                episode: episode,
                displayName: fileName,
                isTVShow: false,
                segmentIndex: nil,
                segmentLabel: nil,
                variantTitle: nil,
                sortBucket: 1,
                variantSortKey: ""
            )
        }

        let detail = extractEpisodeDetailInfo(from: fileStem, episodeMarkerRange: markerRange)
        var displayName = season == 0 ? "特别篇 第 \(episode) 集" : "第 \(season) 季 第 \(episode) 集"
        if let variantTitle = detail.variantTitle, !variantTitle.isEmpty {
            displayName += " · \(variantTitle)"
        }
        if let segmentLabel = detail.segmentLabel, !segmentLabel.isEmpty {
            displayName += " · \(segmentLabel)"
        }

        return EpisodeDescriptor(
            season: season,
            episode: episode,
            displayName: displayName,
            isTVShow: true,
            segmentIndex: detail.segmentIndex,
            segmentLabel: detail.segmentLabel,
            variantTitle: detail.variantTitle,
            sortBucket: detail.segmentIndex != nil ? 0 : (detail.variantTitle == nil ? 1 : 2),
            variantSortKey: normalizedEpisodeDetailKey(detail.variantTitle)
        )
    }
    
    nonisolated static func parseEpisodeInfo(from fileName: String, fallbackIndex: Int) -> (season: Int, episode: Int, displayName: String, isTVShow: Bool) {
        let parsed = parseEpisodeDescriptor(from: fileName, fallbackIndex: fallbackIndex)
        return (parsed.season, parsed.episode, parsed.displayName, parsed.isTVShow)
    }

    nonisolated static func parseMultiSeasonRangeStart(from rawPath: String) -> Int? {
        let components = rawPath
            .components(separatedBy: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let searchableComponents = components.count > 1 ? Array(components.dropLast()) : components
        for component in searchableComponents.reversed() {
            if let value = seasonRangeStart(in: component), value > 0 {
                return value
            }
        }
        return nil
    }

    nonisolated static func parsePreferredSeason(from rawPath: String) -> Int? {
        if let value = parseMultiSeasonRangeStart(from: rawPath), value > 0 {
            return value
        }
        if let match = rawPath.range(of: #"[sS](\d{1,2})(?!\d)"#, options: .regularExpression) {
            let text = String(rawPath[match]).uppercased().replacingOccurrences(of: "S", with: "")
            if let value = Int(text), value > 0 { return value }
        }
        if let match = rawPath.range(of: #"(?i)season[\s._-]*(\d{1,2})"#, options: .regularExpression) {
            let text = String(rawPath[match]).replacingOccurrences(of: #"(?i)season[\s._-]*"#, with: "", options: .regularExpression)
            if let value = Int(text), value > 0 { return value }
        }
        if let match = rawPath.range(of: #"第\s*([一二三四五六七八九十零〇两\d]{1,3})\s*季"#, options: .regularExpression) {
            let text = String(rawPath[match]).replacingOccurrences(of: "第", with: "").replacingOccurrences(of: "季", with: "").trimmingCharacters(in: .whitespaces)
            if let value = Int(text), value > 0 { return value }
            if let value = chineseNumberToInt(text), value > 0 { return value }
        }
        return nil
    }

    nonisolated static func resolvePreferredSeason(from rawPath: String, fileName: String, fallbackIndex: Int = 0) -> Int? {
        if let value = parseMultiSeasonRangeStart(from: rawPath), value > 0 {
            return value
        }
        let parsed = parseEpisodeInfo(from: fileName, fallbackIndex: fallbackIndex)
        if parsed.isTVShow, parsed.season > 0 {
            // 普通单季目录按文件名 SxxEyy 定位；多季合集已在上面取合集最小季。
            return parsed.season
        }
        return parsePreferredSeason(from: rawPath)
    }
    
    nonisolated static func isLikelyTVEpisodePath(_ rawPath: String) -> Bool {
        let lower = rawPath.lowercased()
        if lower.range(of: #"[s]\d{1,2}[e][p]?\d{1,3}"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\bep?\d{1,3}\b"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\bs\d{1,2}\b"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\bseason[\s._-]*\d{1,2}\b"#, options: .regularExpression) != nil { return true }
        if rawPath.range(of: #"第\s*\d{1,3}\s*[集话]"#, options: .regularExpression) != nil { return true }
        if rawPath.range(of: #"第\s*[一二三四五六七八九十零〇两\d]{1,3}\s*季"#, options: .regularExpression) != nil { return true }
        return false
    }

    nonisolated static func isLikelyMoviePath(_ rawPath: String) -> Bool {
        let lower = rawPath.lowercased()
        if lower.contains("/bdmv/") || lower.hasSuffix(".iso") || lower.hasSuffix(".m2ts") || lower.hasSuffix(".m2t") {
            return true
        }
        let fileName = (rawPath as NSString).lastPathComponent.lowercased()
        if fileName.range(of: #"(disc|disk|dvd|cd|vol|volume)[-_ ]?\d{0,2}"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    nonisolated private static func seasonRangeSeriesFolder(from rawPath: String) -> String? {
        let components = rawPath
            .components(separatedBy: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !components.isEmpty else { return nil }
        let folderComponents = components.count > 1 ? Array(components.dropLast()) : components

        for component in folderComponents.reversed() {
            if looksLikeSeasonFolderComponent(component) { continue }
            if seasonRangeStart(in: component) != nil {
                return component
            }
        }
        return nil
    }

    nonisolated private static func seasonRangeStart(in text: String) -> Int? {
        let patterns = [
            #"(?i)\bS\d{1,2}\s*[-–~]\s*(?:S)?\d{1,2}\b"#,
            #"(?i)\bseason\s*\d{1,2}\s*[-–~]\s*(?:season\s*)?\d{1,2}\b"#
        ]
        for pattern in patterns {
            if let match = text.range(of: pattern, options: .regularExpression) {
                let matched = String(text[match])
                if let numberRange = matched.range(of: #"\d{1,2}"#, options: .regularExpression),
                   let value = Int(String(matched[numberRange])) {
                    return value
                }
            }
        }

        if let match = text.range(of: #"第\s*[一二三四五六七八九十零〇两\d]{1,3}\s*[-–~至到]\s*[一二三四五六七八九十零〇两\d]{1,3}\s*季"#, options: .regularExpression) {
            let matched = String(text[match])
                .replacingOccurrences(of: "第", with: "")
                .replacingOccurrences(of: "季", with: "")
            let separators = CharacterSet(charactersIn: "-–~至到")
            let first = matched.components(separatedBy: separators).first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let value = Int(first) { return value }
            if let value = chineseNumberToInt(first) { return value }
        }
        return nil
    }

    nonisolated private static func looksLikeSeasonFolderComponent(_ value: String) -> Bool {
        value.range(of: #"(?i)^(season|s)\s*[\._-]?\s*\d{1,2}$"#, options: .regularExpression) != nil
            || value.range(of: #"^第\s*[一二三四五六七八九十零〇两\d]{1,3}\s*季$"#, options: .regularExpression) != nil
    }
    
    nonisolated static func episodeSortKey(for fileName: String, fallbackIndex: Int) -> (Int, Int, String) {
        let parsed = parseEpisodeDescriptor(from: fileName, fallbackIndex: fallbackIndex)
        let seasonOrder = parsed.season == 0 ? Int.max : parsed.season
        let segmentOrder = parsed.segmentIndex ?? Int.max
        return (
            seasonOrder,
            parsed.episode,
            String(format: "%02d|%@|%06d|%@", parsed.sortBucket, parsed.variantSortKey, segmentOrder, fileName.lowercased())
        )
    }

    nonisolated static func playbackSortPrecedes(
        lhsRelativePath: String,
        lhsFileName: String,
        lhsFallbackIndex: Int,
        rhsRelativePath: String,
        rhsFileName: String,
        rhsFallbackIndex: Int
    ) -> Bool {
        let lhsParsed = parseEpisodeInfo(from: lhsFileName, fallbackIndex: lhsFallbackIndex)
        let rhsParsed = parseEpisodeInfo(from: rhsFileName, fallbackIndex: rhsFallbackIndex)
        if lhsParsed.isTVShow || rhsParsed.isTVShow {
            let lhsEpisodeKey = episodeSortKey(for: lhsFileName, fallbackIndex: lhsFallbackIndex)
            let rhsEpisodeKey = episodeSortKey(for: rhsFileName, fallbackIndex: rhsFallbackIndex)
            if lhsEpisodeKey != rhsEpisodeKey {
                return lhsEpisodeKey < rhsEpisodeKey
            }
        }

        let lhsPartIndex = moviePartSortIndex(in: "\(lhsRelativePath)/\(lhsFileName)") ?? Int.max
        let rhsPartIndex = moviePartSortIndex(in: "\(rhsRelativePath)/\(rhsFileName)") ?? Int.max
        if lhsPartIndex != rhsPartIndex {
            return lhsPartIndex < rhsPartIndex
        }

        let lhsPath = lhsRelativePath.isEmpty ? lhsFileName : lhsRelativePath
        let rhsPath = rhsRelativePath.isEmpty ? rhsFileName : rhsRelativePath
        let pathCompare = lhsPath.localizedStandardCompare(rhsPath)
        if pathCompare != .orderedSame {
            return pathCompare == .orderedAscending
        }

        let nameCompare = lhsFileName.localizedStandardCompare(rhsFileName)
        if nameCompare != .orderedSame {
            return nameCompare == .orderedAscending
        }

        return lhsFallbackIndex < rhsFallbackIndex
    }

    // MARK: - 集序（播放表、分集墙、「下一集」「继续播放」共用）

    /// 用户在分集弹窗里手工改过的季/集，排序时优先级最高。
    nonisolated struct EpisodeOrderOverride {
        let season: Int
        let episode: Int
    }

    /// 文件名里写死的季号：只有 `S02E03` 这种才算「文件名自己声明了季号」。
    /// `第 03 集`、`E03` 只给集号，季号留给目录名决定，否则多季目录会被压成同一季交错播放。
    nonisolated static func explicitFileNameSeason(from fileName: String) -> Int? {
        let fileStem = ((fileName as NSString).lastPathComponent as NSString).deletingPathExtension
        guard let match = fileStem.range(of: #"[sS](\d{1,2})[eE][pP]?(\d{1,3})"#, options: .regularExpression) else {
            return nil
        }
        let parts = String(fileStem[match]).uppercased().components(separatedBy: "E")
        guard parts.count == 2 else { return nil }
        return Int(parts[0].replacingOccurrences(of: "S", with: ""))
    }

    /// 目录名里写明的季号（Season 2 / 第 2 季 / 全 3 季这类合集范围）。
    nonisolated static func pathSeason(from rawPath: String) -> Int? {
        if let value = parseMultiSeasonRangeStart(from: rawPath), value > 0 { return value }
        return parsePreferredSeason(from: rawPath)
    }

    /// 一集最终归到哪一季：手工修正 > 文件名写死的 Sxx > 目录季号 > 文件名默认季号。
    nonisolated static func resolvedEpisodeSeason(
        relativePath: String,
        fileName: String,
        fallbackIndex: Int,
        overrideSeason: Int? = nil
    ) -> Int {
        if let overrideSeason { return overrideSeason }
        if let explicit = explicitFileNameSeason(from: fileName) { return explicit }
        if let season = pathSeason(from: relativePath) { return season }
        return parseEpisodeDescriptor(from: fileName, fallbackIndex: fallbackIndex).season
    }

    /// 集序比较：季号、集号、同集内的分段/版本明细，最后才落到 `playbackSortPrecedes` 的路径序。
    nonisolated static func episodeAwareSortKey(
        relativePath: String,
        fileName: String,
        fallbackIndex: Int,
        override: EpisodeOrderOverride?
    ) -> (Int, Int, String) {
        let parsed = parseEpisodeDescriptor(from: fileName, fallbackIndex: fallbackIndex)
        let season = resolvedEpisodeSeason(
            relativePath: relativePath, fileName: fileName, fallbackIndex: fallbackIndex, overrideSeason: override?.season)
        let episode = override?.episode ?? parsed.episode
        let segmentOrder = parsed.segmentIndex ?? Int.max
        let detailKey = String(
            format: "%02d|%@|%06d|%@", parsed.sortBucket, parsed.variantSortKey, segmentOrder, fileName.lowercased())
        return (season == 0 ? Int.max : season, episode, detailKey)
    }

    /// 播放表和分集墙必须用的同一条比较。以前两处各排各的：墙上写着第 2 季，播完第 1 季第 1 集
    /// 却跳到第 2 季第 1 集，中间几集既不播也不标。
    nonisolated static func episodeAwarePlaybackSortPrecedes(
        lhsRelativePath: String,
        lhsFileName: String,
        lhsFallbackIndex: Int,
        lhsOverride: EpisodeOrderOverride?,
        rhsRelativePath: String,
        rhsFileName: String,
        rhsFallbackIndex: Int,
        rhsOverride: EpisodeOrderOverride?
    ) -> Bool {
        let lhsIsEpisode = parseEpisodeInfo(from: lhsFileName, fallbackIndex: lhsFallbackIndex).isTVShow
            || isLikelyTVEpisodePath(lhsRelativePath)
        let rhsIsEpisode = parseEpisodeInfo(from: rhsFileName, fallbackIndex: rhsFallbackIndex).isTVShow
            || isLikelyTVEpisodePath(rhsRelativePath)
        if lhsIsEpisode || rhsIsEpisode || lhsOverride != nil || rhsOverride != nil {
            let lhsKey = episodeAwareSortKey(
                relativePath: lhsRelativePath, fileName: lhsFileName, fallbackIndex: lhsFallbackIndex, override: lhsOverride)
            let rhsKey = episodeAwareSortKey(
                relativePath: rhsRelativePath, fileName: rhsFileName, fallbackIndex: rhsFallbackIndex, override: rhsOverride)
            if lhsKey != rhsKey { return lhsKey < rhsKey }
        }
        return playbackSortPrecedes(
            lhsRelativePath: lhsRelativePath, lhsFileName: lhsFileName, lhsFallbackIndex: lhsFallbackIndex,
            rhsRelativePath: rhsRelativePath, rhsFileName: rhsFileName, rhsFallbackIndex: rhsFallbackIndex)
    }

    /// 便捷版：直接拿 `EpisodeMetadataOverrideStore` 的修正记录排一组文件。
    nonisolated static func sortedForEpisodePlayback<T>(
        _ files: [T],
        relativePath: (T) -> String,
        fileName: (T) -> String,
        fileId: (T) -> String,
        override: (String) -> EpisodeOrderOverride?
    ) -> [T] {
        files.enumerated().sorted { lhs, rhs in
            episodeAwarePlaybackSortPrecedes(
                lhsRelativePath: relativePath(lhs.element),
                lhsFileName: fileName(lhs.element),
                lhsFallbackIndex: lhs.offset,
                lhsOverride: override(fileId(lhs.element)),
                rhsRelativePath: relativePath(rhs.element),
                rhsFileName: fileName(rhs.element),
                rhsFallbackIndex: rhs.offset,
                rhsOverride: override(fileId(rhs.element)))
        }.map(\.element)
    }

    nonisolated private static func moviePartSortIndex(in raw: String) -> Int? {
        let tokens = raw
            .replacingOccurrences(of: #"[\\/\s._\-\[\]\(\)\{\}【】（）,:：]+"#, with: " ", options: .regularExpression)
            .split(separator: " ")
            .map(String.init)
        let prefixes = ["volume", "part", "disc", "disk", "dvd", "vol", "pt", "cd"]

        for (index, rawToken) in tokens.enumerated() {
            if let chinesePart = chineseMoviePartIndex(rawToken) {
                return chinesePart
            }

            let token = rawToken.lowercased()
            for prefix in prefixes {
                if token == prefix {
                    if index + 1 < tokens.count,
                       let separatedPart = parseMoviePartToken(tokens[index + 1]) {
                        return separatedPart
                    }
                } else if token.hasPrefix(prefix),
                          let joinedPart = parseMoviePartToken(String(token.dropFirst(prefix.count))) {
                    return joinedPart
                }
            }
        }

        return nil
    }

    nonisolated private static func parseMoviePartToken(_ token: String?) -> Int? {
        guard let token else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let numeric = Int(trimmed), numeric > 0 {
            return numeric
        }
        if let chinesePart = chineseMoviePartIndex(trimmed) {
            return chinesePart
        }
        return romanNumberValue(trimmed)
    }

    nonisolated private static func chineseMoviePartIndex(_ token: String) -> Int? {
        switch token {
        case "上", "上半", "上篇", "前篇":
            return 1
        case "下", "下半", "下篇", "后篇", "後篇":
            return 2
        default:
            return nil
        }
    }

    nonisolated private static func romanNumberValue(_ token: String) -> Int? {
        let characters = Array(token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
        guard !characters.isEmpty else { return nil }

        func value(for character: Character) -> Int? {
            switch character {
            case "I": return 1
            case "V": return 5
            case "X": return 10
            case "L": return 50
            case "C": return 100
            case "D": return 500
            case "M": return 1000
            default: return nil
            }
        }

        var total = 0
        for index in characters.indices {
            guard let current = value(for: characters[index]) else { return nil }
            let next = index + 1 < characters.count ? value(for: characters[index + 1]) ?? 0 : 0
            total += current < next ? -current : current
        }
        return total > 0 ? total : nil
    }
    
    nonisolated private static func extractChineseTitle(from tokens: [String]) -> String? {
        let genericChineseTokens: Set<String> = [
            "电影", "電影", "电影版", "電影版", "剧场版", "劇場版", "映画", "完全版", "总集篇", "總集篇",
            "特别篇", "特別篇", "花絮", "幕后", "幕後", "特典", "附赠", "附贈", "预告片", "預告片", "样片", "樣片"
        ]
        var groups: [[String]] = []
        var current: [String] = []
        
        for token in tokens {
            let hasChinese = token.range(of: #"\p{Han}"#, options: .regularExpression) != nil
            let normalizedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let isGenericChineseToken = genericChineseTokens.contains(normalizedToken)
            let isNumericSuffix = !current.isEmpty && token.range(of: #"^\d+$"#, options: .regularExpression) != nil
            if hasChinese && !isGenericChineseToken {
                current.append(token)
            } else if isNumericSuffix {
                current.append(token)
            } else if !current.isEmpty {
                groups.append(current)
                current = []
            }
        }
        if !current.isEmpty { groups.append(current) }
        
        let merged = groups
            .max(by: { $0.joined().count < $1.joined().count })?
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let merged, !merged.isEmpty else { return nil }
        return trimChineseSupplementTitle(merged)
    }

    nonisolated private static func trimChineseSupplementTitle(_ input: String) -> String {
        let markers = ["特典", "特別收錄", "特别收录", "特別收录", "花絮", "幕后", "幕後", "附赠", "附贈", "预告片", "預告片", "样片", "樣片"]
        for marker in markers {
            guard let range = input.range(of: marker) else { continue }
            let prefix = String(input[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.count >= 2 {
                return prefix
            }
        }
        return input
    }

    nonisolated private static func isGenericDiscOrVolumeFolder(_ input: String) -> Bool {
        let token = input
            .replacingOccurrences(of: #"[._\-\s]+"#, with: "", options: .regularExpression)
            .lowercased()
        return token.range(of: #"^(vol(ume)?\d{0,2}|disc\d{0,2}|disk\d{0,2}|dvd\d{0,2}|cd\d{0,2}|bdrom|bdmv)$"#, options: .regularExpression) != nil
    }
    
    nonisolated private static func extractForeignTitle(from tokens: [String]) -> String? {
        let noiseTokens: Set<String> = [
            "tx", "mweb", "adweb", "web", "dl", "bluray", "bdrip", "webrip",
            "proper", "repack", "remastered", "extended", "unrated",
            "vol", "volume", "disc", "disk", "cd", "part", "bonus", "extra", "extras",
            "featurette", "trailer", "sample", "cmctv", "bdrom", "bdmv", "special", "features", "anniversary", "edition",
            "avc", "vc1", "lpcm", "truehd", "ma", "usa", "ger", "gbr", "uk", "jpn", "jap", "kor", "chn", "hkg", "tw"
        ]
        let leadingNumericTitleIndexes: Set<Int> = {
            var indexes: [Int] = []
            for (index, token) in tokens.enumerated() {
                guard token.range(of: #"^\d{1,2}$"#, options: .regularExpression) != nil else { break }
                indexes.append(index)
            }
            return indexes.count >= 2 ? Set(indexes) : []
        }()
        let filtered = tokens.enumerated().compactMap { index, token -> String? in
            let lower = token.lowercased()
            if noiseTokens.contains(lower) { return nil }
            if lower.hasPrefix("-") || lower.hasSuffix("-") { return nil }
            if lower.range(of: #"^\d+$"#, options: .regularExpression) != nil && !leadingNumericTitleIndexes.contains(index) { return nil }
            if lower.range(of: #"^(disc|disk|cd|dvd)$"#, options: .regularExpression) != nil { return nil }
            if lower.range(of: #"^(disc|disk|cd|dvd)[-_ ]?\d{1,2}$"#, options: .regularExpression) != nil { return nil }
            if lower.range(of: #"^(vol|volume)[-_ ]?\d{1,2}([\-–]\d{1,2})?$"#, options: .regularExpression) != nil { return nil }
            if lower.range(of: #"^[se]\d{1,3}$"#, options: .regularExpression) != nil { return nil }
            if lower.range(of: #"^(x|h)?26[45]$"#, options: .regularExpression) != nil { return nil }
            if lower.range(of: #"^(aac|ac3|eac3|ddp|dts|truehd|flac|mp3)\d*(\.\d+)?$"#, options: .regularExpression) != nil { return nil }
            if lower.range(of: #"^\d{1,2}bit$"#, options: .regularExpression) != nil { return nil }
            if lower.range(of: #"^cctv\d*k?$"#, options: .regularExpression) != nil { return nil }
            guard token.range(of: #"\p{Han}"#, options: .regularExpression) == nil,
                  token.range(of: #"^[\p{L}0-9'&:+-]+$"#, options: .regularExpression) != nil else {
                return nil
            }
            return token
        }
        let merged = filtered.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !merged.isEmpty else { return nil }
        let cleanedMerged = trimForeignSupplementTitle(merged)
        let lowered = cleanedMerged.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lowered.range(of: #"^(vol|volume|disc|disk|cd|part)\s*\d*$"#, options: .regularExpression) != nil {
            return nil
        }
        return cleanedMerged.isEmpty ? nil : cleanedMerged
    }

    nonisolated private static func trimForeignSupplementTitle(_ input: String) -> String {
        var result = input
        let suffixPatterns = [
            #"(?i)\s+the\s+movie$"#,
            #"(?i)\s+main\s+feature$"#,
            #"(?i)\s+feature\s+film$"#
        ]
        for pattern in suffixPatterns {
            result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func extractEpisodeDetailInfo(
        from fileStem: String,
        episodeMarkerRange: Range<String.Index>?
    ) -> (segmentIndex: Int?, segmentLabel: String?, variantTitle: String?) {
        guard let episodeMarkerRange else { return (nil, nil, nil) }
        let suffix = String(fileStem[episodeMarkerRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty else { return (nil, nil, nil) }

        let tokens = tokenizeEpisodeDetail(suffix)
        guard !tokens.isEmpty else { return (nil, nil, nil) }

        let segment = detectEpisodeSegment(in: tokens)
        let variantTokens = tokens.enumerated().compactMap { index, token -> String? in
            if segment.consumedIndexes.contains(index) { return nil }
            if isEpisodeDetailNoiseToken(token) { return nil }
            return token
        }
        let variantTitle = buildEpisodeVariantTitle(from: variantTokens)
        return (segment.index, segment.label, variantTitle)
    }

    nonisolated private static func tokenizeEpisodeDetail(_ input: String) -> [String] {
        let normalized = input
            .replacingOccurrences(of: #"[._\-]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[\\[\\]\\(\\)\\{\\}【】（）《》「」『』〔〕〖〗,:：]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }
        return normalized.split(separator: " ").map(String.init)
    }

    nonisolated private static func detectEpisodeSegment(in tokens: [String]) -> (index: Int?, label: String?, consumedIndexes: Set<Int>) {
        let chineseSegments: [String: (Int, String)] = [
            "上": (1, "Part 1"),
            "上半": (1, "Part 1"),
            "上篇": (1, "Part 1"),
            "前篇": (1, "Part 1"),
            "下": (2, "Part 2"),
            "下半": (2, "Part 2"),
            "下篇": (2, "Part 2"),
            "后篇": (2, "Part 2"),
            "後篇": (2, "Part 2")
        ]

        for (index, rawToken) in tokens.enumerated() {
            let token = rawToken.lowercased()
            if let detected = detectSegmentIndex(in: token, prefixes: ["part", "pt", "cd", "disc"]) {
                return (detected, "Part \(detected)", [index])
            }
            if ["part", "pt", "cd", "disc"].contains(token),
               index + 1 < tokens.count,
               let numeric = Int(tokens[index + 1]), numeric > 0 {
                return (numeric, "Part \(numeric)", [index, index + 1])
            }
            if let mapped = chineseSegments[rawToken] {
                return (mapped.0, mapped.1, [index])
            }
        }
        return (nil, nil, [])
    }

    nonisolated private static func detectSegmentIndex(in token: String, prefixes: [String]) -> Int? {
        for prefix in prefixes where token.hasPrefix(prefix) {
            let digits = String(token.dropFirst(prefix.count))
            if let value = Int(digits), value > 0 {
                return value
            }
        }
        return nil
    }

    nonisolated private static func isEpisodeDetailNoiseToken(_ token: String) -> Bool {
        let lower = token.lowercased()
        if lower.isEmpty { return true }
        if isReleaseMetadataToken(lower) { return true }
        if [
            "web", "dl", "blu", "ray", "uhd", "hdr", "hdr10", "hdr10+", "dv",
            "hdtv", "tv", "rip", "remux", "proper", "repack", "complete"
        ].contains(lower) { return true }
        if lower.range(of: #"^(chs|cht|gb|big5|简繁|中字|内封|内挂|外挂)$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^(hdtv|uhdtv|web-dl|bluray|blu-ray|remux|hevc|x265|x264|h264|h265|hdr10\+?)$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^(cmctv|cctv\d*k?|mweb|adweb|tx|nf|amzn|dsnp|hmax|max|atvp|appletv|hulu|cr)$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^(19|20)\d{2}$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^\d{3,4}p$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^v\d+$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^(s\d{1,2}e[p]?\d{1,3}|ep?\d{1,3})$"#, options: .regularExpression) != nil { return true }
        return false
    }

    nonisolated private static func buildEpisodeVariantTitle(from tokens: [String]) -> String? {
        let cleaned = tokens
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let title = cleaned.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return title
    }

    nonisolated private static func normalizedEpisodeDetailKey(_ input: String?) -> String {
        guard let input, !input.isEmpty else { return "" }
        return input
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .replacingOccurrences(of: #"[^\p{L}\p{N}]"#, with: "", options: .regularExpression)
            .lowercased()
    }

    nonisolated private static func truncateBeforeReleaseMetadata(_ input: String) -> String {
        let normalized = input
            .replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = normalized.split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return input }

        var endIndex = tokens.count
        for (idx, rawToken) in tokens.enumerated() {
            let token = rawToken.lowercased()
            if isReleaseMetadataToken(token) {
                endIndex = idx
                break
            }
        }
        guard endIndex > 0 else { return normalized }
        return tokens.prefix(endIndex).joined(separator: " ")
    }

    nonisolated private static func isReleaseMetadataToken(_ token: String) -> Bool {
        if token.range(of: #"^[se]\d{1,3}$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^s\d{1,2}e[p]?\d{1,3}$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^ep?\d{1,3}$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^\d{3,4}p$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(4k|uhd|hdr|dv|atmos|ddp\d*(\.\d+)?|aac\d*(\.\d+)?|ac3|eac3|dts|dts[- ]?hd|truehd|lpcm|flac|mp3)$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(x|h)?26[45]$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(web|webdl|webrip|bluray|blu-ray|bdrip|remux|avc|vc-?1)$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(amzn|nf|netflix|dsnp|disney|hmax|max|atvp|appletv|hulu|cr)$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(flux|ntb|cakes|tgx|successfulcrab)$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(bonus|extra|extras|featurette|trailer|sample)$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(disc|disk|cd|dvd)$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(disc|disk|cd|dvd)[-_ ]?\d{1,2}$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(bdrom|bdmv)$"#, options: .regularExpression) != nil { return true }
        if token.range(of: #"^(vol|volume)[-_ ]?\d{1,2}([\-–]\d{1,2})?$"#, options: .regularExpression) != nil { return true }
        return false
    }

    nonisolated private static func extractYear(from text: String) -> String? {
        let ns = text as NSString
        let regex = try? NSRegularExpression(pattern: #"(19\d{2}|20\d{2})"#, options: [])
        let matches = regex?.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) ?? []
        for match in matches {
            guard match.range.length == 4 else { continue }
            let yearText = ns.substring(with: match.range)
            guard let year = Int(yearText), year >= 1900, year <= 2099 else { continue }
            // 前后只要不是数字即可，允许后面直接跟 S01EP01 这类标记。
            let prevIsDigit: Bool = {
                guard match.range.location > 0 else { return false }
                let prev = ns.substring(with: NSRange(location: match.range.location - 1, length: 1))
                return prev.range(of: #"^\d$"#, options: .regularExpression) != nil
            }()
            let nextIsDigit: Bool = {
                let nextLocation = match.range.location + match.range.length
                guard nextLocation < ns.length else { return false }
                let next = ns.substring(with: NSRange(location: nextLocation, length: 1))
                return next.range(of: #"^\d$"#, options: .regularExpression) != nil
            }()
            if !prevIsDigit && !nextIsDigit {
                return yearText
            }
        }
        return nil
    }

    nonisolated private static func chooseReleaseYear(from text: String) -> String? {
        let candidates = extractYearCandidates(from: text)
        guard !candidates.isEmpty else { return nil }
        if candidates.count >= 2 {
            let first = candidates[0]
            let second = candidates[1]
            let ns = text as NSString
            let compactPrefix = ns.substring(with: NSRange(location: 0, length: min(ns.length, 12)))
                .replacingOccurrences(of: #"[.\-_/\s]+"#, with: "", options: .regularExpression)
            if compactPrefix.hasPrefix(first) {
                return second
            }
        }
        return candidates[0]
    }

    nonisolated private static func extractYearCandidates(from text: String) -> [String] {
        let ns = text as NSString
        let regex = try? NSRegularExpression(pattern: #"(19\d{2}|20\d{2})"#, options: [])
        let matches = regex?.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) ?? []
        var years: [String] = []
        for match in matches {
            guard match.range.length == 4 else { continue }
            let yearText = ns.substring(with: match.range)
            guard let year = Int(yearText), year >= 1900, year <= 2099 else { continue }
            let prevIsDigit: Bool = {
                guard match.range.location > 0 else { return false }
                let prev = ns.substring(with: NSRange(location: match.range.location - 1, length: 1))
                return prev.range(of: #"^\d$"#, options: .regularExpression) != nil
            }()
            let nextIsDigit: Bool = {
                let nextLocation = match.range.location + match.range.length
                guard nextLocation < ns.length else { return false }
                let next = ns.substring(with: NSRange(location: nextLocation, length: 1))
                return next.range(of: #"^\d$"#, options: .regularExpression) != nil
            }()
            if !prevIsDigit && !nextIsDigit {
                years.append(yearText)
            }
        }
        return years
    }

    nonisolated private static func mergeSplitTitleSegments(previous: String, current: String) -> String {
        let prev = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let curr = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prev.isEmpty else { return curr }
        guard !curr.isEmpty else { return prev }
        guard !isGenericDiscOrVolumeFolder(prev), !isReleaseMetadataToken(prev.lowercased()) else { return curr }
        let prevHasTitle = prev.range(of: #"[A-Za-z\p{Han}]"#, options: .regularExpression) != nil
        let currHasTitle = curr.range(of: #"[A-Za-z\p{Han}]"#, options: .regularExpression) != nil
        guard prevHasTitle && currHasTitle else { return curr }
        return "\(prev) \(curr)"
    }

    nonisolated private static func extractBracketedChineseTitle(from text: String) -> String? {
        let pattern = #"(?:\[|\(|【|（)\s*([\p{Han}\d]{2,})\s*(?:\]|\)|】|）)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: text, options: [], range: fullRange), match.numberOfRanges > 1 else {
            return nil
        }
        let value = ns.substring(with: match.range(at: 1))
            .replacingOccurrences(of: #"\d{1,3}\s*周年\s*纪念版"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(花絮|幕后花絮|幕后特辑|幕后|特典|附赠|预告片|样片)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    nonisolated private static func chineseNumberToInt(_ input: String) -> Int? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let map: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        if text == "十" { return 10 }
        if text.hasPrefix("十") {
            let ones = text.dropFirst().first.flatMap { map[$0] } ?? 0
            return 10 + ones
        }
        if let idx = text.firstIndex(of: "十") {
            let tensChar = text[text.startIndex]
            let tens = map[tensChar] ?? 0
            let ones = text[text.index(after: idx)...].first.flatMap { map[$0] } ?? 0
            return tens * 10 + ones
        }
        if text.count == 1, let first = text.first { return map[first] }
        return nil
    }
}

class MediaLibraryManager {
    private let dbQueue: any DatabaseWriter

    init(dbQueue: (any DatabaseWriter)? = nil) {
        if let dbQueue {
            self.dbQueue = dbQueue
            return
        }
        guard let sharedQueue = AppDatabase.shared.dbQueue else {
            fatalError("AppDatabase has not been initialized. Call AppDatabase.shared.setup(databaseURL:) before creating MediaLibraryManager.")
        }
        self.dbQueue = sharedQueue
    }

    fileprivate func sourceExists(_ sourceID: Int64) async throws -> Bool {
        try await dbQueue.read { db in
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM mediaSource WHERE id = ? AND COALESCE(isEnabled, 1) = 1",
                arguments: [sourceID]
            ) ?? 0
            return count > 0
        }
    }
    
    func fetchAllMovies() throws -> [Movie] {
        try dbQueue.read { db in
            try Movie.fetchVisibleLibrary(in: db)
        }
    }

    func cleanupExpiredDisabledSources(retention: TimeInterval = 30 * 24 * 60 * 60) throws {
        let cutoff = Date().timeIntervalSince1970 - retention
        var removedFileIDs: [String] = []

        try dbQueue.write { db in
            removedFileIDs = try String.fetchAll(
                db,
                sql: """
                SELECT id
                FROM videoFile
                WHERE sourceId IN (
                    SELECT id
                    FROM mediaSource
                    WHERE COALESCE(isEnabled, 1) = 0
                      AND disabledAt IS NOT NULL
                      AND disabledAt <= ?
                )
                """,
                arguments: [cutoff]
            )

            guard !removedFileIDs.isEmpty else { return }

            try db.execute(
                sql: """
                DELETE FROM videoFile
                WHERE sourceId IN (
                    SELECT id
                    FROM mediaSource
                    WHERE COALESCE(isEnabled, 1) = 0
                      AND disabledAt IS NOT NULL
                      AND disabledAt <= ?
                )
                """,
                arguments: [cutoff]
            )
            try db.execute(sql: "DELETE FROM movie WHERE id NOT IN (SELECT DISTINCT movieId FROM videoFile WHERE movieId IS NOT NULL)")
        }

        guard !removedFileIDs.isEmpty else { return }
        ThumbnailManager.shared.removeAssets(for: removedFileIDs)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .libraryUpdated, object: nil)
        }
    }
    
    func batchLockAllMovies() async throws {
        try await dbQueue.write { db in try db.execute(sql: "UPDATE movie SET isLocked = 1") }
        await MainActor.run { NotificationCenter.default.post(name: .libraryUpdated, object: nil) }
    }
    
    func updateVideoFileMatch(fileId: String, newTMDBMovieId: Int64) throws {
        try dbQueue.write { db in
            guard var file = try VideoFile.fetchOne(db, key: fileId) else { return }
            let oldFakeMovieId = file.movieId; file.mediaType = "movie"; file.movieId = newTMDBMovieId; file.episodeId = nil
            try file.update(db); if let fakeId = oldFakeMovieId, fakeId < 0 { _ = try Movie.deleteOne(db, key: fakeId) }
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: .libraryUpdated, object: nil) }
    }

    func hasPendingMetadataScrape(sourceIDs: [Int64]? = nil) async throws -> Bool {
        try await dbQueue.read { db in
            var sql = """
            SELECT COUNT(*)
            FROM videoFile
            JOIN mediaSource ON mediaSource.id = videoFile.sourceId
            WHERE videoFile.mediaType = 'unmatched'
              AND COALESCE(mediaSource.isEnabled, 1) = 1
            """
            var arguments = StatementArguments()
            if let sourceIDs, !sourceIDs.isEmpty {
                let placeholders = Array(repeating: "?", count: sourceIDs.count).joined(separator: ",")
                sql += " AND videoFile.sourceId IN (\(placeholders))"
                for sourceID in sourceIDs {
                    arguments += [sourceID]
                }
            }
            let count = try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0
            return count > 0
        }
    }
    
    // 🌟 核心升级：3轮递进式自动刮削引擎
    func processUnmatchedFiles(
        sourceID: Int64? = nil,
        placeholderMovieID: Int64? = nil,
        exposeFailures: Bool = true
    ) async throws {
        // 短剧支持之前入库的老库先按目录合并成整部，再进刮削队列
        let reclassification = try await reclassifyExistingShortDramaEntries(sourceID: sourceID)
        if reclassification.mergedDirectories > 0 || reclassification.taggedDirectories > 0
            || reclassification.backfilledMetadataRows > 0 || reclassification.stampedEntries > 0 {
            print("🧩 短剧重分类：合并 \(reclassification.mergedDirectories) 个旧目录，只补标签 \(reclassification.taggedDirectories) 个目录，补齐旁表 \(reclassification.backfilledMetadataRows) 条，形态落库 \(reclassification.stampedEntries) 个文件")
        }

        let unmatchedFiles = try await dbQueue.read { db in
            if let sourceID, let placeholderMovieID {
                return try VideoFile.fetchAll(
                    db,
                    sql: """
                    SELECT videoFile.*
                    FROM videoFile
                    JOIN mediaSource ON mediaSource.id = videoFile.sourceId
                    WHERE videoFile.mediaType = 'unmatched'
                      AND videoFile.sourceId = ?
                      AND videoFile.movieId = ?
                      AND COALESCE(mediaSource.isEnabled, 1) = 1
                    """,
                    arguments: [sourceID, placeholderMovieID]
                )
            }
            if let sourceID {
                return try VideoFile.fetchAll(
                    db,
                    sql: """
                    SELECT videoFile.*
                    FROM videoFile
                    JOIN mediaSource ON mediaSource.id = videoFile.sourceId
                    WHERE videoFile.mediaType = 'unmatched'
                      AND videoFile.sourceId = ?
                      AND COALESCE(mediaSource.isEnabled, 1) = 1
                    """,
                    arguments: [sourceID]
                )
            }
            if let placeholderMovieID {
                return try VideoFile.fetchAll(
                    db,
                    sql: """
                    SELECT videoFile.*
                    FROM videoFile
                    JOIN mediaSource ON mediaSource.id = videoFile.sourceId
                    WHERE videoFile.mediaType = 'unmatched'
                      AND videoFile.movieId = ?
                      AND COALESCE(mediaSource.isEnabled, 1) = 1
                    """,
                    arguments: [placeholderMovieID]
                )
            }
            return try VideoFile.fetchVisibleUnmatched(in: db)
        }
        if unmatchedFiles.isEmpty {
            print("🤖 递进刮削器：没有找到需要刮削的新文件。")
            return
        }
        
        let representativeFiles = representativeUnmatchedFiles(from: unmatchedFiles)
        print("🤖 递进刮削器：开始刮削 \(representativeFiles.count) 个影视条目（来自 \(unmatchedFiles.count) 个新文件）...")
        
        var tvAutoReuseCache: [String: TMDBResult] = [:]
        // 豆瓣有 12 秒闸门，单轮扫描的短剧请求按配额发，用完的条目下次扫描接着补
        var shortDramaDoubanBudget = ShortDrama.doubanBudgetPerScan()
        // 连续失败满 3 次、本轮直接跳过的条目数（手动扫描刮削会清零账本，见 PosterWallView）
        var skippedGaveUpEntries = 0

        for file in representativeFiles {
            try Task.checkCancellation()
            guard try await sourceExists(file.sourceId) else { continue }
            let isStillUnmatched = try await dbQueue.read { db -> Bool in
                guard let current = try VideoFile.fetchOne(db, key: file.id) else { return false }
                return current.mediaType == "unmatched"
            }
            guard isStillUnmatched else { continue }
            if let movieId = file.movieId { let isLocked = try await dbQueue.read { db in try Movie.fetchOne(db, key: movieId)?.isLocked ?? false }; if isLocked { continue } }

            // 认不出的条目以前每轮扫描都要把 5 种查询全打一遍，整库一直空转。
            // 现在按代表文件记账，自动连续失败 3 次就不再自动刮；手动点「扫描刮削」会清零账本。
            let failureTarget = ScrapeFailureTracker.Target.scrape(file.id)
            guard ScrapeFailureTracker.shared.allowsAutoAttempt(failureTarget) else {
                skippedGaveUpEntries += 1
                continue
            }

            if file.isShortDrama {
                // 短剧按整部处理：一次目录一次来源查询，走完来源链就收尾
                try await scrapeShortDramaEntry(
                    for: file,
                    doubanBudget: &shortDramaDoubanBudget,
                    tvCache: &tvAutoReuseCache
                )
                continue
            }
            
            if let reuseKey = tvAutoReuseKey(for: file),
               let cached = tvAutoReuseCache[reuseKey],
               shouldAutoReuseTVResult(cached, for: file) {
                print("   🔁 自动复用上一集刮削结果：\(cached.displayTitle)")
                try await handleSuccessfulScrape(cached, for: file, tvCache: &tvAutoReuseCache)
                continue
            }

            let extraction = extractTitlesAndYear(from: file)
            let targetYear = extraction.year
            let preferredMediaType: String? = {
                if MediaNameParser.isLikelyTVEpisodePath(file.relativePath) || MediaNameParser.isLikelyTVEpisodePath(file.fileName) { return "tv" }
                if MediaNameParser.isLikelyMoviePath(file.relativePath) || MediaNameParser.isLikelyMoviePath(file.fileName) { return "movie" }
                return nil
            }()
            let preferredSeason = MediaNameParser.resolvePreferredSeason(
                from: file.relativePath,
                fileName: file.fileName,
                fallbackIndex: 0
            )
            let yearForSearch = targetYear
            
            print("\n🎬 正在处理文件: \(file.fileName)")
            
            // --- 尝试 1: 中文名 + 年份 (精准模式) ---
            if let cnTitle = extraction.chineseTitle, !cnTitle.isEmpty {
                print("   👉 尝试 [1/3] 精准模式 (中文+年份): [\(cnTitle)] 年份权重: [\(targetYear ?? "无")]")
                if let tmdbResult = try await TMDBService.shared.multiSearch(
                    query: cnTitle,
                    year: yearForSearch,
                    preferredMediaType: preferredMediaType,
                    preferredSeason: preferredSeason,
                    secondaryQuery: extraction.foreignTitle
                ) {
                    if !isYearPlausibleMatch(
                        result: tmdbResult,
                        targetYear: targetYear,
                        preferredMediaType: preferredMediaType,
                        preferredSeason: preferredSeason,
                        tolerance: 1
                    ) {
                        print("   ⚠️ [尝试 1] 命中但年份偏差过大，继续尝试下一轮：\(tmdbResult.displayTitle)")
                    } else {
                        print("   ✅ [尝试 1] 刮削成功: \(tmdbResult.displayTitle)")
                        try await handleSuccessfulScrape(tmdbResult, for: file, tvCache: &tvAutoReuseCache)
                        continue
                    }
                }
            }
            
            // --- 尝试 2: 父文件夹中文名 + 年份（文件名中文不可靠时回退） ---
            if let folderChinese = extraction.parentChineseTitle,
               !folderChinese.isEmpty,
               folderChinese != extraction.chineseTitle {
                print("   👉 尝试 [2/4] 回退模式 (父目录中文+年份): [\(folderChinese)] 年份权重: [\(targetYear ?? "无")]")
                if let tmdbResult = try await TMDBService.shared.multiSearch(
                    query: folderChinese,
                    year: yearForSearch,
                    preferredMediaType: preferredMediaType,
                    preferredSeason: preferredSeason,
                    secondaryQuery: extraction.foreignTitle
                ) {
                    if !isYearPlausibleMatch(
                        result: tmdbResult,
                        targetYear: targetYear,
                        preferredMediaType: preferredMediaType,
                        preferredSeason: preferredSeason,
                        tolerance: 1
                    ) {
                        print("   ⚠️ [尝试 2] 命中但年份偏差过大，继续尝试下一轮：\(tmdbResult.displayTitle)")
                    } else {
                        print("   ✅ [尝试 2] 回退刮削成功: \(tmdbResult.displayTitle)")
                        try await handleSuccessfulScrape(tmdbResult, for: file, tvCache: &tvAutoReuseCache)
                        continue
                    }
                }
            }
            
            // --- 尝试 3: 外文名 + 年份（中文名缺失或尝试失败后降级） ---
            if let foreignTitle = extraction.foreignTitle, !foreignTitle.isEmpty {
                let foreignCandidates = buildForeignQueryCandidates(from: foreignTitle)
                var matchedInForeignTry = false
                for (queryIndex, queryTitle) in foreignCandidates.enumerated() {
                    let suffix = foreignCandidates.count > 1 ? " #\(queryIndex + 1)" : ""
                    print("   👉 尝试 [3/4] 降级模式\(suffix) (外文+年份): [\(queryTitle)] 年份权重: [\(targetYear ?? "无")]")
                    if let tmdbResult = try await TMDBService.shared.multiSearch(
                        query: queryTitle,
                        year: yearForSearch,
                        preferredMediaType: preferredMediaType,
                        preferredSeason: preferredSeason,
                        secondaryQuery: extraction.chineseTitle
                    ) {
                        if !isYearPlausibleMatch(
                            result: tmdbResult,
                            targetYear: targetYear,
                            preferredMediaType: preferredMediaType,
                            preferredSeason: preferredSeason,
                            tolerance: 1
                        ) {
                            print("   ⚠️ [尝试 3] 命中但年份偏差过大，继续尝试下一轮：\(tmdbResult.displayTitle)")
                            continue
                        }
                        print("   ✅ [尝试 3] 刮削成功: \(tmdbResult.displayTitle)")
                        try await handleSuccessfulScrape(tmdbResult, for: file, tvCache: &tvAutoReuseCache)
                        matchedInForeignTry = true
                        break
                    }
                }
                if matchedInForeignTry { continue }
            }
            
            // --- 尝试 4: 完整清洗名兜底 ---
            if let fullTitle = extraction.fullCleanTitle, !fullTitle.isEmpty {
                print("   👉 尝试 [4/5] 兜底模式 (完整清洗名+年份): [\(fullTitle)] 年份权重: [\(targetYear ?? "无")]")
                if let tmdbResult = try await TMDBService.shared.multiSearch(
                    query: fullTitle,
                    year: yearForSearch,
                    preferredMediaType: preferredMediaType,
                    preferredSeason: preferredSeason,
                    secondaryQuery: extraction.foreignTitle ?? extraction.chineseTitle
                ) {
                    if !isYearPlausibleMatch(
                        result: tmdbResult,
                        targetYear: targetYear,
                        preferredMediaType: preferredMediaType,
                        preferredSeason: preferredSeason,
                        tolerance: 1
                    ) {
                        print("   ⚠️ [尝试 4] 命中但年份偏差过大，继续尝试最终降级：\(tmdbResult.displayTitle)")
                    } else {
                        print("   ✅ [尝试 4] 兜底刮削成功: \(tmdbResult.displayTitle)")
                        try await handleSuccessfulScrape(tmdbResult, for: file, tvCache: &tvAutoReuseCache)
                        continue
                    }
                }
            }
            
            // --- 尝试 5: 去空格去数字的纯名字强降级 ---
            if let fullTitle = extraction.fullCleanTitle {
                let fallbackTitle = fullTitle.replacingOccurrences(of: #"[ \d]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                if !fallbackTitle.isEmpty && fallbackTitle != fullTitle {
                    print("   👉 尝试 [5/5] 强降级模式 (纯名字): [\(fallbackTitle)]")
                    if let tmdbResult = try await TMDBService.shared.multiSearch(
                        query: fallbackTitle,
                        preferredMediaType: preferredMediaType,
                        preferredSeason: preferredSeason,
                        secondaryQuery: extraction.foreignTitle ?? extraction.chineseTitle
                    ) {
                        print("   ✅ [尝试 5] 降级刮削成功: \(tmdbResult.displayTitle)")
                        try await handleSuccessfulScrape(tmdbResult, for: file, tvCache: &tvAutoReuseCache)
                    } else {
                        print("   ❌ [尝试 5] 彻底未找到: [\(fullTitle)]")
                    }
                } else {
                    print("   ❌ 彻底未找到: [\(fullTitle)]")
                }
            }

            // 走到这里说明 5 轮查询都没认出来，记一次失败
            ScrapeFailureTracker.shared.recordFailure(failureTarget)
        }

        if skippedGaveUpEntries > 0 {
            print("🤖 递进刮削器：\(skippedGaveUpEntries) 个条目已自动失败 \(ScrapeFailureTracker.maxAutoAttempts) 次，本轮跳过；点首页「扫描刮削」会重新计数。")
        }

        if exposeFailures {
            try await exposeRemainingUnmatchedFiles(sourceID: sourceID, placeholderMovieID: placeholderMovieID)
        }

        await MainActor.run { NotificationCenter.default.post(name: .libraryUpdated, object: nil) }
    }

    func exposeQueuedUnmatchedPlaceholders(sourceID: Int64? = nil) async throws {
        try await dbQueue.write { db in
            let movies: [Movie]
            if let sourceID {
                movies = try Movie.fetchAll(
                    db,
                    sql: """
                    SELECT DISTINCT movie.*
                    FROM movie
                    JOIN videoFile ON videoFile.movieId = movie.id
                    JOIN mediaSource ON mediaSource.id = videoFile.sourceId
                    WHERE videoFile.mediaType = 'unmatched'
                      AND videoFile.sourceId = ?
                      AND movie.id < 0
                      AND COALESCE(mediaSource.isEnabled, 1) = 1
                    """,
                    arguments: [sourceID]
                )
            } else {
                movies = try Movie.fetchAll(
                    db,
                    sql: """
                    SELECT DISTINCT movie.*
                    FROM movie
                    JOIN videoFile ON videoFile.movieId = movie.id
                    JOIN mediaSource ON mediaSource.id = videoFile.sourceId
                    WHERE videoFile.mediaType = 'unmatched'
                      AND movie.id < 0
                      AND COALESCE(mediaSource.isEnabled, 1) = 1
                    """
                )
            }

            for var movie in movies {
                guard !movie.isLocked else { continue }
                guard MediaNameParser.isUsableLibraryDisplayTitle(movie.title) else { continue }
                let currentOverview = movie.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
                if currentOverview == nil || currentOverview?.isEmpty == true || currentOverview == "正在排队等待刮削..." {
                    movie.overview = "等待 TMDB API 连通后自动刮削。"
                    try movie.update(db)
                }
            }
        }
        await MainActor.run { NotificationCenter.default.post(name: .libraryUpdated, object: nil) }
    }

    private func exposeRemainingUnmatchedFiles(sourceID: Int64?, placeholderMovieID: Int64?) async throws {
        try await dbQueue.write { db in
            let files: [VideoFile]
            if let sourceID, let placeholderMovieID {
                files = try VideoFile.fetchAll(
                    db,
                    sql: """
                    SELECT videoFile.*
                    FROM videoFile
                    JOIN mediaSource ON mediaSource.id = videoFile.sourceId
                    WHERE videoFile.mediaType = 'unmatched'
                      AND videoFile.sourceId = ?
                      AND videoFile.movieId = ?
                      AND COALESCE(mediaSource.isEnabled, 1) = 1
                    """,
                    arguments: [sourceID, placeholderMovieID]
                )
            } else if let sourceID {
                files = try VideoFile.fetchAll(
                    db,
                    sql: """
                    SELECT videoFile.*
                    FROM videoFile
                    JOIN mediaSource ON mediaSource.id = videoFile.sourceId
                    WHERE videoFile.mediaType = 'unmatched'
                      AND videoFile.sourceId = ?
                      AND COALESCE(mediaSource.isEnabled, 1) = 1
                    """,
                    arguments: [sourceID]
                )
            } else if let placeholderMovieID {
                files = try VideoFile.fetchAll(
                    db,
                    sql: """
                    SELECT videoFile.*
                    FROM videoFile
                    JOIN mediaSource ON mediaSource.id = videoFile.sourceId
                    WHERE videoFile.mediaType = 'unmatched'
                      AND videoFile.movieId = ?
                      AND COALESCE(mediaSource.isEnabled, 1) = 1
                    """,
                    arguments: [placeholderMovieID]
                )
            } else {
                files = try VideoFile.fetchVisibleUnmatched(in: db)
            }

            let failedMovieIDs = Set(files.compactMap(\.movieId))
            guard !failedMovieIDs.isEmpty else { return }

            for movieID in failedMovieIDs {
                guard var movie = try Movie.fetchOne(db, key: movieID) else { continue }
                movie.overview = "未能自动刮削，可手动重新匹配。"
                movie.isLocked = true
                try movie.update(db)
            }

            for var file in files {
                file.mediaType = "movie"
                try file.update(db)
            }
        }
    }

    private func representativeUnmatchedFiles(from files: [VideoFile]) -> [VideoFile] {
        var seenKeys = Set<String>()
        var representatives: [VideoFile] = []
        let sortedFiles = files.enumerated().sorted { lhs, rhs in
            let lhsKey = representativeScrapeSortKey(for: lhs.element, fallbackIndex: lhs.offset)
            let rhsKey = representativeScrapeSortKey(for: rhs.element, fallbackIndex: rhs.offset)
            if lhsKey.sourceId != rhsKey.sourceId { return lhsKey.sourceId < rhsKey.sourceId }
            if lhsKey.groupKey != rhsKey.groupKey { return lhsKey.groupKey < rhsKey.groupKey }
            if lhsKey.season != rhsKey.season { return lhsKey.season < rhsKey.season }
            if lhsKey.episode != rhsKey.episode { return lhsKey.episode < rhsKey.episode }
            return lhsKey.path.localizedStandardCompare(rhsKey.path) == .orderedAscending
        }.map(\.element)
        for file in sortedFiles {
            let groupKey = representativeGroupKey(for: file)
            guard !seenKeys.contains(groupKey) else { continue }
            seenKeys.insert(groupKey)
            representatives.append(file)
        }
        return representatives
    }

    private func representativeGroupKey(for file: VideoFile) -> String {
        file.movieId.map { "movie:\($0)" } ?? "file:\(file.id)"
    }

    private func representativeScrapeSortKey(
        for file: VideoFile,
        fallbackIndex: Int
    ) -> (sourceId: Int64, groupKey: String, season: Int, episode: Int, path: String) {
        let preferredSeason = MediaNameParser.resolvePreferredSeason(
            from: file.relativePath,
            fileName: file.fileName,
            fallbackIndex: fallbackIndex
        )
        let parsed = MediaNameParser.parseEpisodeInfo(from: file.fileName, fallbackIndex: fallbackIndex)
        let season = parsed.isTVShow ? parsed.season : (preferredSeason ?? Int.max)
        let seasonRank = season == 0 ? Int.max : season
        return (
            sourceId: file.sourceId,
            groupKey: representativeGroupKey(for: file),
            season: seasonRank,
            episode: parsed.episode,
            path: file.relativePath
        )
    }
    
    private func saveScrapingResult(_ tmdbResult: TMDBResult, for file: VideoFile) async throws {
        if let path = tmdbResult.posterPath { PosterManager.shared.downloadPoster(posterPath: path) }
        let extracted = extractTitlesAndYear(from: file)
        let chineseFallback = extracted.chineseTitle ?? extracted.parentChineseTitle
        let resultId = Int64(tmdbResult.id); let oldFakeMovieId = file.movieId; let rTitle = tmdbResult.preferredTitle(chineseFallback: chineseFallback); let rDate = tmdbResult.releaseDate ?? tmdbResult.firstAirDate; let rOverview = tmdbResult.overview; let rPoster = tmdbResult.posterPath; let rVoteAverage = tmdbResult.voteAverage; let rFileId = file.id
        // 形态也在这一步落库：短剧条目保持 shortDrama，其余按来源给的类型记 movie / tv，
        // 首页「只看电影 / 只看剧集」靠的就是这一列。
        let rKind = tmdbResult.mediaType == "tv" ? MediaKindResolver.tv : MediaKindResolver.movie

        // 🌟 导演/主演：强制刮削——只要 TMDB 凭据可用就请求 credits 并更新名单（结果按 TMDB id 缓存，同剧集逐集刮削不重复耗配额；请求为空时保留原值）。
        var rDirectorInfos: [TMDBPersonInfo] = []
        var rCastInfos: [TMDBPersonInfo] = []
        if TMDBService.shared.currentCredentialSource().isAvailable {
            (rDirectorInfos, rCastInfos) = await TMDBService.shared.fetchCredits(id: tmdbResult.id, mediaType: tmdbResult.mediaType)
            // 外文人名换成 TMDB 中文译名（无中文条目时保留原名）
            let localized = await ChineseNameStore.localizeCredits(directors: rDirectorInfos, casts: rCastInfos)
            rDirectorInfos = localized.directors
            rCastInfos = localized.casts
            PersonProfileStore.upsertFromCredits(directors: rDirectorInfos, casts: rCastInfos)
        }
        let rDirectorsJSON = Movie.encodePersonList(rDirectorInfos.map(\.name))
        let rCastsJSON = Movie.encodePersonList(rCastInfos.map(\.name))

        try await dbQueue.write { db in
            let movie: Movie
            if var existingMovie = try Movie.fetchOne(db, key: resultId) {
                if !existingMovie.isLocked {
                    existingMovie.title = rTitle
                    existingMovie.releaseDate = rDate
                    existingMovie.overview = rOverview
                    existingMovie.posterPath = rPoster
                    existingMovie.voteAverage = rVoteAverage
                    if let rDirectorsJSON { existingMovie.directors = rDirectorsJSON }
                    if let rCastsJSON { existingMovie.casts = rCastsJSON }
                    try existingMovie.update(db)
                } else {
                    // 导演/主演为强制刮削字段，始终更新；其余字段保留用户手填内容。
                    if let rDirectorsJSON { existingMovie.directors = rDirectorsJSON }
                    if let rCastsJSON { existingMovie.casts = rCastsJSON }
                    if existingMovie.directors != nil || existingMovie.casts != nil {
                        try existingMovie.update(db)
                    }
                }
                movie = existingMovie
            } else {
                movie = Movie(id: resultId, title: rTitle, releaseDate: rDate, overview: rOverview, posterPath: rPoster, voteAverage: rVoteAverage, isLocked: false, directors: rDirectorsJSON, casts: rCastsJSON)
                try movie.insert(db)
            }
            if let fakeId = oldFakeMovieId, fakeId < 0 {
                let groupedFiles = try VideoFile
                    .filter(Column("movieId") == fakeId)
                    .fetchAll(db)
                for var groupedFile in groupedFiles {
                    groupedFile.mediaType = "movie"
                    groupedFile.movieId = movie.id
                    if groupedFile.mediaKind != ShortDrama.kindValue { groupedFile.mediaKind = rKind }
                    try groupedFile.update(db)
                }
                if var douban = try DoubanMetadata.fetchOne(db, key: fakeId),
                   let realMovieId = movie.id {
                    _ = try DoubanMetadata.deleteOne(db, key: fakeId)
                    douban.movieId = realMovieId
                    try douban.save(db)
                }
                if let realMovieId = movie.id, fakeId != realMovieId {
                    // 只改主键，别先删后插：占位行马上要被删掉，
                    // 外键级联会在删与插之间把整行带走。
                    try? ShortDramaMetadata.rekey(db, from: fakeId, to: realMovieId)
                }
            } else if var fileToUpdate = try VideoFile.fetchOne(db, key: rFileId) {
                fileToUpdate.mediaType = "movie"
                fileToUpdate.movieId = movie.id
                if fileToUpdate.mediaKind != ShortDrama.kindValue { fileToUpdate.mediaKind = rKind }
                try fileToUpdate.update(db)
            }
            if let fakeId = oldFakeMovieId, fakeId < 0 { _ = try Movie.deleteOne(db, key: fakeId) }
        }

        await MainActor.run {
            var userInfo: [String: Any] = [
                LibraryUpdateUserInfoKey.metadataScrapeCompleted: true,
                LibraryUpdateUserInfoKey.preferredVideoFileId: file.id,
                LibraryUpdateUserInfoKey.updatedMovieId: resultId
            ]
            if let oldFakeMovieId {
                userInfo[LibraryUpdateUserInfoKey.replacedMovieId] = oldFakeMovieId
            }
            NotificationCenter.default.post(name: .libraryUpdated, object: nil, userInfo: userInfo)
        }

        let exportSource = try? await dbQueue.read { db in
            try MediaSource.fetchOne(db, key: file.sourceId)
        }
        let exportMovie = try? await dbQueue.read { db -> Movie? in
            try Movie.fetchOne(db, key: resultId)
        }
        if UserDefaults.standard.bool(forKey: "enableLocalMetadataExport"),
           let source = exportSource,
           source.protocolKind == .local {
            let videoURL = URL(fileURLWithPath: MediaSourceProtocol.local.normalizedBaseURL(source.baseUrl))
                .appendingPathComponent(file.relativePath)
            let sidecar = LocalSidecarMetadata(
                title: rTitle,
                date: rDate,
                overview: rOverview,
                posterPath: rPoster,
                thumbnailPath: nil,
                voteAverage: rVoteAverage,
                tmdbId: tmdbResult.id,
                seasonNumber: nil,
                episodeNumber: nil,
                directors: exportMovie?.directorList ?? [],
                casts: exportMovie?.castList ?? []
            )
            if isTVResult(tmdbResult) {
                await LocalMetadataSidecarStore.shared.exportTVShow(metadata: sidecar, videoURL: videoURL)
            } else {
                await LocalMetadataSidecarStore.shared.exportMovie(metadata: sidecar, videoURL: videoURL)
            }
        }
    }
    
    private func extractTitlesAndYear(from file: VideoFile) -> (chineseTitle: String?, parentChineseTitle: String?, foreignTitle: String?, fullCleanTitle: String?, year: String?) {
        return MediaNameParser.combinedSearchMetadata(relativePath: file.relativePath, fileName: file.fileName)
    }

    private func isYearPlausibleMatch(
        result: TMDBResult,
        targetYear: String?,
        preferredMediaType: String?,
        preferredSeason: Int?,
        tolerance: Int
    ) -> Bool {
        if preferredMediaType?.lowercased() == "tv" || preferredSeason != nil {
            // 剧集文件名里的年份常是资源年份，不应强约束拦截。
            return true
        }
        guard let targetYear, let target = Int(targetYear) else { return true }
        let candidateYearString = String((result.releaseDate ?? result.firstAirDate ?? "").prefix(4))
        guard let candidate = Int(candidateYearString) else { return true }
        return abs(candidate - target) <= tolerance
    }

    private func buildForeignQueryCandidates(from title: String) -> [String] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var candidates: [String] = [trimmed]
        let normalized = trimmed
            .replacingOccurrences(of: "ＡＫＡ", with: "AKA")
            .replacingOccurrences(of: #"\bA\.?K\.?A\.?\b"#, with: "AKA", options: .regularExpression)
            .replacingOccurrences(of: "aka", with: "AKA")
        if normalized.contains("AKA") {
            let parts = normalized.components(separatedBy: "AKA").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            candidates.append(contentsOf: parts)
        }
        var seen = Set<String>()
        return candidates.filter {
            let key = $0.lowercased()
            guard !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }

    // MARK: - 短剧刮削
    //
    // 一个目录一次来源查询：豆瓣搜索一条请求就给齐标题、评分、竖版海报、别名和单集时长；
    // 豆瓣没命中再退 TMDB；都没有就按本地目录入库，不标「刮削失败」。
    // 在线库对国产短剧本来就是残缺覆盖，先让片子能看能搜比标红待补有用。

    /// 已入库文件里已知的时长（播过才会有），按目录归组喂给短剧判定。
    private func shortDramaKnownDurations() async throws -> [String: [Double]] {
        try await dbQueue.read { db in
            var grouped: [String: [Double]] = [:]
            let rows = try Row.fetchAll(db, sql: "SELECT relativePath, duration FROM videoFile WHERE duration > 0")
            for row in rows {
                let path: String = row["relativePath"]
                let duration: Double = row["duration"]
                let key = ShortDramaClassifier.directoryKey(relativePath: path)
                guard !key.isEmpty else { continue }
                grouped[key, default: []].append(duration)
            }
            return grouped
        }
    }

    nonisolated private func shortDramaAwarePlaceholderOverview(for group: PendingScannedMediaGroup) -> String {
        if group.mediaKind == ShortDrama.kindValue {
            return "已识别为短剧（\(group.items.count) 集），正在补充元数据…"
        }
        return group.shouldAttemptAutomaticScrape ? "正在排队等待刮削..." : "未能自动识别影视名称，可手动重新匹配。"
    }

/// 老库重分类的产出：合并了多少目录，以及多少目录只补了类型标签。
struct ShortDramaReclassification {
    var mergedDirectories = 0
    var taggedDirectories = 0
    /// 旁表行丢过（占位行换真实 id 时被级联删掉）后补齐的条数。
    var backfilledMetadataRows = 0
    /// 旧库补上 movie / tv 形态的文件数，首页类型筛选靠它有数据。
    var stampedEntries = 0
}

/// 重分类要读的旧库行：一个文件一行，按目录归组后喂给判定。
private struct ShortDramaLegacyRow {
    let fileID: String
    let relativePath: String
    let fileName: String
    let fileSize: Int64
    let duration: Double
    let movieId: Int64
}

    /// 老库重分类。短剧支持之前入库的目录，每个分集各占一条影片记录，
    /// 这里把它们并成一条并补上短剧形态，交给随后的刮削按整部处理。
    /// 用户手工整理过的目录（有海报、有评分、绑过豆瓣、打过 NeoDB 标记、锁过）一律不动，
    /// 免得把人家理好的库冲掉。
    @discardableResult
    func reclassifyExistingShortDramaEntries(sourceID: Int64?) async throws -> ShortDramaReclassification {
        var result = ShortDramaReclassification()
        guard ShortDrama.isEnabled() else { return result }
        let sourceClause = sourceID == nil ? "" : " AND sourceId = ?"
        let sourceArguments = sourceID.map { StatementArguments([$0]) } ?? StatementArguments()
        let rows: [ShortDramaLegacyRow] = try await dbQueue.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id, relativePath, fileName, fileSize, duration, movieId
                    FROM videoFile
                    WHERE mediaKind IS NULL AND movieId IS NOT NULL\(sourceClause)
                    """,
                arguments: sourceArguments
            ).map { row in
                ShortDramaLegacyRow(
                    fileID: row["id"],
                    relativePath: row["relativePath"],
                    fileName: row["fileName"],
                    fileSize: row["fileSize"],
                    duration: row["duration"],
                    movieId: row["movieId"]
                )
            }
        }
        let relevantRows = rows

        var filesByDirectory: [String: [ShortDramaLegacyRow]] = [:]
        for row in relevantRows {
            let key = ShortDramaClassifier.directoryKey(relativePath: row.relativePath)
            guard !key.isEmpty else { continue }
            filesByDirectory[key, default: []].append(row)
        }
        let candidates = filesByDirectory.filter { $0.value.count >= 10 }

        let sensitivity = ShortDramaSensitivity.current()
        let knownDurations = try await shortDramaKnownDurations()
        // 形状像短剧、只是体量证据不足被闸门拦下的目录，留给灵敏度去救，
        // 这一轮不贴电影/剧集标签（贴死了就救不回来了）
        var gateBlockedDirectories: Set<String> = []
        for (directoryPath, directoryRows) in candidates.prefix(200) {
            let movieIDs = Set(directoryRows.map(\.movieId))
            let durations = knownDurations[directoryPath] ?? []
            let fileNames = directoryRows.map(\.fileName)
            let fileSizes = directoryRows.map(\.fileSize)
            let verdict = ShortDramaClassifier.evaluate(
                directoryPath: directoryPath,
                fileNames: fileNames,
                fileSizes: fileSizes,
                durations: durations,
                sensitivity: sensitivity
            )
            guard verdict.isShortDrama else {
                if verdict.blockedByContentGate { gateBlockedDirectories.insert(directoryPath) }
                continue
            }

            // 整个目录本来就归成一条记录（走剧集分组刮好的多季短剧就在这一类，
            // 标题海报简介都在），这类只补 mediaKind，让它进「只看短剧」，
            // 不合并也不覆盖，免得把已经刮好的东西冲掉。
            if movieIDs.count == 1,
               ShortDramaClassifier.shouldTagExistingDirectory(verdict),
               try await tagExistingShortDramaDirectory(directoryRows) {
                result.taggedDirectories += 1
                continue
            }

            let hasValuableMetadata = try await shortDramaDirectoryHasValuableMetadata(movieIDs)
            guard ShortDramaClassifier.shouldMergeExistingDirectory(
                verdict,
                hasValuableMetadata: hasValuableMetadata
            ) else { continue }

            let merged = try await dbQueue.write { db -> Bool in
                let targetID = movieIDs.min()!
                guard let target = try Movie.fetchOne(db, key: targetID) else { return false }
                let directoryName = directoryPath.split(separator: "/").last.map(String.init) ?? directoryPath
                var updated = target
                updated.title = sanitizedFallbackTitle(directoryName, fallback: target.title)
                updated.overview = "已识别为短剧（\(directoryRows.count) 集），等待补充元数据…"
                updated.isLocked = false
                try updated.update(db)

                for row in directoryRows {
                    guard var file = try VideoFile.fetchOne(db, key: row.fileID) else { continue }
                    file.movieId = targetID
                    file.mediaKind = ShortDrama.kindValue
                    try file.update(db)
                }
                for staleID in movieIDs where staleID != targetID {
                    // 文件都已改指到合并后的条目，剩下的空行才删得掉
                    guard try Int.fetchOne(
                        db,
                        sql: "SELECT COUNT(*) FROM videoFile WHERE movieId = ?",
                        arguments: [staleID]
                    ) == 0 else { continue }
                    _ = try Movie.deleteOne(db, key: staleID)
                }
                try ShortDramaMetadata.save(
                    db: db,
                    movieId: targetID,
                    source: "local",
                    episodeCount: directoryRows.count
                )
                return true
            }
            if merged { result.mergedDirectories += 1 }
        }
        // 文件已经标了短剧、旁表却没有记录的（占位行换真实 id 时被级联删过），一并补齐
        result.backfilledMetadataRows = try await dbQueue.write { db in
            try ShortDramaMetadata.backfillMissingRows(db: db)
        }
        result.stampedEntries = await backfillLegacyMediaKind(rows: relevantRows, skippedDirectories: gateBlockedDirectories)
        return result
    }

    /// 旧库形态补齐：`mediaKind` 还空着的条目按现有证据（文件名里的集号、片名里的季号）
    /// 标成 movie / tv，首页「只看电影 / 只看剧集」才有数据。
    /// 被体量闸门拦下的短剧候选目录跳过，别把形态贴死。
    private func backfillLegacyMediaKind(
        rows: [ShortDramaLegacyRow],
        skippedDirectories: Set<String>
    ) async -> Int {
        var grouped: [Int64: [ShortDramaLegacyRow]] = [:]
        for row in rows {
            guard !skippedDirectories.contains(ShortDramaClassifier.directoryKey(relativePath: row.relativePath)) else {
                continue
            }
            grouped[row.movieId, default: []].append(row)
        }
        // 写事务的闭包是并发执行的，捕获可变量在 Swift 6 里是错误，定成常量再交出去
        let byEntry = grouped
        guard !byEntry.isEmpty else { return 0 }
        // 这只是给旧库补形态的收尾工作，事务本身出问题不该把整轮同步带崩
        return (try? await dbQueue.write { db in
            var updated = 0
            for (movieID, entryRows) in byEntry.prefix(4000) {
                let title = try? String.fetchOne(db, sql: "SELECT title FROM movie WHERE id = ?", arguments: [movieID])
                let kind = MediaKindResolver.resolve(
                    fileNames: entryRows.map(\.fileName),
                    title: title ?? "")
                for row in entryRows {
                    guard var file = try? VideoFile.fetchOne(db, key: row.fileID), file.mediaKind == nil else { continue }
                    file.mediaKind = kind
                    try? file.update(db)
                    updated += 1
                }
            }
            return updated
        }) ?? 0
    }

    /// 只给已有条目补 mediaKind。旁表记录在缺的时候补一条 local 的，
    /// 已经带来源（douban / tmdb）的一律不覆盖。
    @discardableResult
    private func tagExistingShortDramaDirectory(_ rows: [ShortDramaLegacyRow]) async throws -> Bool {
        guard let targetID = rows.map(\.movieId).min() else { return false }
        return try await dbQueue.write { db in
            var changed = false
            for row in rows {
                guard var file = try VideoFile.fetchOne(db, key: row.fileID) else { continue }
                guard file.mediaKind != ShortDrama.kindValue else { continue }
                file.mediaKind = ShortDrama.kindValue
                try file.update(db)
                changed = true
            }
            guard changed else { return false }
            try ShortDramaMetadata.backfillMissing(db: db, movieId: targetID, episodeCount: rows.count)
            return true
        }
    }

    /// 这些影片记录上有没有值得保留的东西。
    private func shortDramaDirectoryHasValuableMetadata(_ movieIDs: Set<Int64>) async throws -> Bool {
        guard !movieIDs.isEmpty else { return false }
        return try await dbQueue.read { db in
            let ids = Array(movieIDs)
            let arguments = StatementArguments(ids.map { $0 as (any DatabaseValueConvertible)? })
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            var sql = """
                SELECT COUNT(*) FROM movie
                WHERE id IN (\(placeholders))
                  AND (posterPath IS NOT NULL OR voteAverage IS NOT NULL OR isLocked = 1
                       OR EXISTS (SELECT 1 FROM doubanMetadata WHERE movieId = movie.id)
            """
            if MediaMarkStore.tableExists(db) {
                sql += " OR EXISTS (SELECT 1 FROM mediaMark WHERE localId = movie.id)"
            }
            sql += ")"
            return (try Int.fetchOne(db, sql: sql, arguments: arguments)) ?? 0 > 0
        }
    }

    private func scrapeShortDramaEntry(
        for file: VideoFile,
        doubanBudget: inout Int,
        tvCache: inout [String: TMDBResult]
    ) async throws {
        guard let fakeMovieID = file.movieId else { return }
        let directoryKey = ShortDramaClassifier.directoryKey(relativePath: file.relativePath)
        let query = ShortDramaClassifier.searchKeyword(directoryPath: directoryKey)
        guard !query.isEmpty else { return }
        let episodeCount = try await shortDramaFileCount(movieID: fakeMovieID)
        let extraction = extractTitlesAndYear(from: file)
        let wantedSeason = ShortDramaClassifier.seasonNumber(inPath: directoryKey)
        // 红果只补字段、不决定条目身份，所以先拿到手，等来源链跑完再往最终那条上写
        let hongguoHit = await hongguoHit(forQuery: query, season: wantedSeason)

        if doubanBudget > 0 {
            doubanBudget -= 1
            do {
                let hits = try await DoubanService.shared.searchSubjects(query: query)
                let ranked = DoubanService.rankedShortDramaHits(hits, query: query)
                if let best = ranked.first(where: { hit in
                    let score = hit.matchScore(query: query, season: wantedSeason)
                    return score >= 55 || (score >= 40 && hit.looksLikeShortDrama)
                }) {
                    if try await applyDoubanShortDramaHit(
                        best,
                        fakeMovieID: fakeMovieID,
                        episodeCount: max(episodeCount, 1)
                    ) {
                        print("   ✅ [短剧] 豆瓣命中：\(best.title)（\(best.id)）")
                        try await applyHongguoEnrichment(hongguoHit, movieID: ShortDramaClassifier.doubanLocalID(subjectID: best.id))
                        await MainActor.run {
                            NotificationCenter.default.post(name: .libraryUpdated, object: nil)
                        }
                        return
                    }
                } else {
                    print("   ⚠️ [短剧] 豆瓣无同名条目：[\(query)]")
                }
            } catch {
                print("   ⚠️ [短剧] 豆瓣查询失败，改试 TMDB：\(error.localizedDescription)")
            }
        } else {
            print("   ⏳ [短剧] 本轮豆瓣配额已用完，[\(query)] 留到下次扫描")
        }

        if let result = try await TMDBService.shared.multiSearch(
            query: query,
            year: extraction.year,
            preferredMediaType: "tv"
        ), isYearPlausibleMatch(
            result: result,
            targetYear: extraction.year,
            preferredMediaType: "tv",
            preferredSeason: 1,
            tolerance: 1
        ) {
            // 集数校验：本地一百集、TMDB 条目只有十二集，那是认错了片，宁可不认
            let remoteEpisodes = await TMDBService.shared.tvSeasonEpisodeCount(tvId: result.id, season: 1)
            if remoteEpisodes == nil || remoteEpisodes! >= max(5, episodeCount / 3) {
                print("   ✅ [短剧] TMDB 命中：\(result.displayTitle)")
                try await handleSuccessfulScrape(result, for: file, tvCache: &tvCache)
                try await rekeyShortDramaMetadata(from: fakeMovieID, to: Int64(result.id))
                try await applyHongguoEnrichment(hongguoHit, movieID: Int64(result.id))
                return
            }
            print("   ⚠️ [短剧] TMDB 条目集数对不上（\(remoteEpisodes ?? 0) 集 / 本地 \(episodeCount) 集）：\(result.displayTitle)")
        }

        try await finalizeShortDramaLocal(file: file, episodeCount: episodeCount, reason: "未匹配到在线条目")
        try await applyHongguoEnrichment(hongguoHit, movieID: fakeMovieID)
    }

    /// 红果查一次。它是单一平台的库，认不上是常态，认上了集数和简介就是真的。
    private func hongguoHit(forQuery query: String, season wantedSeason: Int?) async -> HongguoHit? {
        guard ShortDrama.hongguoEnabled() else { return nil }
        do {
            let hits = try await HongguoService.shared.search(query: query)
            guard let best = HongguoService.rankedHits(hits, query: query, season: wantedSeason).first else {
                print("   ⚠️ [短剧] 红果无同名条目：[\(query)]")
                return nil
            }
            // 季号对不上会被罚到 20 分以下：认错季不如不补
            guard best.matchScore(query: query, season: wantedSeason) >= 20 else { return nil }
            return best
        } catch {
            print("   ⚠️ [短剧] 红果查询失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 红果字段落到最终那条条目上：简介与海报只补空位，旁表按缺什么补什么。
    private func applyHongguoEnrichment(_ hit: HongguoHit?, movieID: Int64) async throws {
        guard let hit else { return }
        if let cover = hit.coverURL { PosterManager.shared.downloadPoster(posterPath: cover) }
        try await dbQueue.write { db in
            try ShortDramaMetadata.enrich(
                db: db,
                movieId: movieID,
                source: "hongguo",
                externalId: hit.seriesID,
                platform: "红果",
                episodeCount: hit.episodeCount,
                tags: hit.categories,
                posterOrientation: "portrait"
            )
            // 这是自动补充，锁定的条目不动内容，出处与集数已经落在旁表了
            guard var movie = try Movie.fetchOne(db, key: movieID), !movie.isLocked else { return }
            var dirty = false
            let overview = movie.overview ?? ""
            let isPlaceholderOverview = overview.isEmpty
                || overview.hasPrefix("已识别为短剧")
                || overview.hasPrefix("已按本地目录入库")
                || overview.hasPrefix("正在排队")
                || overview.hasPrefix("短剧 · 共")
            if isPlaceholderOverview, let intro = hit.intro, !intro.isEmpty {
                movie.overview = intro + (hit.episodeCount.map { " · 共 \($0) 集" } ?? "")
                dirty = true
            }
            if (movie.posterPath?.isEmpty ?? true), let cover = hit.coverURL {
                movie.posterPath = cover
                dirty = true
            }
            if dirty { try movie.update(db) }
        }
    }

    private func shortDramaFileCount(movieID: Int64) async throws -> Int {
        try await dbQueue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM videoFile WHERE movieId = ?", arguments: [movieID]) ?? 0
        }
    }

    /// 豆瓣条目落库：占位行改性成正条目。豆瓣 subject id 与 TMDB id 同号段，
    /// 主键走 doubanLocalID 的独立偏移，详情页与重新匹配都靠它认出处。
    private func applyDoubanShortDramaHit(
        _ hit: DoubanSearchHit,
        fakeMovieID: Int64,
        episodeCount: Int
    ) async throws -> Bool {
        guard fakeMovieID < 0 else { return false }
        let newID = ShortDramaClassifier.doubanLocalID(subjectID: hit.id)
        let overview = "短剧 · 共 \(episodeCount) 集"
            + (hit.rating.map { String(format: " · 豆瓣 %.1f 分", $0) } ?? "")
        if let poster = hit.coverURL { PosterManager.shared.downloadPoster(posterPath: poster) }

        try await dbQueue.write { db in
            if var target = try Movie.fetchOne(db, key: newID) {
                if !target.isLocked {
                    target.title = hit.title
                    target.releaseDate = hit.year.map(String.init)
                    target.overview = overview
                    target.posterPath = hit.coverURL ?? target.posterPath
                    target.voteAverage = hit.rating ?? target.voteAverage
                    try target.update(db)
                }
            } else if var placeholder = try Movie.fetchOne(db, key: fakeMovieID) {
                placeholder.id = newID
                placeholder.title = hit.title
                placeholder.releaseDate = hit.year.map(String.init)
                placeholder.overview = overview
                placeholder.posterPath = hit.coverURL
                placeholder.voteAverage = hit.rating
                placeholder.isLocked = false
                try placeholder.insert(db)
            } else {
                return
            }

            for var grouped in try VideoFile.filter(Column("movieId") == fakeMovieID).fetchAll(db) {
                grouped.movieId = newID
                // 已经认过源就别再算未匹配，否则每次扫描都要重花一次豆瓣配额
                grouped.mediaType = "movie"
                grouped.mediaKind = ShortDrama.kindValue
                try grouped.update(db)
            }

            try ShortDramaMetadata.save(
                db: db,
                movieId: newID,
                source: "douban",
                externalId: String(hit.id),
                episodeCount: episodeCount,
                tags: hit.genres,
                posterOrientation: "portrait",
                lastError: hit.episodeMinutes == nil ? nil : "豆瓣标注单集 \(hit.episodeMinutes!) 分钟"
            )
            if var douban = try DoubanMetadata.fetchOne(db, key: fakeMovieID) {
                _ = try DoubanMetadata.deleteOne(db, key: fakeMovieID)
                douban.movieId = newID
                try douban.save(db)
            }
            // 占位行最后才删：videoFile.movieId 是 ON DELETE SET NULL，
            // 早删一步就会把整个目录的文件全削成没有条目的孤儿行，
            // 扫描收尾的「删掉没人引用的条目」再顺带把刚插进来的正条目也带走。
            _ = try Movie.deleteOne(db, key: fakeMovieID)
        }
        return true
    }

    private func rekeyShortDramaMetadata(from oldID: Int64, to newID: Int64) async throws {
        guard oldID != newID else { return }
        try await dbQueue.write { db in
            try ShortDramaMetadata.rekey(db, from: oldID, to: newID)
        }
    }

    /// 来源链走完仍没命中：按目录名入库、算已匹配，留手动重新匹配的口子。
    private func finalizeShortDramaLocal(
        file: VideoFile,
        episodeCount: Int,
        reason: String
    ) async throws {
        guard let movieID = file.movieId else { return }
        try await dbQueue.write { db in
            for var grouped in try VideoFile.filter(Column("movieId") == movieID).fetchAll(db) {
                grouped.mediaType = "movie"
                grouped.mediaKind = ShortDrama.kindValue
                try grouped.update(db)
            }
            if var movie = try Movie.fetchOne(db, key: movieID) {
                movie.overview = "已按本地目录入库（\(episodeCount) 集），\(reason)，可手动重新匹配。"
                movie.isLocked = true
                try movie.update(db)
            }
            try ShortDramaMetadata.save(
                db: db,
                movieId: movieID,
                source: "local",
                episodeCount: episodeCount,
                lastError: reason
            )
        }
    }

    private func handleSuccessfulScrape(
        _ tmdbResult: TMDBResult,
        for file: VideoFile,
        tvCache: inout [String: TMDBResult]
    ) async throws {
        try await saveScrapingResult(tmdbResult, for: file)
        // 认上了就销账，别留着旧坏账
        ScrapeFailureTracker.shared.clear(.scrape(file.id))
        guard shouldAutoReuseTVResult(tmdbResult, for: file),
              let key = tvAutoReuseKey(for: file) else { return }
        tvCache[key] = tmdbResult
    }

    private func tvAutoReuseKey(for file: VideoFile) -> String? {
        guard MediaNameParser.isLikelyTVEpisodePath(file.relativePath) || MediaNameParser.isLikelyTVEpisodePath(file.fileName) else { return nil }
        let extracted = extractTitlesAndYear(from: file)
        let parent = extracted.chineseTitle
            ?? extracted.parentChineseTitle
            ?? extracted.foreignTitle
            ?? (file.relativePath as NSString).deletingLastPathComponent
        guard !parent.isEmpty else { return nil }
        return "\(file.sourceId)#\(parent.lowercased())"
    }

    private func shouldAutoReuseTVResult(_ result: TMDBResult, for file: VideoFile) -> Bool {
        guard MediaNameParser.isLikelyTVEpisodePath(file.relativePath) || MediaNameParser.isLikelyTVEpisodePath(file.fileName) else { return false }
        if let mediaType = result.mediaType?.lowercased() {
            if mediaType == "tv" { return true }
            if mediaType == "movie" { return false }
        }
        if let firstAirDate = result.firstAirDate, !firstAirDate.isEmpty {
            return true
        }
        let release = result.releaseDate ?? ""
        return release.isEmpty
    }
    
    private func isTVResult(_ result: TMDBResult) -> Bool {
        if let mediaType = result.mediaType?.lowercased(), mediaType == "tv" { return true }
        if let firstAir = result.firstAirDate, !firstAir.isEmpty { return true }
        return false
    }
}

enum MediaSourceScanErrorCategory: String, Codable {
    case auth
    case network
    case server
    case config
    case database
    case unknown

    var displayName: String {
        switch self {
        case .auth: return "认证错误"
        case .network: return "网络错误"
        case .server: return "服务器错误"
        case .config: return "配置错误"
        case .database: return "数据库错误"
        case .unknown: return "未知错误"
        }
    }
}

struct MediaSourceScanDiagnostic: Codable {
    let sourceName: String
    let protocolType: String
    let endpoint: String
    let category: MediaSourceScanErrorCategory
    let statusCode: Int?
    let urlErrorCode: Int?
    let retryAttempts: Int
    let timestamp: Date
    let message: String
}

struct MediaSourceScanResult {
    let sourceId: Int64?
    let sourceName: String
    let protocolType: String
    let scannedCount: Int
    let insertedCount: Int
    let removedCount: Int
    let errorCategory: MediaSourceScanErrorCategory?
    let userMessage: String
    let diagnostic: MediaSourceScanDiagnostic?
    fileprivate let deferredUnidentifiedGroups: [PendingScannedMediaGroup]

    var isSuccess: Bool { errorCategory == nil }

    init(
        sourceId: Int64?,
        sourceName: String,
        protocolType: String,
        scannedCount: Int,
        insertedCount: Int,
        removedCount: Int,
        errorCategory: MediaSourceScanErrorCategory?,
        userMessage: String,
        diagnostic: MediaSourceScanDiagnostic?
    ) {
        self.init(
            sourceId: sourceId,
            sourceName: sourceName,
            protocolType: protocolType,
            scannedCount: scannedCount,
            insertedCount: insertedCount,
            removedCount: removedCount,
            errorCategory: errorCategory,
            userMessage: userMessage,
            diagnostic: diagnostic,
            deferredUnidentifiedGroups: []
        )
    }

    fileprivate init(
        sourceId: Int64?,
        sourceName: String,
        protocolType: String,
        scannedCount: Int,
        insertedCount: Int,
        removedCount: Int,
        errorCategory: MediaSourceScanErrorCategory?,
        userMessage: String,
        diagnostic: MediaSourceScanDiagnostic?,
        deferredUnidentifiedGroups: [PendingScannedMediaGroup]
    ) {
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.protocolType = protocolType
        self.scannedCount = scannedCount
        self.insertedCount = insertedCount
        self.removedCount = removedCount
        self.errorCategory = errorCategory
        self.userMessage = userMessage
        self.diagnostic = diagnostic
        self.deferredUnidentifiedGroups = deferredUnidentifiedGroups
    }
}

enum MediaSourceScanDiagnosticsFormatter {
    static func diagnosticsReport(results: [MediaSourceScanResult]) -> String {
        let failures = results.filter { !$0.isSuccess && $0.diagnostic != nil }
        guard !failures.isEmpty else { return "" }

        let header = "OmniPlay 扫描诊断 (\(ISO8601DateFormatter().string(from: Date())))"
        let blocks = failures.compactMap { result -> String? in
            guard let diagnostic = result.diagnostic else { return nil }
            let status = diagnostic.statusCode.map(String.init) ?? "-"
            let urlError = diagnostic.urlErrorCode.map(String.init) ?? "-"
            return """
            [源] \(diagnostic.sourceName)
            协议=\(diagnostic.protocolType)
            分类=\(diagnostic.category.rawValue)
            端点=\(diagnostic.endpoint)
            HTTP状态=\(status)
            URLError=\(urlError)
            重试次数=\(diagnostic.retryAttempts)
            时间=\(ISO8601DateFormatter().string(from: diagnostic.timestamp))
            消息=\(diagnostic.message)
            """
        }
        return ([header] + blocks).joined(separator: "\n\n")
    }

    /// 扫描「成功」但一个视频文件都没有时的可读报告：缺了这一步，界面只会把状态条
    /// 闪一下就结束，用户完全看不出扫描其实已经跑完了。
    ///
    /// 左上角横幅收起时只放得下一行人话，完整报告留给展开状态和复制，所以这里再给一个
    /// 只由用户可读原因拼成的摘要。
    static func emptyScanReport(sources: [MediaSource]) -> String {
        let header = "扫描完成，但没有发现任何视频文件。"
        let blocks = sources.map { source in
            "[源] " + source.name + "\n协议=" + source.protocolType +
                "\n端点=" + sanitizedEndpoint(from: source)
        }
        let hint = "请确认该地址指向真正存放视频的文件夹（不是 WebDAV 服务根目录），并且该账号有权限列出这个目录。"
        return ([header] + blocks + [hint]).joined(separator: "\n\n")
    }

    /// 失败源的一行结论：逐条列出「“源名”连接失败：……」，超过两条就收个尾，
    /// 剩下的引导用户展开横幅看完整诊断。
    static func userFacingSummary(results: [MediaSourceScanResult]) -> String {
        let messages = results
            .filter { !$0.isSuccess }
            .map { $0.userMessage.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard messages.count > 2 else { return messages.joined(separator: "\n") }
        return messages.prefix(2).joined(separator: "\n")
            + "\n另有 \(messages.count - 2) 个媒体源失败，展开查看完整诊断。"
    }

    static func sanitizedEndpoint(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        // 本地/SMB 路径只是拿来看的：老数据里的转义（%E7%94%B5%E5%BD%B1）还原成中文
        if trimmed.hasPrefix("/") { return trimmed.removingPercentEncoding ?? trimmed }
        guard var components = URLComponents(string: trimmed) else { return trimmed }
        components.user = nil
        components.password = nil
        return components.string ?? trimmed
    }

    static func sanitizedEndpoint(from source: MediaSource) -> String {
        sanitizedEndpoint(from: source.normalizedBaseURL())
    }
}

private struct ScannedMediaFile {
    let relativePath: String
    let fileName: String
    let fileSize: Int64

    nonisolated init(relativePath: String, fileName: String, fileSize: Int64 = 0) {
        self.relativePath = relativePath
        self.fileName = fileName
        self.fileSize = fileSize
    }
}

private struct LocalSidecarImport {
    let metadata: LocalSidecarMetadata?
    let episodeMetadata: LocalSidecarMetadata?
}

private struct PendingScannedMediaItem {
    let file: ScannedMediaFile
    let sidecar: LocalSidecarImport?
}

private struct PendingScannedMediaGroup {
    let fakeMovieId: Int64
    let displayTitle: String
    var importedMetadata: LocalSidecarMetadata?
    let shouldAttemptAutomaticScrape: Bool
    var items: [PendingScannedMediaItem]
    /// 短剧条目写 shortDrama，其余为 nil（形态仍由 mediaType 表达）。
    var mediaKind: String? = nil
}

enum WebDAVScannerRuntimeOverrides {
    static var protocolClasses: [AnyClass]? = nil
}

enum WebDAVPreflightErrorCategory: String {
    case auth
    case network
    case server
    case config
    case unknown
}

struct WebDAVPreflightResult {
    let isReachable: Bool
    let category: WebDAVPreflightErrorCategory?
    let message: String
    let httpStatusCode: Int?
    let urlErrorCode: Int?
    let sanitizedEndpoint: String
}

enum WebDAVPreflightDiagnosticsFormatter {
    static func diagnosticsReport(result: WebDAVPreflightResult, sourceName: String) -> String {
        guard result.isReachable == false else { return "" }
        let header = "OmniPlay WebDAV 预检诊断 (\(ISO8601DateFormatter().string(from: Date())))"
        let category = result.category?.rawValue ?? "unknown"
        let status = result.httpStatusCode.map(String.init) ?? "-"
        let urlError = result.urlErrorCode.map(String.init) ?? "-"
        return """
\(header)

[源] \(sourceName)
协议=webdav
分类=\(category)
端点=\(result.sanitizedEndpoint)
HTTP状态=\(status)
URLError=\(urlError)
消息=\(result.message)
"""
    }
}

struct WebDAVPreflightChecker {
    func check(baseURL rawBaseURL: String, username: String, password: String) async -> WebDAVPreflightResult {
        let normalized = MediaSourceProtocol.webdav.normalizedBaseURL(rawBaseURL)
        guard MediaSourceProtocol.webdav.isValidBaseURL(normalized), let url = URL(string: normalized) else {
            return WebDAVPreflightResult(
                isReachable: false,
                category: .config,
                message: "WebDAV 地址无效，请输入 http(s):// 开头且包含主机名的地址。",
                httpStatusCode: nil,
                urlErrorCode: nil,
                sanitizedEndpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: normalized)
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.timeoutInterval = 12
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.httpBody = """
<?xml version="1.0" encoding="utf-8" ?>
<d:propfind xmlns:d="DAV:">
  <d:prop>
    <d:resourcetype/>
  </d:prop>
</d:propfind>
""".data(using: .utf8)

        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty {
            let raw = "\(trimmedUser):\(password)"
            let encoded = Data(raw.utf8).base64EncodedString()
            request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [:]
        if let protocolClasses = WebDAVScannerRuntimeOverrides.protocolClasses {
            config.protocolClasses = protocolClasses
        }
        let session = URLSession(configuration: config, delegate: LocalNetworkTrustSessionDelegate.shared, delegateQueue: nil)

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return WebDAVPreflightResult(
                    isReachable: false,
                    category: .unknown,
                    message: "连接测试失败：未收到有效响应。",
                    httpStatusCode: nil,
                    urlErrorCode: nil,
                    sanitizedEndpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: normalized)
                )
            }

            let code = http.statusCode
            if code == 401 || code == 403 {
                return WebDAVPreflightResult(
                    isReachable: false,
                    category: .auth,
                    message: "连接测试失败：认证失败（HTTP \(code)），请检查账号密码。",
                    httpStatusCode: code,
                    urlErrorCode: nil,
                    sanitizedEndpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: normalized)
                )
            }
            if (500...599).contains(code) {
                return WebDAVPreflightResult(
                    isReachable: false,
                    category: .server,
                    message: "连接测试失败：服务端异常（HTTP \(code)）。",
                    httpStatusCode: code,
                    urlErrorCode: nil,
                    sanitizedEndpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: normalized)
                )
            }
            if (200...299).contains(code) || code == 207 {
                return WebDAVPreflightResult(
                    isReachable: true,
                    category: nil,
                    message: "连接测试成功。",
                    httpStatusCode: code,
                    urlErrorCode: nil,
                    sanitizedEndpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: normalized)
                )
            }
            return WebDAVPreflightResult(
                isReachable: false,
                category: .config,
                message: "连接测试失败：返回 HTTP \(code)，请检查地址路径与 WebDAV 服务状态。",
                httpStatusCode: code,
                urlErrorCode: nil,
                sanitizedEndpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: normalized)
            )
        } catch let error as URLError {
            return WebDAVPreflightResult(
                isReachable: false,
                category: .network,
                message: "连接测试失败：网络错误（\(error.code.rawValue)）\(error.localizedDescription)",
                httpStatusCode: nil,
                urlErrorCode: error.code.rawValue,
                sanitizedEndpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: normalized)
            )
        } catch {
            return WebDAVPreflightResult(
                isReachable: false,
                category: .unknown,
                message: "连接测试失败：\(error.localizedDescription)",
                httpStatusCode: nil,
                urlErrorCode: nil,
                sanitizedEndpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: normalized)
            )
        }
    }
}

struct WebDAVDirectoryItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let displayName: String
    let protocolKind: MediaSourceProtocol
    let authConfig: String?

    init(
        id: String? = nil,
        url: URL,
        displayName: String,
        protocolKind: MediaSourceProtocol = .webdav,
        authConfig: String? = nil
    ) {
        self.url = url
        self.displayName = displayName
        self.protocolKind = protocolKind
        self.authConfig = authConfig
        self.id = id ?? "\(protocolKind.rawValue):\(url.absoluteString)"
    }
}

enum WebDAVDirectoryBrowserError: LocalizedError {
    case invalidBaseURL(String)
    case requestFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "WebDAV 地址无效，请输入 http(s):// 开头且包含主机名的地址。"
        case .requestFailed(let message):
            return message
        }
    }
}

struct WebDAVDirectoryBrowser {
    private struct AuthCredential {
        let username: String
        let password: String
    }

    private struct DAVItem {
        let url: URL
        let displayName: String?
        let isDirectory: Bool
    }

    private final class PROPFINDParser: NSObject, XMLParserDelegate {
        struct Entry {
            var href: String = ""
            var displayName: String?
            var isDirectory = false
        }

        private(set) var entries: [Entry] = []
        private var currentEntry: Entry?
        private var textBuffer = ""

        private func localName(_ raw: String) -> String {
            if let idx = raw.lastIndex(of: ":") {
                return String(raw[raw.index(after: idx)...]).lowercased()
            }
            return raw.lowercased()
        }

        func parse(data: Data) throws -> [Entry] {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.shouldProcessNamespaces = true
            parser.shouldReportNamespacePrefixes = true
            parser.shouldResolveExternalEntities = false
            guard parser.parse() else {
                let reason = parser.parserError?.localizedDescription ?? "未知 XML 解析错误"
                throw WebDAVDirectoryBrowserError.requestFailed("WebDAV 响应解析失败：\(reason)")
            }
            return entries
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
            let name = localName(qName ?? elementName)
            textBuffer = ""

            if name == "response" {
                currentEntry = Entry()
            } else if name == "collection" {
                currentEntry?.isDirectory = true
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            textBuffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let name = localName(qName ?? elementName)
            let text = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

            if name == "href", !text.isEmpty {
                currentEntry?.href = text
            } else if name == "displayname", !text.isEmpty {
                currentEntry?.displayName = text
            } else if name == "response" {
                if let entry = currentEntry, !entry.href.isEmpty {
                    entries.append(entry)
                }
                currentEntry = nil
            }

            textBuffer = ""
        }
    }

    func listDirectories(at rawURL: String, username: String, password: String) async throws -> [WebDAVDirectoryItem] {
        let normalized = MediaSourceProtocol.webdav.normalizedBaseURL(rawURL)
        guard MediaSourceProtocol.webdav.isValidBaseURL(normalized), let url = URL(string: normalized) else {
            throw WebDAVDirectoryBrowserError.invalidBaseURL(rawURL)
        }
        guard let directoryURL = sanitizedURL(from: url) else {
            throw WebDAVDirectoryBrowserError.invalidBaseURL(rawURL)
        }

        let credential = resolveCredential(username: username, password: password, fallbackURL: url)
        let items = try await listItems(at: directoryURL, credential: credential)
        var seen: Set<String> = []

        return items
            .filter(\.isDirectory)
            .compactMap { item -> WebDAVDirectoryItem? in
                let key = MediaSourceProtocol.webdav.normalizedBaseURL(item.url.absoluteString)
                guard !seen.contains(key) else { return nil }
                seen.insert(key)
                return WebDAVDirectoryItem(
                    url: item.url,
                    displayName: displayName(for: item.url, fallback: item.displayName)
                )
            }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private func listItems(at directoryURL: URL, credential: AuthCredential?) async throws -> [DAVItem] {
        var request = URLRequest(url: directoryURL)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15
        request.httpBody = """
<?xml version="1.0" encoding="utf-8" ?>
<d:propfind xmlns:d="DAV:">
  <d:prop>
    <d:displayname/>
    <d:resourcetype/>
  </d:prop>
</d:propfind>
""".data(using: .utf8)

        if let credential {
            let raw = "\(credential.username):\(credential.password)"
            let encoded = Data(raw.utf8).base64EncodedString()
            request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [:]
        if let protocolClasses = WebDAVScannerRuntimeOverrides.protocolClasses {
            config.protocolClasses = protocolClasses
        }
        let session = URLSession(configuration: config, delegate: LocalNetworkTrustSessionDelegate.shared, delegateQueue: nil)

        do {
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet].contains(error.code) {
                // A tunnel may need a moment to establish its first connection.
                try await Task.sleep(nanoseconds: 250_000_000)
                (data, response) = try await session.data(for: request)
            }
            guard let http = response as? HTTPURLResponse else {
                throw WebDAVDirectoryBrowserError.requestFailed("WebDAV 请求失败：未收到有效响应。")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw WebDAVDirectoryBrowserError.requestFailed("WebDAV 认证失败：HTTP \(http.statusCode)，请检查账号密码。")
            }
            guard (200...299).contains(http.statusCode) || http.statusCode == 207 else {
                throw WebDAVDirectoryBrowserError.requestFailed("WebDAV 请求失败：HTTP \(http.statusCode)，请检查地址路径与服务状态。")
            }

            let parser = PROPFINDParser()
            let entries = try parser.parse(data: data)
            let currentPath = normalizePath(directoryURL.path)
            let resolutionBaseURL = directoryURLForRelativeResolution(directoryURL)

            return entries.compactMap { entry in
                guard let resolved = resolveHref(entry.href, baseURL: resolutionBaseURL),
                      isSameEndpoint(resolved, directoryURL) else {
                    return nil
                }
                let path = normalizePath(resolved.path)
                guard path != currentPath else { return nil }
                return DAVItem(url: resolved, displayName: entry.displayName, isDirectory: entry.isDirectory)
            }
        } catch let error as WebDAVDirectoryBrowserError {
            throw error
        } catch let error as URLError {
            throw WebDAVDirectoryBrowserError.requestFailed("WebDAV 网络错误（\(error.code.rawValue)）：\(error.localizedDescription)")
        } catch {
            throw WebDAVDirectoryBrowserError.requestFailed("WebDAV 请求异常：\(error.localizedDescription)")
        }
    }

    private func resolveCredential(username: String, password: String, fallbackURL: URL) -> AuthCredential? {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty {
            return AuthCredential(username: trimmedUser, password: password)
        }
        if let user = fallbackURL.user, !user.isEmpty {
            return AuthCredential(username: user, password: fallbackURL.password ?? "")
        }
        return nil
    }

    private func sanitizedURL(from url: URL) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.user = nil
        components?.password = nil
        return components?.url
    }

    private func resolveHref(_ href: String, baseURL: URL) -> URL? {
        if let absolute = URL(string: href), absolute.scheme != nil {
            return sanitizedURL(from: absolute)
        }
        if let relative = URL(string: href, relativeTo: baseURL)?.absoluteURL {
            return sanitizedURL(from: relative)
        }
        if let decoded = href.removingPercentEncoding,
           let relative = URL(string: decoded, relativeTo: baseURL)?.absoluteURL {
            return sanitizedURL(from: relative)
        }
        return nil
    }

    private func directoryURLForRelativeResolution(_ url: URL) -> URL {
        guard !url.absoluteString.hasSuffix("/") else { return url }
        return URL(string: url.absoluteString + "/") ?? url
    }

    private func isSameEndpoint(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
        && lhs.host?.lowercased() == rhs.host?.lowercased()
        && lhs.port == rhs.port
    }

    private func normalizePath(_ value: String) -> String {
        if value.isEmpty { return "/" }
        var path = value
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private func displayName(for url: URL, fallback: String?) -> String {
        if let fallback = fallback?.removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallback.isEmpty {
            return fallback
        }

        let trimmedPath = normalizePath(url.path)
        let last = (trimmedPath as NSString).lastPathComponent
        if !last.isEmpty, last != "/" {
            return last.removingPercentEncoding ?? last
        }
        return url.host ?? "未命名文件夹"
    }
}

enum MediaServerLibraryBrowserError: LocalizedError {
    case invalidConfiguration(String)
    case httpFailed(statusCode: Int, message: String)
    case networkFailed(String)
    case requestFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message),
             .httpFailed(_, let message),
             .networkFailed(let message),
             .requestFailed(let message):
            return message
        }
    }

    var allowsWholeLibraryFallback: Bool {
        if case .httpFailed(let statusCode, _) = self {
            return statusCode == 404
        }
        return false
    }
}

private struct EmbyCompatibleResolvedAuth {
    let token: String
    let userId: String
}

private struct EmbyCompatibleUser {
    let id: String
    let name: String
}

struct MediaServerLibraryBrowser {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 45
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: LocalNetworkTrustSessionDelegate.shared, delegateQueue: nil)
    }

    func listLibraries(
        protocolKind: MediaSourceProtocol,
        baseURL: String,
        token: String,
        userId: String
    ) async throws -> [WebDAVDirectoryItem] {
        let normalizedURL = protocolKind.normalizedBaseURL(baseURL)
        guard protocolKind == .plex || protocolKind == .emby || protocolKind == .jellyfin,
              protocolKind.isValidBaseURL(normalizedURL) else {
            throw MediaServerLibraryBrowserError.invalidConfiguration("媒体服务器地址无效，请输入 http(s):// 开头且包含主机名的地址。")
        }

        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw MediaServerLibraryBrowserError.invalidConfiguration("\(protocolLabel(protocolKind)) 需要密码、访问令牌或 API Key 才能读取媒体库。")
        }

        switch protocolKind {
        case .plex:
            return try await listPlexLibraries(baseURL: normalizedURL, token: trimmedToken, userId: userId)
        case .emby, .jellyfin:
            return try await listEmbyCompatibleLibraries(protocolKind: protocolKind, baseURL: normalizedURL, token: trimmedToken, userId: userId)
        default:
            return []
        }
    }

    private func listPlexLibraries(baseURL: String, token: String, userId: String) async throws -> [WebDAVDirectoryItem] {
        let request = try makeRequest(protocolKind: .plex, baseURL: baseURL, relativePath: "library/sections", token: token)
        let data = try await fetchData(request)
        guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]) else {
            throw MediaServerLibraryBrowserError.requestFailed("Plex 媒体库响应解析失败。")
        }

        let directories = (try? document.nodes(forXPath: "//*[local-name()='Directory']")) ?? []
        let items = directories.compactMap { node -> WebDAVDirectoryItem? in
            guard let element = node as? XMLElement,
                  let key = element.attribute(forName: "key")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !key.isEmpty else { return nil }

            let title = element.attribute(forName: "title")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? element.attribute(forName: "name")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "Plex 媒体库"
            let type = element.attribute(forName: "type")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return makeItem(
                protocolKind: .plex,
                baseURL: baseURL,
                token: token,
                userId: userId,
                libraryId: key,
                libraryName: title,
                libraryType: type
            )
        }
        return items.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private func listEmbyCompatibleLibraries(
        protocolKind: MediaSourceProtocol,
        baseURL: String,
        token: String,
        userId: String
    ) async throws -> [WebDAVDirectoryItem] {
        let userInput = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAuth = try await resolveEmbyCompatibleAuth(
            protocolKind: protocolKind,
            baseURL: baseURL,
            credential: token,
            userInput: userInput
        )
        let resolvedUserId = resolvedAuth.userId
        let resolvedToken = resolvedAuth.token
        if !resolvedUserId.isEmpty {
            let userPath = resolvedUserId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? resolvedUserId
            let url = try makeURL(protocolKind: protocolKind, baseURL: baseURL, relativePath: "Users/\(userPath)/Views", token: resolvedToken)
            do {
                let data = try await fetchData(url)
                let items = try parseEmbyLibraryItems(
                    data: data,
                    protocolKind: protocolKind,
                    baseURL: baseURL,
                    token: resolvedToken,
                    userId: resolvedUserId,
                    expectsItemsObject: true
                )
                if !items.isEmpty { return items }
            } catch {
                if !userInput.isEmpty, resolvedUserId == userInput, !looksLikeEmbyCompatibleUserId(userInput) {
                    throw MediaServerLibraryBrowserError.invalidConfiguration("无法解析 \(protocolLabel(protocolKind)) 用户“\(userInput)”。请留空用户字段，或填写用户 ID/GUID。")
                }
                throw error
            }
        }

        let url = try makeURL(protocolKind: protocolKind, baseURL: baseURL, relativePath: "Library/VirtualFolders", token: resolvedToken)
        do {
            let data = try await fetchData(url)
            let items = try parseEmbyLibraryItems(
                data: data,
                protocolKind: protocolKind,
                baseURL: baseURL,
                token: resolvedToken,
                userId: resolvedUserId,
                expectsItemsObject: false
            )
            if !items.isEmpty { return items }
        } catch let error as MediaServerLibraryBrowserError {
            guard resolvedUserId.isEmpty, error.allowsWholeLibraryFallback else { throw error }
        } catch {
            throw error
        }

        return [makeItem(
            protocolKind: protocolKind,
            baseURL: baseURL,
            token: resolvedToken,
            userId: resolvedUserId,
            libraryId: nil,
            libraryName: "全部媒体库",
            libraryType: nil
        )]
    }

    private func resolveEmbyCompatibleAuth(
        protocolKind: MediaSourceProtocol,
        baseURL: String,
        credential: String,
        userInput: String
    ) async throws -> EmbyCompatibleResolvedAuth {
        let trimmedCredential = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        var tokenAuthError: MediaServerLibraryBrowserError?
        if trimmed.isEmpty {
            do {
                let currentUser = try await fetchCurrentEmbyCompatibleUser(protocolKind: protocolKind, baseURL: baseURL, token: trimmedCredential)
                return EmbyCompatibleResolvedAuth(token: trimmedCredential, userId: currentUser?.id ?? "")
            } catch let error as MediaServerLibraryBrowserError {
                tokenAuthError = error
            }
            if let tokenAuthError, case .networkFailed = tokenAuthError {
                throw tokenAuthError
            }
            return EmbyCompatibleResolvedAuth(token: trimmedCredential, userId: "")
        }

        do {
            if let currentUser = try await fetchCurrentEmbyCompatibleUser(protocolKind: protocolKind, baseURL: baseURL, token: trimmedCredential) {
                if currentUser.id.caseInsensitiveCompare(trimmed) == .orderedSame ||
                    currentUser.name.caseInsensitiveCompare(trimmed) == .orderedSame {
                    return EmbyCompatibleResolvedAuth(token: trimmedCredential, userId: currentUser.id)
                }
            }
        } catch let error as MediaServerLibraryBrowserError {
            tokenAuthError = error
            if case .networkFailed = error {
                throw error
            }
        }

        if looksLikeEmbyCompatibleUserId(trimmed) {
            return EmbyCompatibleResolvedAuth(token: trimmedCredential, userId: trimmed)
        }

        do {
            if let matched = try await fetchEmbyCompatibleUsers(protocolKind: protocolKind, baseURL: baseURL, token: trimmedCredential)
                .first(where: { user in
                    user.id.caseInsensitiveCompare(trimmed) == .orderedSame ||
                    user.name.caseInsensitiveCompare(trimmed) == .orderedSame
                }) {
                return EmbyCompatibleResolvedAuth(token: trimmedCredential, userId: matched.id)
            }
        } catch let error as MediaServerLibraryBrowserError {
            tokenAuthError = error
            if case .networkFailed = error {
                throw error
            }
        }

        do {
            return try await authenticateEmbyCompatibleUser(
                protocolKind: protocolKind,
                baseURL: baseURL,
                username: trimmed,
                password: trimmedCredential
            )
        } catch let error as MediaServerLibraryBrowserError {
            if case .networkFailed = error {
                throw error
            }
            if tokenAuthError != nil {
                throw MediaServerLibraryBrowserError.invalidConfiguration("\(protocolLabel(protocolKind)) 认证失败：请检查用户名，以及下方填写的是密码、访问令牌或 API Key。")
            }
            throw error
        }
    }

    private func fetchCurrentEmbyCompatibleUser(protocolKind: MediaSourceProtocol, baseURL: String, token: String) async throws -> EmbyCompatibleUser? {
        let url = try makeURL(protocolKind: protocolKind, baseURL: baseURL, relativePath: "Users/Me", token: token)
        let data = try await fetchData(url)
        guard let dictionary = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        guard let id = (dictionary["Id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else { return nil }
        let name = (dictionary["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return EmbyCompatibleUser(id: id, name: name)
    }

    private func fetchEmbyCompatibleUsers(
        protocolKind: MediaSourceProtocol,
        baseURL: String,
        token: String
    ) async throws -> [EmbyCompatibleUser] {
        let url = try makeURL(protocolKind: protocolKind, baseURL: baseURL, relativePath: "Users", token: token)
        let data = try await fetchData(url)
        guard let dictionaries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return dictionaries.compactMap { dictionary in
            guard let id = (dictionary["Id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty else { return nil }
            let name = (dictionary["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return EmbyCompatibleUser(id: id, name: name)
        }
    }

    private func authenticateEmbyCompatibleUser(
        protocolKind: MediaSourceProtocol,
        baseURL: String,
        username: String,
        password: String
    ) async throws -> EmbyCompatibleResolvedAuth {
        let url = try makeURL(protocolKind: protocolKind, baseURL: baseURL, relativePath: "Users/AuthenticateByName", token: nil)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(embyAuthorizationHeader(protocolKind: protocolKind), forHTTPHeaderField: "X-Emby-Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])

        let data = try await fetchData(request)
        guard let dictionary = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = (dictionary["AccessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !accessToken.isEmpty else {
            throw MediaServerLibraryBrowserError.requestFailed("\(protocolLabel(protocolKind)) 登录响应缺少访问令牌。")
        }
        let user = dictionary["User"] as? [String: Any]
        let userId = (user?["Id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (dictionary["UserId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        return EmbyCompatibleResolvedAuth(token: accessToken, userId: userId)
    }

    private func embyAuthorizationHeader(protocolKind: MediaSourceProtocol) -> String {
        let label = protocolLabel(protocolKind)
        return #"MediaBrowser Client="OmniPlay", Device="OmniPlay", DeviceId="omniplay-mac", Version="1.0""#
            .replacingOccurrences(of: "OmniPlay", with: label, options: [], range: nil)
    }

    private func looksLikeEmbyCompatibleUserId(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF-")
        return trimmed.count >= 16 && trimmed.rangeOfCharacter(from: allowed.inverted) == nil
    }

    private func parseEmbyLibraryItems(
        data: Data,
        protocolKind: MediaSourceProtocol,
        baseURL: String,
        token: String,
        userId: String,
        expectsItemsObject: Bool
    ) throws -> [WebDAVDirectoryItem] {
        let object = try JSONSerialization.jsonObject(with: data)
        let dictionaries: [[String: Any]]
        if expectsItemsObject {
            dictionaries = (object as? [String: Any])?["Items"] as? [[String: Any]] ?? []
        } else if let array = object as? [[String: Any]] {
            dictionaries = array
        } else {
            dictionaries = (object as? [String: Any])?["Items"] as? [[String: Any]] ?? []
        }

        var seen: Set<String> = []
        let items = dictionaries.compactMap { dictionary -> WebDAVDirectoryItem? in
            let id = (dictionary["Id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? (dictionary["ItemId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let id, !id.isEmpty, !seen.contains(id) else { return nil }
            seen.insert(id)

            let name = (dictionary["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "\(protocolLabel(protocolKind)) 媒体库"
            let type = (dictionary["CollectionType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return makeItem(
                protocolKind: protocolKind,
                baseURL: baseURL,
                token: token,
                userId: userId,
                libraryId: id,
                libraryName: name,
                libraryType: type
            )
        }
        return items.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private func makeItem(
        protocolKind: MediaSourceProtocol,
        baseURL: String,
        token: String,
        userId: String,
        libraryId: String?,
        libraryName: String,
        libraryType: String?
    ) -> WebDAVDirectoryItem {
        let normalizedURL = protocolKind.normalizedBaseURL(baseURL)
        let url = URL(string: normalizedURL) ?? URL(string: normalizedURL + "/")!
        let trimmedName = libraryName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty ? "\(protocolLabel(protocolKind)) 媒体库" : trimmedName
        let authConfig = MediaServerAuthConfig.encode(
            token: token,
            userId: userId,
            libraryId: libraryId,
            libraryName: displayName,
            libraryType: libraryType
        )
        let key = libraryId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "\(protocolKind.rawValue):\(normalizedURL):\(key?.isEmpty == false ? key! : "all")"
        return WebDAVDirectoryItem(
            id: id,
            url: url,
            displayName: displayName,
            protocolKind: protocolKind,
            authConfig: authConfig
        )
    }

    private func makeURL(protocolKind: MediaSourceProtocol, baseURL: String, relativePath: String, token: String?) throws -> URL {
        let normalized = protocolKind.normalizedBaseURL(baseURL)
        guard let base = URL(string: normalized + "/") else {
            throw MediaServerLibraryBrowserError.invalidConfiguration("媒体服务器地址无效。")
        }

        let composed = URL(string: relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")), relativeTo: base)?.absoluteURL
        guard var components = composed.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else {
            throw MediaServerLibraryBrowserError.invalidConfiguration("媒体服务器地址无效。")
        }

        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let tokenName = protocolKind == .plex ? "X-Plex-Token" : "api_key"
            var queryItems = components.queryItems ?? []
            queryItems.append(URLQueryItem(name: tokenName, value: token.trimmingCharacters(in: .whitespacesAndNewlines)))
            components.queryItems = queryItems
        }

        guard let url = components.url else {
            throw MediaServerLibraryBrowserError.invalidConfiguration("媒体服务器地址无效。")
        }
        return url
    }

    private func makeRequest(protocolKind: MediaSourceProtocol, baseURL: String, relativePath: String, token: String?) throws -> URLRequest {
        let url = try makeURL(
            protocolKind: protocolKind,
            baseURL: baseURL,
            relativePath: relativePath,
            token: protocolKind == .plex ? nil : token
        )
        var request = URLRequest(url: url)
        if protocolKind == .plex {
            request.setValue("application/xml", forHTTPHeaderField: "Accept")
            applyPlexHeaders(to: &request, token: token)
        }
        return request
    }

    private func applyPlexHeaders(to request: inout URLRequest, token: String?) {
        request.setValue("OmniPlay", forHTTPHeaderField: "X-Plex-Product")
        request.setValue("1.0", forHTTPHeaderField: "X-Plex-Version")
        request.setValue("omniplay-mac", forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.setValue("OmniPlay", forHTTPHeaderField: "X-Plex-Device-Name")
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue(token.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "X-Plex-Token")
        }
    }

    private func fetchData(_ url: URL) async throws -> Data {
        try await fetchData(URLRequest(url: url))
    }

    private func fetchData(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw MediaServerLibraryBrowserError.requestFailed("媒体服务器请求失败：未收到有效响应。")
            }
            guard (200...299).contains(http.statusCode) else {
                let authHint = http.statusCode == 401 || http.statusCode == 403 ? " 请检查用户名、密码、访问令牌或 API Key。" : ""
                throw MediaServerLibraryBrowserError.httpFailed(statusCode: http.statusCode, message: "媒体服务器请求失败：HTTP \(http.statusCode)。\(authHint)")
            }
            return data
        } catch let error as MediaServerLibraryBrowserError {
            throw error
        } catch let error as URLError {
            throw MediaServerLibraryBrowserError.networkFailed("媒体服务器网络错误（\(error.code.rawValue)）：\(error.localizedDescription)。请确认服务器地址和端口可访问；如果 Jellyfin 在本机，请使用 http://127.0.0.1:8096。")
        } catch {
            throw MediaServerLibraryBrowserError.requestFailed("媒体服务器请求异常：\(error.localizedDescription)")
        }
    }

    private func protocolLabel(_ value: MediaSourceProtocol) -> String {
        switch value {
        case .plex: return "Plex"
        case .emby: return "Emby"
        case .jellyfin: return "Jellyfin"
        default: return "媒体服务器"
        }
    }
}

private protocol MediaSourceScanner {
    func scanFiles(in source: MediaSource) async throws -> [ScannedMediaFile]
    var sourceDescription: String { get }
}

private enum MediaSourceScanError: LocalizedError {
    case unsupportedProtocol(String)
    case invalidBaseURL(String)
    case accessDenied(String)
    case directoryMissing(String)
    case requestFailed(String)
    case credentialUnavailable(String)
    case databaseWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedProtocol(let value):
            return "不支持的媒体源协议：\(value)"
        case .invalidBaseURL(let value):
            return "媒体源地址无效：\(value)"
        case .accessDenied(let value):
            return "系统拒绝访问该路径：\(value)"
        case .directoryMissing(let value):
            return "目录不存在或已取消挂载：\(value)。SMB 源请先在媒体源里点「检测」重新挂载，也可以在访达侧边栏连接该共享。"
        case .requestFailed(let value):
            return value
        case .credentialUnavailable(let value):
            return value
        case .databaseWriteFailed(let value):
            return value
        }
    }
}

private struct LocalFilesystemScanner: MediaSourceScanner {
    let sourceDescription: String

    init(source: MediaSource) {
        sourceDescription = source.baseUrl
    }

    func scanFiles(in source: MediaSource) async throws -> [ScannedMediaFile] {
        let normalized = MediaSourceProtocol.local.normalizedBaseURL(source.baseUrl)
        let rootURL = URL(fileURLWithPath: normalized)
        let rootPathPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

        return try await Task.detached(priority: .userInitiated) { () throws -> [ScannedMediaFile] in
            // 目录本身不存在时 enumerator 只会安静地返回 0 个文件，
            // 用户看到的就是「扫描完成，但没有发现任何视频文件」，完全猜不到是路径没了
            var rootIsDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &rootIsDirectory) else {
                throw MediaSourceScanError.directoryMissing(rootURL.path)
            }
            guard rootIsDirectory.boolValue else {
                throw MediaSourceScanError.invalidBaseURL(rootURL.path)
            }
            guard let enumerator = FileManager.default.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                throw MediaSourceScanError.accessDenied(rootURL.path)
            }

            let exts = ["mp4", "mkv", "mov", "avi", "rmvb", "flv", "webm", "m2ts", "ts", "iso", "m4v", "wmv"]
            let includeBluRayExtras = UserDefaults.standard.bool(forKey: "playBluRayExtras")
            var bdmvGroups: [String: [(url: URL, size: Int64)]] = [:]
            var normalFiles: [(url: URL, size: Int64)] = []

            while let fileURL = enumerator.nextObject() as? URL {
                if Task.isCancelled { return [] }
                if (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { continue }

                if exts.contains(fileURL.pathExtension.lowercased()) {
                    let comps = fileURL.pathComponents
                    if let idx = comps.firstIndex(where: { $0.caseInsensitiveCompare("BDMV") == .orderedSame }) {
                        guard comps.indices.contains(idx + 1),
                              comps[idx + 1].caseInsensitiveCompare("STREAM") == .orderedSame else {
                            continue
                        }
                        let size = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                        let parent = comps[0..<idx].joined(separator: "/")
                        bdmvGroups[parent, default: []].append((url: fileURL, size: size))
                    } else {
                        let size = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                        normalFiles.append((url: fileURL, size: size))
                    }
                }
            }

            var resolved = normalFiles
            for (_, files) in bdmvGroups {
                let candidates = files.map {
                    MediaNameParser.BluRayStreamCandidate(
                        fileName: $0.url.lastPathComponent,
                        fileSize: $0.size,
                        duration: 0
                    )
                }
                let selectedIndexes = MediaNameParser.selectedBluRayStreamIndices(
                    from: candidates,
                    includeExtras: includeBluRayExtras
                )
                resolved.append(contentsOf: selectedIndexes.map { files[$0] })
            }

            return resolved.map { item in
                let relativePath = item.url.path.replacingOccurrences(of: rootPathPrefix, with: "")
                return ScannedMediaFile(relativePath: relativePath, fileName: item.url.lastPathComponent, fileSize: item.size)
            }
        }.value
    }
}

private struct WebDAVScanner: MediaSourceScanner {
    let sourceDescription: String
    private let session: URLSession

    init(source: MediaSource) {
        sourceDescription = source.baseUrl
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        // 禁用系统代理/PAC 解析，避免局域网 WebDAV 扫描被代理噪声干扰。
        configuration.connectionProxyDictionary = [:]
        if let protocolClasses = WebDAVScannerRuntimeOverrides.protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        session = URLSession(configuration: configuration, delegate: LocalNetworkTrustSessionDelegate.shared, delegateQueue: nil)
    }

    private struct AuthCredential {
        let username: String
        let password: String
    }

    private struct DAVItem {
        let url: URL
        let isDirectory: Bool
        let contentLength: Int64
    }

    private struct DirectoryListing {
        let items: [DAVItem]
        /// 跟随重定向之后真正响应该目录的地址。
        let effectiveURL: URL
    }

    private struct PendingDirectory {
        let url: URL
        /// 该目录相对挂载根目录的路径前缀；根目录为空串，子目录形如 "电影/Season 1/"。
        let relativePrefix: String
    }

    private final class PROPFINDParser: NSObject, XMLParserDelegate {
        struct Entry {
            var href: String = ""
            var isDirectory = false
            var contentLength: Int64 = 0
        }

        private(set) var entries: [Entry] = []
        private var currentEntry: Entry?
        private var currentElement: String = ""
        private var textBuffer: String = ""

        private func localName(_ raw: String) -> String {
            if let idx = raw.lastIndex(of: ":") {
                return String(raw[raw.index(after: idx)...]).lowercased()
            }
            return raw.lowercased()
        }

        func parse(data: Data) throws -> [Entry] {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.shouldProcessNamespaces = true
            parser.shouldReportNamespacePrefixes = true
            parser.shouldResolveExternalEntities = false
            guard parser.parse() else {
                let reason = parser.parserError?.localizedDescription ?? "未知 XML 解析错误"
                throw MediaSourceScanError.requestFailed("WebDAV 响应解析失败：\(reason)")
            }
            return entries
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
            let name = localName(qName ?? elementName)
            currentElement = name
            textBuffer = ""

            if name == "response" {
                currentEntry = Entry()
            } else if name == "collection" {
                currentEntry?.isDirectory = true
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            textBuffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let name = localName(qName ?? elementName)
            let text = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

            if name == "href", !text.isEmpty {
                currentEntry?.href = text
            } else if name == "getcontentlength", let size = Int64(text) {
                currentEntry?.contentLength = size
            } else if name == "response" {
                if let entry = currentEntry, !entry.href.isEmpty {
                    entries.append(entry)
                }
                currentEntry = nil
            }

            currentElement = ""
            textBuffer = ""
        }
    }

    func scanFiles(in source: MediaSource) async throws -> [ScannedMediaFile] {
        let normalized = MediaSourceProtocol.webdav.normalizedBaseURL(source.baseUrl)
        guard let rawBaseURL = URL(string: normalized) else {
            throw MediaSourceScanError.invalidBaseURL(source.baseUrl)
        }

        var baseComponents = URLComponents(url: rawBaseURL, resolvingAgainstBaseURL: false)
        baseComponents?.user = nil
        baseComponents?.password = nil
        guard let baseURL = baseComponents?.url else {
            throw MediaSourceScanError.invalidBaseURL(source.baseUrl)
        }

        let credential = try await resolveCredential(from: source.authConfig, fallbackURL: rawBaseURL)
        let extSet: Set<String> = ["mp4", "mkv", "mov", "avi", "rmvb", "flv", "webm", "m2ts", "ts", "iso", "m4v", "wmv"]

        var pendingDirectories: [PendingDirectory] = [PendingDirectory(url: baseURL, relativePrefix: "")]
        var visitedDirectories: Set<String> = []
        var normalFiles: [ScannedMediaFile] = []
        var bdmvGroups: [String: [(file: ScannedMediaFile, size: Int64)]] = [:]
        let includeBluRayExtras = UserDefaults.standard.bool(forKey: "playBluRayExtras")

        while let directory = pendingDirectories.first {
            if Task.isCancelled { return [] }
            pendingDirectories.removeFirst()

            let normalizedDirKey = normalizePath(directory.url.path)
            if visitedDirectories.contains(normalizedDirKey) { continue }
            visitedDirectories.insert(normalizedDirKey)

            let listing = try await listDirectory(at: directory.url, credential: credential)
            // 服务器常会把 /电影 规范化成 /电影/，或在跳转后落到别名路径。相对路径必须以
            // 「真正响应这次 PROPFIND 的目录」为锚点推导，否则整棵子树都会被丢掉，
            // 扫描结果显示成「成功，但 0 个文件」。
            let anchorPath = normalizePath(listing.effectiveURL.path)
            for entry in listing.items {
                if Task.isCancelled { return [] }
                guard let childPath = relativeChildPath(of: entry.url, under: anchorPath) else { continue }
                let relativePath = directory.relativePrefix + childPath
                if containsHiddenPathComponent(relativePath) { continue }

                if entry.isDirectory {
                    pendingDirectories.append(PendingDirectory(url: entry.url, relativePrefix: "\(relativePath)/"))
                    continue
                }

                let fileName = (relativePath as NSString).lastPathComponent
                guard !fileName.isEmpty else { continue }
                let ext = (fileName as NSString).pathExtension.lowercased()
                guard extSet.contains(ext) else { continue }

                let file = ScannedMediaFile(relativePath: relativePath, fileName: fileName, fileSize: max(0, entry.contentLength))
                let components = relativePath.components(separatedBy: "/")
                if let bdmvIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("BDMV") == .orderedSame }) {
                    guard components.indices.contains(bdmvIndex + 1),
                          components[bdmvIndex + 1].caseInsensitiveCompare("STREAM") == .orderedSame,
                          bdmvIndex > 0 else {
                        continue
                    }
                    let parent = components[0..<bdmvIndex].joined(separator: "/")
                    bdmvGroups[parent, default: []].append((file: file, size: max(0, entry.contentLength)))
                } else {
                    normalFiles.append(file)
                }
            }
        }

        var resolved = normalFiles
        for (_, files) in bdmvGroups {
            let candidates = files.map {
                MediaNameParser.BluRayStreamCandidate(
                    fileName: $0.file.fileName,
                    fileSize: $0.size,
                    duration: 0
                )
            }
            let selectedIndexes = MediaNameParser.selectedBluRayStreamIndices(
                from: candidates,
                includeExtras: includeBluRayExtras
            )
            resolved.append(contentsOf: selectedIndexes.map { files[$0].file })
        }

        return resolved
    }

    private func resolveCredential(from authConfig: String?, fallbackURL: URL) async throws -> AuthCredential? {
        if let id = WebDAVCredentialStore.shared.credentialID(from: authConfig) {
            if let stored = await WebDAVCredentialStore.shared.loadCredentialAsync(id: id) {
                return AuthCredential(username: stored.username, password: stored.password)
            }
            // 钥匙串读不出来时不要再发匿名请求：服务器只会回 401，界面把它翻译成
            // 「密码不对」，用户会一直去改一个本来正确的密码。
            if let user = fallbackURL.user, !user.isEmpty {
                return AuthCredential(username: user, password: fallbackURL.password ?? "")
            }
            throw MediaSourceScanError.credentialUnavailable(
                "WebDAV 登录信息读取失败：钥匙串里没有这条凭据，或系统拒绝访问。请在「媒体源」里重新登录一次。"
            )
        }

        if let legacy = WebDAVCredentialStore.shared.decodeLegacyCredential(from: authConfig) {
            return AuthCredential(username: legacy.username, password: legacy.password)
        }

        if let user = fallbackURL.user, !user.isEmpty {
            return AuthCredential(username: user, password: fallbackURL.password ?? "")
        }
        return nil
    }

    private func listDirectory(at directoryURL: URL, credential: AuthCredential?) async throws -> DirectoryListing {
        var request = URLRequest(url: directoryURL)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        request.httpBody = """
<?xml version="1.0" encoding="utf-8" ?>
<d:propfind xmlns:d="DAV:">
  <d:prop>
    <d:resourcetype/>
    <d:getcontentlength/>
  </d:prop>
</d:propfind>
""".data(using: .utf8)

        if let credential {
            let raw = "\(credential.username):\(credential.password)"
            let encoded = Data(raw.utf8).base64EncodedString()
            request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        }

        let maxAttempts = 3
        var lastError: Error?
        for attempt in 1...maxAttempts {
            let start = Date()
            do {
                log("PROPFIND start attempt=\(attempt)/\(maxAttempts) url=\(directoryURL.absoluteString)")
                let (data, response) = try await session.data(for: request)
                let elapsedMS = Int(Date().timeIntervalSince(start) * 1000)
                guard let http = response as? HTTPURLResponse else {
                    throw MediaSourceScanError.requestFailed("WebDAV 请求失败：未收到有效响应。")
                }

                if http.statusCode == 401 || http.statusCode == 403 {
                    throw MediaSourceScanError.requestFailed("WebDAV 认证失败：HTTP \(http.statusCode) (\(directoryURL.absoluteString))")
                }
                if (500...599).contains(http.statusCode), attempt < maxAttempts {
                    log("PROPFIND retry status=\(http.statusCode) elapsed=\(elapsedMS)ms url=\(directoryURL.absoluteString)")
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)
                    continue
                }
                guard (200...299).contains(http.statusCode) || http.statusCode == 207 else {
                    throw MediaSourceScanError.requestFailed("WebDAV 请求失败：HTTP \(http.statusCode) (\(directoryURL.absoluteString))")
                }

                let parser = PROPFINDParser()
                let entries = try parser.parse(data: data)
                // href 必须相对「响应该次请求的资源」解析：跟随重定向或补斜杠之后，
                // 请求原本的地址已经不再是解析基准。
                let effectiveURL = http.url ?? directoryURL
                let resolutionBaseURL = directoryURLForRelativeResolution(effectiveURL)
                let anchorPath = normalizePath(effectiveURL.path)

                var items: [DAVItem] = []
                for entry in entries {
                    guard let resolved = resolveHref(entry.href, baseURL: resolutionBaseURL) else { continue }
                    if normalizePath(resolved.path) == anchorPath { continue }
                    items.append(DAVItem(url: resolved, isDirectory: entry.isDirectory, contentLength: entry.contentLength))
                }
                log("PROPFIND success status=\(http.statusCode) elapsed=\(elapsedMS)ms entries=\(entries.count) items=\(items.count) url=\(directoryURL.absoluteString)")
                return DirectoryListing(items: items, effectiveURL: effectiveURL)
            } catch let error as URLError {
                lastError = error
                let retryableCodes: Set<URLError.Code> = [
                    .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet
                ]
                let isRetryable = retryableCodes.contains(error.code)
                log("PROPFIND networkError code=\(error.code.rawValue) retryable=\(isRetryable) attempt=\(attempt) url=\(directoryURL.absoluteString)")
                if isRetryable, attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)
                    continue
                }
                throw MediaSourceScanError.requestFailed("WebDAV 网络错误(\(error.code.rawValue))：\(error.localizedDescription) (\(directoryURL.absoluteString))")
            } catch let scanError as MediaSourceScanError {
                lastError = scanError
                if attempt < maxAttempts,
                   case .requestFailed(let message) = scanError,
                   message.contains("HTTP 5") {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)
                    continue
                }
                throw scanError
            } catch {
                lastError = error
                log("PROPFIND unexpectedError attempt=\(attempt) url=\(directoryURL.absoluteString) error=\(error.localizedDescription)")
                if attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)
                    continue
                }
                throw MediaSourceScanError.requestFailed("WebDAV 请求异常：\(error.localizedDescription) (\(directoryURL.absoluteString))")
            }
        }

        throw MediaSourceScanError.requestFailed("WebDAV 请求失败：重试后仍未成功 (\(directoryURL.absoluteString))。最后错误：\(lastError?.localizedDescription ?? "未知错误")")
    }

    private func log(_ message: String) {
        print("[WebDAVScanner] \(message)")
    }

    private func resolveHref(_ href: String, baseURL: URL) -> URL? {
        if let absolute = URL(string: href), absolute.scheme != nil {
            return absolute
        }
        if let relative = URL(string: href, relativeTo: baseURL)?.absoluteURL {
            return relative
        }
        if let decoded = href.removingPercentEncoding,
           let relative = URL(string: decoded, relativeTo: baseURL)?.absoluteURL {
            return relative
        }
        return nil
    }

    private func normalizePath(_ value: String) -> String {
        if value.isEmpty { return "/" }
        var path = value
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private func directoryURLForRelativeResolution(_ url: URL) -> URL {
        guard !url.absoluteString.hasSuffix("/") else { return url }
        return URL(string: url.absoluteString + "/") ?? url
    }

    /// 条目相对「本次列出的目录」的路径；目录自身或跑到目录外的条目返回 nil。
    private func relativeChildPath(of url: URL, under anchorPath: String) -> String? {
        let path = normalizePath(url.path)
        guard !path.isEmpty, path != anchorPath else { return nil }
        let prefix = anchorPath.hasSuffix("/") ? anchorPath : "\(anchorPath)/"
        guard path.hasPrefix(prefix) else { return nil }
        var relative = String(path.dropFirst(prefix.count))
        while relative.hasSuffix("/") { relative.removeLast() }
        guard !relative.isEmpty else { return nil }
        return relative.removingPercentEncoding ?? relative
    }

    private func containsHiddenPathComponent(_ relativePath: String) -> Bool {
        let parts = relativePath.split(separator: "/")
        return parts.contains { $0.hasPrefix(".") }
    }
}

private struct MediaServerScanner: MediaSourceScanner {
    let sourceDescription: String
    private let session: URLSession

    init(source: MediaSource) {
        sourceDescription = source.baseUrl
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: LocalNetworkTrustSessionDelegate.shared, delegateQueue: nil)
    }

    func scanFiles(in source: MediaSource) async throws -> [ScannedMediaFile] {
        switch source.protocolKind {
        case .plex:
            return try await scanPlex(source)
        case .emby, .jellyfin:
            return try await scanEmbyCompatible(source)
        default:
            throw MediaSourceScanError.unsupportedProtocol(source.protocolType)
        }
    }

    private func scanPlex(_ source: MediaSource) async throws -> [ScannedMediaFile] {
        let auth = MediaServerAuthConfig.decode(source.authConfig)
        let sectionsRequest = try makeRequest(protocolKind: .plex, baseURL: source.baseUrl, relativePath: "library/sections", tokenName: "X-Plex-Token", token: auth?.token)
        let (sectionData, sectionResponse) = try await session.data(for: sectionsRequest)
        try validateHTTP(sectionResponse)
        guard let sectionDocument = try? XMLDocument(data: sectionData, options: [.nodeLoadExternalEntitiesNever]) else {
            throw MediaSourceScanError.requestFailed("Plex 响应解析失败。")
        }

        let directories = (try? sectionDocument.nodes(forXPath: "//*[local-name()='Directory']")) ?? []
        var results: [ScannedMediaFile] = []
        for directory in directories {
            guard let element = directory as? XMLElement,
                  let key = element.attribute(forName: "key")?.stringValue,
                  !key.isEmpty else { continue }
            if let libraryId = auth?.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !libraryId.isEmpty,
               key != libraryId {
                continue
            }
            let sectionType = element.attribute(forName: "type")?.stringValue?.lowercased()
            let itemType = sectionType == "show" ? "4" : "1"
            let sectionRequest = try makeRequest(protocolKind: .plex, baseURL: source.baseUrl, relativePath: "library/sections/\(key)/all?type=\(itemType)", tokenName: "X-Plex-Token", token: auth?.token)
            let (data, response) = try await session.data(for: sectionRequest)
            try validateHTTP(response)
            guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]) else { continue }
            let videos = (try? document.nodes(forXPath: "//*[local-name()='Video']")) ?? []
            for videoNode in videos {
                guard let video = videoNode as? XMLElement else { continue }
                let title = video.attribute(forName: "title")?.stringValue
                    ?? video.attribute(forName: "grandparentTitle")?.stringValue
                    ?? "Plex"
                let parts = (try? video.nodes(forXPath: ".//*[local-name()='Part']")) ?? []
                for partNode in parts {
                    guard let part = partNode as? XMLElement,
                          let key = part.attribute(forName: "key")?.stringValue,
                          !key.isEmpty else { continue }
                    let filePath = part.attribute(forName: "file")?.stringValue
                    results.append(ScannedMediaFile(
                        relativePath: key.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                        fileName: resolveFileName(path: filePath, fallback: title)
                    ))
                }
            }
        }
        return results
    }

    private func scanEmbyCompatible(_ source: MediaSource) async throws -> [ScannedMediaFile] {
        let auth = MediaServerAuthConfig.decode(source.authConfig)
        let queryPrefix: String
        if let libraryId = auth?.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !libraryId.isEmpty {
            queryPrefix = "ParentId=\(libraryId)&Recursive=true&IncludeItemTypes=Movie,Episode&Fields=Path,MediaSources"
        } else {
            queryPrefix = "Recursive=true&IncludeItemTypes=Movie,Episode&Fields=Path,MediaSources"
        }

        let relativePath: String
        if let userId = auth?.userId, !userId.isEmpty {
            relativePath = "Users/\(userId)/Items?\(queryPrefix)"
        } else {
            relativePath = "Items?\(queryPrefix)"
        }
        let url = try makeURL(protocolKind: source.protocolKind ?? .jellyfin, baseURL: source.baseUrl, relativePath: relativePath, tokenName: "api_key", token: auth?.token)
        let (data, response) = try await session.data(from: url)
        try validateHTTP(response)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = object["Items"] as? [[String: Any]] else {
            return []
        }

        return items.compactMap { item in
            guard let id = item["Id"] as? String, !id.isEmpty else { return nil }
            let name = (item["Name"] as? String) ?? id
            let mediaSources = item["MediaSources"] as? [[String: Any]]
            let mediaPath = (mediaSources?.first?["Path"] as? String) ?? (item["Path"] as? String)
            let fileName = resolveFileName(path: mediaPath, fallback: name)
            let mediaSourceId = mediaSources?.first?["Id"] as? String
            let container = mediaSources?.first?["Container"] as? String
            return ScannedMediaFile(
                relativePath: embyCompatiblePlaybackRelativePath(
                    itemId: id,
                    mediaSourceId: mediaSourceId,
                    fileName: fileName,
                    mediaPath: mediaPath,
                    container: container
                ),
                fileName: fileName
            )
        }
    }

    private func embyCompatiblePlaybackRelativePath(itemId: String, mediaSourceId: String?, fileName: String, mediaPath: String?, container: String?) -> String {
        guard isEmbyCompatibleDiscImageOrFolder(fileName: fileName, mediaPath: mediaPath, container: container) else {
            return "Items/\(itemId)/Download"
        }
        var components = URLComponents()
        components.path = "Videos/\(itemId)/master.m3u8"
        let resolvedMediaSourceId = mediaSourceId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? mediaSourceId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : itemId
        let playSessionId = "omniplay\(itemId.filter { $0.isLetter || $0.isNumber })"
        let quality = embyCompatibleHlsQuality(for: fileName)
        let items = [
            URLQueryItem(name: "MediaSourceId", value: resolvedMediaSourceId),
            URLQueryItem(name: "PlaySessionId", value: playSessionId),
            URLQueryItem(name: "DeviceId", value: "omniplay-mac"),
            URLQueryItem(name: "EnableAutoStreamCopy", value: "true"),
            URLQueryItem(name: "AllowVideoStreamCopy", value: "true"),
            URLQueryItem(name: "AllowAudioStreamCopy", value: "true"),
            URLQueryItem(name: "EnableAdaptiveBitrateStreaming", value: "false"),
            URLQueryItem(name: "VideoCodec", value: "h264,hevc"),
            URLQueryItem(name: "AudioCodec", value: "aac,ac3,eac3,dts,flac,truehd,mp3,opus,vorbis"),
            URLQueryItem(name: "SegmentContainer", value: "ts"),
            URLQueryItem(name: "SegmentLength", value: "6"),
            URLQueryItem(name: "MinSegments", value: "1"),
            URLQueryItem(name: "VideoBitRate", value: "\(quality.videoBitRate)"),
            URLQueryItem(name: "MaxStreamingBitrate", value: "\(quality.maxStreamingBitrate)"),
            URLQueryItem(name: "AudioBitRate", value: "640000"),
            URLQueryItem(name: "MaxWidth", value: "\(quality.maxWidth)"),
            URLQueryItem(name: "MaxHeight", value: "\(quality.maxHeight)"),
            URLQueryItem(name: "Profile", value: "high"),
            URLQueryItem(name: "Level", value: "51"),
            URLQueryItem(name: "RequireAvc", value: "false"),
            URLQueryItem(name: "TranscodingMaxAudioChannels", value: "6"),
            URLQueryItem(name: "BreakOnNonKeyFrames", value: "false"),
            URLQueryItem(name: "CopyTimestamps", value: "true"),
            URLQueryItem(name: "Context", value: "Streaming")
        ]
        components.queryItems = items
        return components.string ?? "Videos/\(itemId)/master.m3u8"
    }

    private func embyCompatibleHlsQuality(for fileName: String) -> (videoBitRate: Int, maxStreamingBitrate: Int, maxWidth: Int, maxHeight: Int) {
        let lower = fileName.lowercased()
        if lower.contains("2160p") || lower.contains("uhd") || lower.contains("4k") {
            return (60_000_000, 70_000_000, 3840, 2160)
        }
        return (35_000_000, 45_000_000, 1920, 1080)
    }

    private func isEmbyCompatibleDiscImageOrFolder(fileName: String, mediaPath: String?, container: String?) -> Bool {
        let lowerName = fileName.lowercased()
        let fileExtension = (fileName as NSString).pathExtension.lowercased()
        if fileExtension == "iso" { return true }
        let lowerPath = mediaPath?.lowercased() ?? ""
        if lowerPath.contains("/bdmv") || lowerPath.contains("\\bdmv") { return true }
        let lowerContainer = container?.lowercased() ?? ""
        if lowerContainer.contains("iso") || lowerContainer.contains("bluray") || lowerContainer.contains("bdmv") { return true }
        let mediaFileExtensions: Set<String> = ["mp4", "mkv", "mov", "avi", "rmvb", "flv", "webm", "m2ts", "m2t", "ts", "m4v", "wmv"]
        if mediaFileExtensions.contains(fileExtension) { return false }
        return lowerName.contains("bdmv")
            || lowerName.contains("blu-ray")
            || lowerName.contains("bluray")
            || lowerName.contains("uhd")
    }

    private func makeURL(protocolKind: MediaSourceProtocol, baseURL: String, relativePath: String, tokenName: String, token: String?) throws -> URL {
        let normalized = protocolKind.normalizedBaseURL(baseURL)
        guard let base = URL(string: normalized + "/") else {
            throw MediaSourceScanError.invalidBaseURL(baseURL)
        }
        let composed = URL(string: relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")), relativeTo: base)?.absoluteURL
        guard var components = composed.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else {
            throw MediaSourceScanError.invalidBaseURL(baseURL)
        }
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var items = components.queryItems ?? []
            items.append(URLQueryItem(name: tokenName, value: token.trimmingCharacters(in: .whitespacesAndNewlines)))
            components.queryItems = items
        }
        guard let url = components.url else {
            throw MediaSourceScanError.invalidBaseURL(baseURL)
        }
        return url
    }

    private func makeRequest(protocolKind: MediaSourceProtocol, baseURL: String, relativePath: String, tokenName: String, token: String?) throws -> URLRequest {
        let url = try makeURL(
            protocolKind: protocolKind,
            baseURL: baseURL,
            relativePath: relativePath,
            tokenName: protocolKind == .plex ? "" : tokenName,
            token: protocolKind == .plex ? nil : token
        )
        var request = URLRequest(url: url)
        if protocolKind == .plex {
            request.setValue("application/xml", forHTTPHeaderField: "Accept")
            applyPlexHeaders(to: &request, token: token)
        }
        return request
    }

    private func applyPlexHeaders(to request: inout URLRequest, token: String?) {
        request.setValue("OmniPlay", forHTTPHeaderField: "X-Plex-Product")
        request.setValue("1.0", forHTTPHeaderField: "X-Plex-Version")
        request.setValue("omniplay-mac", forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.setValue("OmniPlay", forHTTPHeaderField: "X-Plex-Device-Name")
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue(token.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "X-Plex-Token")
        }
    }

    private func validateHTTP(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw MediaSourceScanError.requestFailed("媒体服务器请求失败：未收到有效响应。")
        }
        guard (200...299).contains(http.statusCode) else {
            throw MediaSourceScanError.requestFailed("媒体服务器请求失败：HTTP \(http.statusCode)。")
        }
    }

    private func resolveFileName(path: String?, fallback: String) -> String {
        let name = path.map { ($0 as NSString).lastPathComponent } ?? ""
        if !name.isEmpty { return name }
        return fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "media" : fallback
    }
}

struct MediaServerPreflightResult {
    let isReachable: Bool
    let message: String
    let mediaCount: Int
}

struct MediaServerPreflightChecker {
    func check(
        protocolKind: MediaSourceProtocol,
        baseURL: String,
        token: String,
        userId: String
    ) async -> MediaServerPreflightResult {
        let normalizedURL = protocolKind.normalizedBaseURL(baseURL)
        guard protocolKind == .plex || protocolKind == .emby || protocolKind == .jellyfin,
              protocolKind.isValidBaseURL(normalizedURL) else {
            return MediaServerPreflightResult(
                isReachable: false,
                message: "媒体服务器地址无效，请输入 http(s):// 开头且包含主机名的地址。",
                mediaCount: 0
            )
        }

        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            return MediaServerPreflightResult(
                isReachable: false,
                message: "\(protocolLabel(protocolKind)) 需要访问令牌才能读取媒体列表和生成播放地址。",
                mediaCount: 0
            )
        }

        let source = MediaSource(
            id: nil,
            name: protocolLabel(protocolKind),
            protocolType: protocolKind.rawValue,
            baseUrl: normalizedURL,
            authConfig: MediaServerAuthConfig.encode(token: trimmedToken, userId: userId),
            isEnabled: true,
            disabledAt: nil
        )

        do {
            let files = try await MediaServerScanner(source: source).scanFiles(in: source)
            let samples = Array(Set(files.map(\.fileName).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })).prefix(3)
            var message = files.isEmpty
                ? "预扫描成功：连接可用，但没有发现电影或剧集条目。"
                : "预扫描成功：发现 \(files.count) 个可传输媒体条目。"
            if !samples.isEmpty {
                message += " 示例：\(samples.joined(separator: "、"))"
            }
            return MediaServerPreflightResult(isReachable: true, message: message, mediaCount: files.count)
        } catch let error as MediaSourceScanError {
            return MediaServerPreflightResult(
                isReachable: false,
                message: "媒体服务器预扫描失败：\(error.localizedDescription)",
                mediaCount: 0
            )
        } catch {
            return MediaServerPreflightResult(
                isReachable: false,
                message: "媒体服务器预扫描失败：\(error.localizedDescription)",
                mediaCount: 0
            )
        }
    }

    private func protocolLabel(_ value: MediaSourceProtocol) -> String {
        switch value {
        case .plex: return "Plex"
        case .emby: return "Emby"
        case .jellyfin: return "Jellyfin"
        default: return "媒体服务器"
        }
    }
}

private enum MediaSourceScannerFactory {
    static func make(source: MediaSource) throws -> any MediaSourceScanner {
        guard let protocolKind = source.protocolKind else {
            throw MediaSourceScanError.unsupportedProtocol(source.protocolType)
        }
        switch protocolKind {
        case .local:
            return LocalFilesystemScanner(source: source)
        case .webdav:
            guard MediaSourceProtocol.webdav.isValidBaseURL(source.baseUrl) else {
                throw MediaSourceScanError.invalidBaseURL(source.baseUrl)
            }
            return WebDAVScanner(source: source)
        case .plex, .emby, .jellyfin:
            guard source.protocolKind?.isValidBaseURL(source.baseUrl) == true else {
                throw MediaSourceScanError.invalidBaseURL(source.baseUrl)
            }
            return MediaServerScanner(source: source)
        case .direct:
            throw MediaSourceScanError.unsupportedProtocol(protocolKind.rawValue)
        }
    }
}

extension MediaLibraryManager {
    // 🌟 这里是完完整整的本地文件雷达扫描入库逻辑！保证它存在！
    func scanLocalSource(_ source: MediaSource) async {
        _ = await scanLocalSourceWithResult(source)
    }

    func scanLocalSourceWithResult(
        _ source: MediaSource,
        deferUnidentifiedGroups: Bool = false,
        afterGroupIndexed: ((Int64) async -> Void)? = nil
    ) async -> MediaSourceScanResult {
        guard let sourceId = source.id else {
            let message = "媒体源缺少ID，无法扫描。"
            return MediaSourceScanResult(
                sourceId: nil,
                sourceName: source.name,
                protocolType: source.protocolType,
                scannedCount: 0,
                insertedCount: 0,
                removedCount: 0,
                errorCategory: .config,
                userMessage: message,
                diagnostic: buildDiagnostic(
                    source: source,
                    category: .config,
                    message: message,
                    error: nil,
                    retryAttempts: 0
                )
            )
        }
        var scanningSource = source
        if source.protocolKind == .webdav {
            scanningSource = await migrateWebDAVCredentialIfNeeded(source)
        }
        // SMB 源在开机、NAS 重启或卸载后会失去挂载点；先悄悄重挂一次再扫，免得整轮扫描
        // 空跑一趟只报告「没有视频文件」。挂载和 stat 都在后台跑：stat 一个断掉的挂载点
        // 能卡好几秒，放在主线程上就是扫描刚开始那几下卡顿。
        if source.protocolKind == .local, let smbInfo = SMBSourceSupport.shareInfo(from: source),
           let remounted = await SMBSourceManager.remount(smbInfo, for: source, dbQueue: dbQueue) {
            scanningSource.baseUrl = remounted
        }

        print("\n==================================")
        print("📂 雷达启动：开始扫描文件夹 -> \(scanningSource.baseUrl)")

        let scannedFiles: [ScannedMediaFile]
        do {
            let scanner = try MediaSourceScannerFactory.make(source: scanningSource)
            scannedFiles = try await scanner.scanFiles(in: scanningSource)
        } catch {
            print("🚨【致命错误】扫描失败：\(error.localizedDescription)")
            let category = classifyScanError(error, source: scanningSource)
            let message = userFacingMessage(for: category, sourceName: scanningSource.name, fallback: error.localizedDescription)
            return MediaSourceScanResult(
                sourceId: sourceId,
                sourceName: scanningSource.name,
                protocolType: scanningSource.protocolType,
                scannedCount: 0,
                insertedCount: 0,
                removedCount: 0,
                errorCategory: category,
                userMessage: message,
                diagnostic: buildDiagnostic(
                    source: scanningSource,
                    category: category,
                    message: error.localizedDescription,
                    error: error,
                    retryAttempts: defaultRetryAttempts(for: category, source: scanningSource)
                )
            )
        }

        let sourceStillEnabled = (try? await sourceExists(sourceId)) == true
        if Task.isCancelled || !sourceStillEnabled {
            return MediaSourceScanResult(
                sourceId: sourceId,
                sourceName: scanningSource.name,
                protocolType: scanningSource.protocolType,
                scannedCount: 0,
                insertedCount: 0,
                removedCount: 0,
                errorCategory: nil,
                userMessage: "扫描已停止：媒体源已关闭、移除或同步任务已取消。",
                diagnostic: nil
            )
        }

        print("✅ 雷达扫描完毕：共找到 \(scannedFiles.count) 个可用视频文件。准备入库...")
        print("==================================\n")

        let scannedPathSet = Set(scannedFiles.map(\.relativePath))
        let localSidecarImports = buildLocalSidecarImports(for: scannedFiles, source: scanningSource)
        var insertedCount = 0
        var removedCount = 0
        var deferredUnidentifiedGroups: [PendingScannedMediaGroup] = []

        do {
            let existingFiles = try await dbQueue.read { db in
                let existingFiles = try VideoFile
                    .filter(Column("sourceId") == sourceId)
                    .fetchAll(db)
                return existingFiles
            }

            removedCount = try await dbQueue.write { db -> Int in
                var localRemovedCount = 0
                for file in existingFiles where !scannedPathSet.contains(file.relativePath) {
                    _ = try VideoFile.deleteOne(db, key: file.id)
                    localRemovedCount += 1
                }
                if localRemovedCount > 0 {
                    print("🧹 已移除 \(localRemovedCount) 个源内不存在的旧文件记录。")
                }
                return localRemovedCount
            }

            // 「已经入库」只算还有条目的行。条目被外键级联掉、只剩 movieId 为空的孤儿行时
            // 要当作没入库，让它重新走一遍分组与刮削，否则这批文件会永远从首页消失。
            let orphanPathSet = try await dbQueue.read { db in
                Set(try String.fetchAll(
                    db,
                    sql: """
                        SELECT relativePath FROM videoFile
                        WHERE sourceId = ?
                          AND (movieId IS NULL OR movieId NOT IN (SELECT id FROM movie))
                        """,
                    arguments: [sourceId]
                ))
            }
            let existingPathSet = Set(existingFiles
                .filter { scannedPathSet.contains($0.relativePath) && !orphanPathSet.contains($0.relativePath) }
                .map(\.relativePath))
            let shortDramaEnabledForScan = ShortDrama.isEnabled()
            let scannedByPath = Dictionary(uniqueKeysWithValues: scannedFiles.map { ($0.relativePath, $0) })
            try await dbQueue.write { db in
                for var existingFile in existingFiles {
                    guard let scanned = scannedByPath[existingFile.relativePath] else { continue }
                    var shouldUpdate = false
                    if scanned.fileSize > 0, existingFile.fileSize != scanned.fileSize {
                        existingFile.fileSize = scanned.fileSize
                        shouldUpdate = true
                    }
                    if existingFile.fileName != scanned.fileName {
                        existingFile.fileName = scanned.fileName
                        shouldUpdate = true
                    }
                    if shouldUpdate {
                        try existingFile.update(db)
                    }
                }
            }
            let knownDurationsByDirectory = shortDramaEnabledForScan ? try await shortDramaKnownDurations() : [:]
            let pendingGroups = buildPendingMediaGroups(
                from: scannedFiles,
                sourceId: sourceId,
                existingPathSet: existingPathSet,
                localSidecarImports: localSidecarImports,
                knownDurationsByDirectory: knownDurationsByDirectory
            )
            let groupsToInsert: [PendingScannedMediaGroup]
            if deferUnidentifiedGroups {
                deferredUnidentifiedGroups = pendingGroups.filter { !$0.shouldAttemptAutomaticScrape }
                groupsToInsert = pendingGroups.filter { $0.shouldAttemptAutomaticScrape }
            } else {
                groupsToInsert = pendingGroups
            }

            for group in groupsToInsert {
                try Task.checkCancellation()
                let groupInsertCount = try await insertPendingMediaGroup(group, sourceId: sourceId)
                guard groupInsertCount > 0 else { continue }
                insertedCount += groupInsertCount
                DispatchQueue.main.async { NotificationCenter.default.post(name: .libraryUpdated, object: nil) }
                if group.shouldAttemptAutomaticScrape, let afterGroupIndexed {
                    await afterGroupIndexed(group.fakeMovieId)
                }
            }

            try await dbQueue.write { db in
                try db.execute(sql: "DELETE FROM movie WHERE id NOT IN (SELECT DISTINCT movieId FROM videoFile WHERE movieId IS NOT NULL)")
            }
        } catch {
            print("❌ 扫描入库失败：\(error)")
            // 入库失败过去一律记成 unknown，看起来就像「莫名其妙扫不出东西」；
            // 现在按错误本身分类，数据库问题会被标成 database。
            let category = classifyScanError(error, source: scanningSource)
            let message = userFacingMessage(for: category, sourceName: scanningSource.name, fallback: error.localizedDescription)
            return MediaSourceScanResult(
                sourceId: sourceId,
                sourceName: scanningSource.name,
                protocolType: scanningSource.protocolType,
                scannedCount: scannedFiles.count,
                insertedCount: insertedCount,
                removedCount: removedCount,
                errorCategory: category,
                userMessage: message,
                diagnostic: buildDiagnostic(
                    source: scanningSource,
                    category: category,
                    message: error.localizedDescription,
                    error: error,
                    retryAttempts: 0
                )
            )
        }

        DispatchQueue.main.async { NotificationCenter.default.post(name: .libraryUpdated, object: nil) }
        return MediaSourceScanResult(
            sourceId: sourceId,
            sourceName: scanningSource.name,
            protocolType: scanningSource.protocolType,
            scannedCount: scannedFiles.count,
            insertedCount: insertedCount,
            removedCount: removedCount,
            errorCategory: nil,
            userMessage: "扫描完成：新增 \(insertedCount)，移除 \(removedCount)，共发现 \(scannedFiles.count) 个文件。",
            diagnostic: nil,
            deferredUnidentifiedGroups: deferredUnidentifiedGroups
        )
    }

    func insertDeferredUnidentifiedMedia(from results: [MediaSourceScanResult]) async -> Int {
        var pendingBatches: [(sourceId: Int64, group: PendingScannedMediaGroup)] = []
        for result in results where result.isSuccess {
            guard let sourceId = result.sourceId else { continue }
            for group in result.deferredUnidentifiedGroups {
                pendingBatches.append((sourceId: sourceId, group: group))
            }
        }
        guard !pendingBatches.isEmpty else { return 0 }

        var insertedCount = 0
        for batch in pendingBatches {
            do {
                try Task.checkCancellation()
                let count = try await insertPendingMediaGroup(batch.group, sourceId: batch.sourceId)
                insertedCount += count
            } catch is CancellationError {
                return insertedCount
            } catch {
                print("❌ 未识别视频入库失败：\(error)")
            }
        }

        if insertedCount > 0 {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .libraryUpdated, object: nil) }
        }
        return insertedCount
    }

    private func migrateWebDAVCredentialIfNeeded(_ source: MediaSource) async -> MediaSource {
        guard source.protocolKind == .webdav else { return source }
        guard let authConfig = source.authConfig, !authConfig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return source
        }
        if WebDAVCredentialStore.shared.credentialID(from: authConfig) != nil {
            return source
        }

        guard let legacy = WebDAVCredentialStore.shared.decodeLegacyCredential(from: authConfig) else {
            return source
        }

        var migratedSource = source
        do {
            let credentialID = try WebDAVCredentialStore.shared.saveCredential(
                username: legacy.username,
                password: legacy.password
            )
            let reference = WebDAVCredentialStore.shared.authReference(for: credentialID)
            migratedSource.authConfig = reference
            if let sourceID = source.id {
                try await AppDatabase.shared.dbQueue.write { db in
                    try db.execute(
                        sql: "UPDATE mediaSource SET authConfig = ? WHERE id = ?",
                        arguments: [reference, sourceID]
                    )
                }
            }
            print("🔐 已将 WebDAV 明文凭据迁移到 Keychain：\(source.name)")
        } catch {
            print("⚠️ WebDAV 凭据迁移 Keychain 失败，继续使用旧配置：\(error.localizedDescription)")
        }
        return migratedSource
    }

    private func buildPendingMediaGroups(
        from scannedFiles: [ScannedMediaFile],
        sourceId: Int64,
        existingPathSet: Set<String>,
        localSidecarImports: [String: LocalSidecarImport],
        knownDurationsByDirectory: [String: [Double]]
    ) -> [PendingScannedMediaGroup] {
        var seenRelativePaths = existingPathSet
        var orderedKeys: [String] = []
        var groups: [String: PendingScannedMediaGroup] = [:]

        // 短剧判定按目录做：纯数字分集文件名不带任何剧集特征，逐文件看会被当成
        // 一百部独立电影，每张卡各刮一次。scannedFiles 是全量清单，不是增量，
        // 所以增量扫描时同目录的老文件也算得进来。
        let shortDramaEnabled = ShortDrama.isEnabled()
        var verdictsByDirectory: [String: ShortDramaVerdict] = [:]
        if shortDramaEnabled {
            var namesByDirectory: [String: [String]] = [:]
            var sizesByDirectory: [String: [Int64]] = [:]
            var durationsByDirectory: [String: [Double]] = [:]
            for item in scannedFiles {
                let key = ShortDramaClassifier.directoryKey(relativePath: item.relativePath)
                guard !key.isEmpty else { continue }
                namesByDirectory[key, default: []].append(item.fileName)
                sizesByDirectory[key, default: []].append(item.fileSize)
            }
            durationsByDirectory = knownDurationsByDirectory
            let sensitivity = ShortDramaSensitivity.current()
            for (key, names) in namesByDirectory {
                verdictsByDirectory[key] = ShortDramaClassifier.evaluate(
                    directoryPath: key,
                    fileNames: names,
                    fileSizes: sizesByDirectory[key] ?? [],
                    durations: durationsByDirectory[key] ?? [],
                    sensitivity: sensitivity
                )
            }
        }

        for item in scannedFiles {
            let relativePath = item.relativePath
            guard !seenRelativePaths.contains(relativePath) else { continue }
            seenRelativePaths.insert(relativePath)

            let sidecar = localSidecarImports[relativePath]
            let parsedTitle = MediaNameParser.extractedDisplayTitle(relativePath: relativePath, fileName: item.fileName)
            let sidecarTitle = sidecar?.metadata?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let importedTitle = sidecarTitle?.isEmpty == false ? sidecarTitle : nil
            let shouldAttemptAutomaticScrape = importedTitle != nil || parsedTitle != nil
            let displayTitleBase = importedTitle
                ?? parsedTitle
                ?? fallbackDisplayTitle(relativePath: relativePath, fileName: item.fileName)
            let isEpisode = MediaNameParser.isLikelyTVEpisodePath(relativePath) || MediaNameParser.isLikelyTVEpisodePath(item.fileName)
            let directoryKey = ShortDramaClassifier.directoryKey(relativePath: relativePath)
            let directoryVerdict = directoryKey.isEmpty ? nil : verdictsByDirectory[directoryKey]
            let isShortDramaItem = directoryVerdict?.isShortDrama == true
                && !ShortDramaClassifier.isCompilationFile(item.fileName)
            let groupingKey: String
            if isShortDramaItem {
                groupingKey = "\(sourceId)#short-drama#\(directoryKey.lowercased())"
            } else if shouldAttemptAutomaticScrape {
                groupingKey = isEpisode ? "\(sourceId)#tv#\(displayTitleBase.lowercased())" : "\(sourceId)#movie#\(relativePath)"
            } else {
                groupingKey = isEpisode ? "\(sourceId)#unidentified-tv#\(displayTitleBase.lowercased())" : "\(sourceId)#unidentified#\(relativePath)"
                print("📌 无法提取影视名称，先以文件名显示到首页：\(item.fileName)")
            }
            var fakeMovieId = Int64(groupingKey.hashValue)
            fakeMovieId = fakeMovieId > 0 ? -fakeMovieId : fakeMovieId
            if fakeMovieId == 0 { fakeMovieId = -Int64.random(in: 1...999999) }

            var displayTitle = displayTitleBase
            let comps = relativePath.components(separatedBy: "/")
            if let bdmvIndex = comps.firstIndex(of: "BDMV"), bdmvIndex > 0 {
                displayTitle = comps[bdmvIndex - 1]
            } else if (displayTitle.count <= 2 && displayTitle.allSatisfy { $0.isNumber }) || displayTitle == "00000" {
                if comps.count >= 2 { displayTitle = comps[comps.count - 2] }
            }
            if isShortDramaItem, let directoryName = directoryKey.split(separator: "/").last {
                displayTitle = sanitizedFallbackTitle(String(directoryName), fallback: displayTitle)
            }

            let pendingItem = PendingScannedMediaItem(file: item, sidecar: sidecar)
            if var group = groups[groupingKey] {
                if group.importedMetadata == nil {
                    group.importedMetadata = sidecar?.metadata
                }
                group.items.append(pendingItem)
                groups[groupingKey] = group
            } else {
                orderedKeys.append(groupingKey)
                groups[groupingKey] = PendingScannedMediaGroup(
                    fakeMovieId: fakeMovieId,
                    displayTitle: displayTitle,
                    importedMetadata: sidecar?.metadata,
                    shouldAttemptAutomaticScrape: shouldAttemptAutomaticScrape,
                    items: [pendingItem],
                    mediaKind: isShortDramaItem ? ShortDrama.kindValue : nil
                )
            }
        }

        let orderedGroups = orderedKeys.compactMap { groups[$0] }
        return orderedGroups.filter { $0.shouldAttemptAutomaticScrape } + orderedGroups.filter { !$0.shouldAttemptAutomaticScrape }
    }

    private func fallbackDisplayTitle(relativePath: String, fileName: String) -> String {
        let normalizedPath = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = normalizedPath.split(separator: "/").map(String.init)
        if let bdmvIndex = components.firstIndex(of: "BDMV"), bdmvIndex > 0 {
            return sanitizedFallbackTitle(components[bdmvIndex - 1], fallback: fileName)
        }
        if let streamIndex = components.firstIndex(of: "STREAM"), streamIndex > 1 {
            return sanitizedFallbackTitle(components[streamIndex - 2], fallback: fileName)
        }
        if MediaNameParser.isLikelyTVEpisodePath(relativePath) || MediaNameParser.isLikelyTVEpisodePath(fileName),
           let showFolder = fallbackShowFolderTitle(from: components) {
            return showFolder
        }
        let stem = (fileName as NSString).deletingPathExtension
        return sanitizedFallbackTitle(stem, fallback: normalizedPath.isEmpty ? fileName : normalizedPath)
    }

    private func fallbackShowFolderTitle(from components: [String]) -> String? {
        guard components.count >= 2 else { return nil }
        let parent = components[components.count - 2]
        if isSeasonFolderName(parent), components.count >= 3 {
            return sanitizedFallbackTitle(components[components.count - 3], fallback: parent)
        }
        return sanitizedFallbackTitle(parent, fallback: components.last ?? parent)
    }

    private func isSeasonFolderName(_ value: String) -> Bool {
        value.range(of: #"(?i)^(season|s)\s*[\._-]?\s*\d{1,2}$"#, options: .regularExpression) != nil
            || value.range(of: #"^第\s*[一二三四五六七八九十零〇两\d]{1,3}\s*季$"#, options: .regularExpression) != nil
    }

    nonisolated private func sanitizedFallbackTitle(_ value: String, fallback: String) -> String {
        let cleaned = value
            .replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty { return cleaned }
        let fallbackStem = ((fallback as NSString).lastPathComponent as NSString).deletingPathExtension
            .replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return fallbackStem.isEmpty ? "未识别视频" : fallbackStem
    }

    private func insertPendingMediaGroup(_ group: PendingScannedMediaGroup, sourceId: Int64) async throws -> Int {
        try await dbQueue.write { db -> Int in
            let sourceCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM mediaSource WHERE id = ? AND COALESCE(isEnabled, 1) = 1",
                arguments: [sourceId]
            ) ?? 0
            guard sourceCount > 0 else { return 0 }

            let imported = group.importedMetadata
            let dummyMovie = Movie(
                id: group.fakeMovieId,
                title: group.displayTitle,
                releaseDate: imported?.date,
                overview: imported?.overview ?? shortDramaAwarePlaceholderOverview(for: group),
                posterPath: imported?.posterPath,
                voteAverage: imported?.voteAverage,
                isLocked: imported != nil || !group.shouldAttemptAutomaticScrape,
                directors: Movie.encodePersonList(imported?.directors ?? []),
                casts: Movie.encodePersonList(imported?.casts ?? [])
            )
            // 占位影片写不进去时必须把真正的原因报出来。以前这里是 try?，
            // 结构缺列这类错误被吞掉后，只剩下一条 videoFile 插入抛出的
            // 「FOREIGN KEY constraint failed」，看起来完全不像数据库的问题。
            do {
                try dummyMovie.insert(db, onConflict: .ignore)
            } catch {
                throw MediaSourceScanError.databaseWriteFailed("影片记录写入失败：\(error.localizedDescription)")
            }

            var insertedCount = 0
            for item in group.items {
                let stored: VideoFile
                // 同一路径可能已经留了一条孤儿记录（所属条目被外键级联删过）：
                // 改原行而不是再插一条，既不留重复行，也保住播放进度与缩略图缓存。
                if var row = try VideoFile.fetchOne(
                    db,
                    sql: "SELECT * FROM videoFile WHERE sourceId = ? AND relativePath = ? LIMIT 1",
                    arguments: [sourceId, item.file.relativePath]
                ) {
                    row.movieId = group.fakeMovieId
                    row.mediaType = group.shouldAttemptAutomaticScrape ? "unmatched" : "movie"
                    row.mediaKind = group.mediaKind
                    row.fileName = item.file.fileName
                    row.fileSize = item.file.fileSize
                    try row.update(db)
                    stored = row
                } else {
                    let newVideo = VideoFile(
                        id: UUID().uuidString,
                        sourceId: sourceId,
                        relativePath: item.file.relativePath,
                        fileName: item.file.fileName,
                        mediaType: group.shouldAttemptAutomaticScrape ? "unmatched" : "movie",
                        mediaKind: group.mediaKind,
                        movieId: group.fakeMovieId,
                        episodeId: nil,
                        playProgress: 0.0,
                        duration: 0.0,
                        fileSize: item.file.fileSize
                    )
                    do {
                        try newVideo.insert(db)
                    } catch {
                        throw MediaSourceScanError.databaseWriteFailed("视频文件记录写入失败：\(error.localizedDescription)")
                    }
                    stored = newVideo
                }
                if let thumbnailPath = item.sidecar?.episodeMetadata?.thumbnailPath {
                    let sourceURL = URL(fileURLWithPath: thumbnailPath)
                    let destinationURL = localEpisodeThumbnailURL(for: stored.id)
                    if FileManager.default.fileExists(atPath: sourceURL.path) {
                        try? FileManager.default.removeItem(at: destinationURL)
                        try? FileManager.default.copyItem(at: sourceURL, to: destinationURL)
                    }
                }
                insertedCount += 1
            }
            if group.mediaKind == ShortDrama.kindValue {
                // 先按本地记一行，刮到在线条目后由 scrapeShortDramaEntry 覆盖来源
                try ShortDramaMetadata.save(
                    db: db,
                    movieId: group.fakeMovieId,
                    source: "local",
                    episodeCount: group.items.count
                )
            }
            return insertedCount
        }
    }

    nonisolated private func localEpisodeThumbnailURL(for fileId: String) -> URL {
        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OmniPlayThumbnails")
        if !FileManager.default.fileExists(atPath: cacheDirectory.path) {
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
        return cacheDirectory.appendingPathComponent("\(fileId).jpg")
    }

    private func buildLocalSidecarImports(for scannedFiles: [ScannedMediaFile], source: MediaSource) -> [String: LocalSidecarImport] {
        guard source.protocolKind == .local,
              UserDefaults.standard.bool(forKey: "enableLocalMetadataImport") else {
            return [:]
        }

        let rootURL = URL(fileURLWithPath: MediaSourceProtocol.local.normalizedBaseURL(source.baseUrl))
        var results: [String: LocalSidecarImport] = [:]
        for file in scannedFiles {
            let videoURL = rootURL.appendingPathComponent(file.relativePath)
            let isEpisode = MediaNameParser.isLikelyTVEpisodePath(file.relativePath)
            let metadata = isEpisode
                ? (LocalMetadataSidecarStore.shared.readTVShowMetadata(videoURL: videoURL)
                   ?? LocalMetadataSidecarStore.shared.readMovieMetadata(videoURL: videoURL))
                : LocalMetadataSidecarStore.shared.readMovieMetadata(videoURL: videoURL)
            let episodeMetadata = isEpisode
                ? LocalMetadataSidecarStore.shared.readEpisodeMetadata(videoURL: videoURL)
                : nil
            if metadata != nil || episodeMetadata != nil {
                results[file.relativePath] = LocalSidecarImport(metadata: metadata, episodeMetadata: episodeMetadata)
            }
        }
        return results
    }

    private func classifyScanError(_ error: Error, source: MediaSource) -> MediaSourceScanErrorCategory {
        if let scanError = error as? MediaSourceScanError {
            switch scanError {
            case .invalidBaseURL, .unsupportedProtocol, .accessDenied, .directoryMissing:
                return .config
            case .credentialUnavailable:
                return .auth
            case .databaseWriteFailed:
                return .database
            case .requestFailed(let message):
                return classifyRequestMessage(message, source: source)
            }
        }

        if let urlError = error as? URLError {
            let retryableCodes: Set<URLError.Code> = [
                .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet
            ]
            if retryableCodes.contains(urlError.code) { return .network }
        }

        return .unknown
    }

    private func classifyRequestMessage(_ message: String, source: MediaSource) -> MediaSourceScanErrorCategory {
        if message.contains("认证失败") || message.contains("HTTP 401") || message.contains("HTTP 403") {
            return .auth
        }

        if let code = extractHTTPStatusCode(from: message) {
            if (500...599).contains(code) { return .server }
            if code == 401 || code == 403 { return .auth }
            if (400...499).contains(code) { return .config }
        }

        if message.contains("网络错误") { return .network }
        if source.protocolKind == .webdav && message.contains("重试后仍未成功") { return .server }
        if message.contains("地址无效") || message.contains("不支持") { return .config }
        return .unknown
    }

    private func userFacingMessage(for category: MediaSourceScanErrorCategory, sourceName: String, fallback: String) -> String {
        switch category {
        case .auth:
            return "“\(sourceName)”连接失败：认证失败，请检查 WebDAV 用户名/密码。"
        case .network:
            return "“\(sourceName)”连接失败：网络不可达或超时。"
        case .server:
            return "“\(sourceName)”连接失败：服务端返回错误，请稍后重试。"
        case .config:
            let reason = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            return reason.isEmpty
                ? "“\(sourceName)”配置无效或不可访问，请检查源地址。"
                : "“\(sourceName)”不可访问：\(reason)"
        case .database:
            return "已找到视频文件，但没能写进媒体库，所以海报墙还是空的：\(fallback)"
        case .unknown:
            return "“\(sourceName)”扫描失败：\(fallback)"
        }
    }

    private func buildDiagnostic(
        source: MediaSource,
        category: MediaSourceScanErrorCategory,
        message: String,
        error: Error?,
        retryAttempts: Int
    ) -> MediaSourceScanDiagnostic {
        MediaSourceScanDiagnostic(
            sourceName: source.name,
            protocolType: source.protocolType,
            endpoint: MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: source),
            category: category,
            statusCode: extractHTTPStatusCode(from: message),
            urlErrorCode: extractURLErrorCode(from: message, fallback: error),
            retryAttempts: retryAttempts,
            timestamp: Date(),
            message: message
        )
    }

    private func defaultRetryAttempts(for category: MediaSourceScanErrorCategory, source: MediaSource) -> Int {
        guard source.protocolKind == .webdav else { return 0 }
        switch category {
        case .network, .server:
            return 3
        default:
            return 1
        }
    }

    private func extractHTTPStatusCode(from message: String) -> Int? {
        let pattern = #"HTTP\s+(\d{3})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = message as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: message, range: range), match.numberOfRanges > 1 else { return nil }
        let codeText = ns.substring(with: match.range(at: 1))
        return Int(codeText)
    }

    private func extractURLErrorCode(from message: String, fallback: Error?) -> Int? {
        let pattern = #"网络错误\((-?\d+)\)"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let ns = message as NSString
            let range = NSRange(location: 0, length: ns.length)
            if let match = regex.firstMatch(in: message, range: range), match.numberOfRanges > 1 {
                let codeText = ns.substring(with: match.range(at: 1))
                if let code = Int(codeText) { return code }
            }
        }

        if let urlError = fallback as? URLError {
            return urlError.code.rawValue
        }
        return nil
    }
}
