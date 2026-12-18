#!/usr/bin/env bash
# 只在临时目录生成文件。所有特权操作及服务调用都由替身记录。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
sandbox=$(mktemp -d)
trap 'rm -rf -- "$sandbox"' EXIT
export HOME=$sandbox/home PATH=$sandbox/bin:$PATH LOG=$sandbox/calls
export HTTPS_PROXY=https://private.example.invalid
config=$HOME/config/ai-bot
legacy=$HOME/.config/systemd/user/ai-bot.service
unit=$sandbox/etc/systemd/system/ai-bot.service
rule=$sandbox/etc/polkit-1/rules.d/49-ai-bot-restart.rules
mkdir -p "$sandbox/bin" "$config/bin" "$(dirname "$legacy")" "$(dirname "$unit")" "$(dirname "$rule")"
sed "s|=/etc/|=$sandbox/etc/|g" "$here/install-codex-service.sh" > "$sandbox/install.sh"
printf '[agent]\nbackend = "codex"\n' > "$config/config.toml"
echo 'FEISHU_APP_SECRET=fake' > "$config/ai-bot.env"
ln -s /bin/false "$config/bin/ai-bot"
echo 'Description=ai-bot Feishu Codex bridge' > "$legacy"

cat > "$sandbox/bin/stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "${0##*/} $*" >> "$LOG"
case ${0##*/} in
    sudo)
        case $1 in
            install) [[ ${!#} == "${HOME%/*}"/etc/* ]] || exit 2 ;;
            pkcheck) export TRUSTED_CALLER=1 ;;
            systemctl|systemd-run) ;;
            *) exit 2 ;;
        esac
        exec "$@" ;;
    systemctl)
        if [[ $1 == show ]]; then echo "${FRAGMENT:-}"; fi
        if [[ $1 == restart ]]; then exit "${RESTART_STATUS:-0}"; fi ;;
    systemd-run) exit "${DOCTOR_STATUS:-0}" ;;
    pkcheck)
        if [[ ${TRUSTED_CALLER:-} != 1 ]]; then
            echo 'Only trusted callers can pass details' >&2
            exit 127
        fi
        start=$(awk '{print $22}' "/proc/$PPID/stat")
        [[ $* == "--action-id org.freedesktop.systemd1.manage-units --process $PPID,$start,$UID -d unit ai-bot.service -d verb restart" ]] || exit 126
        exit "${AUTH_STATUS:-0}" ;;
esac
STUB
chmod +x "$sandbox/bin/stub"
for cmd in sudo systemd-run systemctl pkcheck; do ln -s stub "$sandbox/bin/$cmd"; done
run() { bash "$sandbox/install.sh" "$@"; }
fail() { echo "测试失败 $*" >&2; exit 1; }

# 同名系统服务、自检失败、没有重启权限都不能影响旧服务。
if FRAGMENT=/usr/lib/systemd/system/ai-bot.service run; then fail "覆盖其他部署"; fi
if DOCTOR_STATUS=1 run; then fail "忽略自检失败"; fi
if AUTH_STATUS=127 run; then fail "忽略 polkit 查询错误"; fi
[[ $(grep -c '^pkcheck ' "$LOG") == 1 ]] || fail "重复请求被 polkit 拒绝的查询"
if AUTH_STATUS=1 run; then fail "忽略权限不足"; fi
[[ ! -e $unit && -f $legacy ]] || fail "提前切换"
run --no-start
if grep -Eq ' (enable|disable|restart|stop|start) ' "$LOG"; then fail "提前启停"; fi
[[ -f $legacy && -f $unit ]] || fail "未按 --no-start 安装"
grep -Fq "systemd-run --quiet --pipe --wait --collect --uid=$(id -un) " "$LOG"
grep -Fxq "User=$(id -un)" "$unit"
grep -Fxq 'WantedBy=multi-user.target' "$unit"
grep -Fxq "EnvironmentFile=$config/ai-bot.env" "$unit"
grep -Fxq "EnvironmentFile=$config/systemd.env" "$unit"
grep -Fq "$HTTPS_PROXY" "$config/systemd.env"
[[ $(stat -c %a "$config/systemd.env") == 600 ]] || fail "环境文件权限错误"
if grep -Eq 'private.example|FEISHU_APP_SECRET' "$unit"; then fail "unit 泄露环境"; fi
SYSTEMD_UNIT_PATH=/usr/lib/systemd/system systemd-analyze verify "$unit"

