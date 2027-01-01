# Same Crystal as CI. The non-alpine image is Ubuntu-based, which dev container
# features (sshd for `gh codespace ssh`, for one) need.
FROM crystallang/crystal:1.22.0

# Install the SQLite and Zstandard development libraries along with the
# other native dependencies and curl for the step below.
#
# archive.ubuntu.com is not always reachable from cloud build hosts: the first
# build of this image timed out on it from both a GitHub runner and a
# Codespace. `apt-get update` still exits 0 when that happens, so the install
# is what fails. On failure, switch to the Azure mirror, which is the one
# GitHub's own runners use, and try once more.
RUN set -eu; \
    install() { \
      apt-get update -o Acquire::Retries=1 -o Acquire::http::Timeout=15 \
      && apt-get install -y --no-install-recommends \
           libyaml-dev libsqlite3-dev libzstd-dev zlib1g-dev pkg-config git curl ca-certificates; \
    }; \
    install || { \
      find /etc/apt -name '*.sources' -o -name 'sources.list' | xargs -r sed -i \
        -e 's|http://archive.ubuntu.com/ubuntu|http://azure.archive.ubuntu.com/ubuntu|g' \
        -e 's|http://security.ubuntu.com/ubuntu|http://azure.archive.ubuntu.com/ubuntu|g'; \
      install; \
    }; \
    rm -rf /var/lib/apt/lists/*

# Use the release for the container architecture, verified before extraction.
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) arch=x86_64; checksum=29b25ee44c68caf9a393e62aaf9941cbca270d1d063b55b37efa4e6f85aa9e11 ;; \
      arm64) arch=arm64; checksum=b2d9cfc23d66e27246aae64c098071dd75f99a4d151743e2114ccf8210745ec4 ;; \
      *) echo "Unsupported Ruto architecture" >&2; exit 1 ;; \
    esac; \
    release="ruto-v0.1.0-linux-$arch"; \
    curl -fsSL "https://github.com/hahwul/ruto/releases/download/v0.1.0/$release.tar.gz" -o /tmp/ruto.tar.gz; \
    echo "$checksum  /tmp/ruto.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/ruto.tar.gz -C /usr/local/bin --strip-components=1 "$release/ruto"; \
    rm /tmp/ruto.tar.gz; \
    ruto --version
