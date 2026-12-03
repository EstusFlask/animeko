# iOS 原文件播放

iOS 的 `AniIosMediampPlayer` 按当前媒体选择后端。Emby、WebDAV 的原文件声明
`WebVideo.preferOriginalFilePlayback`，API 解析在 iOS 为对应 `MediaData` 设置原文件播放标记。
普通网页视频、明确的 m3u8 地址和其他来源使用 AVKit；持久下载不携带此标记。

```text
Emby / WebDAV 原文件 → API 解析 → 原文件标记 → VLCKit
普通网页视频 / m3u8 → 现有平台兼容准备 → AVKit
```

`AniIosMediampPlayer` 保持共享播放器、控制器和弹幕的对象身份，切换后端时停止旧会话，
并转发当前后端的状态、进度、元数据和事件。倍率、音量、静音、宽高比跨后端保留。
VLC 按需创建；普通网页播放不会创建 VLC 实例。

## 原文件读取与认证

VLC 直接按原文件 URL 读取、解封装和解码。Emby 同源媒体地址使用编码后的 `api_key`，
外部媒体地址不附加 Emby token。VLC 可直接设置 User-Agent 与 Referer。
其他认证头由 `VlcOriginalPlaybackPreparer` 的会话内 HTTP 字节中继提供，例如 WebDAV Basic 认证。
中继保留 Range、206、Content-Range 与 Content-Length，按下游需求复制原字节；
不生成 HLS、不重编码音频、不把原文件下载到临时磁盘。
跨源重定向只保留 User-Agent 和 Referer，避免把初始主机的认证头传给另一主机。

原文件标记使媒体绕过 AVKit 兼容准备与 HLS 广告过滤、预缓存准备。
普通网页视频仍使用其现有平台准备、HLS 功能、字幕覆盖层、画中画和画质增强路径。

## 原生桥接与能力

`VlcPlayerBridge.swift` 通过 `ISwiftVlcPlayer` 返回原生 view、控制接口和快照，
`AniVlcMediampPlayer` 把快照映射到 Mediamp 会话状态机。打开失败、取消和关闭均停止原生输入；
seek 完成报告实际位置，旧会话的回调由会话 handle 丢弃。视图不接收触摸，长按等手势由 Compose 处理。
VLC 事件通过主线程队列更新缓存属性；快照同时携带直接读取的 `isPlaying`。
原生已在播放时，Mediamp 将缓存中的 Opening 映射为已就绪并解除初始缓冲。
缓存中的 Stopped 也以实际播放事实为准，停止事件只有在原生确实停止时报告结束。
媒体时长与位置由同一会话快照持续更新。已就绪后的缓冲进度独立于原生播放标志传递。
60 秒内未就绪作为打开失败报告，取消加载保持取消语义。
原生打开完整媒体时间轴。续播等待原生暂停以及已保存位置的 seek 完成，再应用倍率并自动播放。
播放中的跳转在暂停原生播放后清空旧音频，落点确认后继续播放；暂停中的跳转保持暂停。
准备与 seek 支持取消和超时，拒绝 seek 时报告打开失败。
每个输入使用独立的原生播放器，共享同一个 VLCLibrary。停止时解除 delegate 和 drawable，
缓存属性与异步停止事件归属各自的输入。媒体通过原生播放器的强关联保留，
VLCKit 排队回调持有播放器期间，其媒体描述符与 Objective-C user data 均保持有效。
快照的时长与统计读取该输入持有的媒体对象。暂停起播通过原生 start-paused 选项实现。

倍速调用 VLC 的连续播放倍率，音频启用 time stretching；长按松手恢复用户原倍率。
倍率命令按当前输入去重；暂停恢复只更新播放意图，保持原生倍率与音频处理连续。
播放意图开启时，缓冲中的倍率请求立即下发；暂停时保存倍率，恢复时应用保存的值。
原文件优先使用 `AVSampleBufferAudioRenderer` 输出，播放器在暂停和恢复时调整渲染时间轴。AudioUnit 是备用输出模块。
音频时钟驱动视频和字幕。网络预缓冲为 100 毫秒，以限制倍速切换时排队的旧倍率音频；
本地文件的播放缓存为 1000 毫秒。HTTP 原字节读取按下游需求进行。
VLC 4 管理音频缓冲和系统音频会话。iOS 发布使用的 VLCKit 每 50 毫秒报告一次 Apple 音频输出时钟，
让视频在倍率切换后及时跟上音频渲染位置。
VLC 负责原生内封字幕、外挂字幕、音轨选择和字幕延迟。字幕延迟随输入准备和暂停恢复应用。
原生字符串轨道标识映射为会话内整数，轨道列表变化不改变已有标识；输入字节计数使用 64 位。
此验证后端没有接入 AVPlayerLayer 画中画、AVKit 画质增强或应用文字覆盖层的简繁转换与高级外观。
这些能力不从 AVKit 的支持情况推定。

