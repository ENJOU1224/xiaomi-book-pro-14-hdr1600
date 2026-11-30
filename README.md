# Xiaomi Book Pro 14 HDR1600 Unlock

`xiaomi-book-pro-14-hdr1600` 是专为**小米 Book Pro 14 OLED** 打造的单文件、零外部依赖 Windows HDR 满血峰值解锁与硬件级色彩配平工具（适配内屏硬件 ID：`MONITOR\EDO4503`，奇景 `HX8874` TCON + Intel 核显）。

> **English Summary:** A zero-dependency, single-file PowerShell utility that unlocks the true **1502-nit** (D65, 10% window) HDR peak luminance on the Xiaomi Book Pro 14 OLED (`MONITOR\EDO4503`) by synchronizing a dynamically generated Windows Advanced Color (`MHC2`) profile (3×3 linear matrix + 2048-point ST.2084 PQ 1D LUT) with Intel IGCL eDP AUX brightness control (`DPCD 0x0354`), achieving seamless switching with under `0.02 EV` luminance error across all grayscale levels.

---

## 效果对比

| 运行模式 | 10% 窗口峰值 (D65) | SDR 桌面与中低灰阶表现 | 存在的问题 / 优势 |
| :--- | :--- | :--- | :--- |
| **原厂默认 (`700 nit`)** | `700 nit` | 准确（基准） | TCON 按 `0x0354 = 700` 硬裁切，高光动态范围被锁死 |
| **仅改寄存器 (`1600 nit`)** | `1502 nit` | 全局过曝 `+1.02 EV` | 画面刺眼发白，且高压供电下 Gamma 变陡 `1.051×` |
| **仅套 3×3 线性矩阵** | `1346–1502 nit` | 存在约 `6%–15%` 跷跷板误差 | 单斜率无法同时配平低灰阶（`160 nit`）与中高亮（`640 nit`） |
| **本工具联合校准 (`max`)** | **`1502 nit`** | **与原厂误差 `< 0.02 EV` (`~1%`)** | **全段灰阶严丝合缝对齐，切换零亮差、零偏色** |

---

## 核心特性

* **双级硬件色彩配平**：保留原厂 `EDO4503_HDR.icc` 白点与色域数据，动态注入 `0.4660` 线性缩放矩阵与 **2048 点 ST.2084 PQ 1D LUT（`GammaExp = 0.951`）**，精确抵消高压驱动下的 OLED 电光曲线变陡。
* **无闪烁紧耦合切换**：调用 Intel 驱动原生 `ControlLib.dll` 同步写入 `DPCD 0x034C / 0x034E / 0x0354`，并在 350ms 窗口内以 8ms 周期拦截显卡驱动重置。
* **多重硬件防呆保护**：
  * 强制校验内屏硬件 PnP/EDID ID（`MONITOR\EDO4503`），杜绝非目标机型误写寄存器；
  * 强制校验 Windows HDR 激活状态，SDR 模式下自动拒绝执行；
  * **“非 700 拒绝”滑块保护**：校验系统主亮度是否处于 `96%` 基准位（`0x0354 = 700`），防止系统亮度乘数叠加导致偏暗或过曝。
* **零第三方依赖与编码安全**：纯 7-bit ASCII PowerShell 源码（内嵌 C# P/Invoke），无需 Python、.NET SDK 或第三方内核驱动，兼容中文 Windows PowerShell 5.1（无 UTF-8/GBK 乱码隐患）。
* **免管理员日常秒切 & 一键无痕卸载**：仅首次安装或卸载 ICC 需管理员权限，日常切换普通权限即可执行；内置 `uninstall` 模式可一键回滚至出厂状态。

---

## 环境要求与必做显示设置

### 1. 软硬件环境
* **适用机型**：小米 Book Pro 14 OLED（内屏硬件 ID 为 `MONITOR\EDO4503` 且由 Intel 核显驱动）
* **操作系统**：64 位 Windows 11（推荐 22H2 及以上）
* **驱动文件**（随系统驱动自动具备，无需额外下载）：
  * Intel 核显驱动组件：`%SystemRoot%\System32\ControlLib.dll`
  * 小米原厂色彩配置：`%SystemRoot%\System32\spool\drivers\color\EDO4503_HDR.icc`

