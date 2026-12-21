# shellcheck shell=bash
# ============================================================
# proxy-switcher — shared zsh helpers (config + env inject)
# Sourced by switcher.sh, launch.sh, profile.zsh.
# ============================================================

: "${PROXY_SWITCHER_CONFIG:=$HOME/.config/proxy-switcher/config.json}"

# --- 配置缓存 ------------------------------------------------------------
# 一次 python3 把整份 config 摊平成 key=value 存进关联数组，后续查找不再起
# 进程（菜单每帧原本要起 5~7 个 python3 ≈ 0.3s）。写配置后调 _psw_config_reload。
typeset -gA _PSW_CFG
typeset -ga _PSW_PATH_EXTRA
typeset -g _PSW_CFG_READY=0

_psw_config_load() {
  (( _PSW_CFG_READY )) && return 0
  [[ -f "$PROXY_SWITCHER_CONFIG" ]] || return 0
  local line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    if [[ "$line" == "path.extra."* ]]; then
      _PSW_PATH_EXTRA+=("${line#path.extra.}")
    else
      _PSW_CFG[${line%%=*}]="${line#*=}"
    fi
  done < <(python3 - "$PROXY_SWITCHER_CONFIG" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
out = []
def walk(v, prefix):
    if isinstance(v, dict):
        for k, vv in v.items():
            walk(vv, "%s.%s" % (prefix, k) if prefix else k)
        return
    if isinstance(v, str):
        s = v
    elif isinstance(v, bool):
        s = "true" if v else "false"
    else:
        return
    if "\n" in s or "\r" in s:
        return
    out.append("%s=%s" % (prefix, s))
walk(d, "")
pe = d.get("path") if isinstance(d.get("path"), dict) else {}
for p in pe.get("extra") or []:
    if isinstance(p, str) and p.strip() and "\n" not in p:
        out.append("path.extra.%s" % p.strip())
sys.stdout.write("\n".join(out))
PY
)
  _PSW_CFG_READY=1
}

_psw_config_reload() {
  unset _PSW_CFG _PSW_PATH_EXTRA
  typeset -gA _PSW_CFG
  typeset -ga _PSW_PATH_EXTRA
  _PSW_CFG_READY=0
}

_psw_config_get() {   # $1=config 路径（保留兼容） $2=点分 key
  _psw_config_load
  print -r -- "${_PSW_CFG[$2]-}"
}

# --- PATH 兜底 -----------------------------------------------------------
# 经 Finder 双击 .command 拉起时环境变量可能不完整（PATH 只有基础目录），
# 没有 /usr/sbin → lsof 找不到（白屏恢复要靠它找 language_server 端口）。
# 这里补齐标准目录，再追加 config 里 path.extra 的机器特定目录（自管 node 等）。
# 只在 switcher.sh / launch.sh 里调用：profile.zsh 不调，避免拖慢每个新 shell。
_psw_prepare_path() {
  local d
  for d in /usr/local/bin /opt/homebrew/bin /usr/bin /bin /usr/sbin /sbin; do
    [[ -d "$d" && ":$PATH:" != *":$d:"* ]] && PATH="$PATH:$d"
  done
  _psw_config_load
  for d in "${_PSW_PATH_EXTRA[@]}"; do
    [[ -d "$d" && ":$PATH:" != *":$d:"* ]] && PATH="$PATH:$d"
  done
  export PATH
}

_psw_no_proxy() {
  local n
  n="$(_psw_config_get "$PROXY_SWITCHER_CONFIG" "no_proxy")"
  [[ -z "$n" ]] && n="127.0.0.1,localhost"
  print -r -- "$n"
}

