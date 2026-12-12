#!/system/bin/sh
# 帧率诊断：抓 Monster 开/关两种状态下的系统差异
#
#   su -c "sh /sdcard/fps.sh dump off"    # 关掉 Monster，回桌面，等 5 秒
#   su -c "sh /sdcard/fps.sh dump on"     # 打开 Monster，回桌面，等 5 秒
#   su -c "sh /sdcard/fps.sh diff"        # 看差异
#
# 参数：dump <标签> | diff | now

D=/sdcard/fps
mkdir -p "$D" 2>/dev/null

dump_one() {
  echo "### getprop"
  getprop | sort
  echo "### settings system"
  settings list system 2>/dev/null | sort
  echo "### settings global"
  settings list global 2>/dev/null | sort
  echo "### settings secure"
  settings list secure 2>/dev/null | sort
  echo "### display"
  dumpsys display 2>/dev/null | grep -iE 'refresh|fps|frame|mode|timing' | head -60
  echo "### SurfaceFlinger"
  dumpsys SurfaceFlinger 2>/dev/null | grep -iE 'refresh|fps|frame rate|active mode|mode=' | head -40
  echo "### power"
  dumpsys power 2>/dev/null | grep -iE 'refresh|fps|frame|thermal' | head -20
  echo "### vendor 配置"
  ls -l /vendor/etc 2>/dev/null | grep -iE 'refresh|fps|frame|display|game'
  ls -l /vendor/etc/displayconfig 2>/dev/null
  for f in /vendor/etc/display_refresh_rate_config.xml \
           /vendor/etc/refresh_rate_config.xml \
           /vendor/etc/displayconfig/display_refresh_rate_config.xml \
           /system/etc/display_refresh_rate_config.xml \
           /data/system/display_refresh_rate_config.xml; do
    [ -f "$f" ] && { echo "--- $f"; cat "$f" 2>/dev/null | head -200; }
  done
  echo "### 游戏相关 prop"
  getprop | grep -iE 'game|monster|fps|frame|refresh|perf' | sort
}

case "$1" in
  dump)
    tag=${2:-now}
    dump_one > "$D/$tag.txt" 2>&1
    echo "已写入 $D/$tag.txt  ($(wc -l < "$D/$tag.txt") 行)"
    ;;
  diff)
    [ -f "$D/off.txt" ] && [ -f "$D/on.txt" ] || { echo "先跑 dump off 和 dump on"; exit 1; }
    diff "$D/off.txt" "$D/on.txt" | head -120
    echo "---- 差异行数: $(diff "$D/off.txt" "$D/on.txt" | grep -c '^[<>]') ----"
    ;;
  now)
    dump_one | grep -iE 'refresh|fps|game|monster' | head -30
    ;;
  *)
    echo "用法: fps.sh {dump off|dump on|diff|now}"
    ;;
esac
