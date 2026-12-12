#!/system/bin/sh
# ============================================
#  温控压制 · 模块执行入口
#  点一次「执行」：
#    1) 显示当前总状态
#    2) 温度墙档位循环切换 温和 → 激进 → 还原
# ============================================
MODDIR=${0%/*}
STATE=$MODDIR/.level
WALL=$MODDIR/wall.sh
VTK=$MODDIR/vtk.sh

lv=0
[ -f "$STATE" ] && read -r lv < "$STATE" 2>/dev/null
case "$lv" in 0|1|2|3) ;; *) lv=0 ;; esac
case "$lv" in
  0|3) next=1 ;;
  1)   next=2 ;;
  2)   next=3 ;;
  *)   next=1 ;;
esac

echo "============================"
echo "  温控压制"
echo "============================"
echo

echo "【当前状态】"
sh "$VTK" status 2>/dev/null | sed -n '1,6p'
echo

echo "【温度墙】"
case "$next" in
  1) echo "  本次执行：档位1 · 温和" ;;
  2) echo "  本次执行：档位2 · 激进" ;;
  3) echo "  本次执行：还原默认" ;;
esac
echo "  （上次：档位${lv}）"
echo "----------------------------"

timeout 25 sh "$WALL" --exec "$next" 2>&1
rc=$?

if [ $rc -eq 124 ]; then
  echo "  ✘ 执行超时（25 秒）"
elif [ $rc -ne 0 ]; then
  echo "  ✘ 执行失败（rc=$rc）"
else
  echo "$next" > "$STATE"
  case "$next" in
    1) echo "  ✔ 档位1 温和 已生效" ;;
    2) echo "  ✔ 档位2 激进 已生效" ;;
    3) echo "  ✔ 已还原为默认温度墙" ;;
  esac
fi

echo "----------------------------"
echo "  再点一次「执行」切换下一档"
echo "============================"
