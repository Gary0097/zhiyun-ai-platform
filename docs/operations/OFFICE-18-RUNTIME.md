# 智造云 AIOS 办公版 1.8 安装与升级

Windows 10/11 x64 首包集成 QwenPaw 与 Hub 2.3.0.post1。单机和团队模式都使用同一套 11 项办公技能。安装包内含 Python、Node、LibreOffice、中文字体、OCR 模型及可离线安装的依赖。下载指定版本的 Windows 安装包后，先将 EXE 的 SHA-256 与同一份验收产物附带的摘要核对。

## 试用一份扫描送货单

安装目录中的 `skills/office/office-ocr/assets/training-delivery.png` 是一张虚构的中文送货单，可直接用于试跑。配套可编辑模板位于 `skills/office/office-excel/assets/delivery-reconciliation.xlsx`。样件包含物料编码 `00752`、`00861`，两行金额各为 85.00 元，合计 170.00 元。

1. 将送货单放进自己的工作区。在智造云对话里要求“识别这张送货单，保留物料编码前导零，列出数量与金额，输出可编辑的 Excel 并标出需要复核的内容”。使用 AI 对话需要已配置的模型，完全断网场景应选厂内模型。
2. 本地文件识别也可以独立执行。在安装目录中运行下面的命令，输入和输出路径替换为工作目录中的实际文件。工具逐页提取原生文字，对扫描页和混合页中的图片区域调用本机 OCR。JSON 会记录出处、置信度与复核标记。

```powershell
$python = '.\apps\zhizaoyunAIOS\runtime\zhizaoyunAIOS\venv\Scripts\python.exe'
& $python -I -m aios_documents '.\送货单.pdf' '.\送货单识别.xlsx'
& $python -I -m aios_documents '.\送货单.pdf' '.\送货单证据.json'
```

打开 Excel 查看原始识别明细与可恢复的表格。对模糊数字、复杂合并单元格、遮挡和无清晰网格的表格，以原页人工复核。Word、Excel 与 PPT 读写、渲染和转换可在本机执行。内网页面自动化需要可用的本机浏览器，公网检索和搜图需要相应网络连接。

## 内核怎样更新

办公发行号管理整套应用，内核有单独的发布序号。首包里的确切版本用于离线复装和审计。后续符合兼容策略的正式上游更新自动进入验证，客户机只接收智造云签名渠道上已放行的组件。后续更新不需要逐次重发办公安装包。

Windows 托盘的“检查内核更新”显示本机和候选版本；“导入离线内核更新”可选择带有签名清单的 U 盘目录。托盘的整套软件更新入口用于办公发行版。命令行从安装根目录执行：

```powershell
.\runtime-update.cmd -CheckOnly
.\runtime-update.cmd -Register -Channel stable -WindowStartHour 2
.\runtime-update.cmd -CheckOnly -BundleDirectory 'E:\AIOS-内核更新'
.\runtime-update.cmd -BundleDirectory 'E:\AIOS-内核更新'
```

在一台可以联网的 AIOS 电脑上，可直接导出已发布的内核到 U 盘。在安装根目录运行以下命令，将盘符换为实际位置。

```powershell
.\runtime-update.cmd -ExportUsb 'E:\' -Channel stable
```

命令在签名、文件大小与 SHA-256 校验通过后输出一个完整的子目录路径。到离线电脑的托盘中选择“导入离线内核更新”，选该子目录即可。导出试点更新时把 `stable` 换成 `pilot`，导入时确认窗口会显示“试点”。渠道尚无正式签名组件时，命令会报告原因。

计划任务在安装用户登录时运行，每六小时检查。示例设置的安装窗口为 02:00 至 04:00，按现场 Windows 本地时间执行。任务运行期间可以预下载，单机或 Hub 服务运行时会延期。保存工作并正常停止服务后，可以执行更新命令；下次启动也会尝试应用已缓存且签名仍有效的组件。没有可用发布渠道时，断网安装和现有内核可继续使用。

更新会校验产品范围、版本、组件序号、签名、文件大小与 SHA-256，记录正在替换的环境和数据快照。在安装中断后，下次启动或 `runtime-update.cmd -Recover` 会尝试恢复未提交的事务。涉及数据库迁移或外接工作区时，应保存同一时点的账号、密钥、工作区和 Hub 数据。更新器会报告无法自动快照的部署。

## 从 Codex 或 Qoder 后端迁移

2.3 起，原来使用 Codex 或 Qoder 的智能体需要对应的独立插件。先备份工作区、插件配置和凭据，并准备可信的离线插件及依赖。设置 `QWENPAW_WORKING_DIR` 为原工作区，用新内核的 `qwenpaw plugin migrate-legacy-harnesses --plugin-dir <离线插件目录> --dry-run` 查看报告。报告按插件列出受影响的智能体和原启用状态。依赖齐备后可改用 `--apply`，确认每项均已安装或已保留现有安装，再重启业务。

报告中出现 `provide-package`、`prepare-dependencies` 或 `not-prepared` 时，这个后端还不能使用。上游命令在缺包时仍能正常退出，须逐项检查结果。2.3.0.post1 在两个合成旧工作区上正确识别出 Codex 和 Qoder。缺包时，试运行和应用都保留了原配置、自定义字段及启用状态。客户此前使用的插件及其本地 CLI 需要另行准备。

## Office COM 审批

2.3.0.post1 的发行验收在自动审批、沙箱关闭的条件下，向内核策略提交包含 Office 类名的注释文本。Word、Excel、PowerPoint 和 Outlook 四类样本均命中 `TOOL_CMD_OFFICE_COM_AUTOMATION`，级别为 `CRITICAL`，决策为 `ASK`。该测试覆盖策略判定，未连接 Office、打开文档或运行自动化命令。[上游修复 #8048](https://github.com/agentscope-ai/QwenPaw/pull/8048)

## 发布运维

受保护的默认分支负责上游发现、Windows 验收和签名。开发分支可构建与测试，只有默认分支的受保护发布流程能推进正式渠道。首次启用需要已审核的代码合并和可用的生产签名环境，之后常规补丁自动跟进。内核支持范围见 `apps/zhizaoyunAIOS/runtime-policy.json`。USB 现场以本地拿到的已验证组件为准。

Windows 测试流水线将最终 EXE、SHA-256 和验收报告分开保存。交付时以指定提交的实装结果为准，构建成功本身只表明产生了候选二进制。
