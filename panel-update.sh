#!/usr/bin/env bash
# =============================================================================
# 妙妙屋X「开心版」面板 更新 + 分发源布置 脚本（在面板服务器上跑）
# =============================================================================
# 面板内置的「检查更新 / 立即更新」已被关闭（一点就会把你装回官方未改版、重新上锁），
# 面板升级改成在面板服务器上跑这个脚本。它做两件事：
#   1) 换面板二进制：从你的 GitHub Release 拉最新「开心版」面板，备份旧的、换上新的、重启。
#   2) 布置「主控分发源」：把你签名的 agent 放进面板的 data/agent-dist/，这样「添加服务器」
#      时即使节点连不上 GitHub/代理，也能从面板本身把 agent 转发下去（已验签、最可靠）。
#
# 用法（在面板所在服务器上，root）：
#   curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/zako-li/miaomiaowux/main/panel-update.sh | sudo bash
#   # 或下载后带参数跑：  sudo bash panel-update.sh [面板二进制路径]
#
# 环境变量可覆盖：
#   MMWX_PANEL_BIN   面板二进制绝对路径（默认自动探测）
#   MMWX_DATA        面板 data 目录（默认自动探测，一般是 面板同目录/data 或 /opt/mmwx/data）
#   MMWX_PANEL_TAG   面板 Release tag（默认 mmwx-v0.6.3）
#   MMWX_AGENT_TAG   agent Release tag（默认 mmwx-agent-v1.3.8）
#   MMWX_SERVICE     systemd 服务名（默认自动探测）
#   MMWX_NO_RESTART  =1 则只换、不重启
#   MMWX_SKIP_PANEL  =1 跳过换面板，只布置分发源
#   MMWX_SKIP_SEED   =1 跳过布置分发源，只换面板
# =============================================================================
set -euo pipefail

REPO="zako-li/miaomiaowux"
PANEL_TAG="${MMWX_PANEL_TAG:-mmwx-v0.6.3}"
AGENT_TAG="${MMWX_AGENT_TAG:-mmwx-agent-v1.3.8}"
PANEL_BIN="${1:-${MMWX_PANEL_BIN:-}}"
DATA_DIR="${MMWX_DATA:-}"
SERVICE="${MMWX_SERVICE:-}"

say()  { printf '\033[36m[*]\033[0m %s\n' "$*"; }
ok()   { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "请用 root 运行：sudo bash panel-update.sh"

ARCH="$(uname -m)"; case "$ARCH" in
  x86_64|amd64)  PANEL_ASSET="mmwx-linux-amd64" ;;
  aarch64|arm64) PANEL_ASSET="mmwx-linux-arm64" ;;
  *) die "不支持的架构：$ARCH（本脚本只处理 Linux amd64/arm64）" ;;
esac

# 多镜像下载：ghfast.top(国内快) 优先，失败降级 GitHub 直连 / gh-proxy。$1=github原始URL $2=落地文件
dl() {
  local url="$1" out="$2" u
  for u in "https://ghfast.top/$url" "$url" "https://gh-proxy.com/$url"; do
    if curl -fL --connect-timeout 10 --max-time 300 -o "$out" "$u" 2>/dev/null; then return 0; fi
  done
  return 1
}

# ---- 探测 systemd 服务、面板二进制、data 目录 --------------------------------
if [ -z "$SERVICE" ] && command -v systemctl >/dev/null 2>&1; then
  for s in mmwx mmwx-server mmw-panel mmwx-panel miaomiaowux mmw; do
    # 用 systemctl cat 探测单元是否存在；不要用 `list-unit-files | grep -q`——
    # grep -q 命中即退出会给上游 SIGPIPE，叠加 set -o pipefail 会让整条管道「命中却返回非0」。
    systemctl cat "$s" >/dev/null 2>&1 && { SERVICE="$s"; break; }
  done
fi
if [ -z "$PANEL_BIN" ] && [ -n "$SERVICE" ]; then
  CAND="$(systemctl cat "$SERVICE" 2>/dev/null | sed -n 's/^ExecStart=//p' | head -1 | awk '{print $1}' || true)"
  [ -n "$CAND" ] && [ -x "$CAND" ] && PANEL_BIN="$CAND"
