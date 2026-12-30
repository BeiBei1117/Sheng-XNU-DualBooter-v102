# Sheng 监控桌面悬浮小窗

macOS 菜单栏/桌面悬浮监控小窗，面向小米平板 6S Pro（sheng / SM8550）的 UniXNU macOS。除充电上限设置外全部为只读。

## 显示内容

- 8 核 CPU 总占用与三个簇（E / M / P）的占用、当前运行频率
- CPU 三个簇的温度（来自 SM8550 TSENS，经 `kern.unixnu_disp_diag` 的 `[thermal]` 行）
- GPU 温度
- 电池百分比、充电/放电功率、电池温度、健康度、循环次数、当前充电上限
- 面板“设置”中的“充电上限”档位（关闭或 60%–95% 各档）
- 可调不透明度（10%–90% 为深色半透明，100% 为白底黑字）；单击小窗可折叠/展开；折叠后显示 CPU 总占用、CPU/GPU 温度、电池百分比
- 状态栏模式（默认开启）：监控固定在菜单栏，显示 CPU 占用、CPU 最高温度、GPU 温度和电池百分比；点击菜单栏监控项展开/收起完整面板
- 低开销刷新：每 2 秒采样一次；菜单栏仅在文字或提示变化时赋值，图标/字体只设置一次；面板收起或悬浮窗隐藏时不重绘

## 使用

- 状态栏模式：左键点击菜单栏监控项展开/收起完整面板
- 面板右上角“设置”按钮（左键点击）：充电上限（关闭/满充或 60%–95%，每 5% 一档）、不透明度、窗口模式（状态栏/悬浮窗）、重置位置（悬浮窗）和退出
- 悬浮窗模式：单击折叠/展开，按住左键拖动窗口；右上角“设置”同样可用
- 安装脚本会添加登录自启动（LaunchAgent `local.sheng.monitor`）

## 充电上限

面板“设置”中的充电上限档位通过 `/usr/local/libexec/sheng-charge-limit` 写入 `kern.unixnu_charge_limit`（0=关闭，60–95），并把选择保存到 `/var/db/sheng-charge-limit`。安装器会安装一条仅允许该 helper 执行 `set` 的 sudoers 免密规则（`/etc/sudoers.d/sheng-charge-limit`；sudo 的 includedir 会跳过文件名含 `.` 的文件，所以规则名不含点），因此首次安装/更新时需输入一次管理员密码，之后在面板内切换档位不再提示。LaunchDaemon `local.sheng.charge-limit` 在开机时自动重新应用；如果内核 sysctl 尚未就绪，helper 会每秒重试（最多 30 次），失败时以非零状态退出，由 launchd 的 `KeepAlive/SuccessfulExit=false` 继续重试，因此重启后仍然有效。

未运行新版 `monitor-install` 时，父目录中没有辅助程序，充电上限设置会提示先安装。辅助程序、配置和 LaunchAgent 可用 `monitor-uninstall` 移除。

## 数据源

- `kern.unixnu_cpufreq`：CPU 三簇当前频率和每核 busypm
- `kern.unixnu_disp_diag`：`[thermal]`、`[thermal lmh]` 行（需要启动参数 `thermal=1`；`thermal-ms=1000` 让温度约每秒更新）
- `kern.unixnu_charger_diag`：`battery:` 行的百分比、电压、电流、温度
- `kern.unixnu_charge_limit`：当前电池充电上限（0=关闭）
- `battery:` 行的 `full` / `design` / `cycles`：电池健康度与循环次数

没有启用 `thermal=1` 的镜像上，CPU/GPU 温度显示为 `--`，其余数据正常。
