+++
title = "Noir 설치"
description = "내 환경에 맞게 설치하고 버전을 확인하세요."
weight = 2
sort_by = "weight"
prev_page_path = "/get_started/overview/"
prev_page_label = "Noir란?"
next_page_path = "/get_started/running/"
next_page_label = "첫 번째 스캔"

+++

## 설치 방법

{% install_picker(mac="homebrew-macos-및-linux", windows="chocolatey-windows-x64", linux="snapcraft-linux") %}{% end %}

## 설치 확인

터미널에서 설치된 Noir의 버전을 확인하세요.

```bash
noir --version
```

{% mascot(mood="idea") %}
Noir는 실행 파일 하나면 돼. 따로 설치할 런타임은 없어!
{% end %}

## 환경별 설치 가이드

### Homebrew (macOS 및 Linux)

Noir에는 공식 [Homebrew formula](https://formulae.brew.sh/formula/noir)가 있습니다.

설치:

```bash
brew install noir
```

업데이트:

```bash
brew upgrade noir
```

{% alert_info() %}
Homebrew는 Zsh, Bash, Fish용 셸 자동완성도 함께 설치합니다.
{% end %}

### Chocolatey (Windows x64)

[Chocolatey 패키지](https://community.chocolatey.org/packages/noir)는 Windows x64 릴리즈를 설치합니다. PowerShell을 관리자 권한으로 열고 아래 명령을 실행하세요.

Noir를 설치합니다.

```powershell
choco install noir
```

Noir를 업데이트합니다.

```powershell
choco upgrade noir
```

[Chocolatey 검토](https://docs.chocolatey.org/en-us/faqs/#how-do-i-install-an-unlisted-package--package-version) 중인 버전을 설치하려면 `choco install noir --version=1.6.0`처럼 버전을 지정하세요.

### Snapcraft (Linux)

[Snap](https://snapcraft.io) 패키지는 대부분의 Linux 배포판에서 동작하고, 백그라운드에서 자동 업데이트됩니다.

설치:

```bash
sudo snap install noir
```

수동 업데이트:

```bash
sudo snap refresh noir
```

### Docker

호스트에 직접 설치하고 싶지 않거나, CI/CD 파이프라인에서 쓸 때 유용합니다.

최신 이미지 받기(업데이트도 같은 명령):

```bash
docker pull ghcr.io/owasp-noir/noir:latest
```

현재 디렉터리를 스캔합니다.

```bash
docker run --rm -v $(pwd):/tmp ghcr.io/owasp-noir/noir:latest noir scan /tmp
```

릴리즈 이미지 태그에는 `v` 접두사가 붙지 않습니다: `:1.4.0`, `:1.4`, `:1`, `:latest`. `:main` 태그는 main 브랜치를 따라갑니다. v0.29.1까지는 `:vX.Y.Z` 형태를 썼으니, 버전을 고정해 둔 참조가 있다면 바꾸세요. 전체 태그 목록은 [GitHub Packages 페이지](https://github.com/owasp-noir/noir/pkgs/container/noir)에 있습니다.

### npm (macOS 및 Linux)

Node.js 20 이상이 이미 있다면 [`@owasp-noir/noir`](https://www.npmjs.com/package/@owasp-noir/noir) 패키지로 설치할 수 있습니다. 설치 중에 플랫폼에 맞는 릴리즈 바이너리를 내려받고, 패키지에 고정된 SHA-256과 맞는지 확인합니다.

설치:

```bash
npm install -g @owasp-noir/noir
```

업데이트:

```bash
npm update -g @owasp-noir/noir
```

설치 없이 한 번만 실행:

```bash
npx @owasp-noir/noir -h
```

{% alert_info() %}
npm 패키지는 x86_64와 arm64의 Linux, macOS를 지원합니다. Windows에서는 [Chocolatey](#chocolatey-windows-x64)로 설치하거나 바이너리를 다운로드할 수 있습니다. 바이너리는 설치 스크립트가 내려받으므로, 패키지 매니저가 설치 스크립트를 건너뛰는 경우(pnpm, bun, `--ignore-scripts`를 준 npm)에는 이 패키지만 허용하세요: `pnpm approve-builds`, `bun pm trust @owasp-noir/noir`, `npm rebuild @owasp-noir/noir`.
{% end %}

### Nix

[Nix](https://nixos.org) 사용자라면 Flakes로 설치할 수 있습니다.

설치:

```bash
nix profile add github:owasp-noir/noir
```

업데이트:

```bash
nix profile upgrade noir
```

{% alert_info() %}
Docker나 제한된 환경에서는 먼저 실험적 기능을 켜야 할 수 있습니다.
{% end %}

```bash
nix --extra-experimental-features "nix-command flakes" profile add github:owasp-noir/noir
```

설치 없이 한 번만 실행해 볼 수도 있습니다.

```bash
nix run github:owasp-noir/noir -- -h
```

### 바이너리 직접 다운로드

[GitHub Releases](https://github.com/owasp-noir/noir/releases/latest)에 미리 빌드된 바이너리가 있습니다. Linux와 macOS용이 있고, v1.5.0부터는 Windows(x86_64)용도 있습니다.

설치 및 업데이트:

1. 플랫폼에 맞는 바이너리를 다운로드합니다(예: Linux는 `noir-v1.6.0-linux-x86_64`, macOS는 `noir-v1.6.0-osx-arm64.tar.gz`, Windows는 `noir-v1.6.0-windows-x86_64.exe`).
2. 필요하면 다운로드한 파일이 Noir의 릴리스 워크플로에서 빌드되었는지 확인합니다. [GitHub CLI](https://cli.github.com)가 필요하며, v1.6.0 이후 릴리스부터 사용할 수 있습니다. 파일 이름과 두 곳의 버전을 받은 파일에 맞게 바꾸고, macOS에서는 압축을 풀기 전에 `.tar.gz` 파일을 확인하세요.

    ```bash
    gh attestation verify noir-vX.Y.Z-linux-x86_64 --repo owasp-noir/noir --signer-workflow owasp-noir/noir/.github/workflows/release-binaries.yml --source-ref refs/tags/vX.Y.Z
    ```

3. **Linux**: 실행 권한을 주고 `PATH`로 옮깁니다.

    ```bash
    chmod +x noir-v*-linux-*
    sudo mv noir-v*-linux-* /usr/local/bin/noir
    ```

4. **macOS**: tarball을 풀고, 함께 들어 있는 `lib/` 디렉터리는 바이너리 옆에 그대로 둡니다.

    ```bash
    # 시스템 전역 설치
    sudo mkdir -p /opt/noir
    sudo tar xzf noir-v*-osx-*.tar.gz -C /opt/noir
    sudo ln -sf /opt/noir/noir /usr/local/bin/noir
    ```

    `sudo` 없이 사용자 단위로 설치하려면 `~/.local/noir`에 풀고 `~/.local/noir`를 `PATH`에 추가하세요.

    macOS 아카이브에는 OpenSSL 라이브러리가 `lib/`에 포함되어 있으므로, `noir` 바이너리만 따로 옮기지 마세요.

5. **Windows**: `.exe` 하나로 동작합니다. 이름을 `noir.exe`로 바꾸고 `PATH`에 들어 있는 폴더에 둡니다. 사용자 단위로 설치하려면 PowerShell에서 다음을 실행합니다.

    ```powershell
    $dir = "$env:LOCALAPPDATA\noir"
    New-Item -ItemType Directory -Force $dir | Out-Null
    Move-Item -Force .\noir-v*-windows-x86_64.exe "$dir\noir.exe"
    [Environment]::SetEnvironmentVariable("Path", [Environment]::GetEnvironmentVariable("Path", "User") + ";$dir", "User")
    ```

    바뀐 `PATH`가 적용되도록 터미널을 새로 엽니다.

    나중에 Noir를 업데이트하려면 새 파일을 내려받은 폴더에서 PowerShell을 엽니다. `$dir = ...` 줄을 다시 실행해 현재 세션에 설치 경로를 지정한 다음, `Move-Item` 줄을 실행해 기존 `noir.exe`를 교체합니다. 설치 경로를 `PATH`에 다시 추가할 필요는 없습니다.

6. 설치를 확인합니다.

    ```bash
    noir --version
    ```

### Debian 패키지 (.deb)

Debian/Ubuntu 계열이라면 [GitHub Releases](https://github.com/owasp-noir/noir/releases/latest)의 `.deb` 패키지를 쓸 수 있습니다. `amd64`와 `arm64`를 모두 제공합니다. 아래 명령은 `amd64` 기준이니 ARM 머신에서는 `arm64`로 바꾸세요.

설치 및 업데이트:

1. 최신 버전을 조회하고 다운로드합니다.

    ```bash
    VERSION=$(curl -s https://api.github.com/repos/owasp-noir/noir/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    wget "https://github.com/owasp-noir/noir/releases/download/v${VERSION}/noir_${VERSION}_amd64.deb"
    ```

2. 패키지를 설치하거나 업그레이드합니다.

    ```bash
    sudo dpkg -i "noir_${VERSION}_amd64.deb"
    ```

3. 빠진 의존성이 있으면 채웁니다.

    ```bash
    sudo apt-get -f install
    ```

4. 설치를 확인합니다.

    ```bash
    noir --version
    ```

### Arch Linux (AUR)

Noir는 [AUR](https://aur.archlinux.org/packages/noir)에 공식 등록되어 있습니다.

설치 및 업데이트:

```bash
yay -S noir
```

### RPM 패키지 (.rpm)

Fedora, RHEL, CentOS, openSUSE 등 RPM 기반 배포판은 [GitHub Releases](https://github.com/owasp-noir/noir/releases/latest)의 `.rpm` 패키지를 쓸 수 있습니다. `x86_64`와 `aarch64`를 모두 제공합니다. 아래 명령은 `x86_64` 기준이니 ARM 머신에서는 `aarch64`로 바꾸세요.

설치:

1. 최신 버전을 조회하고 다운로드합니다.

    ```bash
    VERSION=$(curl -s https://api.github.com/repos/owasp-noir/noir/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    wget "https://github.com/owasp-noir/noir/releases/download/v${VERSION}/noir-${VERSION}.x86_64.rpm"
    ```

2. 설치합니다.

    ```bash
    sudo rpm -i "noir-${VERSION}.x86_64.rpm"
    ```

    또는 `dnf`로 설치합니다.

    ```bash
    sudo dnf install "./noir-${VERSION}.x86_64.rpm"
    ```

업데이트:

1. 설치 단계와 같은 방법으로 최신 버전을 다운로드합니다.
2. 업그레이드합니다.

    ```bash
    sudo rpm -U "noir-${VERSION}.x86_64.rpm"
    ```

    또는 `dnf`로 업그레이드합니다.

    ```bash
    sudo dnf upgrade "./noir-${VERSION}.x86_64.rpm"
    ```

3. 설치를 확인합니다.

    ```bash
    noir --version
    ```

### Alpine 패키지 (.apk)

Alpine Linux 사용자는 [GitHub Releases](https://github.com/owasp-noir/noir/releases/latest)의 `.apk` 패키지를 쓸 수 있습니다. `x86_64`와 `aarch64`를 모두 제공합니다. 아래 명령은 `x86_64` 기준이니 ARM 머신에서는 `aarch64`로 바꾸세요.

설치 및 업데이트:

1. 최신 버전을 조회하고 다운로드합니다.

    ```bash
    VERSION=$(curl -s https://api.github.com/repos/owasp-noir/noir/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    wget "https://github.com/owasp-noir/noir/releases/download/v${VERSION}/noir-${VERSION}-x86_64.apk"
    ```

2. 설치하거나 업그레이드합니다.

    ```bash
    sudo apk add --upgrade --allow-untrusted "noir-${VERSION}-x86_64.apk"
    ```

3. 설치를 확인합니다.

    ```bash
    noir --version
    ```

### 소스에서 빌드

직접 빌드하거나 프로젝트에 기여할 때 씁니다.

{% alert_warning() %}
소스에서 빌드하려면 Crystal 프로그래밍 언어가 필요합니다.
{% end %}

먼저 [crystal-lang.org](https://crystal-lang.org/install/)에서 Crystal을 설치하세요.

**Windows:** 빌드할 때 내장된 Tree-sitter 문법을 작은 셸 스크립트로 컴파일합니다. 그래서 [Crystal for Windows](https://crystal-lang.org/install/on_windows/) 외에 [Git for Windows](https://gitforwindows.org/)(`sh` 제공)와 `clang`(Visual Studio Build Tools의 "C++ Clang tools for Windows" 구성 요소 또는 [LLVM](https://releases.llvm.org/))이 필요합니다. 아래 단계는 Git Bash에서 실행하세요. 바이너리는 `bin\noir.exe`에 생성됩니다.

설치:

1.  **저장소 클론:**

    ```bash
    git clone https://github.com/owasp-noir/noir
    cd noir
    ```

2.  **의존성 설치:**

    ```bash
    shards install
    ```

3.  **빌드:**

    **Linux**에서는 `ruto build-release`를 실행하세요. Ruto가 없다면 실행 시 `symbol lookup error`가 발생하지 않도록 다음 링커 옵션을 추가하세요.

    ```bash
    shards build --release --link-flags=-Wl,--no-export-dynamic
    ```

    **다른 플랫폼**에서는 다음 명령을 실행하세요.

    ```bash
    shards build --release
    ```

    빌드된 바이너리는 `./bin/noir`에 생깁니다.

업데이트:

1.  **최신 변경 사항 가져오기:**

    ```bash
    git pull
    ```

2.  **의존성 설치 및 재빌드:**

    ```bash
    shards install
    ```

    위 설치 절차의 3단계에서 사용한 플랫폼별 빌드 명령을 다시 실행하세요.

## 다음 단계

**다음**: [첫 번째 스캔](@/get_started/running/index.ko.md)
