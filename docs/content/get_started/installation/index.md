+++
title = "Install Noir"
description = "Choose a method for your platform and check the installed version."
weight = 2
sort_by = "weight"
prev_page_path = "/get_started/overview/"
prev_page_label = "What is Noir?"
next_page_path = "/get_started/running/"
next_page_label = "Your First Scan"

+++

## Installation methods

{% install_picker(mac="homebrew-macos-and-linux", windows="chocolatey-windows-x64", linux="snapcraft-linux") %}{% end %}

## Verify Your Installation

Check the installed version in your terminal.

```bash
noir --version
```

{% mascot(mood="idea") %}
Noir is a single binary with no runtime dependencies.
{% end %}

## Platform guides

### Homebrew (macOS and Linux)

Noir has an official [Homebrew formula](https://formulae.brew.sh/formula/noir).

To install:

```bash
brew install noir
```

To update:

```bash
brew upgrade noir
```

{% alert_info() %}
Homebrew also installs shell completions for Zsh, Bash, and Fish.
{% end %}

### Chocolatey (Windows x64)

The [Chocolatey package](https://community.chocolatey.org/packages/noir) installs the Windows x64 release. Run these commands in an elevated PowerShell session.

Install Noir.

```powershell
choco install noir
```

Upgrade Noir.

```powershell
choco upgrade noir
```

To install a version that is still under [Chocolatey review](https://docs.chocolatey.org/en-us/faqs/#how-do-i-install-an-unlisted-package--package-version), specify the version explicitly, for example `choco install noir --version=1.6.0`.

### Snapcraft (Linux)

[Snap](https://snapcraft.io) packages work across most Linux distros and auto-update in the background.

To install:

```bash
sudo snap install noir
```

To update manually:

```bash
sudo snap refresh noir
```

### Docker

Handy when you don't want to install anything on the host, or need Noir inside a CI/CD pipeline.

To pull/update the latest image:

```bash
docker pull ghcr.io/owasp-noir/noir:latest
```

Scan the current directory:

```bash
docker run --rm -v $(pwd):/tmp ghcr.io/owasp-noir/noir:latest noir scan /tmp
```

Release images are tagged without the `v` prefix: `:1.4.0`, `:1.4`, `:1`, and `:latest`. The `:main` tag tracks the main branch. Versions up to v0.29.1 used the `:vX.Y.Z` form, so update any pinned references. All tags are on the [GitHub Packages page](https://github.com/owasp-noir/noir/pkgs/container/noir).

### npm (macOS and Linux)

If you already have Node.js 20 or later, install the [`@owasp-noir/noir`](https://www.npmjs.com/package/@owasp-noir/noir) package. It downloads the release binary for your platform during install and checks it against the SHA-256 pinned in the package.

To install:

```bash
npm install -g @owasp-noir/noir
```

To update:

```bash
npm update -g @owasp-noir/noir
```

Or run once without installing:

```bash
npx @owasp-noir/noir -h
```

{% alert_info() %}
The npm package supports x86_64 and arm64 on Linux and macOS. Windows users can install with [Chocolatey](#chocolatey-windows-x64) or download the binary. The binary is fetched by an install script, so if your package manager skips install scripts (pnpm, bun, or npm with `--ignore-scripts`), allow it for this package: `pnpm approve-builds`, `bun pm trust @owasp-noir/noir`, or `npm rebuild @owasp-noir/noir`.
{% end %}

### Nix

If you use [Nix](https://nixos.org), install via Flakes.

To install:

```bash
nix profile add github:owasp-noir/noir
```

To update:

```bash
nix profile upgrade noir
```

{% alert_info() %}
In Docker or other restricted environments, you may need to enable experimental features first:
{% end %}

```bash
nix --extra-experimental-features "nix-command flakes" profile add github:owasp-noir/noir
```

Or run once without installing:

```bash
nix run github:owasp-noir/noir -- -h
```

### Direct Binary Download

Prebuilt binaries are on [GitHub Releases](https://github.com/owasp-noir/noir/releases/latest) for Linux, macOS and, since v1.5.0, Windows (x86_64).

To install or update:

1. Download the binary for your platform (e.g., `noir-v1.6.0-linux-x86_64` on Linux, `noir-v1.6.0-osx-arm64.tar.gz` on macOS, or `noir-v1.6.0-windows-x86_64.exe` on Windows).
2. [Optional] Check that Noir's release workflow built the file you downloaded. This needs the [GitHub CLI](https://cli.github.com) and works for releases after v1.6.0. Replace the file name and both versions (vX.Y.Z) with yours, and on macOS check the `.tar.gz` before extracting it:

    ```bash
    gh attestation verify noir-vX.Y.Z-linux-x86_64 --repo owasp-noir/noir --signer-workflow owasp-noir/noir/.github/workflows/release-binaries.yml --source-ref refs/tags/vX.Y.Z
    ```

3. **Linux**: make it executable and move it into your `PATH`:

    ```bash
    chmod +x noir-v*-linux-*
    sudo mv noir-v*-linux-* /usr/local/bin/noir
    ```

4. **macOS**: extract the tarball and keep the bundled `lib/` directory next to the binary:

    ```bash
    # system-wide install
    sudo mkdir -p /opt/noir
    sudo tar xzf noir-v*-osx-*.tar.gz -C /opt/noir
    sudo ln -sf /opt/noir/noir /usr/local/bin/noir
    ```

    For a user-local install without `sudo`, extract under `~/.local/noir` instead and add `~/.local/noir` to your `PATH`.

    The macOS archive ships OpenSSL libraries in `lib/`, so don't move the `noir` binary without them.

5. **Windows**: the `.exe` is self-contained. Rename it to `noir.exe` and put it in a folder on your `PATH`. In PowerShell, for a per-user install:

    ```powershell
    $dir = "$env:LOCALAPPDATA\noir"
    New-Item -ItemType Directory -Force $dir | Out-Null
    Move-Item -Force .\noir-v*-windows-x86_64.exe "$dir\noir.exe"
    [Environment]::SetEnvironmentVariable("Path", [Environment]::GetEnvironmentVariable("Path", "User") + ";$dir", "User")
    ```

    Open a new terminal so the updated `PATH` takes effect.

    To update Noir later, open PowerShell in the folder containing the new download. Run the `$dir = ...` line again to set the install directory for this session, then run the `Move-Item` line to replace `noir.exe`. You only need to add the directory to `PATH` once.

6. Verify:

    ```bash
    noir --version
    ```

### Debian Package (.deb)

Debian/Ubuntu users can use the `.deb` package from [GitHub Releases](https://github.com/owasp-noir/noir/releases/latest). Both `amd64` and `arm64` are provided; the commands below use `amd64`, so swap in `arm64` on ARM machines.

To install or update:

1. Resolve the latest version and download:

    ```bash
    VERSION=$(curl -s https://api.github.com/repos/owasp-noir/noir/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    wget "https://github.com/owasp-noir/noir/releases/download/v${VERSION}/noir_${VERSION}_amd64.deb"
    ```

2. Install or upgrade:

    ```bash
    sudo dpkg -i "noir_${VERSION}_amd64.deb"
    ```

3. Fix missing dependencies if needed:

    ```bash
    sudo apt-get -f install
    ```

4. Verify:

    ```bash
    noir --version
    ```

### Arch Linux (AUR)

Noir is officially published on the [AUR](https://aur.archlinux.org/packages/noir).

To install or update:

```bash
yay -S noir
```

### RPM Package (.rpm)

Fedora, RHEL, CentOS, openSUSE, and other RPM-based distros can use the `.rpm` package from [GitHub Releases](https://github.com/owasp-noir/noir/releases/latest). Both `x86_64` and `aarch64` are provided; the commands below use `x86_64`, so swap in `aarch64` on ARM machines.

To install:

1. Resolve the latest version and download:

    ```bash
    VERSION=$(curl -s https://api.github.com/repos/owasp-noir/noir/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    wget "https://github.com/owasp-noir/noir/releases/download/v${VERSION}/noir-${VERSION}.x86_64.rpm"
    ```

2. Install:

    ```bash
    sudo rpm -i "noir-${VERSION}.x86_64.rpm"
    ```

    Or with `dnf`:

    ```bash
    sudo dnf install "./noir-${VERSION}.x86_64.rpm"
    ```

To update:

1. Download the latest version as shown in the install step.
2. Upgrade:

    ```bash
    sudo rpm -U "noir-${VERSION}.x86_64.rpm"
    ```

    Or with `dnf`:

    ```bash
    sudo dnf upgrade "./noir-${VERSION}.x86_64.rpm"
    ```

3. Verify:

    ```bash
    noir --version
    ```

### Alpine Package (.apk)

Alpine Linux users can use the `.apk` package from [GitHub Releases](https://github.com/owasp-noir/noir/releases/latest). Both `x86_64` and `aarch64` are provided; the commands below use `x86_64`, so swap in `aarch64` on ARM machines.

To install or update:

1. Resolve the latest version and download:

    ```bash
    VERSION=$(curl -s https://api.github.com/repos/owasp-noir/noir/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    wget "https://github.com/owasp-noir/noir/releases/download/v${VERSION}/noir-${VERSION}-x86_64.apk"
    ```

2. Install or upgrade:

    ```bash
    sudo apk add --upgrade --allow-untrusted "noir-${VERSION}-x86_64.apk"
    ```

3. Verify:

    ```bash
    noir --version
    ```

### Build from Source

For custom builds or contributing back to the project.

{% alert_warning() %}
Building from source requires the Crystal programming language.
{% end %}

Install Crystal from [crystal-lang.org](https://crystal-lang.org/install/) first.

**Windows:** the build compiles the bundled Tree-sitter grammars with a small shell script. So besides [Crystal for Windows](https://crystal-lang.org/install/on_windows/), you also need [Git for Windows](https://gitforwindows.org/) (for `sh`) and `clang` (the "C++ Clang tools for Windows" component of Visual Studio Build Tools, or [LLVM](https://releases.llvm.org/)). Run the steps below from Git Bash. The binary is written to `bin\noir.exe`.

To install:

1.  **Clone the repository:**

    ```bash
    git clone https://github.com/owasp-noir/noir
    cd noir
    ```

2.  **Install dependencies:**

    ```bash
    shards install
    ```

3.  **Build:**

    On **Linux**, run `ruto build-release`. If you don't have Ruto, use the following linker flag to avoid a `symbol lookup error` at startup.

    ```bash
    shards build --release --link-flags=-Wl,--no-export-dynamic
    ```

    On **other platforms**, use the standard release command.

    ```bash
    shards build --release
    ```

    The compiled binary is at `./bin/noir`.

To update:

1.  **Pull latest changes:**

    ```bash
    git pull
    ```

2.  **Install dependencies and rebuild:**

    ```bash
    shards install
    ```

    Repeat the build command for your platform from step 3 above.

## Next steps

**Next**: [Your First Scan](@/get_started/running/index.md)
