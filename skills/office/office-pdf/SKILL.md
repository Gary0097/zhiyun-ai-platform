---
name: office-pdf
description: "PDF 读取识别（文本/表格提取）、合并拆分、加密水印、生成与转换。触发：PDF、提取表格、拆分合并、加水印、转Word。"
metadata:
  version: "1.8.0"
  qwenpaw:
    emoji: "📑"
---

# 办公技能 · PDF 文件

## 1. 逐页读取

用本地入口抽取原生文字，同时识别扫描页和混合页中的图片区域：

```sh
python -I -m aios_documents "输入.pdf" "可追溯结果.json"
```

可将新输出文件名设为 .md、.docx 或 .xlsx。核对结果的页码、坐标和置信度。文件已加密时，使用用户提供的密码在本地解密副本后再读取。若输出需要还原表格结构，按下一节逐页提取并复核。

## 2. 文本与表格提取

- **整篇文本**：逐页 `extract_text()`，按页标注（`## 第 N 页`），保留页码以便引用核对；
- **表格**：`page.extract_tables()`；多页表格逐页提取后合并，注意核对列数一致，
  表头跨页时只保留一次；
- **图片**：`page.images` 拿到坐标后导出，文件名 `页码_序号.png`；
- **大文件**（>100 页）：先报告总页数与预计耗时，提取结果分批落盘（JSON/CSV），
  不要一次性塞进对话。

## 3. 页面操作（pypdf）

```python
from pypdf import PdfReader, PdfWriter
# 合并
w = PdfWriter()
for f in ["a.pdf", "b.pdf"]:
    for p in PdfReader(f).pages: w.add_page(p)
w.write("合并.pdf")
# 拆分（第 2-5 页）/ 旋转 / 加密
w2 = PdfWriter(); [w2.add_page(PdfReader("a.pdf").pages[i]) for i in range(1, 5)]
w2.write("拆分_2-5页.pdf")
w3 = PdfWriter(); w3.append("a.pdf"); w3.encrypt("用户提供的密码"); w3.write("加密.pdf")
```

- 用户原件**只读**：一切产物写新文件（`原名_合并.pdf` 等），不覆盖原件。

## 4. 生成 PDF（按复杂度选路线）

1. **简单生成**（合同、清单、报告类直排文档）：`fpdf2` 从零生成；
   中文字体必须嵌入本机已有字体（如 `C:/Windows/Fonts/msyh.ttc` 思源黑体），
   否则中文变方块。
2. **复杂排版**：先用 `office-word`/`office-ppt` 生成，再由 LibreOffice 转 PDF：
   `soffice --headless --convert-to pdf 文件.docx`（转换后抽查首页与总页数）。
3. **网页/长文转 PDF**：先整理为干净的 HTML/Markdown，再走路线 2。

## 5. 转换为其他格式

- PDF → Word：文本+表格提取（路线 §2）后由 `office-word` 重建 docx，
  **告知用户**复杂版式（多栏、脚注、精确分栏）只能近似还原；
- PDF → Markdown：按"标题/段落/表格"结构化输出；结合页码和原图逐项复核公式与复杂版面；
- PDF → 图片：使用已预装的 `pypdfium2` 渲染整页；Pillow 本身不能解码 PDF，
  不要依赖机器偶然安装的 Ghostscript。逐页保存并关闭资源：

  ```python
  import pypdfium2 as pdfium
  with pdfium.PdfDocument("文件.pdf") as pdf:
      for i in range(len(pdf)):
          page = pdf[i]
          bitmap = page.render(scale=200/72)
          bitmap.to_pil().save(f"第{i+1}页.png")
          bitmap.close()
          page.close()
  ```

## 6. 交付前检查单

- [ ] 已判断 PDF 类型，扫描件走了 office-ocr；
- [ ] 提取的数字做了抽样核对（随机抽 3 处与原文对照）；
- [ ] 表格列对齐、表头无重复；产物是新文件，原件未动；
- [ ] 加密/水印操作使用的是用户提供的密码，未在日志/回复中回显明文密码；
- [ ] 大文件处理有进度汇报。

## 相关技能

- `office-ocr`：扫描件、图片型 PDF、公式的识别；
- `office-excel`：提取的表格转规范 xlsx；
- `office-word`：提取内容重建可编辑文档；
- `office-file-reader`：非 PDF 文件的通用读取入口。
