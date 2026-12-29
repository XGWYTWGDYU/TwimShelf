# One step from a fresh checkout to installable packages, on Windows 11 (the Android app also
# builds on Windows 10).
#
#   powershell -ExecutionPolicy Bypass -File scripts\build.ps1                    windows + flutter-android
#   powershell -ExecutionPolicy Bypass -File scripts\build.ps1 windows            the native Windows app (WinUI 3)
#   powershell -ExecutionPolicy Bypass -File scripts\build.ps1 cuda-pack          the CUDA component the app downloads
#   … -Check     only check the tools      … -Yes     install what is missing without asking
#
# Each missing tool is named with what installing it takes; nothing is installed without a yes.
# Installs use winget (part of Windows 10/11 App Installer). Everything goes to build\ in the
# repository: every cache (Rust, .NET, Flutter, Gradle, Dart packages, downloaded SDKs) in
# build\cache, the setup and APKs in build\apps.
#   FLUTTER_ROOT    an existing Flutter SDK; ANDROID_HOME an existing Android SDK
#   TL_UPDATE_REPO  owner/name: a GitHub build (检查更新); empty for local builds
#   TL_LLAMA_SOURCE a local llama.cpp checkout of the tag in core/engines/llama/CMakeLists.txt,
#                   for networks that cannot download it
param([string[]]$Targets = @(), [switch]$Check, [switch]$Yes)
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path "$PSScriptRoot\..").Path
# pinned: Flutter in flutter\.fvmrc, Rust in rust-toolchain.toml (rustup installs that one on first use),
# .NET in windows\global.json
$FlutterVersion = (Get-Content "$Root\flutter\.fvmrc" -Raw | ConvertFrom-Json).flutter
$DotNetVersion = (Get-Content "$Root\windows\global.json" -Raw | ConvertFrom-Json).sdk.version
# builds for the machine they run on: an ARM64 Windows makes the ARM64 app, x64 the x64 one
$Arm = $env:PROCESSOR_ARCHITECTURE -eq 'ARM64'
$Arch = if ($Arm) { 'arm64' } else { 'x64' }
$RustTarget = if ($Arm) { 'aarch64-pc-windows-msvc' } else { 'x86_64-pc-windows-msvc' }
$Missing = @()

