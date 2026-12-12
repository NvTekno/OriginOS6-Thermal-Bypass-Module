#!/system/bin/sh
# ============================================================
# 模块服务：必须非阻塞，1 秒内返回
# 实际工作交给 runner.sh 在后台等待 boot_completed 后执行
# ============================================================
MODDIR=${0%/*}
D=/data/local/tmp/vtk
mkdir -p "$D" 2>/dev/null

[ -f "$MODDIR/disable" ] && exit 0

# 清 module.log
LOG=$D/module.log
if [ -f "$LOG" ]; then
  lsz=$(wc -c < "$LOG" 2>/dev/null || echo 0)
  if [ "$lsz" -gt 65536 ] 2>/dev/null; then
    tail -c 32768 "$LOG" > "$LOG.t" 2>/dev/null && mv "$LOG.t" "$LOG" 2>/dev/null
  fi
fi

# 后台拉起 runner，立即返回
if command -v setsid >/dev/null 2>&1; then
  setsid sh "$MODDIR/runner.sh" </dev/null >/dev/null 2>&1 &
else
  nohup sh "$MODDIR/runner.sh" </dev/null >/dev/null 2>&1 &
fi

exit 0
