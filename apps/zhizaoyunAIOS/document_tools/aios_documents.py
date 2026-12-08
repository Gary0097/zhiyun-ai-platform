"""Read a document locally and write an editable transcript with source locations."""
import argparse
import json
import os
import sys
from math import ceil, floor
from pathlib import Path
from tempfile import NamedTemporaryFile

from PIL import Image, ImageDraw, ImageOps


class LocalOCR:
    def __init__(self):
        self.engine = None

    def __call__(self, image, left=0, top=0, scale_x=1, scale_y=1):
        if self.engine is None:
            from rapidocr_onnxruntime import RapidOCR
            self.engine = RapidOCR(intra_op_num_threads=2, inter_op_num_threads=1)
        import numpy as np
        # RapidOCR accepts a NumPy array in OpenCV BGR channel order.
        rgb = np.asarray(image.convert("RGB"))
        rows, _ = self.engine(np.ascontiguousarray(rgb[:, :, ::-1]))
        blocks = []
        for vertices, text, score in rows or []:
            x, y = zip(*vertices)
            bbox = [left + min(x) / scale_x, top + min(y) / scale_y,
                    left + max(x) / scale_x, top + max(y) / scale_y]
            blocks.append({"text": text, "method": "ocr", "bbox": rounded(bbox),
                           "confidence": round(float(score), 4), "review": float(score) < 0.8})
        return blocks


def rounded(values):
    return [round(float(v), 3) for v in values]


def intersect(a, b):
    box = (max(a[0], b[0]), max(a[1], b[1]), min(a[2], b[2]), min(a[3], b[3]))
    return box if box[2] > box[0] and box[3] > box[1] else None


def crop_regions(page, bounds, native):
    if not native:
        return [bounds]
    # The same PDF image can be reused with different transforms. Use its displayed
    # bounds, and render the visible page rather than extracting the raw bitmap.
    regions = set()
    for image in page.images:
        region = intersect((image["x0"], image["top"], image["x1"], image["bottom"]), bounds)
        if region:
            regions.add(region)
    return sorted(regions)


