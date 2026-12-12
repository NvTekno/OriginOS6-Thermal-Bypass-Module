#!/system/bin/sh
# 内核温度墙调整
#   su -c "sh wall.sh status|apply <1|2>|restore|list"

MODDIR=${0%/*}
D=/data/local/tmp/vtk/wall
mkdir -p "$D" 2>/dev/null
INIT=$D/init.conf
MODE=$D/mode
SIG=nvtech

TZ=/sys/class/thermal

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$D/wall.log" 2>/dev/null; }

inject_policy() {
  # 取目标节点的真实类型
  ty=""
  for c in /sys/class/thermal /sys/class/thermal/thermal_zone0; do
    v=$(ls -Zd "$c" 2>/dev/null | awk '{print $1}')
    [ -n "$v" ] && { ty="$v"; break; }
  done
  if [ -z "$ty" ]; then
    echo "无法读取 thermal 节点的 SELinux 类型"
    return 1
  fi
  echo "目标类型: $ty"
  dom=$(cat /proc/self/attr/current 2>/dev/null | sed 's/:.*//; s/^u:r://')
  echo "进程域: ${dom:-未知}"

  rule="allow ${dom:-su} ${ty} file write;"
  echo "  $rule"

  # 依次尝试可用的注入工具
  for tool in /data/adb/ksu/bin/ksud /data/adb/ksud/bin/ksud /data/adb/magisk/magiskpolicy /data/adb/ap/bin/apd; do
    [ -x "$tool" ] || continue
    case "$tool" in
      *magiskpolicy) "$tool" --live "$rule" 2>/dev/null && { echo "已注入（magiskpolicy）"; return 0; } ;;
      *) "$tool" policy patch "$rule" 2>/dev/null && { echo "已注入（$tool）"; return 0; } ;;
    esac
  done
  echo "没找到可用的策略注入工具，请手动执行："
  echo "  su -c \"echo '$rule' >> /data/adb/modules/kernel_wall/sepolicy.rule\""
  return 1
}

# 判断是否为"温度类" trip：值必须是 >=1000 的千分之一摄氏度
is_temp_trip() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -ge 1000 ] || return 1
  [ "$1" -lt 1000000 ] || return 1
  return 0
}

# 采集全部可用的温度 trip，格式：zone_file trip_file cur_val type
# 全部用 shell 内建 read，避免 213x3 次 fork
list_trips() {
  for z in $TZ/thermal_zone*; do
    [ -d "$z" ] || continue
    ty=""
    read -r ty < "$z/type" 2>/dev/null
    for t in "$z"/trip_point_*_temp; do
      [ -f "$t" ] || continue
      v=""
      read -r v < "$t" 2>/dev/null
      is_temp_trip "$v" || continue
      # 只处理 CPU/GPU/SoC 等真正的发热温区，跳过电池/充电/外壳等
      case "$ty" in
        *cpu*|*cpuss*|*gpu*|*soc*|*cluster*|*apc*|*dsu*|*mali*|*kgsl*) ;;
        *) continue ;;
      esac
      [ -w "$t" ] || continue
      grep -qxF "$t" "$D/badlist" 2>/dev/null && continue
      tt=""
      read -r tt < "${t%_temp}_type" 2>/dev/null
      echo "$z|$t|$v|$tt|$ty"
    done
  done
}

# 首次运行：把原始值存下来
save_init() {
  [ -f "$INIT" ] && return 0
  list_trips > "$INIT"
  log "init saved: $(wc -l < "$INIT") trips"
}

count_trips() { list_trips | wc -l; }

