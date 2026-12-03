//
//  BusinessLogicIntegrationTests.swift
//  OmniPlayTests
//
//  Created by Codex on 2026/4/6.
//

import Foundation
import GRDB
import XCTest
import AppKit
import Testing
@testable import OmniPlay

@MainActor
@Suite("Business Logic Integration", .serialized)
struct BusinessLogicIntegrationTests {

    @Test("Media source protocol normalization and validation")
    func mediaSourceProtocolNormalizationAndValidation() {
        #expect(MediaSourceProtocol.local.normalizedBaseURL("/Volumes/Media///") == "/Volumes/Media")
        #expect(MediaSourceProtocol.local.isValidBaseURL("/Volumes/Media"))

        #expect(MediaSourceProtocol.webdav.normalizedBaseURL("https://nas.local:5006/dav/Media/") == "https://nas.local:5006/dav/Media")
        #expect(MediaSourceProtocol.webdav.isValidBaseURL("https://nas.local:5006/dav/Media/"))
        #expect(!MediaSourceProtocol.webdav.isValidBaseURL("ftp://nas.local/share"))
        #expect(MediaSourceProtocol.webdav.webDAVPathValidationError("https://nas.local:5006") != nil)
        #expect(MediaSourceProtocol.webdav.webDAVPathValidationError("https://nas.local:5006/dav") != nil)
        #expect(MediaSourceProtocol.webdav.webDAVPathValidationError("https://nas.local:5006/电影") == nil)

        #expect(MediaSourceProtocol.direct.normalizedBaseURL("/anything") == "/")
        #expect(MediaSourceProtocol.direct.isValidBaseURL("/"))

        let webdavSource = MediaSource(
            id: 1,
            name: "NAS",
            protocolType: MediaSourceProtocol.webdav.rawValue,
            baseUrl: "http://user:pass@192.168.0.100:5005/%E7%94%B5%E5%BD%B1",
            authConfig: nil
        )
        #expect(webdavSource.displayBaseURL() == "http://192.168.0.100:5005/电影")
    }

