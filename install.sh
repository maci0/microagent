#!/bin/sh
set -eu

REPO="maci0/microagent"
INSTALL_DIR="${MICROAGENT_INSTALL_DIR:-${HOME}/.local/bin}"

need_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        printf 'install.sh: required command not found: %s\n' "$1" >&2
        exit 1
    fi
}

need_cmd uname
need_cmd curl
need_cmd mktemp
need_cmd install

os="$(uname -s)"
arch="$(uname -m)"

case "$os" in
    Linux) os_suffix="linux-musl" ;;
    Darwin) os_suffix="macos" ;;
    *)
        printf 'install.sh: unsupported OS: %s\n' "$os" >&2
        exit 1
        ;;
esac

case "$arch" in
    x86_64 | amd64) arch_name="x86_64" ;;
    aarch64 | arm64) arch_name="aarch64" ;;
    *)
        printf 'install.sh: unsupported architecture: %s\n' "$arch" >&2
        exit 1
        ;;
esac

target="${arch_name}-${os_suffix}"

if [ -n "${MICROAGENT_VERSION:-}" ]; then
    case "$MICROAGENT_VERSION" in
        v*) tag="$MICROAGENT_VERSION" ;;
        *) tag="v${MICROAGENT_VERSION}" ;;
    esac
else
    effective_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")"
    tag="${effective_url##*/}"
    case "$tag" in
        v[0-9]*) ;;
        *)
            printf 'install.sh: could not resolve latest release tag from %s\n' "$effective_url" >&2
            exit 1
            ;;
    esac
fi

asset="microagent-${tag}-${target}"
base_url="https://github.com/${REPO}/releases/download/${tag}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

printf 'Downloading %s...\n' "$asset"
curl -fsSL -o "${tmp}/${asset}" "${base_url}/${asset}"
curl -fsSL -o "${tmp}/${asset}.sha256" "${base_url}/${asset}.sha256"

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$tmp" && sha256sum -c "${asset}.sha256")
elif command -v shasum >/dev/null 2>&1; then
    (cd "$tmp" && shasum -a 256 -c "${asset}.sha256")
else
    printf 'install.sh: neither sha256sum nor shasum found to verify checksum\n' >&2
    exit 1
fi

mkdir -p "$INSTALL_DIR"
install -m 755 "${tmp}/${asset}" "${INSTALL_DIR}/microagent"
printf 'Installed microagent %s to %s/microagent\n' "$tag" "$INSTALL_DIR"

case ":${PATH}:" in
    *":${INSTALL_DIR}:"*) ;;
    *)
        printf 'Note: %s is not on PATH. Add it with:\n  export PATH="%s:%s"\n' "$INSTALL_DIR" "$INSTALL_DIR" "\$PATH"
        ;;
esac
