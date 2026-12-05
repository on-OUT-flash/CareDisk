# CareDisk · C 盘安全清理

一个只有 88 KB 的 Windows 桌面清理工具。**白名单式清理、删前二次确认、逐项路径校验、全程可追溯**，界面按 Apple Human Interface Guidelines 做：无边框圆角窗口、交通灯按钮、白卡片、胶囊按钮。

![CareDisk 界面截图](docs/screenshot.png)

## 特性

- **7 项白名单缓存**：用户临时文件、系统临时文件、回收站、Windows 更新缓存（含传递优化）、浏览器缓存（Edge / Chrome 全部配置文件）、崩溃转储、预读取缓存
- **体积一眼可见**：逐项实时扫描并显示占用，底部汇总「已选 N 项 · 约 X」
- **不会冻结**：扫描与清理都由 DispatcherTimer 逐项推进，界面全程可响应，进度条实时走动
- **盘位仪表**：环形用量表在 78% 转橙、90% 转红，提前预警
- **单文件、零依赖**：不需要安装 .NET SDK、不需要 Python、不需要任何运行库（Windows 自带的 PowerShell 5.1 即可）

## 安全设计

| 措施 | 实现 |
|---|---|
| 只清白名单 | 7 个目标目录硬编码，不存在「任意路径删除」入口 |
| 删除前校验 | `Test-SafePath`：目标必须位于白名单根内，且不得等于 `C:\Windows`、`System32`、`WinSxS`、`Program Files`、`ProgramData`、用户主目录等 15 个受保护路径 |
| 不误伤链接 | 跳过所有 ReparsePoint（junction / symlink），不会顺着链接删到别处 |
| 占用不报错 | 被进程占用的文件静默跳过，不中断、不弹窗 |
| 二次确认 | 中央遮罩卡片逐条列出将删项与总量，红色破坏性按钮确认，Esc 取消 |
| 可追溯 | 每次清理写日志到 `%LOCALAPPDATA%\CareDisk\logs\clean-时间戳.log` |

> 清理是不可撤销的永久删除。工具只处理上述缓存目录，**不会**触碰个人文档、程序文件、系统设置与注册表。

## 使用

### 方式一：直接用打包好的 exe

1. 下载 `CareDisk.exe`（Release 附件）
2. 双击运行，或用 `build\build.ps1` 生成的桌面快捷方式
3. 勾选要清理的项目 → 立即清理 → 确认

普通权限即可运行，Windows 目录下的项目会标注「需管理员权限」并显示 0 B；点右上角「以管理员身份重启」触发 UAC 后即可解锁。

### 方式二：直接跑脚本

```powershell
powershell -ExecutionPolicy Bypass -File CareDisk.ps1
```

或者双击 `CareDisk.bat`。

### 只验引擎、不开界面

```powershell
powershell -ExecutionPolicy Bypass -File CareDisk.ps1 -SelfTest
```

会打印各项目前体积，并跑 7 条路径白名单用例（含 `C:\Windows`、`C:\Windows\System32`、`C:\Users\Public` 等越权路径，应全部返回 `False`）。

## 从源码构建 exe

```powershell
powershell -ExecutionPolicy Bypass -File build\build.ps1
```

- 用 `build\make-icon.ps1` 生成 7 个尺寸的 `app.ico`（纯 System.Drawing 绘制，无外部素材）
- 用 .NET Framework 自带的 `csc.exe` 把 `build\Launcher.cs` 编译成 `CareDisk.exe`，并把 `CareDisk.ps1` 作为嵌入资源打包进去
- 启动时释放脚本到 `%LOCALAPPDATA%\CareDisk\app\` 并拉起 `powershell.exe -NoProfile -ExecutionPolicy Bypass`
- 自动安装到 `%LOCALAPPDATA%\CareDisk\` 并在桌面创建快捷方式

## 项目结构

```
CareDisk.ps1          # 全部逻辑：WPF 界面 + 扫描/清理引擎（单文件）
CareDisk.bat          # 双击启动脚本版
build/
  Launcher.cs         # 88KB exe 的 C# 外壳：释放脚本并拉起 PowerShell
  make-icon.ps1       # 程序化生成多尺寸 ico
  build.ps1           # 一键编译 + 安装 + 创建桌面快捷方式
publish.ps1           # 无 git 环境下的 GitHub 发布脚本（REST API）
dist/                 # 编译产物（不入库）
docs/screenshot.png   # 界面截图
```

## 已知边界

- 仅针对 Windows（WPF + PowerShell 5.1），macOS / Linux 不适用
- 「Windows 更新缓存」建议在关闭 Windows Update 服务或重启后进行，否则部分文件会被占用而跳过
- 「浏览器缓存」建议先关闭浏览器，否则只能清掉未被占用的部分

## License

MIT
