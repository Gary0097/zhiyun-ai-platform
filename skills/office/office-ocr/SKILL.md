---
name: office-ocr
description: "本地识别图片、多帧 TIFF、扫描 PDF 和混合页中的文字，输出可溯源 JSON 或可编辑 Word、Excel。"
metadata:
  version: "1.8.0"
  qwenpaw:
    emoji: "🔍"
---

# 办公技能 · 图文档识别

使用当前工作区所属的 AIOS Python 运行环境。输入取自用户选择的本地文件，输出写到工作区的新文件。安装包提供 RapidOCR、中文和英文识别权重以及 PDF 渲染库，处理过程中不会上传文件。

```sh
python -I -m aios_documents "入库单.pdf" "入库单_识别.json"
python -I -m aios_documents "扫描单.tiff" "扫描单_识别.xlsx"
```

Windows 离线包的本技能目录下有中文培训样件 `assets/training-delivery.png`，单号 DEMO-001。可以将样件复制到工作区练习识别。

Windows 单机和 Hub 均使用该入口。如果提示缺模块，检查所用解释器是否属于当前实例，仍缺失时使用原安装介质的修复入口。

- 原生文字 PDF 直接抽取文字。扫描页渲染后逐页识别。混合页提取原生文字，对图片区域补识别。图片可以是 PNG、JPEG、BMP、WebP 或多帧 TIFF。
- 输出支持 JSON、TXT、Markdown、DOCX、XLSX、PPTX。JSON 保留来源、页或帧号、左上角坐标和 OCR 置信度。PDF 坐标单位为点，图片为按 EXIF 校正方向后的像素。
- Excel 首张工作表保留可编辑的识别明细。有清晰矩形网格的表格按原行列导出到独立工作表，附来源页和范围；跨列、合并单元格和无框表以原图复核。按客户模板制表时，用明细及原图核对列名、数量、单价、币种、前导零和跨页续行，再交给 office-excel 写入业务表格。
- 将低置信文字标记为待复核。复杂版式、公式、印章遮挡或手写区域应回看原件，缺失值保持为空。文档含加密、受损或当前工具不支持的特性时，报告具体原因。
- 已配置外部文档解析服务且用户明确授权上传时，可用它补充复杂版面解析。断网时交付本地识别结果，注明需要人工核对的位置。
