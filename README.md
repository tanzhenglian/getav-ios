# GetAV for iOS

面向 **GetAV (`https://getav.live/zh`)** 独立打造的原生 SwiftUI iOS / iPadOS 客户端，支持 iOS / iPadOS 26.0 及以上版本。

## 功能特性

- **五标签原生导航**：首页、发现、收藏、我的、搜索，采用 SwiftUI 系统标签栏（支持下滑自动收起）；首页再次轻点“首页”可平滑回顶或刷新。
- **首页与高速缓存**：
  - 适配 GetAV `/zh` 首页分区（大家正在看等）与「加载更多」续载；
  - 本地首屏快照秒开 + `HomeCovers` ImageIO 降采样、内存/磁盘二级缓存与前瞻预取；
  - 瀑布流列分配器锁定列号防抖动，浏览下滑时暂存新推荐并用顶部胶囊提示。
- **发现频道与索引目录**：
  - 最近更新 (`/zh/latest?sort=uploadDate&page=1`)、热门影片 (`/zh/hot`)；
  - 片库专区：有码、无码、AI 去码、精校字幕、4K 超清；
  - 动态影片分类：实时解析站点导航菜单并自动过滤重复项；
  - 索引目录：演员 (`/zh/stars`)、题材分类 (`/zh/genres`)、片商 (`/zh/studios`)、系列 (`/zh/series`)、番号前缀 (`/zh/codes`)、导演 (`/zh/directors`)；
  - 支持排序切换、页码跳转与滚动自动续载。
- **动态官方域名与自动测速**：
  - 支持从官方发布页 `https://getav.info/zh/` 动态提取 `Official domains` 官方地址列表；
  - 支持「自动选择最快地址」（启动静默并发测速并切换最低延迟地址）与「手动锁定」模式，以及自定义地址增删；
  - 发布页触发 Cloudflare 验证时可弹窗手动勾选并自动同步地址。
- **双模播放器与 AirPlay 投屏**：
  - **原生 AVPlayer 模式**：自动等待/跳过前置广告并识别 HLS 视频流，支持倍速（0.5×～2.0×）、长按 2.0×、双击 ±10s、WebVTT AI 精校字幕叠加与切换、精确时间跳转、AVKit 横屏系统全屏以及 `MediaSessionRelay` 本地/局域网代理（支持 AirPlay 隔空投屏到 Mac / 电视）；
  - **内嵌网页播放器切换**：右上角设置菜单或异常页一键切换至内嵌站点播放器。
- **站点安全验证**：统一居中 `CenteredVerificationOverlay`，支持 Cloudflare 验证框精准裁切，完成后自动续载当前页面。

## 构建

在 macOS 安装 Xcode，直接打开 `GetAV.xcodeproj` 或运行命令行构建：

```bash
xcodebuild -project GetAV.xcodeproj -scheme GetAV -configuration Release -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO build
```
