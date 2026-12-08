"""Exercise the local extraction CLI using real images, PDFs and editable Office files."""
import argparse
import importlib.util
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from PIL import Image, ImageDraw, ImageFont
from docx import Document
from openpyxl import Workbook, load_workbook
from pptx import Presentation
from pypdf import PdfWriter
from pypdf.generic import (DecodedStreamObject, DictionaryObject, NameObject, NumberObject)

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "apps/zhizaoyunAIOS/document_tools/aios_documents.py"
parser = argparse.ArgumentParser()
parser.add_argument("--installed", action="store_true")
parser.add_argument("--cjk-font", type=Path, help="Font from the final installation for the Chinese receipt test")
parser.add_argument("--samples-root", type=Path, help="Existing staged payload when testing outside the installer")
OPTIONS = parser.parse_args()

if OPTIONS.installed:
    import aios_documents as docs
    assert Path(docs.__file__).resolve().is_relative_to(Path(sys.prefix).resolve())
else:
    spec = importlib.util.spec_from_file_location("aios_documents", SOURCE)
    docs = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(docs)


def image_with(text):
    image = Image.new("RGB", (760, 100), "white")
    font = ImageFont.load_default(size=56)
    ImageDraw.Draw(image).text((20, 12), text, fill="black", font=font)
    return image


def make_pdf(path):
    writer = PdfWriter()
    font = DictionaryObject({NameObject("/Type"): NameObject("/Font"), NameObject("/Subtype"): NameObject("/Type1"),
                             NameObject("/BaseFont"): NameObject("/Helvetica")})
    for i in range(3):
        page = writer.add_blank_page(width=400, height=240)
        resources, content = DictionaryObject(), b""
        if i != 1:
            resources[NameObject("/Font")] = DictionaryObject({NameObject("/F1"): writer._add_object(font)})
            content += b"BT /F1 14 Tf 24 190 Td (Native 00752) Tj ET\n"
        if i != 0:
            image = image_with("ITEM 12345")
            stream = DecodedStreamObject()
            stream.set_data(image.tobytes())
            stream.update({NameObject("/Type"): NameObject("/XObject"), NameObject("/Subtype"): NameObject("/Image"),
                           NameObject("/ColorSpace"): NameObject("/DeviceRGB"), NameObject("/BitsPerComponent"): NumberObject(8),
                           NameObject("/Width"): NumberObject(image.width), NameObject("/Height"): NumberObject(image.height)})
            resources[NameObject("/XObject")] = DictionaryObject({NameObject("/Im"): writer._add_object(stream)})
            content += b"q 350 0 0 46 20 100 cm /Im Do Q\n"
        page[NameObject("/Resources")] = resources
        stream = DecodedStreamObject()
        stream.set_data(content)
        page[NameObject("/Contents")] = writer._add_object(stream)
    writer.write(path)


