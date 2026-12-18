#!/usr/bin/env bash
# 本机 Codex + qtmcp 部署：配置写到 ~/config/ai-bot，服务以当前用户运行。
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
CONFIG_DIR=$HOME/config/ai-bot
CODEX_DIR=${CODEX_HOME:-$HOME/.codex}
QTMCP_CONFIG_PATH=${QTMCP_CONFIG:-$HOME/.config/qtmcp/config.toml}
usage="用法：$0 [飞书参考配置路径] [--no-start]"
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    echo "$usage"
    echo "已有配置时直接升级并重启。--no-start 只安装和自检。"
    echo "日常重启：systemctl restart ai-bot"
    exit 0
fi

REFERENCE=$HOME/qt/ai-bot/config.toml
if [[ -f $CONFIG_DIR/config.toml ]]; then REFERENCE=$CONFIG_DIR/config.toml; fi
if [[ $# -gt 0 && $1 != -* ]]; then
    REFERENCE=$1
    shift
fi
START=${1:-}
[[ $# -le 1 && ( $START == "" || $START == --no-start ) ]] || { echo "$usage" >&2; exit 1; }
[[ $EUID -ne 0 ]] || { echo "请用原部署账号运行，脚本会按需调用 sudo" >&2; exit 1; }
programs=(python3 systemctl systemd-run sudo pkcheck)
if [[ -f $ROOT/Cargo.toml ]]; then
    programs+=(cargo go)
else
    # CI 包在根目录携带两份可执行文件。先确认两者都能在部署机运行。
    "$ROOT/ai-bot" --version
    "$ROOT/feishu-go-ws" --version
fi
for program in "${programs[@]}"; do
    command -v "$program" >/dev/null || { echo "缺少 $program" >&2; exit 1; }
done
umask 077

# 已有部署可能通过 SSH 包装程序调用 Codex。升级时沿用配置中的入口和远端环境。
if [[ -f $CONFIG_DIR/config.toml && -f $CONFIG_DIR/ai-bot.env ]]; then
    echo "复用 $CONFIG_DIR/config.toml 和 ai-bot.env"
else
    for program in codex qtmcp; do
        command -v "$program" >/dev/null || { echo "缺少 $program" >&2; exit 1; }
    done
    [[ -e $REFERENCE ]] || { echo "找不到参考配置 $REFERENCE" >&2; exit 1; }
    [[ -f $QTMCP_CONFIG_PATH ]] || { echo "找不到 qtmcp 配置 $QTMCP_CONFIG_PATH" >&2; exit 1; }
    codex login status
    mkdir -p "$CONFIG_DIR" "$CODEX_DIR"
    chmod 700 "$CONFIG_DIR"

    SETUP_REFERENCE=$REFERENCE SETUP_CONFIG=$CONFIG_DIR SETUP_CODEX=$CODEX_DIR \
    SETUP_QTMCP=$QTMCP_CONFIG_PATH SETUP_CODEX_BIN=$(command -v codex) \
    python3 - <<'PY'
import json
import os
import pathlib
import tomllib
from urllib.parse import urlparse

env = os.environ
home = pathlib.Path.home()
reference = pathlib.Path(env['SETUP_REFERENCE'])
destination = pathlib.Path(env['SETUP_CONFIG'])
codex = pathlib.Path(env['SETUP_CODEX'])
qtmcp_path = pathlib.Path(env['SETUP_QTMCP'])
if reference.is_dir():
    reference = reference / ('config.toml' if (reference / 'config.toml').exists() else 'dev.toml')
source = tomllib.loads(reference.read_text())
qtmcp = tomllib.loads(qtmcp_path.read_text())
quote = lambda v: json.dumps(v, ensure_ascii=False)
hosts = sorted({urlparse(section['base_url']).hostname for section in qtmcp.values()
                if isinstance(section, dict) and section.get('base_url')})
hosts = source.get('render', {}).get('link_hosts', hosts)
config = destination / 'config.toml'
if not config.exists():
    config.write_text('\n'.join([
        '[feishu]', f'app_id = {quote(source["feishu"]["app_id"])}',
        f'base_url = {quote(source["feishu"].get("base_url", "https://open.feishu.cn/"))}',
        f'go_sdk_program = {quote(str(destination / "bin/feishu-go-ws"))}',
        '[access]', f'allowed_emails = {quote(source["access"].get("allowed_emails", []))}',
        f'allowed_open_ids = {quote(source["access"].get("allowed_open_ids", []))}',
        '[storage]', f'data_dir = {quote(str(home / ".local/share/ai-bot"))}',
        '[agent]', 'backend = "codex"', 'model = "gpt-6-astra"', 'effort = "high"',
        f'timeout_secs = {source.get("agent", {}).get("timeout_secs", 7200)}',
        f'max_concurrent = {source.get("agent", {}).get("max_concurrent", 1)}',
        '[agent.codex]', f'program = {quote(env["SETUP_CODEX_BIN"])}', 'profile = "ai-bot"',
        '[agent.hook]', f'program = {quote(str(destination / "bin/ai-bot"))}',
        '[render]', f'link_hosts = {quote(hosts)}', '',
    ]))
    config.chmod(0o600)
    context = source.get('context', {})
    if context:
        with config.open('a') as f:
            f.write('[context]\n')
            for key, value in context.items():
                if key == 'knowledge_file' and not pathlib.Path(value).is_file():
                    print(f'参考 knowledge_file 本机不存在，暂不配置：{value}')
                    continue
                f.write(f'{key} = {str(value).lower() if isinstance(value, bool) else quote(value)}\n')
data = pathlib.Path(tomllib.loads(config.read_text())['storage']['data_dir'])
data.mkdir(parents=True, exist_ok=True, mode=0o700)
secret = destination / 'ai-bot.env'
if not secret.exists():
    env_file = next((reference.parent / name for name in ['ai-bot.env', 'dev.env']
                     if (reference.parent / name).exists()), None)
    if env_file is None:
        secret.write_text('FEISHU_APP_SECRET=\n')
        secret.chmod(0o600)
        raise SystemExit(f'请将对应应用的 FEISHU_APP_SECRET 填入 {secret}，再重跑部署')
    lines = [line for line in env_file.read_text().splitlines()
             if line.startswith('FEISHU_APP_SECRET=')]
    if len(lines) != 1 or not lines[0].partition('=')[2].strip():
        raise SystemExit(f'{env_file} 需要非空的 FEISHU_APP_SECRET')
    secret.write_text(lines[0] + '\n')
    secret.chmod(0o600)
profile = codex / 'ai-bot.config.toml'
if not profile.exists():
    lines = ['model = "gpt-6-astra"', 'model_reasoning_effort = "high"', 'web_search = "live"']
    base_config = codex / 'config.toml'
    base = tomllib.loads(base_config.read_text()) if base_config.exists() else {}
    if 'qtmcp' in base.get('mcp_servers', {}):
        # 只补无人值守所需的审批设置，command、args、env 等沿用终端配置。
        lines += ['[mcp_servers.qtmcp]', 'default_tools_approval_mode = "approve"']
    profile.write_text('\n'.join(lines) + '\n')
    profile.chmod(0o600)

print(f'配置：{config}\nCodex profile：{profile}')
PY
fi

mkdir -p "$CONFIG_DIR/bin"
chmod 700 "$CONFIG_DIR/bin"
if [[ -f $ROOT/Cargo.toml ]]; then
    (cd "$ROOT/tools/feishu-go-ws" && go build -trimpath -o "$CONFIG_DIR/bin/feishu-go-ws.new" .)
    chmod 0755 "$CONFIG_DIR/bin/feishu-go-ws.new"
    cargo build --locked --release --manifest-path "$ROOT/Cargo.toml" -p ai-bot
    install -m 0755 "$ROOT/target/release/ai-bot" "$CONFIG_DIR/bin/ai-bot.new"
else
    install -m 0755 "$ROOT/feishu-go-ws" "$CONFIG_DIR/bin/feishu-go-ws.new"
    install -m 0755 "$ROOT/ai-bot" "$CONFIG_DIR/bin/ai-bot.new"
fi
for binary in feishu-go-ws ai-bot; do
    mv -f "$CONFIG_DIR/bin/$binary.new" "$CONFIG_DIR/bin/$binary"
done
exec "$HERE/install-codex-service.sh" ${START:+"$START"}
