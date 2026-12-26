# 截图秒译 (JietuMiaoyi)

<p align="center">
  <strong>专为 macOS 原生打造的免费开源「原位秒译 · 滚动长截图 · 实况文本贴图」桌面效率工具</strong><br>
  零配置 · 免语言包 · 免 API Key · 0.6 秒极速原位翻译 · 滚动长截图 · 置顶划选贴图 · Apple Silicon & Intel 通用
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/macOS-14.0%2B-007AFF?style=flat-square&logo=apple">
  <img alt="Arch" src="https://img.shields.io/badge/Architecture-Universal%20(arm64%20%2B%20x86__64)-34C759?style=flat-square">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-5.9%2B-F05138?style=flat-square&logo=swift">
  <img alt="License" src="https://img.shields.io/badge/License-MIT-blue?style=flat-square">
</p>

---

## 核心亮点

- **真正的「原位覆盖替换」翻译**  
  框选屏幕任意区域（网页、PDF 论文、外文软件界面、设计稿、游戏画面），自动对边缘背景像素进行中位数采样，用双层羽化色块无痕擦除原文，并在**原屏幕坐标位置**直接排版显示译文，标题与正文自动匹配苹方粗细字重。

- **滚动长截图（自动避让固定栏与滚动条）**  
  框选任意滚动区域后点击 **`长截图`**（或按 `L`），在蓝框内缓慢向下滚动即可实时自动拼接（最高支持 32,000 px），自动避开右侧滚动条并智能识别网页/聊天窗口的固定吸顶栏与吸底输入框；附带侧边实时预览条，完成后一键 **`复制`**、**`保存 PNG`** 或转为 **`贴图`**。

- **图钉置顶贴图 + 实况文本划选 + 滚轮缩放**  
  框选后点击 **`图钉`**（或按 `P`），即可将截图跨桌面/全屏置顶悬浮；内置苹果原生 `VisionKit` 实况文本识别，可直接在贴图上拖选文字并 `⌘C` 复制；支持鼠标滚轮自由缩放（25%～400%）、右键一键复制图片/全文与重置比例。

- **极速离线识别 + 多源熔断竞速翻译**  
  - **本地极速识别**：基于苹果原生 `Vision` 框架毫秒级离线文字识别与自然段落智能聚合算法；默认极速模式覆盖拉丁语系，遇到中日韩俄等多语种或非中文目标语言时自动兜底启用 33 语种深度高精度识别。
  - **多源并发竞速翻译**：内置多路免 Key 并发竞速与短时自动熔断容灾机制（支持长文本 POST 与限流兜底），**无需下载庞大离线语言包、无需申请任何 API Key**。

- **像素级打磨的 macOS 原生高颜值 UI**  
  - **精简菜单栏图标**：状态栏仅保留一枚纯单色矢量模板图标（圆角取景框 + 光学居中「文」字），完美随系统深浅色模式自动切换。
  - **独立不穿透黑晶磨砂工具条**：覆盖层右上角悬浮独立原生毛玻璃工具条（统一等线宽矢量几何图标：**`原文` · `复制` · `穿透` | `关闭`**），自动钳位在可见屏幕内绝不被边缘裁切；开启画布鼠标穿透后工具条仍可随时点击取消穿透或关闭，无需辅助功能权限。
  - **原生系统设置风格面板**：支持自定义全局快捷键、目标语言（简中 / 繁中 / 英语 / 日语）、识别引擎，以及独立的 **「开机自启」** 与 **「菜单栏常驻」** 开关。

---

## 安装与使用

### 方式一：通过 `.dmg` 安装包直接安装（推荐）

