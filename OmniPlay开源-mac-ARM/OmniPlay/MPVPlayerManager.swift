import Foundation
import AppKit
import Combine
import QuartzCore
import Libmpv

extension Notification.Name {
    /// mpv 的图层盖在 SwiftUI 之上，指针只在画面上移动时 onContinuousHover 一次都收不到事件
    /// （点击能到，是因为 mouseDown 走的是响应链而不是 tracking area）。光标和控制条「动一下就回来」
    /// 这件事只能由出画的那块 NSView 自己报，所以发这个通知给播放页。
    static let omniPlayMPVPointerDidMove = Notification.Name("OmniPlayMPVPointerDidMove")
}

/// mpv 播完那一刻的属性并不可靠：keep-open 生效时还能读到结尾的 time-pos/duration，
/// bd:// 等源会直接回到 idle、两个值都读成 0。把「已经播完」的判断收成一个纯类型，
/// 让界面时间轴和退出时写库用的是同一个结论。
nonisolated struct PlaybackEndTracker {
    struct Observation {
        let duration: Double
        let timePos: Double
        let eofReason: String?
        let idleWithoutFile: Bool
        /// mpv 当前条目的文件名。自动切集时靠它认出「这条结尾是不是这个文件播出来的」。
        var currentFile: String? = nil
        /// 读属性时的 playlist-pos，用来区分「整表放完」和「正在换下一条」。
        var playlistPos: Int? = nil
    }

    private(set) var liveDuration: Double = 0
    private(set) var liveTimePos: Double = 0
    private(set) var endedDuration: Double = 0
    /// 记下播完那一刻的条目是谁：mpv 已经切到别的条目时，这份结尾账不能再往外发。
    private(set) var endedFile: String?
    private(set) var endedPlaylistPos: Int?
    private var observedFile: String?

    mutating func reset() { self = PlaybackEndTracker() }

    /// 同一个媒体文件的判定：去掉远程 URL 的 query，再只比路径最后一段。
    nonisolated static func mediaFileIdentity(_ value: String) -> String {
        var path = value
        if let queryIndex = path.firstIndex(of: "?") { path = String(path[..<queryIndex]) }
        path = path.removingPercentEncoding ?? path
        return (path as NSString).lastPathComponent.lowercased()
    }

    nonisolated static func isSameMediaFile(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        let left = mediaFileIdentity(lhs)
        return !left.isEmpty && left == mediaFileIdentity(rhs)
    }

    mutating func observe(_ observation: Observation) {
        let identity = Self.mediaFileIdentity(observation.currentFile ?? "")
        if !identity.isEmpty, identity != observedFile {
            // 引擎换条目了：上一集留下的时长、进度、结尾状态全部翻篇
            liveDuration = 0
            liveTimePos = 0
            endedDuration = 0
            endedFile = nil
            endedPlaylistPos = nil
        }
        observedFile = identity.isEmpty ? observedFile : identity

        let duration = observation.duration
        let timePos = observation.timePos
        if duration.isFinite && duration > 0 {
            liveDuration = duration
            // 又播回中间了（停在结尾后按播放会重头来），结尾状态作废
            if timePos.isFinite && timePos < duration - 1 {
                endedDuration = 0
                endedFile = nil
                endedPlaylistPos = nil
            }
        }
        if timePos.isFinite && timePos > 0 { liveTimePos = timePos }
        guard endedDuration == 0, liveDuration > 0 else { return }
        let reachedEnd = observation.eofReason == "eof"
            || (observation.idleWithoutFile && liveTimePos >= liveDuration - 5)
        guard reachedEnd else { return }
        endedDuration = liveDuration
        endedFile = observation.currentFile
        endedPlaylistPos = observation.playlistPos
    }

    /// 结尾值只交给「还在播当初那个条目」的读取方。
    ///
    /// 多文件播放表关了 keep-open，播完会自己切下一条：这时 filename 已经是下一集（或正空着
    /// 加载下一条），把上一集的片尾值发出去，下一集就会被当成已播完。整表放完是另一种情形：
    /// filename 被清空且 playlist-pos 落到 -1，那种情况仍然要按「看到结尾」算。
    func endedMark(forCurrentFile currentFile: String?, playlistPos: Int?) -> Double {
        guard endedDuration > 0 else { return 0 }
        let current = (currentFile ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty {
            if playlistPos == nil || playlistPos! < 0 { return endedDuration }
            return playlistPos == endedPlaylistPos ? endedDuration : 0
        }
        return Self.isSameMediaFile(current, endedFile) ? endedDuration : 0
    }
}

class MPVPlayerManager: ObservableObject {
    struct PlaybackEngineSnapshot {
        let playlistIndex: Int
        let timePos: Double
        let duration: Double
        let filename: String?
    }

    private struct TrackDescriptor: Equatable {
        let kind: String
        let language: String
        let title: String
        let codec: String
        let channels: String

        var signature: String {
            [kind, language, title, codec, channels]
                .map(Self.normalized)
                .joined(separator: "\u{1F}")
        }

        private nonisolated static func normalized(_ value: String) -> String {
            value
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
                .lowercased()
        }
    }

    private static let trackPreferenceDefaultsKey = "omniplay.trackPreferences.v1"
    private static let disabledSubtitlePreference = "__off__"

    // mpv 核心句柄。收播时在控制队列上销毁它，销毁前先把句柄从属性上摘走（takeMPVHandle），
    // 这样实例之后什么时候被释放都不会再碰已经销毁的核心。
    private var mpv: OpaquePointer?
    private let mpvHandleLock = NSLock()
    private let mpvControlQueue = DispatchQueue(label: "nan.omniplay.mpv.control")
    private let controlQueueKey = DispatchSpecificKey<Bool>()
    private var lastDrawablePointer: Int64?
    private var pendingDrawablePointer: Int64?
    // 控制队列上最后一次真正写进 mpv 的 wid 与图层像素尺寸。同一个图层、同一个尺寸再写一遍
    // wid，mpv 会当成图层换了，白重建一次视频输出（4K HDR 实测要一秒以上）；直开播放的全屏
    // 动画期间这类重复绑定能连着来五六次，时间轴和字幕就一起被钉在那几秒里。
    private var boundDrawablePointer: Int64?
    private var boundDrawablePixelSize: CGSize?
    private var retainedDrawableLayer: CAMetalLayer?
    // 直开播放：播放器先装进窗口把探测与缓冲跑起来，图层等全屏动画落定再绑（见 DirectPlayerHandoff）。
    // 期间来的绑定请求先攒着，落定时一次性补上，mpv 的视频输出就只按最终尺寸建一次。
    weak var drawableHandoff: DirectPlayerHandoff?
    private weak var deferredDrawableView: NSView?

    /// mpv 是否已经拿到图层在出画。还没绑图层时屏幕上根本没有画面，
    /// 尺寸变化不值得为它按一次暂停（直开播放等全屏动画落定期间就是这个状态）。
    var isRenderingVideoOutput: Bool { lastDrawablePointer != nil }
    private var isStopping = false
    private var isRebuildingVideoOutput = false
    // 窗口尺寸切换（拖拽、进出全屏）期间的自动暂停：等视频输出按新尺寸重建完成再自动续播
    private(set) var isRecoveringVideoGeometry = false
    private var geometryRecoveryGeneration = 0
    private var geometryRecoveryLoopRunning = false
    private var geometryRecoveryResumePlay = false
    private var geometryRecoveryReinitSeen = false
    private var geometryRecoveryMatchStreak = 0
    // 「必须看到 mpv 真的在出画」才放行（补绑图层起视频轨用），普通尺寸纠偏不需要
    private var geometryRecoveryRequireOutput = false
    private var geometryRecoveryMinHold: TimeInterval = 0.6
    private var geometryRecoveryArmedAt = Date.distantPast
    private var geometryRecoveryDeadline = Date.distantPast
    // 图层还没绑上就先按「无视频轨」加载，图层就绪后靠它把视频轨恢复回来。
    // 这两个都只在控制队列上读写：绑定和加载都在同一条串行队列上，判定才不会有先后 races。
    private var isDrawableBoundOnControlQueue = false
    private var pendingVideoTrackAfterDrawable: String?
    // 图层还没绑上就先「无视频轨 + 暂停」加载（见 loadFiles）。这条按住标记一直留到视频输出
    // 真的就位才清，中途任何放行路径（没视频轨、超时、用户自己按了播放）都靠它收口。
    private var isAwaitingDeferredVideoStart = false
    private var deferredVideoStartWatchdog: DispatchWorkItem?
    private var loadIssuedAt: Date?
    private var playbackActivity: NSObjectProtocol?
    
    @Published var isPlaying = false {
        didSet {
            guard isPlaying != oldValue else { return }
            updatePlaybackActivity()
        }
    }
    @Published var position: Float = 0.0
    // Cached on the main thread by the state poll. Reading mpv synchronously
    // from SwiftUI can observe a transient zero/NaN while a file is loading or
    // after a seek, which makes the playback timeline appear stuck.
    @Published private(set) var currentTimePosition: Double = 0.0
    @Published var currentTime: String = "00:00"
    @Published var remainingTime: String = "00:00"
    @Published var currentSubtitleSize: Int = 16
    @Published var currentFilename: String = ""
    @Published var currentPlaylistIndex: Int = 0
    @Published var audioTrackNames: [String] = ["默认音轨"]
    @Published var subtitleNames: [String] = ["默认字幕"]
    @Published var drawableBindVersion: Int = 0
    
    // 🌟 新增：追踪当前正在播放的真实轨道 ID，用来在菜单打对号！
    @Published var activeAudioId: Int64 = -1
    @Published var activeSubtitleId: Int64 = -1
    
    // 🌟 Phase 2 新增：时间轴延迟 (秒，正数代表字幕调早，负数代表调晚)
    @Published var subtitleDelay: Double = 0.0
    
    var audioTrackIds: [Int64] = []
    var subtitleIds: [Int64] = []
    private var audioTrackDescriptors: [TrackDescriptor] = []
    private var subtitleTrackDescriptors: [TrackDescriptor] = []
    private var currentTrackPreferenceKey: String?
    private var lastTrackCount: Int64 = 0
    // 同目录同名外挂字幕（.sup/.srt/.ass/…）：mpv 自带的自动加载在 init 里关掉了
    // （`sub-auto=no`），直开和库里播放都由我们挂。按「播放表下标 + 文件」记一次，
    // 免得每轮轮询重复 sub-add。
    private var playlistURLsForSidecars: [URL] = []
    private var sidecarSignatureForCurrentFile: String?
    private var hasAppliedDefaultSubtitleForCurrentLoad = false
    private var hasUserSelectedSubtitleTrack = false
    private var timer: Timer?
    private var isPollingState = false
    private var pendingInitialSeekPosition: Double?
    private var pendingInitialSeekFilename: String?
    private var pendingInitialSeekAttempts = 0
    private var pendingInitialSeekDeadline: Date?
    private let initialSeekTimeout: TimeInterval = 8.0
    // mpv applies pause changes asynchronously. Keep the button responsive
    // until the next poll observes the same engine state.
    private var pendingIsPlayingOverride: (value: Bool, until: Date)?
    var duration: Double = 0.0
    // 只在 mpvControlQueue 上读写：播完时引擎属性会读成 0，需要它给出确定结论。
    private var playbackEndTracker = PlaybackEndTracker()
    
    /// 出画的 NSView 在指针移动时调它（已经在那块视图里节流过了）。
    /// 通知带 object = 自己，播放页据此只认自己这台播放器。
    func reportPointerActivity() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: .omniPlayMPVPointerDidMove, object: self)
        }
    }

    private func log(_ message: String) {
        print("[MPVPlayerManager] \(message)")
    }

    // MARK: - 卡顿体检
    // 「一卡一卡」有两种完全相反的成因：喂数据的网络跟不上（缓冲被抽干），或者解码跟不上
    // （2160p HEVC 10-bit 在部分 Intel 机器上没有硬件解码）。修法南辕北辙，先把卡住那一刻的
    // 现场记下来：缓存还剩多少提前量、走的是硬解还是软解。
    private var healthTimePos: Double = -1
    private var healthAdvanceAt = Date()
    private var healthStallLogged = false
    private enum DecodeProbeStage { case pending, triedCopyFallback, settled }
    private var decodeProbeStage: DecodeProbeStage = .pending
    private var decodeProbeDeadline = Date.distantFuture

    /// 只能在控制队列上用：换片时清掉上一部的体检现场。
    private func resetPlaybackHealthProbes() {
        healthTimePos = -1
        healthAdvanceAt = Date()
        healthStallLogged = false
        decodeProbeStage = .pending
        decodeProbeDeadline = Date().addingTimeInterval(20)
    }

    // MARK: - 进度条稳定
    // 尾部 Cues 索引丢掉的 MKV（外置盘拷贝丢块最常见）一次定位要线性扫几秒，期间 mpv 报的
    // time-pos 会在几个位置之间来回跳；demuxer 内部重同步时也会突然前窜。这些值直接发给 UI
    // 就成了「进度异常跳转」。所以：引擎说它在 seek 就冻住显示位置，seek 完先无条件认一次，
    // 其余时间超过正常推进量级的跳变要连续两轮站得住才上屏。只影响显示，引擎该去哪还去哪。
    private var lastPublishedTimePos: Double = 0
    private var pendingTimePos: Double?
    private var pendingTimePosHits = 0
    private var acceptNextTimePos = true
    private var engineSeekStartedAt: Date?
    /// 卡死的定位也不能把进度条永久钉住，超过这个时长就照常发布引擎给的值。
    private let engineSeekFreezeLimit: TimeInterval = 8

    /// 只能在主线程用：把引擎报的位置收敛成可以上屏的值。
    private func stableTimePos(rawTimePos: Double, isEngineSeeking: Bool) -> Double {
        let now = Date()
        if isEngineSeeking {
            let startedAt = engineSeekStartedAt ?? now
            engineSeekStartedAt = startedAt
            if now.timeIntervalSince(startedAt) < engineSeekFreezeLimit {
                return lastPublishedTimePos
            }
        } else if let startedAt = engineSeekStartedAt {
            engineSeekStartedAt = nil
            let took = now.timeIntervalSince(startedAt)
            if took >= 1.5 {
                log(String(format: "定位耗时 %.1fs：这个文件八成没有可用的 seek 索引", took))
            }
        }
        guard rawTimePos.isFinite, rawTimePos >= 0 else { return lastPublishedTimePos }
        if acceptNextTimePos {
            acceptNextTimePos = false
            pendingTimePos = nil
            pendingTimePosHits = 0
            lastPublishedTimePos = rawTimePos
            return rawTimePos
        }
        // 轮询间隔 0.25 秒，正常播放每轮也就走这么多；比这大一个量级的跳变先压一压
        if abs(rawTimePos - lastPublishedTimePos) > 1.5 {
            if let pending = pendingTimePos, abs(pending - rawTimePos) < 1.0 {
                pendingTimePosHits += 1
            } else {
                pendingTimePos = rawTimePos
                pendingTimePosHits = 1
            }
            if pendingTimePosHits < 2 {
                return lastPublishedTimePos
            }
        }
        pendingTimePos = nil
        pendingTimePosHits = 0
        lastPublishedTimePos = rawTimePos
        return rawTimePos
    }

    /// 只能在主线程用：换片时把进度条的账清干净，并从已知的起播位置继续记账。
    private func resetTimelineStability(seededPosition: Double) {
        lastPublishedTimePos = seededPosition
        pendingTimePos = nil
        pendingTimePosHits = 0
        acceptNextTimePos = true
        engineSeekStartedAt = nil
    }

    /// 我们自己发起的定位：下一次引擎报的位置无条件接受，别让稳定逻辑把正常跳转压掉。
    private func noteUserInitiatedSeek() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.acceptNextTimePos = true
            self.pendingTimePos = nil
            self.pendingTimePosHits = 0
        }
    }

    // MARK: - 容器体检
    // 「播得卡 + 进度乱跳」有两类完全相反的成因：播放器没喂饱，或者这个文件本身就不完整。
    // 后者在 exFAT 外置盘上尤其常见（大文件写丢块，落盘的是零），现场又没有任何提示，
    // 于是一律算到播放器头上。加载时顺手在后台量一下，把结论写进日志。
    private let integrityProbeLock = NSLock()
    private var integrityProbedPaths: Set<String> = []

    private func startContainerIntegrityProbe(for urls: [URL]) {
        let candidates = urls.filter {
            $0.isFileURL && ["mkv", "webm"].contains($0.pathExtension.lowercased())
        }
        guard !candidates.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            for url in candidates {
                self.integrityProbeLock.lock()
                let alreadyDone = self.integrityProbedPaths.contains(url.path)
                if !alreadyDone { self.integrityProbedPaths.insert(url.path) }
                self.integrityProbeLock.unlock()
                guard !alreadyDone else { continue }
                guard let report = ContainerIntegrityProbe.probe(url: url) else { continue }
                if report.looksIncomplete {
                    self.log(String(format: "容器体检：%@ —— %@；抽样中全零块占 %.1f%%（共 %d 处）。"
                                    + "这种文件的表现就是卡顿加进度乱跳，建议跟源文件重新拷贝一次并校验。",
                                    report.fileName,
                                    report.diagnosis,
                                    report.zeroRatio * 100,
                                    report.zeroBlocks))
                } else {
                    self.log(String(format: "容器体检：%@ —— 索引可用，抽样全零 %.1f%%",
                                    report.fileName, report.zeroRatio * 100))
                }
            }
        }
    }

    private func int64Property(_ mpv: OpaquePointer?, _ name: String) -> Int64? {
        var value: Int64 = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_INT64, &value) >= 0 ? value : nil
    }

    private func doubleProperty(_ mpv: OpaquePointer?, _ name: String) -> Double? {
        var value: Double = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &value) >= 0 ? value : nil
    }

    /// hwdec-current 只有真走硬件解码时才有值；读不到就是 mpv 悄悄退回软解了。
    private func decodeModeDescription(_ mpv: OpaquePointer?) -> String {
        guard let current = Self.stringProperty(mpv, "hwdec-current"), !current.isEmpty else {
            return "软件解码"
        }
        return current
    }

    /// 只能在控制队列上用：跟着 0.25 秒轮询顺手看一眼。只在真的在放的时候判卡顿，
    /// 暂停和加载期间 time-pos 本来就不动，别把那些当成卡。
    private func samplePlaybackHealth(_ mpv: OpaquePointer?) {
        var paused: Int32 = 0
        mpv_get_property(mpv, "pause", MPV_FORMAT_FLAG, &paused)
        guard paused == 0 else {
            // 暂停本来就不该有位移，别把这段静止算成卡顿
            healthAdvanceAt = Date()
            healthStallLogged = false
            probeDecodePath(mpv)
            return
        }
        let now = Date()
        guard let timePos = doubleProperty(mpv, "time-pos"), timePos.isFinite else { return }
        if timePos > healthTimePos + 0.05 {
            healthTimePos = timePos
            healthAdvanceAt = now
            healthStallLogged = false
        } else if !healthStallLogged, now.timeIntervalSince(healthAdvanceAt) >= 2.0 {
            healthStallLogged = true
            let ahead = doubleProperty(mpv, "demuxer-cache-time") ?? -1
            let width = int64Property(mpv, "video-params/w") ?? 0
            let height = int64Property(mpv, "video-params/h") ?? 0
            log(String(format: "播放停滞：time-pos=%.2f 已 %.1fs 没往前走；缓存提前量=%.1fs；解码=%@；编码=%@；画面=%ldx%ld",
                       timePos, now.timeIntervalSince(healthAdvanceAt), ahead,
                       decodeModeDescription(mpv), Self.stringProperty(mpv, "video-codec") ?? "未知",
                       width, height))
        }
        probeDecodePath(mpv)
    }

    /// 只能在控制队列上用：1080p 以上却只在软件解码时补试一次 videotoolbox-copy。
    /// 走 wid 嵌图层这条路时，零拷贝的 videotoolbox 有几率建不起来（mpv 会静默退回软解），
    /// copy 那条不依赖零拷贝；2160p HEVC 10-bit 一旦落到软解，Intel 机器基本就追不上实时。
    private func probeDecodePath(_ mpv: OpaquePointer?) {
        guard decodeProbeStage != .settled, let mpv else { return }
        if Date() > decodeProbeDeadline {
            decodeProbeStage = .settled
            return
        }
        guard let width = int64Property(mpv, "video-params/w"),
              let height = int64Property(mpv, "video-params/h"), width > 0, height > 0 else { return }
        let codec = Self.stringProperty(mpv, "video-codec") ?? "未知"
        let mode = decodeModeDescription(mpv)
        guard mode == "软件解码" else {
            decodeProbeStage = .settled
            log("解码路径：\(mode) \(width)x\(height) 编码=\(codec)")
            return
        }
        // 1080p 以下软解本来就够，不为它动解码器
        guard width * height >= 1920 * 1080 else {
            decodeProbeStage = .settled
            return
        }
        switch decodeProbeStage {
        case .pending:
            decodeProbeStage = .triedCopyFallback
            // mpv 的 hwdec 可以在运行中改，写失败就保持原样；把返回值记下来，
            // 下次报「还是卡」时能一眼看出这条补试有没有落地
            let setResult = mpv_set_property_string(mpv, "hwdec", "videotoolbox-copy")
            log("解码路径：\(width)x\(height) 编码=\(codec) 落在软件解码，补试 videotoolbox-copy result=\(setResult)")
        case .triedCopyFallback:
            decodeProbeStage = .settled
            if decodeModeDescription(mpv) == "软件解码" {
                log("解码路径：\(width)x\(height) 编码=\(codec) 仍是软件解码（VideoToolbox 起不来）。"
                    + "把「播放画质模式」切成「流畅优先」能省掉大量缩放开销，软解时更容易保住帧率。")
            } else {
                log("解码路径：\(width)x\(height) 编码=\(codec) 已改走 \(decodeModeDescription(mpv))")
            }
        case .settled:
            break
        }
    }

    private func traceLifecycle(_ message: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let queue = String(cString: __dispatch_queue_get_label(nil), encoding: .utf8) ?? "unknown"
        let thread = Thread.isMainThread ? "main" : "bg"
        print("[MPVLifecycle][\(formatter.string(from: Date()))][\(thread)][q:\(queue)] \(message)")
        fflush(stdout)
    }

    private func updatePlaybackActivity() {
        let applyActivityState = { [weak self] in
            guard let self else { return }
            if self.isPlaying {
                guard self.playbackActivity == nil else { return }
                self.playbackActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                    reason: "Video playback in OmniPlay"
                )
                self.traceLifecycle("playback activity started")
            } else if let activity = self.playbackActivity {
                ProcessInfo.processInfo.endActivity(activity)
                self.playbackActivity = nil
                self.traceLifecycle("playback activity ended")
            }
        }

        if Thread.isMainThread {
            applyActivityState()
        } else {
            DispatchQueue.main.async(execute: applyActivityState)
        }
    }
    
    var currentTimePos: Double {
        currentTimePosition
    }

    var playbackEngineSnapshot: PlaybackEngineSnapshot {
        let readSnapshot = { [weak self] in
            guard let self, let mpv = self.mpv else {
                // 没有句柄就没有当前条目：用 -1 表示「无当前项」，别让调用方误读成第 0 项
                return PlaybackEngineSnapshot(playlistIndex: -1, timePos: 0, duration: 0, filename: nil)
            }
            var timePos: Double = 0.0
            var dur: Double = 0.0
            var playlistPos: Int64 = 0
            mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &timePos)
            mpv_get_property(mpv, "duration", MPV_FORMAT_DOUBLE, &dur)
            mpv_get_property(mpv, "playlist-pos", MPV_FORMAT_INT64, &playlistPos)
            let filename = self.getMpvStringProperty("filename")
            var resolvedTimePos = timePos
            var resolvedDuration = dur
            // 只有当前条目还是播完那一个（或引擎已经清空当前条目）才补片尾值：
            // mpv 正在换下一条时补进来，会把没看的下一集写成已播。
            if resolvedDuration <= 0 {
                let endedMark = self.playbackEndTracker.endedMark(
                    forCurrentFile: filename, playlistPos: Int(playlistPos))
                if endedMark > 0 {
                    resolvedDuration = endedMark
                    resolvedTimePos = endedMark
                }
            }
            return PlaybackEngineSnapshot(
                // mpv 在整个播放列表放完后把 playlist-pos 置为 -1，原样透出才不会认错文件
                playlistIndex: Int(playlistPos),
                timePos: resolvedTimePos,
                duration: resolvedDuration,
                filename: filename
            )
        }

        if DispatchQueue.getSpecific(key: controlQueueKey) == true {
            return readSnapshot()
        }
        return mpvControlQueue.sync(execute: readSnapshot)
    }
    
    private func runOnControlQueue(_ block: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: controlQueueKey) == true {
            block()
        } else {
            mpvControlQueue.async(execute: block)
        }
    }

    /// 取走 mpv 句柄并清空属性：调用方从此独占核心并负责销毁它。
    private func takeMPVHandle() -> OpaquePointer? {
        mpvHandleLock.lock()
        defer { mpvHandleLock.unlock() }
        let handle = mpv
        mpv = nil
        return handle
    }

    private func mpvLoadArgument(for url: URL, stripUserInfo: Bool = false) -> String {
        if url.isFileURL {
            return url.path
        }
        if stripUserInfo,
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.user = nil
            components.password = nil
            return components.string ?? url.absoluteString
        }
        return url.absoluteString
    }

    private func mpvStringArgument(_ value: String, stripUserInfo: Bool = false) -> String {
        guard stripUserInfo,
              var components = URLComponents(string: value),
              let scheme = components.scheme,
              scheme.caseInsensitiveCompare("file") != .orderedSame else {
            return value
        }
        components.user = nil
        components.password = nil
        return components.string ?? value
    }

    private func mpvLogArgument(for url: URL) -> String {
        if url.isFileURL {
            return url.path
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.user = nil
        components.password = nil
        redactSensitiveQueryItems(in: &components)
        return components.string ?? url.absoluteString
    }

    private func mpvLogArgument(for value: String) -> String {
        guard var components = URLComponents(string: value),
              let scheme = components.scheme,
              scheme.caseInsensitiveCompare("file") != .orderedSame else {
            return value
        }
        components.user = nil
        components.password = nil
        redactSensitiveQueryItems(in: &components)
        return components.string ?? value
    }

    private func redactSensitiveQueryItems(in components: inout URLComponents) {
        guard let queryItems = components.queryItems else { return }
        components.queryItems = queryItems.map { item in
            let name = item.name.lowercased()
            if name == "x-plex-token" || name == "api_key" {
                return URLQueryItem(name: item.name, value: "<redacted>")
            }
            return item
        }
    }

    private func plexToken(from urls: [URL]) -> String? {
        for url in urls where !url.isFileURL {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            guard let token = components.queryItems?.first(where: {
                $0.name.caseInsensitiveCompare("X-Plex-Token") == .orderedSame
            })?.value?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
                continue
            }
            return token
        }
        return nil
    }

    private func embyCompatibleToken(from urls: [URL]) -> String? {
        for url in urls where !url.isFileURL {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            guard let token = components.queryItems?.first(where: {
                $0.name.caseInsensitiveCompare("api_key") == .orderedSame
            })?.value?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
                continue
            }
            return token
        }
        return nil
    }

    private func basicAuthorizationHeader(from urls: [URL]) -> String? {
        for url in urls where !url.isFileURL {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let username = components.user?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !username.isEmpty else {
                continue
            }
            let password = components.password ?? ""
            guard let data = "\(username):\(password)".data(using: .utf8) else { continue }
            return "Authorization: Basic \(data.base64EncodedString())"
        }
        return nil
    }

    @discardableResult
    private func applyRemotePlaybackHeaders(for urls: [URL]) -> Bool {
        if let header = basicAuthorizationHeader(from: urls) {
            mpv_set_property_string(mpv, "http-header-fields", header)
            log("applied Basic Authorization header for remote playback")
            return true
        }

        if let token = plexToken(from: urls) {
            let headers = [
                "X-Plex-Product: OmniPlay",
                "X-Plex-Version: 1.0",
                "X-Plex-Client-Identifier: omniplay-mac",
                "X-Plex-Device-Name: OmniPlay",
                "X-Plex-Platform: macOS",
                "X-Plex-Token: \(token)"
            ].joined(separator: ",")
            mpv_set_property_string(mpv, "http-header-fields", headers)
            log("applied Plex HTTP headers for remote playback")
            return false
        }

        if let token = embyCompatibleToken(from: urls) {
            let headers = [
                "X-Emby-Token: \(token)",
                "X-MediaBrowser-Token: \(token)"
            ].joined(separator: ",")
            mpv_set_property_string(mpv, "http-header-fields", headers)
            log("applied Jellyfin/Emby HTTP headers for remote playback")
            return false
        }

        mpv_set_property_string(mpv, "http-header-fields", "")
        return false
    }

    private func applyPlaybackQualityModeAsOption() {
        let mode = UserDefaults.standard.string(forKey: "playbackQualityMode") ?? "balanced"
        switch mode {
        case "smooth":
            mpv_set_option_string(mpv, "profile", "fast")
            mpv_set_option_string(mpv, "scale", "bilinear")
            mpv_set_option_string(mpv, "cscale", "bilinear")
            mpv_set_option_string(mpv, "video-sync", "audio")
        case "quality":
            mpv_set_option_string(mpv, "profile", "high-quality")
            mpv_set_option_string(mpv, "scale", "ewa_lanczossharp")
            mpv_set_option_string(mpv, "cscale", "ewa_lanczossoft")
            mpv_set_option_string(mpv, "video-sync", "display-resample")
        default:
            mpv_set_option_string(mpv, "profile", "gpu-hq")
            mpv_set_option_string(mpv, "scale", "spline36")
            mpv_set_option_string(mpv, "cscale", "spline36")
            mpv_set_option_string(mpv, "video-sync", "audio")
        }
    }

    private func applyPlaybackQualityModeAtRuntime() {
        let mode = UserDefaults.standard.string(forKey: "playbackQualityMode") ?? "balanced"
        switch mode {
        case "smooth":
            mpv_command_string(mpv, "apply-profile fast")
            mpv_set_property_string(mpv, "scale", "bilinear")
            mpv_set_property_string(mpv, "cscale", "bilinear")
            mpv_set_property_string(mpv, "video-sync", "audio")
        case "quality":
            mpv_command_string(mpv, "apply-profile high-quality")
            mpv_set_property_string(mpv, "scale", "ewa_lanczossharp")
            mpv_set_property_string(mpv, "cscale", "ewa_lanczossoft")
            mpv_set_property_string(mpv, "video-sync", "display-resample")
        default:
            mpv_command_string(mpv, "apply-profile gpu-hq")
            mpv_set_property_string(mpv, "scale", "spline36")
            mpv_set_property_string(mpv, "cscale", "spline36")
            mpv_set_property_string(mpv, "video-sync", "audio")
        }
    }
    
    init() {
        setenv("GC_DISABLE_GAMECONTROLLER", "1", 1)
        setenv("SDL_JOYSTICK_DISABLE", "1", 1)
        setenv("MVK_CONFIG_LOG_LEVEL", "0", 1)
        
        mpv = mpv_create()
        mpvControlQueue.setSpecific(key: controlQueueKey, value: true)
        mpv_set_option_string(mpv, "hwdec", "videotoolbox")
        applyPlaybackQualityModeAsOption()
        // 这套 libmpv 的 audio-buffer 默认只有 0.2 秒，暂停/恢复时音频输出来不及续上
        // 就是一下破音；播放器不需要低延迟，多给点余量换边界干净
        mpv_set_option_string(mpv, "audio-buffer", "0.5")
        // 指定音频输出顺序：走 AVFoundation，coreaudio 只作兜底。
        // 原因：libmpv 的 coreaudio 驱动在 CoreAudio 设备变动（插拔耳机、切默认输出、
        // 蓝牙耳机连断）时会在 HAL 的通知队列里回调 hotplug_cb，而它给监听器登记的
        // ao 上下文可能已经被拆掉（init/hotplug_init 各注册一次、只反注册一次），
        // 于是读 ao->log 解引用空指针直接 SIGSEGV。mpv 上游目前没修。
        mpv_set_option_string(mpv, "ao", "avfoundation,coreaudio")
        mpv_set_option_string(mpv, "target-colorspace-hint", "yes")
        mpv_set_option_string(mpv, "vo", "gpu-next")
        mpv_set_option_string(mpv, "gpu-api", "metal")
        mpv_set_option_string(mpv, "osc", "no")
        mpv_set_option_string(mpv, "osd-bar", "no")
        mpv_set_option_string(mpv, "osd-on-seek", "no")
        // 外挂字幕只由 applySidecarSubtitlesIfNeeded 来挂。这套 libmpv 的 `sub-auto` 默认是
        // exact，播 02.m2ts 时它自己就把同目录的 02.ass 挂了一遍，标题只剩去掉文件名前缀的
        // "ass"；我们再 sub-add 同一条，字幕菜单里就会出现两条一模一样的字幕。
        mpv_set_option_string(mpv, "sub-auto", "no")
        // 网络源的读缓存放宽：WebDAV 远程 ISO（走本机代理直读 m2ts）这类源要 6~10MB/s 才喂得饱
        // 2160p 原盘，公网抖动一下缓冲就抽干，看成片就是「顺一会儿卡一下」。mpv 默认只留
        // 100MiB 前置缓存，撑不过几次抖动；放到 256MiB（约 40 秒码流），把短时塌陷交给缓冲自己补。
        // 本地文件和挂载盘（NetFS WebDAV）也一并吃到这份缓存，挂载盘尤其靠它做预读。
        mpv_set_option_string(mpv, "cache", "yes")
        mpv_set_option_string(mpv, "demuxer-max-bytes", "256MiB")
        // 每次向底层协议要多一点：读得越碎，一次播放要发起的取数请求越多，网络源越吃亏
        mpv_set_option_string(mpv, "stream-buffer-size", "2MiB")
        
        // 🌟 核心升级：接管默认轨道优先级逻辑
        let defaultAudio = UserDefaults.standard.string(forKey: "defaultAudio") ?? "auto"
        if defaultAudio != "auto" { mpv_set_option_string(mpv, "alang", "\(defaultAudio),eng,chi") }
        
        let defaultSub = UserDefaults.standard.string(forKey: "defaultSub") ?? "chi"
        if defaultSub == "no" {
            mpv_set_option_string(mpv, "subs-fallback", "no")
        } else {
            // 简繁体中文全面兜底支持
            let subFallback = defaultSub == "chi"
                ? "zh-hans,zh-cn,zh-sg,chi,zho,zh,cmn,zh-hant,zh-tw,zh-hk,zh-mo,eng,en"
                : "eng,en,zh-hans,zh-cn,chi,zho,zh"
            mpv_set_option_string(mpv, "slang", subFallback)
        }
        
        mpv_initialize(mpv)
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.updatePlaybackState() }
    }

    deinit {
        timer?.invalidate()
        timer = nil
        if let activity = playbackActivity {
            ProcessInfo.processInfo.endActivity(activity)
            playbackActivity = nil
        }
        // stop() 已经把句柄摘走并在控制队列上销毁了，这里只会是空转；
        // 兜的是「从没走到 stop 就被释放」那种情况。
        guard let mpv = takeMPVHandle() else { return }
        // 播放页一拆，那层 CAMetalLayer 就没了，而 mpv 是按裸指针（wid）认它的。
        // 不销毁核心，MoltenVK 的 swapchain 还指着已释放的图层，下一次 GPU 完成回调
        // 就踩在脏内存上（崩溃点固定在 MVKCommandEncoder::finishQueries）。
        // 收的顺序：停播 → 摘掉视频输出 → 销毁核心，顺带不再漏一整个 mpv 实例。
        mpv_command_string(mpv, "stop")
        mpv_set_property_string(mpv, "vo", "null")
        mpv_terminate_destroy(mpv)
    }
    
    func setDrawable(_ view: NSView, force: Bool = false) {
        guard !isStopping else {
            traceLifecycle("setDrawable skipped because isStopping=true")
            return
        }
        log("setDrawable called view=\(type(of: view))")
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                self.setDrawable(view, force: force)
            }
            return
        }
        guard let layer = view.layer as? CAMetalLayer else { return }
        if let handoff = drawableHandoff, !handoff.isSettled {
            deferredDrawableView = view
            traceLifecycle("setDrawable 延后：等全屏动画落定再绑图层")
            return
        }
        let pointer = Unmanaged.passUnretained(layer).toOpaque()
        let wid = Int64(Int(bitPattern: pointer))
        retainedDrawableLayer = layer
        guard force || lastDrawablePointer != wid else { return }
        guard force || pendingDrawablePointer != wid else { return }
        pendingDrawablePointer = wid
        // 图层尺寸在主线程读：控制队列上那次「尺寸没变就别理」的判定要用它
        let targetPixelSize = Self.drawablePixelSize(layer)
        runOnControlQueue { [weak self] in
            guard let self else { return }
            guard let mpv = self.mpv else {
                DispatchQueue.main.async {
                    if self.pendingDrawablePointer == wid {
                        self.pendingDrawablePointer = nil
                    }
                }
                return
            }
            // force 的诉求是「尺寸可能变了，去核一遍」，不是「无条件再写一遍 wid」。
            // 全屏动画期间 enter-fullscreen / backing-scale / live-resize 会各自补几次重绑，
            // 图层和尺寸都没变时把它们挡在这里：mpv 每吃一次 wid 就重建一次视频输出。
            if self.isDrawableBoundOnControlQueue, self.boundDrawablePointer == wid,
               self.boundDrawablePixelSize == targetPixelSize {
                self.log("setDrawable 跳过：wid=\(wid) 已按 \(Int(targetPixelSize.width))x\(Int(targetPixelSize.height)) 绑好")
                DispatchQueue.main.async {
                    if self.pendingDrawablePointer == wid {
                        self.pendingDrawablePointer = nil
                    }
                    self.lastDrawablePointer = wid
                }
                return
            }
            var mutableWid = wid
            let result = mpv_set_property(mpv, "wid", MPV_FORMAT_INT64, &mutableWid)
            self.log("setDrawable wid=\(wid) result=\(result) 目标尺寸=\(Int(targetPixelSize.width))x\(Int(targetPixelSize.height))")
            if result >= 0 {
                self.isDrawableBoundOnControlQueue = true
                self.boundDrawablePointer = wid
                self.boundDrawablePixelSize = targetPixelSize
                // 账本和引擎实际状态认一个就行：视频轨还摘着就必须放回来。
                // 只认账本的话，起播时那次续播进度 seek 会顺手把账本清掉，
                // 结果图层绑上了、视频轨却没放回来，整场只有声音和黑屏。
                let vidBeforeBind = Self.stringProperty(mpv, "vid")
                if self.pendingVideoTrackAfterDrawable != nil
                    || (vidBeforeBind == "no" && !self.isRebuildingVideoOutput) {
                    self.pendingVideoTrackAfterDrawable = nil
                    // 先按暂停再放视频轨：mpv 建视频输出（建 swapchain、编 tone-mapping 着色器）
                    // 实测要一两秒，期间 time-pos 根本不动、字幕也不渲染。让引擎按着走，等它真的
                    // 开始出画再一起放行，声音、画面、字幕和进度条才在同一起跑线上。
                    self.armVideoOutputStartupGate(mpv: mpv)
                    mpv_set_property_string(mpv, "vid", "auto")
                    self.log("图层已绑定，补上视频轨（绑定前 vid=\(vidBeforeBind ?? "nil")）")
                }
            }
            DispatchQueue.main.async {
                if self.pendingDrawablePointer == wid {
                    self.pendingDrawablePointer = nil
                }
                if result >= 0 {
                    self.lastDrawablePointer = wid
                    self.drawableBindVersion += 1
                }
            }
        }
    }
    
    /// 全屏动画落定（或超时兜底）：补上之前延后的图层绑定。
    func allowDeferredDrawableBinding() {
        guard let view = deferredDrawableView else { return }
        deferredDrawableView = nil
        traceLifecycle("全屏动画落定，补绑图层")
        setDrawable(view, force: true)
    }

    /// 全屏与窗口来回切时，gpu-next 在「只有一层 CAMetalLayer、没有真窗口」这条嵌入路径上
    /// 只在视频输出初始化那一刻读一次图层尺寸：之后光改 drawableSize、甚至把同一个 wid 再设一遍
    /// 它都不理，于是退出全屏后仍按全屏尺寸出画（画面只剩一角），从小窗进全屏又只画左上角。
    /// 实测（libmpv 0.41 独立探针）只有让它真正经历一段「没有视频轨」的中间状态，重建时才会重新
    /// 读尺寸：所以 vid=no 和恢复轨道之间必须隔开一段真实时间，挨在一起会被 mpv 合成线程
    /// 当成「没变化」，等于什么都没做。
    /// 这段间隔只能异步等：在控制队列上 sleep 会连带堵住主线程的同步读（engineSnapshot 走
    /// mpvControlQueue.sync）和暂停命令，按空格就成了卡死。
    func reinitVideoOutput(reason: String) {
        reinitVideoOutput(reason: reason, attempt: 0)
    }

    private func reinitVideoOutput(reason: String, attempt: Int) {
        guard !isStopping, !isRebuildingVideoOutput, let layer = retainedDrawableLayer else { return }
        runOnControlQueue { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            let expected = Self.drawablePixelSize(layer)
            // mpv 还没画面（没加载、刚 eof）：没有需要纠偏的视频输出
            guard let rendered = Self.renderedOutputSize(mpv) else {
                // 图层明明绑上了却拿不到输出尺寸，八成是视频轨还摘着（延后绑图层时先按
                // 「无视频轨」打开）：就地补回轨道，别留下「有声音 + 黑屏」的一整场。
                if !self.isRebuildingVideoOutput, self.isDrawableBoundOnControlQueue,
                   Self.stringProperty(mpv, "vid") == "no" {
                    mpv_set_property_string(mpv, "vid", "auto")
                    self.log("重建视频输出 \(reason)：图层已绑但视频轨还摘着，补回 vid=auto")
                } else {
                    self.log("重建视频输出 \(reason) 跳过：mpv 暂无输出尺寸")
                }
                return
            }
            // 尺寸本来就对（刚 loadfile 完、或上一次重建已生效）就别白折腾一次解码器重建
            if abs(rendered.width - expected.width) <= 2, abs(rendered.height - expected.height) <= 2 {
                self.log("重建视频输出 \(reason) 跳过：mpv 输出已是 \(Int(rendered.width))x\(Int(rendered.height))")
                return
            }
            // 首次加载还没出画面时不重建：vid 写入是同步命令，会排在探测/解码后面把
            // 控制队列占住，主线程读进度就跟着转圈。等出画面再说。
            if Self.isStillLoading(mpv), attempt < 12 {
                self.log("重建视频输出 \(reason) 延后：还在加载（第\(attempt + 1)次）")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.reinitVideoOutput(reason: reason, attempt: attempt + 1)
                }
                return
            }
            self.beginGeometryRecoveryForRebuild(mpv: mpv, reason: reason)
            self.isRebuildingVideoOutput = true
            // 多视频轨的片子（画中画等）要把当前选的轨原样还回去，不能一律退回 auto
            let restore = Self.videoTrackSelectionValue(Self.currentVideoTrackProperty(mpv))
            let closedAt = Date()
            mpv_set_property_string(mpv, "vid", "no")
            self.log("重建视频输出 reason=\(reason) 先关视频轨 restore=\(restore) 图层=\(Int(expected.width))x\(Int(expected.height)) "
                + "mpv原输出=\(Int(rendered.width))x\(Int(rendered.height)) 关轨耗时=\(Int(Date().timeIntervalSince(closedAt) * 1000))ms")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                self.finishVideoOutputReinit(reason: reason, restore: restore, layer: layer, attempt: 1)
            }
        }
    }

    /// 重建的后半程：主线程坐实图层尺寸 → 控制队列确认 mpv 真的落到「无视频轨」再恢复轨道。
    /// 没落到就再等一拍，最多三次，避免两次写又被挤成一次「没变化」。
    private func finishVideoOutputReinit(reason: String, restore: String, layer: CAMetalLayer, attempt: Int) {
        DispatchQueue.main.async {
            guard !self.isStopping else {
                self.isRebuildingVideoOutput = false
                return
            }
            // 恢复轨道前重写一次图层尺寸：系统会在 resize 过程中把 drawableSize 短暂写成很小的值
            Self.reassertLayerGeometry(layer)
            self.runOnControlQueue {
                guard let mpv = self.mpv, !self.isStopping else {
                    self.isRebuildingVideoOutput = false
                    return
                }
                let observed = Self.currentVideoTrackProperty(mpv) == "no"
                if !observed && attempt < 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        self.finishVideoOutputReinit(reason: reason, restore: restore, layer: layer, attempt: attempt + 1)
                    }
                    return
                }
                let restoredAt = Date()
                let result = mpv_set_property_string(mpv, "vid", restore)
                self.log("重建视频输出 reason=\(reason) 恢复 observed=\(observed) attempt=\(attempt) result=\(result) "
                    + "恢复耗时=\(Int(Date().timeIntervalSince(restoredAt) * 1000))ms "
                    + "即时输出=\(Self.stringProperty(mpv, "osd-dimensions") ?? "<nil>")（重建是异步的，这一项稍后才更新）")
                self.isRebuildingVideoOutput = false
            }
        }
    }

    /// 窗口尺寸要变了（拖拽改大小、进出全屏）：正在播就先暂停，交给重建完成后自动续播。
    /// 原来是固定延时 0.5 秒就续播，比重建本身还早，等于先把错比例的画面放出来。
    func pauseForGeometryChange(reason: String) {
        guard !isStopping else { return }
        runOnControlQueue { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            if self.isRecoveringVideoGeometry {
                self.geometryRecoveryDeadline = Date().addingTimeInterval(4)
                return
            }
            self.armGeometryRecovery(mpv: mpv, reason: reason)
        }
    }

    /// 补绑图层后恢复视频轨专用：mpv 起视频输出要一两秒，期间 time-pos 不动、字幕也不出，
    /// 用户看到的就是「有声音有画面，进度条钉在原地，字幕过几秒才冒出来」。把引擎按住到
    /// mpv 真的开始出画（或超时），再连同 seek 一起放行，四项就同时起步。
    /// 只能在控制队列上调用。
    private func armVideoOutputStartupGate(mpv: OpaquePointer) {
        // 问轨道清单，别问 has-video / current-tracks/video/*：这一刻视频轨还摘着（vid=no），
        // 那份目录本来就是空的，会把所有片子都误判成「没有视频」。清单还没探测出来时按
        // 「有视频」处理，宁可多等一会儿，也别把不同步的那几秒放出去。
        guard hasPlayableVideoTrack(mpv) else {
            log("补绑图层起视频轨：容器里没有视频轨，不必等视频输出")
            releaseDeferredVideoStart(mpv: mpv, reason: "容器里没有视频轨")
            return
        }
        armGeometryRecovery(mpv: mpv, reason: "补绑图层起视频轨",
                            requireOutput: true, minHold: 0.2, holdSeconds: 2.5)
    }

    /// 图层一直没绑上（全屏通知丢了、handoff 没落定）时的兜底：别把片子永久按在暂停上。
    private func armDeferredVideoStartWatchdog() {
        deferredVideoStartWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isAwaitingDeferredVideoStart, !self.isStopping else { return }
            guard !self.isRecoveringVideoGeometry else {
                // 闸门已经在等出画了，它自带 2.5 秒兜底，这轮不抢它的活
                return
            }
            self.log("直开起播放行：图层迟迟没绑上，先放行")
            self.runOnControlQueue {
                self.releaseDeferredVideoStart(mpv: self.mpv, reason: "图层 4 秒没绑上")
            }
        }
        deferredVideoStartWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    /// 把「先暂停等图层与视频输出」那次按住放掉。只能在控制队列上调用。
    private func releaseDeferredVideoStart(mpv: OpaquePointer?, reason: String) {
        guard isAwaitingDeferredVideoStart else { return }
        isAwaitingDeferredVideoStart = false
        DispatchQueue.main.async {
            self.deferredVideoStartWatchdog?.cancel()
            self.deferredVideoStartWatchdog = nil
        }
        guard let mpv else { return }
        mpv_set_property_string(mpv, "pause", "no")
        DispatchQueue.main.async {
            self.pendingIsPlayingOverride = (true, Date().addingTimeInterval(0.75))
            self.isPlaying = true
        }
        log("直开起播放行：\(reason)")
    }

    private func trackListCount(_ mpv: OpaquePointer?) -> Int64 {
        var count: Int64 = 0
        mpv_get_property(mpv, "track-list/count", MPV_FORMAT_INT64, &count)
        return count
    }

    /// 只能在控制队列上用：引擎已经在放这条轨就别再写一遍 `sid`/`aid`。
    /// 重复写同一条字幕会让 mpv 把字幕解码器拆掉重建、libass 重新出一帧，
    /// 用户看到的就是「刚起播卡一下」。外挂字幕挂上之后紧跟来的那趟补选最容易踩到：
    /// `sub-add ... select` 已经把轨选上了，轨道数变化又触发一次按偏好补选。
    private func applyTrackSelection(_ mpv: OpaquePointer?, property: String, id: Int64, logLine: String? = nil) {
        var current: Int64 = -1
        if mpv_get_property(mpv, property, MPV_FORMAT_INT64, &current) == 0, current == id { return }
        mpv_set_property_string(mpv, property, id == -1 ? "no" : "\(id)")
        if let logLine {
            log(logLine)
        }
    }

    /// 只能在控制队列上用：取 `track-list` 指定区间里的字幕轨（id + 标题）
    private func subtitleTracks(in range: Range<Int64>, mpv: OpaquePointer?) -> [(id: Int64, title: String)] {
        var result: [(id: Int64, title: String)] = []
        for index in range where getMpvStringProperty("track-list/\(index)/type") == "sub" {
            let id = Int64(getMpvStringProperty("track-list/\(index)/id") ?? "") ?? -1
            result.append((id, getMpvStringProperty("track-list/\(index)/title") ?? ""))
        }
        return result
    }

    /// 只能在控制队列上用：按文件路径找出已经挂上的外挂字幕轨 id，没挂过返回 nil。
    /// mpv 的 `sub-auto`、手动「加载外置字幕」都可能先把同一个文件挂上，再 `sub-add` 一次
    /// 就会在字幕菜单里堆出两条同样的字幕。
    private func mountedSubtitleTrackId(_ mpv: OpaquePointer?, path: String) -> Int64? {
        let wanted = URL(fileURLWithPath: path).standardizedFileURL.path
        let count = trackListCount(mpv)
        guard count > 0 else { return nil }
        for index in 0..<count where getMpvStringProperty("track-list/\(index)/type") == "sub" {
            guard getMpvStringProperty("track-list/\(index)/external") == "yes",
                  let source = getMpvStringProperty("track-list/\(index)/external-filename"), !source.isEmpty,
                  URL(fileURLWithPath: source).standardizedFileURL.path == wanted else { continue }
            return Int64(getMpvStringProperty("track-list/\(index)/id") ?? "") ?? -1
        }
        return nil
    }

    /// 只能在控制队列上用：`sub-add` 的 select 不总会落地，挂完直接按 id 点名要的那条
    private func selectSubtitleTrackById(_ mpv: OpaquePointer?, id: Int64) {
        applyTrackSelection(mpv, property: "sid", id: id)
        hasUserSelectedSubtitleTrack = true
    }

    /// 只在控制队列上用：数一下当前有几条字幕轨，顺带看看选中的是哪条
    private func subtitleTrackSummary(_ mpv: OpaquePointer?) -> String {
        var count: Int64 = 0
        mpv_get_property(mpv, "track-list/count", MPV_FORMAT_INT64, &count)
        guard count > 0 else { return "暂无轨道" }
        var subtitles = 0
        var selected = "无"
        for index in 0..<count where getMpvStringProperty("track-list/\(index)/type") == "sub" {
            subtitles += 1
            if getMpvStringProperty("track-list/\(index)/selected") == "yes" {
                selected = getMpvStringProperty("track-list/\(index)/id") ?? "无"
            }
        }
        return "\(subtitles) 条字幕轨，选中 id=\(selected)"
    }

    private func hasPlayableVideoTrack(_ mpv: OpaquePointer?) -> Bool {
        var count: Int64 = 0
        mpv_get_property(mpv, "track-list/count", MPV_FORMAT_INT64, &count)
        guard count > 0 else { return true }
        for index in 0..<count where getMpvStringProperty("track-list/\(index)/type") == "video" {
            return true
        }
        return false
    }

    /// 重建已经确定要做：先补一次暂停，再进入「等输出尺寸对上图层」的轮询
    private func beginGeometryRecoveryForRebuild(mpv: OpaquePointer, reason: String) {
        if !isRecoveringVideoGeometry {
            armGeometryRecovery(mpv: mpv, reason: reason)
        }
        geometryRecoveryReinitSeen = true
        geometryRecoveryMatchStreak = 0
        geometryRecoveryDeadline = Date().addingTimeInterval(4)
    }

    /// 只能在控制队列上调用
    private func armGeometryRecovery(mpv: OpaquePointer, reason: String,
                                     requireOutput: Bool = false,
                                     minHold: TimeInterval = 0.6,
                                     holdSeconds: TimeInterval = 4) {
        let wasPlaying = Self.stringProperty(mpv, "pause") != "yes"
        geometryRecoveryGeneration += 1
        // 「等出画」那一档是我们自己把播放按住的，引擎当然停在 pause=yes；
        // 这种情况照样要在放行时续播，否则按住就成了真暂停。
        geometryRecoveryResumePlay = wasPlaying || requireOutput
        // 「必须等出画」等同于刚重建过视频输出：续播前照例做一次精确 seek，把音视频两条管线冲干净
        geometryRecoveryReinitSeen = requireOutput
        geometryRecoveryRequireOutput = requireOutput
        geometryRecoveryMinHold = minHold
        geometryRecoveryMatchStreak = 0
        geometryRecoveryArmedAt = Date()
        geometryRecoveryDeadline = Date().addingTimeInterval(holdSeconds)
        isRecoveringVideoGeometry = true
        if wasPlaying {
            mpv_set_property_string(mpv, "pause", "yes")
            DispatchQueue.main.async {
                self.pendingIsPlayingOverride = (false, Date().addingTimeInterval(max(2, holdSeconds)))
                self.isPlaying = false
            }
        }
        log("尺寸切换 \(reason)：先暂停，等视频输出按新尺寸重建完成后续播")
        guard !geometryRecoveryLoopRunning else { return }
        geometryRecoveryLoopRunning = true
        runGeometryRecoveryTick(generation: geometryRecoveryGeneration)
    }

    /// 每 0.15 秒问一次 mpv 的输出尺寸；连续两次对上图层尺寸才续播，最长等 4 秒
    private func runGeometryRecoveryTick(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard !self.isStopping, self.isRecoveringVideoGeometry, generation == self.geometryRecoveryGeneration else {
                self.geometryRecoveryLoopRunning = false
                return
            }
            self.runOnControlQueue {
                guard let mpv = self.mpv, !self.isStopping else {
                    self.geometryRecoveryLoopRunning = false
                    self.finishGeometryRecovery(note: "播放器已停止")
                    return
                }
                let elapsed = Date().timeIntervalSince(self.geometryRecoveryArmedAt)
                let rendered = Self.renderedOutputSize(mpv)
                if self.isRebuildingVideoOutput {
                    self.geometryRecoveryMatchStreak = 0
                } else if let layer = self.retainedDrawableLayer, let rendered {
                    let expected = Self.drawablePixelSize(layer)
                    let matched = abs(rendered.width - expected.width) <= 2 && abs(rendered.height - expected.height) <= 2
                    self.geometryRecoveryMatchStreak = matched ? self.geometryRecoveryMatchStreak + 1 : 0
                } else {
                    self.geometryRecoveryMatchStreak = 0
                }
                // 「等出画」那一档：没拿到输出尺寸就还不能放行，只能等它或等超时
                let settled = elapsed >= self.geometryRecoveryMinHold && self.geometryRecoveryMatchStreak >= 2
                let nothingToFix = elapsed >= 1.2 && !self.geometryRecoveryRequireOutput
                    && !self.geometryRecoveryReinitSeen
                    && !self.isRebuildingVideoOutput && rendered == nil
                let timedOut = Date() >= self.geometryRecoveryDeadline
                if settled || nothingToFix || timedOut {
                    let note = settled ? "输出尺寸已跟上图层" : (nothingToFix ? "没有需要纠偏的画面" : "等待超时")
                    self.log("尺寸切换续播：\(note)，暂停了 \(Int(elapsed * 1000))ms")
                    self.geometryRecoveryLoopRunning = false
                    self.finishGeometryRecovery(note: note)
                    return
                }
                self.runGeometryRecoveryTick(generation: generation)
            }
        }
    }

    /// 只有「暂停是我们按的、期间用户没自己动过播放键」才自动续播
    private func finishGeometryRecovery(note: String) {
        guard isRecoveringVideoGeometry else { return }
        isRecoveringVideoGeometry = false
        let didRebuild = geometryRecoveryReinitSeen
        geometryRecoveryReinitSeen = false
        geometryRecoveryMatchStreak = 0
        isAwaitingDeferredVideoStart = false
        DispatchQueue.main.async {
            self.deferredVideoStartWatchdog?.cancel()
            self.deferredVideoStartWatchdog = nil
        }
        guard geometryRecoveryResumePlay else { return }
        geometryRecoveryResumePlay = false
        if let mpv {
            // 重建过视频输出的，音频管线里还压着旧尺寸那段时间的音频，直接续播会音画错位。
            // 停在原地做一次精确 seek，把音视频两条管线一起冲干净（位置不变，实测可接受）。
            if didRebuild, let raw = Self.stringProperty(mpv, "playback-time"),
               let position = Double(raw) {
                let rc = mpv_command_string(mpv, "seek \(position) absolute+exact")
                if rc != 0 {
                    log("尺寸切换续播：原地 seek 未执行（\(String(cString: mpv_error_string(rc)))），音画可能短暂错位")
                }
            }
            mpv_set_property_string(mpv, "pause", "no")
        }
        DispatchQueue.main.async {
            self.pendingIsPlayingOverride = (true, Date().addingTimeInterval(0.75))
            self.isPlaying = true
        }
    }

    private static func drawablePixelSize(_ layer: CAMetalLayer) -> CGSize {
        CGSize(width: layer.drawableSize.width.rounded(), height: layer.drawableSize.height.rounded())
    }

    /// mpv 当前视频输出的像素尺寸（osd-dimensions 里的 w/h）
    private static func renderedOutputSize(_ mpv: OpaquePointer?) -> CGSize? {
        guard let json = stringProperty(mpv, "osd-dimensions"),
              let data = json.data(using: .utf8),
              let node = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let width = node["w"] as? Int, let height = node["h"] as? Int,
              width > 1, height > 1 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// 已经 loadfile 但还没出第一帧：time-pos 读不到，而播放器又不是空闲状态
    private static func isStillLoading(_ mpv: OpaquePointer?) -> Bool {
        guard stringProperty(mpv, "idle-active") != "yes" else { return false }
        return stringProperty(mpv, "time-pos") == nil
    }

    /// 用图层当前 bounds 重算并写回 drawableSize（主线程调用）
    private static func reassertLayerGeometry(_ layer: CAMetalLayer) {
        let size = layer.bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let scale = layer.contentsScale > 0 ? layer.contentsScale : (NSScreen.main?.backingScaleFactor ?? 2)
        layer.drawableSize = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    private static func drawableSizeString(_ layer: CAMetalLayer) -> String {
        "\(Int(layer.drawableSize.width))x\(Int(layer.drawableSize.height))"
    }

    /// 读 mpv 的字符串属性，内部负责释放返回的 C 字符串
    private static func currentVideoTrackProperty(_ mpv: OpaquePointer?) -> String? {
        stringProperty(mpv, "vid")
    }

    static func stringProperty(_ mpv: OpaquePointer?, _ name: String) -> String? {
        guard let raw = mpv_get_property_string(mpv, name) else { return nil }
        let value = String(cString: raw)
        mpv_free(UnsafeMutableRawPointer(raw))
        return value
    }

    /// vid 的取值是 "auto"/"no" 或轨道 ID：只有正数 ID 值得原样恢复，其余一律回 auto
    static func videoTrackSelectionValue(_ raw: String?) -> String {
        guard let raw, let id = Int64(raw), id > 0 else { return "auto" }
        return String(id)
    }

    func loadFiles(
        urls: [URL],
        startPosition: Double = 0.0,
        isBluRay: Bool = false,
        blurayRootPath: String? = nil,
        trackPreferenceKey: String? = nil
    ) {
        guard !urls.isEmpty else { return }
        isStopping = false
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.updatePlaybackState()
            }
        }
        let hasDrawable = drawableBindVersion > 0
        log("loadFiles urls=\(urls.count) first=\(mpvLogArgument(for: urls[0])) start=\(startPosition) isBluRay=\(isBluRay) blurayRoot=\(blurayRootPath.map { mpvLogArgument(for: $0) } ?? "nil") drawable=\(hasDrawable)")
        hasAppliedDefaultSubtitleForCurrentLoad = false
        hasUserSelectedSubtitleTrack = false
        currentTrackPreferenceKey = trackPreferenceKey
        audioTrackDescriptors = []
        subtitleTrackDescriptors = []
        let firstName = urls[0].lastPathComponent.lowercased()
        let isDolbyVisionLike = firstName.contains("dvhe.05")
            || firstName.contains("dovi")
            || firstName.contains("dolby vision")
            || firstName.contains("dolby.vision")
            || firstName.contains(".dv.")
            || firstName.hasSuffix(".dv.mkv")
            || firstName.contains("-dv-")
            || firstName.hasPrefix("dv.")
            || firstName.contains("profile 5")
        runOnControlQueue { [weak self] in
            guard let self else { return }
            // stop() 会把视频输出摘掉（播放页拆了不能还往旧图层画），复用同一个实例
            // 再播时先装回来；值没变时 mpv 内部会自己比掉，不会多重建一次
            mpv_set_property_string(self.mpv, "vo", "gpu-next")
            // 换片是一次全新的视频输出：清掉「这个 wid 这个尺寸已经绑过了」的账，
            // 让之后第一次 setDrawable 真的写一遍，别拿旧账把该绑的图层挡掉。
            self.boundDrawablePointer = nil
            self.boundDrawablePixelSize = nil
            self.playbackEndTracker.reset()
            self.resetPlaybackHealthProbes()
            // 单文件播放才让 mpv 停在结尾（保住最后一帧和结尾的 time-pos）；
            // 多文件播放表和蓝光标题要照常自动切下一个，不能被 keep-open 拦下。
            let keepOpen = (urls.count == 1 && !isBluRay) ? "yes" : "no"
            let keepOpenResult = mpv_set_property_string(self.mpv, "options/keep-open", keepOpen)
            if keepOpenResult < 0 {
                self.log("设置 options/keep-open=" + keepOpen + " 失败：" + String(cString: mpv_error_string(keepOpenResult)))
            }
            self.applyPlaybackQualityModeAtRuntime()
            mpv_set_property_string(self.mpv, "vd-lavc-o", isDolbyVisionLike ? "enable_dovi=0" : "")
            mpv_set_property_string(self.mpv, "hwdec", "videotoolbox")
            let shouldStripUserInfo = self.applyRemotePlaybackHeaders(for: urls)
            self.log("decode profile isDVLike=\(isDolbyVisionLike) hwdec=videotoolbox")
            self.pendingInitialSeekPosition = startPosition > 0 ? startPosition : nil
            // bd:// exposes an internal playlist filename that does not match
            // the source m2ts path, so filename matching would discard a valid
            // resume seek for Blu-ray folders/ISO images.
            self.pendingInitialSeekFilename = (startPosition > 0 && urls[0].isFileURL && !isBluRay) ? urls[0].lastPathComponent : nil
            self.pendingInitialSeekAttempts = 0
            self.pendingInitialSeekDeadline = startPosition > 0
                ? Date().addingTimeInterval(self.initialSeekTimeout)
                : nil
            mpv_set_property_string(self.mpv, "start", "0")
            // 图层还没绑上：先按「没有视频轨」打开，容器探测和音频缓冲就能跟
            // 建窗口、绑图层并行；setDrawable 成功后立刻把视频轨放回来。
            // 这一趟还要连播放一起按住（loadfile 的 pause=yes）：续播的片子从 loadfile 到绑图层
            // 中间有一两秒是真在放的，等图层到位再为建视频输出按一次暂停，就成了「播—停—播」。
            // 一开始就不放行，声音、画面、字幕和进度条才会在同一刻起步。
            let holdsVideoStart = !self.isDrawableBoundOnControlQueue
            if holdsVideoStart {
                self.pendingVideoTrackAfterDrawable = "auto"
                self.isAwaitingDeferredVideoStart = true
                mpv_set_property_string(self.mpv, "vid", "no")
                // 按住起播走 `pause` 属性而不是 loadfile 的 per-entry 选项：实测再往
                // `loadfile … -1 start=…` 后面追加第二个 `pause=yes`，mpv 就当这条命令没解析出来，
                // 时长一直读不到。属性是 mpv 的播放选项，之后加载的文件沿用，放行时一起写回 no。
                mpv_set_property_string(self.mpv, "pause", "yes")
            } else {
                self.pendingVideoTrackAfterDrawable = nil
                // 图层已经绑好了（例如库里直接播）：不用按，顺手把上一次可能没放行的按住清掉
                self.isAwaitingDeferredVideoStart = false
                mpv_set_property_string(self.mpv, "pause", "no")
            }
            self.loadIssuedAt = Date()
            self.playlistURLsForSidecars = isBluRay ? [] : urls
            self.sidecarSignatureForCurrentFile = nil
            // 本地 MKV/WebM 顺手做个完整性快检（后台跑，不拖起播）：索引没了、大片全零，
            // 那卡顿和进度乱跳就该怪文件，不怪播放器。
            if !isBluRay {
                self.startContainerIntegrityProbe(for: urls)
            }

            if isBluRay, let rootPath = blurayRootPath {
                let rootArgument = self.mpvStringArgument(rootPath, stripUserInfo: shouldStripUserInfo)
                mpv_set_property_string(self.mpv, "bluray-device", rootArgument)
                self.executeMpvCommand(["loadfile", "bd://", "replace"])
            } else {
                var firstLoadCommand = ["loadfile", self.mpvLoadArgument(for: urls[0], stripUserInfo: shouldStripUserInfo), "replace"]
                if startPosition > 0 {
                    firstLoadCommand.append("-1")
                    firstLoadCommand.append(String(format: "start=%.3f", startPosition))
                }
                self.executeMpvCommand(firstLoadCommand)
                for url in urls.dropFirst() {
                    self.executeMpvCommand(["loadfile", self.mpvLoadArgument(for: url, stripUserInfo: shouldStripUserInfo), "append"])
                }
            }
            
            let applyInitialSubtitleSelection: (Bool) -> Void = { mountedPreferredSidecar in
                let defaultSub = UserDefaults.standard.string(forKey: "defaultSub") ?? "chi"
                if defaultSub == "no" {
                    mpv_set_property_string(self.mpv, "sid", "no")
                } else if mountedPreferredSidecar {
                    // 同名外挂字幕已经按 id 点过名了，别再 sid=auto 把它抢回内嵌轨
                    self.log("字幕选择：沿用刚挂上的同名外挂字幕")
                } else {
                    mpv_set_property_string(self.mpv, "sid", "auto")
                }
            }
            if isBluRay {
                applyInitialSubtitleSelection(false)
            } else {
                // 外挂字幕赶在第一次轮询之前挂：这会儿播放还被按住（holdsVideoStart）或者
                // 刚起步，mpv 重开字幕解码的开销落在起播窗口里，用户看不到掉帧。
                self.applySidecarSubtitlesIfNeeded(for: urls[0], signature: "0|\(urls[0].path)",
                                                   then: applyInitialSubtitleSelection)
            }
            
            DispatchQueue.main.async {
                self.isPlaying = !holdsVideoStart
                if holdsVideoStart { self.armDeferredVideoStartWatchdog() }
                // 有续播进度就先把时间轴摆到要接着放的位置：否则一开屏先闪回 00:00，
                // 等第一轮轮询（0.25 秒后）才跳回去，看着就像「进度条一直是 0」。
                let seeded = startPosition.isFinite && startPosition > 0 ? startPosition : 0
                self.currentTimePosition = seeded
                self.position = 0
                self.currentTime = self.formatTime(seeded)
                self.remainingTime = "00:00"
                self.duration = 0
                self.lastTrackCount = 0
                self.currentPlaylistIndex = 0
                self.resetTimelineStability(seededPosition: seeded)
            }
        }
    }
    
    func executeMpvCommand(_ cmd: [String]) {
        runOnControlQueue { [weak self] in
            guard let self else { return }
            if let first = cmd.first, first == "loadfile" || first == "playlist-next" {
                if first == "loadfile", cmd.count >= 2, let url = URL(string: cmd[1]), !url.isFileURL,
                   var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                    components.user = nil
                    components.password = nil
                    self.redactSensitiveQueryItems(in: &components)
                    var masked = cmd
                    masked[1] = components.string ?? cmd[1]
                    self.log("executeMpvCommand \(masked.joined(separator: " "))")
                } else {
                    self.log("executeMpvCommand \(cmd.joined(separator: " "))")
                }
            }
            if cmd.first == "playlist-next" {
                mpv_set_property_string(self.mpv, "start", "0")
            }
            var cCmd: [UnsafePointer<CChar>?] = cmd.map { UnsafePointer(strdup($0)) }
            cCmd.append(nil)
            mpv_command(self.mpv, &cCmd)
            for ptr in cCmd.dropLast() { if let p = ptr { free(UnsafeMutableRawPointer(mutating: p)) } }
        }
    }
    
    func playOrPause() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.playOrPause() }
            return
        }
        // Decide the target from the published state on the main thread. The
        // mpv `pause` property can lag behind a previous command, so deriving
        // a toggle from it may issue the wrong transition and make the button
        // flicker when the next poll arrives.
        let targetIsPlaying = !isPlaying
        geometryRecoveryResumePlay = false
        // 按住起播期间用户自己按了播放/暂停：这次按住就此作废，别再替他放行
        isAwaitingDeferredVideoStart = false
        pendingIsPlayingOverride = (targetIsPlaying, Date().addingTimeInterval(0.75))
        isPlaying = targetIsPlaying
        runOnControlQueue { [weak self] in
            guard let self else { return }
            mpv_set_property_string(self.mpv, "pause", targetIsPlaying ? "no" : "yes")
        }
    }

    func setPaused(_ paused: Bool) {
        guard !isStopping else { return }
        geometryRecoveryResumePlay = false
        isAwaitingDeferredVideoStart = false
        DispatchQueue.main.async {
            self.pendingIsPlayingOverride = (!paused, Date().addingTimeInterval(0.75))
            self.isPlaying = !paused
        }
        runOnControlQueue { [weak self] in
            guard let self else { return }
            mpv_set_property_string(self.mpv, "pause", paused ? "yes" : "no")
            DispatchQueue.main.async {
                self.pendingIsPlayingOverride = (!paused, Date().addingTimeInterval(0.75))
                self.isPlaying = !paused
            }
        }
    }

    func stop() {
        guard !isStopping else { return }
        traceLifecycle("stop begin")
        isStopping = true
        timer?.invalidate()
        timer = nil

        // 句柄先摘走：之后这个实例什么时候被释放都跟 mpv 核心无关了。
        guard let handle = takeMPVHandle() else {
            DispatchQueue.main.async { self.releaseDrawableReferences() }
            return
        }

        // 停播 → 摘视频输出 → 销毁核心，整段留在控制队列上做强引用执行。
        // mpv_terminate_destroy 要等 mpv 自己的线程收工，网络源的 demuxer 能拖上百毫秒，
        // 以前这事发生在主线程的 deinit 里（播放页拆掉的那一刻同步执行），
        // 表现就是「关掉播放页先卡一下，首页才回来」。
        mpvControlQueue.async { [self] in
            let stoppedAt = Date()
            mpv_command_string(handle, "stop")
            // 先让 mpv 不再碰图层，再放掉我们手里的图层强引用；反过来就有一段
            // 「vo 还在画、图层已经被 AppKit 收走」的空档，崩的就是那里
            let unloadResult = mpv_set_property_string(handle, "vo", "null")
            let unloadedAt = Date()
            mpv_terminate_destroy(handle)
            traceLifecycle("stop 控制队列收尾：stop+vo=null result=\(unloadResult) 耗时 \(Int(unloadedAt.timeIntervalSince(stoppedAt) * 1000))ms，销毁核心耗时 \(Int(Date().timeIntervalSince(unloadedAt) * 1000))ms")
            DispatchQueue.main.async { [weak self] in
                self?.releaseDrawableReferences()
            }
        }

        DispatchQueue.main.async {
            self.pendingIsPlayingOverride = nil
            self.isRecoveringVideoGeometry = false
            self.geometryRecoveryResumePlay = false
            self.pendingVideoTrackAfterDrawable = nil
            self.isPlaying = false
            self.traceLifecycle("stop main-thread cleanup done")
        }
    }

    /// vo 已经摘掉之后才放掉图层的强引用：图层是播放页的 backing layer，
    /// mpv 拿的是裸指针，我们必须保证它比视频输出活得久。
    private func releaseDrawableReferences() {
        lastDrawablePointer = nil
        pendingDrawablePointer = nil
        retainedDrawableLayer = nil
    }
    
    func captureCurrentFrameAsThumbnail(for fileId: String) {
        let destURL = ThumbnailManager.shared.thumbDirectory.appendingPathComponent("\(fileId).jpg")
        try? FileManager.default.removeItem(at: destURL)
        runOnControlQueue { [weak self] in
            guard let self else { return }
            let shotCmd = ["screenshot-to-file", destURL.path, "window"]
            var cCmd: [UnsafePointer<CChar>?] = shotCmd.map { UnsafePointer(strdup($0)) }
            cCmd.append(nil)
            mpv_command(self.mpv, &cCmd)
            for ptr in cCmd.dropLast() {
                if let p = ptr {
                    free(UnsafeMutableRawPointer(mutating: p))
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { var isWritten = false; for _ in 0..<30 { Thread.sleep(forTimeInterval: 0.1); if let attr = try? FileManager.default.attributesOfItem(atPath: destURL.path), let size = attr[.size] as? Int64, size > 1000 { isWritten = true; break } }; if isWritten { DispatchQueue.main.async { NotificationCenter.default.post(name: NSNotification.Name("ThumbnailGenerated_\(fileId)"), object: nil) } } }
    }
    
    func setPosition(_ newPosition: Float) {
        let targetTime = Double(newPosition) * duration
        runOnControlQueue { [weak self] in
            guard let self else { return }
            self.clearPendingInitialSeek()
            self.noteUserInitiatedSeek()
            mpv_command_string(self.mpv, String(format: "seek %.2f absolute", targetTime))
        }
    }

    func seekAbsolute(seconds: Double) {
        runOnControlQueue { [weak self] in
            guard let self else { return }
            self.clearPendingInitialSeek()
            self.noteUserInitiatedSeek()
            mpv_command_string(self.mpv, String(format: "seek %.2f absolute", max(0, seconds)))
        }
    }

    func playPlaylistIndex(_ index: Int, startPosition: Double = 0) {
        runOnControlQueue { [weak self] in
            guard let self else { return }
            self.clearPendingInitialSeek()
            mpv_command_string(self.mpv, "playlist-play-index \(max(0, index))")
            if startPosition > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.seekAbsolute(seconds: startPosition)
                }
            }
        }
    }

    func seekRelative(seconds: Double) {
        runOnControlQueue { [weak self] in
            guard let self else { return }
            self.clearPendingInitialSeek()
            self.noteUserInitiatedSeek()
            mpv_command_string(self.mpv, String(format: "seek %.2f relative", seconds))
        }
    }

    private func clearPendingInitialSeek() {
        // 「图层绑上之后要把视频轨放回来」不属于 seek 的账：延后绑图层期间，
        // 起播进度 seek 往往比图层绑定先到，在这里清掉就等于永远不放视频轨了。
        loadIssuedAt = nil
        pendingInitialSeekPosition = nil
        pendingInitialSeekFilename = nil
        pendingInitialSeekAttempts = 0
        pendingInitialSeekDeadline = nil
    }

    private func applyPendingInitialSeekIfNeeded(timePos: Double, duration: Double, playlistPos: Int64, filename: String?) {
        guard let target = pendingInitialSeekPosition else { return }
        if let deadline = pendingInitialSeekDeadline, Date() >= deadline {
            log("initial resume seek expired before media became ready")
            clearPendingInitialSeek()
            return
        }
        guard playlistPos <= 0 else {
            clearPendingInitialSeek()
            return
        }
        if let expected = pendingInitialSeekFilename,
           let current = filename,
           !current.isEmpty,
           current != expected {
            pendingInitialSeekAttempts += 1
            if pendingInitialSeekAttempts > 40 {
                clearPendingInitialSeek()
            }
            return
        }

        let requestedTarget = max(target, 0)
        guard requestedTarget > 0 else {
            clearPendingInitialSeek()
            return
        }

        if timePos.isFinite && abs(timePos - requestedTarget) <= 1.5 {
            clearPendingInitialSeek()
            return
        }

        guard duration.isFinite && duration > 0 else {
            pendingInitialSeekAttempts += 1
            if pendingInitialSeekAttempts > 40 {
                clearPendingInitialSeek()
            }
            return
        }

        pendingInitialSeekAttempts += 1
        guard pendingInitialSeekAttempts <= 40 else {
            clearPendingInitialSeek()
            return
        }

        let targetForSeek = min(requestedTarget, max(duration - 2.0, 0))
        guard targetForSeek > 0 else {
            clearPendingInitialSeek()
            return
        }
        log(String(format: "apply initial resume seek once %.2f / %.2f attempt=%d", targetForSeek, duration, pendingInitialSeekAttempts))
        mpv_command_string(mpv, String(format: "seek %.2f absolute", targetForSeek))
        // mpv accepts seek asynchronously. Do not issue the same seek from every
        // state-poll tick: remote HTTP/ISO streams can report time-pos=0 for a
        // while after the request, and repeating it makes playback jump back.
        clearPendingInitialSeek()
    }

    func setSubtitleSize(_ size: Int) {
        DispatchQueue.main.async {
            self.currentSubtitleSize = size
        }
        runOnControlQueue { [weak self] in
            guard let self else { return }
            mpv_command_string(self.mpv, String(format: "set sub-scale %.2f", Double(size) / 16.0))
        }
    }
    
    private func updatePlaybackState() {
        guard !isStopping else { return }
        guard !isPollingState else { return }
        isPollingState = true

        mpvControlQueue.async { [weak self] in
            guard let self else { return }
            guard let mpv = self.mpv else {
                DispatchQueue.main.async { self.isPollingState = false }
                return
            }

            var timePos: Double = 0.0
            var dur: Double = 0.0
            var currentTrackCount: Int64 = 0
            var aid: Int64 = -1
            var sid: Int64 = -1
            var delay: Double = 0.0
            var playlistPos: Int64 = 0
            var isPaused: Int32 = 0
            var isIdleActive: Int32 = 0
            var isSeeking: Int32 = 0

            mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &timePos)
            mpv_get_property(mpv, "duration", MPV_FORMAT_DOUBLE, &dur)
            mpv_get_property(mpv, "track-list/count", MPV_FORMAT_INT64, &currentTrackCount)
            mpv_get_property(mpv, "aid", MPV_FORMAT_INT64, &aid)
            mpv_get_property(mpv, "sid", MPV_FORMAT_INT64, &sid)
            mpv_get_property(mpv, "sub-delay", MPV_FORMAT_DOUBLE, &delay)
            mpv_get_property(mpv, "playlist-pos", MPV_FORMAT_INT64, &playlistPos)
            mpv_get_property(mpv, "pause", MPV_FORMAT_FLAG, &isPaused)
            mpv_get_property(mpv, "idle-active", MPV_FORMAT_FLAG, &isIdleActive)
            // 定位期间（尤其是没索引要扫文件的 MKV）引擎报的 time-pos 还没落定，别拿去刷进度条
            mpv_get_property(mpv, "seeking", MPV_FORMAT_FLAG, &isSeeking)
            let filename = self.getMpvStringProperty("filename")
            let eofReason = self.getMpvStringProperty("eof-reason")
            // 顺带体检：真卡住了就把缓存提前量和解码路径写进日志，
            // 免得下次只能靠「看着卡」猜是网络喂不进还是解码追不上
            self.samplePlaybackHealth(mpv)
            // mpv 自己切到播放表下一条时也要补挂该条目的同名外挂字幕
            if playlistPos >= 0, Int(playlistPos) < self.playlistURLsForSidecars.count {
                let current = self.playlistURLsForSidecars[Int(playlistPos)]
                self.applySidecarSubtitlesIfNeeded(for: current, signature: "\(playlistPos)|\(current.path)")
            }
            self.playbackEndTracker.observe(PlaybackEndTracker.Observation(
                duration: dur,
                timePos: timePos,
                eofReason: eofReason,
                idleWithoutFile: isIdleActive == 1 && (filename?.isEmpty ?? true),
                currentFile: filename,
                playlistPos: Int(playlistPos)
            ))
            if let startedAt = self.loadIssuedAt, dur.isFinite, dur > 0 {
                self.loadIssuedAt = nil
                self.log(String(format: "起播计时：loadfile→拿到时长 %.0fms", Date().timeIntervalSince(startedAt) * 1000))
            }
            self.applyPendingInitialSeekIfNeeded(timePos: timePos, duration: dur, playlistPos: playlistPos, filename: filename)

            DispatchQueue.main.async {
                defer { self.isPollingState = false }
                let validDuration = dur.isFinite && dur > 0 ? dur : 0
                let stableTimePos = self.stableTimePos(rawTimePos: timePos, isEngineSeeking: isSeeking == 1)
                let validTimePos = stableTimePos.isFinite && stableTimePos >= 0 ? stableTimePos : self.currentTimePosition
                self.currentTimePosition = validTimePos
                // `idle` is not a reliable playback-state signal for bd:// and
                // some remote/ISO sources: it may remain set while the active
                // file is still playing. The pause property is authoritative
                // for the play/pause button.
                // 播放结束后 mpv 会回到 idle 且不再有任何当前文件，此时必须复位
                // isPlaying，否则息屏断言不会释放。bd:// 等源播放途中也可能报告 idle，
                // 所以只在「没有当前文件」时才当作播放结束。
                let playbackEnded = isIdleActive == 1 && (filename?.isEmpty ?? true)
                let observedIsPlaying = isPaused == 0 && !playbackEnded
                if let pending = self.pendingIsPlayingOverride {
                    if observedIsPlaying == pending.value || Date() >= pending.until {
                        self.pendingIsPlayingOverride = nil
                        self.isPlaying = observedIsPlaying
                    } else {
                        self.isPlaying = pending.value
                    }
                } else {
                    self.isPlaying = observedIsPlaying
                }
                if validDuration > 0 {
                    self.duration = validDuration
                    self.position = Float(min(max(validTimePos / validDuration, 0), 1))
                    self.currentTime = self.formatTime(validTimePos)
                    self.remainingTime = "-" + self.formatTime(max(0, validDuration - validTimePos))
                } else if self.playbackEndTracker.endedDuration > 0 {
                    // 引擎已经丢掉当前文件：UI 钉在结尾，别让时间轴停在半路
                    let endedDuration = self.playbackEndTracker.endedDuration
                    self.duration = endedDuration
                    self.position = 1
                    self.currentTime = self.formatTime(endedDuration)
                    self.remainingTime = "-00:00"
                }
                if let name = filename, name != self.currentFilename {
                    self.currentFilename = name
                }
                let resolvedPlaylistIndex = Int(playlistPos)
                if resolvedPlaylistIndex != self.currentPlaylistIndex {
                    self.currentPlaylistIndex = resolvedPlaylistIndex
                }
                if currentTrackCount > 0 && currentTrackCount != self.lastTrackCount {
                    self.lastTrackCount = currentTrackCount
                    self.fetchTracksFromEngine()
                }
                if aid != self.activeAudioId { self.activeAudioId = aid }
                if sid != self.activeSubtitleId { self.activeSubtitleId = sid }
                if -delay != self.subtitleDelay { self.subtitleDelay = -delay }
            }
        }
    }
    
    private func fetchTracksFromEngine() {
        let trackCount = lastTrackCount
        guard trackCount > 0 else { return }
        mpvControlQueue.async { [weak self] in
            guard let self else { return }
            var newAudioNames: [String] = []
            var newAudioIds: [Int64] = []
            var newAudioDescriptors: [TrackDescriptor] = []
            var newSubNames: [String] = ["关闭字幕"]
            var newSubIds: [Int64] = [-1]
            var newSubtitleDescriptors: [TrackDescriptor] = []
            var subtitleTracks: [(id: Int64, lang: String, title: String)] = []

            for i in 0..<trackCount {
                guard let type = self.getMpvStringProperty("track-list/\(i)/type") else { continue }
                var id: Int64 = 0
                mpv_get_property(self.mpv, "track-list/\(i)/id", MPV_FORMAT_INT64, &id)
                let rawTitle = self.getMpvStringProperty("track-list/\(i)/title") ?? ""
                let rawLang = self.getMpvStringProperty("track-list/\(i)/lang") ?? ""
                let rawCodec = self.getMpvStringProperty("track-list/\(i)/codec") ?? ""
                let channels = self.getMpvStringProperty("track-list/\(i)/audio-channels") ?? ""
                let niceLang = self.translateLangCode(rawLang)
                var niceCodec = self.formatCodec(rawCodec)
                var elements: [String] = []

                if !niceLang.isEmpty { elements.append(niceLang) }
                if !rawTitle.isEmpty && rawTitle.lowercased() != rawLang.lowercased() && rawTitle != "Surround 5.1" {
                    elements.append(rawTitle)
                }
                var baseName = elements.joined(separator: " - ")

                if type == "audio" {
                    if !channels.isEmpty {
                        let fmtCh = self.formatAudioChannels(channels)
                        niceCodec += " \(fmtCh)"
                    }
                    if baseName.isEmpty { baseName = "音轨 \(id)" }
                    if !niceCodec.isEmpty { baseName += " (\(niceCodec))" }
                    newAudioNames.append(baseName)
                    newAudioIds.append(id)
                    newAudioDescriptors.append(TrackDescriptor(
                        kind: "audio",
                        language: rawLang,
                        title: rawTitle,
                        codec: rawCodec,
                        channels: channels
                    ))
                } else if type == "sub" {
                    if baseName.isEmpty { baseName = "字幕 \(id)" }
                    if !niceCodec.isEmpty { baseName += " (\(niceCodec))" }
                    subtitleTracks.append((id: id, lang: rawLang, title: rawTitle))
                    newSubNames.append(baseName)
                    newSubIds.append(id)
                    newSubtitleDescriptors.append(TrackDescriptor(
                        kind: "sub",
                        language: rawLang,
                        title: rawTitle,
                        codec: rawCodec,
                        channels: ""
                    ))
                }
            }

            let defaultSub = UserDefaults.standard.string(forKey: "defaultSub") ?? "chi"
            let savedAudioSignature = self.savedTrackPreference(kind: "audio")
            let savedSubtitleSignature = self.savedTrackPreference(kind: "sub")
            if let savedAudioSignature,
               let savedAudioIndex = newAudioDescriptors.firstIndex(where: { $0.signature == savedAudioSignature }) {
                let savedAudioId = newAudioIds[savedAudioIndex]
                self.applyTrackSelection(self.mpv, property: "aid", id: savedAudioId,
                                         logLine: "restored audio track id=\(savedAudioId)")
            }

            var preferredSubtitleId: Int64?
            var restoredSubtitlePreference = false
            if savedSubtitleSignature == Self.disabledSubtitlePreference {
                self.applyTrackSelection(self.mpv, property: "sid", id: -1,
                                         logLine: "restored subtitles disabled")
                restoredSubtitlePreference = true
            } else if let savedSubtitleSignature,
                      let savedSubtitleIndex = newSubtitleDescriptors.firstIndex(where: { $0.signature == savedSubtitleSignature }) {
                preferredSubtitleId = newSubIds[savedSubtitleIndex + 1]
                self.applyTrackSelection(self.mpv, property: "sid", id: preferredSubtitleId!,
                                         logLine: "restored subtitle id=\(preferredSubtitleId!)")
                restoredSubtitlePreference = true
            } else if !self.hasAppliedDefaultSubtitleForCurrentLoad && !self.hasUserSelectedSubtitleTrack {
                preferredSubtitleId = Self.preferredSubtitleId(defaultSub: defaultSub, subtitleTracks: subtitleTracks)
                if let preferredSubtitleId {
                    self.applyTrackSelection(self.mpv, property: "sid", id: preferredSubtitleId,
                                             logLine: "auto selected subtitle id=\(preferredSubtitleId) defaultSub=\(defaultSub)")
                }
            }

            DispatchQueue.main.async {
                self.audioTrackNames = newAudioNames.isEmpty ? ["默认音轨"] : newAudioNames
                self.audioTrackIds = newAudioIds
                self.subtitleNames = newSubNames
                self.subtitleIds = newSubIds
                self.audioTrackDescriptors = newAudioDescriptors
                self.subtitleTrackDescriptors = newSubtitleDescriptors
                if restoredSubtitlePreference {
                    self.hasAppliedDefaultSubtitleForCurrentLoad = true
                }
                if let preferredSubtitleId {
                    self.activeSubtitleId = preferredSubtitleId
                    self.hasAppliedDefaultSubtitleForCurrentLoad = true
                }
            }
        }
    }
    
    nonisolated static func preferredSubtitleId(
        defaultSub: String,
        subtitleTracks: [(id: Int64, lang: String, title: String)]
    ) -> Int64? {
        guard defaultSub != "no" else { return nil }

        var best: (id: Int64, score: Int, index: Int)?
        for (index, track) in subtitleTracks.enumerated() {
            guard let score = subtitlePreferenceScore(defaultSub: defaultSub, lang: track.lang, title: track.title) else {
                continue
            }
            if best == nil || (score, index) < (best!.score, best!.index) {
                best = (track.id, score, index)
            }
        }
        return best?.id ?? subtitleTracks.last?.id
    }

    nonisolated private static func subtitlePreferenceScore(defaultSub: String, lang: String, title: String) -> Int? {
        switch defaultSub {
        case "chi":
            if isChineseSubtitle(lang: lang, title: title) {
                return chineseScriptPreferenceScore(lang: lang, title: title)
            }
            return isEnglishSubtitle(lang: lang, title: title) ? 100 : nil
        case "eng":
            if isEnglishSubtitle(lang: lang, title: title) {
                return 0
            }
            return isChineseSubtitle(lang: lang, title: title) ? 100 + chineseScriptPreferenceScore(lang: lang, title: title) : nil
        default:
            return nil
        }
    }

    nonisolated private static func isChineseSubtitle(lang: String, title: String) -> Bool {
        let primaryCode = normalizedLanguagePrimaryCode(lang)
        if ["chi", "zho", "zh", "cmn", "yue"].contains(primaryCode) {
            return true
        }

        let lowerTitle = title.lowercased()
        if title.contains("中文") || title.contains("简体") || title.contains("繁體") || title.contains("繁体") || title.contains("中字") {
            return true
        }
        if lowerTitle.contains("chinese") {
            return true
        }
        let tokens = normalizedTokens(from: title)
        return !tokens.isDisjoint(with: ["chs", "cht", "zho", "chi", "cmn"])
    }

    nonisolated private static func isEnglishSubtitle(lang: String, title: String) -> Bool {
        let primaryCode = normalizedLanguagePrimaryCode(lang)
        if ["eng", "en"].contains(primaryCode) {
            return true
        }
        if title.contains("英语") || title.contains("英文") {
            return true
        }
        let tokens = normalizedTokens(from: title)
        return !tokens.isDisjoint(with: ["eng", "english"])
    }

    nonisolated private static func chineseScriptPreferenceScore(lang: String, title: String) -> Int {
        let normalizedLang = lang.lowercased().replacingOccurrences(of: "_", with: "-")
        let lowerTitle = title.lowercased()
        let tokens = normalizedTokens(from: "\(lang) \(title)")

        if normalizedLang.contains("hans")
            || normalizedLang.contains("zh-cn")
            || normalizedLang.contains("zh-sg")
            || title.contains("简")
            || lowerTitle.contains("simplified")
            || tokens.contains("chs")
            || tokens.contains("gb") {
            return 0
        }

        if normalizedLang.contains("hant")
            || normalizedLang.contains("zh-tw")
            || normalizedLang.contains("zh-hk")
            || normalizedLang.contains("zh-mo")
            || title.contains("繁")
            || lowerTitle.contains("traditional")
            || tokens.contains("cht")
            || tokens.contains("big5") {
            return 2
        }

        return 1
    }

    nonisolated private static func normalizedLanguagePrimaryCode(_ value: String) -> String {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        return normalized.split(separator: "-").first.map(String.init) ?? normalized
    }

    nonisolated private static func normalizedTokens(from value: String) -> Set<String> {
        let lower = value.lowercased().replacingOccurrences(of: "_", with: "-")
        return Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
    }

    nonisolated static func translatedLanguageLabel(_ lang: String) -> String {
        let trimmed = lang.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        let primaryCode = normalized.split(separator: "-").first.map(String.init) ?? normalized

        if ["chi", "zho", "zh", "cmn", "yue"].contains(primaryCode) {
            return "🇨🇳 中文"
        }

        switch primaryCode {
        case "eng", "en": return "🇺🇸 英语"
        case "jpn", "ja": return "🇯🇵 日语"
        case "kor", "ko": return "🇰🇷 韩语"
        case "fre", "fra", "fr": return "🇫🇷 法语"
        case "spa", "es": return "🇪🇸 西语"
        case "ger", "deu", "de": return "🇩🇪 德语"
        case "rus", "ru": return "🇷🇺 俄语"
        case "ita", "it": return "🇮🇹 意语"
        case "por", "pt": return "🇵🇹 葡语"
        case "tha", "th": return "🇹🇭 泰语"
        case "vie", "vi": return "🇻🇳 越南语"
        default: return trimmed.uppercased()
        }
    }

    private func translateLangCode(_ lang: String) -> String {
        Self.translatedLanguageLabel(lang)
    }
    private func formatAudioChannels(_ channels: String) -> String {
        let normalized = channels.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "mono": return "1.0"
        case "stereo": return "2.0"
        default: break
        }
        if let count = Int(normalized) {
            switch count {
            case 1: return "1.0"
            case 2: return "2.0"
            case 3: return "3.0"
            case 4: return "4.0"
            case 5: return "5.0"
            case 6: return "5.1"
            case 7: return "6.1"
            case 8: return "7.1"
            default: return "\(count)ch"
            }
        }
        return normalized.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
    }
    private func formatCodec(_ codec: String) -> String { let c = codec.lowercased(); if c.contains("truehd") { return "TrueHD Atmos" }; if c.contains("dts-hd") || c.contains("dtshd") { return "DTS-HD MA" }; if c.contains("dts") { return "DTS" }; if c.contains("eac3") { return "E-AC3" }; if c.contains("ac3") { return "Dolby AC3" }; if c.contains("aac") { return "AAC" }; if c.contains("flac") { return "FLAC" }; if c.contains("pgs") { return "PGS" }; if c.contains("srt") || c.contains("subrip") { return "SRT" }; if c.contains("ass") { return "ASS" }; return c.uppercased() }
    private func getMpvStringProperty(_ name: String) -> String? { if let cString = mpv_get_property_string(mpv, name) { let result = String(cString: cString); mpv_free(UnsafeMutableRawPointer(mutating: cString)); return result }; return nil }
    func setAudioTrack(at index: Int) {
        guard index >= 0 && index < audioTrackIds.count else { return }
        let targetId = audioTrackIds[index]
        if audioTrackDescriptors.indices.contains(index) {
            saveTrackPreference(kind: "audio", signature: audioTrackDescriptors[index].signature)
        }
        runOnControlQueue { [weak self] in
            guard let self else { return }
            mpv_set_property_string(self.mpv, "aid", "\(targetId)")
        }
    }

    func setSubtitleTrack(at index: Int) {
        guard index >= 0 && index < subtitleIds.count else { return }
        let id = subtitleIds[index]
        hasUserSelectedSubtitleTrack = true
        if id == -1 {
            saveTrackPreference(kind: "sub", signature: Self.disabledSubtitlePreference)
        } else if subtitleTrackDescriptors.indices.contains(index - 1) {
            saveTrackPreference(kind: "sub", signature: subtitleTrackDescriptors[index - 1].signature)
        }
        runOnControlQueue { [weak self] in
            guard let self else { return }
            if id == -1 {
                mpv_set_property_string(self.mpv, "sid", "no")
            } else {
                mpv_set_property_string(self.mpv, "sid", "\(id)")
            }
        }
    }

    /// 外挂字幕认这些扩展名。`idx` 配 `sub` 是 VobSub；`sup` 是蓝光导出的 PGS 位图字幕，
    /// MPVKit 自带的 ffmpeg 白名单里没有 `sup` 解封装器，得先经 `PGSSubtitleWrapper` 包成 MPEG-TS。
    static let sidecarSubtitleExtensions: [String] = ["sup", "srt", "ass", "ssa", "sub", "vtt", "idx"]

    /// 给正在播放的条目补挂同目录同名外挂字幕。只能在控制队列上调用。
    /// `then` 在挂载流程结束时回到控制队列上，参数是「同名那条外挂字幕是否已经挂上并选中」。
    /// 起播那一趟要用它：外挂字幕要在 mpv 还没开始放的时候挂，别等第一轮轮询才 `sub-add`
    /// ——边放边挂会让 mpv 重开一次字幕解码，实测起播那一秒白掉 24 帧。
    private func applySidecarSubtitlesIfNeeded(for url: URL, signature: String,
                                               then followUp: ((Bool) -> Void)? = nil) {
        guard sidecarSignatureForCurrentFile != signature else { followUp?(false); return }
        sidecarSignatureForCurrentFile = signature
        guard url.isFileURL else { followUp?(false); return }
        let directory = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let extensions = Self.sidecarSubtitleExtensions
        // 列目录放到并发队列：网络盘上这一步能卡上百毫秒，别拖累控制队列的进度与暂停
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, !self.isStopping else { return }
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
            var exact: [URL] = []
            var tagged: [URL] = []
            for entry in entries {
                let ext = entry.pathExtension.lowercased()
                guard extensions.contains(ext) else { continue }
                let entryStem = entry.deletingPathExtension().lastPathComponent
                if entryStem.caseInsensitiveCompare(stem) == .orderedSame {
                    exact.append(entry)
                } else if entryStem.lowercased().hasPrefix(stem.lowercased() + ".") {
                    tagged.append(entry)
                }
            }
            let candidates = exact + tagged
            guard !candidates.isEmpty else {
                self.runOnControlQueue { followUp?(false) }
                return
            }
            // `.sup` 要先包成 mpv 认得的 TS，这一步得读完整个字幕文件，留在当前后台队列上做
            let preferredSource = exact.first
            let mounts = candidates.map { (source: $0, playable: PGSSubtitleWrapper.playableURL(for: $0)) }
            let preferredPlayable = mounts.first { $0.source == preferredSource }?.playable
            self.runOnControlQueue {
                guard let mpv = self.mpv, !self.isStopping else { return }
                let titleOf: (URL) -> String = { $0.deletingPathExtension().lastPathComponent }
                let trackCountBeforeMount = self.trackListCount(mpv)
                // 已经挂过的那份（mpv 自动挂的、或上一轮挂的）不再重复 sub-add，
                // 同一条字幕在菜单里只留一条；要用的正是已挂的那条时直接按 id 点名
                let mountedIdOf: (URL) -> Int64? = { self.mountedSubtitleTrackId(mpv, path: $0.path) }
                var added = 0
                guard let preferredSource, let preferredPlayable else {
                    for mount in mounts where mountedIdOf(mount.playable) == nil {
                        self.executeMpvCommand(["sub-add", mount.playable.path, "auto", titleOf(mount.source)])
                        added += 1
                    }
                    self.log("外挂字幕：\(url.lastPathComponent) 挂上 \(added)/\(mounts.count) 条；\(self.subtitleTrackSummary(mpv))")
                    followUp?(false)
                    return
                }
                // 同名那份是用户明摆着要的那条：其余只挂不选，最后把同名的选上
                for mount in mounts where mount.source != preferredSource && mountedIdOf(mount.playable) == nil {
                    self.executeMpvCommand(["sub-add", mount.playable.path, "auto", titleOf(mount.source)])
                    added += 1
                }
                let language = Self.sidecarLanguageTag(from: preferredSource.deletingPathExtension().lastPathComponent, stem: stem)
                // mpv 的 select 未必生效（实测外挂字幕挂上后 sid 仍是空的），挂完按 id 点名
                let wantedTitle = titleOf(preferredSource)
                if let already = mountedIdOf(preferredPlayable) {
                    self.selectSubtitleTrackById(mpv, id: already)
                } else {
                    var command = ["sub-add", preferredPlayable.path, "select", titleOf(preferredSource)]
                    if let language { command.append(language) }
                    self.executeMpvCommand(command)
                    added += 1
                    let mounted = self.subtitleTracks(in: trackCountBeforeMount..<self.trackListCount(mpv), mpv: mpv)
                    if let chosen = mounted.first(where: { $0.title == wantedTitle }) ?? mounted.last {
                        self.selectSubtitleTrackById(mpv, id: chosen.id)
                    }
                }
                let wrapped = preferredPlayable.pathExtension.lowercased() == "ts" ? "，PGS 已包成 TS" : ""
                self.log("外挂字幕：\(url.lastPathComponent) 挂上 \(added)/\(mounts.count) 条，选中 \(preferredSource.lastPathComponent)\(wrapped)（起播前挂载）")
                followUp?(true)
            }
        }
    }

    /// 从 `00000.cht.sup` 这类文件名尾巴里挑出语言标签，让 mpv 的默认字幕偏好能认出它
    private static func sidecarLanguageTag(from name: String, stem: String) -> String? {
        let suffix = String(name.dropFirst(stem.count))
        let tags = suffix.split(separator: ".").map { $0.lowercased() }
        let table: [String: String] = [
            "chi": "chi", "chs": "chi", "zhs": "chi", "zh": "chi", "zh-cn": "chi", "zh-hans": "chi",
            "cht": "chi", "zht": "chi", "zh-tw": "chi", "zh-hant": "chi", "zho": "chi", "cmn": "chi",
            "eng": "eng", "en": "eng", "ja": "jpn", "jpn": "jpn", "kor": "kor", "ko": "kor",
            "fra": "fre", "fre": "fre", "deu": "ger", "ger": "ger", "spa": "spa", "rus": "rus", "tha": "tha"
        ]
        for tag in tags.reversed() {
            if let mapped = table[tag] { return mapped }
        }
        return nil
    }

    func addExternalSubtitle(url: URL, title: String, language: String = "chi") {
        hasUserSelectedSubtitleTrack = true
        guard url.isFileURL, url.pathExtension.lowercased() == "sup" else {
            runOnControlQueue { [weak self] in
                guard let self else { return }
                // 同一个文件重复 sub-add 会在菜单里堆出两条，已经挂着就直接选中它
                if let mpv = self.mpv, let already = self.mountedSubtitleTrackId(mpv, path: url.path) {
                    self.selectSubtitleTrackById(mpv, id: already)
                    self.log("外挂字幕：\(url.lastPathComponent) 已在轨，直接选中")
                    return
                }
                self.executeMpvCommand(["sub-add", url.path, "select", title, language])
            }
            return
        }
        // `.sup` 得先包成 TS，可能要读上百 MB，别压在面板关闭后的主线程上
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, !self.isStopping else { return }
            let playable = PGSSubtitleWrapper.playableURL(for: url)
            self.runOnControlQueue {
                if let mpv = self.mpv, let already = self.mountedSubtitleTrackId(mpv, path: playable.path) {
                    self.selectSubtitleTrackById(mpv, id: already)
                    self.log("外挂字幕：\(url.lastPathComponent) 已在轨，直接选中")
                    return
                }
                self.executeMpvCommand(["sub-add", playable.path, "select", title, language])
                let wrapped = playable == url ? "" : "，PGS 已包成 TS"
                self.log("外挂字幕：手动挂载 \(url.lastPathComponent)\(wrapped)")
            }
        }
    }

    private func savedTrackPreference(kind: String) -> String? {
        guard let currentTrackPreferenceKey,
              !currentTrackPreferenceKey.isEmpty,
              let values = UserDefaults.standard.dictionary(forKey: Self.trackPreferenceDefaultsKey) as? [String: String] else {
            return nil
        }
        return values["\(currentTrackPreferenceKey)|\(kind)"]
    }

    private func saveTrackPreference(kind: String, signature: String) {
        guard let currentTrackPreferenceKey,
              !currentTrackPreferenceKey.isEmpty else {
            return
        }
        var values = UserDefaults.standard.dictionary(forKey: Self.trackPreferenceDefaultsKey) as? [String: String] ?? [:]
        values["\(currentTrackPreferenceKey)|\(kind)"] = signature
        UserDefaults.standard.set(values, forKey: Self.trackPreferenceDefaultsKey)
    }
    private func formatTime(_ time: Double) -> String { if time.isNaN || time < 0 { return "00:00" }; let t = Int(time); return t / 3600 > 0 ? String(format: "%02d:%02d:%02d", t/3600, (t%3600)/60, t%60) : String(format: "%02d:%02d", (t%3600)/60, t%60) }
    
    // ==========================================
    // 🌟 Phase 2 新增：手动调整字幕时间轴
    // ==========================================
    
    /// 调整字幕时间轴 (秒)
    /// 正数会让字幕调早（更前），负数调晚（更后）
    func adjustSubtitleDelay(by seconds: Double) {
        // 使用 IINA/VLC 兼容的逻辑：正数调早，负数调晚。
        // MPV 本身底层的 sub-delay 属性正好是反着的，所以我们取负数发送。
        let newMpvDelay = -(subtitleDelay + seconds)
        runOnControlQueue { [weak self] in
            guard let self else { return }
            mpv_set_property_string(self.mpv, "sub-delay", "\(newMpvDelay)")
        }
        // State 会在 updatePlaybackState 的下一帧被更新，从而同步 UI
    }
}
