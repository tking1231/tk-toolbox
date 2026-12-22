# ChargeLimitDaemon（原生事件驱动充电上限管理）

按 macOS 系统原生方式自动管理 MacBook 充电上限（无需第三方内核扩展或持续轮询）：

- **在工位 / 固定场所（80%）**：通过识别外接显示器型号/序列号，或公司/家里路由器网关 IP/MAC 自动判定，设为 `80%`。
- **离开工位 / 外出 / 出差（100%）**：所有设定特征消失并经过防抖确认后，自动恢复 `100%`。
- **休眠 / 暗唤醒防误判与显示防抖**：监听系统休眠、熄屏与暗唤醒（Dark Wake）事件，合盖或熄屏期间跳过向 `100%` 误纠偏，待亮屏唤醒后再复核；外接显示器热插拔内置 `0.8s` 防抖，避免瞬间闪断误触发。
- **今日临时充满 100%**：一键开启后在限充场所也能充到 `100%`（默认有效期至次日 `06:00`），离开场所或再次触发即可恢复。

---

## 一、适用条件

- 运行 **macOS 14+** 且「系统设置 → 电池」或「快捷指令」App 中支持系统原生 **“设置充电上限”** 操作的 MacBook（Apple Silicon / 支持电池健康管理的机型）。
- 已安装 Apple Command Line Tools（用于本地编译 Swift 源码）。

---

## 二、前置准备（1 分钟创建两条系统快捷指令）

因为 macOS 原生充电上限目前仅向系统「快捷指令」App 开放可控接口，安装本工具前（或安装后）请在「快捷指令」App 里新建两条同名快捷指令（名称需与 `config.json` 中一致）：

1. **快捷指令 1**：命名为 **`充电上限80%`**
   - 添加操作：**设置充电上限**（Set Charge Limit）→ 设为 **`80%`**
   - ⚠️ 展开操作详情，确保 **“直到明天 / Set Until Tomorrow”** 开关处于 **关闭** 状态。
2. **快捷指令 2**：命名为 **`充电至100%`**
   - 添加操作：**设置充电上限**（Set Charge Limit）→ 设为 **`100%`**
   - ⚠️ 同样关闭 **“直到明天 / Set Until Tomorrow”** 开关。

> [!TIP]
> 如果你喜欢英文或自定义名称，也可以在 `config.json` 中修改 `shortcut80` 和 `shortcut100` 字段来匹配你自己的快捷指令名字。

---

## 三、一键安装

```zsh
cd charge-limit-daemon
chmod +x install.sh uninstall.sh
./install.sh
```

安装完成后生成的核心文件：

| 用途 | 路径 |
|---|---|
| 安装后的原生二进制 | `~/Library/Application Support/ChargeLimitDaemon/ChargeLimitDaemon` |
| 规则配置文件（支持热加载） | `~/Library/Application Support/ChargeLimitDaemon/config.json` |
| 临时充满状态文件 | `~/Library/Application Support/ChargeLimitDaemon/override.json` |
| 备用菜单栏快捷指令文件 | `~/Library/Application Support/ChargeLimitDaemon/今日临时充满100%.shortcut` |
| 运行日志 | `~/Library/Logs/ChargeLimitDaemon.log` |
| LaunchAgent | `~/Library/LaunchAgents/com.local.ChargeLimitDaemon.plist` |
| Spotlight 一键开关 App | `~/Applications/临时充满100%.app` |

---

## 四、配置你的工位 / 显示器 / 路由器规则

首次安装生成的 `config.json` 规则为空，需要你录入自己的显示器或网关特征（改完保存即热生效，无需重启）：

1. 带上 Mac 连好工位外接显示器或目标 Wi-Fi/有线网，执行环境探测命令：
   ```zsh
   "$HOME/Library/Application Support/ChargeLimitDaemon/ChargeLimitDaemon" --env
   ```
   终端会直接打印出当前检测到的外接显示器 `productName` / `serial`，以及路由器网关 `ip` / `mac`。
2. 打开 `~/Library/Application Support/ChargeLimitDaemon/config.json`，参考本目录的 [`config.example.json`](./config.example.json) 将探测到的特征填入 `officeRules.displays` 或 `officeRules.gateways`：
   ```json
   "officeRules": {
     "displays": [
       {
         "label": "公司外接显示器",
         "productName": "U2720Q",
         "serial": "YOUR_DISPLAY_SERIAL"
       }
     ],
     "gateways": [
       {
         "label": "公司 Wi-Fi 网关",
         "ip": "192.168.1.1",
         "mac": "aa:bb:cc:dd:ee:ff"
       }
     ]
   }
   ```
   > `displays` 和 `gateways` 是“或”关系，任意命中一条即判定进入 80% 限充场所；全部消失则判定离开。
3. 保存文件，或执行 `--recheck` 立即触发一次核对。

---

## 五、怎么使用「今日临时充满 100%」

推荐下面任意一种方式触发（同一套切换开关逻辑）：

1. **Spotlight 一键切换（最顺手）**：按下 `Cmd + Space`，输入 **`临时充满`** 并回车。
   - **第 1 次执行**：开启临时充满 `100%`，弹出系统通知提示有效期（默认至次日 `06:00`）。期间在限充场所不会被守护进程拉回 `80%`。
   - **第 2 次执行**：提前取消，立刻按当前位置恢复 `80%` 或保持 `100%`。
   - **自动兜底**：若中途直接拔电离开场所，防抖确认后会自动清除临时标记。
2. **备用菜单栏快捷指令**：双击 `~/Library/Application Support/ChargeLimitDaemon/今日临时充满100%.shortcut` 导入「快捷指令」App，即可从菜单栏/控制中心点击触发（需在「快捷指令 → 设置 → 高级」开启“允许运行脚本”）。
3. **命令行常用指令**：
   ```zsh
   # 切换临时充满开关
   "$HOME/Library/Application Support/ChargeLimitDaemon/ChargeLimitDaemon" --boost-toggle

   # 查看当前详细状态
   "$HOME/Library/Application Support/ChargeLimitDaemon/ChargeLimitDaemon" --status

   # 探测当前连接的外接显示器与物理网关
   "$HOME/Library/Application Support/ChargeLimitDaemon/ChargeLimitDaemon" --env

   # 立即重新校验一次环境并同步
   "$HOME/Library/Application Support/ChargeLimitDaemon/ChargeLimitDaemon" --recheck
   ```

---

## 六、查看日志与彻底卸载

- **查看日志**：
  ```zsh
  tail -n 50 ~/Library/Logs/ChargeLimitDaemon.log
  ```
- **彻底卸载**：
  ```zsh
  ./uninstall.sh
  ```
