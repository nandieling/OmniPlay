# WebDAV 蓝光 ISO 主片段选择与整片时长（1.10）

日期：2026-11-26　范围：mac ARM / x64　影响文件：`PlayerScreen.swift`、`MediaLibraryManager.swift`、`SettingsView.swift`、`BusinessLogicIntegrationTests.swift`

## 现象

同一张蓝光盘 `/Volumes/1T/黑鹰坠落.Black Hawk Down 2001 2in1 2160p UHD Blu-ray DoVi HDR10 HEVC TrueHD 7.1 Atmos-x-man@HDSky`：

- 本地文件夹直接打开播放：进度条 2 小时 31 分，从头开始播。
- 同一台机器换成局域网挂载（WebDAV 源）播放：进度条只有 17 分 29 秒，而且落点在电影中间。

## 排查

库里两条播放记录把问题钉住了（`videoFile` 表）：

```
25AF3881… | sourceId=34  | direct | BLACK_HAWK_DOWN_2001__2in1_ULTRA_HD@X-MAN.iso | duration=9110.601   ← 本地直开，整片
D9F7F3A5… | sourceId=183 | movie  | BLACK_HAWK_DOWN_2001__2in1_ULTRA_HD@X-MAN.iso | duration=1049.984   ← WebDAV，17 分 29 秒
```

`1049.984s` 拿 `ffprobe` 去比对盘里的分段，正好等于 `BDMV/STREAM/00739.m2ts` 一条的长度：

```
[STREAM] 00739.m2ts  duration=1049.984000
```

也就是说 WebDAV 那条路根本没在放「一部电影」，而是在放**中间某一条 m2ts**。原因在两条路的实现不同：

1. 本地直开走 `hdiutil attach` 挂上 ISO，把挂载点当 `bluray-device` 交给 mpv，主片段、起始位置、总时长全部由 libbluray 负责，所以一切正常。
2. WebDAV 上的 ISO 走自研的 Range 代理（`RemoteISOImageParser` + `RemoteISOStreamProxy`）：自己解析 UDF，列出 `BDMV/STREAM` 下的 177 个 clip，再用 `MediaNameParser.selectedBluRayStreamIndices` 按体积/时长猜主片段——比较最大段与次大段是否落在 1.55× / 0.72× 的簇里。这条 heuristic 在这张 2in1 盘上必错：正片是 00725…00761 共 37 段、84GB，最大的一段（00753，13.6GB）在电影中间，于是只把一段当整片交给 mpv。同时这条路把 `isBluRayFolder=false`、`bdRoot=nil`，mpv 不知道自己在放蓝光盘，进度条自然就是那一段的长度。

盘里的播放列表其实一直写着正确答案（`BDMV/PLAYLIST` 共 183 条 .mpls），只是代理那条路没去读它。

## 修复

一、WebDAV 上的蓝光 ISO 优先走「系统挂载 + libbluray」，跟本地直开同一条路

`applyPreparedPlayback` 里把远程 ISO 的取源顺序改成：先 `NetFSMountURLSync` 把 WebDAV 目录挂到
`~/Library/Caches/OmniPlay/WebDAVMounts/<hash>`，拿到本地可读的 `.iso`，再 `hdiutil attach` 找出带 `BDMV`
的挂载点作为 `bluray-device`；挂载失败才退回 Range 代理，两条都不通才报错。挂载与代理的先后顺序做成设置项
「WebDAV 蓝光 ISO 用系统挂载播放」（`webDAVISOUseSystemMount`，默认开），NAS 吞吐吃不消时可以切回代理优先。

挂载点复用前用 `isReadableFile()` 真读一个字节：上次没卸干净的空壳、或者整个挂载已经失效时，宁可让代理去播，
也别拿着一个读不动的路径当可播放文件。

二、代理兜底时按播放列表挑主片段

`MediaNameParser` 新增 `bluRayPlaylistClipNames(from:)` 与 `selectedBluRayPlaylistClipNames(playlists:sizeOfClip:)`，
`RemoteISOImageParser` 新增 `bluRayMainFeatureStreamFiles(includeExtras:)`（UDF 里定位 `BDMV/PLAYLIST`，
读取上限 200 条 / 单条 256KB，整目录读取 4MB 封顶），读不到播放列表才退回原来的体积 heuristic，
日志里会打出 `selection=playlist` 或 `selection=size-heuristic`。

两个坑，都是拿真盘试出来的：

- 不硬啃 MPLS 的字段偏移。这张盘的压制工具写出来的 `ClipInformationFile` 只落在 STN 的 `p00725M2TS` 里，
  按规范偏移读 `NumberOfPlayItems` 拿到 14 而实际是 37 段。改成扫 ASCII clip 引用，出现顺序即播放顺序；
  先只认带 `p` 前缀的 STN 写法，整条列表都没有前缀时才降级扫裸 `00725M2TS`——裸扫会把字幕表里的 clip 名
  也捡进来（`00095.mpls` 一扫扫出 202 个引用）。
