#!/bin/bash
# ============================================================
#  fnos-wallpaper-rotate.sh   壁纸轮播（v1.5.5 秒级守护进程版）
#
#  过去由 cron 每分钟调用一次、脚本内部按「分钟」节流，因此最快只能
#  60 秒换一次，且用户质疑的「30 秒是否真的自动切换」根本做不到。
#  v1.5.5 改为常驻守护进程：内部每 5 秒检查一次是否到期，间隔以秒计，
#  最短 30 秒；cron 每分钟跑一次 --daemon 用 flock 做「拉起/去重」。
#
#  换图一律走 fnos-wallpaper-set.sh --desktop-only（只改 trim_sac 自定义
#  壁纸行文件，不碰 /usr/trim/www），因此轮播不会触发 fnOS nginx 完整性
#  监控重启，网页不会断连。桌面端由注入 index.html 的定时 JS 每 10 秒
#  做一次离屏指纹比对，内容变化时才以「淡入淡出」方式切换（仿 aerial-tv），
#  无需 F5 即可看到自动轮换，且静止时不闪。
#
#  配置（/var/lib/fnos-wallpaper/）:
#    rotate           1=开启
#    rotate_interval  间隔「分钟」，可为 0.5（=30 秒）/1/5/15/30/60/120/240
#                     沿用分钟单位是为了兼容旧版，无需迁移数据
#    custom_files     用户勾选加入池子的本地文件（每行一个绝对路径）
#    merge            1=合并轮播（每日精选历史图 + 我的照片放进同一个池子顺序轮换；
#                     仅「每日自动更新」关闭时生效，与每日更新互斥）
# ============================================================
set -uo pipefail

DATA_DIR="/var/lib/fnos-wallpaper"
WALL_DIR="$DATA_DIR/wallpapers"
LOG_FILE="/var/log/fnos-bing-wallpaper.log"
SET_BIN="/usr/local/sbin/fnos-wallpaper-set.sh"
ROT_TIME="$DATA_DIR/rotate.time"
ROT_LAST="$DATA_DIR/rotate_last"
DAEMON_LOCK="$DATA_DIR/.rotate-daemon.lock"
ONCE_LOCK="$DATA_DIR/.rotate.lock"
ROT_IDX="$DATA_DIR/rotate_idx"

log() { printf '[%s] [rotate] %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE"; }

interval_sec() {
  local m
  m="$(cat "$DATA_DIR/rotate_interval" 2>/dev/null || echo 5)"
  case "$m" in 0.5|1|5|15|30|60|120|240) ;; *) m=5 ;; esac
  awk "BEGIN{printf \"%d\", $m*60}"
}

rotate_enabled() {
  [ -f "$DATA_DIR/rotate" ] && [ "$(cat "$DATA_DIR/rotate" 2>/dev/null)" = "1" ]
}

# ---------- 组装壁纸池（do_rotate 与 --sync-index 共用） ----------
# 输出到 stdout，顺序与设置页「从上到下」一致：
#   merge=1（且每日自动更新关）→ 每日精选新→旧 + 我的照片
#   applied_src=photo（且我的照片非空）→ 我的照片
#   其余 → 每日精选新→旧
build_pool() {
  local MERGE=0 BING_AUTO_ON=0 SRC USE_PHOTO=0 PHOTOS= f
  [ -f "$DATA_DIR/merge" ] && [ "$(cat "$DATA_DIR/merge" 2>/dev/null)" = "1" ] && MERGE=1
  [ -f "$DATA_DIR/bing_auto" ] && [ "$(cat "$DATA_DIR/bing_auto" 2>/dev/null)" = "1" ] && BING_AUTO_ON=1
  if [ "$MERGE" -eq 1 ] && [ "$BING_AUTO_ON" -ne 1 ]; then
    # 合并轮播：每日精选网格是 sort -r（最新在最上），下面才是「我的照片」，
    # 所以池子按 sort -r 排最新→最旧，再接照片（之前用 sort 升序 = 用户看到的"倒序"）
    for f in $(ls -1 "$WALL_DIR"/bing-*.jpg 2>/dev/null | sort -r); do
      echo "$f"
    done
    if [ -s "$DATA_DIR/custom_files" ]; then
      grep -iE '\.(jpe?g|png|webp|bmp)$' "$DATA_DIR/custom_files" 2>/dev/null | head -300
    fi
    # 不要无条件改写 applied_src：真正应用后由 fnos-wallpaper-set.sh 按实际来源写入
    # （bing 文件名 / 照片完整路径），否则照片轮次状态会被误标成 bing
    [ -s "$DATA_DIR/applied_src" ] || printf 'bing\n' > "$DATA_DIR/applied_src" 2>/dev/null
  else
    SRC="$( [ -f "$DATA_DIR/applied_src" ] && cat "$DATA_DIR/applied_src" 2>/dev/null )"
    if [ "$SRC" = "photo" ] && [ -s "$DATA_DIR/custom_files" ]; then
      PHOTOS="$(grep -iE '\.(jpe?g|png|webp|bmp)$' "$DATA_DIR/custom_files" 2>/dev/null | head -300)"
      if [ -n "$PHOTOS" ]; then
        printf '%s\n' "$PHOTOS"
        USE_PHOTO=1
      fi
    fi
    if [ "$USE_PHOTO" -ne 1 ]; then
      for f in $(ls -1 "$WALL_DIR"/bing-*.jpg 2>/dev/null | sort -r); do
        echo "$f"
      done
      printf 'bing\n' > "$DATA_DIR/applied_src" 2>/dev/null
    fi
  fi
}

