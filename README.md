<p align="center"><img src="web/electron/icon.png" width="128" alt="TwimShelf"></p>

<h1 align="center">TwimShelf</h1>

<p align="center">Your own library of posts from X</p>

<p align="center">English | <a href="README.zh-CN.md">简体中文</a></p>

TwimShelf saves posts from X, with their photos and videos, in a library on your own devices. It has a Rust core and a separate app for each platform. All of the code is open for anyone to read.

## What it does

- **Save posts**: paste a link to download a post, or import the JSON of your bookmarks from Twitter Web Exporter to download many at once. Add your cookies to download posts from locked accounts that you are allowed to see.
- **Browse and search**: the home page shows your posts in random order, so there is something new each time. Search by tag, text, author and more, and combine them.
- **Tag with AI**: tags are added automatically from the pictures and the text. Download a model from the built-in store and run it on your device, or connect an external API.
- **Sync your devices**: they sync directly with each other over your local network, without iCloud.
- **Back up**: export the media you choose, or the whole library as one package.
- **Run it on a Linux server**: put it on a NAS or home server and use it in the browser.
- **Browser extension**: download posts with one click on X.

## Download

Get it from the [Releases](https://github.com/XGWYTWGDYU/TwimShelf/releases) page. GitHub Actions builds every package from the public source code.

- **macOS**: needs macOS 27 or later and Apple silicon. The app is ad-hoc signed and not notarized.
- **iPhone and iPad**: the `.ipa` is not signed. Sign and install it with a sideloading tool of your own.
- **Android**: `arm64-v8a` only.
- **Windows**: run `setup.exe`.
- **Linux**: make the `.AppImage` executable with `chmod +x`, then run it.
- **Linux server**: use the Docker image, see below.
- **Browser extension**: best installed through the desktop app, see below.

## Docker

Run TwimShelf on a NAS, a home server or even your router, and open it in a browser.

```bash
docker run -d --name twimshelf --restart unless-stopped -p 2778:2778 -v /srv/twimshelf:/data ghcr.io/xgwytwgdyu/twimshelf:latest
```

1. Open `http://<server address>:2778` in a browser.
2. Find the first password with `docker logs twimshelf`.
3. Set your own with `docker exec -it twimshelf twimshelf passwd`.

The program is in `/app` inside the container and all your data is in `/data`. You can map the port and the data folder to whatever you like.

- **Access**: only your local network can connect by default.
- **Sync**: syncing with other devices needs host networking (`--network host`).
- **AI on the server**: pass a GPU to the container, with `--gpus all` for NVIDIA or `--device /dev/dri` for AMD and Intel.
- **Updates**: pull the new image and create the container again. Your data stays.

More about settings, access from the internet, updates and GPUs is in [docker/README.md](docker/README.md).

## Browser extension

It adds a download button to posts on X. It works with the desktop apps for Windows, macOS and Linux, and with the Docker version.

1. **Install**
   - **With a desktop app**: open **Settings → Browser Extension** and click **Download Extension**. Then open `chrome://extensions` in Chrome or Edge, turn on **Developer mode**, click **Load unpacked** and choose the folder the app shows. Don't delete that folder.
   - **With only a server, or by hand**: download `TwimShelf-extension-<version>.zip` from Releases and unzip it, or use the `extension` folder of this repository. Load it the same way.
2. **Connect**: in TwimShelf, open **Settings → Browser Extension → Bind a Browser**.
   - App on the same computer: type the 6-digit code into the extension.
   - Another computer or a server: copy the binding text and paste it into the extension.
3. **Update**
   - If a desktop app downloaded the extension, the app looks for updates once a day. You can also click **Check for Updates**. You don't have to close the browser; the extension reloads itself about a minute after the update.
   - If you put the extension in a folder of your own, the app leaves it alone. To let the app manage it, click **Download Extension** in the app and load the extension from the new folder.

A desktop app has to be open to receive downloads. It listens on port 27800 or the next free one, for this computer and the local network only. A server receives them at any time. More is in [extension/README.md](extension/README.md) (Chinese).

## Build it yourself

Clone the repository and run the script. For the Apple apps, you can also open the project in Xcode, choose your developer account and build.

```bash
git clone https://github.com/XGWYTWGDYU/TwimShelf.git
```

```bash
cd TwimShelf
```

```bash
scripts/build.sh
```

On Windows, run `powershell -ExecutionPolicy Bypass -File scripts\build.ps1`. The [build guide](docs/BUILDING.md) (Chinese) covers the details, Xcode and common problems.

- **Apple apps**: your team, signing, bundle ID and the share extension can be set in `Local.xcconfig`. The file is optional and stays out of Git ([how](docs/BUILDING.md#本机设置localxcconfig)).
- **Disk space**: building everything takes tens of GB. `build` can be a symbolic link to a folder on another disk, or a junction on Windows ([how](docs/BUILDING.md#构建目录)).

## What is in the source code

| Folder | Contents |
| --- | --- |
| `core` | The Rust core: database, downloads, import, sync and search. `include/tl_core.h` is its C interface; `engines` holds the engines for local models (llama.cpp, and MLX on Apple devices) |
| `Apple` | The native Mac, iPhone and iPad apps |
| `windows` | The native Windows app and its installer |
| `flutter/app` | The Flutter app for Android, iPhone and iPad |
| `flutter/tl_core`, `tl_native`, `tl_llama` | Flutter plugins: the core, system features, and llama.cpp |
| `web` | The web app, and the Linux desktop app (`web/electron`) |
| `server` | The server in the Docker version |
| `docker` | The Docker image and a compose example |
| `extension` | The browser extension |
| `scripts` | Scripts for building, packaging and checking |
| `.github/workflows` | Automatic builds and releases |

## Contributing

Report problems in Issues and send improvements as pull requests. Keep your own signing settings in `Local.xcconfig`.

## AI on your device

Tested on:

| Platform | Hardware | Runs with |
| --- | --- | --- |
| Android | Dimensity 9600 Pro | llama.cpp, Vulkan |
| Android | Snapdragon 8EE6, 8E | llama.cpp, OpenCL |
| Linux | NVIDIA 5090, 3090 | llama.cpp, CUDA and Vulkan |
| Windows | AMD 6650 XT, RX 580 | llama.cpp, Vulkan |
| Mac | Apple M3, M4 | MLX |
| iPhone and iPad | Apple M3, A19 | MLX |

Most tests used Qwen 2.5 models: MLX models on Apple devices, GGUF models everywhere else. The Windows and Linux builds were x64.

- **Snapdragon phones**: not recommended for now. Vulkan does not give correct results on these GPUs, so the app uses OpenCL, which cannot run everything on the GPU. We measured 3 tokens/s on the 8EE6, and reading the prompt is slow too. Alibaba's MNN did not work for this either; the app explains why. Other engines are being looked at.
- **Dimensity 9600 Pro**: works, but on the slow side.
- **Other Android chips**: use Vulkan, but have not been tested.
- **Windows and Linux**: only NVIDIA, AMD and Intel GPUs are used. With several GPUs, the app times each one on a real task and picks the fastest. If that one is removed, it moves to the fastest of the rest.
- **NVIDIA**: download the CUDA component on the AI page for more speed. Without it, Vulkan is used.
- **No GPU**: local models never run on the CPU, on any platform.

Devices that use the same model format can send models to each other.

Change the prompt before you start. With small models, a prompt that fits your kind of pictures makes a clear difference. If a few pictures get many useless tags, the model is simply not smart enough.

## The interface

The apps for Windows, Mac, iPhone and iPad are fully native, and the Android app feels at home on Android. Linux and the browser use web technology, without a noticeable cost in memory or speed.

## License

The code is under the [MIT License](LICENSE). Third-party libraries, and models you download in the app, have their own licenses. Every release comes with a `THIRD-PARTY-NOTICES.txt`.

TwimShelf is an independent project and is not affiliated with Twitter / X. What you save still belongs to its owners. Keep it for personal use and don't redistribute it.
