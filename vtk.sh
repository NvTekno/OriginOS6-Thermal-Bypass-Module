#!/system/bin/sh
# ============================================================
# 温控压制 · NVTECH
# SIG: nvtech — 二改请保留作者署名 NVTECH
# 去温控：停 thermal 服务 + 内核温区置 user_space + 清冷却 + GPU 档位归零（每轮重放）
# 调度：不碰任何 CPU/GPU 频率，完整交给 Scene 等第三方调度
# 附带：充电强制满速（本机不支持时自动跳过）、电池循环伪装（默认关，不建议开）
# 原作者：appp（Neo9 版） / 二改：NVTECH
# ============================================================

D=/data/local/tmp/vtk
PSVC_LIST="vendor.perfservice vendor.vivoperfservice vivo-vperf-hal-1-0 poweropt-service"
PSVC_PROP="persist.vivo.limitcpu=0
persist.vivo.qos.support=false"
PSVC_PSTATE=$D/perfsvc.state
PSVC_ORIG=$D/perfsvc.orig
PSVC_PIDF=$D/perfsvc.pid
mkdir -p "$D" 2>/dev/null

LOG=$D/vtk.log
HB=$D/heartbeat.log
PIDF=$D/watch.pid
LASTSTOP=$D/last_stop
RC=$D/respawn.count
GPIDF=$D/guard.pid
CPUPID=$D/cpu.pid
CONF=$D/loop.conf
ZP=$D/zones.bak
DB=$D/dev.bak
VER=6.0β
SIG="nvtech"

# 只停温控；perf 服务保留，Scene 才有完整控制通道
# 已知命名：thermal-engine / thermal-engine-v2 / thermal_core / thermald /
# thermal_manager / thermalloadalgod / thermal_intf；不在的 stop 失败无副作用
SVC_BASE="thermal-engine thermal-engine-v2 thermal_core thermald thermal_manager thermalloadalgod thermal_intf"
# 名字里带 thermal/throttl 的 init 服务都会被自动停掉；下面这些跳过
# android.thermal-hal 是 init 托管的 HAL，停了会被立刻拉起，只会空转
SVC_SKIP="android.thermal-hal"
SVC_EXTRA=""

# 完整压制名单：固定名 + 动态扫描（SVC_SCAN=1）+ 用户追加
SVCLIST=$D/svc.list
IGNORE=$D/svc.ignore
RETRY=$D/svc.retry
SVCLIST_T=$D/svc.list.t

# 服务名单缓存 60 秒：getprop 无参数要 dump 全部属性，每 5 秒跑一次太浪费
svc_list() {
  if [ "$PERF_STOP" = "1" ]; then
    echo "vivo-vperf-hal-1-0 vendor.vivoperfservice touch_boost"
  fi
  _n=$(date +%s)
  _t=$(cat "$SVCLIST_T" 2>/dev/null)
  if [ -f "$SVCLIST" ] && [ -n "$_t" ] && [ $((_n - _t)) -lt 60 ] 2>/dev/null; then
    cat "$SVCLIST"; return 0
  fi
  {
    echo $SVC_BASE $SVC_EXTRA
    if [ "$SVC_SCAN" = "1" ]; then
      getprop 2>/dev/null | sed -n 's/^\[init\.svc\.\(.*\)\]:.*/\1/p' \
        | grep -iE 'thermal|throttl' | grep -vxF -e android.thermal-hal
    fi
  } > "$SVCLIST.new" 2>/dev/null
  mv "$SVCLIST.new" "$SVCLIST" 2>/dev/null
  echo "$_n" > "$SVCLIST_T" 2>/dev/null
  cat "$SVCLIST" 2>/dev/null
  return 0
}

svc_skip() {
  case " $SVC_SKIP " in *" $1 "*) return 0 ;; esac
  # 被 init 反复拉回的服务会被记进忽略名单，不再跟它拉锯
  [ -f "$IGNORE" ] && grep -qx "$1" "$IGNORE" 2>/dev/null && return 0
  return 1
}

# 被立刻拉回的服务记账；连续 3 次就拉黑，避免无限杀-重启循环
# 失败一次记一次；累计 3 次（跨轮询）才拉黑，避免一次误判就放弃
svc_blacklist() {
  echo "$1" >> "$RETRY" 2>/dev/null
  _n=$(grep -cx "$1" "$RETRY" 2>/dev/null)
  [ -n "$_n" ] || _n=1
  if [ "$_n" -ge 3 ] 2>/dev/null; then
    grep -qx "$1" "$IGNORE" 2>/dev/null || echo "$1" >> "$IGNORE" 2>/dev/null
    log "svc: $1 连续 $_n 次被拉回，本次开机不再尝试"
  else
    log "svc: $1 被拉回 $_n 次，下轮再试"
  fi
}

CMS=/sys/class/cms_class
AGCONF=$D/aging.conf
AGBK=$D/aging_backup.conf
AC=$D/aging.pid

[ "$(id -u 2>/dev/null)" = "0" ] || { echo "需要 root"; exit 1; }

SELF=$(readlink -f "$0" 2>/dev/null)
[ -n "$SELF" ] || SELF=$0
MODDIR=${SELF%/*}

# 平台判定：优先读安装时写入的 soc 文件，没有就现场判断
soc_detect() {
  SOC=$(cat "$MODDIR/soc" 2>/dev/null)
  case "$SOC" in qc|mtk) return 0 ;; esac
  SOC=unknown
  case "$(getprop ro.board.platform 2>/dev/null) $(getprop ro.hardware 2>/dev/null)" in
    *mt[0-9]*|*MT[0-9]*|*mediatek*|*mtk*) SOC=mtk ;;
    *qcom*|*kalama*|*taro*|*waipio*|*cape*|*pineapple*|*kona*|*msm[0-9]*|*sm[0-9]*|*sdm*) SOC=qc ;;
  esac
  [ "$SOC" = "unknown" ] && [ -d /sys/class/kgsl ] && SOC=qc
  return 0
}

# ---------- 基础 ----------
log() {
  echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null
  cap "$LOG" 131072 65536
}

cap() {
  [ -f "$1" ] || return 0
  s=$(wc -c < "$1" 2>/dev/null || echo 0)
  [ "$s" -gt "$2" ] 2>/dev/null || return 0
  tail -c "$3" "$1" > "$1.t" 2>/dev/null && mv "$1.t" "$1" 2>/dev/null
}

PSN=$D/props.snap
# 每轮只 dump 一次属性表，服务状态从快照里取；比每个服务单独 getprop 快一个数量级
props_refresh() {
  getprop > "$PSN" 2>/dev/null
}
svc_state() {
  if [ -s "$PSN" ]; then
    sed -n "s/^\[init\.svc\.$1\]: \[\(.*\)\]$/\1/p" "$PSN" 2>/dev/null | head -1
  else
    getprop "init.svc.$1" 2>/dev/null
  fi
}

pid_alive() {
  [ -f "$1" ] || return 1
  p=$(cat "$1" 2>/dev/null)
  [ -n "$p" ] || return 1
  kill -0 "$p" 2>/dev/null || return 1
  grep -q vtk.sh "/proc/$p/cmdline" 2>/dev/null
}

pid_stop() {
  [ -f "$1" ] || return 0
  p=$(cat "$1" 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null
  rm -f "$1"
}

hb() {
  printf '%s %s\n' "$(date '+%H:%M:%S')" "$1" >> "$HB" 2>/dev/null
  # 每 100 行才检查一次长度，避免每轮都 wc 整个文件
  _c=$(( ${_hbn:-0} + 1 ))
  if [ "$_c" -ge 100 ]; then
    _c=0
    cap "$HB" 122880 65536
  fi
  _hbn=$_c
}

# 跳过 CPU 频率类冷却设备（避免顶掉 Scene 的锁频）
is_cd() {
  case "$1" in
    # 显示相关的冷却设备绝不碰：某些 MTK 面板驱动把 lcd-backlight 的 cur_state
    # 当亮度档位，写 0 = 黑屏
    *backlight*|*lcd*|*dsi*|*panel*) return 1 ;;
    *cpufreq*|*cpu[0-9]*|*thermal-cluster*) return 1 ;;
  esac
  return 0
}

# ---------- 温控移除 ----------
zone_sweep() {
  [ -f "$ZP" ] || : > "$ZP" 2>/dev/null
  for z in /sys/class/thermal/thermal_zone*; do
    p=""
    read -r p < "$z/policy" 2>/dev/null || continue     # 内建 read，不 fork
    [ "$p" = "user_space" ] && continue
    n=${z##*/}
    grep -q "^$n " "$ZP" 2>/dev/null || echo "$n $p" >> "$ZP" 2>/dev/null
    echo user_space > "$z/policy" 2>/dev/null
    echo enabled > "$z/mode" 2>/dev/null
  done
  return 0
}