fi
if [ -z "$PANEL_BIN" ]; then
  for p in /opt/mmwx/mmwx /opt/mmwx/mmwx-server /usr/local/bin/mmwx-server \
           /usr/local/bin/mmwx-linux-amd64 /usr/local/bin/mmwx-linux-arm64 ./mmwx ./mmwx-server; do
    [ -x "$p" ] && { PANEL_BIN="$p"; break; }
  done
fi
[ -n "$PANEL_BIN" ] || PANEL_BIN="$(command -v mmwx-server 2>/dev/null || true)"
[ -n "$PANEL_BIN" ] || die "找不到面板二进制，请指定：sudo bash panel-update.sh /路径/mmwx"
# data 目录：优先服务 WorkingDirectory，否则 面板同目录/data
if [ -z "$DATA_DIR" ]; then
  WD="$(systemctl cat "$SERVICE" 2>/dev/null | sed -n 's/^WorkingDirectory=//p' | head -1 || true)"
  if [ -n "$WD" ] && [ -d "$WD/data" ]; then DATA_DIR="$WD/data"
  else DATA_DIR="$(dirname "$PANEL_BIN")/data"; fi
fi

say "面板二进制：$PANEL_BIN"
say "data 目录 ：$DATA_DIR"
say "服务     ：${SERVICE:-（未探测到 systemd 服务，换完需自行重启）}"
say "面板 tag ：$PANEL_TAG    agent tag：$AGENT_TAG"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
STARTED_STOPPED=0
# 注意结尾的 `return 0`：这两个函数里的 `&&` 链在「跳过」时会返回非 0，
# 若作为语句直接暴露给 set -e 会误杀脚本（NO_RESTART=1 或无 systemd 时）。
stop_svc() { [ -n "$SERVICE" ] && [ "${MMWX_NO_RESTART:-0}" != "1" ] && { systemctl stop "$SERVICE" 2>/dev/null || true; STARTED_STOPPED=1; }; return 0; }
start_svc(){ [ -n "$SERVICE" ] && [ "${MMWX_NO_RESTART:-0}" != "1" ] && systemctl start "$SERVICE"; return 0; }

# ---- 阶段 1：换面板二进制 -----------------------------------------------------
if [ "${MMWX_SKIP_PANEL:-0}" != "1" ]; then
  say "下载面板 $PANEL_ASSET @ $PANEL_TAG ..."
  dl "https://github.com/${REPO}/releases/download/${PANEL_TAG}/${PANEL_ASSET}" "$TMP/panel" \
     || die "面板下载失败（确认 $PANEL_TAG 里有 $PANEL_ASSET，或换网络重试）"
  sz=$(wc -c < "$TMP/panel")
  { [ "$sz" -gt 1000000 ] && head -c4 "$TMP/panel" | grep -q $'\x7fELF'; } \
     || die "下载到的面板不对（$sz 字节，非 ELF，可能是 404 页面）"
  ok "面板下载成功：$sz 字节"
  stop_svc
  BAK="${PANEL_BIN}.bak.$(date +%Y%m%d%H%M%S)"
  cp -f "$PANEL_BIN" "$BAK" && ok "旧面板已备份 -> $BAK"
  install -m 0755 "$TMP/panel" "$PANEL_BIN" && ok "新面板已就位：$PANEL_BIN"
else
  say "跳过换面板（MMWX_SKIP_PANEL=1）"
fi

# ---- 阶段 2：布置主控分发源 agent-dist ---------------------------------------
# 结构（面板就按这个路径找）：
#   $DATA_DIR/agent-dist/latest/<asset>/<asset>  + .sig + .manifest
if [ "${MMWX_SKIP_SEED:-0}" != "1" ]; then
  seeded=0
  for A in mmw-agent-linux-amd64 mmw-agent-linux-arm64; do
    DST="$DATA_DIR/agent-dist/latest/$A"
    mkdir -p "$DST"
    say "布置分发源 $A ..."
    base="https://github.com/${REPO}/releases/download/${AGENT_TAG}/$A"
    if dl "$base" "$TMP/$A" && dl "$base.sig" "$TMP/$A.sig"; then
      asz=$(wc -c < "$TMP/$A")
      if [ "$asz" -gt 1000000 ] && head -c4 "$TMP/$A" | grep -q $'\x7fELF'; then
        install -m 0755 "$TMP/$A" "$DST/$A"
        install -m 0644 "$TMP/$A.sig" "$DST/$A.sig"
        dl "$base.manifest" "$TMP/$A.manifest" && install -m 0644 "$TMP/$A.manifest" "$DST/$A.manifest" 2>/dev/null || true
        ok "  $A 已就位（$asz 字节 + .sig）"
        seeded=$((seeded+1))
      else
        warn "  $A 下载内容不对（$asz 字节），跳过"
      fi
    else
      warn "  $A 下载失败，跳过（该架构的节点将只能走 ghfast/GitHub 装 agent）"
    fi
  done
  [ "$seeded" -gt 0 ] && ok "分发源布置完成（$seeded 个架构）；节点连不上外网时，面板会把 agent 转发下去。" \
                       || warn "分发源一个都没布成（网络问题）；可稍后重跑本脚本（MMWX_SKIP_PANEL=1 只补这一步）。"