### 2. Windows 屏幕设置（首次使用前必配）
1. 打开 **设置 → 系统 → 屏幕**，开启 **使用 HDR (Use HDR)**。
2. 将系统主 **亮度 (Brightness)** 滑块固定在 **`96%`**（此时硬件寄存器 `0x0354 = 700 nit`，VESA DisplayHDR Test 中的 `Current Brightness Slider Factor` 恰好为 `1.00`）。
3. 进入 **HDR** 子设置，建议将 **SDR 内容亮度 (SDR content brightness)** 调至 **`30–32`**（约 `203 nit` 标准参考白），避免日常大面积白色桌面窗口触发 OLED 全局自动亮度限制（ABL）。

---

## 快速上手

克隆或下载本仓库并进入目录：

```powershell
git clone [https://github.com/](https://github.com/)<your-username>/xiaomi-book-pro-14-hdr1600.git
cd xiaomi-book-pro-14-hdr1600
```

> 若系统默认禁止运行 `.ps1` 脚本，直接将下方命令中的 `.\set_hdr.ps1` 替换为 `.\set_hdr.cmd` 即可免改策略运行。

### 第一步：状态自检（普通权限）
```powershell
.\set_hdr.ps1 status
```
确认输出 `Panel ID : MONITOR\EDO4503`、`HDR Active : True`、`Stock ICC : EDO4503_HDR.icc (found)` 以及 `DPCD 0x0354 : 700 nit`。

### 第二步：首次生成并安装校准配置（仅此一步需管理员权限）
以**管理员身份**运行 PowerShell，执行：
```powershell
.\set_hdr.ps1 1600 -Force
```
终端输出 `[ICC] Installed: EDO4503_HDR1600.icc (Peak=1502 nit, MatScale=0.4660, LutGamma=0.9510)` 及 `[HDR] Applied -> ... | 0x0354=1600 nit` 即安装成功。

### 第三步：日常切换（普通权限即可）
```powershell
# 开启 1600 满血档（支持别名：max / unlock / 1600）
.\set_hdr.ps1 max

# 无损恢复 700 原厂基准档（不传参或传 default / reset / 700）
.\set_hdr.ps1
```

### 第四步：卸载与恢复出厂（需管理员权限）
**删除本项目文件前请务必先执行卸载命令**，以防重启后硬件复位回 `700` 而系统仍挂载预压缩 ICC 导致画面偏暗：
```powershell
.\set_hdr.ps1 uninstall
```

---

## 仓库目录结构

```text
xiaomi-book-pro-14-hdr1600/
├── set_hdr.ps1      # 核心单文件引擎（MHC2 生成器 + Win32 WCS + Intel IGCL AUX）
├── set_hdr.cmd      # 绕过 PowerShell ExecutionPolicy 的快捷批处理入口
├── README.md        # 项目文档
└── LICENSE          # MIT 开源许可证
```

---

## 命令与参数参考

| 命令 / 参数 | 默认值 | 权限要求 | 作用说明 |
| :--- | :--- | :--- | :--- |
| `default` / `reset` / `700`（或无参） | `default` | 普通用户 | 切回原厂 `EDO4503_HDR.icc` 并将 `0x0354` 复位为 `700` |
| `max` / `unlock` / `1600` | — | 普通用户* | 切换至校准后的 `EDO4503_HDR1600.icc` 并将 `0x0354` 设为 `1600` |
| `700..1600`（任意整数） | — | 普通用户* | 按比例插值生成并切换至指定中间档位（如 `1200`） |
| `status` | — | 普通用户 | 只读输出面板硬件 ID、HDR 开关、激活 ICC 与 `0x034C/0x034E/0x0354` |
| `uninstall`（或 `-Uninstall`） | — | **管理员** | 忽略 HDR/滑块限制，恢复原厂配置关联并彻底清理所有自定义 ICC |
| `-Effective1600Nits <double>` | `1502` | — | `0x0354=1600` 下的实测 D65 10% 窗口物理峰值（改参需加 `-Force`） |
| `-GammaExp <double>` | `0.951` | — | PQ 1D LUT 反向幂指数（设为 `1.0` 则退化为纯线性直通 LUT） |
| `-DelayMs <int>` | `25` | — | ICC 切换与 DPCD 写入之间的同步延迟（毫秒） |
| `-Force` | `$false` \vert{} **管理员** \vert{} 强制重新构建并热重载目标档位的 `.icc` 配置文件 \vert{} \vert{} `-PanelId <string>` \vert{} `'EDO4503'` \vert{} — \vert{} 预期面板硬件 ID（仅供同架构机型移植调试） \vert{} \vert{} `-SkipPanelCheck` \vert{} `$false` | — | 跳过面板硬件 ID 校验（常规使用请勿开启） |