zone_restore() {
  [ -f "$ZP" ] || return 0
  while read -r z p; do
    [ -n "$p" ] || continue
    f=/sys/class/thermal/$z/policy
    [ -f "$f" ] && echo "$p" > "$f" 2>/dev/null
    f=/sys/class/thermal/$z/mode
    [ -f "$f" ] && echo enabled > "$f" 2>/dev/null
  done < "$ZP"
  return 0
}

cooling_clear() {
  for d in /sys/class/thermal/cooling_device*; do
    t=""; c=""
    read -r t < "$d/type" 2>/dev/null || continue
    is_cd "$t" || continue
    read -r c < "$d/cur_state" 2>/dev/null || continue
    [ "$c" = "0" ] && continue
    echo 0 > "$d/cur_state" 2>/dev/null
  done
  return 0
}

stop_svc() {
  [ "$SVC_STOP" = "1" ] || return 0
  _hit=0
  for s in $(svc_list); do
    svc_skip "$s" && continue
    case "$(svc_state "$s")" in running|restarting|stopping) ;; *) continue ;; esac
    _hit=1
    stop "$s" 2>/dev/null
    _r=$(cat "$RC" 2>/dev/null); [ -n "$_r" ] || _r=0
    echo $((_r + 1)) > "$RC" 2>/dev/null
    date +%s > "$LASTSTOP" 2>/dev/null
    log "stop $s (cumulative=$((_r + 1)))"
  done
  [ "$_hit" = "1" ] || return 0
  # 复核一次：有些固件 stop 后会立刻被拉回，1 秒后再补一刀
  sleep 1
  for s in $(svc_list); do
    svc_skip "$s" && continue
    # 这里必须读实时状态：属性快照是 1 秒前的，看不出"刚被拉回"
    case "$(getprop "init.svc.$s" 2>/dev/null)" in running|restarting|stopping) ;; *) continue ;; esac
    stop "$s" 2>/dev/null
    svc_blacklist "$s"
  done
  return 0
}

start_svc() {
  for s in $SVC_BASE $SVC_EXTRA; do
    [ "$(svc_state "$s")" = "running" ] || start "$s" 2>/dev/null
  done
  return 0
}

# 注意：thermal_pwrlevel 是「当前功耗档」，不是用户配置。
# 早期版本在 off 时把它还原成开机时的值（常见是 8 档 = 空闲降耗），
# 结果 kgsl 会把 max_freq 钳在 439MHz，之后没人再改它 —— 表现为"停止后再应用，GPU 只有 439MHz"。
# 现在统一改为：只释放到 0（最高档），不备份、不还原。
dev_release() {
  rm -f "$DB" 2>/dev/null
  gpu_detect >/dev/null 2>&1
  [ -n "$GPUPWR" ] && echo 0 > "$GPUPWR" 2>/dev/null
}

dev_restore() {
  dev_release
}

cmd_apply() {
  load_cfg
  # V1.0 起不再支持额外服务压制，清掉旧版本留下的配置，避免误解
  [ -f "$D/extra_svc.conf" ] && rm -f "$D/extra_svc.conf" && log "removed legacy extra_svc.conf"
  props_refresh
  gpu_hwmax_save
  stop_svc
  zone_sweep
  cooling_clear
  zone_spoof
  batt_spoof
  gpu_guard
  # apply 时无条件释放一次 GPU 功耗档：清掉上一次 off/热限留下的钳制
  dev_release
  log "apply done, pwrlevel released, zones tracked=$(wc -l < "$ZP" 2>/dev/null)"
}

cmd_restore() {
  load_cfg          # 还原需要 ZONE_SPOOF_KEY / BATT_ZONES 等配置
  zone_restore
  dev_restore
  batt_restore
  zone_spoof_restore
  cmd thermalservice reset >/dev/null 2>&1
  rm -f "$D/gpu.hold" "$D/tstat"
  start_svc
  cooling_clear
  log "restore done"
}

# ---------- 守护 ----------
spawn() {
  if command -v setsid >/dev/null 2>&1; then
    ( setsid sh "$SELF" "$@" </dev/null >/dev/null 2>&1 & )
  else
    ( nohup sh "$SELF" "$@" </dev/null >/dev/null 2>&1 & )
  fi
}

cmd_watch() {
  pid_alive "$PIDF" && return 0
  rm -f "$PIDF"
  spawn _loop
  sleep 1
  pid_alive "$PIDF"
}

# 独立的 CPU 解锁循环：只做一件事，每 CPU_INT 秒复查三个簇的上限
cmd_cpuloop() {
  [ "$CPU_UNLOCK" = "1" ] || return 0
  if [ -f "$CPUPID" ]; then
    _p=$(cat "$CPUPID" 2>/dev/null)
    [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null && return 0
  fi
  rm -f "$CPUPID"
  spawn _cpu_loop
  sleep 1
  return 0
}

_cpu_loop() {
  echo -1000 > /proc/self/oom_score_adj 2>/dev/null
  echo $$ > "$CPUPID"
  load_cfg
  SLEEP=$(printf '%d.%03d' $((CPU_MS / 1000)) $((CPU_MS % 1000)))
  cpu_cdevs_build
  while [ -f "$CPUPID" ]; do
    cpu_unlock
    sleep "$SLEEP"
  done
}

cmd_stopwatch() {
  pid_stop "$PIDF"
  pid_stop "$GPIDF"
  pid_stop "$CPUPID"
  pid_stop "$D/charge.pid"
}

# 轻量看门狗：主守护被系统杀掉后自动拉起。它自己不碰任何一个 sysfs 节点。
cmd_guard() {
  pid_alive "$GPIDF" && return 0
  rm -f "$GPIDF"
  spawn _guard
  sleep 1
  pid_alive "$GPIDF"
}

_guard() {
  _o=$(cat "$GPIDF" 2>/dev/null)
  if [ -n "$_o" ] && [ "$_o" != "$$" ] && kill -0 "$_o" 2>/dev/null; then return 0; fi
  echo -1000 > /proc/self/oom_score_adj 2>/dev/null
  echo $$ > "$GPIDF"
  while [ -f "$GPIDF" ]; do
    if ! pid_alive "$PIDF"; then
      rm -f "$PIDF"
      log "guard: 主守护不存在，重新拉起"
      spawn _loop
      sleep 2
    fi
    sleep 20
  done
}

# 只改 loop.conf 里的一个键，其余保留
conf_set() {
  _k=$1; _v=$2; _t=$CONF.tmp
  if [ -f "$CONF" ]; then
    grep -v "^$_k=" "$CONF" > "$_t" 2>/dev/null
  else
    : > "$_t"
  fi
  echo "$_k=$_v" >> "$_t"
  mv "$_t" "$CONF" 2>/dev/null
}

# CPU 解锁开关：写配置 + 立即生效（守护每轮都会重读配置）
cmd_setcpu() {
  case "$1" in
    on)
      conf_set CPU_UNLOCK 1
      load_cfg
      cpu_unlock
      cmd_cpuloop
      log "setcpu: on"
      echo "CPU 解锁已开启：三簇上限顶到硬件值，cpu 冷却槽已清零"
      ;;
    off)
      conf_set CPU_UNLOCK 0
      pid_stop "$CPUPID"
      log "setcpu: off"
      echo "CPU 解锁已关闭：不再顶频，交由 Scene 等调度器接管"
      ;;
    *)
      load_cfg
      [ "$CPU_UNLOCK" = "1" ] && echo "CPU 解锁: 开" || echo "CPU 解锁: 关"
      ;;
  esac
}

cmd_setgpu() {
  case "$1" in
    on)
      conf_set GPU_LOCK 1
      load_cfg
      rm -f "$D/gpu.unit" 2>/dev/null
      gpu_hwmax_save
      gpu_guard
      log "setgpu: on"
      if [ "$GPUMODE" = "mali" ]; then
        echo "GPU 锁定已开启（Mali）。若出现黑屏/花屏，立即关闭：vtk.sh setgpu off"
      else
        echo "GPU 锁定已开启（$GPUMODE）"
      fi
      ;;
    off)
      conf_set GPU_LOCK 0
      log "setgpu: off"
      echo "GPU 锁定已关闭"
      ;;
    *)
      load_cfg
      echo "GPU 锁定: $([ "$GPU_LOCK" = "1" ] && echo 开 || echo 关)  模式: ${GPUMODE:-?}"
      ;;
  esac
}

cmd_setperf() {
  case "$1" in
    on)
      conf_set PERF_STOP 1
      load_cfg
      if [ "$SOC" = "mtk" ]; then
        conf_set SVC_STOP 1
        load_cfg
        echo "加强压制已开启：停温控服务 + 停 vivo-vperf-hal / vivoperfservice / touch_boost"
        echo "注意：部分 MTK 机型停 thermal_core 会黑屏，出现异常请立刻 setperf off"
      else
        echo "加强压制已开启：额外停 vivo-vperf-hal / vivoperfservice / touch_boost"
      fi
      log "setperf: on" ;;
    off)
      conf_set PERF_STOP 0
      conf_set SVC_STOP 0
      load_cfg
      log "setperf: off"
      echo "加强压制已关闭：不再停止任何温控服务" ;;
    *)   load_cfg; echo "加强压制: $([ "$PERF_STOP" = "1" ] && echo 开 || echo 关)" ;;
  esac
}