# --- macOS 通知中心（尽力而为）---------------------------------------------
# 静默启动模式的主要反馈通道；SSH 等无 Aqua 会话场景或 osascript 缺失时静默跳过。
# 同步执行（osascript ~0.3s），避免后台子进程随宿主脚本退出被 SIGHUP 掐断。
_psw_notify() {   # $1=标题 $2=正文 $3="sound"(可选，失败/警告时用)
  [[ "$(uname)" == "Darwin" ]] || return 0
  command -v osascript >/dev/null 2>&1 || return 0
  local t b snd
  t="${1//\\/\\\\}"; t="${t//\"/\\\"}"
  b="${2//\\/\\\\}"; b="${b//\"/\\\"}"
  snd=""
  [[ "$3" == "sound" ]] && snd=' sound name "Ping"'
  osascript -e "display notification \"$b\" with title \"$t\"$snd" >/dev/null 2>&1
}

# --- proxy auto-detect: config url -> OS system proxy -> common ports ---
# Lets users swap proxy apps (different ports) without editing config.json.
# Pure-SOCKS ports (7891/7898/10808/1080) are excluded: an http:// URL on a
# SOCKS-only listener breaks worse than direct.
_PSW_DEFAULT_PORTS="7897 7890 7892 7893 7899 7895 10809 2080 2081 8080 20171 20172"
# Last resolution source, for menu/launcher display (config|system|probe|marker).
_PSW_PROXY_SOURCE="config"

# True only when the endpoint is a real HTTP proxy: send a CONNECT tunnel
# request and require an "HTTP/x.y 2xx" reply. Rejects SOCKS-only listeners
# (silent) and HTTP API servers like the clash external controller (answers,
# but not 2xx) — injecting http:// into either breaks the tools.
_psw_url_reachable() {
  python3 - "$1" <<'PY' >/dev/null 2>&1
import socket, sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
host, port = u.hostname, u.port
if not host or not port:
    sys.exit(1)
try:
    s = socket.create_connection((host, port), timeout=0.25)
    s.settimeout(0.6)
    s.sendall(b"CONNECT example.com:443 HTTP/1.0\r\nHost: example.com:443\r\n\r\n")
    data = s.recv(64)
    s.close()
    first = data.split(b"\r\n", 1)[0]
    import re
    sys.exit(0 if re.match(rb"^HTTP/\d(\.\d)?\s+2\d\d", first) else 1)
except Exception:
    sys.exit(1)
PY
}

# True when macOS has any system proxy enabled (HTTP/HTTPS/SOCKS). Gemini's
# native layer (EnableProxyResolver) follows the OS system proxy only — it
# ignores the proxy env vars we inject — so the launcher warns when this is
# false.
_psw_system_proxy_present() {
  [[ "$(uname)" == "Darwin" ]] || return 0
  scutil --proxy 2>/dev/null | awk '
    { v[$1] = $3 }
    END {
      if (v["HTTPSEnable"] == 1 && v["HTTPSProxy"] != "" && v["HTTPSPort"] != "") exit 0
      if (v["HTTPEnable"] == 1 && v["HTTPProxy"] != "" && v["HTTPPort"] != "") exit 0
      if (v["SOCKSEnable"] == 1 && v["SOCKSProxy"] != "" && v["SOCKSPort"] != "") exit 0
      exit 1
    }'
}

_psw_auto_detect_enabled() {
  local v
  v="$(_psw_config_get "$PROXY_SWITCHER_CONFIG" "proxy.auto_detect")"
  # absent (prints "") or "true" -> on; explicit false -> off
  [[ "$v" != "false" ]]
}

