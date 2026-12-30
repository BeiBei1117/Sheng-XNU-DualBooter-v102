# Sheng 监控桌面悬浮小窗

只读的 macOS 菜单栏/桌面悬浮监控小窗，面向小米平板 6S Pro（sheng / SM8550）的 UniXNU macOS。

## 显示内容

- 8 核 CPU 总占用与三个簇（E / M / P）的占用、当前运行频率
- CPU 三个簇的温度（来自 SM8550 TSENS，经 `kern.unixnu_disp_diag` 的 `[thermal]` 行）
- GPU 温度
- 电池百分比、充电/放电功率、电池温度

## 使用

- 左键拖动窗口
- 右键菜单：显示/隐藏、重置位置、退出
- 菜单栏的 CPU 图标也有同样的菜单

## 数据源

- `kern.unixnu_cpufreq`：CPU 三簇当前频率和每核 busypm
- `kern.unixnu_disp_diag`：`[thermal]`、`[thermal lmh]` 行（需要启动参数 `thermal=1`；`thermal-ms=1000` 让温度约每秒更新）
- `kern.unixnu_charger_diag`：`battery:` 行的百分比、电压、电流、温度

没有启用 `thermal=1` 的镜像上，CPU/GPU 温度显示为 `--`，其余数据正常。