def _line_centres(mask):
    import numpy as np
    indices = np.flatnonzero(mask)
    runs = np.split(indices, np.flatnonzero(np.diff(indices) > 1) + 1)
    return [int((run[0] + run[-1]) // 2) for run in runs if len(run)]


def ruled_tables(image, blocks, left=0, top=0, sx=1, sy=1):
    """Recover rectangular ruled cells. Treat unruled text as evidence only."""
    from bisect import bisect_right
    import cv2
    import numpy as np
    # OCR is run at input resolution. Only line detection uses a reduced copy.
    ratio = min(1, 1800 / max(image.size))
    gray = image.convert("L")
    if ratio < 1:
        gray = gray.resize((max(1, round(gray.width * ratio)), max(1, round(gray.height * ratio))))
    pixels = np.asarray(gray)
    _, ink = cv2.threshold(pixels, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
    horizontal = cv2.morphologyEx(ink, cv2.MORPH_OPEN, np.ones((1, max(18, gray.width // 32)), np.uint8))
    vertical = cv2.morphologyEx(ink, cv2.MORPH_OPEN, np.ones((max(14, gray.height // 30), 1), np.uint8))
    contours, _ = cv2.findContours(horizontal | vertical, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    tables = []
    for contour in contours:
        x, y, w, h = cv2.boundingRect(contour)
        if w < 50 or h < 30:
            continue
        xs = [x + i for i in _line_centres(np.count_nonzero(vertical[y:y+h, x:x+w], axis=0) >= h * .9)]
        ys = [y + i for i in _line_centres(np.count_nonzero(horizontal[y:y+h, x:x+w], axis=1) >= w * .9)]
        if len(xs) < 3 or len(ys) < 3 or (len(xs)-1) * (len(ys)-1) > 20000:
            continue
        rows = [["" for _ in xs[1:]] for _ in ys[1:]]
        unassigned = 0
        for block in blocks:
            box = block.get("bbox")
            if not box:
                continue
            bx0, by0 = (box[0]-left)*sx*ratio, (box[1]-top)*sy*ratio
            bx1, by1 = (box[2]-left)*sx*ratio, (box[3]-top)*sy*ratio
            c = bisect_right(xs, (bx0+bx1)/2)-1
            r = bisect_right(ys, (by0+by1)/2)-1
            if not (0 <= c < len(xs)-1 and 0 <= r < len(ys)-1):
                continue
            overlap = intersect((bx0, by0, bx1, by1), (xs[c], ys[r], xs[c+1], ys[r+1]))
            if not overlap or (overlap[2]-overlap[0])*(overlap[3]-overlap[1]) < .8*(bx1-bx0)*(by1-by0):
                unassigned += 1
                continue
            rows[r][c] = (rows[r][c] + " " + block["text"]).strip()
        tables.append({"method": "ruled-grid", "bbox": rounded((left+xs[0]/ratio/sx, top+ys[0]/ratio/sy,
                       left+xs[-1]/ratio/sx, top+ys[-1]/ratio/sy)), "rows": rows,
                       "unassigned_blocks": unassigned, "review": True})
    return sorted(tables, key=lambda t: (t["bbox"][1], t["bbox"][0]))


def read_pdf(path, ocr):
    import pdfplumber
    pages = []
    with pdfplumber.open(path) as pdf:
        for original in pdf.pages:
            bounds = intersect(original.cropbox, original.mediabox)
            if not bounds:
                raise ValueError(f"第 {original.page_number} 页没有可显示的页面范围")
            page = original.crop(bounds)
            x0, y0, x1, y1 = bounds
            width, height = x1 - x0, y1 - y0
            words = page.dedupe_chars().extract_words()
            blocks = [{"text": w["text"], "method": "native",
                       "bbox": rounded((w["x0"]-x0, w["top"]-y0, w["x1"]-x0, w["bottom"]-y0))}
                      for w in words if w["text"].strip()]
            tables = []
            if blocks and page.horizontal_edges and page.vertical_edges:
                for table in page.find_tables():
                    tx0, ty0, tx1, ty1 = table.bbox
                    rows = table.extract()
                    if any(cell for row in rows for cell in row):
                        tables.append({"method": "native-grid", "bbox": rounded((tx0-x0, ty0-y0, tx1-x0, ty1-y0)),
                                       "rows": rows, "review": True})
            regions = crop_regions(page, bounds, blocks)
            if regions:
                dpi = min(200, 72 * 3600 / max(width, height))
                with page.to_image(resolution=dpi, antialias=True).original as raster:
                    sx, sy = raster.width / width, raster.height / height
                    canvas = ImageDraw.Draw(raster)

                    def pixels(left, top, right, bottom):
                        return (max(0, floor(left*sx)), max(0, floor(top*sy)),
                                min(raster.width, ceil(right*sx)), min(raster.height, ceil(bottom*sy)))

                    # Mask text already represented by the native layer. Overlapping
                    # image regions are also consumed once to avoid duplicate lines.
                    for block in blocks:
                        canvas.rectangle(pixels(*block["bbox"]), fill="white")
                    for left, top, right, bottom in regions:
                        crop = pixels(left-x0, top-y0, right-x0, bottom-y0)
                        if crop[2] <= crop[0] or crop[3] <= crop[1]:
                            continue
                        with raster.crop(crop) as image:
                            clip_x, clip_y = crop[0] / sx, crop[1] / sy
                            recognized = ocr(image, clip_x, clip_y, sx, sy)
                            blocks.extend(recognized)
                            tables.extend(ruled_tables(image, blocks, clip_x, clip_y, sx, sy))
                        canvas.rectangle(crop, fill="white")
            blocks.sort(key=lambda b: (round(b["bbox"][1] / 3), b["bbox"][0]))
            pages.append({"location": f"第 {original.page_number} 页", "unit": "pt",
                          "size": rounded((width, height)), "blocks": blocks, "tables": tables})
            page.close()
            original.close()
    return pages


def read_images(path, ocr):
    pages = []
    with Image.open(path) as source:
        for index in range(getattr(source, "n_frames", 1)):
            source.seek(index)
            with ImageOps.exif_transpose(source) as page:
                blocks = ocr(page)
                pages.append({"location": f"第 {index + 1} 帧", "unit": "px",
                              "size": list(page.size), "blocks": blocks, "tables": ruled_tables(page, blocks)})
    return pages


def text_block(text, location=None):
    result = {"text": str(text), "method": "native"}
    if location:
        result["location"] = location
    return result


def read_docx(path):
    from docx import Document
    from docx.table import Table
    from docx.text.paragraph import Paragraph
    from docx.oxml.text.paragraph import CT_P
    from docx.oxml.table import CT_Tbl
    document = Document(path)
    blocks = []
    for n, child in enumerate(document.element.body, 1):
        if isinstance(child, CT_P):
            text = Paragraph(child, document).text
            if text.strip():
                blocks.append(text_block(text, f"段落 {n}"))
        elif isinstance(child, CT_Tbl):
            for i, row in enumerate(Table(child, document).rows, 1):
                blocks.append(text_block(" | ".join(cell.text for cell in row.cells), f"表格 {n} 行 {i}"))
    return [{"location": "正文", "blocks": blocks}]


def read_xlsx(path):
    from openpyxl import load_workbook
    book = load_workbook(path, read_only=True, data_only=False, keep_links=False)
    try:
        pages = []
        for sheet in book:
            blocks = []
            for row in sheet.iter_rows():
                for cell in row:
                    if cell.value is not None:
                        blocks.append(text_block(cell.value, cell.coordinate))
            pages.append({"location": sheet.title, "blocks": blocks})
        return pages
    finally:
        book.close()


def read_pptx(path):
    from pptx import Presentation
    from pptx.enum.shapes import MSO_SHAPE_TYPE
    def texts(shapes):
        for shape in shapes:
            if shape.shape_type == MSO_SHAPE_TYPE.GROUP:
                yield from texts(shape.shapes)
            elif shape.has_table:
                for i, row in enumerate(shape.table.rows, 1):
                    yield text_block(" | ".join(cell.text for cell in row.cells), f"{shape.name} 行 {i}")
            elif shape.has_text_frame and shape.text.strip():
                yield text_block(shape.text, shape.name)
    return [{"location": f"幻灯片 {i}", "blocks": list(texts(slide.shapes))}
            for i, slide in enumerate(Presentation(path).slides, 1)]


def extract(path, ocr=None):
    ext = path.suffix.lower()
    ocr = ocr if ocr is not None else LocalOCR()
    if ext == ".pdf":
        pages = read_pdf(path, ocr)
    elif ext in {".png", ".jpg", ".jpeg", ".bmp", ".tif", ".tiff", ".webp"}:
        pages = read_images(path, ocr)
    elif ext == ".docx":
        pages = read_docx(path)
    elif ext in {".xlsx", ".xlsm"}:
        pages = read_xlsx(path)
    elif ext == ".pptx":
        pages = read_pptx(path)
    else:
        raise ValueError("支持 PDF、图片、DOCX、XLSX、XLSM、PPTX；旧 Office 格式请先转换副本")
    return {"schema": 1, "source": path.name, "coordinates": "top-left", "pages": pages}


def lines(page):
    # Join adjacent native words on one PDF line. Retain per-word boxes in JSON.
    row, previous = [], None
    for block in page["blocks"]:
        box = block.get("bbox")
        inline = (box and previous and block["method"] == "native" and
                  abs(box[1] - previous[1]) <= max(1, (box[3]-box[1]) * .4))
        if row and not inline:
            yield " ".join(row)
            row = []
        text = ("[待复核] " if block.get("review") else "") + block["text"]
        row.append(f"{block['location']}　{text}" if "location" in block else text)
        previous = box if block["method"] == "native" else None
    if row:
        yield " ".join(row)


def export(report, suffix, stream):
    if suffix == ".json":
        stream.write(json.dumps(report, ensure_ascii=False, indent=2).encode("utf-8"))
    elif suffix in {".txt", ".md"}:
        for page in report["pages"]:
            stream.write(("\n".join([page["location"], *lines(page)]) + "\n\n").encode("utf-8"))
    elif suffix == ".docx":
        from docx import Document
        doc = Document()
        doc.add_heading(report["source"], 0)
        for page in report["pages"]:
            doc.add_heading(page["location"], 1)
            for line in lines(page):
                doc.add_paragraph(line)
        doc.save(stream)
    elif suffix == ".xlsx":
        from openpyxl import Workbook
        from openpyxl.cell import WriteOnlyCell
        book = Workbook(write_only=True)
        sheet = book.create_sheet("提取结果")
        sheet.append(["来源", "页或工作表", "位置", "文本", "识别方式", "置信度", "需复核"])
        def append_literal(destination, values):
            cells = []
            for value in values:
                cell = WriteOnlyCell(destination, value=value)
                if isinstance(value, str):
                    cell.data_type = "s"
                cells.append(cell)
            destination.append(cells)

        table_count = 0
        for page in report["pages"]:
            for b in page["blocks"]:
                # Keep user-controlled strings literal, including formulas and leading zeros.
                row = [report["source"], page["location"], b.get("location") or str(b.get("bbox", "")),
                       b["text"], b["method"], b.get("confidence"), b.get("review", False)]
                append_literal(sheet, row)
            for table in page.get("tables", []):
                table_count += 1
                grid = book.create_sheet(f"表格{table_count}")
                append_literal(grid, [report["source"], page["location"], str(table["bbox"]), "待复核"])
                for values in table["rows"]:
                    append_literal(grid, values)
        book.save(stream)
    elif suffix == ".pptx":
        from pptx import Presentation
        from pptx.util import Inches, Pt
        from unicodedata import east_asian_width
        slides = Presentation()
        slides.slide_width, slides.slide_height = Inches(13.33), Inches(7.5)
        for page in report["pages"]:
            # Split by visual width as well as line count so a long Chinese
            # paragraph remains editable without running below the slide.
            wrapped = []
            for text in lines(page):
                for paragraph in text.splitlines():
                    row, width = "", 0
                    for char in paragraph:
                        char_width = 2 if east_asian_width(char) in ("F", "W") else 1
                        if width + char_width > 58:
                            wrapped.append(row)
                            row, width = "", 0
                        row += char
                        width += char_width
                    wrapped.append(row)
            for start in range(0, max(1, len(wrapped)), 9):
                slide = slides.slides.add_slide(slides.slide_layouts[6])
                title = slide.shapes.add_textbox(Inches(.7), Inches(.4), Inches(11.8), Inches(.7))
                label = title.text_frame.paragraphs[0]
                label.text = page["location"] + (" · 续" if start else "")
                label.font.size = Pt(28)
                body = slide.shapes.add_textbox(Inches(.7), Inches(1.3), Inches(11.8), Inches(5.7))
                for i, line in enumerate(wrapped[start:start + 9]):
                    paragraph = body.text_frame.add_paragraph() if i else body.text_frame.paragraphs[0]
                    paragraph.text = line
                    paragraph.font.size = Pt(19)
                    paragraph.space_after = Pt(5)
        slides.save(stream)
    else:
        raise ValueError("输出支持 JSON、TXT、MD、DOCX、XLSX 或 PPTX")


def process(source, target):
    if source.resolve() == target.resolve() or os.path.lexists(target):
        raise FileExistsError(f"请使用新的输出文件名：{target.name}")
    report = extract(source)
    with NamedTemporaryFile(dir=target.parent, prefix=".aios-doc-", delete=False) as handle:
        stage = Path(handle.name)
    try:
        with stage.open("wb") as output:
            export(report, target.suffix.lower(), output)
        # Copy into an exclusively created destination. Never replace a competing
        # writer or the input. Publish by hardlink when the filesystem supports it.
        try:
            if os.name == "nt":
                os.rename(stage, target)  # Windows rename fails if the destination exists.
            else:
                os.link(stage, target)
        except FileExistsError:
            raise
        except OSError:
            import shutil
            with target.open("xb") as output:
                try:
                    with stage.open("rb") as content:
                        shutil.copyfileobj(content, output)
                except Exception:
                    output.close()
                    target.unlink(missing_ok=True)
                    raise
    finally:
        stage.unlink(missing_ok=True)
    return len(report["pages"])


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("input", type=Path)
    cli.add_argument("output", type=Path)
    args = cli.parse_args()
    try:
        pages = process(args.input, args.output)
    except Exception as exc:
        cli.exit(1, f"识别失败：{exc}\n")
    print(f"{pages} 个页面或工作表 → {args.output.name}")


if __name__ == "__main__":
    main()