cmd_setzone() {
  case "$1" in
    on)  conf_set ZONE_SPOOF 1; load_cfg; zone_spoof; log "setzone: on"; echo "温度伪装已开启：${ZONE_SPOOF_KEY} → ${ZONE_SPOOF_T}℃" ;;
    off) conf_set ZONE_SPOOF 0; load_cfg; zone_spoof_restore; log "setzone: off"; echo "温度伪装已关闭，恢复真实读数" ;;
    *)   load_cfg; echo "温度伪装: $([ "$ZONE_SPOOF" = "1" ] && echo 开 || echo 关) (${ZONE_SPOOF_T}℃ / ${ZONE_SPOOF_KEY})" ;;
  esac
}

cmd_setbatt() {
  case "$1" in
    on)
      conf_set BATT_SPOOF 1
      load_cfg
      zone_spoof
    batt_spoof
      log "setbatt: on (${BATT_TEMP}C)"
      echo "电池温控伪装已开启：${BATT_ZONES} -> ${BATT_TEMP}℃"
      echo "警告：上层将看不到真实电池温度，高温充电风险自负"
      ;;
    off)
      conf_set BATT_SPOOF 0
      load_cfg
      batt_restore
      log "setbatt: off"
      echo "电池温控伪装已关闭，温区恢复真实读数"
      ;;
    *)
      load_cfg
      [ "$BATT_SPOOF" = "1" ] && echo "电池伪装: 开 (${BATT_TEMP}℃)" || echo "电池伪装: 关"
      ;;
  esac
}

cmd_on() {
  cmd_apply
  cmd_watch
  cmd_cpuloop
  cmd_guard
  hb yes
  log "ON"
  echo "已开启：温控移除，频率交给调度"
}

cmd_off() {
  # 必须先停看门狗，否则它会在 20 秒内把主守护重新拉起来
  rm -f "$IGNORE" "$RETRY" 2>/dev/null
  pid_stop "$GPIDF"
  rm -f "$GPIDF" 2>/dev/null
  pid_stop "$CPUPID"
  pid_stop "$PIDF"
  cmd_restore
  hb no
  log "OFF"
  echo "已关闭：温控恢复"
}

# 轮询间隔（秒），可在 $D/loop.conf 里写 LOOP_INT=3 覆盖；范围 2~60
# 配置载入：必须在当前 shell 执行（$(...) 是子 shell，赋值会丢）
load_cfg() {
  LOOP_INT=5         # 守护轮询（秒）
  PWR_FORCE=0        # 强写 GPU thermal_pwrlevel=0（实测空转，默认关）
  TSTAT_FORCE=1      # 把框架温控等级覆盖为 0
  TSTAT_INT=30       # 覆盖间隔（秒）；dumpsys 较重，别设太小
  GPU_LOCK=1         # GPU 频率锁定：高通默认开（同 3.0），MTK 默认关
  GPU_TEMP_MAX=0     # 0 = 不限温度，始终顶回（榨干模式）；非 0 为 60~100 的温度红线
  CPU_UNLOCK=0       # 1 = 把 CPU 三簇上限顶到硬件值，并清掉调度器的 cpu 冷却槽
  CPU_MS=100         # CPU 抢占间隔（毫秒）；50~2000，默认 100ms
  SVC_SCAN=1         # 1 = 自动扫描名字含 thermal/throttl 的服务
  SVC_STOP=1         # 1 = 真的去 stop 它们；0 = 只扫描不停止（排查用）
  PERF_STOP=0        # 1 = 额外停 vivo-vperf-hal / vendor.vivoperfservice / touch_boost
  ZONE_SPOOF=1       # 1 = 给 shell/skin/ntc 等温区写 emul_temp，让上层读到假温度
  ZONE_SPOOF_T=30    # 伪装温度（℃）
  ZONE_SPOOF_KEY="shell skin ntc quiet"   # 按 type 关键字匹配
  BATT_SPOOF=0       # 1 = 给电池相关温区写 emul_temp，骗过上层（默认关，见 README 警告）
  BATT_TEMP=30       # 伪装的目标温度（℃）
  BATT_ZONES="battery mtk_battery bq_bms battntc bat_btb vbat usb vir_tshell"

  SVC_STOP=""
  [ -f "$D/loop.conf" ] && . "$D/loop.conf" 2>/dev/null
  # 跨重启清理：/data/local/tmp 会保留，但黑名单只应对本次开机有效
  _bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
  _obid=$(cat "$D/boot.id" 2>/dev/null)
  if [ -n "$_bid" ] && [ "$_bid" != "$_obid" ]; then
    rm -f "$IGNORE" "$RETRY" "$D/gpu.unit" 2>/dev/null
    echo "$_bid" > "$D/boot.id" 2>/dev/null
  fi
  SVC_STOP_SET=""
  GPU_LOCK_SET=""
  grep -q '^SVC_STOP=' "$D/loop.conf" 2>/dev/null && SVC_STOP_SET=1
  grep -q '^GPU_LOCK=' "$D/loop.conf" 2>/dev/null && GPU_LOCK_SET=1
  ZONE_SPOOF_SET=""
  grep -q '^ZONE_SPOOF=' "$D/loop.conf" 2>/dev/null && ZONE_SPOOF_SET=1

  case "$LOOP_INT" in ''|*[!0-9]*) LOOP_INT=5 ;; esac
  [ "$LOOP_INT" -lt 2 ] 2>/dev/null && LOOP_INT=2
  [ "$LOOP_INT" -gt 60 ] 2>/dev/null && LOOP_INT=60

  [ "$PWR_FORCE" = "1" ] || PWR_FORCE=0
  [ "$TSTAT_FORCE" = "0" ] || TSTAT_FORCE=1
  [ "$GPU_LOCK" = "1" ] || GPU_LOCK=0
  soc_detect
  gpu_detect >/dev/null 2>&1
  # 高通：默认开启（kgsl 路径稳定，实测能把 680 顶回 900）
  # MTK ：默认关闭（Mali 频表单位不一致、GED 节点语义特殊，需手动确认后再开）
  if [ "$SOC" = "mtk" ] && [ -z "$GPU_LOCK_SET" ]; then
    GPU_LOCK=0
  fi
  # 找不到 GPU 频率节点（既没 kgsl 也没 mali devfreq）才关闭
  [ "$GPUMODE" = "none" ] && GPU_LOCK=0
  # 单位校验失败过的机器，本次开机不再尝试
  [ -f "$D/gpu.unit" ] && GPU_LOCK=0
  [ "$CPU_UNLOCK" = "1" ] || CPU_UNLOCK=0
  # 兼容旧配置：只写了 CPU_INT（秒）就换算成毫秒
  if [ -n "$CPU_INT" ]; then
    case "$CPU_INT" in ''|*[!0-9]*) : ;; *) CPU_MS=$((CPU_INT * 1000)) ;; esac
  fi
  case "$CPU_MS" in ''|*[!0-9]*) CPU_MS=100 ;; esac
  [ "$CPU_MS" -lt 50 ] 2>/dev/null && CPU_MS=50
  [ "$CPU_MS" -gt 2000 ] 2>/dev/null && CPU_MS=2000
  [ "$SVC_SCAN" = "0" ] || SVC_SCAN=1
  # 高通：默认停服务（实测安全且有效）
  # MTK ：默认不停（thermal_core 等牵涉显示/充电，停掉会黑屏甚至死机；
  #       且实测停不停对 CPU 上限没有影响），需要时用「加强压制」打开
  if [ "$SOC" = "mtk" ]; then
    # MTK：停不停服务完全由「加强压制」决定，不认 loop.conf 里的旧值
    [ "$PERF_STOP" = "1" ] && SVC_STOP=1 || SVC_STOP=0
  else
    [ -z "$SVC_STOP_SET" ] && SVC_STOP=1
  fi
  [ "$SVC_STOP" = "1" ] || SVC_STOP=0
  # 方案分流：
  #   高通  → 原方案（停 thermal-engine + 温区 user_space + 冷却清零），不做温度伪装
  #   联发科 → 服务杀不动，改用温度伪装让上层读到假温度
  if [ -z "$ZONE_SPOOF_SET" ]; then
    [ "$SOC" = "mtk" ] && ZONE_SPOOF=1 || ZONE_SPOOF=0
  fi
  [ "$ZONE_SPOOF" = "1" ] || ZONE_SPOOF=0
  case "$ZONE_SPOOF_T" in ''|*[!0-9]*) ZONE_SPOOF_T=30 ;; esac
  [ "$ZONE_SPOOF_T" -lt 20 ] 2>/dev/null && ZONE_SPOOF_T=20
  [ "$ZONE_SPOOF_T" -gt 45 ] 2>/dev/null && ZONE_SPOOF_T=45
  [ "$BATT_SPOOF" = "1" ] || BATT_SPOOF=0
  case "$BATT_TEMP" in ''|*[!0-9]*) BATT_TEMP=30 ;; esac
  [ "$BATT_TEMP" -lt 20 ] 2>/dev/null && BATT_TEMP=20
  [ "$BATT_TEMP" -gt 45 ] 2>/dev/null && BATT_TEMP=45

  case "$TSTAT_INT" in ''|*[!0-9]*) TSTAT_INT=30 ;; esac
  [ "$TSTAT_INT" -lt 5 ] 2>/dev/null && TSTAT_INT=5
  [ "$TSTAT_INT" -gt 120 ] 2>/dev/null && TSTAT_INT=120

  case "$GPU_TEMP_MAX" in ''|*[!0-9]*) GPU_TEMP_MAX=0 ;; esac
  if [ "$GPU_TEMP_MAX" -ne 0 ] 2>/dev/null; then
    [ "$GPU_TEMP_MAX" -lt 60 ] 2>/dev/null && GPU_TEMP_MAX=60
    [ "$GPU_TEMP_MAX" -gt 100 ] 2>/dev/null && GPU_TEMP_MAX=100
  fi

  INT=$LOOP_INT
}

