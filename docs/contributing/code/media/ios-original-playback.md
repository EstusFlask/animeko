# iOS 原文件播放

Emby 和 WebDAV 原文件在 iOS 通过 mpv 播放。解析器使用原文件标记选择播放器，
网页视频和明确的 m3u8 地址由 AVPlayer 处理。
`AniIosMediampPlayer` 在两个内核间转发播放意图、倍率、音量和元数据。

`MpvPlayer` 使用 MPVKit 提供的 libmpv。支持 AVFoundation 输出的构建通过采样缓冲图层显示视频，
并在同一层合成内封字幕与文本外挂字幕，供 AVKit 画中画显示。画中画提供暂停、播放及前后各 15 秒的跳转，
切换前后台、跳转或等待首个新画面时保留上一帧。Metal 路径使用屏幕原生像素尺寸渲染，
UIKit 根据视频显示比例和当前视口缩放画面，暂停时也响应分屏及全屏尺寸变化。

Swift 桥接负责播放、跳转、速率、音轨和字幕。播放器等待原文件时间轴和起播位置就绪后自动续播，
同一轮提交的多个跳转请求合并到最后的位置。恢复应用时保留当前文件、播放意图、位置及字幕轨道。
mpv 原生字幕的默认回退字体为应用内附带的 Noto Sans CJK SC，供原始排版和画中画合成使用。
ASS/SSA 仍使用脚本中的样式和可用的内嵌字体。字体来源为 [Noto CJK Sans 2.004](https://github.com/notofonts/noto-cjk/releases/tag/Sans2.004)，
授权随应用打包在 `SubtitleFonts/OFL.txt`。

Animeko 主程序静态链接 MPVKit 自带的 FFmpeg。`application.framework` 链接动态的
`MediampFFmpegKit` 以支持 AVPlayer 转换，App 负责将其嵌入 IPA。发布检查验证这两个链接关系。

原文件以 HTTP Range 按需读取。Emby 同源地址的令牌可以通过 URL 传递。
携带私有 HTTP 请求头的链接使用会话内的字节中继，中继跨源跳转时移除私有请求头。
资源关闭时释放播放器、连接和中继。

GitHub Actions 的 iOS mpv 探针用带两条音轨和内封 ASS 的 MKV 验证 HTTP Range、
实际画面、挂载前起播的渲染尺寸、续播、拖动、外挂字幕、连续倍率切换和暂停时扩大视口。
探针的设备 IPA 可用于复测真实音频输出。
探针通过独立动态框架加载转换用的 FFmpeg，覆盖两个版本的 FFmpeg 在同一进程中的播放路径。
