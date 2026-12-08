"""Discover a local Chromium-family browser and exercise QwenPaw on a loopback page."""
import argparse
import asyncio
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PAGE = b'''<!doctype html><meta charset="utf-8"><title>AIOS offline browser</title>
<h1>AIOS local fixture</h1><button onclick="document.querySelector('p').textContent='received-731'">
Confirm sample</button><p>pending</p>'''


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(PAGE)))
        self.end_headers()
        self.wfile.write(PAGE)

    def log_message(self, *args):
        pass


def detect(explicit=None):
    if explicit:
        if not explicit.is_absolute() or not explicit.is_file():
            raise ValueError("指定的浏览器必须是本机已存在的绝对可执行文件路径")
        return explicit, "explicit"
    from qwenpaw.config.utils import get_config_path, get_system_default_browser, get_playwright_chromium_executable_path
    cfg = get_config_path()
    config = json.loads(cfg.read_text(encoding="utf-8-sig")) if cfg.is_file() else {}
    browser = config.get("browser") or {}
    if browser.get("executable_path"):
        return detect(Path(browser["executable_path"]))[0], "configured"
    kind, default = get_system_default_browser()
    if kind == "chromium" and default and Path(default).is_file():
        return Path(default), "system-default"
    if os.name == "nt":
        for env in ("PROGRAMFILES(X86)", "PROGRAMFILES", "LOCALAPPDATA"):
            if os.environ.get(env):
                for rel in ("Microsoft/Edge/Application/msedge.exe", "Google/Chrome/Application/chrome.exe"):
                    candidate = Path(os.environ[env]) / rel
                    if candidate.is_file():
                        return candidate, "system-installation"
    else:
        for name in ("chromium", "chromium-browser", "google-chrome", "microsoft-edge"):
            candidate = shutil.which(name)
            if candidate:
                return Path(candidate), "system-installation"
    bundled = get_playwright_chromium_executable_path()
    if bundled and Path(bundled).is_file():
        return Path(bundled), "upstream-discovery"
    raise FileNotFoundError("未发现可用的 Edge、Chrome 或 Chromium。请用 --executable 指定已安装的本机浏览器，在 AIOS 的 browser.executable_path 填写同一路径。")


async def test_page(url):
    from qwenpaw.browser.control_link.playwright.adapter import PlaywrightControlLink
    from qwenpaw.browser.runtime.links import register_local, unregister_local
    from qwenpaw.browser.sdk.facade import Browser
    link = PlaywrightControlLink()
    register_local(link, priority=True)
    try:
        browser = await Browser.connect(identity="guest")
        try:
            page = await browser.open(url)
            before = await page.snapshot()
            if "AIOS local fixture" not in before.text:
                raise RuntimeError("无法读取本机验收页")
            await page.get_by_role("button", name="Confirm sample").click()
            after = await page.snapshot()
            if "received-731" not in after.text:
                raise RuntimeError("本机页面点击后内容未更新")
        finally:
            await browser.close()
    finally:
        unregister_local(link)
        await link.close_all()


def verify(executable):
    # Import QwenPaw in a fresh process after supplying its private WORKING_DIR;
    # this keeps the customer's profiles, sessions and configuration untouched.
    with tempfile.TemporaryDirectory(prefix="aios-browser-") as directory:
        root = Path(directory)
        (root / "config.json").write_text(json.dumps({"browser": {
            "executable_path": str(executable), "engine": "chromium", "identity": "guest",
            "headless": "true", "backend": "launch",
        }}), encoding="utf8")
        env = dict(os.environ, QWENPAW_WORKING_DIR=str(root), QWENPAW_SECRET_DIR=str(root / "secret"),
                   QWENPAW_TELEMETRY_DISABLED="1", PYTHONUTF8="1")
        with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                url = f"http://127.0.0.1:{server.server_port}/"
                # The child URL is built only from our bound loopback port.
                command = [sys.executable, "-I", "-c",
                           "import asyncio,sys; from aios_office_browser import test_page; asyncio.run(test_page(sys.argv[1]))",
                           url]
                result = subprocess.run(command, env=env, capture_output=True, encoding="utf8", errors="replace", timeout=90)
                if result.returncode:
                    diagnostic = next((line for line in reversed(result.stderr.splitlines())
                                       if "not found" in line.lower() or "error:" in line.lower()), "")
                    raise RuntimeError(f"已找到 {executable.name}，但未能完成本机页面测试。请确认浏览器能正常启动、工作区可访问，或用 --executable 选择其他 Chromium。{diagnostic[:400]}")
            finally:
                server.shutdown()
                worker.join()


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--executable", type=Path, help="Local Edge/Chrome/Chromium executable")
    parser.add_argument("--check", action="store_true", help="Read and click an isolated loopback test page")
    args = parser.parse_args()
    try:
        candidate, source = detect(args.executable)
        if args.check:
            verify(candidate)
    except Exception as exc:
        parser.exit(1, f"浏览器检查失败：{exc}\n")
    print(json.dumps({"source": source, "browser": {"executable_path": str(candidate)},
                      "local_page_verified": args.check}, ensure_ascii=False))


if __name__ == "__main__":
    main()