# 只取间隔数值时用（子 shell 里跑，不影响调用者）
loop_int() {
  ( load_cfg; echo "$LOOP_INT" )
}

cputicks() { awk '{print $14+$15}' /proc/$$/stat 2>/dev/null || echo 0; }

_loop() {
  echo -1000 > /proc/self/oom_score_adj 2>/dev/null
  echo $$ > "$PIDF"
  n=0
  _t0=$(cputicks); _s0=$(date +%s)
  while [ -f "$PIDF" ]; do
    load_cfg
    props_refresh
    stop_svc
    cooling_clear
    gpu_guard
    zone_spoof
    batt_spoof
    # 每 60 秒检查一次框架温控等级（dumpsys 较重，不放在每轮）
    _now=$(date +%s)
    if [ $((_now - ${_last_ts:-0})) -ge "$TSTAT_INT" ]; then
      _last_ts=$_now
      tstat_check
    fi
    # GPU 档位默认不写：实测 kgsl 按负载自行重算（空闲 7、满载 0），写 0 是空转。
    # 真要强钉最高频，loop.conf 写 PWR_FORCE=1
    [ "$PWR_FORCE" = "1" ] && [ -n "$GPUPWR" ] && echo 0 > "$GPUPWR" 2>/dev/null
    # 每轮都扫：zone_sweep 内部对已是 user_space 的温区只读不写，成本可忽略
    zone_sweep
    # 监督：循环伪装守护被杀后自动拉起
    if [ -f "$AGCONF" ] && ! pid_alive "$AC"; then
      rm -f "$AC"
      spawn _aging_loop
    fi
    hb yes
    n=$((n + 1))
    # 每 12 轮（约 1 分钟）算一次自身 CPU 占用
    if [ $((n % 12)) -eq 0 ]; then
      _t1=$(cputicks); _s1=$(date +%s)
      _dt=$((_t1 - _t0)); _ds=$((_s1 - _s0))
      if [ "$_ds" -gt 0 ] 2>/dev/null; then
        echo "$(( _dt * 100 / (_ds * 100) )).$(( (_dt * 10000 / (_ds * 100)) % 100 ))" > "$D/cpu.pct" 2>/dev/null
      fi
      _t0=$_t1; _s0=$_s1
    fi
    sleep "$INT"
  done
}

# ---------- 充电（已按机型移除）----------
# 各机型充电节点不同（vfcs_class/fchg_fcc_ma 等），通用版不做实现，
# 故整个充电加速/停充策略已从模块中移除，避免给出"看起来能用其实没生效"的假象。
cmd_charge() {
  echo "本机节点缺失（vfcs_class/fchg_fcc_ma 不可写），充电控制功能已移除。"
  echo "充电保护请交给系统（保持 com.vivo.pem 未被冻结）。"
}

# ---------- 电池循环 ----------
aging_node() {
  for f in "$CMS/battery_health_cyclecount" "$CMS/cycle_count_from_board" /sys/class/power_supply/battery/cycle_count; do
    [ -f "$f" ] && [ -w "$f" ] && { echo "$f"; return 0; }
  done
  return 1
}

aging_has() { aging_node >/dev/null 2>&1; }

aging_backup() {
  [ -f "$AGBK" ] && return 0
  f=$(aging_node) || return 1
  printf 'NODE=%s\nORIG=%s\n' "$f" "$(cat "$f" 2>/dev/null)" > "$AGBK" 2>/dev/null
}

aging_apply() {
  f=$(aging_node) || return 1
  echo "$1" > "$f" 2>/dev/null
  echo "$1" > /sys/class/power_supply/battery/cycle_count 2>/dev/null
}

aging_restore() {
  [ -f "$AGBK" ] || return 0
  . "$AGBK" 2>/dev/null
  [ -n "$NODE" ] && [ -n "$ORIG" ] && echo "$ORIG" > "$NODE" 2>/dev/null
  [ -n "$ORIG" ] && echo "$ORIG" > /sys/class/power_supply/battery/cycle_count 2>/dev/null
  return 0
}

_aging_loop() {
  echo $$ > "$AC"
  while [ -f "$AC" ]; do
    [ -f "$AGCONF" ] && . "$AGCONF" 2>/dev/null
    [ -n "$AGING_CYCLES" ] && aging_apply "$AGING_CYCLES"
    sleep 30
  done
}

cmd_aging() {
  case "$1" in
    on)
      aging_has || { echo "本机没有可写的循环计数节点"; return 1; }
      aging_backup
      n=$2
      case "$n" in
        ''|*[!0-9]*) n=$(sed -n 's/^AGING_CYCLES=//p' "$AGCONF" 2>/dev/null) ;;
      esac
      [ -n "$n" ] || n=50
      [ "$n" -lt 1 ] 2>/dev/null && n=1
      [ "$n" -gt 999 ] 2>/dev/null && n=999
      printf 'AGING_CYCLES=%s\n' "$n" > "$AGCONF" 2>/dev/null
      aging_apply "$n"
      pid_alive "$AC" || { rm -f "$AC"; spawn _aging_loop; sleep 1; }
      log "aging on $n"
      echo "已开启：显示 $n 次"
      ;;
    off)
      pid_stop "$AC"
      aging_restore
      rm -f "$AGCONF"
      log "aging off"
      echo "已关闭并还原"
      ;;
    set)
      n=$2
      case "$n" in ''|*[!0-9]*) echo "用法: vtk.sh aging set <1-999>"; return 1 ;; esac
      [ "$n" -lt 1 ] 2>/dev/null && n=1
      [ "$n" -gt 999 ] 2>/dev/null && n=999
      printf 'AGING_CYCLES=%s\n' "$n" > "$AGCONF" 2>/dev/null
      aging_apply "$n"
      log "aging set $n"
      echo "已设置：$n 次"
      ;;
    status)
      if aging_has; then echo "  支持: yes"; else echo "  支持: no"; fi
      if pid_alive "$AC"; then echo "  守护: 运行中"; else echo "  守护: 未运行"; fi
      f=$(aging_node 2>/dev/null)
      [ -n "$f" ] && echo "  当前: $(cat "$f" 2>/dev/null)"
      [ -f "$AGBK" ] && echo "  原始: $(sed -n 's/^ORIG=//p' "$AGBK" 2>/dev/null)"
      ;;
    *)
      echo "用法: vtk.sh aging {on [次数]|off|set <次数>|status}"
      ;;
  esac
}

# ---------- 状态 ----------
soc_temp() {
  _best=-1
  for z in /sys/class/thermal/thermal_zone*; do
    ty=""; t=""
    read -r ty < "$z/type" 2>/dev/null || continue
    case "$ty" in
      *cpu*|*soc*|*ap*temp*|*cluster*) ;;
      *) continue ;;
    esac
    read -r t < "$z/temp" 2>/dev/null || continue
    case "$t" in ''|*[!0-9-]*) continue ;; esac
    [ "$t" -gt "$_best" ] && _best=$t
  done
  [ "$_best" -lt 0 ] && _best=0
  echo $((_best / 1000))
}

hb_age() {
  [ -f "$HB" ] || { echo "无"; return 0; }
  _o=$(stat -c %Y "$HB" 2>/dev/null)
  case "$_o" in ''|*[!0-9]*) echo "?"; return 0 ;; esac
  _n=$(date +%s)
  [ "$_n" -ge "$_o" ] && echo $((_n - _o)) || echo "?"
}

zone_stat() {
  ok=0
  bad=0
  for z in /sys/class/thermal/thermal_zone*; do
    p=""
    read -r p < "$z/policy" 2>/dev/null || continue
    if [ "$p" = "user_space" ]; then ok=$((ok + 1)); else bad=$((bad + 1)); fi
  done
}

