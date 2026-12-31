# i短剧 · TVBox 与苹果 CMS 定制版

这是 [iDuanJu](https://github.com/my-name-is-alan/iDuanJu) 的个人维护分支。`keep-tvbox` 在 iPhone 和 iPad 上保留 **TVBox** 和 **苹果 CMS 采集站**，支持在真机上直接运行部分 JAR 点播站点，无需安卓设备桥接。

当前基于官方 **1.0.39（40）**，对应上游提交 [`cb0aac8`](https://github.com/my-name-is-alan/iDuanJu/commit/cb0aac818b923a68aaa95d6eb518ac7d0837fc36)。其他功能尽量沿用上游实现，Android 和桌面端没有额外定制。

## 与官方 iOS 版的差异

以下对比以该版本的 [iOS 源码](https://github.com/my-name-is-alan/iDuanJu/tree/cb0aac818b923a68aaa95d6eb518ac7d0837fc36/STV) 为准。

| 功能 | 官方 iOS 1.0.39 | 定制版 `keep-tvbox` |
| --- | --- | --- |
| TVBox | 无独立 TVBox 入口 | 支持单仓、多仓、点播、分类筛选、跨站搜索和 M3U / TXT 直播 |
| 苹果 CMS | 无内置采集站管理入口 | 支持 JSON / XML 接口，可在首页和搜索中使用，按站配置网络参数、测速及检测媒体地址 |
| 本机 JAR | 无本机 JAR 引擎 | 内置 Gnoix 使用的 OpenJDK Zero 与 JavaHost，支持部分 `type: 3`、`api` 以 `csp_` 开头的点播站点 |
| 备份与恢复 | 不提供这两个模块的配置管理 | 保留 TVBox 配置、苹果 CMS 站点及对应收藏和观看历史，兼容上游的备份和同步流程 |
| 系统要求 | iOS / iPadOS 16 起 | 默认带 JAR 的真机版要求 17 或更高版本，关闭 JAR 后可构建适用于 16 的版本 |

## 开启与导入

两个入口**默认关闭**。先打开 **我的 → 片源管理**，按需开启。应用不内置片源或订阅。

- 开启 **底部导航显示「TVBox」**。在底栏或 iPad 侧栏打开 **TVBox**，点右上角齿轮进入「TVBox 配置」。输入网址后点「导入」，也可以选「粘贴内容」「本地文件」或「手动加站」。
- 开启 **启用苹果 CMS 采集站**。在 **我的 → 插件 → ＋ → 添加苹果 CMS 采集站** 中填写接口地址。默认使用 HTTPS，可为单个站点设置 HTTP、局域网访问、请求头和超时。

## 本机 JAR 与网盘登录

1. 在 **TVBox 配置** 中确认来源可信，开启「信任这个配置」。
2. 在点播页选中 JAR 站点，点「查看授权」，选择「记住授权并加载本站」或「仅本次允许并加载本站」。首次使用可能需要下载、转换和初始化。相同订阅下的同一份 JAR 可复用转换缓存，空闲时会分批准备相邻站点需要的类。详情和播放优先于仍在排队的列表刷新。
3. 使用夸克、UC、百度网盘或阿里云盘的兼容线路时，在详情或播放中完成扫码。115 需要插件支持，目前适配了 Wex 登录回执。可在 **TVBox 配置 → 网盘登录** 分别查看保存状态或退出。站点返回完整凭证后，应用才会将其存入本机钥匙串，供同一订阅、同一份 JAR 的站点复用。

**从历史记录、收藏或继续观看打开 JAR 视频**时，应用会核对原订阅和站点。需要授权时，点「查看授权」→「记住授权并继续加载」。记住的授权仅在本机生效，正常重启后可复用。JAR 相关配置或已核验的文件变化、引擎启动失败、执行中断后需要重新确认。可在 TVBox 配置中撤销。仅恢复选站或显示记录不会启动 Java。

如果已保存的网盘凭证仍有效且站点支持复用，就无需重新扫码。站点自带设置页的登录提示不代表应用已保存凭证。

> [!WARNING]
> JAR 与应用在同一进程中运行，可以联网和读写应用数据。只授权你信任的配置。依赖安卓专用组件的站点可能无法工作，当前不支持 JAR 直播或独立的 `jsonExt` / `jsonExtMix` 解析。

## 获取与构建

[官方 Releases](https://github.com/my-name-is-alan/iDuanJu/releases) 提供上游安装包。要使用这里的定制功能，请从 `keep-tvbox` 构建并自行签名。本仓库不提供个人签名 IPA、证书或登录凭证。

在装有 Xcode 和 XcodeGen 的 Mac 上执行以下命令。工程打开后，在 Xcode 中选择 `STV` 和自己的签名团队。

```sh
git clone --branch keep-tvbox https://github.com/Liusixsix/iDuanJu.git
cd iDuanJu
xcodegen generate
open STV.xcodeproj
```

默认真机构建会下载并校验固定版本的 JAR 运行时。模拟器不包含本机 JAR 引擎。真机构建如需关闭引擎，可向 `xcodebuild` 传入 `IDJ_JAR=NO`。

- [本机 JAR 构建、授权与兼容性说明](Packages/LocalJAR/README.md)
- [TVBox Python 运行时](Packages/PythonHost/README.md)

## 许可与致谢

感谢 [iDuanJu 原作者及贡献者](https://github.com/my-name-is-alan/iDuanJu) 和 [Gnoix TVBox Runtime](https://github.com/oilycn/Gnoix-TvboxRuntimePlugin)。本分支沿用 [GPL-3.0](LICENSE)，第三方组件见 [许可清单](THIRD_PARTY_NOTICES.md) 和 [本机 JAR 声明](Packages/LocalJAR/NOTICE)。

本项目免费开源。请遵守上游关于禁止付费分发和售卖的声明。使用者应自行确认所导入内容的授权并遵守相关服务条款。
