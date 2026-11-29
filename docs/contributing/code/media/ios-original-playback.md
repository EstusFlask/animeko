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
外部媒体地址不附加 Emby token。VLC 3 可直接设置 User-Agent 与 Referer。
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
原生已在播放时，Mediamp 将缓存中的 Opening / Buffering 映射为已就绪并解除缓冲，
媒体时长与位置由同一会话快照持续更新。60 秒内未就绪作为打开失败报告，取消加载保持取消语义。

倍速调用 VLC 的连续播放倍率，音频启用 time stretching；长按松手恢复用户原倍率。
VLC 负责原生内封字幕、外挂字幕、音轨选择和字幕延迟。
此验证后端没有接入 AVPlayerLayer 画中画、AVKit 画质增强或应用文字覆盖层的简繁转换与高级外观。
这些能力不从 AVKit 的支持情况推定。

调试面板显示 VLC 返回的倍率、分辨率、解码与丢帧计数。
网络速度按原生输入字节计数采样，缓存满时停读属于背压；该值不代表网络带宽测试。

## 构建与验证

宿主 Podfile 固定 MobileVLCKit 3.7.5；仓库中的官方 podspec 固定归档 SHA256，
CI 的依赖准备脚本将其加入与 ONNX Runtime、Sentry 共用的本地 spec 仓库。
Swift 桥接文件属于 Xcode Sources，Kotlin 只依赖平台协议，不在 Kotlin/Native 侧直接链接 libVLC。
运行库来自 [VideoLAN 的 CocoaPods 发布](https://github.com/CocoaPods/Specs/blob/master/Specs/b/f/7/MobileVLCKit/3.7.5/MobileVLCKit.podspec.json)，
API 与源码见 [VLCKit 3.7.5](https://github.com/videolan/vlckit/tree/3.7.5)。

主机回归覆盖普通网页不创建 VLC、后端切换、长按倍率恢复、缓冲与播放意图、取消、seek、
API 来源标记与下载隔离，以及认证中继的 Range 和跨源重定向。
原生解码与性能需要在对应构建的 iPad 上验证：同一集从 0 和 600 秒冷缓存起播，
2.5× 连续运行 60 秒并检查进度约前进 150 秒、声音、同步、卡顿和掉帧。
将源站持续读取、播放器缓冲和实际播放分别比较，避免以瞬时速度替代播放效果。