# Ordered, URL-deduplicated candidates (config url -> macOS system proxy ->
# config candidates -> config candidate_ports -> common local ports), probed
# for a real HTTP CONNECT 2xx reply. One python3 call covers generation and
# probing: previously candidate generation spawned two python3 processes per
# call plus one per candidate probe, and duplicates by source were probed twice.
#   $1=first -> print first reachable "url|source", exit 0/1
#   $1=all   -> print every reachable "url|source" (exit 0 even if none)
_psw_probe_candidates() {
  python3 - "$1" "$PROXY_SWITCHER_CONFIG" "$_PSW_DEFAULT_PORTS" <<'PY'
import json, re, socket, subprocess, sys, urllib.parse

mode, cfg_path, default_ports = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
    if not isinstance(cfg, dict):
        cfg = {}
except Exception:
    cfg = {}
px = cfg.get("proxy") if isinstance(cfg.get("proxy"), dict) else {}

def system_proxy():
    if sys.platform != "darwin":
        return ""
    try:
        out = subprocess.run(["/usr/sbin/scutil", "--proxy"], capture_output=True,
                             text=True, timeout=2).stdout
    except Exception:
        return ""
    d = {}
    for line in out.splitlines():
        k, sep, v = line.partition(":")
        if sep:
            d[k.strip()] = v.strip()
    for proto in ("HTTPS", "HTTP"):
        if d.get(proto + "Enable") == "1" and d.get(proto + "Proxy") and d.get(proto + "Port"):
            return "http://%s:%s" % (d[proto + "Proxy"], d[proto + "Port"])
    return ""

candidates, seen = [], set()
def add(url, src):
    if not isinstance(url, str):
        return
    url = url.strip()
    if not url or url in seen:
        return
    seen.add(url)
    candidates.append((url, src))

add(px.get("url", ""), "config")
add(system_proxy(), "system")
for c in px.get("candidates") or []:
    add(c, "config-candidates")
for p in px.get("candidate_ports") or []:
    try:
        add("http://127.0.0.1:%d" % int(p), "config-ports")
    except (TypeError, ValueError):
        pass
for p in default_ports.split():
    add("http://127.0.0.1:%s" % p, "probe")

def reachable(url):
    u = urllib.parse.urlparse(url)
    host, port = u.hostname, u.port
    if not host or not port:
        return False
    try:
        s = socket.create_connection((host, port), timeout=0.25)
        s.settimeout(0.6)
        s.sendall(b"CONNECT example.com:443 HTTP/1.0\r\nHost: example.com:443\r\n\r\n")
        data = s.recv(64)
        s.close()
        return bool(re.match(rb"^HTTP/\d(\.\d)?\s+2\d\d", data.split(b"\r\n", 1)[0]))
    except Exception:
        return False

found = False
for url, src in candidates:
    if reachable(url):
        print("%s|%s" % (url, src))
        found = True
        if mode == "first":
            break
if mode == "first" and not found:
    sys.exit(1)
PY
}

# First REACHABLE candidate, prints "url|source" and returns 0; return 1 when
# nothing answers. Unlike _psw_resolve_proxy this never falls back, so callers
# can distinguish "proxy alive" from "direct only" (auto mode needs that).
_psw_resolve_alive() {
  local line url
  if ! _psw_auto_detect_enabled; then
    url="$(_psw_config_get "$PROXY_SWITCHER_CONFIG" "proxy.url")"
    if [[ -n "$url" ]] && _psw_url_reachable "$url"; then
      _PSW_PROXY_SOURCE="config"
      print -r -- "$url|config"
      return 0
    fi
    return 1
  fi
  line="$(_psw_probe_candidates first)" || return 1
  [[ -n "$line" ]] || return 1
  _PSW_PROXY_SOURCE="${line##*|}"
  print -r -- "$line"
}

# Resolve the URL to inject: first reachable candidate. Prints "url|source".
# Falls back to the config url when detection is off or nothing answers.
_psw_resolve_proxy() {
  local line url
  if line="$(_psw_resolve_alive)"; then
    print -r -- "$line"
    return 0
  fi
  url="$(_psw_config_get "$PROXY_SWITCHER_CONFIG" "proxy.url")"
  _PSW_PROXY_SOURCE="config"
  print -r -- "$url|config"
}

# All reachable candidates, one "url|source" per line (picker menu).
_psw_available_proxies() {
  _psw_probe_candidates all
}

# Effective URL for an app: marker-pinned URL while it answers, else resolve
# (so a swapped proxy app is picked up without editing config.json).
_psw_marker_name() {   # $1=app -> 标记文件名（缺省时智能回落）
  local m
  m="$(_psw_config_get "$PROXY_SWITCHER_CONFIG" "markers.$1")"
  if [[ -z "$m" ]]; then
    case "$1" in
      opencode)    m=".opencode-proxy-on" ;;
      antigravity) m=".agy-proxy-on" ;;
      gemini)      m=".gemini-proxy-on" ;;
      grok)        m=".grok-proxy-on" ;;
      *)           m=".$1-proxy-on" ;;
    esac
  fi
  print -r -- "$m"
}