- 选列表不能纯比引用体积。2in1 盘里 `00911.mpls` 把 2160p 与 1080p 两个版本混在一起引用，89.8GB 比正片
  `00910.mpls` 的 84.75GB 还大，纯按体积会播成两个版本。打分改成 `体积 ×（0.25 + 0.75 × 连续性）`，
  连续性 = 最长连续 clip 号段 / 总段数，正片 37 段连续（权重 1.0）就压过了那条菜单列表。

## 验证

拿盘上真实的 183 条播放列表跑发布代码（`BDMV/STREAM` 177 个 clip 的真实体积）：

```
playlists parsed=183/183 streamClips=177
selected clips=37 first=00725 last=00761 bytes=84GB
equals main feature 00725...00761 = true
```

单元用例补在 `BusinessLogicIntegrationTests`：「MPLS clip refs come out in playback order」覆盖 37 段顺序、
大小写混写、前缀严格性、垃圾字节；「Main feature follows the playlist, not the biggest single clip」刻意把混合
菜单列表的引用体积做得比正片还大，只有连续性这一项能把它压下去，另外钉住「引用了盘里没有的 clip 整条作废」
和「只有一段时不冒进」。x64 工程同步后 `-destination 'platform=macOS,arch=x86_64'` 编译通过。

## 遗留

- 代理那条路仍然拿不到每条播放列表的分段时长（MPLS 字段偏移在这张盘上不可靠），所以只有走系统挂载时进度条
  才是整片长度；这也是把系统挂载设为默认的原因。
- 库里那条 WebDAV 记录的 `duration` 已经写坏成 1049.984，保存进度时取的是 `max(新值, 旧值)`，
  下次用修好的路径播一次就会被抬回 9110.6，不需要额外清洗。


## 追加：播放页与详情页的时长（同日二轮）

主片段选对之后仍然有两处时长不对：

- 播放页进度条显示 11 分 03 秒（= 第一条片段 00725.m2ts 的时长），不是整片。
- 详情页显示 17 分 29 秒，是上一轮那次的残留：关窗时写库用的是引擎快照时长，而引擎在代理模式下
  只报当前那一条 m2ts，`max(新值, 旧值)` 又把老的 1049.984 钉住不放。

```
25AF3881… | sourceId=34  | direct | duration=9110.601
D9F7F3A5… | sourceId=183 | movie  | duration=1049.984   ← 00739.m2ts 一条的长度
```

系统挂载那条路本来就不会有这问题（libbluray 直接给整片时长），是挂载在 NAS 上没成功才退到代理：
`~/Library/Caches/OmniPlay/WebDAVMounts` 里只留下三个空的挂载点目录，说明三个候选全部失败。

改动：

1. `RemoteISOClipProbe` 从 TS / m2ts 字节里量每条片段的时长：读片段头 1MB 与尾 4MB，取最早与最晚的
   PES 时间戳（90kHz）。TS 包对齐用「连续 8 个包都能看到 0x47」确认，蓝光 m2ts（4 字节等时时间戳 +
   188 字节包）与纯 .ts（188 字节）都认；对齐起点必须跟着 `absoluteStart` 走，尾部 Range 是从文件中间
   切的，起点错一格就什么都扫不出来。
2. 代理模式下播放页时间轴 = 前面几条时长之和 + 当前这条里的位置；拖进度条按整片比例换算回「第几条
   + 条内秒数」。（片段之间的刻度三轮里撤掉了，理由见下一节。）
3. 量好的整片时长立刻写库（只朝大改），详情页不用等关窗；关窗时 `durationToSave` 取
   `max(量出的整片, 引擎快照)`，「已播放」判定也改用整片进度，不再被单条片段骗成看完。
4. 挂载候选补上 `webdav://` / `webdavs://` 写法（NetFS 认这套 scheme，有些服务器用 http(s) 挂不上），
   并给整轮试挂加 12 秒总时限，到点直接走代理，别让用户对着转圈的播放窗干等。

验证（跑的是发布代码，盘是这张真盘）：

```
clips=37 probedTotal=8657s expect≈8659s bad=0 elapsed=1.2s
```

37 条片段逐条与 ffprobe 相差都在 3 秒内。单元用例补了两条：合成的 TS 流（含 4 字节前缀的 m2ts 与纯
.ts、从包中间切开的尾部）首尾时间戳都要读到，垃圾字节与只有同步字节没有 PES 的情况必须返回 nil。

