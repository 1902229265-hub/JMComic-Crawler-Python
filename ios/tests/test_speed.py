import json
import threading
import types
import unittest
from unittest.mock import patch
import test_background as fixture

class ChapterTests(unittest.TestCase):
    def setUp(self):
        case = fixture.BackgroundPlanTests()
        case.setUp()
        self.addCleanup(case.doCleanups)
        self.root = case.root
        self.engine = case.pocket

    def test_ordered_parallel_window(self):
        group = threading.Barrier(3, timeout=3)
        seen = []
        finish_second = threading.Event()
        def check(value):
            seen.append(value)
            if 1 <= value <= 3:
                group.wait()
                if value == 1:
                    self.assertTrue(finish_second.wait(2))
                if value == 2:
                    finish_second.set()
        client = types.SimpleNamespace(check_photo=check)
        iterator = self.engine._ordered_chapters(client, range(9), [])
        self.addCleanup(iterator.close)
        self.assertEqual(next(iterator), 0)
        self.assertEqual(seen,[0])
        self.assertEqual(next(iterator), 1)
        self.assertEqual(sorted(seen),[0,1,2,3])
        self.assertEqual(list(iterator),list(range(2,9)))
        self.assertEqual(sorted(seen),list(range(9)))

    def test_out_of_order_failure_cannot_publish_later_chapters(self):
        chapters = [[fixture.page(i, 1)] for i in range(1,8)]
        client = fixture.Client(chapters)
        fixture.Option.client = client
        def check(chapter):
            if chapter is chapters[2]:
                raise OSError("offline")
        client.check_photo = check
        plan = json.loads(self.engine.background_plan("123",str(self.root),-3))
        self.assertIn("error", plan)
        self.assertEqual(sorted(x.name for x in (self.root/"plan-parts").iterdir()),["0.json","1.json"])

    def test_rate_limit_stops_new_requests(self):
        seen = []
        def check(value):
            seen.append(value)
            if value == 1:
                self.engine.blocked.set()
        client = types.SimpleNamespace(check_photo=check)
        with self.assertRaises(RuntimeError):
            list(self.engine._ordered_chapters(client, range(20), []))
        self.assertLessEqual(len(seen),4)

    def test_metadata_ahead_with_foreground_image_work(self):
        ready = threading.Event()
        class Photo(list):
            skip = False
            def __init__(self, number):
                super().__init__([1])
                self.photo_id = number
                self.loaded = False
        class Base:
            def before_photo(self,photo): pass
            def download_by_album_detail(self,album):
                for photo in album:
                    self.download_by_photo_detail(photo)
            def download_by_photo_detail(self,photo):
                self.client.check_photo(photo)
                self.before_photo(photo)
                if photo.photo_id == 1 and not ready.wait(2):
                    raise RuntimeError("next chapter was not loaded")
        class Stub(self.engine.Progress, Base):
            pass
        seen = []
        def check(photo):
            if not photo.loaded:
                seen.append(photo.photo_id)
                photo.loaded = True
                if photo.photo_id == 2:
                    ready.set()
        stub = Stub()
        stub.client = types.SimpleNamespace(check_photo=check)
        stub.layout = {}
        stub.download_by_album_detail([Photo(i) for i in range(1,5)])
        self.assertEqual(seen,[1,2,3,4])

    def test_cached_image_validated_once_and_replacement_rechecked(self):
        engine = self.engine
        engine.current_root = self.root
        engine._pocket.progress = lambda: 1
        path = self.root/"p.png"
        image = types.SimpleNamespace(index=1,aid="1")
        class Base:
            def download_by_image_detail(self, image):
                if self.replace:
                    path.write_bytes(b"fixture2")
        class Stub(engine.Progress, Base): pass
        stub = Stub()
        stub.option = types.SimpleNamespace(decide_image_filepath=lambda img: str(path))
        stub.layout = {"1":[None]}
        for replace, count in [(False,1),(True,2)]:
            stub.replace = replace
            path.write_bytes(b"fixture")
            with patch.object(engine._pocket,"dimensions",return_value=(1,1)) as check:
                stub.save_page(image)
                self.assertEqual(check.call_count,count)

    def test_save_page_with_symlink_root_rejects_escape(self):
        root = self.root / "book"
        alias = self.root / "alias"
        outside = self.root / "book-other"
        root.mkdir()
        outside.mkdir()
        alias.symlink_to(root, target_is_directory=True)
        (root / "escape").symlink_to(outside, target_is_directory=True)
        (root / "p.png").write_bytes(b"fixture")
        (outside / "p.png").write_bytes(b"untouched")

        engine = self.engine
        engine.current_root = alias
        engine._pocket.progress = lambda: 1
        class Base:
            def download_by_image_detail(self, image):
                return "cached"
        class Stub(engine.Progress, Base): pass
        stub = Stub()
        stub.option = types.SimpleNamespace(decide_image_filepath=lambda img: str(img.path))
        image = types.SimpleNamespace(index=1, aid="1")
        for path in (alias / "p.png", root.resolve() / "p.png"):
            with self.subTest(inside=path):
                image.path = path
                stub.layout = {"1": [None]}
                self.assertEqual(stub.save_page(image), "cached")
                self.assertEqual(stub.layout["1"], ["p.png"])

        for path in (alias / "escape" / "p.png", alias / ".." / "book-other" / "p.png"):
            with self.subTest(outside=path):
                image.path = path
                stub.layout = {"1": [None]}
                with self.assertRaisesRegex(ValueError, "^path$"):
                    stub.save_page(image)
                self.assertEqual(stub.layout["1"], [None])
                self.assertEqual((outside / "p.png").read_bytes(), b"untouched")