cool_stat() {
  cool=0
  for d in /sys/class/thermal/cooling_device*; do
    [ -d "$d" ] || continue
    cool=$((cool + 1))
  done
}

# 统计被占用的冷却节点：ours = 温控类（模块负责清 0），skip = 调度类 cpu*（刻意不碰）
cdev_stat() {
  cdev_ours=0
  cdev_skip=0
  for d in /sys/class/thermal/cooling_device*; do
    [ -d "$d" ] || continue
    _c=""
    read -r _c < "$d/cur_state" 2>/dev/null || continue
    case "$_c" in ''|0) continue ;; esac
    _ty=""
    read -r _ty < "$d/type" 2>/dev/null || continue
    if is_cd "$_ty"; then
      cdev_ours=$((cdev_ours + 1))
    else
      cdev_skip=$((cdev_skip + 1))
    fi
  done
}

# GPU 抽象：高通走 kgsl，MTK 走 Mali 的 devfreq，接口一样只是目录不同
GPUDIR=""
GPUPWR=""
GPUMODE=""
GEDUP=/sys/kernel/ged/hal/custom_upbound_gpu_freq
GEDBOOST=/sys/kernel/ged/hal/custom_boost_gpu_freq

gpu_detect() {
  [ -n "$GPUMODE" ] && return 0
  # 安装时已经探测过的优先
  _m=$(cat "$MODDIR/gpu_mode" 2>/dev/null)
  case "$_m" in
    kgsl) GPUMODE=kgsl; GPUDIR=/sys/class/kgsl/kgsl-3d0/devfreq; GPUPWR=/sys/class/kgsl/kgsl-3d0/thermal_pwrlevel; return 0 ;;
    mali)
      for d in /sys/class/devfreq/*.mali /sys/class/devfreq/*mali*; do
        [ -f "$d/max_freq" ] || continue
        GPUMODE=mali; GPUDIR=$d; GPUPWR=""
        [ -f "$GEDUP" ] && GPUMODE=mali-ged
        return 0
      done
      ;;
  esac
  if [ -d /sys/class/kgsl/kgsl-3d0 ]; then
    GPUMODE=kgsl
    GPUDIR=/sys/class/kgsl/kgsl-3d0/devfreq
    GPUPWR=/sys/class/kgsl/kgsl-3d0/thermal_pwrlevel
    return 0
  fi
  for d in /sys/class/devfreq/*.mali /sys/class/devfreq/*mali*; do
    [ -f "$d/max_freq" ] || continue
    GPUMODE=mali
    GPUDIR=$d
    GPUPWR=""
    # MTK：真正管 GPU 上限的是 GED 的 custom_upbound_gpu_freq，
    # devfreq 的 max_freq 因为 governor=dummy 基本不生效
    [ -f "$GEDUP" ] && GPUMODE=mali-ged
    return 0
  done
  GPUMODE=none
  return 1
}

# 读当前 GPU 上限：优先 GED，读不到退回 devfreq（有些机型 GED 节点仅 root 可读/可写）
GPUOPP=/proc/gpufreqv2/gpu_working_opp_table

# MTK 的权威频表：解析 gpu_working_opp_table，取最大频率
# 表里同时有 freq / volt 等数字，靠数量级筛（freq 一般在 1e5~2e9，volt 在 1e5~1e6）
gpu_opp_max() {
  [ -f "$GPUOPP" ] || return 1
  _v=$(tr -cs '0-9' '\n' < "$GPUOPP" 2>/dev/null | awk '$1>=1000000' | sort -n | tail -1)
  [ -n "$_v" ] || return 1
  # 若最大只有百万级，认定为 kHz
  [ "$_v" -lt 100000000 ] 2>/dev/null && _v=$((_v * 1000))
  echo "$_v"
}

gpu_cur() {
  gpu_detect >/dev/null 2>&1 || return 1
  _v=""
  [ -n "$GPUMODE" ] || return 1
  _p=$(gpu_freq_node 2>/dev/null)
  [ -n "$_p" ] && _v=$(cat "$_p" 2>/dev/null | tr -d '\n')
  case "$_v" in ''|*[!0-9]*) _v="";; esac
  if [ -z "$_v" ] && [ -n "$GPUDIR" ]; then
    _v=$(cat "$GPUDIR/max_freq" 2>/dev/null | tr -d '\n')
    case "$_v" in ''|*[!0-9]*) _v="";; esac
  fi
  # GED 的 custom_upbound_gpu_freq = 0 表示"不设自定义上限"，等价于满血
  if [ "$_v" = "0" ] && [ "$GPUMODE" = "mali-ged" ]; then
    # upbound=0 表示"无自定义上限"，真实上限用 OPP 表（优先）或记录的硬件值
    _v=$(gpu_opp_max 2>/dev/null)
    [ -n "$_v" ] || _v=$(cat "$GPUHW" 2>/dev/null)
    case "$_v" in ''|*[!0-9]*) _v="";; esac
  fi
  [ -n "$_v" ] && { echo "$_v"; return 0; }
  return 1
}

gpu_freq_node() {
  gpu_detect || return 1
  if [ "$GPUMODE" = "mali-ged" ] && [ -f "$GEDUP" ]; then
    echo "$GEDUP"
  else
    echo "$GPUDIR/max_freq"
  fi
}
gpu_avail_node() { gpu_detect && echo "$GPUDIR/available_frequencies"; }
TSFILE=$D/tstat
GPUHW=$D/gpu.hwmax

# 记住 GPU 的硬件上限（apply 时抓一次，那时一般还是满血）
gpu_hwmax_save() {
  [ -f "$GPUHW" ] && return 0
  _m=""
  # MTK：优先用 gpufreqv2 的真实 OPP 表（devfreq 在 MTK 上 governor=dummy，表不可信）
  _o=$(gpu_opp_max 2>/dev/null)
  if [ -n "$_o" ]; then
    echo "$_o" > "$GPUHW" 2>/dev/null
    log "gpu: 硬件上限取自 gpufreqv2 OPP 表 = $_o"
    return 0
  fi
  for f in "$(gpu_avail_node 2>/dev/null)" "/sys/class/kgsl/kgsl-3d0/gpu_available_frequencies"; do
    [ -r "$f" ] || continue
    _m=$(tr ' ' '\n' < "$f" 2>/dev/null | sed '/^$/d' | sort -n | tail -1)
    [ -n "$_m" ] && break
  done
  [ -n "$_m" ] || _m=$(cat "$(gpu_freq_node 2>/dev/null)" 2>/dev/null)
  # 合理性检查：必须是数字，且不能低于当前上限
  # 注意单位：高通 kgsl 用 Hz（900000000），MTK Mali 的 devfreq 常用 kHz（1300000），
  # 所以不能写死阈值，只用"不能比当前上限还小"来判断。
  case "$_m" in ''|*[!0-9]*) _m="" ;; esac
  if [ -n "$_m" ]; then
    _cur=$(cat "$(gpu_freq_node 2>/dev/null)" 2>/dev/null)
    case "$_cur" in ''|*[!0-9]*) : ;; *)
      # 不能低于当前上限
      [ "$_m" -lt "$_cur" ] 2>/dev/null && _m=""
      # 高出 8 倍以上 → 明显是单位不一致（Hz vs kHz 差 1000 倍）
      if [ -n "$_m" ] && [ "$_cur" -gt 0 ] 2>/dev/null; then
        [ "$_m" -gt $((_cur * 8)) ] 2>/dev/null && {
          log "gpu: 频表($(echo "$_m"))与当前上限($(echo "$_cur"))单位不一致，放弃 GPU 锁定"
          echo 1 > "$D/gpu.unit" 2>/dev/null
          _m=""
        }
      fi
      ;;
    esac
  fi
  [ -n "$_m" ] && echo "$_m" > "$GPUHW" 2>/dev/null
}

# 校验缓存的硬件上限是否还有效：频表变了、或者当前值比它高，都算失效
gpu_hw_ok() {
  _hw=$1
  [ -n "$_hw" ] || return 1
  _cur=""
  read -r _cur < "$(gpu_freq_node 2>/dev/null)" 2>/dev/null
  # 当前上限比"硬件上限"还高 → 缓存肯定是以前某次限值，重建
  if [ -n "$_cur" ] && [ "$_cur" -gt "$_hw" ] 2>/dev/null; then return 1; fi
  # 不在当前频表里 → 频表变了
  _f=""
  read -r _f < "$(gpu_avail_node 2>/dev/null)" 2>/dev/null || return 0
  [ -n "$_f" ] || return 0
  set -- $_f
  for v in "$@"; do
    [ "$v" = "$_hw" ] && return 0
  done
  return 1
}

# GPU 上限被砍回硬件上限；温度高于 GPU_TEMP_MAX 时主动收手
CPULIST=$D/cpu.cdevs

# 缓存 cpu 类冷却设备路径（类型不会变，只算一次）
cpu_cdevs_build() {
  : > "$CPULIST" 2>/dev/null
  for d in /sys/class/thermal/cooling_device*; do
    t=""
    read -r t < "$d/type" 2>/dev/null || continue
    case "$t" in
      *cpufreq*|*cpu[0-9]*|*thermal-cluster*) echo "$d" >> "$CPULIST" 2>/dev/null ;;
    esac
  done
}

# CPU 解锁：顶满三簇上限 + 清掉调度器的 cpu 冷却槽（Scene 靠它锁频）
# 温度伪装：给 shell/skin/ntc 这类"给上层看"的温区写 emul_temp
# 作用：perf 服务 / HAL / 框架读到的都是设定值，不再因为真实温度降频
zone_spoof() {
  [ "$ZONE_SPOOF" = "1" ] || return 0
  _w=$((ZONE_SPOOF_T * 1000))
  for z in /sys/class/thermal/thermal_zone*; do
    _t=""
    read -r _t < "$z/type" 2>/dev/null || continue
    _hit=0
    for k in $ZONE_SPOOF_KEY; do
      case "$_t" in *"$k"*) _hit=1; break ;; esac
    done
    [ "$_hit" = "1" ] || continue
    _c=""
    read -r _c < "$z/emul_temp" 2>/dev/null
    [ "$_c" = "$_w" ] && continue
    echo "$_w" > "$z/emul_temp" 2>/dev/null
  done
  return 0
}

zone_spoof_restore() {
  for z in /sys/class/thermal/thermal_zone*; do
    _t=""
    read -r _t < "$z/type" 2>/dev/null || continue
    _hit=0
    for k in $ZONE_SPOOF_KEY; do
      case "$_t" in *"$k"*) _hit=1; break ;; esac
    done
    [ "$_hit" = "1" ] || continue
    _c=""
    read -r _c < "$z/emul_temp" 2>/dev/null
    case "$_c" in ''|0) continue ;; esac
    echo 0 > "$z/emul_temp" 2>/dev/null
  done
  return 0
}

# 电池温控伪装：给匹配的温区写 emul_temp（只骗上层读者，不碰充电 IC）
batt_spoof() {
  [ "$BATT_SPOOF" = "1" ] || return 0
  _w=$((BATT_TEMP * 1000))
  for z in /sys/class/thermal/thermal_zone*; do
    [ -d "$z" ] || continue
    [ -w "$z/emul_temp" ] || continue
    t=$(cat "$z/type" 2>/dev/null)
    case " $BATT_ZONES " in
      *" $t "*) echo "$_w" > "$z/emul_temp" 2>/dev/null ;;
    esac
  done
  # 不用 dumpsys battery set temp：它会让 BatteryService 进入调试覆盖模式，
  # 部分机型会因此停止播报电量变化（表现为"电量不动了"）。
  # emul_temp 只影响读 thermal_zone 的组件，系统 UI 仍显示真实电池温度，
  # 这是可以接受的取舍——温控链路读的就是 thermal_zone。
  return 0
}

# 还原：写 0 让驱动回到真实读数
batt_restore() {
  if [ -f "$D/batt.fake" ]; then
    dumpsys battery reset >/dev/null 2>&1
    rm -f "$D/batt.fake" 2>/dev/null
    log "batt: dumpsys battery reset"
  fi
  for z in /sys/class/thermal/thermal_zone*; do
    [ -d "$z" ] || continue
    [ -w "$z/emul_temp" ] || continue
    [ "$(cat "$z/emul_temp" 2>/dev/null)" = "0" ] && continue
    t=$(cat "$z/type" 2>/dev/null)
    case " $BATT_ZONES " in
      *" $t "*) echo 0 > "$z/emul_temp" 2>/dev/null ;;
    esac
  done
}

cpu_unlock() {
  [ "$CPU_UNLOCK" = "1" ] || return 0
  for p in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -d "$p" ] || continue
    h=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
    c=$(cat "$p/scaling_max_freq" 2>/dev/null)
    [ -n "$h" ] && [ -n "$c" ] || continue
    [ "$c" -ge "$h" ] 2>/dev/null && continue
    if echo "$h" > "$p/scaling_max_freq" 2>/dev/null; then
      rm -f "$D/cpu.ro" 2>/dev/null
      _n=$(cat "$D/cpu.fix" 2>/dev/null); [ -n "$_n" ] || _n=0
      _n=$((_n + 1)); echo "$_n" > "$D/cpu.fix" 2>/dev/null
      [ $((_n % 60)) -eq 1 ] && log "cpu: ${p##*/} max $c -> $h（累计已顶 ${_n} 次）"
    else
      [ -f "$D/cpu.ro" ] || { echo 1 > "$D/cpu.ro" 2>/dev/null; log "cpu: 写 ${p##*/}/scaling_max_freq 被拒，CPU 解锁无效（多半是 SELinux）"; }
    fi
  done
  [ -s "$CPULIST" ] || cpu_cdevs_build
  while read -r d; do
    [ -n "$d" ] || continue
    c=""
    read -r c < "$d/cur_state" 2>/dev/null || continue
    case "$c" in ''|0) ;; *)
      echo 0 > "$d/cur_state" 2>/dev/null
      ;;
    esac
  done < "$CPULIST"
}