*\*注：目标档位 `.icc` 尚未安装至 `System32` 时，首次运行需管理员权限。*

---

## 工作原理简析

1. **原厂链路瓶颈**：原厂 `EDO4503_HDR.icc` 的 `MHC2` 标签仅含单位阵直通元数据，屏幕端 `HX8874` TCON 根据 `DPCD 0x0354` 数值在 `700 nit` 处执行硬截断。
2. **`MHC2` 线性矩阵预压缩**：将 `0x0354` 推至 `1600` 后，实测面板在标准 D65 白点配平下的 10% 窗口真实峰值为 `1502 nit`。第 1 级 3×3 矩阵按 `700 / 1502 = 0.4660` 线性缩放，把 `[0..1502 nit]` 无裁切装入 TCON 的 `[0..700 nit]` 输入窗口，并向 DXGI 申报 `1502 nit` 峰值亮度。
3. **PQ 域 1D LUT 曲线拉直**：在 Windows Advanced Color 管线中，`MHC2` 的 1D LUT 位于线性矩阵之后、作用于 ST.2084 PQ 信号域 `[0.0, 1.0]`。脚本写入 2048 点高精度 `sf32` 反向幂次查找表（$L_{\text{send}} = 700 \times (L_{\text{mat}} / 700)^{0.951}$），抵消高压供电轨引入的 `1.051×` 面板 Gamma 变陡，彻底消除单矩阵方案的高低灰阶跷跷板。

---

## 常见问题 (FAQ)

### 1. 睡眠唤醒、合盖亮屏或重启后，为什么屏幕 HDR 亮度变暗了约一半？
电源状态切换会让面板 TCON 将硬件寄存器 `0x0354` 自动重置回 `700`，而 Windows 仍挂载着 `0.4660×` 预压缩的 `EDO4503_HDR1600.icc`。  
**解决方法**：唤醒后执行一次 `.\set_hdr.ps1 max`（或 `.\set_hdr.cmd max`）即可秒级补写寄存器。若希望唤醒自动生效，可在 Windows「任务计划程序」中新建任务：
* **触发器**：发生事件时 → 日志：`系统 (System)`，源：`Power-Troubleshooter`，事件 ID：`1`
* **操作**：启动程序 `powershell.exe`，参数填 `-WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File "C:\你的路径\xiaomi-book-pro-14-hdr1600\set_hdr.ps1" max`

### 2. 切到 `max` 后，为什么 VESA DisplayHDR Test 或游戏内仍显示最大亮度 `700`？
VESA DisplayHDR Test 与部分 DirectX 12 游戏仅在**进程启动瞬间**读取一次系统 `MaxLuminance` 元数据。请先执行 `.\set_hdr.ps1 max`，再重启对应软件或游戏，即可识别到更新后的峰值（`1502 nit`）。

### 3. 运行时报错 `Refusing to switch: current 0x0354 = xxx nit` 怎么办？
说明当前系统主亮度滑块未停在 `96%` 基准位。将 Windows 主亮度调回 **`96%`** 后重跑即可。

---

## 合规说明与免责声明

* **不含厂商专有文件**：本仓库仅提供纯文本脚本源码，**不包含也不分发**任何 OEM `.icc` 配置文件或 Intel `ControlLib.dll` 二进制组件。
* **OLED 使用建议**：解锁高亮度档位会相应增加高光画面下的面板功耗与发热。建议日常文档办公保持原厂 `default`（`700 nit`）档，在达芬奇（DaVinci Resolve）HDR 调色审片、HDR 观影或游戏时切换至 `max` 档，并配合自动隐藏任务栏与屏保降低静态 UI 烧屏风险。
* **免责声明**：本项目按“原样（AS IS）”提供，仅供技术研究与交流。使用本工具操作硬件寄存器与系统色彩配置所产生的任何软硬件风险均由使用者自行承担。

## License

Released under the [MIT License](LICENSE).