show_status() {
  echo "ver: 1.0"
  echo "sig: $SIG"
  echo
  echo "--- 当前档位 ---"
  m=""
  { read -r m < "$MODE"; } 2>/dev/null
  case "$m" in
    1) echo "  档位1 温和（passive 110/120，critical 保留）" ;;
    2) echo "  档位2 激进（passive 150/hot 180，critical 保留）" ;;
    *) echo "  默认（未修改）" ;;
  esac
  echo
  # 一次遍历完成：总数 + 分类统计
  crit=0; hot=0; pas=0; off=0; tot=0
  for z in $TZ/thermal_zone*; do
    [ -d "$z" ] || continue
    for t in "$z"/trip_point_*_temp; do
      [ -f "$t" ] || continue
      v=""
      read -r v < "$t" 2>/dev/null
      is_temp_trip "$v" || continue
      tot=$((tot + 1))
      case "$v" in
        125000|145000) crit=$((crit + 1)) ;;
        110000|115000|120000|180000) hot=$((hot + 1)) ;;
        95000|100000|105000|150000)  pas=$((pas + 1)) ;;
        999000) off=$((off + 1)) ;;
      esac
    done
  done
  echo "--- 温度墙分布 ---"
  echo "  critical(关机): $crit 个"
  echo "  hot: $hot 个"
  echo "  passive: $pas 个"
  echo "  已关闭: $off 个"
  echo "  trip 总数: $tot"
  echo
  echo "--- 内核策略 ---"
  zc=0; nact=0
  for z in $TZ/thermal_zone*; do
    [ -d "$z" ] || continue
    zc=$((zc + 1))
    p=""
    read -r p < "$z/policy" 2>/dev/null
    [ -n "$p" ] && [ "$p" != "user_space" ] && nact=$((nact + 1))
  done
  echo "  温区总数: $zc"
  echo "  非 user_space: $nact"
  echo
  echo "--- 守护 ---"
  wp=""
  { read -r wp < "$D/watch.pid"; } 2>/dev/null
  if [ -n "$wp" ] && kill -0 "$wp" 2>/dev/null; then
    echo "  运行中 pid=$wp"
  else
    echo "  未运行"
  fi
}

# 应用档位：先备份，再改写
apply_level() {
  lv="$1"
  save_init
  ok=0; fail=0
  TMP=$D/apply.tmp
  list_trips > "$TMP" 2>/dev/null

  while IFS='|' read -r z t v tt ty; do
    nv=""
    case "$lv:$tt" in
      1:passive) [ "$v" != 105000 ] && nv=105000 ;;
      1:hot)     [ "$v" != 120000 ] && nv=120000 ;;
      2:passive) [ "$v" != 150000 ] && nv=150000 ;;
      2:hot)     [ "$v" != 180000 ] && nv=180000 ;;
    esac
    [ -n "$nv" ] || continue
    if { echo "$nv" > "$t"; } 2>/dev/null; then
      ok=$((ok + 1))
    else
      fail=$((fail + 1))
      echo "$t" >> "$D/badlist"
    fi
  done < "$TMP"
  rm -f "$TMP" 2>/dev/null

  echo "$lv" > "$MODE"
  case "$lv" in
    1) echo "  结果：成功 $ok 个，跳过 $fail 个"; echo "  温和：passive→105℃ hot→120℃ critical 不动" ;;
    2) echo "  结果：成功 $ok 个，跳过 $fail 个"; echo "  激进：passive→150℃ hot→180℃ critical 不动" ;;
  esac
}

# 还原到采集时的原始值
restore_init() {
  [ -f "$INIT" ] || { echo "没有初始记录，无法还原"; return 1; }
  list_trips | while IFS='|' read -r z t v tt ty; do
    old=$(grep -F "|$t|" "$INIT" 2>/dev/null | head -1 | cut -d'|' -f3)
    [ -n "$old" ] && [ "$old" != "$v" ] && echo "$old" > "$t" 2>/dev/null
  done
  rm -f "$MODE"
  log "restored"
  echo "已还原为原始温度墙"
}

case "$1" in
  saveinit) save_init ;;
  inject)   inject_policy ;;
  selabel)
    echo "--- thermal 节点 SELinux 类型 ---"
    ls -laZ /sys/class/thermal/ 2>/dev/null | head -3
    ls -laZ /sys/class/thermal/thermal_zone0/ 2>/dev/null | head -5
    echo "--- 当前进程域 ---"
    cat /proc/self/attr/current 2>/dev/null
    echo
    echo "--- 试着写一次 ---"
    echo 105000 > /sys/class/thermal/thermal_zone0/trip_point_0_temp 2>&1
    echo "rc=$?"
    echo "--- 写后的值 ---"
    cat /sys/class/thermal/thermal_zone0/trip_point_0_temp 2>/dev/null
    echo "--- 最近的 avc 拒绝 ---"
    dmesg 2>/dev/null | grep -i avc | tail -8
    ;;
  status)  show_status ;;
  list)    list_trips | awk -F'|' '{printf "  %-24s %-20s %8s %s\n",$5,$4,$3,$2}' | head -40 ;;
  apply)   apply_level "$2" ;;
  restore) restore_init ;;
  --exec)
    case "$2" in
      1) apply_level 1 ;;
      2) apply_level 2 ;;
      3) restore_init ;;
      *) echo "无效: $2" ;;
    esac ;;
  --status) show_status ;;
  *)       echo "用法: wall.sh {status|list|apply 1|apply 2|restore}" ;;
esac

