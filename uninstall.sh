#!/system/bin/sh
# ============================================================
# 完全卸载脚本（自包含）
# ============================================================
MODDIR=${0%/*}
D=/data/local/tmp/vtk
LOG=$D/uninstall.log
mkdir -p "$D" 2>/dev/null
exec >> "$LOG" 2>&1
echo "[$(date '+%m-%d %H:%M:%S')] uninstall start"

# 1) 按 pid 文件停守护
for f in watch.pid charge.pid aging.pid; do
  [ -f "$D/$f" ] || continue
  p=$(cat "$D/$f" 2>/dev/null)
  [ -n "$p" ] && kill -9 "$p" 2>/dev/null
done

# 2) 兜底：杀掉所有残留 vtk.sh（排除 grep 自己）
pids=$(ps -A 2>/dev/null | grep "vtk\.sh" | grep -v grep | awk '{print $2}')
for pid in $pids; do
  [ "$pid" = "$$" ] && continue
  kill -9 "$pid" 2>/dev/null
done
sleep 1

# 3) 还原温区 policy：优先用备份，没有备份就统一回 step_wise
if [ -f "$D/zones.bak" ]; then
  while read -r z p; do
    [ -n "$p" ] || continue
    f=/sys/class/thermal/$z/policy
    [ -f "$f" ] && echo "$p" > "$f" 2>/dev/null
    f=/sys/class/thermal/$z/mode
    [ -f "$f" ] && echo enabled > "$f" 2>/dev/null
  done < "$D/zones.bak"
else
  for z in /sys/class/thermal/thermal_zone*; do
    [ -d "$z" ] || continue
    echo step_wise > "$z/policy" 2>/dev/null
    echo enabled > "$z/mode" 2>/dev/null
  done
fi

# 4) 拉起服务
for s in thermal-engine android.thermal-hal vendor.perfservice vendor.vivoperfservice vivo-vperf-hal-1-0; do
  start "$s" 2>/dev/null
done

# 5) 充电交还系统
for f in /sys/class/vfcs_class/fchg_disable /sys/class/cms_class/disable_charge; do
  [ -w "$f" ] && echo 0 > "$f" 2>/dev/null
done
[ -w /sys/class/vfcs_class/fchg_fcc_ma ] && echo 0 > /sys/class/vfcs_class/fchg_fcc_ma 2>/dev/null

# 6) 还原循环计数（兼容新旧两种备份格式）
if [ -f "$D/aging_backup.conf" ]; then
  NODE=""
  ORIG=""
  B_CYCLE_COUNT=""
  . "$D/aging_backup.conf" 2>/dev/null
  if [ -n "$ORIG" ]; then
    [ -n "$NODE" ] && echo "$ORIG" > "$NODE" 2>/dev/null
    echo "$ORIG" > /sys/class/power_supply/battery/cycle_count 2>/dev/null
  elif [ -n "$B_CYCLE_COUNT" ]; then
    echo "$B_CYCLE_COUNT" > /sys/class/power_supply/battery/cycle_count 2>/dev/null
    echo "$B_CYCLE_COUNT" > /sys/class/cms_class/battery_health_cyclecount 2>/dev/null
  fi
fi

# 6.5) 恢复性能服务与温度墙
if [ -f "$MODDIR/vtk.sh" ]; then
  sh "$MODDIR/vtk.sh" perf off >/dev/null 2>&1
fi
if [ -f "$MODDIR/wall.sh" ]; then
  sh "$MODDIR/wall.sh" --exec 3 >/dev/null 2>&1
fi

# 7) 清运行痕迹
rm -rf "$D"
echo "[$(date '+%m-%d %H:%M:%S')] uninstall done"
