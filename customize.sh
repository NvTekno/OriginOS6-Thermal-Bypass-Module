#!/system/bin/sh
# 目的：把高通专用的 SELinux 规则只留给高通机器，
#       MTK 上不带任何 sepolicy，避免 post-fs-data 阶段编译失败导致无法开机。

ui_print "- 温控压制适配ing"
ui_print "- 正在识别平台…"

PLATFORM=$(getprop ro.board.platform 2>/dev/null)
HARDWARE=$(getprop ro.hardware 2>/dev/null)

SOC="unknown"
case "$PLATFORM $HARDWARE" in
  *mt[0-9]*|*MT[0-9]*|*mediatek*|*mtk*) SOC="mtk" ;;
  *qcom*|*kalama*|*taro*|*waipio*|*cape*|*pineapple*|*kona*|*msm[0-9]*|*sm[0-9]*|*sdm*) SOC="qc" ;;
esac

# 兜底：按 GPU 节点判断（kgsl 是高通专有）
if [ "$SOC" = "unknown" ] && [ -d /sys/class/kgsl ]; then
  SOC="qc"
fi

ui_print "- 平台: ${PLATFORM:-未知} / ${HARDWARE:-未知} → $SOC"

case "$SOC" in
  qc)
    cat > "$MODPATH/sepolicy.rule" <<'EOR'
# 高通平台专用：允许 KernelSU 的 root 域写 GPU 与 cpufreq 节点
# 设备实测：GPU 节点 u:object_r:vendor_sysfs_kgsl:s0，进程 u:r:ksu:s0
allow ksu vendor_sysfs_kgsl file write;
allow ksu vendor_sysfs_kgsl dir search;
allow ksu sysfs file write;
allow ksu sysfs_devices_system_cpu file write;
allow ksu sysfs_devices_system_cpu dir search;
EOR
    ui_print "- 已写入高通专用的 SELinux 规则"
    ;;
  *)
    rm -f "$MODPATH/sepolicy.rule" 2>/dev/null
    ui_print "- 未确认为高通平台，跳过高通专用 SELinux 规则"
    ui_print "- fail-safe：MTK 上不带规则，避免编译失败导致无法开机"
    ;;
esac

# 方案分流说明
if [ "$SOC" = "mtk" ]; then
  ui_print "- 方案：联发科 → 温度伪装（emul_temp）+ 温区压制，不强制停止系统温控服务"
elif [ "$SOC" = "qc" ]; then
  ui_print "- 方案：高通 → 停 thermal-engine + 温区 user_space + 冷却清零"
else
  ui_print "- 方案：平台未知，按通用方式处理（只压温区与冷却）"
fi

# GPU 节点探测：决定用哪套锁频方案（默认都不启用）
if [ -d /sys/class/kgsl/kgsl-3d0 ]; then
  GMODE="kgsl"
elif ls -d /sys/class/devfreq/*.mali >/dev/null 2>&1; then
  if [ -f /sys/kernel/ged/hal/custom_upbound_gpu_freq ]; then
    GMODE="mali-ged"
  else
    GMODE="mali"
  fi
else
  GMODE="none"
fi
echo "$GMODE" > "$MODPATH/gpu_mode" 2>/dev/null
ui_print "- GPU 节点: $GMODE（锁定功能默认关闭，请在 WebUI 里按需开启）"

if [ "$GMODE" = "mali" ]; then
  AF=$(cat /sys/class/devfreq/*.mali/available_frequencies 2>/dev/null | head -c 80)
  MF=$(cat /sys/class/devfreq/*.mali/max_freq 2>/dev/null | head -1)
  ui_print "- Mali 频表: ${AF:-未知}  当前上限: ${MF:-未知}"
fi

# 记录下来，运行时读取
echo "$SOC" > "$MODPATH/soc" 2>/dev/null

set_perm_recursive "$MODPATH" 0 0 0755 0644
ui_print "- 安装完成"