gpu_guard() {
  [ "$GPU_LOCK" = "1" ] || return 0
  hw=$(cat "$GPUHW" 2>/dev/null)
  # 每 60 秒校验一次缓存是否还有效（频表可能因 OTA 变化）
  _now=$(date +%s)
  if [ -n "$hw" ] && [ $((_now - $(cat "$D/gpu.hwchk" 2>/dev/null || echo 0))) -ge 60 ] 2>/dev/null; then
    echo "$_now" > "$D/gpu.hwchk" 2>/dev/null
    if ! gpu_hw_ok "$hw"; then
      log "gpu: 缓存的硬件上限 $hw 已失效（频表变化或当前值更高），重建"
      hw=""
      rm -f "$GPUHW" 2>/dev/null
    fi
  fi
  if [ -z "$hw" ]; then
    # 缓存丢了就现采集一次（优先用静态频表，避免把当前的限值当成硬件上限）
    rm -f "$GPUHW" 2>/dev/null
    gpu_hwmax_save
    hw=$(cat "$GPUHW" 2>/dev/null)
    [ -n "$hw" ] && log "gpu: 重新记录硬件上限 $hw"
  fi
  [ -n "$hw" ] || return 0
  cur=$(cat "$(gpu_freq_node 2>/dev/null)" 2>/dev/null)
  [ -n "$cur" ] || return 0
  [ "$cur" -ge "$hw" ] 2>/dev/null && return 0
  t=$(soc_temp)
  if [ "$GPU_TEMP_MAX" -ne 0 ] 2>/dev/null && [ "$t" -ge "$GPU_TEMP_MAX" ] 2>/dev/null; then
    [ "$(cat "$D/gpu.hold" 2>/dev/null)" = "1" ] || {
      echo 1 > "$D/gpu.hold" 2>/dev/null
      log "gpu: 温度 ${t}C ≥ ${GPU_TEMP_MAX}C，停止顶上限（当前 $cur / $hw）"
    }
    return 0
  fi
  echo 0 > "$D/gpu.hold" 2>/dev/null
  if echo "$hw" > "$(gpu_freq_node 2>/dev/null)" 2>"$D/gpu.err"; then
    rm -f "$D/gpu.ro" 2>/dev/null
    log "gpu: max_freq $cur -> $hw (soc ${t}C)"
  else
    _e=$(cat "$D/gpu.err" 2>/dev/null | tr -d '\n')
    [ -f "$D/gpu.ro" ] || { echo 1 > "$D/gpu.ro" 2>/dev/null; log "gpu: 写 max_freq 被拒（${_e:-无输出}），GPU_LOCK 失效"; }
  fi
}

# 框架温控等级：读一次存文件（供 WebUI 廉价读取），非 0 时覆盖为 0
tstat_check() {
  _o=$(dumpsys thermalservice 2>/dev/null)
  _s=$(printf '%s' "$_o" | sed -n 's/.*Thermal Status: \([0-9]\{1,2\}\).*/\1/p' | head -1)
  if [ -n "$_s" ]; then
    echo "$_s" > "$TSFILE" 2>/dev/null
  else
    # 解析失败就沿用上次的值，别把界面刷成 "-"
    _s=$(cat "$TSFILE" 2>/dev/null)
  fi
  [ "$TSTAT_FORCE" = "1" ] || return 0
  [ -f "$D/tstat.unsupported" ] && return 0
  [ -n "$_s" ] || return 0
  [ "$_s" = "0" ] && return 0
  _r=$(cmd thermalservice override-status 0 2>&1)
  case "$_r" in
    *Unknown*|*unknown*|*rror*|*xception*|*not\ found*)
      echo "$_r" > "$D/tstat.unsupported" 2>/dev/null
      log "tstat: override 不可用（$_r），已放弃"
      ;;
    *)
      log "tstat: 等级 $_s -> 已覆盖为 0"
      ;;
  esac
}

