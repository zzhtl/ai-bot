#!/usr/bin/env bash
# 单文件入口。通过管道执行时，读完函数定义后再开始升级。
upgrade() (
    set -euo pipefail
    umask 077
    die() { echo "$*" >&2; exit 1; }

    if [[ ${1:-} == --help || ${1:-} == -h ]]; then
        echo "用原部署账号运行 bash upgrade.sh，自动下载、校验、备份、升级并重启 ai-bot。"
        exit 0
    fi
    [[ $# -eq 0 ]] || die "用法：bash upgrade.sh"
    [[ $EUID -ne 0 ]] || die "请用原部署账号运行，安装时会按需调用 sudo"
    [[ $(uname -sm) == "Linux x86_64" ]] || die "当前发布包仅支持 Linux x86_64"
    config=$HOME/config/ai-bot
    [[ -f $config/config.toml && -f $config/ai-bot.env && -x $config/bin/ai-bot ]] ||
        die "未找到 $config 下的原程序、配置或密钥，已停止升级"
    python3 - "$config/config.toml" <<'PY'
import sys, tomllib
with open(sys.argv[1], 'rb') as f:
    if tomllib.load(f).get('agent', {}).get('backend') != 'codex':
        raise SystemExit('此脚本只升级已有的 Codex 后端部署')
PY

    work=$(mktemp -d "$config/.upgrade.XXXXXXXX")
    trap 'rm -rf -- "$work"' EXIT
    cd "$work"
    base=https://github.com/zzhtl/ai-bot/releases/latest/download
    archive=ai-bot-linux-x86_64.tar.gz
    echo "正在下载 ai-bot 最新正式版…"
    for file in "$archive" "$archive.sha256"; do
        curl --proto '=https' --retry 2 -fsSLO "$base/$file"
    done
    checksum=$(sha256sum "$archive")
    [[ $checksum == "$(cat "$archive.sha256")" ]] ||
        die "SHA-256 校验失败，未替换原程序"
    tar -xzf "$archive"

    backup=$(mktemp -d "$config/bin.bak-$(date +%Y%m%d-%H%M%S)-XXXXXX")
    cp -a "$config/bin/." "$backup/"
    echo "原程序已备份到 $backup"
    ./deploy/setup-codex.sh
    "$config/bin/ai-bot" --version
)

upgrade "$@"
