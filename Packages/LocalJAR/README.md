# i短剧本机 JAR

本模块只服务于定制版 TVBox 的 `type: 3` 且 `api` 以 `csp_` 开头的点播站点。真机包内静态链接 Gnoix 使用的 OpenJDK Zero 和 JavaHost，首次使用时启动，不需要 JIT、安卓设备、单独安装插件或对外开放控制服务。JS、Python、苹果 CMS 和普通直播仍走原路径。

## 构建

在仓库根目录执行 `xcodegen generate`，再用原有 STV scheme 构建。设置集中在 `Packages/LocalJAR/build.yml`，由根目录的 `project.yml` 引用。没有生成的 Xcode 工程或预编译运行时需要提交。

- 默认真机版本为 arm64、iOS 17+。预构建脚本下载 [AppleRuntime-ios.tar.gz](https://github.com/oilycn/Gnoix-TvboxRuntimePlugin/releases/tag/v1.0.0)，存入忽略目录 `third_party/jar-ios/`。每次先验证固定的 SHA-256。缺失或校验失败会停止构建。
- 离线构建时可预放同名文件，或向 xcodebuild 传入 `IDJ_JAR_ARCHIVE=/绝对路径/AppleRuntime-ios.tar.gz`。更新运行时需同时核对摘要、JNI 入口、JavaHost 请求格式、包内资源与授权说明，参见 [NOTICE](NOTICE)。
- 静态链接的 OpenJDK 在读取虚拟机参数前就会根据主程序路径查找系统模块。必须保留 `STV.app/lib/lib/modules` 和 `STV.app/JavaHost/host.jar`。将它们放入 `STV.app/LocalJAR/` 会导致虚拟机启动失败并退出整个应用。该子目录只保留版本和许可文件。
- 模拟器自动排除引擎。在真机命令中追加 `IDJ_JAR=NO` 可构建不带 JAR 的 iOS 16+ 版本。不要对带引擎的可执行文件额外 strip 导出符号，JNI 依赖按名称查找。
- 上游更新后重新运行 `scripts/check-tvbox-upstream.sh`，确认 XcodeGen 的 include 和局域网用途描述仍在。若上游提高最低系统版本，调整本目录中的最低版本设置。

## 授权与限制

在 TVBox 配置中先信任来源，再开启“本次允许此配置运行 JAR”。授权仅在当前应用进程内生效。重新启动后不会恢复旧授权，历史记录和上次选中的 JAR 站点也不会触发自动预加载。点选站点或点击“加载本站”后才会进入该站点，主动搜索和测速也可能调用已授权站点。

首次获取文件时会绑定实际内容。配置中的 JAR 站点或文件发生变化时，需核实来源并重新授权。删除配置、取消信任或关闭开关会撤销后续调用权限。授权不参与应用的配置同步。

JAR 在应用进程内执行，可以读写应用数据和自行联网。应用的下载策略只约束宿主发出的请求。撤权会中断请求并阻止后续调用，不能强制卸载已启动的 JVM 或保证插件自建线程已经退出。如需彻底结束，应退出应用。请只授权可核实的可信代码。错误的本机库或插件异常退出可能导致应用闪退。

- 支持普通 JAR 和包含 classes.dex 的归档，单个文件不超过 20 MiB。站点级 jar 优先，未配置则使用全局 spider。解析和下载由 TVBox 引擎处理。带 MD5 的引用会额外校验。使用缓存时会再核对内容。
- 支持首页、分类与筛选、搜索、详情、播放地址、部分站点动作和标准 /proxy 的缓冲媒体响应。本机代理只转交给对应配置、已就绪且仍有权限的站点。无法保证 Android 专用组件、依赖特定本机库或需要交互登录的站点可用。
- 此 JavaHost 没有提供独立的 jsonExt / jsonExtMix 解析器或 liveContent 直播接口。不要将它们与 type 3 点播站点混淆。

## 加载与排查

- 打开普通详情时，换源按钮只读取已配置的站点清单。读取清单不会预热或执行上次的站点。用户选中 JAR 站点或发起需要该站点的操作后才进入本机引擎。
- 首次加载仍包含下载、DEX 转换和站点初始化。同一订阅下，内容和运行时版本都相同的 JAR 可复用转换结果。站点数据目录保持隔离。真机首次成功启动后约 5 秒，在前台且电量模式和温度允许时，可对已识别的 DEX 尝试一次小批量预转换。普通 class 文件和使用独立加载器的加固 JAR 可能跳过这一步。
- 同时处理至多两个普通 JAR 请求。播放、详情等交互请求优先于等待中的全站搜索和测速，争用这两个名额时最多等待 8 秒。站点内部仍串行执行。初始化、首页和分类各给 JavaHost 90～150 秒，另留 5 秒返回结果，归档下载另有 30 秒。热启动后的搜索、详情和播放按站点配置取 10～20 秒，默认 15 秒，外层另留 2 秒。这些是分段时限，多条线路和冷启动的总等待可能更长。
- 本机引擎在播放期间可展示 UC 或夸克登录码。混合站点在详情阶段发起的夸克扫码也能显示。只接受当前请求的新登录提示，扫码等待最多 180 秒。核对站点及授权内容后再扫码。可尝试打开本机官方客户端，打不开时用另一台设备扫码。取消或过期时中断当前登录，播放器可能继续尝试其他线路。登录完成后由站点继续获取播放地址。只信任你了解的第三方插件，登录可能让插件获得账号访问权限。
- 站点设置支持滚动列表、嵌套按钮、单选、多选、开关和可点整行。等待登录选项或二维码出现时只刷新窗口状态，不会重复点击或自动授权。显示的二维码可在本机识别，仅对符合已知夸克登录格式的单一二维码提供手动打开客户端的入口。依赖完整安卓界面、输入框或外部组件的操作仍可能失败。
- 同一运行配置、同一站点、同一影片并发打开详情时，共用一次正在执行的 JAR 调用。只在内存中短暂复用已映射、有剧集的详情，每个仓库最多 8 条，保留 45 秒。不会缓存登录通知或播放接口的响应，失败和空列表可立即重试。授权、设置和登录状态变化时会更新缓存版本，并通知应用丢弃关联的旧详情。页面全部退出、移除站点或重启配置会取消相应请求。第三方 JAR 内部仍可能同时查询其他网盘，应用侧无法用通用参数关闭。
- JAR 详情优先显示能直连的线路。网盘线路中优先显示“夸克”和“夸父”，集序相同时先尝试智能线路，保留原线路和剧集编号供历史恢复。主动取消播放时的夸克扫码后，同站同集 10 秒内不重复弹出夸克授权。自动换线复用播放器的同集匹配和次数限制，仍可手动切换。
- 夸克扫码确认和账号就绪会分步显示。手动登录只采信插件给出的明确通知。标题、空白弹窗、一次 HTTP 成功都不能确认登录。站点能否保留账号、是否共用账号由插件及其运行模式决定，定制层不会跨站传递网盘凭据。使用第三方网盘源可能涉及自动转存和删除，请核对站点权限及网盘变动。
- 解析夸克多画质列表时保留各条地址。遇到 JavaHost 有效的动态媒体地址时优先使用可用的直连备选，必要时通过内置 directMedia 获取经过校验的加密连接地址。普通 /proxy 请求仍走原路径，不开放额外端口。
- 系统日志中筛选 TVBox JAR stage 可检查排队、初始化、详情、扫码确认、账号就绪、获取地址和生成播放流的耗时。每项以毫秒计，登录阶段相对当前请求开始计时，不要将重叠时段直接相加。新增计时不含账号、地址、片名或请求内容。
- 首页可以只有分类，分类与搜索需要返回列表。缺少字段、请求被中断和确实没有内容分别显示。测速不会把没有分类和推荐的 JAR 首页标成可用。引擎能启动不代表第三方站点支持 iOS。

## 验证

模拟器上运行 STVTests 中的 LocalJarTests、LocalJarAuthorizationTests、JarArchiveTests、JarConversionCacheTests、JarProxyTests、JarLoginTests、JarQuarkSessionTests、JarPlaybackTests、JarQuarkTests、JarSettingsTests、JarDetailRequestsTests、JarLineTests、TVBoxEngineTests 和 TVBoxRuntimeTests，验证授权、协议、文件校验、取消和代理路由。模拟器的协议测试使用可注入的响应，不会执行第三方 JAR。

真实 JVM 冒烟测试使用自写的 `STVTests/Fixtures/local-jar/Offline.java`。在 iOS 17+ 真机上运行 `LocalJarTests/testDeviceRuntimeRunsOfflineFixture`。示例只返回离线 JSON 和 .invalid 域名，无需加载公网订阅或请求媒体，示例 JAR 只进测试包。可用 JDK 17 从源码重建，以下命令中的 JAVA_HOST 指向解压后 iphoneos/Resources/JavaHost 目录。

```sh
fixture=STVTests/Fixtures/local-jar
classes=$(mktemp -d)
javac --release 8 -g:none -encoding UTF-8 -cp "$JAVA_HOST/host.jar" -d "$classes" "$fixture/Offline.java"
jar --create --file "$fixture/Offline.jar" --no-manifest --date=2020-01-01T00:00:00Z -C "$classes" com/github/catvod/spider/Offline.class
```