pct() {
  _m=""; _h=""
  read -r _m < "/sys/devices/system/cpu/cpufreq/policy$1/scaling_max_freq" 2>/dev/null || _m=""
  read -r _h < "/sys/devices/system/cpu/cpufreq/policy$1/cpuinfo_max_freq" 2>/dev/null || _h=""
  if [ -n "$_m" ] && [ -n "$_h" ] && [ "$_h" -gt 0 ] 2>/dev/null; then
    echo $((_m * 100 / _h))
  else
    echo "—"
  fi
}

cmd_diag() {
  load_cfg      # 先载入：SOC/GPU 探测、SVC_STOP 等都依赖它
  zone_stat
  cdev_stat
  gpu_detect >/dev/null 2>&1
  _p=""
  [ -n "$GPUPWR" ] && _p=$(cat "$GPUPWR" 2>/dev/null)
  [ -n "$_p" ] || _p="?"
  if pid_alive "$PIDF"; then _w=running; else _w=dead; fi
  _hb=$(hb_age)
  case "$_hb" in ''|*[!0-9]*) _hbs="hb=$_hb" ;; *) _hbs="hb=${_hb}s" ;; esac
  _ts=$(cat "$TSFILE" 2>/dev/null); [ -n "$_ts" ] || _ts="-"
  _gm=$(gpu_cur 2>/dev/null); [ -n "$_gm" ] || _gm="-"
  _gh=$(cat "$GPUHW" 2>/dev/null); [ -n "$_gh" ] || _gh="-"
  gpu_detect >/dev/null 2>&1
  printf 'gpu_mode=%s dir=%s ged=%s updound=%s opp_max=%s\n' \
    "${GPUMODE:-?}" "${GPUDIR:-无}" "$([ -f "$GEDUP" ] && echo 有 || echo 无)" "$(cat "$GEDUP" 2>/dev/null | tr -d '\n' || echo -)" "$(gpu_opp_max 2>/dev/null || echo -)"
  printf 'zones_bad=%s tstat=%s gpu=%s/%s cdev_up=%s cdev_sched=%s pwr=%s(pwrf=%s) cpu=%s/%s/%s%% soc=%sC watch=%s %s\n' \
    "${bad:-?}" "$_ts" "$_gm" "$_gh" "$cdev_ours" "$cdev_skip" "$_p" "$PWR_FORCE" "$(pct 0)" "$(pct 4)" "$(pct 7)" "$(soc_temp)" "$_w" "$_hbs"
}

cmd_status() {
  load_cfg
  zone_stat
  cool_stat
  soc_detect
  echo "ver: $VER"
  echo "sig: $SIG / NVTECH"
  case "$SOC" in
    qc) echo "平台: 高通 · 方案: 停引擎 + 温区压制 + 冷却清零" ;;
    mtk) echo "平台: 联发科 · 方案: 温度伪装 + 温区压制（不强停服务）" ;;
    *) echo "平台: 未知" ;;
  esac
  echo "model: $(getprop ro.product.model)"
  echo "kernel: $(cut -d' ' -f3 /proc/version)"
  echo "-- 温控 --"
  for _s in $(svc_list); do echo "  $_s: $(svc_state $_s)"; done
  echo "  温区: ok=$ok bad=$bad"
  echo "  冷却节点: $cool"
  if pid_alive "$PIDF"; then
    echo "  守护: 运行中 (间隔 $(loop_int)s, 心跳 $(hb_age)s 前)"
    if pid_alive "$GPIDF"; then echo "  看门狗: 运行中"; else echo "  看门狗: 未运行"; fi
  _cp=$(cat "$D/cpu.pct" 2>/dev/null)
  echo "  模块自身 CPU: ${_cp:-统计中…}%"
  else
    echo "  守护: 未运行"
  fi
  echo "  SoC: $(soc_temp)℃"
  _ts=$(cat "$TSFILE" 2>/dev/null); [ -n "$_ts" ] || _ts="-"
  echo "  框架温控等级: $_ts  (TSTAT_FORCE=$TSTAT_FORCE, 间隔 ${TSTAT_INT}s)"
  _gm=$(gpu_cur 2>/dev/null)
  _gh=$(cat "$GPUHW" 2>/dev/null)
  if [ "$GPU_TEMP_MAX" -eq 0 ] 2>/dev/null; then _tl="不限"; else _tl="${GPU_TEMP_MAX}C"; fi
  echo "  GPU 上限: ${_gm:-?} / ${_gh:-?}  (模式 ${GPUMODE:-?}, 锁定 ${GPU_LOCK})"
  echo "  CPU 解锁: $([ "$CPU_UNLOCK" = "1" ] && echo 开 || echo 关) (CPU_UNLOCK=$CPU_UNLOCK)"
  echo "-- 循环 --"
  cmd_aging status
}

json_str() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

cmd_json() {
  load_cfg      # 必须先载入配置：SVC_STOP/GPU_LOCK 等判定都依赖它
  zone_stat
  cool_stat
  model=$(json_str "$(getprop ro.product.model)")
  kver=$(json_str "$(cut -d' ' -f3 /proc/version)")
  # te 只看基础服务：额外服务压不住是"你想多压的那个没压住"，不该算进温控是否生效
  te=stopped
  for _s in $(svc_list); do
    svc_skip "$_s" && continue
    case "$(svc_state $_s)" in running|restarting|stopping) te=$_s ;; esac
  done
  cpuss=$(soc_temp)
  sup=0
  [ -d /sys/class/thermal ] && sup=1
  if pid_alive "$PIDF"; then w=1; else w=0; fi
  if pid_alive "$GPIDF"; then gw=1; else gw=0; fi
  # 复活统计：最后一次成功 stop 距今多久、累计压制次数
  _ls=$(cat "$LASTSTOP" 2>/dev/null)
  _now=$(date +%s)
  if [ -n "$_ls" ] && [ "$_now" -ge "$_ls" ] 2>/dev/null; then _lsa=$((_now - _ls)); else _lsa=99999; fi
  _rc=$(cat "$RC" 2>/dev/null); [ -n "$_rc" ] || _rc=0
  revived=0
  # 不停服务模式（SVC_STOP=0，MTK 默认）：服务在跑是预期状态，不参与判定
  [ "$SVC_STOP" = "0" ] && te=stopped
  # 只要「温区全 user_space + 守护在跑」就算生效；服务在 30 秒内被成功压制过，
  # 说明此刻的 running 只是采样撞上了复活瞬间，不当成失效
  if [ "$w" = "1" ] && [ "$bad" = "0" ]; then
    if [ "$te" = "stopped" ]; then
      act=1
    elif [ "$_lsa" -le 30 ] 2>/dev/null; then
      act=1
      revived=1
    else
      act=0
    fi
  else
    act=0
  fi
  hbl=$(tail -n 1 "$HB" 2>/dev/null)

  # 监测指标
  cdev_stat
  gpu_detect >/dev/null 2>&1
  _p=""
  [ -n "$GPUPWR" ] && _p=$(cat "$GPUPWR" 2>/dev/null)
  [ -n "$_p" ] || _p="?"
  _hba=$(hb_age)

  if aging_has; then as=1; else as=0; fi
  if pid_alive "$AC"; then ar=1; else ar=0; fi
  if [ -f "$AGCONF" ]; then ao=1; else ao=0; fi
  acn=$(sed -n 's/^AGING_CYCLES=//p' "$AGCONF" 2>/dev/null)
  [ -n "$acn" ] || acn=0
  ag_orig=$(sed -n 's/^ORIG=//p' "$AGBK" 2>/dev/null)

  psvc=$(cat "$PSVC_PSTATE" 2>/dev/null)
  [ "$psvc" = "on" ] || psvc=off
  psvc_n=0
  psvc_arr=""
  for s in $PSVC_LIST; do
    case "$(getprop "init.svc.$s" 2>/dev/null)" in stopped|'') psvc_n=$((psvc_n+1)) ;; esac
    st=$(getprop "init.svc.$s" 2>/dev/null)
    [ -n "$st" ] || st="stopped"
    [ -n "$psvc_arr" ] && psvc_arr="$psvc_arr,"
    psvc_arr="${psvc_arr}{\"n\":\"$(json_str "$s")\",\"s\":\"$(json_str "$st")\"}"
  done
  psvc_pa=""
  for kv in $PSVC_LIST; do :; done
  for kv in $(printf '%s\n' "$PSVC_PROP"); do
    k=${kv%%=*}; t=${kv#*=}
    cval=$(getprop "$k" 2>/dev/null)
    [ -n "$cval" ] || cval="?"
    [ -n "$psvc_pa" ] && psvc_pa="$psvc_pa,"
    psvc_pa="${psvc_pa}{\"k\":\"$(json_str "$k")\",\"cur\":\"$(json_str "$cval")\",\"target\":\"$(json_str "$t")\"}"
  done
  printf '{"ver":"%s","model":"%s","kver":"%s","supported":%d,"active":%d,"te":"%s","ok":%d,"bad":%d,"cool":%d,"zones":%d,"cpuss":%d,"watch":%d,"guard":%d,"revived":%d,"respawn":%s,"lsa":"%s","hb":"%s","cdev_up":%d,"cdev_sched":%d,"ts":"%s","gpu":"%s","gpuhw":"%s","gpulock":%d,"cpulock":%d,"battspoof":%d,"zonespoof":%d,"perfstop":%d,"svcstop":%d,"plat":"%s","pwr":"%s","pwrf":"%s","c0":"%s","c4":"%s","c7":"%s","soc":%d,"hba":"%s","ag_sup":%d,"ag_run":%d,"ag_on":%d,"ag_cycles":%s,"ag_orig":"%s","psvc":"%s","perflimit":%d,"psvc_n":%d,"perf_svcs":[%s],"perf_props":[%s]}
' \
    "$VER" "$model" "$kver" "$sup" "$act" "$te" "$ok" "$bad" "$cool" "$((ok + bad))" "$cpuss" "$w" "$gw" "$revived" "$_rc" "$_lsa" "$(json_str "$hbl")" \
    "$cdev_ours" "$cdev_skip" "$(cat "$TSFILE" 2>/dev/null | tr -d '\n')" "$(gpu_cur 2>/dev/null || echo ?)" "$(cat "$GPUHW" 2>/dev/null | tr -d '\n')" "$GPU_LOCK" "$CPU_UNLOCK" "$BATT_SPOOF" "$ZONE_SPOOF" "$PERF_STOP" "$SVC_STOP" "${SOC:-unknown}" "$_p" "$PWR_FORCE" "$(pct 0)" "$(pct 4)" "$(pct 7)" "$cpuss" "$_hba" \
    "$as" "$ar" "$ao" "$acn" "$(json_str "$ag_orig")" "$psvc" "$([ "$psvc" = "on" ] && echo 1 || echo 0)" "$psvc_n" "$psvc_arr" "$psvc_pa"
}