注意代理模式下的整片时长是「节目本身的长度」（这张盘 8657s ≈ 2 小时 24 分，与影片 144 分钟的官方片长
一致），系统挂载/本地直开走 libbluray 时是 9110s ≈ 2 小时 31 分，多出来的是播放列表在片段之间留的
空档。库里的时长只朝大改，所以走过一次挂载的那条记录会停在更准的 9110。

## 追加：播放页刻度与详情页闪烁（同日三轮）

反馈两件事：代理放这张盘时进度条「变成一段段」，而且总时长还是单条片段的 11:03；关掉播放页回到详情页，
过两秒页面会闪一下。

### 一段段 + 总时长不对

两个 gate 用了不同的判据。进度条上那段叠加绘制（`playbackTimelineSlider` 里的 `if
usesWholeMovieTimeline && playerTimelineSegments.count > 1`）按整片判据画，左右两个时间文字却还挂在
`isMultipartMoviePlayback` 上：

```swift
Text(isMultipartMoviePlayback ? playerTimelineCurrentText : playerManager.currentTime)
Text(isMultipartMoviePlayback ? playerTimelineDurationText : playerManager.remainingTime)
```

代理放蓝光时 `isMultipartMoviePlayback` 是 false（库里就一个文件），于是文字取 mpv 的单条片段值，
00:38 / -10:25 加起来正好是 00725.m2ts 的 663 秒；而整片时间轴已经生效，底下按 37 条片段画出的刻度和
白线就全露出来了，看着就是「一段段」。

改动：

1. 两个时间文字统一改走 `usesWholeMovieTimeline`，和 slider 的 `get:`、刻度绘制同一个判据。
2. `playerTimelineSegments` 撤掉为 `remoteISOClipDurations` 生成的 `remote-iso-*` 分支。盘内片段边界是
   蓝光播放列表自己切的，对用户不是可点的章节，真多文件电影（上下两部那种）的刻度照旧保留。

### 关窗回详情页闪一下

`persistAndStopPlaybackIfNeeded` 关窗时写完进度就异步广播 `.libraryUpdated`（mpv 收尾、hdiutil detach、
代理注销把协作线程池占住，这条广播常常晚一两秒才到，正好是用户说的「过两秒」）。详情页收到后跑
`refreshMovieMetadata`，它无条件写一遍 @State：`displayedMovie`、`displayMovieTitle`，再
`refreshLocalPoster()`、`loadFileDetails`、`loadDoubanMetadata`。`@State` 只要赋值就 `objectWillChange`，
哪怕写进去的值一模一样，整页（毛玻璃背景 + 海报 + 剧集网格 + 评分/类型/导演/简介）就重建一次。
`refreshLocalPoster` 更贵：每次都从磁盘重新解码一张 `NSImage`，换一张图等于让 `radius: 80` 的毛玻璃背景和
所有剧集缩略图的 `fallbackImage` 重建；临时读不到还会把 `localPoster` 抹成 nil，背景直接塌成主题色。

改动（都挂在 `OmniPlay/MovieDetailView.swift`）：

1. `Movie` / `VideoFile` / `DoubanMetadata` 补 `Equatable`（存储字段全是值类型，编译器合成），
   `EpisodeItem` 跟着补。
2. `refreshLocalPoster(force:)`：记住当前解码的海报路径，同一条路径只解一次（读失败也记住，免得每次广播
   都重读一遍再把 nil 写一次），只有海报下载完成的 `PosterUpdated_*` 广播才 `force: true` 强制重解。
3. `displayedMovie`、`doubanMetadata` 与 `loadFileDetails` 里的 `videoFiles` / `allEpisodes` /
   `availableSeasons` / `isTVShow` / `cacheSupportByFileId` / `selectedSeason` / `currentVideoFileId`
   全部改成「值不同才赋值」；连播选集那段先算进 `resolvedSeason` / `resolvedFileId` 局部变量再比。

这样一条什么都不改的广播落到详情页就是零 @State 写入，页面不动；进度真变了仍然只更新该变的那一小块。

验证：ARM `platform=macOS,arch=arm64` 与 x64 `arch=x86_64` 均 BUILD SUCCEEDED，两份工程
`OmniPlay/`、`OmniPlayTests/`、`OmniPlayUITests/` 除 `*.entitlements` 外字节一致；
`-only-testing:OmniPlayTests -parallel-testing-enabled NO` → `Test run with 119 tests in 14 suites passed`
（含上一轮补的两条 TS 片段时长用例）。

---

## 同日追加：外挂字幕卡顿与「崩溃」日志

### 现场

`/Volumes/1T/Fjord…CHORTLE/01.mkv`（3840x2160 HEVC Main10 23.976fps，8798s，5 条内嵌 subrip）
带同名 `01.srt` 播放卡顿，把 `01.srt` 改名（不外挂）就不卡；用户另外把字幕封装进
`/Volumes/1T/电影/峡湾…LuckWeb/峡湾…LuckWeb.mkv`（19.2GB，6 条 subrip）后挂载文件夹播也卡，
并交来 `/Volumes/1T/崩溃.rtf`。