function Say($m) { Write-Host $m -ForegroundColor Cyan }
function Fail($m) { Write-Host $m -ForegroundColor Red; exit 1 }
function Ask($q) { if ($Yes) { return $true }; if ($Check) { return $false }; (Read-Host "$q [y/N]") -match '^[yY]' }
function Have($c) { [bool](Get-Command $c -ErrorAction SilentlyContinue) }
# PATH again from the registry (after an install), keeping what this script put in front
$ExtraPath = ''
function Refresh-Path { $env:Path = $script:ExtraPath + [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') + ";$env:USERPROFILE\.cargo\bin" }

function Need-Winget($cmd, $what, $id, $extra = '') {
  if (Have $cmd) { return }
  Say "Missing: $what"
  if (-not (Have winget)) { Fail "winget (App Installer from the Microsoft Store) is needed to install $what" }
  if (Ask "Install $what with winget ($id)?") {
    winget install --id $id -e --accept-source-agreements --accept-package-agreements $extra.Split(' ', [StringSplitOptions]::RemoveEmptyEntries)
    Refresh-Path
  }
  if (-not (Have $cmd)) { if ($Check) { $script:Missing += $what } else { Fail "$what is required" } }
}

function Need-VisualStudio {
  $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
  $ok = (Test-Path $vswhere) -and (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath)
  if (-not $ok) {
    Say 'Missing: Visual Studio Build Tools with C++ (about 6 GB)'
    if (Ask 'Install Visual Studio 2022 Build Tools (C++ workload) with winget?') {
      winget install --id Microsoft.VisualStudio.2022.BuildTools -e --accept-source-agreements --accept-package-agreements --override '--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended'
    } elseif ($Check) { $script:Missing += 'Visual Studio Build Tools'; return } else { Fail 'The C++ build tools are required' }
  }

  $vsPath = & $vswhere -latest -products * -property installationPath
  # ARM64 Windows: the crypto library under TLS (ring) needs Visual Studio's own clang there
  if ($Arm) {
    $llvm = "$vsPath\VC\Tools\Llvm\ARM64\bin"
    if (-not (Test-Path "$llvm\clang.exe")) {
      Say 'Missing: the C++ Clang compiler of Visual Studio (needed on ARM64; about 1 GB)'
      if (Ask 'Add it to Visual Studio (component Microsoft.VisualStudio.Component.VC.Llvm.Clang)?') {
        & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe" modify --installPath "$vsPath" --add Microsoft.VisualStudio.Component.VC.Llvm.Clang --quiet --norestart --nocache | Out-Null
      }
      if (-not (Test-Path "$llvm\clang.exe")) { if ($Check) { $script:Missing += 'Visual Studio clang (ARM64)' } else { Fail 'The clang compiler is required on ARM64' } }
    }
    $script:ExtraPath = "$llvm;"
    $env:Path = "$llvm;$env:Path"
  }
}

function Need-Rust {
  Refresh-Path
  # a Rust without rustup (the standalone installer) is fine: it comes with its own target
  if ((Have rustup) -or ((Have cargo) -and -not $Check)) { return }
  Say 'Missing: Rust (about 300 MB)'
  if (Ask 'Install Rust (rustup) with winget?') { winget install --id Rustlang.Rustup -e --accept-source-agreements --accept-package-agreements; Refresh-Path }
  if (-not (Have rustup)) { if ($Check) { $script:Missing += 'Rust' } else { Fail 'Rust is required' } }
}

function Need-DotNet {
  # the pinned SDK (global.json): one already installed, or one in build\cache\sdk\dotnet
  foreach ($d in @("$Cache\sdk\dotnet", $env:DOTNET_ROOT)) {
    if ($d -and (Test-Path "$d\dotnet.exe") -and ((& "$d\dotnet.exe" --list-sdks) -match "^$([regex]::Escape($DotNetVersion.Split('.')[0]))\.")) { $env:DOTNET_ROOT = $d; $env:Path = "$d;$env:Path"; return }
  }
  if ((Have dotnet) -and ((dotnet --list-sdks) -match "^$([regex]::Escape($DotNetVersion.Split('.')[0]))\.")) { return }
  Say "Missing: .NET SDK $DotNetVersion (about 250 MB)"
  if (Ask "Download the .NET SDK $DotNetVersion into $Cache\sdk\dotnet?") {
    $script = "$Cache\sdk\dotnet-install.ps1"
    Invoke-WebRequest 'https://dot.net/v1/dotnet-install.ps1' -OutFile $script -UseBasicParsing
    powershell -NoProfile -ExecutionPolicy Bypass -File $script -Version $DotNetVersion -InstallDir "$Cache\sdk\dotnet" -NoPath
    $env:DOTNET_ROOT = "$Cache\sdk\dotnet"; $env:Path = "$Cache\sdk\dotnet;$env:Path"
  } elseif ($Check) { $script:Missing += '.NET SDK' } else { Fail 'The .NET SDK is required' }
}

function Need-Flutter {
  if ($env:FLUTTER_ROOT -and (Test-Path "$env:FLUTTER_ROOT\bin\flutter.bat")) { $script:Flutter = "$env:FLUTTER_ROOT\bin\flutter.bat"; return }
  if (Have flutter) { $script:Flutter = (Get-Command flutter).Source; return }
  if (Test-Path "$Cache\sdk\flutter\bin\flutter.bat") { $script:Flutter = "$Cache\sdk\flutter\bin\flutter.bat"; return }
  Say "Missing: Flutter $FlutterVersion (about 1.5 GB)"
  Need-Winget git 'Git' 'Git.Git'
  if (Ask "Download Flutter $FlutterVersion into $Cache\sdk\flutter?") {
    git clone --depth 1 --branch $FlutterVersion https://github.com/flutter/flutter.git "$Cache\sdk\flutter"
    $script:Flutter = "$Cache\sdk\flutter\bin\flutter.bat"
  } elseif ($Check) { $script:Missing += 'Flutter' } else { Fail 'Flutter is required' }
}

function Need-Vulkan {
  # the variable alone is not enough: it outlives an SDK that was removed
  if ($env:VULKAN_SDK -and (Test-Path "$env:VULKAN_SDK\Include\vulkan\vulkan.h")) { return }
  if ($env:VULKAN_SDK) { Say "VULKAN_SDK is $env:VULKAN_SDK, but no Vulkan SDK is there" }
  Say 'Missing: Vulkan SDK (GPU support for on-device AI; about 500 MB). Without it no local models run; they never run on the processor.'
  if (Ask 'Install the Vulkan SDK with winget?') { winget install --id KhronosGroup.VulkanSDK -e --accept-source-agreements --accept-package-agreements; Refresh-Path }
}

function Need-Android {
  if (-not $env:ANDROID_HOME) { $env:ANDROID_HOME = "$Cache\sdk\android" }
  Need-Winget java 'Java 17 (for Gradle)' 'Microsoft.OpenJDK.17'
  $sdkm = "$env:ANDROID_HOME\cmdline-tools\latest\bin\sdkmanager.bat"
  if (-not (Test-Path $sdkm)) {
    Say 'Missing: Android SDK command-line tools (about 150 MB, more for the SDK parts)'
    if (Ask "Download them into $env:ANDROID_HOME?") {
      $zip = "$Cache\sdk\cmdline-tools.zip"
      Invoke-WebRequest 'https://dl.google.com/android/repository/commandlinetools-win-13114758_latest.zip' -OutFile $zip
      Expand-Archive $zip "$env:ANDROID_HOME\cmdline-tools" -Force
      Move-Item "$env:ANDROID_HOME\cmdline-tools\cmdline-tools" "$env:ANDROID_HOME\cmdline-tools\latest" -Force
    } elseif ($Check) { $script:Missing += 'Android SDK'; return } else { Fail 'The Android SDK is required' }
  }
  $ext = Get-Content "$(Split-Path (Split-Path $Flutter))\packages\flutter_tools\gradle\src\main\kotlin\FlutterExtension.kt" -Raw
  $ndk = [regex]::Match($ext, 'ndkVersion[^=]*= "([^"]+)"').Groups[1].Value
  $parts = @('platform-tools', 'platforms;android-36', 'build-tools;36.0.0', "ndk;$ndk", 'cmake;3.31.6') | Where-Object { -not (Test-Path ("$env:ANDROID_HOME\" + ($_ -replace ';', '\'))) }
  if ($parts) {
    Say "Missing Android SDK parts: $($parts -join ', ') (the NDK is about 1 GB)"
    if (Ask 'Install them with sdkmanager?') { 'y' * 20 | & $sdkm --sdk_root="$env:ANDROID_HOME" --licenses | Out-Null; & $sdkm --sdk_root="$env:ANDROID_HOME" @parts }
    elseif ($Check) { $script:Missing += 'Android SDK parts' } else { Fail 'The Android SDK parts are required' }
  }
  $env:ANDROID_NDK_HOME = "$env:ANDROID_HOME\ndk\$ndk"
}

# a front end's own version, from its own manifest (windows: TwimShelf.csproj, flutter: pubspec.yaml);
# the packages are named with it
function Version($product) { (python "$Root\scripts\apply.py" version $product).Trim() }
function Defines {
  if ($env:TL_UPDATE_REPO) { "--dart-define=TL_UPDATE_REPO=$env:TL_UPDATE_REPO" }
}

function Build-Core-Windows {
  if (Have rustup) { rustup target add $RustTarget | Out-Null }
  # HEIC and AVIF (core\build.rs): the CMake that comes with the C++ tools
  $env:CMAKE = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -find 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe' | Select-Object -First 1
  $env:CARGO_TARGET_DIR = "$Cache\cargo"
  Push-Location "$Root\core"
  cargo rustc --locked --lib --release --features heif --target $RustTarget --crate-type cdylib
  $failed = $LASTEXITCODE; Pop-Location
  if ($failed) { Fail 'Building the Rust core failed' }
  # windows\TwimShelf\lib is a link into build\cache (scripts\apply.py)
  Copy-Item "$Cache\cargo\$RustTarget\release\tl_core.dll" "$Root\windows\TwimShelf\lib\" -Force
}

# llama.cpp for on-device AI (core\engines\llama: the C interface and its build), with Vulkan (AMD,
# Intel, NVIDIA). Models never run on the processor. -Cuda builds the CUDA backend instead, for the
# pack the app downloads on NVIDIA cards (Build-CudaPack), and puts nothing into the app's lib.
function Build-Llama-Windows([switch]$Cuda) {
  $vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -property installationPath
  $vsMajor = [int]((& "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -property installationVersion).Split('.')[0])
  $cmake = "$vs\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe"
  $ninja = "$vs\Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja\ninja.exe"
  $build = if ($Cuda) { "$Cache\llama-cuda-win-$Arch" } else { "$Cache\llama-win-$Arch" }
  # TL_LLAMA_SOURCE: a local llama.cpp checkout of the tag in core/engines/llama/CMakeLists.txt (no download)
  $source = @()
  if ($env:TL_LLAMA_SOURCE) { $source += "-DTL_LLAMA_SOURCE=$($env:TL_LLAMA_SOURCE -replace '\\', '/')" }
  if ($Cuda -and -not ($env:CUDA_PATH -and (Test-Path "$env:CUDA_PATH\bin\nvcc.exe"))) { Fail 'The CUDA toolkit is required (CUDA_PATH)' }
  $msvc144 = if ($cuda -and $vsMajor -ge 18) {
    Get-ChildItem "$vs\VC\Tools\MSVC" -Directory -Filter '14.4*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
  }
  if ($cuda) {
    $source += '-DTL_LLAMA_CUDA=ON', '-DTL_LLAMA_VULKAN=OFF'
    Say "llama.cpp: with CUDA ($env:CUDA_PATH)"
  }
  else { $source += '-DTL_LLAMA_CUDA=OFF' }
  if ($cuda -and $vsMajor -ge 18 -and $msvc144 -and (Test-Path $ninja)) {
    # CUDA 12.9's cudafe++ crashes (0xC0000005) on MSVC 14.52+ headers and CMake's VS 18 generator
    # rejects pairing v145 with version=14.44; build with Ninja under vcvars64 -vcvars_ver=14.44 instead.
    Say "llama.cpp: using Ninja + MSVC $($msvc144.Name) for CUDA"
    $rel = "$build\Release"
    $cfgArgs = @(
      '-S', "$Root\core\engines\llama", '-B', $build, '-G', 'Ninja',
      "-DCMAKE_MAKE_PROGRAM=$($ninja -replace '\\','/')",
      '-DCMAKE_BUILD_TYPE=Release',
      "-DCMAKE_RUNTIME_OUTPUT_DIRECTORY=$($rel -replace '\\','/')",
      "-DCMAKE_CUDA_HOST_COMPILER=$(($msvc144.FullName + '\bin\Hostx64\x64\cl.exe') -replace '\\','/')",
      '-Wno-dev'
    ) + $source
    $bat = "$Cache\llama-win-$Arch.cmd"
    $cmd = @(
      '@echo off'
      "call `"$vs\VC\Auxiliary\Build\vcvars64.bat`" -vcvars_ver=$($msvc144.Name) || exit /b 1"
      "`"$cmake`" " + (($cfgArgs | ForEach-Object { "`"$_`"" }) -join ' ') + ' || exit /b 1'
      "`"$cmake`" --build `"$build`" --target tl_llama --parallel || exit /b 1"
    ) -join "`r`n"
    Set-Content -Path $bat -Value $cmd -Encoding ASCII
    & cmd /c $bat
    if ($LASTEXITCODE) { Fail 'Building llama.cpp failed' }
  }
  else {
    if ($cuda -and $vsMajor -ge 18) {
      $extSrc = "$env:CUDA_PATH\extras\visual_studio_integration\MSBuildExtensions"
      $extDst = "$vs\MSBuild\Microsoft\VC\v180\BuildCustomizations"
      if ((Test-Path $extSrc) -and (Test-Path "$vs\MSBuild\Microsoft\VC\v180")) {
        New-Item -ItemType Directory -Force $extDst | Out-Null
        Copy-Item "$extSrc\*" $extDst -Force
      }
      $source += '-DCMAKE_CUDA_FLAGS=-allow-unsupported-compiler'
    }
    $gen = if ($vsMajor -ge 18) { 'Visual Studio 18 2026' } else { 'Visual Studio 17 2022' }
    & $cmake -S "$Root\core\engines\llama" -B $build -G $gen -A $(if ($Arm) { 'ARM64' } else { 'x64' }) -Wno-dev @source | Out-Null
    if ($LASTEXITCODE) { Fail 'Configuring llama.cpp failed' }
    & $cmake --build $build --config Release --target tl_llama --parallel
    if ($LASTEXITCODE) { Fail 'Building llama.cpp failed' }
  }
  if ($Cuda) { return }
  # (what an older build left there: CUDA is not a part of the app)
  Remove-Item "$Root\windows\TwimShelf\lib\*" -Include 'ggml-cuda.dll', 'cudart64_*.dll', 'cublas*.dll' -Force -ErrorAction SilentlyContinue
  Get-ChildItem $build -Recurse -Filter *.dll | Where-Object { $_.FullName -match '\\(Release|bin)\\' -and $_.FullName -notmatch 'CMakeFiles|ggml-cuda' } | Copy-Item -Destination "$Root\windows\TwimShelf\lib\" -Force
}

# The CUDA backend with NVIDIA's runtime and cuBLAS, so users need only the driver: what the app
# downloads (core/src/ai/cuda.rs), named after core\engines\llama\cuda-pack.txt
function Build-CudaPack {
  if ($Arm) { Fail 'There is no CUDA for Windows on ARM' }
  Need-VisualStudio
  Build-Llama-Windows -Cuda
  $files = "$Cache\cuda-pack"
  Remove-Item $files -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force $files | Out-Null
  Get-ChildItem "$Cache\llama-cuda-win-$Arch" -Recurse -Filter ggml-cuda.dll | Where-Object { $_.FullName -match '\\(Release|bin)\\' } | Select-Object -First 1 | Copy-Item -Destination $files
  # (CUDA 12: in bin, or bin\x64 from 13 on)
  Get-ChildItem "$env:CUDA_PATH\bin" -Recurse -Include 'cudart64_*.dll', 'cublas64_*.dll', 'cublasLt64_*.dll' | Copy-Item -Destination $files -Force
  python "$Root\scripts\cuda_pack.py" $files "windows-$Arch" $Dist
  if ($LASTEXITCODE) { Fail 'Packing CUDA failed' }
}

function Build-Windows {
  Need-VisualStudio; Need-Rust; Need-DotNet; if (-not $Arm) { Need-Vulkan }
  $v = Version windows
  Build-Core-Windows
  # Windows on ARM has no on-device AI (Qualcomm GPUs): no llama.cpp in that app, services only
  if ($Arm) { Remove-Item "$Root\windows\TwimShelf\lib\*" -Include 'tl_llama.dll', 'llama*.dll', 'ggml*.dll', 'mtmd.dll', 'cudart64_*.dll', 'cublas*.dll' -Force -ErrorAction SilentlyContinue }
  else { Build-Llama-Windows }
  # the app, published with Native AOT (it carries the Windows App SDK; nothing to install first)
  $publish = "$Cache\windows\publish-$Arch"
  Remove-Item $publish -Recurse -Force -ErrorAction SilentlyContinue
  # the version is TwimShelf.csproj's own
  $props = @("-p:Platform=$(if ($Arm) { 'ARM64' } else { 'x64' })")
  if ($env:TL_UPDATE_REPO) { $props += "-p:TlUpdateRepo=$env:TL_UPDATE_REPO" }
  Push-Location "$Root\windows\TwimShelf"
  dotnet publish -c Release -r "win-$Arch" -o $publish @props
  $failed = $LASTEXITCODE; Pop-Location
  if ($failed) { Fail 'Building the app failed' }
  # what turns the addresses of a crash report back into lines of code: beside the packages, never inside
  $symbols = "$(Split-Path $Dist)\symbols"; $pdbs = "$Cache\windows\symbols-$Arch"
  Remove-Item $pdbs -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force $symbols, $pdbs | Out-Null
  Get-ChildItem $publish -Recurse -Filter *.pdb | Move-Item -Destination $pdbs -Force
  Copy-Item "$Cache\cargo\$RustTarget\release\tl_core.pdb" $pdbs
  if (-not (Test-Path "$pdbs\TwimShelf.pdb")) { Fail 'The app was published without its symbols' }
  Compress-Archive "$pdbs\*" "$symbols\TwimShelf-$v-windows-$Arch-symbols.zip" -Force
  # the setup: stub + tar(payload) + length + marker; the program is its own setup (--setup)
  $stage = "$Cache\setup\stage"
  Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force "$stage\payload" | Out-Null
  Copy-Item "$publish\*" "$stage\payload" -Recurse
  Push-Location $stage; & "$env:SystemRoot\System32\tar.exe" -cf "$Cache\setup\payload.tar" payload; Pop-Location
  $vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -property installationPath
  $obj = "$Cache\setup\stub"; New-Item -ItemType Directory -Force $obj | Out-Null
  # the setup file's own icon: the Windows app's own Assets\AppIcon.ico
  Copy-Item "$Root\windows\TwimShelf\Assets\AppIcon.ico" "$obj\app_icon.ico" -Force
  $vcvars = if ($Arm) { 'vcvarsarm64.bat' } else { 'vcvars64.bat' }
  cmd /c "`"$vs\VC\Auxiliary\Build\$vcvars`" && cd /d `"$Root\windows\Setup\stub`" && rc /nologo /i `"$obj`" /fo `"$obj\setup_stub.res`" setup_stub.rc && cl /nologo /std:c++17 /O2 /EHsc /DUNICODE /D_UNICODE /Fo`"$obj\\`" /Fe`"$obj\setup_stub.exe`" setup_stub.cpp `"$obj\setup_stub.res`" /link /SUBSYSTEM:WINDOWS shell32.lib user32.lib"
  if ($LASTEXITCODE) { Fail 'Building the setup stub failed' }
  $product = Get-Content "$Root\windows\TwimShelf\product.json" -Raw | ConvertFrom-Json
  $name = "$($product.file)-$v-windows-$Arch-setup.exe"
  $out = [IO.File]::Create("$Dist\$name")
  foreach ($part in "$obj\setup_stub.exe", "$Cache\setup\payload.tar") { $in = [IO.File]::OpenRead($part); $in.CopyTo($out); $in.Close() }
  $len = (Get-Item "$Cache\setup\payload.tar").Length
  $out.Write([BitConverter]::GetBytes([UInt64]$len), 0, 8)
  $out.Write([Text.Encoding]::ASCII.GetBytes('TLSETUP1'), 0, 8)
  $out.Close()
  Say "Built $Dist\$name"
}

function Build-Android {
  Need-Rust; Need-Flutter; Need-Android
  $v = Version flutter
  if (-not (Have cargo-ndk)) { if (Ask 'Install cargo-ndk (cargo install cargo-ndk)?') { cargo install cargo-ndk } }
  $env:CARGO_TARGET_DIR = "$Cache\cargo"
  rustup target add aarch64-linux-android | Out-Null
  $env:CMAKE = "$env:ANDROID_HOME\cmake\3.31.6\bin\cmake.exe"
  Push-Location "$Root\core"; cargo ndk -t arm64-v8a --platform 31 -o "$Root\flutter\tl_core\android\src\main\jniLibs" rustc --locked --lib --release --features heif --crate-type cdylib; $failed = $LASTEXITCODE; Pop-Location
  if ($failed) { Fail 'Building the Rust core failed' }
  # what an older build left there (other architectures) is not copied out again
  Remove-Item "$Root\flutter\app\build\app\outputs\flutter-apk\app-*-release.apk*" -Force -ErrorAction SilentlyContinue
  Push-Location "$Root\flutter\app"; & $Flutter pub get; & $Flutter build apk --release --split-per-abi --target-platform android-arm64 (Defines); $failed = $LASTEXITCODE; Pop-Location
  if ($failed) { Fail 'Building the app failed' }
  Get-ChildItem "$Root\flutter\app\build\app\outputs\flutter-apk\app-*-release.apk" | ForEach-Object {
    $abi = $_.Name -replace 'app-(.*)-release.apk', '$1'
    Copy-Item $_.FullName "$Dist\TwimShelf-Flutter-$v-android-$abi.apk"
  }
  Say 'Built flutter-android'
}

if (-not $Targets) { $Targets = @('windows', 'flutter-android') }
# first the build folders, and what the setup installs (product.json)
Need-Winget python 'Python 3' 'Python.Python.3.12'
# -Check only looks: nothing is generated or made (where only prints a path)
if (-not $Check) {
  python "$Root\scripts\apply.py" flutter
  python "$Root\scripts\apply.py" windows
}
if (Have python) {
  $Cache = (python "$Root\scripts\apply.py" where cache).Trim()
  $Dist = (python "$Root\scripts\apply.py" where apps).Trim()
}
if (-not $Check) { New-Item -ItemType Directory -Force -Path "$Cache\sdk", "$Cache\setup", $Dist | Out-Null }
$env:PUB_CACHE = "$Cache\pub"; $env:GRADLE_USER_HOME = "$Cache\gradle"
if ($Check) {
  foreach ($t in $Targets) {
    switch ($t) { 'windows' { Need-VisualStudio; Need-Rust; Need-DotNet; if (-not $Arm) { Need-Vulkan } } 'flutter-android' { Need-Rust; Need-Flutter; Need-Android } 'cuda-pack' { Need-VisualStudio; if (-not $env:CUDA_PATH) { $Missing += 'CUDA toolkit (CUDA_PATH)' } } }
  }
  if ($Missing) { Say "Missing: $($Missing -join ', ')"; exit 1 }
  Say "Everything needed for $($Targets -join ', ') is here"; exit 0
}
foreach ($t in $Targets) {
  switch ($t) {
    'windows' { Build-Windows }
    'cuda-pack' { Build-CudaPack }
    'flutter-android' { Build-Android }
    default { Fail "$t builds on macOS or Linux: build.sh" }
  }
}
Say "Packages: $Dist"
Get-ChildItem $Dist | Select-Object -ExpandProperty Name
