# 构建指南

- [最快的方式：运行脚本](#最快的方式运行脚本)
- [用 Xcode 构建和运行](#用-xcode-构建和运行)
- [服务器、网页版和 Docker](#服务器网页版和-docker)
- [浏览器扩展](#浏览器扩展)
- [其他平台](#其他平台)
- [配置](#配置)
- [构建目录](#构建目录)
- [开启苹果平台的分享扩展](#开启苹果平台的分享扩展)
- [测试](#测试)
- [GitHub Actions 自动构建和发布](#github-actions-自动构建和发布)
- [常见问题](#常见问题)

## 最快的方式：运行脚本

```bash
scripts/build.sh
```

macOS 和 Linux 上用 `scripts/build.sh`，Windows 上用 `scripts/build.ps1`。脚本会构建这台电脑能构建的所有版本，安装包放在 `build/apps`。

缺少的工具会询问是否安装（Rust、Flutter、Android SDK 等），不回答「是」就不会安装。执行时加上 `--yes` 可以全部自动同意。

| 命令 | 作用 |
| --- | --- |
| `scripts/build.sh --list` | 列出所有构建目标，以及各自能在什么系统上构建 |
| `scripts/build.sh native-macos flutter-android` | 只构建指定的目标 |
| `scripts/build.sh --check` | 只检查工具是否齐全，不安装也不构建 |
| `scripts/build.sh --configure` | 只生成 Xcode 工程、准备构建目录，不构建 |
| `scripts/build.sh --yes` | 缺什么都自动安装 |

| 构建目标 | 产物 | 构建环境 |
| --- | --- | --- |
| `native-macos` | 原生 Mac 版 `.dmg`（临时签名） | Apple Silicon Mac + Xcode |
| `native-ios` | 原生 iOS 版未签名 `.ipa` | Mac + Xcode |
| `flutter-ios` | Flutter iOS 版未签名 `.ipa` | Mac + Xcode |
| `flutter-android` | Android `.apk`（只有 arm64-v8a） | macOS、Linux 或 Windows |
| `electron-linux` | Linux 桌面版 `.AppImage`（React + Electron），本机架构（amd64 或 arm64） | Linux |
| `electron-macos` | 同一个桌面版的 Mac 测试包（不默认构建、不发布） | Mac |
| `windows` | 原生 Windows 版 `setup.exe`（WinUI 3），本机架构（x64 或 ARM64） | Windows 11（`build.ps1`） |

本机模型只在 GPU 上运行，从不使用处理器。Windows、Linux 和 Docker 的安装包只带 Vulkan 后端（AMD、Intel、NVIDIA）。CUDA（NVIDIA，更快）是单独的组件，由用户在 AI 页面下载，放在模型文件夹的 `.cuda` 里，更新应用后保留；两者都有时由程序选择更快的那个。组件用 `scripts/build.sh cuda-pack`（Linux）或 `build.ps1 cuda-pack`（Windows x64）构建，需要 CUDA 工具包（`nvcc`、`CUDA_PATH`）。它必须和引擎配套：名字写在 `core/engines/llama/cuda-pack.txt`，升级 llama.cpp 或 CUDA 时要改名，否则测试不通过。CI 发现这个名字还没有发布时，会构建并发布到 `cuda-<名字>` 这个 Release；这个 Release 不能删，正在使用的应用要从那里下载。Windows ARM64 版没有本机模型（这类设备的显卡是高通的），不构建 llama.cpp，外部模型照常可用。

构建脚本无法帮你安装的前提条件：

- **Apple 平台**：完整的 Xcode（从 App Store 安装并打开一次），不是只装命令行工具。`build.sh` 缺 CocoaPods、CMake 时会用 Homebrew 安装，所以最好也装好 [Homebrew](https://brew.sh)。
- **所有平台**：Python 3、Git。

如果电脑上已经有 SDK，可以用环境变量指定，避免重复下载：

| 环境变量 | 作用 |
| --- | --- |
| `FLUTTER_ROOT` | 已有的 Flutter SDK（版本应与 `flutter/.fvmrc` 一致，不一致时脚本会提醒） |
| `ANDROID_HOME` | 已有的 Android SDK |
| `TL_UPDATE_REPO` | `owner/name`，打开「检查更新」。本地构建通常留空，这时应用不会联网检查更新 |

## 用 Xcode 构建和运行

第一次打开前，先检查工具，再运行一次 `--configure`。原生版的 Xcode 工程不在 Git 里，由 XcodeGen 按 `Apple/project.yml` 生成；这一步还会让所有产物都放到构建目录：

```bash
scripts/build.sh --check
```

```bash
scripts/build.sh --configure
```

`--check` 只列出缺少的工具（Rust、XcodeGen、Flutter、CocoaPods 等），不安装；加上 `--yes`（`scripts/build.sh --check --yes`）会把缺少的装上。Xcode 的构建按钮本身不安装任何工具，缺少时会提示运行它。

### 原生版

```bash
open Apple/TwimShelf.xcodeproj
```

- **Mac 版**：选择 `TwimShelf-macOS` scheme，点击运行。**不需要任何开发者账号**，默认使用临时签名，可以直接在这台 Mac 上运行。
- **iOS 版**：选择 `TwimShelf-iOS` scheme，选择模拟器或者真机。
  - 模拟器：直接运行。
  - 真机：打开 `TwimShelf-iOS` target 的 **Signing & Capabilities**，在 **Team** 里选择自己的账号，然后点击运行。免费的个人账号也可以，需要 App Group 的分享扩展默认是关闭的。
- **Mac 版要长期使用**：在 Mac target 的 **Signing & Capabilities** 里勾选 **Automatically manage signing** 并选择 Team，之后重新编译时系统钥匙串不会反复询问权限。

Rust 核心会在构建时自动编译，使用 `rust-toolchain.toml` 固定的 Rust 版本（rustup 第一次用到时自动安装）。第一次构建还要下载 Swift 依赖（约 500 MB），需要等一段时间。改了 `project.yml` 之后，下一次构建会自动重新生成工程。

### Flutter 版

```bash
open flutter/app/ios/Runner.xcworkspace
```

选择 `Runner` scheme 点击运行即可。scheme 的预处理步骤会准备好配置、Dart 依赖、Rust 核心和 CocoaPods；Flutter SDK、Rust、CocoaPods 和 CMake 需要先装好（`scripts/build.sh --check flutter-ios`）。这些步骤的输出在 `build/cache/logs/xcode-prepare.log` 里。

签名方式和原生版相同：iOS 真机在 `Runner` target 里选择自己的 Team。

### 不通过 Xcode

把 10 位的 Team ID 写进 `Local.xcconfig` 的 `TL_TEAM`（见[本机设置](#本机设置localxcconfig)）。Team ID 可以在 [Apple Developer 账号页面](https://developer.apple.com/account)或 Xcode 的账号设置里查到。这个文件不进 Git。

### 安装到真机和本机（命令行）

先在 `Local.xcconfig` 里填好 `TL_TEAM`。不指定 `-derivedDataPath` 时，产物在构建目录的 `cache/xcode/native` 里，文件夹名由 Xcode 决定；这里指定它，是为了让产物的路径固定（这份缓存是单独的，第一次会重新下载 Swift 依赖）：

```bash
C=$(python3 scripts/apply.py where cache)
```

```bash
xcodebuild -project Apple/TwimShelf.xcodeproj -scheme TwimShelf-iOS -configuration Release -destination generic/platform=iOS -derivedDataPath "$C/xcode/TwimShelf" -allowProvisioningUpdates build
```

```bash
xcrun devicectl list devices
```

```bash
xcrun devicectl device install app --device <设备 UDID> "$C/xcode/TwimShelf/Build/Products/Release-iphoneos/TwimShelf.app"
```

Mac 版把 scheme 换成 `TwimShelf-macOS`、destination 换成 `'platform=macOS,arch=arm64'`，产物在 `Release/TwimShelf.app`，拷到「应用程序」即可。Flutter 版在 `flutter/app` 里先运行 `flutter build ios --release`，再运行 `flutter install -d <设备 UDID> --release`（`flutter/app/build` 是指向构建目录的链接）。

## 服务器、网页版和 Docker

### Docker 镜像（Linux 服务器）

```bash
scripts/build.sh docker
```

- **版本号**：服务器自己的版本号，取自 `server/Cargo.toml`，写进镜像标签 `twimshelf:<version>`、镜像元数据和服务器报告的版本（见下文「版本号」）。
- **构建目录**：镜像另外打包成 `build/apps/TwimShelf-<version>-docker-linux-<架构>.tar.gz`，可以拷到别的机器上 `docker load`。
- **Bundle ID、签名、分享扩展**：服务器用不到，不受影响。

全部编译都在镜像里完成（Rust 服务器和 React 网页版），本机只需要 Docker，不需要 Rust 或 Node。Docker 自己的构建缓存放在 Docker（或 OrbStack）的磁盘镜像里，不在 `build` 里，要换磁盘请在 Docker 的设置里移动它的数据位置。不用脚本时也可以直接构建：

```bash
docker build -f docker/Dockerfile --build-arg VERSION="$(python3 scripts/apply.py version server)" --build-arg RUST_VERSION="$(sed -nE 's/^channel *= *"([^"]+)".*/\1/p' rust-toolchain.toml)" --build-arg NODE_VERSION="$(tr -d ' \n' < web/.node-version)" -t twimshelf .
```

运行、登录、更新和公网访问见 [docker/README.zh-CN.md](../docker/README.zh-CN.md)。

### 不用 Docker 开发

网页版（React，构建到 `web/app/dist`；Node 的版本在 `web/.node-version`）。开发时也可以用 `npm run dev`，见 [web/README.md](../web/README.md)：

```bash
cd web && npm ci && npm run build
```

服务器（Rust 产物放进构建目录）：

```bash
cargo build -p tl-server --release
```

```bash
TL_DATA=/某个测试目录 TL_WEB=web/app/dist TL_PORT=2778 "$(python3 scripts/apply.py where cache)/cargo-target/release/twimshelf-server"
```

`core` 和 `server` 是同一个 Cargo workspace（根目录的 `Cargo.toml`），共用一份 `Cargo.lock`。

服务器报告的版本就是 `server/Cargo.toml` 的版本，也是 Docker 镜像的版本。网页版的远程调用（`web/packages/core/src/generated/bindings.ts`）和服务器的分发表（`server/src/dispatch.rs`）由 `scripts/bindings/web.py` 从核心的 C 头文件 `core/include/tl_core.h` 生成，给核心加了新函数后运行一次（Windows 版的 `windows/TwimShelf/Core/Native.g.cs` 同样由 `scripts/bindings/windows.py` 从它生成）。网页版的数据类型 `web/packages/core/src/models.ts` 是手写的，核心的类型变了要同步修改。

## 浏览器扩展

`extension` 目录是独立的 Chromium 扩展（Manifest V3），和主项目没有关联：没有构建步骤。扩展和每个前端一样有自己的版本号，就是 `manifest.json` 里的 `version`：改了扩展就手动提高它，推送后单独发布为 `extension-v<版本>`。发布时打包成 `TwimShelf-extension-<扩展版本>.zip`，桌面版 App 在所有 Release 里按这个文件名找最新的扩展。其余内容构建脚本都不处理。在 `chrome://extensions` 打开开发者模式，选择「加载已解压的扩展程序」并选中这个目录；改了 `manifest.json` 的版本号，扩展会在一分钟左右自动重新加载；只改了代码时，在同一页面点刷新。扩展和 App 之间的接口在 `core/src/extension.rs`：桌面版 App 监听 27800–27809 端口（仅本机和局域网），服务器在自己的端口下提供 `/ext/`。

## 其他平台

### Android

```bash
scripts/build.sh flutter-android
```

可以在 macOS、Linux 或 Windows 上构建，脚本会询问并下载 Android SDK 和 NDK（约 3 GB）。**项目路径里不能有空格**，原因见[常见问题](#常见问题)。

默认使用调试密钥签名，适合自己使用。需要用自己的发布密钥时，在 Mac 上把密钥库放到 `~/.android/keys/twimshelf-release.jks`（别名 `twimshelf`），密码存进钥匙串。`scripts/build.sh flutter-android` 发现这个密钥库就会使用它：从钥匙串取出密码，只为这次构建写一份 `flutter/app/android/key.properties`，构建结束后删除：

```bash
security add-generic-password -s "TwimShelf Android release key" -a twimshelf -w
```

其他系统上可以自己新建 `flutter/app/android/key.properties`（已被 Git 忽略，内容是 `storeFile`、`storePassword`、`keyAlias`、`keyPassword` 四行）。

### Linux 桌面版

```bash
scripts/build.sh electron-linux
```

Linux 桌面版是 React 前端（`web/app`，和网页版同一份代码，外观和功能一样）装在 Electron 里（`web/electron`），自带服务器程序，只在本机 127.0.0.1 上运行。脚本需要 Rust 和 `web/.node-version` 指定的 Node（缺少时询问并下载）。应用的名称、ID（`appId`）和版本号都在 `web/electron/package.json`；图标直接放在 `web/electron/icon.png`。数据放在 `~/.local/share/TwimShelf`；从原来的 Flutter Linux 版升级时，原来的资料库会被找到并继续使用。

在 Mac 上可以用 `scripts/build.sh electron-macos` 打一个同样的测试包（`TwimShelf Electron.app`，不签名、不发布），只用来在 Mac 上检查桌面版的界面。

### Windows

```powershell
powershell -ExecutionPolicy Bypass -File scripts\build.ps1 windows
```

Windows 版是原生的（`windows/TwimShelf`，WinUI 3、.NET 原生 AOT），需要 Windows 11。脚本通过 winget 询问并安装 Visual Studio 生成工具（含 C++）、Rust、`windows/global.json` 指定的 .NET SDK 和 Vulkan SDK。只有构建 CUDA 组件（`build.ps1 cuda-pack`）才需要 CUDA 工具包，要自己安装（[NVIDIA](https://developer.nvidia.com/cuda-downloads)，约 3 GB，安装程序会设置 `CUDA_PATH`）。在 ARM64 的 Windows 上运行时构建 ARM64 版（没有本机模型，不需要 Vulkan SDK 和 CUDA）。不带参数时还会构建 Android 版（需要 Flutter）。更多说明见 [docs/windows-build.md](windows-build.md)。

下载不了 llama.cpp 源码时（受限网络），先在别处取得 `core/engines/llama/CMakeLists.txt` 里写的那个版本的源码，再用 `TL_LLAMA_SOURCE` 指向它：

```powershell
$env:TL_LLAMA_SOURCE = 'D:\src\llama.cpp-0.8.0'
```


## 配置

没有统一的配置文件，每个前端的 ID 直接写在自己的工程里，这些是公开的默认值：

| 前端 | 位置 | 内容 |
| --- | --- | --- |
| 原生苹果版 | `Apple/Identity.xcconfig` | `TL_BUNDLE_ID`：Bundle ID 前缀，iOS 用 `<前缀>.ios`，Mac 用 `<前缀>.mac`；签名和分享扩展的默认值 |
| Flutter 版 iOS / iPadOS | `flutter/app/ios/Flutter/Identity.xcconfig` | `TL_FLUTTER_BUNDLE_ID`；签名的默认值 |
| Android | `flutter/app/android/app/build.gradle.kts` | `applicationId` |
| Linux 桌面版 | `web/electron/package.json` | `appId` |

应用名称 TwimShelf 直接写在代码里。原生版的 Xcode 工程和 Windows 的 `product.json` 由 `scripts/apply.py` 生成，不进 Git；`build.sh`、`build.ps1` 和 Xcode 的构建按钮都会先运行它，新克隆下来先运行一次 `scripts/build.sh --configure`。

**图标**：各平台使用各自独立的图标文件，直接保存在仓库对应位置（Apple 原生：`Apple/Resources/AppIcon.icon`；Windows：`windows/TwimShelf/Assets/AppIcon.{ico,png}`；Android / Flutter：`flutter/app/android/...`、`flutter/app/ios/...`、`flutter/app/assets/`；浏览器扩展：`extension/icons/`；网页版与 Linux 桌面版：`web/app/public/`、`web/electron/icon.png`）。

**分发自己的版本**：请把上表里的 Bundle ID 和包名都改成自己的。

### 本机设置：Local.xcconfig

自己的开发团队、签名、Bundle ID 和分享扩展开关，写在根目录的 `Local.xcconfig` 里。它不进 Git，两个苹果工程（原生版和 Flutter 版）都会引用它，里面的值覆盖上面的公开值；没有这个文件也能正常构建。每一行都是可选的：

```
TL_TEAM = ABCDE12345
TL_SHARE = YES
TL_MAC_SIGN_IDENTITY = Apple Development
TL_BUNDLE_ID = com.example.twimshelf
TL_FLUTTER_BUNDLE_ID = com.example.twimshelf.flutter
```

- `TL_TEAM`：10 位 Team ID。
- `TL_SHARE`：原生版的分享扩展，`YES` 或 `NO`（默认）。只想开其中一个平台时，用 `TL_SHARE_IOS` 或 `TL_SHARE_MAC`。
- `TL_MAC_SIGN_IDENTITY`：Mac 版的签名身份，默认 `-`（临时签名）。想让 Xcode 自动管理签名，再加一行 `TL_MAC_SIGN_STYLE = Automatic`。

改完重新构建即可，不需要运行别的命令。

`.local/` 目录同样不进 Git，适合放本机工具和私有文档。

构建一次之后，Git 会使用仓库里的 `.githooks`：提交和推送前，`scripts/check_private.py` 检查改动里有没有 `Local.xcconfig` 里的这些值，有就拦下。还想拦下别的文字（比如自己的名字和邮箱），写进 `.local/private-patterns.txt`，每行一个正则表达式。

### 工具版本

Rust 的版本固定在 `rust-toolchain.toml`，Flutter 的版本固定在 `flutter/.fvmrc`。构建脚本、Xcode 的预处理步骤、Docker 镜像和 GitHub Actions 都读这两个文件；升级时只改这里。

## 构建目录

构建目录固定是项目根目录下的 `build`，已被 Git 忽略，不能通过配置更改。不论用脚本、Xcode 还是 Flutter 命令构建，位置都一样：

| 位置 | 内容 |
| --- | --- |
| `build/cache` | 所有缓存：Rust、Xcode Derived Data、Flutter、Gradle、Dart 依赖、下载的 SDK、日志 |
| `build/apps` | 安装包 |
| `build/symbols` | 每个安装包的符号文件（`…-symbols.zip`），用来把崩溃报告里的地址还原成代码行。不在安装包里；GitHub Actions 上是名为 `symbols-…` 的构建产物，保留 90 天，不随 Release 发布 |

完整构建所有平台大约需要几十 GB。直接删除 `build` 目录就能清理。空间不够时可以把它放到其他磁盘上：把 `build` 换成指向那里的符号链接（Windows 上用目录联接：`mklink /J build D:\TwimShelfBuild`），再运行一次 `scripts/build.sh --configure`：

```bash
ln -s /其他磁盘上的文件夹 build
```

目标文件夹要先建好；那个磁盘没有连接时，构建会直接报错停下。直接运行 `cargo`（构建、测试）时，产物也在这里（`.cargo/config.toml` 指定 `build/cache/cargo-target`）。Docker 的构建缓存不在这里。CocoaPods 的 `Pods` 是个例外，它必须留在工程目录里（同样被 Git 忽略）。

## 开启苹果平台的分享扩展

原生 iOS 和 Mac 版的「分享到 TwimShelf」默认关闭（Flutter 的 iOS 版没有分享扩展）。扩展通过 App Group 把文件交给主应用，而 App Group 必须有开发团队的签名才能使用：临时签名的 Mac 版连共享目录都写不进去。因此 GitHub Actions 构建的 Mac 版也不带分享扩展。

| 平台 | 需要的账号 |
| --- | --- |
| Mac | 任意 Apple 账号，免费的也可以 |
| iOS | 付费的 Apple Developer Program 账号 |

开启方法：

1. 在 [`Local.xcconfig`](#本机设置localxcconfig) 里写上 `TL_SHARE = YES`（免费账号只开 Mac：`TL_SHARE_MAC = YES`）和 `TL_TEAM`（只在 Xcode 里选 Team 不够）；Mac 版还要写 `TL_MAC_SIGN_IDENTITY = Apple Development`。
2. 共享组由 Bundle ID 决定：iOS 使用 `group.<Bundle ID>`，Mac 使用 `<Team ID>.<Bundle ID>`，不用单独配置。
3. 重新构建即可。工程里一直带着分享扩展：开关只决定它签不签名、嵌不嵌进应用，所以开关时工程文件不会变。

不开分享扩展时，主应用自己的导入功能不受影响。Android「分享到」和 Windows「发送到」不需要 App Group，默认开启。

## 测试

Rust 核心：

```bash
cargo test -p tl-core --locked --features heif
```

原生版的逻辑检查，以及界面文字的检查：

```bash
scripts/checks/run.sh
```

每个前端有自己的界面文字目录，互不导出：原生苹果版 `Apple/Resources/Localizable.xcstrings`，Flutter 版 `flutter/app/assets/l10n/*.json`，网页版和 Linux 桌面版 `web/packages/core/src/strings/*.json`，Windows 版 `windows/TwimShelf/Strings/*.json`。改哪个前端就改它自己的目录；同一条文字要在几个前端都加时，可以用 `python3 scripts/catalog.py add 条目.json --to apple,flutter,web,windows` 一次写进去。`scripts/catalog.py check` 分别检查每个前端：四种语言是否齐全、参数是否一致、代码用到的键在不在它自己的目录里、有没有写死在代码里的文字。

Flutter 版：

```bash
scripts/flutter/test.sh
```

它先编译本机用的核心（搜索框的含义由核心判断），再运行 `flutter test`；后面的参数原样传给 `flutter test`。

服务器：

```bash
cargo test -p tl-server
```

网页版（类型检查和测试）：

```bash
npm run check --prefix web
```

核心里最不能出错的规则另有形式化证明，见 [core/verification/README.md](../core/verification/README.md)。

网格缩放回放测试在 Xcode 里运行 `GridTests` scheme。标记为 `#[ignore]` 的 Rust 测试要联网或者要真实账号，运行前先看一下源码，需要的帖子链接和 Cookie 通过环境变量传入。

调试时请使用合成资料库，不要指向真实数据：[docs/testdata.md](testdata.md) 说明了如何生成，以及如何用 `TL_LIBRARY_DIR` 隔离。Mac 的 Debug 版是独立的应用，有自己的 Bundle ID 和数据目录，不会碰到已安装的正式版。

## GitHub Actions 自动构建和发布

[`.github/workflows/build.yml`](../.github/workflows/build.yml) 在 GitHub 的机器上构建所有平台的所有版本。它不运行测试，测试在自己的电脑上运行。

| 触发方式 | 结果 |
| --- | --- |
| Pull Request | 构建，安装包保存为 workflow artifact |
| 推送到 `main` | 同上。哪个前端的版本号还没有对应的 `<前端>-v<version>` tag，就在它的安装包构建成功后单独发布它的 Release |
| 手动运行（Actions 页面） | 和推送相同 |

只改文档（`*.md`、`docs/`）的推送不会触发构建。

### 版本号

各前端分别发布，每个前端在自己的清单里有自己的版本号：

| 前端 | Tag | 版本号在哪里 |
| --- | --- | --- |
| 原生 macOS、iOS / iPadOS（含分享扩展） | `apple-v<version>` | `Apple/project.yml` 的 `MARKETING_VERSION`（构建号 `CURRENT_PROJECT_VERSION`） |
| Flutter 版：Android、iOS / iPadOS | `flutter-v<version>` | `flutter/app/pubspec.yaml` 的 `version: <版本>+<构建号>`（构建号就是 Android 的 versionCode 和 iOS 的 CFBundleVersion） |
| 原生 Windows 版（含安装和卸载程序） | `windows-v<version>` | `windows/TwimShelf/TwimShelf.csproj` 的 `<Version>` |
| Linux 桌面版（Electron） | `desktop-v<version>` | `web/electron/package.json` 的 `version` |
| 服务器和网页版（Docker 镜像） | `server-v<version>` | `server/Cargo.toml` 的 `version`（`Cargo.lock` 跟着改） |
| 浏览器扩展 | `extension-v<version>` | `extension/manifest.json` 的 `version` |

`python3 scripts/apply.py version <前端>` 读出某个前端的版本号（加 `build` 读构建号），构建脚本用它给安装包命名。

**发布新版本**：提高那个前端的版本号（Apple 和 Flutter 同时提高构建号；改了 `server/Cargo.toml` 就运行一次 `python3 scripts/apply.py versions`，或任意一次构建，让 `Cargo.lock` 跟上，然后一起提交），推送到 `main`。工作流照常构建所有平台，但只发布版本号变了的前端：每个前端一个 Release，只带它自己的安装包。服务器的 Release 同时把镜像推送为 `ghcr.io/<owner>/twimshelf:<服务器版本>` 和 `:latest`。各应用的「检查更新」只看自己前端的 Release，比较的是自己的版本号。

GitHub 的「Latest」标记只给浏览器扩展的 Release：扩展从那里检查更新，各前端分开发布之前的旧版应用也从那里找扩展（旧版应用的检查更新看不懂新的 tag，会认为已是最新，需要手动更新一次）。分开发布之前的 Release 用 `v<version>` 作 tag，包含所有前端；某个前端的版本号已经有这样的 tag 时不会再发布。

Release 页面没有说明文字，只包含这个前端的安装包、`SHA256SUMS.txt`、`BUILD-INFO.json` 和 `THIRD-PARTY-NOTICES.txt`（扩展的 Release 没有最后一个）。

**架构**：Windows 版构建 x64 安装包，Linux 桌面版在 amd64 和 arm64 的机器上各构建一个 AppImage，Android 只有 arm64-v8a。

**Linux 服务器的镜像**：每次运行都分别在 x86_64 和 arm64 的机器上构建 Docker 镜像（带 Vulkan，CUDA 由用户在网页里下载）；发布服务器的新版本时推送到 GitHub Container Registry，标签是 `ghcr.io/<owner>/twimshelf:<服务器版本>` 和 `:latest`，一个标签同时包含两种架构。镜像由工作流发布，会关联到仓库并继承仓库的可见性：公开仓库发布的镜像任何人都能直接拉取。如果在仓库所有者的 Packages 页面看到它是私有的，在该包的 Package settings › Change visibility 里改为公开。

**Fork 之后**：工作流可以直接运行，不需要配置任何密钥，「检查更新」会自动指向你的仓库。如果要发布，请先把 Bundle ID 和包名改成自己的。

**可选的 Android 发布密钥**：本仓库的 Release 已经配置了发布密钥，Fork 的仓库需要自己配置。不配置时，每次构建都使用当次机器的临时调试密钥，新版 APK 无法覆盖安装旧版。要让用户能够直接升级，在仓库的 Settings › Secrets and variables › Actions 里添加：

| Secret | 内容 |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | 发布密钥库文件的 base64（`base64 -i release.jks`） |
| `ANDROID_KEYSTORE_PASSWORD` | 密钥库密码 |
| `ANDROID_KEY_ALIAS` | 密钥别名 |
| `ANDROID_KEY_PASSWORD` | 密钥密码 |

请妥善备份密钥库。丢失之后，Android 版就无法再发布可覆盖安装的更新。

## 常见问题

**Xcode 提示 Bundle ID 不可用（"cannot be registered to your development team"）**

Apple 要求 Bundle ID 全球唯一，已经被其他团队注册的不能再用。在 `Local.xcconfig` 里把 `TL_BUNDLE_ID`（原生版）或 `TL_FLUTTER_BUNDLE_ID`（Flutter 版）改成自己的，比如 `com.yourname.twimshelf`。注意：改 Bundle ID 后设备上会被当成另一个应用，数据不会自动带过来。

**Xcode 提示 "Signing for ... requires a development team"**

iOS 真机必须选择 Team，见[用 Xcode 构建和运行](#用-xcode-构建和运行)。

**免费账号装到真机后，几天就打不开了**

这是 Apple 的限制，免费账号的描述文件 7 天过期，重新构建安装即可。

**Android 或 Windows 构建报错：`cannot be built in a path with spaces`**

llama.cpp 的 Vulkan 后端在带空格的路径里无法构建。请把项目移到不含空格的路径。

**Flutter 的 iOS 版报错：`did not contain an Info.plist`、`Library 'tl_core' not found`**

依赖没有按顺序准备好。`build.sh` 和 Xcode 的预处理步骤都会自动按顺序执行；如果手动构建，顺序是：

```bash
scripts/flutter/build_core.sh ios
```

```bash
cd flutter/app && flutter pub get && cd ios && pod install
```

```bash
cd flutter/app && flutter build ios --no-codesign
```

**`pod install` 报编码错误**

CocoaPods 需要 UTF-8 环境，运行 `export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8`。

**macOS 提示“无法打开，因为无法验证开发者”**

自己构建或下载的临时签名版本都会这样。到「系统设置 › 隐私与安全性」选择「仍要打开」。

**提示需要 XcodeGen，或者找不到 `Apple/TwimShelf.xcodeproj`**

原生版的工程由 XcodeGen 生成：运行 `scripts/build.sh --check --yes`（会安装 XcodeGen；不加 `--yes` 只报告缺什么），然后运行 `scripts/build.sh --configure`。