class OfflineDocuments(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="aios office #")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_real_mixed_pdf_and_delivery(self):
        source = self.root / "采购 #50%.pdf"
        make_pdf(source)
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        target = self.root / "结果.json"
        prefix = [sys.executable, "-I", "-m", "aios_documents"] if OPTIONS.installed else [sys.executable, str(SOURCE)]
        run = subprocess.run([*prefix, str(source), str(target)], capture_output=True, timeout=150)
        self.assertEqual(run.returncode, 0, run.stderr.decode(errors="replace"))
        report = json.loads(target.read_text(encoding="utf8"))
        self.assertEqual(report["source"], source.name)
        self.assertEqual(len(report["pages"]), 3)
        for n, page in enumerate(report["pages"]):
            by_method = {m: [b for b in page["blocks"] if b["method"] == m] for m in ("native", "ocr")}
            self.assertEqual(bool(by_method["ocr"]), n > 0)
            self.assertEqual(bool(by_method["native"]), n != 1)
            if n:
                text = "".join(b["text"] for b in by_method["ocr"]).replace(" ", "")
                self.assertIn("12345", text)
                for b in by_method["ocr"]:
                    x0, y0, x1, y1 = b["bbox"]
                    self.assertTrue(0 <= x0 < x1 <= 400 and 0 <= y0 < y1 <= 240, b)
                    self.assertTrue(0 <= b["confidence"] <= 1)
            if n != 1:
                self.assertIn("00752", "".join(b["text"] for b in by_method["native"]))
        self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(), digest)
        self.assertRaises(FileExistsError, docs.process, source, target)
        self.assertRaises(FileExistsError, docs.process, source, source)
        docx_out = self.root / "识别正文.docx"
        with docx_out.open("wb") as out:
            docs.export(report, ".docx", out)
        self.assertIn("00752", " ".join(p.text for p in Document(docx_out).paragraphs))
        xlsx_out = self.root / "识别明细.xlsx"
        with xlsx_out.open("wb") as out:
            docs.export(report, ".xlsx", out)
        wb = load_workbook(xlsx_out, read_only=True)
        self.assertIn("00752", [r[3] for r in wb.active.values])
        wb.close()
        pptx_out = self.root / "明细.pptx"
        with pptx_out.open("wb") as out:
            docs.export(report, ".pptx", out)
        slides = Presentation(pptx_out).slides
        self.assertEqual(len(slides), 3)
        self.assertIn("00752", " ".join(sh.text for sh in slides[0].shapes if sh.has_text_frame))

    def test_chinese_business_fields(self):
        font = OPTIONS.cjk_font or next((p for p in (
            ROOT / "extras/libreoffice/share/fonts/truetype/NotoSansSC.ttf",
            Path("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"),
            Path("C:/Windows/Fonts/msyh.ttc"),
        ) if p.is_file()), None)
        self.assertTrue(font and font.is_file(), "Pass --cjk-font with the bundled Chinese font.")
        path = self.root / "入库截图.png"
        image = Image.new("RGB", (920, 155), "white")
        draw = ImageDraw.Draw(image)
        face = ImageFont.truetype(str(font), size=44)
        try:
            face.set_variation_by_name("Regular")
        except (OSError, ValueError):
            pass
        draw.text((20, 5), "物料编码 00752", fill="black", font=face)
        draw.text((20, 76), "合计 85.00", fill="black", font=face)
        image.save(path)
        report = docs.extract(path)
        text = "".join(b["text"] for b in report["pages"][0]["blocks"]).replace(" ", "")
        for word in ("物料编码", "00752", "合计", "85.00"):
            self.assertIn(word, text)

    def test_native_table_keeps_coordinates_and_leading_zeros(self):
        writer = PdfWriter()
        page = writer.add_blank_page(width=250, height=240)
        font = DictionaryObject({NameObject("/Type"): NameObject("/Font"),
                                 NameObject("/Subtype"): NameObject("/Type1"),
                                 NameObject("/BaseFont"): NameObject("/Helvetica")})
        page[NameObject("/Resources")] = DictionaryObject({NameObject("/Font"): DictionaryObject({
            NameObject("/F1"): writer._add_object(font)})})
        ink = " ".join(f"{x} 40 m {x} 180 l S" for x in (10, 120, 220))
        ink += " " + " ".join(f"10 {y} m 220 {y} l S" for y in (40, 110, 180))
        for x, y, text in ((25, 145, "PART"), (150, 145, "QTY"), (25, 75, "00752"), (150, 75, "125")):
            ink += f" BT /F1 14 Tf {x} {y} Td ({text}) Tj ET"
        stream = DecodedStreamObject()
        stream.set_data(ink.encode("ascii"))
        page[NameObject("/Contents")] = writer._add_object(stream)
        path = self.root / "原生表.pdf"
        writer.write(path)
        def unexpected_ocr(*args):
            raise AssertionError("Native PDF table should not invoke OCR.")
        tables = docs.extract(path, ocr=unexpected_ocr)["pages"][0]["tables"]
        self.assertEqual(tables[0]["rows"], [["PART", "QTY"], ["00752", "125"]])
        self.assertEqual(tables[0]["bbox"], [10, 60, 220, 200])

    def test_scanned_table_excel(self):
        image = Image.new("RGB", (940, 320), "white")
        draw = ImageDraw.Draw(image)
        font = ImageFont.load_default(size=45)
        for x in (20, 440, 915):
            draw.line((x, 20, x, 290), fill="black", width=3)
        for y in (20, 110, 200, 290):
            draw.line((20, y, 915, y), fill="black", width=3)
        for n, (a, b) in enumerate((("PART", "QTY"), ("00752", "125"), ("00861", "310"))):
            draw.text((50, 33 + 90*n), a, fill="black", font=font)
            draw.text((475, 33 + 90*n), b, fill="black", font=font)
        path = self.root / "来料盘点.png"
        image.save(path)
        out = self.root / "盘点.xlsx"
        docs.process(path, out)
        workbook = load_workbook(out, read_only=True)
        self.assertEqual(workbook.sheetnames, ["提取结果", "表格1"])
        values = list(workbook["表格1"].values)
        self.assertEqual(values[0][1], "第 1 帧")
        self.assertEqual(values[2][:2], ("00752", "125"))
        self.assertEqual(values[3][:2], ("00861", "310"))
        workbook.close()

    def test_offline_pack_sample_and_template(self):
        if OPTIONS.samples_root:
            root = OPTIONS.samples_root
        elif OPTIONS.installed and OPTIONS.cjk_font:
            root = ROOT
        else:
            root = self.root
            font = OPTIONS.cjk_font or Path("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc")
            subprocess.run([sys.executable, "-I", str(ROOT / "scripts/prepare-office-samples.py"),
                            "--output", str(root), "--font", str(font)], check=True)
        pack = root / "skills/office"
        manifest = json.loads((pack / "office-samples.json").read_text(encoding="utf-8"))
        receipt = "office-ocr/assets/training-delivery.png"
        template = "office-excel/assets/delivery-reconciliation.xlsx"
        self.assertEqual(set(manifest["files"]), {receipt, template})
        pool = root / "apps/zhizaoyunAIOS/workspace/skill_pool"
        for name, expected in manifest["files"].items():
            self.assertEqual(hashlib.sha256((pack / name).read_bytes()).hexdigest(), expected)
            if root == ROOT and OPTIONS.installed:
                self.assertEqual(hashlib.sha256((pool / name).read_bytes()).hexdigest(), expected)
        report = docs.extract(pack / receipt)["pages"][0]
        rows = report["tables"][0]["rows"]
        self.assertEqual(rows[1:], [["00752", "10", "8.50", "85.00"], ["00861", "20", "4.25", "85.00"]])
        self.assertTrue(any("170.00" in line["text"] for line in report["blocks"]))
        for cached in (False, True):
            book = load_workbook(pack / template, read_only=True, data_only=cached)
            try:
                ws = book["送货对账"]
                self.assertEqual(ws["B7"].value, "00752")
                self.assertEqual(ws["B8"].value, "00861")
                for n in (7, 8):
                    expected = round(ws[f"C{n}"].value * ws[f"D{n}"].value, 2)
                    self.assertEqual(ws[f"E{n}"].value, expected if cached else f"=ROUND(C{n}*D{n},2)")
                self.assertEqual(ws["E9"].value, 170 if cached else "=SUM(E7:E8)")
            finally:
                book.close()

    def test_images_and_multiple_frames(self):
        first, second = image_with("CODE 12345"), image_with("CODE 67890")
        path = self.root / "批量.tiff"
        first.save(path, save_all=True, append_images=[second])
        report = docs.extract(path)
        self.assertEqual(len(report["pages"]), 2)
        for page, value in zip(report["pages"], ("12345", "67890")):
            self.assertIn(value, "".join(d["text"] for d in page["blocks"]).replace(" ", ""))
            self.assertEqual(page["unit"], "px")

    def test_office_inputs_and_literal_spreadsheet_output(self):
        docx = self.root / "来料.docx"
        doc = Document()
        doc.add_paragraph("物料盘点")
        doc.add_table(rows=1, cols=1).cell(0, 0).text = "零件007"
        doc.save(docx)
        self.assertEqual([b["text"] for b in docs.extract(docx)["pages"][0]["blocks"]], ["物料盘点", "零件007"])
        pptx = self.root / "工单.pptx"
        slides = Presentation()
        slides.slides.add_slide(slides.slide_layouts[0]).shapes.title.text = "来料复核"
        slides.save(pptx)
        self.assertEqual(docs.extract(pptx)["pages"][0]["blocks"][0]["text"], "来料复核")
        xlsx = self.root / "物料.xlsx"
        book = Workbook()
        book.active.append(["00752", "=SUM(1,2)"])
        book.save(xlsx)
        report = docs.extract(xlsx)
        out = io.BytesIO()
        docs.export(report, ".xlsx", out)
        data = load_workbook(out)
        self.assertEqual(data.active["D2"].value, "00752")
        self.assertEqual(data.active["D3"].value, "=SUM(1,2)")
        self.assertEqual(data.active["D3"].data_type, "s")
        data.close()


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]], verbosity=2)