调试面板显示 VLC 返回的倍率、分辨率、解码与丢帧计数。
网络速度按原生输入字节计数采样，缓存满时停读属于背压；该值不代表网络带宽测试。
应用日志记录倍率请求、原生报告倍率、位置及音视频解码计数。每次倍率切换后的三秒内采样媒体位置和经过时间，
用于估算媒体时间轴的实际速率。音频输出日志统计 VLC 报告的欠载、缓冲清空及补静音事件。

## 构建与验证

发布和模拟器 CI 通过 `app/ios/scripts/build_vlckit.sh` 从固定的 VideoLAN 源码构建 VLCKit。
脚本应用 VLC 的跳转和暂停时钟修复，以及 iOS 音频时钟报告间隔。模拟器探针与 IPA 构建使用同一归档，
CI 校验 IPA 中的 VLCKit 二进制 UUID 与归档中的设备二进制一致。
依赖准备脚本可以通过 `--vlckit-archive` 将这个归档加入与 ONNX Runtime、Sentry 共用的本地 spec 仓库。
未传入归档时，podspec 指向 VideoLAN 固定的 VLC 4 开发构建 `VLCKit-4.0-20261109-1916.zip`。
Swift 桥接文件属于 Xcode Sources，Kotlin 只依赖平台协议，不在 Kotlin/Native 侧直接链接 libVLC。
Swift 模块为 `VLCKit`；桥接 API 以该归档中的头文件为准。
这是 CDCI 真机验证使用的开发运行库，原生兼容性和音画同步需要对应 IPA 的设备证据。

主机回归覆盖普通网页不创建 VLC、后端切换、长按倍率恢复、倍率命令去重、完整时长与暂停续播 seek、真实缓冲与播放意图、取消、seek、
API 来源标记与下载隔离，以及认证中继的 Range 和跨源重定向。
原生解码与性能需要在对应构建的 iPad 上验证：同一集从 0 和 600 秒冷缓存起播，
2.5× 连续运行 60 秒并检查进度约前进 150 秒、声音、同步、卡顿和掉帧。
验证暂停恢复、1×/2.5× 切换时的声音连续性，检查无声区间、路由变化与实际倍率回调。
冷启动后连续切集，检查崩溃报告与准备取消；从接近片尾的位置续播，核对总时长及字幕时间。
多次长按并松手后继续正常播放，确认口型与声音没有持续偏移，并检查弱网下的重缓冲。
将源站持续读取、播放器缓冲和实际播放分别比较，避免以瞬时速度替代播放效果。

独立模拟器验证使用 `app/ios/tests/run_vlc_rate_probe.py` 和应用的原文件播放选项。
通过 `VLC_PROBE_ARCHIVE` 指定 iOS 发布所用的 VLCKit 归档。
VLCKit 从支持 HTTP Range 的 Emby 形态端点读取合成 MKV，AVPlayer 播放同一素材的 MP4。两者在同一个 iPad 模拟器中
执行相同的 1×／2.5× 切换序列，覆盖单次和紧接着重复切换。VLCKit 检查已渲染视频帧的时间戳、松手后的最大帧间隔、
视频相对音频时钟的偏差，以及原生音频输出的欠载、补静音、异常清空和缓冲丢失。跳转与续播检查原生音频输出在目标位置之后的渲染记录。
在 macOS 安装 Xcode、iPad 模拟器和 FFmpeg 后运行 `python3 app/ios/tests/run_vlc_rate_probe.py /tmp/animeko-vlc-rate-probe`。
使用 `--transport-only` 可单独验证跳转和续播。
GitHub Actions 的 `vlc_simulator_probe` 输入可运行该探针并上传采样与原生日志。
模拟器验证原生播放器的时钟和音频缓冲统计，实际扬声器输出与音画同步仍由 iPad 验证。