    @Test("Media name parser extracts metadata from mixed Chinese/English filenames")
    func mediaNameParserExtractsMetadata() {
        let samplePath = "/媒体库/霸王别姬/Farewell.My.Concubine.1993.1080p.BluRay.x264.mkv"
        let metadata = MediaNameParser.extractSearchMetadata(from: samplePath)

        #expect(metadata.year == "1993")
        #expect(metadata.chineseTitle?.contains("霸王别姬") == true)
        #expect(metadata.foreignTitle?.localizedCaseInsensitiveContains("Farewell") == true)
        #expect(metadata.fullCleanTitle?.contains("1080p") == false)

        let bdmvSample = "Gone.with.the.Wind.1939.1080p.75th.Anniversary.Edition.Blu-ray.AVC.DTS-HD.MA.5.1-DIY@HDHome/Disc 2 - Gone with the Wind - Bonus/BDMV/STREAM/00027.m2ts"
        let bdmvMetadata = MediaNameParser.extractSearchMetadata(from: bdmvSample)
        #expect(bdmvMetadata.foreignTitle?.localizedCaseInsensitiveContains("Gone with the Wind") == true)
        #expect(!(bdmvMetadata.foreignTitle ?? "").localizedCaseInsensitiveContains("Bonus"))

        let goneWindMovieDisc = "Gone.with.the.Wind.1939.1080p.75th.Anniversary.Edition.Blu-ray.AVC.DTS-HD.MA5.1-DiY@HDHome/Disc 1 - Gone with the Wind - The Movie/BDMV/STREAM/00003.m2ts"
        let goneWindMovieDiscMetadata = MediaNameParser.extractSearchMetadata(from: goneWindMovieDisc)
        #expect(goneWindMovieDiscMetadata.foreignTitle == "Gone with the Wind")

        let plainDiscSample = "Gone.with.the.Wind.1939/Disc - Gone with the Wind/BDMV/STREAM/00027.m2ts"
        let plainDiscMetadata = MediaNameParser.extractSearchMetadata(from: plainDiscSample)
        #expect(plainDiscMetadata.foreignTitle?.localizedCaseInsensitiveContains("Gone with the Wind") == true)
        #expect(!(plainDiscMetadata.foreignTitle ?? "").localizedCaseInsensitiveContains("Disc"))

        let judgementSample = "Judgement at Nuremberg 1961 GER Blu-ray 1080p AVC DTS-HD MA 5.1-pt520@HDSky/BDMV/STREAM/00004.m2ts"
        let judgementMetadata = MediaNameParser.extractSearchMetadata(from: judgementSample)
        #expect(judgementMetadata.foreignTitle == "Judgement at Nuremberg")
        #expect(judgementMetadata.year == "1961")

        let jagtenSample = "/电影/Jagten.AKA.The.Hunt.2012.1080p.USA.Repack.Blu-ray.AVC.DTS-HD.MA.5.1-bb@HDSky.iso"
        let jagtenMetadata = MediaNameParser.extractSearchMetadata(from: jagtenSample)
        #expect(jagtenMetadata.year == "2012")
        #expect(jagtenMetadata.foreignTitle == "Jagten AKA The Hunt")

        let lokiSample = "/电影/Loki.S01E04.2023.2160p.UHD.Blu-ray.Remux.HEVC.TrueHD.7.1.Atmos-HDS.mkv"
        let lokiMetadata = MediaNameParser.extractSearchMetadata(from: lokiSample)
        #expect(lokiMetadata.foreignTitle == "Loki")
        #expect(MediaNameParser.isLikelyTVEpisodePath(lokiSample))
        #expect(MediaNameParser.parsePreferredSeason(from: lokiSample) == 1)

        let casablancaAnniversary = "/电影/卡萨布兰卡（70周年纪念版）.iso"
        let casablancaAnniversaryMetadata = MediaNameParser.extractSearchMetadata(from: casablancaAnniversary)
        #expect(casablancaAnniversaryMetadata.chineseTitle == "卡萨布兰卡")

        let casablancaBonus = "/电影/卡萨布兰卡（花絮）.iso"
        let casablancaBonusMetadata = MediaNameParser.extractSearchMetadata(from: casablancaBonus)
        #expect(casablancaBonusMetadata.chineseTitle == "卡萨布兰卡")

        let hometownEpisode = "/纪录片/[他乡的童年].Ta.Xiang.De.Tong.Nian.2019.S01.Complete.WEB-DL.4K.HQ.HEVC.10bit.AAC-CMCTV/[他乡的童年].Ta.Xiang.De.Tong.Nian.2019.S01E01.WEB-DL.4K.HQ.HEVC.10bit.AAC-CMCTV.mp4"
        #expect(MediaNameParser.extractParentFolderChineseTitle(from: hometownEpisode) == "他乡的童年")

        let aerialChinaSample = "/纪录片/CCTV4K.Aerial.China.S01E06.2020.UHDTV.HEVC.HLG.DD5.1-CMCTV.ts"
        let aerialChinaMetadata = MediaNameParser.extractSearchMetadata(from: aerialChinaSample)
        #expect(aerialChinaMetadata.foreignTitle == "Aerial China")

        let seoulSpringSample = "/电影/12.12.The.Day.2023.HKG.Blu-ray.1080p.AVC.TrueHD.5.1-Breeze@Sunny/BDMV/STREAM/00003.m2ts"
        let seoulSpringMetadata = MediaNameParser.extractSearchMetadata(from: seoulSpringSample)
        #expect(seoulSpringMetadata.foreignTitle == "12 12 The Day")
        #expect(seoulSpringMetadata.year == "2023")

        let yuruCampSample = "/动画/映画 ゆるキャン△ 2022 2160P ULTRA-HD Blu-ray HEVC Atmos 7.1-SweetDreamDay/BDMV/STREAM/00004.m2ts"
        let yuruCampMetadata = MediaNameParser.extractSearchMetadata(from: yuruCampSample)
        #expect(yuruCampMetadata.chineseTitle != "映画")
        #expect(!(yuruCampMetadata.fullCleanTitle ?? "").contains("映画"))

        let fateSample = "/动画剧场版/Fate / stay night [Heaven's Feel] II.lost butterfly 2019 1080P Blu-ray AVC DTS-HD MA 5.1-SweetDreamDay/BDMV/STREAM/00000.m2ts"
        let fateMetadata = MediaNameParser.extractSearchMetadata(from: fateSample)
        #expect(!(fateMetadata.chineseTitle ?? "").contains("剧场版"))
        #expect(!(fateMetadata.fullCleanTitle ?? "").contains("剧场版"))
        #expect(!(fateMetadata.fullCleanTitle ?? "").contains("劇場版"))
        #expect(fateMetadata.year == "2019")

        let fateZeroSpecial = "命运之夜前传特典：拜托了！爱因兹贝伦咨询室.Fate ∕ Zero.Einzbern.Counseling.Room.S00.2012.1080p.Blu-ray.Remux.LPCM 2.0-LuckAni/命运之夜前传特典：拜托了！爱因兹贝伦咨询室.Fate ∕ Zero.Einzbern.Counseling.Room.S00E01.2012.1080p.Blu-ray.Remux.LPCM 2.0-LuckAni.mkv"
        let fateZeroSpecialMetadata = MediaNameParser.extractSearchMetadata(from: fateZeroSpecial)
        #expect(fateZeroSpecialMetadata.chineseTitle == "命运之夜前传")

        let killBillDiscSample = "/电影/杀死比尔.Kill.Bill.Vol.1-2.2003-2004.Blu-ray.1080p.AVC.LPCM5.1-CMCT/VOL_2/BDMV/STREAM/00001.m2ts"
        let killBillDiscMetadata = MediaNameParser.extractSearchMetadata(from: killBillDiscSample)
        #expect(killBillDiscMetadata.foreignTitle?.localizedCaseInsensitiveContains("Kill Bill") == true)
        #expect(!(killBillDiscMetadata.foreignTitle ?? "").localizedCaseInsensitiveContains("VOL 2"))

        let xxxHolicSample = "/动漫/四月一日灵异事件簿·笼：徒梦.xxxHolic.Rô.Adayume.2011.1080p.Blu-ray.x264.FLAC2.0-LuckAni/四月一日灵异事件簿·笼：徒梦.xxxHolic.Rô.Adayume.2011.1080p.Blu-ray.x264.FLAC2.0-LuckAni.mkv"
        let xxxHolicMetadata = MediaNameParser.extractSearchMetadata(from: xxxHolicSample)
        #expect(xxxHolicMetadata.foreignTitle?.localizedCaseInsensitiveContains("xxxHolic") == true)

        let goneWindFeatures = "Gone.with.the.Wind.1939.1080p.75th.Anniversary.Edition.Blu-ray.AVC.DTS-HDMA5.1-DIY@HDHome/Disc 3 - Gone with the Wind - 75th Anniversary Edition Special Features/BDMV/STREAM/00048.m2ts"
        let goneWindFeaturesMetadata = MediaNameParser.extractSearchMetadata(from: goneWindFeatures)
        #expect(goneWindFeaturesMetadata.foreignTitle?.localizedCaseInsensitiveContains("Gone with the Wind") == true)
        #expect(!(goneWindFeaturesMetadata.foreignTitle ?? "").localizedCaseInsensitiveContains("Special Features"))

        let fateBdromSample = "/动画/剧场版「Fate / stay night [Heaven's Feel]」III.spring song 2020 1080P Blu-ray AVC DTS-HD MA 5.1-SweetDreamDay/BDROM/BDMV/STREAM/00004.m2ts"
        let fateBdromMetadata = MediaNameParser.extractSearchMetadata(from: fateBdromSample)
        #expect(fateBdromMetadata.foreignTitle?.localizedCaseInsensitiveContains("stay night") == true)
        #expect(!(fateBdromMetadata.fullCleanTitle ?? "").localizedCaseInsensitiveContains("BDROM"))

        let y1923Sample = "1923.S01.2022.1080p.BluRay.Remux.AVC.TrueHD.5.1-ADE/1923.S01E08.2022.1080p.BluRay.Remux.AVC.TrueHD.5.1-ADE.mkv"
        let y1923Metadata = MediaNameParser.extractSearchMetadata(from: y1923Sample)
        #expect((y1923Metadata.fullCleanTitle ?? "").hasPrefix("1923"))
        #expect(y1923Metadata.year == "2022")

        let y1917Sample = "1917 逆战救兵 2019 UHD Blu-ray 2160p HEVC TrueHD Atmos 7.1-Pete@HDSky/1917 4K Ultra HD.iso"
        let y1917Metadata = MediaNameParser.extractSearchMetadata(from: y1917Sample)
        #expect(y1917Metadata.chineseTitle == "逆战救兵")
        #expect(y1917Metadata.year == "2019")

    }

