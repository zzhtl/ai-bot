#!/usr/bin/env bash
# 安装系统级服务，也可单独运行以迁移已有的 Codex 部署。无需重新编译。
set -euo pipefail
umask 077

die() { echo "$*" >&2; exit 1; }

[[ $# -eq 0 || ( $# -eq 1 && $1 == --no-start ) ]] || die "用法：$0 [--no-start]"
[[ $EUID -ne 0 ]] || die "请用已登录 Codex 的普通账号运行，脚本会按需调用 sudo"
for program in python3 systemctl systemd-run sudo pkcheck; do
    command -v "$program" >/dev/null || die "缺少 $program，请先安装 systemd、sudo 和支持 JS 规则的 polkit"
done

user=$(id -un)
config=$HOME/config/ai-bot
unit=/etc/systemd/system/ai-bot.service
rule=/etc/polkit-1/rules.d/49-ai-bot-restart.rules
legacy=$HOME/.config/systemd/user/ai-bot.service
[[ -x $config/bin/ai-bot && -f $config/config.toml && -f $config/ai-bot.env ]] ||
    die "缺少 $config 中的程序、配置或密钥，请先用 deploy/setup-codex.sh 部署"

# Claude 版和其他用户的部署也可能占用同一个服务名。
fragment=$(systemctl show ai-bot.service -p FragmentPath --value)
if [[ -n $fragment || -e $unit ]]; then
    [[ $fragment == "$unit" ]] && grep -Fxq "# deploy/install-codex-service.sh ($user)" "$unit" ||
        die "已存在其他系统级 ai-bot.service，未覆盖"
fi
if [[ -f $legacy ]]; then
    grep -Fxq 'Description=ai-bot Feishu Codex bridge' "$legacy" ||
        die "无法识别已有的 $legacy，未迁移"
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
python3 - "$work" "$user" <<'PY'
import json
import os
from pathlib import Path
import sys
import tomllib

work, user = Path(sys.argv[1]), sys.argv[2]
home = Path.home()
directory = home / 'config/ai-bot'
config = directory / 'config.toml'
if tomllib.loads(config.read_text()).get('agent', {}).get('backend') != 'codex':
    raise SystemExit(f'{config} 未配置 Codex 后端')
if not home.is_absolute() or any(c in str(home) + user for c in '\r\n'):
    raise SystemExit('无效的部署用户或家目录')

# 代理等环境值可能含凭证，放入私有文件，避免进入系统级 unit 和 D-Bus。
env = os.environ
values = {'HOME': str(home), 'CODEX_HOME': env.get('CODEX_HOME') or str(home / '.codex'),
          'AI_BOT_LOG': 'info'}
for key in (
    'PATH', 'LANG', 'JAVA_HOME', 'GOPATH', 'GOROOT', 'CARGO_HOME', 'RUSTUP_HOME',
    'SSH_AUTH_SOCK', 'GIT_SSH', 'GIT_SSH_COMMAND', 'GIT_ASKPASS', 'KUBECONFIG',
    'DOCKER_HOST', 'DOCKER_CONTEXT', 'DOCKER_CONFIG', 'DOCKER_TLS_VERIFY', 'DOCKER_CERT_PATH',
    'HTTPS_PROXY', 'HTTP_PROXY', 'ALL_PROXY', 'NO_PROXY',
    'https_proxy', 'http_proxy', 'all_proxy', 'no_proxy',
):
    if env.get(key):
        values[key] = env[key]

def env_quote(value):
    return '"' + value.replace('\\', '\\\\').replace('"', '\\"') + '"'

(work / 'systemd.env').write_text(''.join(f'{k}={env_quote(v)}\n' for k, v in values.items()))

def path(value):
    return str(value).replace('%', '%%')

def arg(value):
    return json.dumps(path(value), ensure_ascii=False)

(work / 'ai-bot.service').write_text(f"""# deploy/install-codex-service.sh ({user})
[Unit]
Description=ai-bot Feishu Codex bridge
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
User={user}
WorkingDirectory=~
ExecStart=:{arg(directory / 'bin/ai-bot')} run --config {arg(config)}
EnvironmentFile={path(directory / 'systemd.env')}
EnvironmentFile={path(directory / 'ai-bot.env')}
Restart=on-failure
RestartSec=5
KillMode=control-group
TimeoutStopSec=30
UMask=0077
MemoryMax=4G
TasksMax=512
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
""")
(work / 'restart.rules').write_text(f"""polkit.addRule(function(action, subject) {{
    if (action.id === "org.freedesktop.systemd1.manage-units" &&
        action.lookup("unit") === "ai-bot.service" &&
        action.lookup("verb") === "restart" &&
        subject.user === {json.dumps(user)}) {{
        return polkit.Result.YES;
    }}
}});
""")
PY

# 用部署账号及同样的两份环境文件自检，通过后再切换服务。
sudo systemd-run --quiet --pipe --wait --collect --uid="$user" --working-directory="$HOME" \
    -p NoNewPrivileges=true -p UMask=0077 \
    -p "EnvironmentFile=$work/systemd.env" -p "EnvironmentFile=$config/ai-bot.env" \
    "$config/bin/ai-bot" doctor --config "$config/config.toml"

sudo install -m 0644 "$work/restart.rules" "$rule"
# 只有受信任的调用方能传 unit、verb。由 sudo 发起查询，检查对象仍是原部署账号。
# /proc/PID/stat 第 22 项是进程启动时间，跳过可能含空格的进程名和 PID。
stat=$(<"/proc/$$/stat")
read -ra fields <<< "${stat##*) }"
subject="$$,${fields[19]},$UID"
for attempt in {1..20}; do
    if sudo pkcheck --action-id org.freedesktop.systemd1.manage-units --process "$subject" \
        -d unit ai-bot.service -d verb restart >"$work/pkcheck.log" 2>&1; then
        break
    else
        status=$?
    fi
    # 规则异步重载期间可能尚未授权。查询本身出错时直接报告。
    if [[ $status != 1 && $status != 2 ]]; then
        cat "$work/pkcheck.log" >&2
        die "无法查询 $user 对 ai-bot.service 的重启权限（pkcheck 退出码 $status）"
    fi
    [[ $attempt -lt 20 ]] || die "未获得 ai-bot.service 的重启权限，请检查 polkit 规则 $rule"
    sleep 0.1
done

install -m 0600 "$work/systemd.env" "$config/systemd.env"
sudo install -m 0644 "$work/ai-bot.service" "$unit"
sudo systemctl daemon-reload
if [[ ${1:-} == --no-start ]]; then
    echo "已安装并自检，未切换服务。启动时请运行 deploy/install-codex-service.sh"
    exit 0
fi

legacy_active=false
if [[ -f $legacy ]]; then
    # 先确认用户总线可用。切换成功前保留旧文件和原有的开机启动设置。
    systemctl --user show ai-bot.service -p LoadState --value >/dev/null
    if systemctl --user is-active --quiet ai-bot.service; then legacy_active=true; fi
fi
sudo systemctl enable ai-bot.service
if [[ -f $legacy ]]; then
    systemctl --user stop ai-bot.service
fi
if ! systemctl restart ai-bot || ! systemctl is-active --quiet ai-bot.service; then
    if [[ -f $legacy ]]; then
        sudo systemctl disable --now ai-bot.service
        if [[ $legacy_active == true ]]; then systemctl --user start ai-bot.service; fi
    fi
    die "启动失败，请查看 journalctl -u ai-bot"
fi
if [[ -f $legacy ]]; then
    systemctl --user disable ai-bot.service
    mv --backup=numbered "$legacy" "$legacy.bak"
    systemctl --user daemon-reload
fi
systemctl --no-pager --lines=0 status ai-bot
echo "重启：systemctl restart ai-bot"
echo "查看日志：journalctl -u ai-bot -f"