if FRAGMENT=$unit RESTART_STATUS=1 run; then fail "忽略重启失败"; fi
[[ -f $legacy ]] || fail "重启失败后丢失旧服务"
grep -Fxq 'sudo systemctl disable --now ai-bot.service' "$LOG"
grep -Fxq 'systemctl --user start ai-bot.service' "$LOG"

: > "$LOG"
FRAGMENT=$unit run
[[ ! -f $legacy && -f $legacy.bak ]] || fail "旧服务未备份"
grep -Fxq 'systemctl --user stop ai-bot.service' "$LOG"
grep -Fxq 'systemctl --user disable ai-bot.service' "$LOG"
grep -Fxq 'sudo systemctl enable ai-bot.service' "$LOG"
grep -Fxq 'systemctl restart ai-bot' "$LOG"

# 用 JavaScript 引擎加载生成的规则，验证授权范围。
echo 'let check; const polkit = { Result: { YES: "yes" }, addRule: fn => check = fn };' > "$sandbox/check.js"
cat "$rule" >> "$sandbox/check.js"
cat >> "$sandbox/check.js" <<'JS'
const USER = typeof ARGV === "undefined" ? process.argv[2] : ARGV[0];
const request = {user: USER, id: "org.freedesktop.systemd1.manage-units", unit: "ai-bot.service", verb: "restart"};
function allowed(params) {
    const details = Object.assign({}, request, params);
    return check({id: details.id, lookup: key => details[key]}, {user: details.user}) === "yes";
}
if (!allowed({})) throw Error("restart denied");
for (const change of [{user: "other-" + USER}, {id: "other"}, {unit: "other.service"},
                      {verb: "start"}, {verb: "stop"}, {verb: undefined}]) {
    if (allowed(change)) throw Error(JSON.stringify(change));
}
JS
js=node
command -v node >/dev/null || js=gjs
"$js" "$sandbox/check.js" "$(id -un)"

: > "$LOG"
FRAGMENT=$unit run
if grep -Eq ' --user |sudo systemctl restart' "$LOG"; then fail "仍需用户服务或 sudo 重启"; fi
grep -Fxq 'systemctl restart ai-bot' "$LOG"

# 升级已有 SSH 配置时，部署机不需要安装 codex、qtmcp 或编译工具。
release=$sandbox/release
mkdir -p "$release/deploy"
cp "$here/setup-codex.sh" "$release/deploy/"
install -m 0755 "$sandbox/install.sh" "$release/deploy/install-codex-service.sh"
export CODEX_HOME=$HOME/.codex QTMCP_CONFIG=$HOME/qtmcp.toml
for cmd in cargo go; do ln -s /bin/false "$sandbox/bin/$cmd"; done
for binary in ai-bot feishu-go-ws; do
    printf '#!/bin/sh\n[ "$1" = --version ] && echo "%s test"\n' "$binary" > "$release/$binary"
    chmod +x "$release/$binary"
