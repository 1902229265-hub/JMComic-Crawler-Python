"""Offline tests for the new Python background planning/restore seam.

The jmcomic client and native image bridge are test doubles. These tests do
not exercise URLSession, CPython on iOS, or real image restoration.
"""
import importlib.util
import json
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

MODULE = Path(__file__).resolve().parents[1] / "Engine" / "pocket.py"
class Config:
    DOMAIN_API_LIST = ["example.invalid"]
    @staticmethod
    def new_html_headers():
        return {"User-Agent": "fixture"}

class Client:
    def __init__(self, chapters):
        self.chapters = chapters
        self.checked = []
    def get_album_detail(self, code):
        class Album(list):
            name = "测试书名"
        return Album(self.chapters)
    def check_photo(self, chapter):
        self.checked.append(chapter)
    def update_request_with_specify_domain(self, kwargs, domain, is_image):
        assert is_image
        kwargs["headers"].update({"Referer": "https://example.invalid/", "Cookie": "secret", "Authorization": "secret"})

class Option:
    client = None
    @classmethod
    def construct(cls, config):
        return cls()
    def build_jm_client(self):
        return self.client
    def decide_image_filepath(self, image, ensure_exists):
        assert not ensure_exists
        return image.download_url.split("?")[0]
    def decide_download_image_decode(self, image):
        return image.scramble_id != 0

class ImageResponse:
    calls = []
    def __init__(self, response):
        self.response = response
    def transfer_to(self, output, scramble, decode, url):
        self.calls.append((self.response.content, scramble, decode, url))
        Path(output).write_bytes(self.response.content)

def page(chapter, index, scramble=123):
    return types.SimpleNamespace(download_url=f"https://example.invalid/media/photos/{chapter}/{index:05}.png?v=1",
                                 scramble_id=scramble)

class BackgroundPlanTests(unittest.TestCase):
    def setUp(self):
        native = types.ModuleType("_pocket")
        native.cancelled = lambda: False
        def dimensions(data):
            if data != b"fixture":
                raise ValueError("bad image")
            return 1, 1
        native.dimensions = dimensions
        jm = types.ModuleType("jmcomic")
        jm.JmModuleConfig = Config
        jm.JmOption = Option
        jm.JmDownloader = object
        common = types.ModuleType("jmcomic.common")
        common.Postman = object
        common.Postmans = types.SimpleNamespace(register=lambda cls: None)
        interface = types.ModuleType("jmcomic.jm_client_interface")
        interface.JmImageResp = ImageResponse
        self.modules = patch.dict(sys.modules, {"_pocket": native, "jmcomic": jm,
            "jmcomic.common": common, "jmcomic.jm_client_interface": interface})
        self.modules.start()
        self.addCleanup(self.modules.stop)
        spec = importlib.util.spec_from_file_location("pocket_fixture", MODULE)
        self.pocket = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.pocket)
        self.native = native
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        ImageResponse.calls.clear()
    def plan(self, chapters, code="123"):
        Option.client = Client(chapters)
        return json.loads(self.pocket.background_plan(code, str(self.root), -1))
    def test_order_and_request_metadata(self):
        chapters = [[page(1,i) for i in range(1,13)], [page(2,1,0)]]
        plan = self.plan(chapters)
        self.assertEqual(plan["title"], "测试书名")
        self.assertEqual(len(plan["pages"]), 13)
        self.assertEqual(plan["pages"][9]["identity"], "/media/photos/1/00010.png")
        self.assertEqual(plan["pages"][-1]["identity"], "/media/photos/2/00001.png")
        self.assertFalse(plan["pages"][-1]["decode"])
        self.assertEqual(plan["pages"][0]["scramble"], 123)
        self.assertNotIn("Cookie", plan["pages"][0]["headers"])
        self.assertNotIn("Authorization", plan["pages"][0]["headers"])
        self.assertEqual(Option.client.checked, chapters)
        self.assertEqual(list(self.root.iterdir()), [])
    def test_reject_empty_chapter(self):
        self.assertIn("error", self.plan([[page(1,1)],[]]))
    def test_reject_oversize_plan(self):
        self.assertIn("error", self.plan([[page(1,i) for i in range(2001)]]))
    def test_reject_insecure_url(self):
        bad = page(1,1)
        bad.download_url = bad.download_url.replace("https:", "http:")
        self.assertIn("error", self.plan([[bad]]))
    def test_cancel_planning(self):
        self.native.cancelled = lambda: True
        self.assertIn("error", self.plan([[page(1,1)]]))
    def test_decode_delegates_to_existing_restore(self):
        source = self.root / "page.raw"
        output = self.root / "page.png"
        source.write_bytes(b"fixture")
        url = page(1,1).download_url
        self.assertEqual(self.pocket.background_decode(str(source),str(output),url,123,True), "")
        self.assertEqual(ImageResponse.calls, [(b"fixture",123,True,url)])
        self.assertEqual(output.read_bytes(), b"fixture")
    def test_invalid_image_is_not_published(self):
        source = self.root / "page.raw"
        output = self.root / "page.png"
        source.write_bytes(b"invalid")
        self.assertEqual(self.pocket.background_decode(str(source),str(output),page(1,1).download_url,123,True), "图片还原失败")
        self.assertFalse(output.exists())

if __name__ == "__main__":
    unittest.main()
