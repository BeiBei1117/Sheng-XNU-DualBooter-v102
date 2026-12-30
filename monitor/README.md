# Sheng 监控桌面悬浮小窗

macOS 菜单栏/桌面悬浮监控小窗，面向小米平板 6S Pro（sheng / SM8550）的 UniXNU macOS。除充电上限设置外全部为只读。

## 显示内容

- 8 核 CPU 总占用与三个簇（E / M / P）的占用、当前运行频率
- CPU 三个簇的温度（来自 SM8550 TSENS，经 `kern.unixnu_disp_diag` 的 `[thermal]` 行）
- GPU 温度
- 电池百分比、充电/放电功率、电池温度、健康度、循环次数、当前充电上限
- 右键/菜单栏菜单中的“充电上限”子菜单（关闭或 60%–95% 各档）
- 可调不透明度（10%–90% 为深色半透明，100% 为白底黑字）；单击小窗可折叠/展开；折叠后显示 CPU 总占用、CPU/GPU 温度、电池百分比
- 状态栏模式（默认开启）：监控固定在菜单栏，显示 CPU 占用、CPU 最高温度、GPU 温度和电池百分比；点击菜单栏监控项展开/收起完整面板

## 使用

- 状态栏模式：左键点击菜单栏监控项展开/收起完整面板；右键菜单可取消“停靠到状态栏（点击展开）”，切回桌面悬浮窗
- 右键菜单“充电上限”提供关闭（满充）以及 60%–95%（每 5% 一档，60/65/70/75/80/85/90/95）的选择，并显示当前上限
- 悬浮窗模式：单击折叠/展开，按住左键拖动窗口
- 右键菜单：停靠到状态栏、显示/隐藏、重置位置、折叠/展开、不透明度、充电上限、退出
- 菜单栏未停靠时的 CPU 图标也有同样的菜单
- 安装脚本会添加登录自启动（LaunchAgent `local.sheng.monitor`）

## 充电上限

菜单中的充电上限开关通过 `/usr/local/libexec/sheng-charge-limit` 和一次性管理员授权，写入 `kern.unixnu_charge_limit`（0=关闭，60–95），并把选择保存到 `/var/db/sheng-charge-limit`。LaunchDaemon `local.sheng.charge-limit` 在开机时自动重新应用，因此重启后仍然有效。

未运行新版 `monitor-install` 时，父目录中没有辅助程序，充电上限菜单会提示先安装。辅助程序、配置和 LaunchAgent 可用 `monitor-uninstall` 移除。

## 数据源

- `kern.unixnu_cpufreq`：CPU 三簇当前频率和每核 busypm
- `kern.unixnu_disp_diag`：`[thermal]`、`[thermal lmh]` 行（需要启动参数 `thermal=1`；`thermal-ms=1000` 让温度约每秒更新）
- `kern.unixnu_charger_diag`：`battery:` 行的百分比、电压、电流、温度
- `kern.unixnu_charge_limit`：当前电池充电上限（0=关闭）
- `battery:` 行的 `full` / `design` / `cycles`：电池健康度与循环次数

没有启用 `thermal=1` 的镜像上，CPU/GPU 温度显示为 `--`，其余数据正常。
