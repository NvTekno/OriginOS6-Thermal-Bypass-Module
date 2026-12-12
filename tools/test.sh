#!/system/bin/sh
# 温控压制 · Phosphor · 负载实测（抓"有没有东西偷偷把温控拉回来"）
#
#   su -c "sh /data/adb/modules/vivo_thermal_bypass/tools/test.sh"        # 基线
#   su -c "sh /data/adb/modules/vivo_thermal_bypass/tools/test.sh hal"    # 对照组：临时停 android.thermal-hal，结束后自动恢复
#
# 每秒采样 30 秒：脱离 user_space 的温区数 / 被拉起的冷却节点数 / GPU pwrlevel / CPU max占比 / 峰值温度

PHASE=${1:-base}
GZ=/sys/class/kgsl/kgsl-3d0/thermal_pwrlevel
HAL=android.thermal-hal

if [ "$PHASE" = "hal" ]; then
  echo "== 对照组：临时停止 $HAL =="
  stop $HAL 2>/dev/null
  sleep 3
  echo "   $HAL = $(getprop init.svc.$HAL)"
fi

# --- 先看看这个 shell 能跑在哪些核上 ---
AFF=$(grep Cpus_allowed_list /proc/self/status 2>/dev/null | awk '{print $2}')
CGRP=$(grep cpuset /proc/self/cgroup 2>/dev/null | cut -d: -f3)
echo "== 进程亲和性: ${AFF:-未知}  (cpuset: ${CGRP:-未知}) =="
case "$AFF" in
  *0-7*|*0-6*|*"0-4"*) : ;;
esac
if [ -n "$AFF" ] && [ "$AFF" != "0-7" ]; then
  echo "   ⚠ 当前 shell 只能跑在 $AFF 上，下面的满载压不到被排除的核心，"
  echo "     cpu 列的百分比会偏低于真实游戏场景。要看真实情况请在游戏里跑 lockchk.sh。"
fi

echo "== 采样 30 秒（含 8 线程满载）=="
echo "  time      zones_bad  cdev_up  pwr  cpu0%  cpu4%  cpu7%  soc"

pids=""
i=0
while [ $i -lt 8 ]; do
  dd if=/dev/zero of=/dev/null bs=1M 2>/dev/null &
  pids="$pids $!"
  i=$((i + 1))
done

pct() {
  m=$(cat /sys/devices/system/cpu/cpufreq/policy$1/scaling_max_freq 2>/dev/null)
  h=$(cat /sys/devices/system/cpu/cpufreq/policy$1/cpuinfo_max_freq 2>/dev/null)
  if [ -n "$m" ] && [ -n "$h" ] && [ "$h" -gt 0 ] 2>/dev/null; then
    echo $((m * 100 / h))
  else
    echo "?"
  fi
}

sampling() {
  bad=0
  for z in /sys/class/thermal/thermal_zone*; do
    [ -f "$z/policy" ] || continue
    [ "$(cat $z/policy 2>/dev/null)" = "user_space" ] || bad=$((bad + 1))
  done
  up=0
  for d in /sys/class/thermal/cooling_device*; do
    [ -d "$d" ] || continue
    c=$(cat "$d/cur_state" 2>/dev/null)
    case "$c" in ''|0) ;; *) up=$((up + 1)) ;; esac
  done
  p=$(cat "$GZ" 2>/dev/null); [ -n "$p" ] || p="?"
  soc=0
  for z in /sys/class/thermal/thermal_zone*; do
    t=$(cat "$z/temp" 2>/dev/null)
    case "$t" in ''|*[!0-9-]*) continue ;; esac
    [ "$t" -gt "$soc" ] && soc=$t
  done
  printf '  %s %10s  %7s  %3s  %5s  %5s  %5s  %s\n' \
    "$(date +%T)" "$bad" "$up" "$p" "$(pct 0)" "$(pct 4)" "$(pct 7)" "$((soc / 1000))"
}

i=0
while [ $i -lt 30 ]; do
  sampling
  i=$((i + 1))
  sleep 1
done

for p in $pids; do kill $p 2>/dev/null; done
sleep 2
echo "-- 卸载后 --"
sampling

echo "== 判读 =="
echo "  cdev_up / zones_bad 在负载期间变成非 0 → 有进程把温控拉起来了"
echo "  cpu 列（max/hw）长期低于 90 且 cur 等于 max → 是被人为限频（Scene/调度），不是温控"
echo "  pwr 满载时仍 > 0 → GPU 还在被降档"

if [ "$PHASE" = "hal" ]; then
  echo "== 恢复 $HAL =="
  start $HAL 2>/dev/null
  sleep 2
  echo "   $HAL = $(getprop init.svc.$HAL)"
fi
echo "== 完 =="