class HybridPlanning(unittest.TestCase):
    def setUp(self):
        case = fixture.BackgroundPlanTests()
        case.setUp()
        self.addCleanup(case.doCleanups)
        self.root = case.root
        self.engine = case.pocket

    def test_preview_is_only_a_prefix_and_never_a_completed_chapter(self):
        parts = self.root/'plan-parts'
        class Chapter(list):
            photo_id = '1'
        chapter = Chapter(fixture.page(1,n) for n in range(1,1965))
        fixture.Option.client = fixture.Client([chapter])
        original = self.engine._background_page
        def interrupt(client,opt,image):
            if image == chapter[16]:
                raise OSError("disconnect")
            return original(client,opt,image)
        with patch.object(self.engine,'_background_page',side_effect=interrupt):
            result=json.loads(self.engine.background_plan('1',str(self.root),-4))
        self.assertIn('error',result)
        self.assertFalse((parts/'0.json').exists())
        preview=json.loads((parts/'preview.json').read_text())['pages']
        self.assertEqual(len(preview),16)
        # Only completed chunks may be fed to the saved prefix file.
        result=json.loads(self.engine.background_plan('1',str(self.root),-4))
        self.assertEqual(result['pages'][:16],preview)
        self.assertEqual(len({p['identity'] for p in result['pages']}),1964)
        self.assertEqual(json.loads((parts/'0.json').read_text())['pages'],result['pages'])
        self.assertGreaterEqual(result['albumSeconds'],0)
        self.assertGreaterEqual(result['firstChapterSeconds'],0)

    def test_hybrid_resume_and_short_chapter(self):
        class Chapter(list):
            photo_id = '1'
        first = Chapter(fixture.page(1,n) for n in range(1,13))
        second = Chapter(fixture.page(2,n) for n in range(1,24))
        second.photo_id = '2'
        fixture.Option.client = fixture.Client([first,second])
        result=json.loads(self.engine.background_plan('1',str(self.root),-4))
        self.assertFalse((self.root/'plan-parts'/'preview.json').exists())
        (self.root/'plan-prefix.json').write_bytes((self.root/'plan-parts'/'0.json').read_bytes())
        fixture.Option.client = fixture.Client([first,second])
        again=json.loads(self.engine.background_plan('1',str(self.root),-4))
        self.assertEqual(result['pages'],again['pages'])
        self.assertEqual(fixture.Option.client.checked,[second])
