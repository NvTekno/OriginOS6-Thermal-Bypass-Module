#!/system/bin/sh
# 后台执行：等 boot_completed → apply → watch → guard → 温度墙恢复
MODDIR=${0%/*}
D=/data/local/tmp/vtk
LOG=$D/module.log
mkdir -p "$D" 2>/dev/null

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null; }

log "runner start"

n=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$n" -lt 60 ]; do
  sleep 2
  n=$((n + 1))
done
log "boot_completed (waited ${n}x2s)"

sh "$MODDIR/vtk.sh" apply >> "$LOG" 2>&1
sh "$MODDIR/vtk.sh" watch >> "$LOG" 2>&1
sh "$MODDIR/vtk.sh" guard >> "$LOG" 2>&1
log "thermal done"

# 温度墙：按上次档位恢复（.level 为 1 或 2 时）
STATE=$MODDIR/.level
if [ -f "$STATE" ]; then
  lv=""
  read -r lv < "$STATE" 2>/dev/null
  case "$lv" in
    1|2) log "restore wall level=$lv"
         sh "$MODDIR/wall.sh" --exec "$lv" >> "$LOG" 2>&1
         log "wall done" ;;
  esac
fi

log "runner done"