_psw_effective_proxy() {
  local app="$1" marker murl
  marker="$(_psw_marker_name "$app")"
  if [[ -n "$marker" && -f "$HOME/$marker" ]]; then
    murl="$(cat "$HOME/$marker" 2>/dev/null | tr -d '[:space:]')"
    if [[ "$murl" == http://* || "$murl" == https://* ]] && _psw_url_reachable "$murl"; then
      _PSW_PROXY_SOURCE="marker"
      print -r -- "$murl|marker"
      return 0
    fi
  fi
  _psw_resolve_proxy
}

# --- 每工具三态模式: auto / proxy(强制代理) / direct(强制直连) ----------------
# 标记文件（$HOME 下，名字取自 config.json markers.<app>）：
#   <marker>(…-on)   -> 强制代理：总是注入；标记里存的地址失效时改用探测结果
#   <marker>-off 后缀 -> 强制直连：绝不注入
#   两者都无          -> 自动：启动时探测，代理存活才注入（无代理不报错，直连）
# 老版本标记里存的是 URL；empty 文件同样表示强制代理，_psw_effective_proxy
# 读不到 URL 会回落到探测，行为兼容。
_psw_off_marker_name() {   # $1=on-marker 名 -> 打印 off-marker 名
  local m="$1"
  if [[ "$m" == *on ]]; then
    print -r -- "${m%??}off"
  else
    print -r -- "${m}-off"
  fi
}

_psw_get_mode() {   # $1=app -> "proxy" | "direct" | "auto"
  local on off
  on="$(_psw_marker_name "$1")"
  if [[ -n "$on" && -f "$HOME/$on" ]]; then
    print -r -- proxy
    return 0
  fi
  off="$(_psw_off_marker_name "$on")"
  if [[ -n "$off" && -f "$HOME/$off" ]]; then
    print -r -- direct
    return 0
  fi
  print -r -- auto
}

_psw_set_mode() {   # $1=app $2=auto|proxy|direct
  local on off
  on="$(_psw_marker_name "$1")"
  off="$(_psw_off_marker_name "$on")"
  rm -f "$HOME/$on" "$HOME/$off"
  case "$2" in
    proxy)  [[ -n "$on"  ]] && : > "$HOME/$on" ;;
    direct) [[ -n "$off" ]] && : > "$HOME/$off" ;;
  esac
}

# 统一注入决策点（桌面启动 + CLI 包装共用）。设置全局：
#   _PSW_DECISION_MODE = auto|proxy|direct
#   _PSW_DECISION_URL  = 注入地址（直连时为空）
#   _PSW_DECISION_SRC  = 来源 (marker|config|system|probe|none)
# 返回 0 = 应注入代理环境；1 = 直连。
# 注意来源必须从返回行解析：_psw_resolve_alive/_psw_effective_proxy 在 $()
# 子 shell 里运行，它们对 _PSW_PROXY_SOURCE 的赋值不会传回父进程。
_psw_decide_injection() {
  local app="$1" mode line url src
  mode="$(_psw_get_mode "$app")"
  _PSW_DECISION_MODE="$mode"
  _PSW_DECISION_URL=""
  _PSW_DECISION_SRC="none"
  case "$mode" in
    direct)
      return 1
      ;;
    proxy)
      line="$(_psw_effective_proxy "$app")"
      ;;
    *)
      if ! line="$(_psw_resolve_alive)"; then
        return 1
      fi
      ;;
  esac
  url="${line%%|*}"
  if [[ -z "$url" ]]; then
    return 1
  fi
  src="${line##*|}"
  _PSW_DECISION_URL="$url"
  _PSW_DECISION_SRC="$src"
  _PSW_PROXY_SOURCE="$src"
  return 0
}

