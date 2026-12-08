# 智造云 AIOS

基于 **QwenPaw 2.3.0.post1 + QwenPaw Hub 首包基线** 的智造云品牌发行版：开箱即用的企业智能体操作系统。

> 产品定义：[`docs/product/PRD-V7.0-AIOS-2.2.0.md`](docs/product/PRD-V7.0-AIOS-2.2.0.md)

## AIOS 办公版（aios-office 分支）

`aios-office` 是独立办公分支：在标准形态之上预置**办公专属默认技能包**（参考 ZCode 办公模式），
启动即默认启用，无需手动配置——

**PPT（office-ppt）、EXCEL（office-excel）、WORD（office-word）、PDF 识别（office-pdf）、
OCR（office-ocr）、文件读取（office-file-reader）、电脑操作（office-computer）、
浏览器操控（office-browser）、搜图（office-image-search）、查资料（office-research）、
制作内容（office-content）**；Windows 办公依赖在安装阶段预装，启动时不再安装或下载；Linux 保留启动期供给。

一键完整下载使用（详见 [`docs/product/office-skill-pack.md`](docs/product/office-skill-pack.md)）：

- **已发布 Windows 离线包**：[Release `aios-office-v1.6.1`](https://github.com/Gary0097/zhiyun-ai-platform/releases/tag/aios-office-v1.6.1)——包含 LibreOffice、Node、Python 和办公依赖，双击 EXE 安装。该已发布安装包基于 2.2.2。本分支开发 1.8.0；正式安装包以对应构建和实机验收为准。

```cmd
git clone -b aios-office https://github.com/Gary0097/zhiyun-ai-platform.git
cd zhiyun-ai-platform
install-oneclick.cmd
```

免 Git 用户也可下载 `https://github.com/Gary0097/zhiyun-ai-platform/archive/refs/heads/aios-office.zip`，
解压后运行 `install-oneclick.cmd`（Linux 为 `install-oneclick.sh`）。

如果原来有智能体使用 Codex 或 Qoder 后端，QwenPaw 2.3 将它们移到了独立插件。管理员可在原工作区设置 `QWENPAW_WORKING_DIR` 后，用新版本的 `qwenpaw plugin migrate-legacy-harnesses --plugin-dir <本地插件目录> --dry-run` 检查受影响的智能体。备齐报告列出的插件包和依赖后，将 `--dry-run` 改为 `--apply`，完成迁移后重启服务。

## 品牌层插件（#126）

品牌化的主体已迁移为官方前端扩展插件 `plugins/aios-brand`（顶栏 Logo 槽位、帮助中心路由与菜单、蓝绿主题、隐藏外链入口），
启动器在服务拉起前用 `qwenpaw plugin install --force` 安装/更新，QwenPaw 运行时升级不需要重建品牌层。
控制台**文案**品牌化仍由 `patch-console-ui.mjs` 兜底（宿主 i18n 在 bundle 内，无官方覆盖点），属已知残留限制。

## 品牌与外观自定义

控制台的品牌（Logo、主题色、登录页封面）在每次启动时由 `apps/zhizaoyunAIOS/scripts/patch-console-ui.mjs`
应用到 QwenPaw 控制台。默认使用仓库 `branding/` 下的灵泽万川资产；终端用户可在
安装目录内的品牌目录（`apps/zhizaoyunAIOS/workspace/branding/`——启动器通过 QWENPAW_WORKING_DIR 指定工作区）放置以下文件进行整机自定义，重启服务后生效：

- `logo.json` — 自定义 Logo：`{"path": "<安装目录>/apps/zhizaoyunAIOS/workspace/branding/my-logo.png", "mime": "image/png"}`
  （替换 favicon、启动页、登录页与聊天头像全部默认 Logo）；
- `theme.json` — 自定义主题与封面：
  `{"primary": "#0086AD", "primaryHover": "#00A3C4", "primaryActive": "#00688A", "loginLogoHeight": 88, "loginBg": "cover.jpg"}`
  （`loginBg` 为 branding 目录内任意 jpg/png，替换登录页背景渐变为封面图）。

## 项目介绍

智造云 AIOS 办公版 1.8.0 是一台"智造云牌"的 QwenPaw 智能体计算机：

- **原版内核**：QwenPaw 2.3.0.post1 首包基线（智能体运行时 + 控制台 + Agent 容器），后续使用独立签名组件通道升级
- **原生登录**：单机用 QwenPaw 原生认证（首个用户控制台注册）；多用户用 QwenPaw Hub 账号体系
- **模型凭据保险库**：原生 Hub 按个人租户加密保存凭据，并注入该租户的运行环境。管理员录入的凭据不会自动共享给员工；PRD 中的管理员统一供给与员工零接触密钥流程尚未验收，见 #138。
- **智造云品牌**：控制台与 Hub 界面全套"智造云 AIOS"标识与齿轮 Logo
- **无捆绑业务应用**：应用体系与系统解耦，独立交付、可选加装（历史 19 个业务应用见各应用仓库）
- **数据留在本机**：工作区、数据库、凭据全部保存在安装目录（云端模型的对话内容会发送给所选供应商，机密场景请用 Ollama/LM Studio 本地模型）

## 快速运行

### 单机模式（端口 8088）

```cmd
:: 首次：安装运行环境（需 Node.js 20+）
install-oneclick.cmd

:: 之后：启动
start-ai-os.cmd
```

打开 http://127.0.0.1:8088 → 注册首个登录账号 → 设置 → 模型 配置供应商 → 开始对话。

### Hub 多用户模式（端口 8000，推荐团队使用）

```cmd
start-hub.cmd   :: 首次自动安装 Hub 环境（QwenPaw Hub 与单机运行时使用相同版本）
> Local 运行环境前置要求：Windows 需以管理员身份运行启动器（AppContainer 隔离）；Linux 需安装 Bubblewrap（`apt install bubblewrap`）。启动器会自动检测并提示。
```

1. 打开 http://127.0.0.1:8000 注册管理员（首个账号）
2. 管理界面「凭据管理」录入模型供应商 Key（如 `DASHSCOPE_API_KEY`）
3. 「用户管理」创建员工账号；关闭自助注册（`hub.yaml` → `registration.enabled: false`）
4. 员工访问 `http://<服务器IP>:8000` 登录，直接选择模型使用

## 架构

```
智造云 AIOS 办公版 1.8.0
├─ QwenPaw 2.3.0.post1（工厂基线；快照 apps/zhizaoyunAIOS/qwenpaw.lock.json）
│  ├─ 单机控制台  http://127.0.0.1:8088（原生登录 QWENPAW_AUTH_ENABLED）
│  └─ QwenPaw Hub http://<host>:8000（多用户账号 + 凭据保险库集中管 Key）
├─ 品牌化 patch-console-ui.mjs（智造云 AIOS 文案 + branding/ 资产）
└─ 启动/安装脚本（Windows .cmd + Linux .sh 双平台）
```

本仓库只包含：启动器、品牌资产、安装脚本、文档与版本锁。
**不含任何业务应用**——应用以独立仓库存在，后续可选加装。

## 常用入口

| 命令 | 用途 |
| --- | --- |
| `start-ai-os.cmd/.sh` | 启动单机服务（8088） |
| `start-hub.cmd/.sh` | 启动多用户 Hub（8000，首次自动装环境） |
| `setup-ai-os.ps1/.sh` | 安装/修复单机运行环境 |
| `setup-hub.ps1/.sh` | 安装/修复 Hub 运行环境 |
| `diagnose-ai-os.cmd/.sh` | 启动诊断 |
| `node scripts/verify-release.mjs` | 发布门禁 |

## 文档

- [办公 1.8 安装、内核更新与扫描件识别](docs/operations/OFFICE-18-RUNTIME.md)
- 产品需求：[PRD V7.0（智造云 AIOS 办公版 1.8.0）](docs/product/PRD-V7.0-AIOS-2.2.0.md)
- 使用说明：[docs/user-manual](docs/user-manual/README.md)（v1.x 手册，参见对应版本发布记录）
- QwenPaw 官方文档：https://qwenpaw.agentscope.io/

## 国内镜像（Gitee）

仓库同步于 Gitee：`zhiyun-ai-platform`（发布渠道见 dist/ 与 Releases）。
