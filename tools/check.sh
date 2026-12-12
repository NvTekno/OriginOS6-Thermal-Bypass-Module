#!/system/bin/sh
# 温控压制 · Phosphor · 体检脚本
# 用法： su -c "sh /data/adb/modules/vivo_thermal_bypass/tools/check.sh"
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd)
VTK=$MODDIR/vtk.sh

echo "===== 1. 温控服务 ====="
for s in thermal-engine thermal-engine-v2 thermal_core thermald android.thermal-hal \
         vivo-vperf-hal-1-0 vendor.vivoperfservice perfservice vendor.perfservice; do
  printf '  %-26s %s\n' "$s" "$(getprop init.svc.$s)"
done

echo "===== 2. 温区（index type 温度 策略）====="
for z in /sys/class/thermal/thermal_zone*; do
  [ -d "$z" ] || continue
  printf '  %-4s %-22s %5sC  %s\n' "${z##*/}" "$(cat $z/type 2>/dev/null)" \
    "$(( $(cat $z/temp 2>/dev/null || echo 0) / 1000 ))" "$(cat $z/policy 2>/dev/null)"
done

echo "===== 3. 冷却设备（非 0 = 正被某方使用）====="
for d in /sys/class/thermal/cooling_device*; do
  [ -d "$d" ] || continue
  printf '  %-4s %-26s cur=%-4s max=%s\n' "${d##*/}" "$(cat $d/type 2>/dev/null)" \
    "$(cat $d/cur_state 2>/dev/null)" "$(cat $d/max_state 2>/dev/null)"
done

echo "===== 4. GPU ====="
echo "  thermal_pwrlevel = $(cat /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null)"

echo "===== 5. CPU 频率（max 应等于 hw）====="
for p in /sys/devices/system/cpu/cpufreq/policy*; do
  [ -d "$p" ] || continue
  printf '  %-8s max=%-8s hw=%-8s cur=%s\n' "${p##*/}" \
    "$(cat $p/scaling_max_freq 2>/dev/null)" "$(cat $p/cpuinfo_max_freq 2>/dev/null)" \
    "$(cat $p/scaling_cur_freq 2>/dev/null)"
done

echo "===== 6. 电池 / 充电 ====="
echo "  temp=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)  cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)  cycle=$(cat /sys/class/power_supply/battery/cycle_count 2>/dev/null)"
if [ -w /sys/class/vfcs_class/fchg_fcc_ma ]; then echo "  vfcs 可写: yes"; else echo "  vfcs 可写: no（充电策略不可用）"; fi

echo "===== 7. 模块清单 ====="
for m in /data/adb/modules/*/; do
  [ -d "$m" ] || continue
  if [ -f "$m/disable" ]; then d=" [已停用]"; else d=""; fi
  printf '  %-46s%s\n' "${m#/data/adb/modules/}" "$d"
done

echo "===== 8. vtk 状态 ====="
sh "$VTK" status 2>/dev/null | head -22

echo "===== 9. 一句话诊断 ====="
sh "$VTK" diag 2>/dev/null