# Mirror Gemini's proxy mode into its native Proxy Resolver preference.
# macOS Gemini (same Argo native layer as Windows 1.27+) ignores the proxy env
# vars we inject until its resolver is initialised; with EnableProxyResolver
# true the native curl layer follows the macOS system proxy (scutil) instead of
# forcing CURLOPT_NOPROXY="*" (curl code 28 -> 86, OAuth refresh timeout).
# Path verified on 1.159:
#   ~/Library/Application Support/com.google.GeminiMacOS/sys_preferences.json
# inject -> true, direct/auto-no-proxy -> false; other keys preserved,
# unchanged values skip the write, corrupt JSON is backed up and rebuilt.
# Prints a one-line status only when the file changed; returns 1 on failure.
_psw_gemini_set_proxy_resolver() {   # $1=1|0 (inject|clear)
  local want="$1" pref out
  pref="$HOME/Library/Application Support/com.google.GeminiMacOS/sys_preferences.json"
  if ! out="$(python3 - "$pref" "$want" <<'PY'
import datetime, json, os, shutil, sys, tempfile

path, want = sys.argv[1], sys.argv[2] == "1"
obj = None
if os.path.exists(path):
    try:
        with open(path, encoding="utf-8-sig") as f:
            obj = json.load(f)
        if not isinstance(obj, dict):
            raise ValueError("not a JSON object")
    except Exception:
        obj = None
        backup = path + ".bak-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        try:
            shutil.copy2(path, backup)
            print("警告: 无法解析 %s，已备份为 %s 并重建" % (path, backup), file=sys.stderr)
        except Exception as e:
            print("警告: 无法解析 %s，备份失败(%s)，已重建" % (path, e), file=sys.stderr)
if obj is None:
    obj = {}
cur = obj.get("EnableProxyResolver")
if isinstance(cur, bool) and cur == want:
    print("unchanged")
    sys.exit(0)
obj["EnableProxyResolver"] = want
tmp = None
try:
    d = os.path.dirname(path)
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".sys_preferences.", dir=d)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, path)
    tmp = None
except Exception as e:
    print("无法写入 %s: %s" % (path, e), file=sys.stderr)
    sys.exit(1)
finally:
    if tmp and os.path.exists(tmp):
        try:
            os.unlink(tmp)
        except Exception:
            pass
print("changed")
PY
  )"; then
    print -u2 "警告: Gemini Proxy Resolver 配置失败: $pref"
    return 1
  fi
  if [[ "$out" == "changed" ]]; then
    if [[ "$want" == "1" ]]; then
      print -r -- "Gemini 原生层 Proxy Resolver 已开启: $pref"
    else
      print -r -- "Gemini 原生层 Proxy Resolver 已关闭: $pref"
    fi
  fi
  return 0
}

# Gemini.app 环境适配: 检查 macOS 系统代理绕过列表，若包含错误的 '172.2*'
# 通配符（会错误命中 Google 的 172.217.* 节点导致走直连超时），自动修正为
# 标准的 172.20.*~172.29.*。原生层代理能力改由 sys_preferences.json 的
# EnableProxyResolver 控制（见 _psw_gemini_set_proxy_resolver），不再修改
# 已签名的 Gemini.app 二进制。
_psw_fix_gemini_bypass_if_needed() {
  local bin="$1"
  [[ -f "$bin" ]] || return 0
  [[ "$bin" == *"/Gemini" ]] || return 0

  if command -v networksetup >/dev/null 2>&1; then
    local bypass
    bypass="$(networksetup -getproxybypassdomains "Wi-Fi" 2>/dev/null || true)"
    if [[ "$bypass" == *"172.2*"* ]]; then
      local fixed
      fixed="${bypass//172.2\*/172.20.* 172.21.* 172.22.* 172.23.* 172.24.* 172.25.* 172.26.* 172.27.* 172.28.* 172.29.*}"
      # shellcheck disable=SC2086
      networksetup -setproxybypassdomains "Wi-Fi" $fixed >/dev/null 2>&1 || true
    fi
  fi
}

