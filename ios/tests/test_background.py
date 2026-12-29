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
    def test_selective_refresh_of_1964_pages(self):
        class Chapter(list):
            def __init__(self, ident, n):
                super().__init__(page(ident,i) for i in range(1,n+1))
                self.photo_id = str(ident)
        chapters=[Chapter(i,100 if i<20 else 64) for i in range(1,21)]
        all_pages=self.plan(chapters)['pages']
        self.assertEqual(len(all_pages),1964)
        targets=[x['identity'] for x in all_pages[-119:]]
        (self.root/'refresh-request.json').write_text(json.dumps({'pages':all_pages,'targets':targets}))
        Option.client=Client(chapters)
        result=json.loads(self.pocket.background_refresh('123',str(self.root),-2))
        self.assertEqual(set(x['identity'] for x in result['pages']),set(targets))
        self.assertEqual([x.photo_id for x in Option.client.checked],['19','20'])
    def test_selective_refresh_rejects_changed_layout(self):
        class Chapter(list):
            photo_id='1'
        old=Chapter([page(1,1),page(1,2)])
        expected=self.plan([old])['pages']
        (self.root/'refresh-request.json').write_text(json.dumps({'pages':expected,'targets':[expected[-1]['identity']]}))
        Option.client=Client([Chapter([page(1,2),page(1,1)])])
        self.assertIn('error',json.loads(self.pocket.background_refresh('123',str(self.root),-2)))
    def test_streamed_chapters_and_incremental_resume(self):
        class Chapter(list):
            def __init__(self, ident,n):
                super().__init__(page(ident,i) for i in range(n))
                self.photo_id=str(ident)
        chapters=[Chapter(1,2),Chapter(2,3),Chapter(3,4)]
        Option.client=Client(chapters)
        result=json.loads(self.pocket.background_plan('123',str(self.root),-3))
        self.assertEqual(len(result['pages']),9)
        parts=self.root/'plan-parts'
        prefix=json.loads((parts/'0.json').read_text())
        self.assertEqual(prefix['pages'],result['pages'][:2])
        self.assertEqual(json.loads((parts/'1.json').read_text())['pages'],result['pages'][2:5])
        (self.root/'plan-prefix.json').write_text(json.dumps(prefix))
        Option.client=Client(chapters)
        resumed=json.loads(self.pocket.background_plan('123',str(self.root),-3))
        self.assertEqual(resumed,result)
        self.assertEqual(Option.client.checked,chapters[1:])
        Option.client=Client([chapters[1],chapters[0],chapters[2]])
        self.assertIn('error',json.loads(self.pocket.background_plan('123',str(self.root),-3)))
    def test_streaming_failure_keeps_valid_prefix(self):
        Option.client=Client([[page(1,1)],[]])
        result=json.loads(self.pocket.background_plan('123',str(self.root),-3))
        self.assertIn('error',result)
        self.assertEqual(len(json.loads((self.root/'plan-parts'/'0.json').read_text())['pages']),1)
        self.assertFalse((self.root/'plan-parts'/'1.json').exists())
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