### 崩溃日志不是我 App 的

`崩溃.rtf` 落在 16:45，`~/Library/Logs/DiagnosticReports` 当天 16:39 之后清一色是
`mpvprobe-*.ips`——那是我为量卡顿临时搭的 libmpv 命令行探针（未签名裸二进制，
`-[NSApplication init] _RegisterApplication` 走到 WindowServer 注册时 abort）。
当天没有任何一条觅影/OmniPlay 的崩溃报告。探针与它 `/tmp/mpvprobe` 下的产物用完即删。

### 卡顿的实测办法与结论

探针复刻 App 的全部 init 选项（`hwdec=videotoolbox`、`vo=gpu-next`、`gpu-api=metal`、
`target-colorspace-hint=yes`、`profile=gpu-hq`+`scale/cscale=spline36`、`video-sync=audio`、
`ao=avfoundation,coreaudio`、`cache=yes`、`demuxer-max-bytes=256MiB`、`stream-buffer-size=2MiB`、
`sub-auto=no`、`slang=…`），渲染尺寸取播放页真实的 2940x1846，每秒打印
`time-pos / wallRate / estimated-vf-fps / frame-drop-count / decoder-frame-drop-count / demuxer-cache-duration / sid`。

封装了中文字幕的那份（文件干净：抽样 128 个 1MiB 块全零 0.0%，尾部非零）：

| 字幕 | 时长 | frame-drop-count | vf-fps | wallRate | 缓存提前量 |
| --- | --- | --- | --- | --- | --- |
| 关 | 60s | 0 | 23.976024 | 1.00 | 105~116s |
| 选中中文轨（sid=6） | 60s | 一次 25 帧的突跳 | 23.976024 | 1.00 | 105s |
| 选中中文轨 | 110s | 0 | 23.976024 | 1.00 | 118s |
| 选中中文轨 + `sub-gpu=no` | 25s | 一次 25 帧的突跳 | 23.976024 | 1.00 | — |

字幕逐条上屏时不掉帧、不缺速率，缓存一直压着 100 秒以上——**libass 出图不是瓶颈**。
唯一看得见的字幕代价是「第一条字幕第一次上屏」那种一次性约 1 秒（25 帧）的跳帧，
出现得不稳定（6 次里 2 次），且 `sub-gpu=no`（走 CPU 混合）更容易撞上。

真正稳定复现的卡顿在 `01.mkv`：App 自带的容器体检直接判它坏了——
「SeekHead 指的 seek 索引读不出来，内容里还有大片全零；抽样中全零块占 23.5%（共 128 处）」，
mpv 侧同步持续打 `[mkv] Corrupt file detected. Trying to resync…`，从 220s / 3600s 起播时
`time-pos` 会长时间不推进（seek 进损坏区）。这种文件的表现就是卡顿加进度乱跳，
跟字幕无关，建议跟源重新拷一次并校验。

### 落的两处改动（`OmniPlay/MPVPlayerManager.swift`）

1. 外挂字幕提前到起播前挂：`applySidecarSubtitlesIfNeeded(for:signature:then:)` 加 `then` 回调，
   `loadFiles` 在 `loadfile` 之后把 `sid` 的决策（`no` / `auto` / 沿用刚挂的同名轨）放进
   `applyInitialSubtitleSelection`，等非蓝光分支的同名外挂字幕挂完再落地。原先是等第一轮
   轮询才 `sub-add`，等于在正常播放中途改引擎状态。
2. 别再重复写 `sid`/`aid`：新增 `applyTrackSelection(_:property:id:logLine:)`，先读当前选中值，
   已经在放这条轨就直接不写。`selectSubtitleTrackById` 与 `fetchTracksFromEngine` 里
   恢复音轨、恢复/自动选字幕那四处全改走它。外挂字幕 `sub-add … select` 已经把轨选上，
   轨道数变化紧接着又触发一趟按偏好补选，重复写同一条 `sid` 会让 mpv 拆掉字幕解码器重建、
   libass 重新出一帧，正是「刚起播卡一下」。顺带把重复的日志收进 helper，只在真写了的时候打。

验证：ARM `arch=arm64`、x64 `arch=x86_64` 均 BUILD SUCCEEDED，两份工程 `OmniPlay/`、
`OmniPlayTests/`、`OmniPlayUITests/` 除 `*.entitlements` 外字节一致；
ARM `-only-testing:OmniPlayTests -parallel-testing-enabled NO` → `Test run with 119 tests in 14 suites passed`。
真机 4K 观感需重新打包 `/Applications/觅影.app` 后确认。
