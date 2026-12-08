"""Build the offline receipt and reconciliation workbook from fictional values."""
import argparse
from datetime import datetime
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

ROWS = (("00752", 10, 8.50), ("00861", 20, 4.25))
SAMPLE = "office-ocr/assets/training-delivery.png"
TEMPLATE = "office-excel/assets/delivery-reconciliation.xlsx"


def receipt(path, font_path):
    from PIL import Image, ImageDraw, ImageFont
    img = Image.new("RGB", (1280, 580), "white")
    ink = ImageDraw.Draw(img)
    def label(x, y, text, size, color="#152e3c"):
        face = ImageFont.truetype(str(font_path), size)
        try:
            face.set_variation_by_name("Regular")
        except (OSError, ValueError):  # Static fonts do not expose variation names.
            pass
        ink.text((x, y), text, fill=color, font=face)
    label(55, 20, "送货单", 58)
    label(57, 110, "单号  DEMO-001", 34)
    label(765, 113, "培训样件 · 虚构数据", 30)
    xs, ys = (55, 387, 570, 880, 1225), (205, 285, 365, 445)
    for x in xs:
        ink.line((x, ys[0], x, ys[-1]), fill="#20333b", width=3)
    for y in ys:
        ink.line((xs[0], y, xs[-1], y), fill="#20333b", width=3)
    cells = [("物料编码", "数量", "单价（元）", "金额（元）")]
    cells.extend((code, str(qty), f"{unit:.2f}", f"{qty*unit:.2f}") for code, qty, unit in ROWS)
    for y, row in zip(ys, cells):
        for x, value in zip(xs, row):
            label(x+24, y+11, value, 38)
    label(62, 469, "合计  170.00 元", 39)
    img.save(path, format="PNG", optimize=False)


def template(path):
    import xlsxwriter
    with xlsxwriter.Workbook(str(path)) as book:
        book.set_properties({"title": "送货对账模板", "author": "智造云 AIOS",
                             "created": datetime(2026, 1, 1)})
        ws = book.add_worksheet("送货对账")
        def fmt(**values):
            return book.add_format({"font_name": "Noto Sans SC", "font_size": 10,
                                    "valign": "vcenter", **values})
        title = fmt(font_size=20, bold=True, font_color="#163844", bottom=2, bottom_color="#136E70")
        note = fmt(font_color="#415562")
        header = fmt(bold=True, font_color="white", bg_color="#235461")
        text = fmt(font_color="#1C548D", num_format="@")
        number = fmt(font_color="#1C548D", num_format="0")
        amount = fmt(font_color="#1C548D", num_format="#,##0.00")
        calc = fmt(num_format="#,##0.00")
        subtotal = fmt(bold=True, top=1, top_color="#136E70", num_format="#,##0.00")
        ws.hide_gridlines(2)
        ws.set_column("A:A", 3)
        for col, width in zip("BCDEFG", (19, 17, 19, 19, 20, 29)):
            ws.set_column(f"{col}:{col}", width)
        ws.merge_range("B2:G2", "送货对账", title)
        ws.set_row(1, 37)
        ws.merge_range("B3:G3", "示例来源：随包培训送货单 DEMO-001。物料编码按文本保存，金额单位为人民币元。", note)
        ws.merge_range("B4:G4", "复制模板后填写蓝色单元格。新增物料时在合计行上方插入明细，并复核汇总范围。", note)
        ws.set_row(2, 24)
        ws.set_row(3, 24)
        ws.write_row("B6", ("物料编码", "数量", "单价（元）", "金额（元）", "单号", "复核记录"), header)
        ws.set_row(5, 24)
        for n, (code, qty, unit) in enumerate(ROWS, 7):
            ws.write_string(f"B{n}", code, text)
            ws.write_number(f"C{n}", qty, number)
            ws.write_number(f"D{n}", unit, amount)
            ws.write_formula(f"E{n}", f"=ROUND(C{n}*D{n},2)", calc, round(qty*unit, 2))
            ws.write_string(f"F{n}", "DEMO-001", text)
            ws.write_blank(f"G{n}", None, text)
            ws.set_row(n-1, 22)
        ws.write("B9", "合计", subtotal)
        ws.write_formula("E9", "=SUM(E7:E8)", subtotal, sum(qty*unit for _, qty, unit in ROWS))
        ws.set_row(8, 25)
        ws.freeze_panes(6, 1)
        ws.set_landscape()
        ws.fit_to_pages(1, 1)
        ws.print_area("B2:G9")


def generate(root, font):
    pack = root / "skills/office"
    for rel in (SAMPLE, TEMPLATE):
        (pack / rel).parent.mkdir(parents=True, exist_ok=True)
    receipt(pack / SAMPLE, font)
    template(pack / TEMPLATE)
    manifest = {"schema": 1, "source": "智造云 AIOS 原创培训样件，使用虚构业务数据",
                "files": {rel: sha256((pack / rel).read_bytes()).hexdigest() for rel in (SAMPLE, TEMPLATE)}}
    (pack / "office-samples.json").write_bytes((json.dumps(manifest, indent=2, ensure_ascii=False)+"\n").encode("utf-8"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--font", required=True, type=Path)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--wheels", type=Path, help="Use Pillow and XlsxWriter from the verified Windows wheelhouse")
    source.add_argument("--worker-modules", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if not args.wheels:
        if args.worker_modules:
            sys.path.insert(0, str(args.worker_modules))
        generate(args.output, args.font)
        return

    # Windows keeps imported native modules locked until their process exits.
    # Only the worker imports Pillow, so even a failed build can clean its wheel files.
    with TemporaryDirectory(prefix="aios-office-samples-") as temp:
        for prefix in ("pillow", "xlsxwriter"):
            candidates = [p for p in args.wheels.iterdir() if p.name.lower().startswith(prefix+"-") and p.suffix == ".whl"]
            if len(candidates) != 1:
                parser.exit(1, f"Expected one verified {prefix} wheel\n")
            with ZipFile(candidates[0]) as wheel:
                wheel.extractall(temp)
        subprocess.run([sys.executable, "-I", "-S", str(Path(__file__).resolve()),
                        "--worker-modules", temp, "--output", str(args.output),
                        "--font", str(args.font)], check=True)


if __name__ == "__main__":
    main()