done
printf '[agent.codex]\nprogram = "%s/bin/codex-ssh"\n[storage]\ndata_dir = "%s/data"\n' "$HOME" "$HOME" >> "$config/config.toml"
cp "$config/config.toml" "$sandbox/original.toml"
: > "$LOG"
FRAGMENT=$unit "$release/deploy/setup-codex.sh" --help > "$sandbox/help"
[[ ! -s $LOG ]] || fail "查看帮助触发了部署"
grep -Fq 'systemctl restart ai-bot' "$sandbox/help"
if FRAGMENT=$unit "$release/deploy/setup-codex.sh" --unknown; then fail "接受未知参数"; fi
[[ ! -s $LOG ]] || fail "无效参数触发了部署"
PATH="$sandbox/bin:/usr/bin:/bin" FRAGMENT=$unit "$release/deploy/setup-codex.sh"
cmp "$config/config.toml" "$sandbox/original.toml"
grep -Fxq 'FEISHU_APP_SECRET=fake' "$config/ai-bot.env"
[[ ! -e $CODEX_HOME ]] || fail "升级时创建了本机 Codex 配置"
grep -Fxq 'systemctl restart ai-bot' "$LOG"
for binary in ai-bot feishu-go-ws; do
    cmp "$release/$binary" "$config/bin/$binary"
    test -x "$config/bin/$binary"
done

# 用本地发布包模拟从 GitHub 一键升级，校验失败时不能替换程序或重启。
archive=ai-bot-linux-x86_64.tar.gz
tar -czf "$sandbox/$archive" -C "$release" ai-bot feishu-go-ws deploy
cat > "$sandbox/bin/curl" <<'SH'
#!/usr/bin/env bash
set -eu
url=${!#}
[[ $url == https://github.com/zzhtl/ai-bot/releases/latest/download/* ]]
cp "${LOG%/*}/${url##*/}" .
SH
chmod +x "$sandbox/bin/curl"
echo old > "$config/bin/ai-bot"
: > "$LOG"
bash "$here/upgrade.sh" --help
if HOME=$sandbox/empty bash "$here/upgrade.sh"; then fail "误触发首次安装"; fi
echo invalid > "$sandbox/$archive.sha256"
if bash "$here/upgrade.sh"; then fail "接受校验失败的发布包"; fi
grep -Fxq old "$config/bin/ai-bot"
[[ ! -s $LOG ]] || fail "校验失败时切换了服务"
(cd "$sandbox" && sha256sum "$archive" > "$archive.sha256")
printf '[agent]\nbackend = "claude"\n' > "$config/config.toml"
if bash "$here/upgrade.sh"; then fail "升级了其他后端"; fi
grep -Fxq old "$config/bin/ai-bot"
cp "$sandbox/original.toml" "$config/config.toml"
PATH="$sandbox/bin:/usr/bin:/bin" FRAGMENT=$unit bash < "$here/upgrade.sh"
grep -Fxq old "$config"/bin.bak-*/ai-bot
cmp "$config/bin/ai-bot" "$release/ai-bot"
cmp "$config/config.toml" "$sandbox/original.toml"
grep -Fxq 'FEISHU_APP_SECRET=fake' "$config/ai-bot.env"
[[ $(grep -Fxc 'systemctl restart ai-bot' "$LOG") == 1 ]] || fail "升级应只重启一次"

# 首次部署仍会使用本机 CLI 生成配置和 profile。
export HOME=$sandbox/new-home
export CODEX_HOME=$HOME/.codex
mkdir -p "$HOME"
touch "$QTMCP_CONFIG"
for cmd in codex qtmcp; do ln -s /bin/true "$sandbox/bin/$cmd"; done
printf '[feishu]\napp_id = "cli_test"\n[access]\nallowed_open_ids = ["ou_test"]\n' > "$HOME/reference.toml"
echo 'FEISHU_APP_SECRET=fake' > "$HOME/ai-bot.env"
: > "$LOG"
FRAGMENT=$unit "$release/deploy/setup-codex.sh" "$HOME/reference.toml" --no-start
grep -Fxq "program = \"$sandbox/bin/codex\"" "$HOME/config/ai-bot/config.toml"
test -f "$CODEX_HOME/ai-bot.config.toml"
if grep -Fq 'systemctl restart ai-bot' "$LOG"; then fail "忽略 --no-start"; fi