    @Test("Blu-ray stream selection should prefer main feature by size")
    func bluRayStreamSelectionPrefersMainFeature() {
        let singleMain = [
            MediaNameParser.BluRayStreamCandidate(fileName: "00013.m2ts", fileSize: 1_000, duration: 0),
            MediaNameParser.BluRayStreamCandidate(fileName: "00000.m2ts", fileSize: 10_000, duration: 0)
        ]
        #expect(MediaNameParser.selectedBluRayStreamIndices(from: singleMain, includeExtras: false) == [1])
        #expect(MediaNameParser.selectedBluRayStreamIndices(from: singleMain, includeExtras: true) == [1, 0])

        let splitMain = [
            MediaNameParser.BluRayStreamCandidate(fileName: "00000.m2ts", fileSize: 10_000, duration: 0),
            MediaNameParser.BluRayStreamCandidate(fileName: "00001.m2ts", fileSize: 9_200, duration: 0),
            MediaNameParser.BluRayStreamCandidate(fileName: "00020.m2ts", fileSize: 1_000, duration: 0)
        ]
        #expect(MediaNameParser.selectedBluRayStreamIndices(from: splitMain, includeExtras: false) == [0, 1])
    }

    /// 造一段够用的 .mpls 字节：只要 MPLS 魔数 + clip 引用，解析按出现顺序取引用。
    private func fakeMPLS(clips: [String], prefixed: Bool = true, lowercase: Bool = false) -> Data {
        var bytes = [UInt8]("MPLS0300".utf8)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 44))
        for clip in clips {
            let marker: String
            if prefixed {
                marker = "p\(clip)M2TS"
            } else {
                marker = lowercase ? "\(clip.lowercased())m2ts" : "\(clip)M2TS"
            }
            bytes.append(contentsOf: [UInt8](marker.utf8))
            bytes.append(contentsOf: [UInt8](repeating: 0, count: 60))
        }
        return Data(bytes)
    }

    @Test("MPLS clip refs come out in playback order")
    func bluRayPlaylistClipNamesReadsRefsInOrder() {
        let main = (725...761).map { String(format: "%05d", $0) }
        #expect(MediaNameParser.bluRayPlaylistClipNames(from: fakeMPLS(clips: main)) == main)
        // 整条列表都没有 'p' 前缀时才降级扫 "00725M2TS"，大小写混写也认
        #expect(MediaNameParser.bluRayPlaylistClipNames(from: fakeMPLS(clips: ["00725"], prefixed: false, lowercase: true)) == ["00725"])
        // 有前缀的写法优先：字幕表里重复出现的裸 clip 名不该被当成播放段
        var noisy = [UInt8]("MPLS0300".utf8)
        noisy.append(contentsOf: [UInt8](repeating: 0, count: 44))
        for raw in ["p00725M2TS", "00720M2TS", "00720M2TS", "00720M2TS", "p00726M2TS", "00720M2TS"] {
            noisy.append(contentsOf: [UInt8](raw.utf8))
            noisy.append(contentsOf: [UInt8](repeating: 0, count: 60))
        }
        #expect(MediaNameParser.bluRayPlaylistClipNames(from: Data(noisy)) == ["00725", "00726"])
        #expect(MediaNameParser.bluRayPlaylistClipNames(from: Data("not a playlist".utf8)) == [])
        #expect(MediaNameParser.bluRayPlaylistClipNames(from: Data()) == [])
        // 语言标签之类的杂字节不该被当成 clip 引用
        #expect(MediaNameParser.bluRayPlaylistClipNames(from: fakeMPLS(clips: ["00725", "00726"])) == ["00725", "00726"])
    }

    @Test("Main feature follows the playlist, not the biggest single clip")
    func bluRayMainFeatureFollowsPlaylist() {
        // 黑鹰坠落 2in1 的实测形状：正片 = 00725…00761 共 37 段、约 84GB，
        // 压制工具又塞了一批各引一段的分章播放列表（最大单段 13.6GB 在片子中间）。
        let mainClips = (725...761).map { String(format: "%05d", $0) }
        let mainSizes: [String: Int64] = Dictionary(uniqueKeysWithValues: mainClips.enumerated().map {
            ($1, Int64(1_000_000_000) + Int64($0) * 300_000_000)
        })
        // 2in1 盘里那条把 2160p 与 1080p 混在一起的菜单列表：引用体积比正片还大，但毫无连续性
        let hdClips = (765...782).map { String(format: "%05d", $0) }
        let hdSizes: [String: Int64] = Dictionary(uniqueKeysWithValues: hdClips.enumerated().map {
            ($1, Int64(200_000_000) + Int64($0) * 10_000_000)
        })
        // 引用体积刻意做得比正片还大，只有「连续性」这一项能把它压下去
        let mixed = mainClips + hdClips
        let sizes = mainSizes.merging(hdSizes) { $1 }
        let chapterPlaylists = mainClips.map { [$0] }
        let playlists = chapterPlaylists + [mixed, mainClips]

        let selected = MediaNameParser.selectedBluRayPlaylistClipNames(playlists: playlists) { sizes[$0] }
        #expect(selected == mainClips, "要选连续 37 段的正片列表，别选体积更大的混合菜单列表")

        // 播放列表引用了盘里没有的 clip：整条作废，交给上层退回按体积猜
        let broken = ["00725", "00999"]
        #expect(MediaNameParser.selectedBluRayPlaylistClipNames(playlists: [broken]) { sizes[$0] } == nil)
        // 只有一段可挑时不冒进，按体积猜已经够准
        #expect(MediaNameParser.selectedBluRayPlaylistClipNames(playlists: [["00753"]]) { sizes[$0] } == nil)
    }

    // MARK: - 蓝光片段时长（Range 直读代理下的进度条靠它）

    /// 造一段够用的 TS 字节：`prefixBytes` 模拟蓝光 m2ts 每包多出来的 4 字节等时时间戳。
    private func syntheticTSStream(
        packetCount: Int, startPTS: Int64, stepPTS: Int64, prefixBytes: Int, stride: Int
    ) -> [UInt8] {
        func pes(_ pts: Int64) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 14)
            bytes[0] = 0x00; bytes[1] = 0x00; bytes[2] = 0x01; bytes[3] = 0xE0
            bytes[6] = 0x80
            bytes[7] = 0xC0                      // PTS_DTS_flags = 11
            bytes[8] = 0x0A
            bytes[9] = UInt8(0x21 | ((((pts >> 30) & 0x07) & 0x07) << 1))
            bytes[10] = UInt8((pts >> 22) & 0xFF)
            bytes[11] = UInt8(0x01 | (((pts >> 15) & 0x7F) << 1))
            bytes[12] = UInt8((pts >> 7) & 0xFF)
            bytes[13] = UInt8(0x01 | ((pts & 0x7F) << 1))
            return bytes
        }
        let packetSize = stride
        var buffer: [UInt8] = []
        for index in 0..<packetCount {
            for _ in 0..<prefixBytes { buffer.append(0) }
            var packet = [UInt8](repeating: 0, count: packetSize - prefixBytes)
            packet[0] = 0x47
            packet[1] = 0x40                     // PUSI = 1
            packet[2] = 0x00
            packet[3] = 0x10                     // 只有 payload，没有适应域
            let pts = startPTS + stepPTS * Int64(index)
            let payload = pes(pts)
            for (offset, byte) in payload.enumerated() where 4 + offset < packet.count {
                packet[4 + offset] = byte
            }
            buffer.append(contentsOf: packet)
        }
        return buffer
    }

    @Test("Blu-ray clip timestamps are read from the TS packets")
    func clipTimestampsComeFromTSPackets() {
        let start: Int64 = 54_000_000
        let step: Int64 = 90_000
        // 蓝光 m2ts：192 字节包 = 4 字节时间戳前缀 + 188 字节 TS 包，起点不是 0
        // 每一包都带 PES 时间戳：首尾都要读到，尾部少读一包，整片时长就短一截
        let m2ts = syntheticTSStream(packetCount: 64, startPTS: start, stepPTS: step, prefixBytes: 4, stride: 192)
        #expect(RemoteISOClipProbe.timestamps(in: m2ts, absoluteStart: 0, wantFirst: true) == start)
        #expect(RemoteISOClipProbe.timestamps(in: m2ts, absoluteStart: 0, wantFirst: false) == start + step * 63)
        // 切片从包中间开始读也得对齐（尾部 Range 就是从文件中间切的）
        let misalignedOffset = 4 + 192 * 7
        #expect(RemoteISOClipProbe.timestamps(
            in: Array(m2ts[misalignedOffset...]), absoluteStart: Int64(misalignedOffset), wantFirst: true
        ) == start + step * 7)
        // 纯 .ts（188 字节包、没有前缀）也认
        let rawTS = syntheticTSStream(packetCount: 32, startPTS: start, stepPTS: step, prefixBytes: 0, stride: 188)
        #expect(RemoteISOClipProbe.timestamps(in: rawTS, absoluteStart: 0, wantFirst: true) == start)
        #expect(RemoteISOClipProbe.timestamps(in: rawTS, absoluteStart: 0, wantFirst: false) == start + step * 31)
    }

    @Test("Garbage bytes never fake a clip length")
    func clipTimestampsRejectGarbage() {
        #expect(RemoteISOClipProbe.timestamps(in: [UInt8](repeating: 0, count: 4096), absoluteStart: 0, wantFirst: true) == nil)
        #expect(RemoteISOClipProbe.timestamps(in: [UInt8](), absoluteStart: 0, wantFirst: false) == nil)
        // 有同步字节但没有 PES：也得不出来，别让进度条拿 0 当整片
        var syncOnly = [UInt8](repeating: 0, count: 192 * 16)
        var index = 4
        while index < syncOnly.count {
            syncOnly[index] = 0x47
            syncOnly[index + 1] = 0x40
            syncOnly[index + 3] = 0x10
            index += 192
        }
        #expect(RemoteISOClipProbe.timestamps(in: syncOnly, absoluteStart: 0, wantFirst: true) == nil)
        #expect(RemoteISOClipProbe.timestamps(in: syncOnly, absoluteStart: 0, wantFirst: false) == nil)
    }

    @Test("Blu-ray package key groups every STREAM clip of one disc")
    func bluRayPackageKeyGroupsDiscStreams() {
        let fate = "劇場版「Fate／stay night [Heaven's Feel]」 Ⅱ.lost butterfly 2019 1080P Blu-ray AVC DTS-HD MA 5.1-SweetDreamDay/BDMV/STREAM"
        let first = MediaNameParser.bluRayPackageKey(relativePath: "\(fate)/00000.m2ts")
        let second = MediaNameParser.bluRayPackageKey(relativePath: "\(fate)/00001.m2ts")
        #expect(first != nil)
        #expect(first == second)
        #expect(MediaNameParser.bluRayPackageTitle(relativePath: "\(fate)/00001.m2ts")?
            .hasSuffix("SweetDreamDay") == true)

        // 多碟套装按碟分组，散片和 ISO 不参与分组
        let disc1 = MediaNameParser.bluRayPackageKey(relativePath: "Gone.with.the.Wind.1939/Disc 1/BDMV/STREAM/00003.m2ts")
        let disc2 = MediaNameParser.bluRayPackageKey(relativePath: "Gone.with.the.Wind.1939/Disc 2/BDMV/STREAM/00027.m2ts")
        #expect(disc1 != nil && disc2 != nil && disc1 != disc2)
        #expect(MediaNameParser.bluRayPackageKey(relativePath: "电影/1917 逆战救兵 2019.iso") == nil)
        #expect(MediaNameParser.bluRayPackageKey(relativePath: "The.Show.S01E01.mkv") == nil)
    }

    @Test("Episode parsing and season detection should match common release names")
    func mediaNameParserEpisodeInfo() {
        let parsed = MediaNameParser.parseEpisodeInfo(from: "The.Show.S02E11.2160p.mkv", fallbackIndex: 0)
        #expect(parsed.isTVShow)
        #expect(parsed.season == 2)
        #expect(parsed.episode == 11)

        let partDescriptor = MediaNameParser.parseEpisodeDescriptor(from: "Show.S01E01.Part1.2160p.WEB-DL.mkv", fallbackIndex: 0)
        #expect(partDescriptor.segmentIndex == 1)
        #expect(partDescriptor.segmentLabel == "Part 1")
        #expect(partDescriptor.variantTitle == nil)
        #expect(partDescriptor.displayName == "第 1 季 第 1 集 · Part 1")

        let variantDescriptor = MediaNameParser.parseEpisodeDescriptor(from: "Show.S01E01.导师版.1080p.WEB-DL.mkv", fallbackIndex: 0)
        #expect(variantDescriptor.segmentIndex == nil)
        #expect(variantDescriptor.variantTitle == "导师版")
        #expect(variantDescriptor.displayName == "第 1 季 第 1 集 · 导师版")

        let hybridDescriptor = MediaNameParser.parseEpisodeDescriptor(from: "Show.S01E01.初舞台.Part2.2160p.WEB-DL.mkv", fallbackIndex: 0)
        #expect(hybridDescriptor.segmentIndex == 2)
        #expect(hybridDescriptor.variantTitle == "初舞台")
        #expect(hybridDescriptor.displayName == "第 1 季 第 1 集 · 初舞台 · Part 2")

        let seasonFromPath = MediaNameParser.parsePreferredSeason(from: "/TV/The Show/Season 03/episode.mkv")
        #expect(seasonFromPath == 3)
        #expect(MediaNameParser.isLikelyTVEpisodePath("/TV/The.Show.S02E11.2160p.mkv"))

        let gintamaPath = "Gintama.S01-11.2006.1080p.Hami.WEB-DL.H264.AAC-HHWEB/Season 02/Gintama.S02E45.2007.1080p.Hami.WEB-DL.H264.AAC-HHWEB.mkv"
        let resolvedSeason = MediaNameParser.resolvePreferredSeason(
            from: gintamaPath,
            fileName: "Gintama.S02E45.2007.1080p.Hami.WEB-DL.H264.AAC-HHWEB.mkv"
        )
        #expect(resolvedSeason == 1)
        let gintamaMetadata = MediaNameParser.extractSearchMetadata(from: gintamaPath)
        #expect(gintamaMetadata.foreignTitle == "Gintama")
        #expect(gintamaMetadata.year == "2006")
        let gintamaSeasonFileMetadata = MediaNameParser.extractSearchMetadata(from: "Gintama.S02E45.2007.1080p.Hami.WEB-DL.H264.AAC-HHWEB.mkv")
        #expect(gintamaSeasonFileMetadata.year == "2007")

        let orderedNames = [
            "Show.S01E01.Part1.2160p.WEB-DL.mkv",
            "Show.S01E01.Part2.2160p.WEB-DL.mkv",
            "Show.S01E01.mkv",
            "Show.S01E01.导师版.1080p.WEB-DL.mkv",
            "Show.S01E02.mkv"
        ]
        let shuffled = [
            orderedNames[3],
            orderedNames[1],
            orderedNames[4],
            orderedNames[0],
            orderedNames[2]
        ]
        let sorted = shuffled.enumerated().sorted {
            MediaNameParser.episodeSortKey(for: $0.element, fallbackIndex: $0.offset) <
            MediaNameParser.episodeSortKey(for: $1.element, fallbackIndex: $1.offset)
        }.map(\.element)
        #expect(sorted == orderedNames)
    }

    @Test("Legacy WebDAV auth config decoder supports JSON and colon formats")
    func webDAVLegacyCredentialDecode() {
        let store = WebDAVCredentialStore.shared

        let json = #"{"username":"alice","password":"secret"}"#
        let jsonCredential = store.decodeLegacyCredential(from: json)
        #expect(jsonCredential?.username == "alice")
        #expect(jsonCredential?.password == "secret")

        let colonCredential = store.decodeLegacyCredential(from: "bob:pass123")
        #expect(colonCredential?.username == "bob")
        #expect(colonCredential?.password == "pass123")
    }

    @Test("Subtitle language labels should normalize BCP-47 language codes")
    func subtitleLanguageLabelNormalization() {
        #expect(MPVPlayerManager.translatedLanguageLabel("zh-Hans") == "🇨🇳 中文")
        #expect(MPVPlayerManager.translatedLanguageLabel("ZH_HANT") == "🇨🇳 中文")
        #expect(MPVPlayerManager.translatedLanguageLabel("en-US") == "🇺🇸 英语")
        #expect(MPVPlayerManager.translatedLanguageLabel("ja-JP") == "🇯🇵 日语")
    }

    @Test("Subtitle auto selection should prefer Chinese tracks over English")
    func subtitleAutoSelectionPrefersChineseTracks() {
        let tracks: [(id: Int64, lang: String, title: String)] = [
            (3, "eng", "English"),
            (1, "zh-Hans", "简体"),
            (2, "zh-Hant", "繁體")
        ]

        #expect(MPVPlayerManager.preferredSubtitleId(defaultSub: "chi", subtitleTracks: tracks) == 1)
        #expect(MPVPlayerManager.preferredSubtitleId(defaultSub: "eng", subtitleTracks: tracks) == 3)
        #expect(MPVPlayerManager.preferredSubtitleId(defaultSub: "no", subtitleTracks: tracks) == nil)

        let unknownTracks: [(id: Int64, lang: String, title: String)] = [
            (10, "", ""),
            (11, "und", ""),
            (12, "", "PGS")
        ]
        #expect(MPVPlayerManager.preferredSubtitleId(defaultSub: "chi", subtitleTracks: unknownTracks) == 12)
        #expect(MPVPlayerManager.preferredSubtitleId(defaultSub: "eng", subtitleTracks: unknownTracks) == 12)
        #expect(MPVPlayerManager.preferredSubtitleId(defaultSub: "no", subtitleTracks: unknownTracks) == nil)
    }

    @Test("MediaLibraryManager DB integration: fetch filters direct + rematch cleans fake movie")
    func mediaLibraryManagerDatabaseIntegration() async throws {
        let dbURL = makeTempDBURL()
        defer { cleanupDBFiles(at: dbURL) }

        let dbQueue = try DatabaseQueue(path: dbURL.path)
        do {
            try await prepareTestSchema(on: dbQueue)
        } catch {
            Issue.record("prepareTestSchema failed: \(error.localizedDescription)")
            return
        }

        do {
            try await dbQueue.write { db in
                try db.execute(
                    sql: "INSERT INTO mediaSource (id, name, protocolType, baseUrl) VALUES (?, ?, ?, ?)",
                    arguments: [1, "本地源", "local", "/tmp/library"]
                )
                try db.execute(sql: "INSERT INTO movie (id, title, isLocked) VALUES (?, ?, 0)", arguments: [1001, "DirectOnly"])
                try db.execute(sql: "INSERT INTO movie (id, title, isLocked) VALUES (?, ?, 0)", arguments: [1002, "ScannedMovie"])
                try db.execute(sql: "INSERT INTO movie (id, title, isLocked) VALUES (?, ?, 0)", arguments: [-100, "FakeMovie"])
                try db.execute(sql: "INSERT INTO movie (id, title, isLocked) VALUES (?, ?, 0)", arguments: [2001, "RealMovie"])
                try db.execute(
                    sql: """
                    INSERT INTO videoFile (id, sourceId, relativePath, fileName, mediaType, movieId, playProgress, duration)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: ["vf-direct", 1, "direct.mov", "direct.mov", "direct", 1001, 0.0, 0.0]
                )
                try db.execute(
                    sql: """
                    INSERT INTO videoFile (id, sourceId, relativePath, fileName, mediaType, movieId, playProgress, duration)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: ["vf-movie", 1, "movie.mkv", "movie.mkv", "movie", 1002, 0.0, 0.0]
                )
                try db.execute(
                    sql: """
                    INSERT INTO videoFile (id, sourceId, relativePath, fileName, mediaType, movieId, episodeId, playProgress, duration)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: ["vf-unmatched", 1, "unknown.mkv", "unknown.mkv", "unmatched", -100, nil, 0.0, 0.0]
                )
            }
        } catch {
            Issue.record("seed data write failed: \(error.localizedDescription)")
            return
        }

        let manager = MediaLibraryManager(dbQueue: dbQueue)
        let movies: [Movie]
        do {
            movies = try manager.fetchAllMovies()
        } catch {
            Issue.record("fetchAllMovies failed: \(error.localizedDescription)")
            return
        }
        let ids = Set(movies.compactMap(\.id))
        #expect(ids.contains(1002))
        #expect(!ids.contains(1001))

        do {
            try manager.updateVideoFileMatch(fileId: "vf-unmatched", newTMDBMovieId: 2001)
        } catch {
            Issue.record("updateVideoFileMatch failed: \(error.localizedDescription)")
            return
        }

        let fileAfter: VideoFile?
        do {
            fileAfter = try await dbQueue.read { db in
                try VideoFile.fetchOne(db, key: "vf-unmatched")
            }
        } catch {
            Issue.record("load updated file failed: \(error.localizedDescription)")
            return
        }
        #expect(fileAfter?.mediaType == "movie")
        #expect(fileAfter?.movieId == 2001)
        #expect(fileAfter?.episodeId == nil)

        let fakeMovie: Movie?
        do {
            fakeMovie = try await dbQueue.read { db in
                try Movie.fetchOne(db, key: -100)
            }
        } catch {
            Issue.record("load fake movie failed: \(error.localizedDescription)")
            return
        }
        #expect(fakeMovie == nil)
    }

    @Test("Visible library and continue-watching should ignore disabled media sources")
    func enabledSourceVisibilityFiltering() async throws {
        let dbURL = makeTempDBURL()
        defer { cleanupDBFiles(at: dbURL) }

        let dbQueue = try DatabaseQueue(path: dbURL.path)
        try await prepareTestSchema(on: dbQueue)

        try await dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO mediaSource (id, name, protocolType, baseUrl, isEnabled, disabledAt)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [1, "启用源", "local", "/tmp/enabled", true, nil]
            )
            try db.execute(
                sql: """
                INSERT INTO mediaSource (id, name, protocolType, baseUrl, isEnabled, disabledAt)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [2, "停用源", "local", "/tmp/disabled", false, Date().timeIntervalSince1970]
            )
            try db.execute(sql: "INSERT INTO movie (id, title, isLocked) VALUES (?, ?, 0)", arguments: [101, "Enabled Movie"])
            try db.execute(sql: "INSERT INTO movie (id, title, isLocked) VALUES (?, ?, 0)", arguments: [102, "Disabled Movie"])
            try db.execute(
                sql: """
                INSERT INTO videoFile (id, sourceId, relativePath, fileName, mediaType, movieId, playProgress, duration)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: ["vf-enabled", 1, "enabled.mkv", "enabled.mkv", "movie", 101, 10.0, 100.0]
            )
            try db.execute(
                sql: """
                INSERT INTO videoFile (id, sourceId, relativePath, fileName, mediaType, movieId, playProgress, duration)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: ["vf-disabled", 2, "disabled.mkv", "disabled.mkv", "movie", 102, 10.0, 100.0]
            )
        }

        let manager = MediaLibraryManager(dbQueue: dbQueue)
        let movies = try manager.fetchAllMovies()
        let movieIDs = Set(movies.compactMap(\.id))
        #expect(movieIDs == Set([101]))

        let visibleContinueWatching = try await dbQueue.read { db in
            try Movie.fetchVisibleContinueWatching(in: db)
        }
        #expect(Set(visibleContinueWatching.compactMap(\.id)) == Set([101]))

        let disabledFiles = try await dbQueue.read { db in
            try VideoFile.fetchVisibleFiles(movieId: 102, in: db)
        }
        #expect(disabledFiles.isEmpty)
    }

    @Test("Scan should surface files whose title cannot be extracted after scrape candidates")
    func scanSurfacesUnidentifiedFilesWithoutAutoScrape() async throws {
        let dbURL = makeTempDBURL()
        defer { cleanupDBFiles(at: dbURL) }

        let libraryRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("omniplay-unidentified-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: libraryRoot) }

        let showDirectory = libraryRoot.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: showDirectory, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 32).write(to: showDirectory.appendingPathComponent("S01E01.mp4"))

        let dbQueue = try DatabaseQueue(path: dbURL.path)
        try await prepareTestSchema(on: dbQueue)
        try await dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO mediaSource (id, name, protocolType, baseUrl) VALUES (?, ?, ?, ?)",
                arguments: [77, "本地源", "local", libraryRoot.path]
            )
        }

        let source = MediaSource(
            id: 77,
            name: "本地源",
            protocolType: MediaSourceProtocol.local.rawValue,
            baseUrl: libraryRoot.path,
            authConfig: nil
        )
        let manager = MediaLibraryManager(dbQueue: dbQueue)
        let counter = AsyncCounter()

        let result = await manager.scanLocalSourceWithResult(source) { _ in
            await counter.increment()
        }

        let visibleMovies = try manager.fetchAllMovies()
        let files = try await dbQueue.read { db in
            try VideoFile.filter(Column("sourceId") == 77).fetchAll(db)
        }
        let callbackCount = await counter.value

        #expect(result.isSuccess)
        #expect(result.insertedCount == 1)
        #expect(callbackCount == 0)
        #expect(visibleMovies.count == 1)
        #expect(visibleMovies.first?.title == "Show")
        #expect(visibleMovies.first?.isLocked == true)
        #expect(files.first?.mediaType == "movie")
    }

    @Test("Scan can defer unidentified files until scraping phase completes")
    func scanDefersUnidentifiedFilesUntilAfterScrapePhase() async throws {
        let dbURL = makeTempDBURL()
        defer { cleanupDBFiles(at: dbURL) }

        let libraryRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("omniplay-deferred-unidentified-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: libraryRoot) }

        let showDirectory = libraryRoot.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: showDirectory, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 32).write(to: showDirectory.appendingPathComponent("S01E01.mp4"))

        let dbQueue = try DatabaseQueue(path: dbURL.path)
        try await prepareTestSchema(on: dbQueue)
        try await dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO mediaSource (id, name, protocolType, baseUrl) VALUES (?, ?, ?, ?)",
                arguments: [78, "本地源", "local", libraryRoot.path]
            )
        }

        let source = MediaSource(
            id: 78,
            name: "本地源",
            protocolType: MediaSourceProtocol.local.rawValue,
            baseUrl: libraryRoot.path,
            authConfig: nil
        )
        let manager = MediaLibraryManager(dbQueue: dbQueue)
        let counter = AsyncCounter()

        let result = await manager.scanLocalSourceWithResult(source, deferUnidentifiedGroups: true) { _ in
            await counter.increment()
        }

        let moviesBeforeInsert = try manager.fetchAllMovies()
        let filesBeforeInsert = try await dbQueue.read { db in
            try VideoFile.filter(Column("sourceId") == 78).fetchAll(db)
        }
        let callbackCount = await counter.value

        #expect(result.isSuccess)
        #expect(result.insertedCount == 0)
        #expect(callbackCount == 0)
        #expect(moviesBeforeInsert.isEmpty)
        #expect(filesBeforeInsert.isEmpty)

        let insertedCount = await manager.insertDeferredUnidentifiedMedia(from: [result])
        let visibleMovies = try manager.fetchAllMovies()
        let files = try await dbQueue.read { db in
            try VideoFile.filter(Column("sourceId") == 78).fetchAll(db)
        }

        #expect(insertedCount == 1)
        #expect(visibleMovies.count == 1)
        #expect(visibleMovies.first?.title == "Show")
        #expect(visibleMovies.first?.isLocked == true)
        #expect(files.first?.mediaType == "movie")
    }

    @Test("Expired disabled source cleanup should purge files and keep source row")
    func expiredDisabledSourceCleanup() async throws {
        let dbURL = makeTempDBURL()
        defer { cleanupDBFiles(at: dbURL) }

        let dbQueue = try DatabaseQueue(path: dbURL.path)
        try await prepareTestSchema(on: dbQueue)

        let expiredTimestamp = Date().timeIntervalSince1970 - 90_000
        let thumbURL = ThumbnailManager.shared.thumbDirectory.appendingPathComponent("vf-expired.jpg")
        try? Data("thumb".utf8).write(to: thumbURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: thumbURL) }

        try await dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO mediaSource (id, name, protocolType, baseUrl, isEnabled, disabledAt)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [11, "已停用源", "local", "/tmp/expired", false, expiredTimestamp]
            )
            try db.execute(sql: "INSERT INTO movie (id, title, isLocked) VALUES (?, ?, 0)", arguments: [501, "Expired Movie"])
            try db.execute(
                sql: """
                INSERT INTO videoFile (id, sourceId, relativePath, fileName, mediaType, movieId, playProgress, duration)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: ["vf-expired", 11, "expired.mkv", "expired.mkv", "movie", 501, 0.0, 0.0]
            )
        }

        let manager = MediaLibraryManager(dbQueue: dbQueue)
        try manager.cleanupExpiredDisabledSources(retention: 60)

        let sourceAfter = try await dbQueue.read { db in
            try MediaSource.fetchOne(db, key: 11)
        }
        let fileAfter = try await dbQueue.read { db in
            try VideoFile.fetchOne(db, key: "vf-expired")
        }
        let movieAfter = try await dbQueue.read { db in
            try Movie.fetchOne(db, key: 501)
        }

        #expect(sourceAfter != nil)
        #expect(sourceAfter?.isEnabled == false)
        #expect(fileAfter == nil)
        #expect(movieAfter == nil)
        #expect(FileManager.default.fileExists(atPath: thumbURL.path) == false)
    }

    private func prepareTestSchema(on dbQueue: DatabaseQueue) async throws {
        try await dbQueue.write { db in
            try db.create(table: "mediaSource") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("protocolType", .text).notNull()
                t.column("baseUrl", .text).notNull()
                t.column("authConfig", .text)
                t.column("isEnabled", .boolean).notNull().defaults(to: true)
                t.column("disabledAt", .double)
            }
            try db.create(table: "movie") { t in
                t.primaryKey("id", .integer)
                t.column("title", .text).notNull()
                t.column("releaseDate", .text)
                t.column("overview", .text)
                t.column("posterPath", .text)
                t.column("voteAverage", .double)
                t.column("isLocked", .boolean).notNull().defaults(to: false)
                t.column("directors", .text)
                t.column("casts", .text)
            }
            try db.create(table: "tvShow") { t in
                t.primaryKey("id", .integer)
                t.column("title", .text).notNull()
                t.column("posterPath", .text)
                t.column("voteAverage", .double)
                t.column("isLocked", .boolean).notNull().defaults(to: false)
            }
            try db.create(table: "categoryFolder") { t in
                t.primaryKey("id", .text)
                t.column("kind", .text).notNull()
                t.column("name", .text).notNull()
                t.column("posterPath", .text)
                t.column("updatedAt", .double)
            }
            try db.create(table: "personProfile") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("tmdbPersonId", .integer)
                t.column("photoPath", .text)
                t.column("filmographyJson", .text)
                t.column("updatedAt", .double)
            }
            try db.create(table: "videoFile") { t in
                t.primaryKey("id", .text)
                t.column("sourceId", .integer).notNull().references("mediaSource", onDelete: .cascade)
                t.column("relativePath", .text).notNull()
                t.column("fileName", .text).notNull()
                t.column("mediaType", .text).notNull()
                t.column("movieId", .integer).references("movie", onDelete: .setNull)
                t.column("episodeId", .integer).references("tvShow", onDelete: .setNull)
                t.column("playProgress", .double).notNull().defaults(to: 0.0)
                t.column("duration", .double).notNull().defaults(to: 0.0)
                t.column("fileSize", .integer).notNull().defaults(to: 0)
                t.column("lastPlayedAt", .double)
            }
            // 期望结构交给自愈补齐：以后再加列，这份夹具不用再手动跟
            try AppDatabase.healSchemaGaps(db)
        }
    }

    @Test("Poster image loader downsamples and only deletes files that are really broken")
    func posterImageLoaderDownsamplesAndHealsBrokenFiles() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("omniplay-poster-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let posterURL = directory.appendingPathComponent("poster.jpg")
        try jpegData(width: 1200, height: 1600).write(to: posterURL)

        let scaled = await PosterImageLoader.shared.image(at: posterURL)
        #expect(scaled != nil)
        // 只解到显示尺寸：1200x1600 应被压成长边 640，而不是整图喂给主线程。
        #expect(max(scaled?.width ?? 0, scaled?.height ?? 0) == Int(PosterImageLoader.displayMaxPixelSize))
        #expect(min(scaled?.width ?? 0, scaled?.height ?? 0) == 480)
        #expect(PosterImageLoader.shared.cachedImage(for: posterURL) != nil)

        // 内容不是图片：删掉，让上层重新下载。
        let brokenURL = directory.appendingPathComponent("broken.jpg")
        try Data("not an image".utf8).write(to: brokenURL)
        #expect(await PosterImageLoader.shared.image(at: brokenURL) == nil)
        #expect(!FileManager.default.fileExists(atPath: brokenURL.path))
    }

    @Test("SMB 挂载路径还原被 URL 转义的中文共享名")
    func smbMountPathCanonicalization() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("omniplay-smb-\(UUID().uuidString)", isDirectory: true)
        let share = root.appendingPathComponent("电影", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sharePath = share.path
        let escaped = try #require(sharePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
        #expect(escaped != sharePath)
        // 系统 NetFS 会把非 ASCII 挂载点转义返回，入库前得还原成真路径
        #expect(SMBSourceManager.canonicalMountPath(escaped) == sharePath)
        #expect(SMBSourceManager.canonicalMountPath("file://" + sharePath + "/") == sharePath)
        // 老库里存着的转义路径也要能扫、能正常显示
        #expect(MediaSourceProtocol.local.normalizedBaseURL(escaped) == sharePath)
        #expect(MediaSourceScanDiagnosticsFormatter.sanitizedEndpoint(from: escaped) == sharePath)

        // 还原后在盘上找不到的路径原样保留，名字里真带 % 的共享不会被改坏
        let missing = root.appendingPathComponent("缺失共享", isDirectory: true).path
        let escapedMissing = try #require(missing.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
        #expect(SMBSourceManager.canonicalMountPath(escapedMissing) == escapedMissing)
        #expect(MediaSourceProtocol.local.normalizedBaseURL(escapedMissing) == escapedMissing)
    }

    private func makeTempDBURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("omniplay-test-\(UUID().uuidString).sqlite")
    }

    private func cleanupDBFiles(at dbURL: URL) {
        let fm = FileManager.default
        let path = dbURL.path
        try? fm.removeItem(atPath: path)
        try? fm.removeItem(atPath: "\(path)-shm")
        try? fm.removeItem(atPath: "\(path)-wal")
    }

    private func jpegData(width: Int, height: Int) throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let data = rep.representation(using: .jpeg, properties: [:]) else {
            throw CocoaError(.formatting)
        }
        return data
    }
}

private actor AsyncCounter {
    private var storage = 0

    var value: Int { storage }

    func increment() {
        storage += 1
    }
}
