#!/system/bin/sh
# 手动触发（late-load 之后如果 service.sh 没被自动执行，跑这个）
#   su -c "sh /data/adb/modules/vivo_thermal_bypass/start.sh"
MODDIR=${0%/*}

echo "== apply =="
sh "$MODDIR/vtk.sh" apply

echo "== watch =="
sh "$MODDIR/vtk.sh" watch

echo "== 状态 =="
sh "$MODDIR/vtk.sh" status | tail -15