# 点选某张壁纸后同步轮播下标：让下一次自动轮换从「这张的下一张」继续，
# 而不是跳回旧下标对应的无关图片；同时重置间隔计时（从点选时刻重新倒计时）。
sync_index() {
  local target="${1:-}" pf sig pos
  [ -n "$target" ] || return 0
  rotate_enabled || return 0
  pf="$(mktemp)"
  build_pool | awk '!seen[$0]++' > "$pf"
  sig="$(md5sum "$pf" 2>/dev/null | awk '{print $1}')"
  [ -n "$sig" ] && printf '%s\n' "$sig" > "$DATA_DIR/rotate_pool.sig" 2>/dev/null
  pos="$(grep -nxF "$target" "$pf" 2>/dev/null | head -1 | cut -d: -f1)"
  if [ -n "$pos" ]; then
    # do_rotate 取的是 sed -n "$((idx+1))p"，而 pos 是点选图的 1-based 行号；
    # 因此把 idx 设为 pos，下一次恰好取到点选图的下一张（pos+1）
    echo "$pos" > "$ROT_IDX"
    touch "$ROT_TIME"
    log "轮播下标已同步到所选图片: ${target##*/} (next idx=$pos)"
  fi
  rm -f "$pf"
}

# ---------- 单次换图 ----------
do_rotate() {
  rotate_enabled || return 0
  [ -x "$SET_BIN" ] || return 0
  # 防御：每日自动更新开启时绝不轮播我的照片（二者互斥）
  if [ -f "$DATA_DIR/bing_auto" ] && [ "$(cat "$DATA_DIR/bing_auto" 2>/dev/null)" = "1" ]; then
    rm -f "$ONCE_LOCK" 2>/dev/null; return 0
  fi
  # 单次互斥锁：正常情况下本次换图结束即删除。若上次进程被强杀 / 断电留下残留锁，
  # 超过 3 分钟一律清理，避免轮播从此永久停摆（守护进程会每 5 秒空转 return）
  if [ -f "$ONCE_LOCK" ]; then
    lock_age=$(( $(date +%s) - $(stat -c %Y "$ONCE_LOCK" 2>/dev/null || echo 0) ))
    if [ "$lock_age" -gt 180 ]; then
      rm -f "$ONCE_LOCK" 2>/dev/null
    else
      return 0
    fi
  fi
  touch "$ONCE_LOCK" 2>/dev/null || return 0

  # ---------- 组装壁纸池：按「当前选中的模块」决定轮播源 ----------
  #   merge=1（且每日自动更新关闭）→ 合并池：每日精选历史图 + 我的照片
  #   applied_src=photo（且我的照片非空）→ 轮播我的照片
  #   其余（applied_src=bing / 空）→ 轮播每日精选历史图（bing-*.jpg）
  POOL_FILE="$(mktemp)"
  build_pool > "$POOL_FILE"
  # 去重但保留首次出现顺序（与设置页一致）
  awk '!seen[$0]++' "$POOL_FILE" > "$POOL_FILE.dedup"
  mv -f "$POOL_FILE.dedup" "$POOL_FILE"

  TOTAL=$(wc -l < "$POOL_FILE" 2>/dev/null || echo 0)
  if [ "$TOTAL" -lt 1 ]; then
    rm -f "$POOL_FILE" "$ONCE_LOCK"
    log "壁纸池为空，跳过轮播"
    return 0
  fi

  # ---------- 顺序轮换：记录下标，每次取「下一张」（按设置页从上到下的顺序，不再随机） ----------
  # 池子签名：成员或顺序一变（增删照片、Bing 图增减、切合并轮播）就重置下标，
  # 让轮播重新从页面最上方（最新一张）开始往下走，而不是停在旧下标对应的中间某张
  POOL_SIG="$(md5sum "$POOL_FILE" 2>/dev/null | awk '{print $1}')"
  if [ -n "$POOL_SIG" ] && [ "$(cat "$DATA_DIR/rotate_pool.sig" 2>/dev/null || true)" != "$POOL_SIG" ]; then
    printf '%s\n' "$POOL_SIG" > "$DATA_DIR/rotate_pool.sig" 2>/dev/null
    rm -f "$ROT_IDX" 2>/dev/null
  fi

  idx=0
  if [ -f "$ROT_IDX" ]; then
    idx="$(cat "$ROT_IDX" 2>/dev/null || echo 0)"
    case "$idx" in ''|*[!0-9]*) idx=0 ;; esac
  fi
  [ "$idx" -ge "$TOTAL" ] && idx=0
  PICK="$(sed -n "$((idx + 1))p" "$POOL_FILE")"

  # 下一张若正好是桌面当前已应用的图（刚开启轮播时池子第一张通常就是当前图），
  # 跳过它取再下一张：避免第一轮"原地不动"，让人以为没生效
  if [ "$TOTAL" -gt 1 ]; then
    CUR_S="$(cat "$DATA_DIR/applied_src" 2>/dev/null | tr -d '\r\n')"
    CUR_D="$(cat "$DATA_DIR/applied_detail" 2>/dev/null | tr -d '\r\n')"
    PICK_BN="${PICK##*/}"
    SAME=0
    case "$PICK_BN" in
      bing-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].jpg)
        [ "$CUR_S" = "bing" ] && [ "$CUR_D" = "$PICK_BN" ] && SAME=1 ;;
      *)
        [ "$CUR_S" = "photo" ] && [ "$CUR_D" = "$PICK" ] && SAME=1 ;;
    esac
    if [ "$SAME" -eq 1 ]; then
      idx=$(( (idx + 1) % TOTAL ))
      PICK="$(sed -n "$((idx + 1))p" "$POOL_FILE")"
    fi
  fi
  echo $(( (idx + 1) % TOTAL )) > "$ROT_IDX"
  rm -f "$POOL_FILE"
  [ -n "$PICK" ] || PICK="$(ls -1 "$WALL_DIR"/bing-*.jpg 2>/dev/null | sort -r | head -1)"
  [ -f "$PICK" ] || { rm -f "$ONCE_LOCK"; return 0; }

  # 仅支持静态图片轮播（飞牛桌面不支持视频动态壁纸）

  if bash "$SET_BIN" --desktop-only "$PICK" >> "$LOG_FILE" 2>&1; then
    echo "$PICK" > "$ROT_LAST"
    touch "$ROT_TIME"
    log "轮播已切换（桌面零断连）: $PICK"
  else
    # 失败也推进节流时间戳，避免坏文件让守护进程每 5 秒空转重试
    touch "$ROT_TIME"
    log "轮播应用失败: $PICK"
  fi
  rm -f "$ONCE_LOCK"
}