# ---------- 分发 ----------
perfsvc_save() {
  [ -f "$PSVC_ORIG" ] && return 0
  mkdir -p "$D" 2>/dev/null
  : > "$PSVC_ORIG"
  for s in $PSVC_LIST; do
    st=$(getprop "init.svc.$s" 2>/dev/null)
    [ -n "$st" ] && printf 'SVC|%s|%s\n' "$s" "$st" >> "$PSVC_ORIG"
  done
  for line in $PSVC_PROP; do
    k="${line%%=*}"
    v=$(getprop "$k" 2>/dev/null)
    [ -n "$v" ] && printf 'PROP|%s|%s\n' "$k" "$v" >> "$PSVC_ORIG"
  done
  log "perfsvc: 原值已保存 $(wc -l < "$PSVC_ORIG" 2>/dev/null) 项"
}

perfsvc_apply() {
  perfsvc_save
  n=0
  for s in $PSVC_LIST; do
    case "$(getprop "init.svc.$s" 2>/dev/null)" in
      running|restarting) stop "$s" 2>/dev/null && n=$((n+1)) ;;
    esac
  done
  sleep 1
  for s in $PSVC_LIST; do
    case "$(getprop "init.svc.$s" 2>/dev/null)" in
      running|restarting) stop "$s" 2>/dev/null ;;
    esac
  done
  m=0
  for line in $PSVC_PROP; do
    k="${line%%=*}"
    v="${line#*=}"
    [ "$(getprop "$k" 2>/dev/null)" = "$v" ] && continue
    setprop "$k" "$v" 2>/dev/null && m=$((m+1))
  done
  echo "on" > "$PSVC_PSTATE" 2>/dev/null
  log "perfsvc: 停服务 $n 个，改属性 $m 项"
  echo "已关闭性能限制：停服务 $n 个，改属性 $m 项"
}

perfsvc_restore() {
  [ -f "$PSVC_ORIG" ] || { echo "没有备份，无需还原"; rm -f "$PSVC_PSTATE" 2>/dev/null; return 0; }
  nok=0
  while IFS='|' read -r kind key val; do
    case "$kind" in
      SVC)
        case "$val" in
          running|restarting)
            ok=0
            for try in 1 2 3; do
              start "$key" 2>/dev/null
              sleep 0.25
              now=$(getprop "init.svc.$key" 2>/dev/null)
              case "$now" in running|restarting) ok=1; break ;; esac
              sleep 0.2
            done
            if [ "$ok" = 1 ]; then nok=$((nok+1)); else echo "  ! $key 启动失败（当前 $now）"; fi
            ;;
        esac ;;
      PROP)
        setprop "$key" "$val" 2>/dev/null
        nok=$((nok+1)) ;;
    esac
  done < "$PSVC_ORIG"
  echo "  已恢复 $nok 项"
  rm -f "$PSVC_ORIG" "$PSVC_PSTATE" 2>/dev/null
  log "perfsvc: 已还原"
  echo "已恢复性能限制"
}

perfsvc_status() {
  echo "--- 性能服务 ---"
  for s in $PSVC_LIST; do
    st=$(getprop "init.svc.$s" 2>/dev/null)
    case "$st" in stopped|'') mark="✓" ;; *) mark="✗" ;; esac
    printf '  %s %-30s %s\n' "$mark" "$s" "${st:-不存在}"
  done
  echo ""
  echo "--- 性能属性 ---"
  for line in $PSVC_PROP; do
    k="${line%%=*}"
    v="${line#*=}"
    cur=$(getprop "$k" 2>/dev/null)
    if [ "$cur" = "$v" ]; then mark="✓"; else mark="✗"; fi
    printf '  %s %-30s %s (目标 %s)\n' "$mark" "$k" "${cur:-空}" "$v"
  done
  echo ""
  if [ "$(cat "$PSVC_PSTATE" 2>/dev/null)" = "on" ]; then
    echo "  状态：已开启"
  else
    echo "  状态：未开启"
  fi
}

perfsvc_watch() {
  while :; do
    [ "$(cat "$PSVC_PSTATE" 2>/dev/null)" = "on" ] || break
    for s in $PSVC_LIST; do
      case "$(getprop "init.svc.$s" 2>/dev/null)" in
        running) stop "$s" 2>/dev/null; log "perfsvc watch: restop $s" ;;
      esac
    done
    for line in $PSVC_PROP; do
      k="${line%%=*}"
      v="${line#*=}"
      [ "$(getprop "$k" 2>/dev/null)" = "$v" ] && continue
      setprop "$k" "$v" 2>/dev/null
    done
    for i in 1 2 3 4 5 6; do
      [ "$(cat "$PSVC_PSTATE" 2>/dev/null)" = "on" ] || break 2
      sleep 5
    done
  done
  rm -f "$PSVC_PIDF" 2>/dev/null
}

cmd_perfsvc() {
  case "$1" in
    on)  perfsvc_apply; perfsvc_watch >/dev/null 2>&1 & ;;
    off) echo "off" > "$PSVC_PSTATE" 2>/dev/null
         _p=$(cat "$PSVC_PIDF" 2>/dev/null)
         [ -n "$_p" ] && kill "$_p" 2>/dev/null
         sleep 0.5
         rm -f "$PSVC_PIDF" "$PSVC_PSTATE"
         perfsvc_restore ;;
    *)   perfsvc_status ;;
  esac
}

case "$1" in
  on) cmd_on ;;
  off) cmd_off ;;
  apply) cmd_apply ;;
  restore) cmd_restore ;;
  status|check) cmd_status ;;
  diag) cmd_diag ;;
  json) cmd_json ;;
  watch) cmd_watch ;;
  guard) cmd_guard ;;
  _guard) _guard ;;
  stopwatch) cmd_stopwatch ;;
  charge) shift; cmd_charge ;;
  setcpu) shift; cmd_setcpu "$@" ;;
  setbatt) shift; cmd_setbatt "$@" ;;
  setgpu) shift; cmd_setgpu "$@" ;;
  setzone) shift; cmd_setzone "$@" ;;
  setperf) shift; cmd_setperf "$@" ;;
  perf) shift; cmd_perfsvc "$@" ;;
  aging) shift; cmd_aging "$@" ;;
  _loop) _loop ;;
  _cpu_loop) _cpu_loop ;;
  _aging_loop) _aging_loop ;;
  *) echo "用法: vtk.sh {on|off|apply|restore|status|diag|json|watch|guard|stopwatch|setcpu on|off|setgpu on|off|setzone on|off|setperf on|off|setbatt on|off|charge on|off|set|status|aging on|off|set|status}" ;;
esac

# ============================================================
# 性能服务管理（并入自 Vivo_PerfOff）
#   perfsvc on|off|status
# 停 vendor.perfservice / vivoperfservice / vperf-hal / poweropt-service
# 改 persist.vivo.limitcpu -> 0、persist.vivo.qos.support -> false
# 原值记录在 $D/perfsvc.orig，off 时还原
# ============================================================