# Run a command with proxy env per the app's tri-state mode (see
# _psw_decide_injection). Prefix assignment only — does not export into the
# current shell. Prints a one-line decision note to stderr.
_psw_run_with_marker() {
  local app="$1"; shift
  if [[ ! -f "$PROXY_SWITCHER_CONFIG" ]]; then
    print -u2 "proxy-switcher: 找不到配置文件 $PROXY_SWITCHER_CONFIG"
    return 1
  fi
  local np
  np="$(_psw_no_proxy)"
  if _psw_decide_injection "$app"; then
    print -u2 "[proxy-switcher] ${_PSW_DECISION_MODE}: 走代理 $_PSW_DECISION_URL (来源: $_PSW_DECISION_SRC)"
    if [[ "$app" == "gemini" ]]; then
      # shellcheck disable=SC2097,SC2098 # 有意同时注入大小写代理变量与 NO_PROXY/no_proxy
      HTTPS_PROXY="$_PSW_DECISION_URL" HTTP_PROXY="$_PSW_DECISION_URL" ALL_PROXY="$_PSW_DECISION_URL" \
      https_proxy="$_PSW_DECISION_URL" http_proxy="$_PSW_DECISION_URL" all_proxy="$_PSW_DECISION_URL" \
      GRPC_PROXY="$_PSW_DECISION_URL" grpc_proxy="$_PSW_DECISION_URL" \
      NO_PROXY="$np" no_proxy="$np" \
        "$@"
    else
      # shellcheck disable=SC2097,SC2098 # 有意同时注入大小写代理变量与 NO_PROXY/no_proxy
      HTTPS_PROXY="$_PSW_DECISION_URL" HTTP_PROXY="$_PSW_DECISION_URL" ALL_PROXY="$_PSW_DECISION_URL" \
      https_proxy="$_PSW_DECISION_URL" http_proxy="$_PSW_DECISION_URL" all_proxy="$_PSW_DECISION_URL" \
      NO_PROXY="$np" no_proxy="$np" \
        "$@"
    fi
  else
    case "$_PSW_DECISION_MODE" in
      direct) print -u2 "[proxy-switcher] 强制直连（不走代理）" ;;
      *)      print -u2 "[proxy-switcher] 自动: 未检测到可用代理，直连运行" ;;
    esac
    "$@"
  fi
}

# For desktop launch: drop inherited proxy vars, inject per tri-state mode,
# sync Gemini's native Proxy Resolver pref to match, and return 0 if injecting
# / 1 if starting direct. Exports into the current (short-lived) launcher
# process so the spawned app inherits them.
_psw_prepare_desktop_env() {
  local app="$1" inject=0 np
  _PSW_GEMINI_PROXY_WARN=""
  np="$(_psw_no_proxy)"
  unset HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy NO_PROXY no_proxy GRPC_PROXY grpc_proxy
  if _psw_decide_injection "$app"; then
    inject=1
    export HTTPS_PROXY="$_PSW_DECISION_URL" HTTP_PROXY="$_PSW_DECISION_URL" ALL_PROXY="$_PSW_DECISION_URL"
    export https_proxy="$_PSW_DECISION_URL" http_proxy="$_PSW_DECISION_URL" all_proxy="$_PSW_DECISION_URL"
    if [[ "$app" == "gemini" ]]; then
      export GRPC_PROXY="$_PSW_DECISION_URL" grpc_proxy="$_PSW_DECISION_URL"
    fi
    export NO_PROXY="$np" no_proxy="$np"
  fi
  if [[ "$app" == "gemini" ]]; then
    _psw_gemini_set_proxy_resolver "$inject" || true
    if (( inject )) && ! _psw_system_proxy_present; then
      _PSW_GEMINI_PROXY_WARN="未检测到 macOS 系统代理，Gemini 原生登录/续期可能仍超时"
      print -u2 "警告: 未检测到 macOS 系统代理；Gemini 原生登录/续期只跟随系统代理，请开启代理软件的「系统代理」或 TUN，否则仍会超时。"
    fi
  fi
  if (( inject )); then
    return 0
  fi
  return 1
}