1. 前往 [GitHub Releases](https://github.com/95409547-beep/JietuMiaoyi/releases/latest) 下载最新的 `截图秒译-v2.1.0-macOS.dmg`（Apple Silicon 与 Intel 双架构通用安装包）。
2. 双击挂载镜像，将 **「截图秒译.app」** 拖入右侧 **「Applications（应用程序）」** 文件夹。
3. 首次打开若提示「无法验证开发者」，可在终端执行以下命令一键解除隔离属性（或在「系统设置 → 隐私与安全性」底部点击「仍要打开」）：
   ```bash
   xattr -cr /Applications/截图秒译.app
   ```
4. 首次框选时，按系统提示在「系统设置 → 隐私与安全性 → 录屏与系统录音」中开启 **「截图秒译」** 开关即可（全局快捷键基于 Carbon 事件接口，**无需**辅助功能权限）。

### 方式二：从源码一键编译安装

环境要求：macOS 14.0 (Sonoma) 及以上，已安装 Xcode Command Line Tools（`xcode-select --install`）。

```bash
# 1. 克隆仓库
git clone https://github.com/95409547-beep/JietuMiaoyi.git
cd JietuMiaoyi

# 2. 一键编译并安装至 /Applications/截图秒译.app
./build_and_install.sh

# （可选）打包生成 Universal 通用 .dmg 安装镜像
./package_dmg.sh
```

---

## 快捷键与操作指南

| 操作 | 默认方式 | 说明 |
| :--- | :--- | :--- |
| **触发框选截图** | `Option + S`（`⌥S`） | 全局随时呼出框选（可在偏好设置中切换，备用快捷键 `⇧⌘2`）；长截图录制中再按一次可结束会话 |
| **确认翻译 / 长截图 / 图钉 / 复制** | `Enter`/`Space` · `L` · `P` · `C` | 框选松手后可点击浮动工具条或直接按单键触发；双击选区快速触发原位翻译 |
| **取消框选 / 关闭覆盖层或贴图** | `ESC` 键 · 右键 · 双击覆盖层 | 退出框选或关闭当前翻译覆盖层 / 已激活贴图（贴图同时支持 `⌘W`） |
| **透视对比原文** | **按住**工具条 `原文` | 按住透视查看原始画面，松开立刻恢复译文 |
| **复制全部译文** | 点击工具条 `复制` | 将全部译文一键复制至系统剪贴板 |
| **画布鼠标穿透** | 点击工具条 `穿透` | 画布区域支持点击/滚动穿透下层窗口，工具条保持可点，再点「已穿」即可恢复 |
| **贴图缩放与划选** | 滚轮缩放 · `⌘0` 重置 · 拖选 `⌘C` | 贴图支持 25%～400% 滚轮缩放，命中文字处可直接划选复制，空白处一拖即走 |

---

## 项目结构

```text
.
├── Sources/
│   ├── AppMain.swift                  # 应用入口、单色矢量菜单栏图标与全局功能分发
│   ├── HotKeyManager.swift            # Carbon 全局热键注册与管理（免辅助功能权限）
│   ├── ScreenCaptureSelection.swift   # ScreenCaptureKit 屏幕定格、选区交互与浮动动作工具条
│   ├── OCRAndParagraphEngine.swift    # Vision 离线 OCR（多语种自动兜底）与自然段落合并引擎
│   ├── MultiSourceTranslator.swift    # 多源并发竞速翻译引擎（连接复用 + 熔断保护 + 限流兜底）
│   ├── OverlayToolbarComponents.swift # 原位覆盖层统一线性矢量图标、毛玻璃胶囊与按钮组件
│   ├── InPlaceOverlayWindow.swift     # 背景采样无痕擦除、排版缓存与独立不穿透悬浮工具条
│   ├── PinnedImageWindow.swift        # 图钉置顶贴图窗口（VisionKit 实况文本 + 滚轮缩放）
│   ├── LongScreenshotStitcher.swift   # Actor 并发安全垂直滚动长图拼接算法与紧凑位图裁切
│   ├── LongScreenshotSession.swift    # 长截图实时录制会话、穿透边框、侧边预览与控制条 UI
│   └── SettingsWindow.swift           # 原生 Auto Layout 偏好设置面板与开机自启管理
├── build_and_install.sh               # 本地一键构建图标、签名并安装至 /Applications
├── package_dmg.sh                     # 构建 arm64 + x86_64 通用二进制并打包标准 .dmg 安装包
└── LICENSE                            # MIT 开源许可证
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 免费开源，欢迎自由使用、修改与分享。