else
  say "跳过布置分发源（MMWX_SKIP_SEED=1）"
fi

# ---- 重启 + 自检 --------------------------------------------------------------
if [ "${MMWX_NO_RESTART:-0}" != "1" ] && [ -n "$SERVICE" ]; then
  say "重启服务 $SERVICE ..."
  start_svc; sleep 2
  if systemctl is-active --quiet "$SERVICE"; then
    ok "面板已更新并重启完成。"
  else
    warn "服务未能启动，回滚面板到备份 ..."
    [ -n "${BAK:-}" ] && install -m 0755 "$BAK" "$PANEL_BIN" && systemctl start "$SERVICE" || true
    die "新面板启动失败，已回滚。请看：journalctl -u $SERVICE -n 50"
  fi
elif [ "$STARTED_STOPPED" = "1" ]; then
  start_svc
else
  ok "完成。请自行重启面板进程使其生效。"
fi

# ---- 阶段 3：注入 PRO 授权（自包含：不依赖授权服务器、不占端口、跨机器都对）----
# 面板的 PRO = DB 里 license_status 这条缓存；注入器按本机 data/machine-id +
# data/mmwx_master.key 算出正确的机器码/主控公钥，写一条 2050 永久 PRO 授权。
# 面板二进制已带 localized ed25519 旁路补丁，所以零签名的授权会被放行（不碰 TLS/JWT）。
if [ "${MMWX_SKIP_LICENSE:-0}" != "1" ]; then
  DB="$DATA_DIR/mmwx.db"
  if ! command -v python3 >/dev/null 2>&1; then
    warn "没有 python3，跳过 PRO 授权注入（装好 python3 后重跑本脚本即可，无需换面板：MMWX_SKIP_PANEL=1 MMWX_SKIP_SEED=1）"
  elif [ ! -f "$DATA_DIR/machine-id" ] || [ ! -f "$DATA_DIR/mmwx_master.key" ]; then
    warn "data/machine-id 或 mmwx_master.key 还没生成（让面板正常跑一次再重跑本脚本），暂跳过授权注入"
  else
    say "注入 PRO 授权（开心永久版 · 离线自包含）..."
    if dl "https://raw.githubusercontent.com/${REPO}/main/mmwx_license_seed.py" "$TMP/seed.py" && [ -s "$TMP/seed.py" ]; then
      if python3 "$TMP/seed.py" "$DB" 2>&1 | sed 's/^/    /'; then
        if [ -n "$SERVICE" ] && [ "${MMWX_NO_RESTART:-0}" != "1" ]; then
          systemctl restart "$SERVICE"; sleep 2
          if systemctl is-active --quiet "$SERVICE"; then ok "PRO 授权已生效：开心永久版（无需授权服务器）"
          else warn "注入后面板重启异常，请查：journalctl -u $SERVICE -n 50"; fi
        else
          ok "PRO 授权已写入，重启面板后生效"
        fi
      else
        warn "注入器执行失败；可手动跑：python3 /path/to/mmwx_license_seed.py $DB"
      fi
    else
      warn "注入器下载失败；把 mmwx_license_seed.py 传到服务器后手动跑：python3 mmwx_license_seed.py $DB"
    fi
  fi
fi

echo
ok "全部完成。面板是 Zako · 开心版、PRO 全解锁（离线自包含，无需授权服务器）；「添加服务器」装 agent 走 ghfast 快镜像，连不上就走面板转发。"