# ---------- 守护进程 ----------
# cron 每分钟执行一次 --daemon；flock -n 保证全场只有一个守护进程，
# 同时也让 cron 天然具备「挂了自动拉起」的能力。
start_daemon() {
  rotate_enabled || return 0
  exec 9>>"$DAEMON_LOCK" 2>/dev/null || return 0
  flock -n 9 2>/dev/null || return 0
  log "轮播守护进程启动 pid=$$"
  while true; do
    rotate_enabled || { log "轮播已关闭，守护进程退出"; break; }
    SEC="$(interval_sec)"
    now=$(date +%s)
    last=$(stat -c %Y "$ROT_TIME" 2>/dev/null || echo 0)
    if [ $((now - last)) -ge "$SEC" ]; then
      do_rotate
    fi
    # 5 秒一拍：设置里改间隔或关开关，最多 5 秒生效
    sleep 5
  done
  flock -u 9 2>/dev/null
  exec 9>&- 2>/dev/null
}

case "${1:-}" in
  --sync-index) sync_index "${2:-}" ;;
  --daemon) start_daemon ;;
  --ensure)
    # 供设置页保存后立刻拉起，避免等下一分钟 cron
    if rotate_enabled; then
      setsid nohup bash "$0" --daemon >/dev/null 2>&1 < /dev/null &
    fi
    ;;
  *) do_rotate ;;
esac
exit 0
