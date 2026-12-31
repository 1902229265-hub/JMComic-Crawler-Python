import json,os,threading,time
from concurrent.futures import ThreadPoolExecutor
from collections import deque
from pathlib import Path
from urllib.parse import urlencode,urlsplit
import _pocket
import jmcomic as jm
from jmcomic.common import Postman,Postmans

jm.JmModuleConfig.FLAG_ENABLE_JM_LOG=False
jm.JmModuleConfig.FLAG_API_CLIENT_AUTO_UPDATE_DOMAIN=False
blocked=threading.Event()
errors=[]
written=0
lock=threading.Lock()

class Window:
    """Gate page workers, sampling whole batches to avoid reacting to single pages."""
    def __init__(self,mode):
        self.auto=mode==0
        self.limit=mode or 4
        self.cv=threading.Condition()
        self.active=self.count=0
        self.start=self.rate=0
        self.cool=0

    def enter(self):
        with self.cv:
            while self.active>=self.limit:
                if blocked.is_set() or _pocket.cancelled():raise RuntimeError('stopped')
                self.cv.wait(.2)
            if blocked.is_set() or _pocket.cancelled():raise RuntimeError('stopped')
            if not self.start:self.start=time.monotonic()
            self.active+=1

    def reduce(self):
        with self.cv:
            if self.auto:
                self.limit=max(2,self.limit//2)
                self.cool=2
                self.start=time.monotonic()
                self.rate=self.count=0
                _pocket.stats(total,self.limit)

    def leave(self,ok):
        with self.cv:
            self.active-=1
            if ok and self.auto:
                self.count+=1
                if self.count>=2*self.limit:
                    now=time.monotonic()
                    rate=self.count/max(.001,now-self.start)
                    if self.cool:self.cool-=1
                    elif self.rate and rate<.82*self.rate:
                        self.limit=max(2,self.limit-2)
                        self.cool=1
                    elif rate>=1.04*self.rate:
                        self.limit=min(10,self.limit+2)
                    self.rate=rate
                    self.start=now
                    self.count=0
                    _pocket.stats(total,self.limit)
            self.cv.notify_all()

total=0
window=Window(0)

class ImageRoutes:
    """Rank the client's existing image hosts using successful page transfers only."""
    def __init__(self):
        self.lock=threading.Lock()
        self.cost={}
        self.issued={}
        self.pending={}

    def pick(self,candidates):
        hosts=candidates[:3]
        with self.lock:
            # One initial request per alternative. No duplicate requests for speed tests.
            for h in hosts:
                if h not in self.issued:
                    break
            else:
                measured=[h for h in hosts if h in self.cost]
                if measured:
                    # A busy fast connection may be slower than an idle runner-up.
                    h=min(measured,key=lambda x:self.cost[x]*(1+0.07*self.pending.get(x,0)))
                else:
                    h=hosts[0]
            self.issued[h]=self.issued.get(h,0)+1
            self.pending[h]=self.pending.get(h,0)+1
            return h

    def complete(self,host,seconds,size):
        with self.lock:
            if host not in self.pending:return
            self.pending[host]=max(0,self.pending[host]-1)
            if size<=0:return
            sample=max(0.001,seconds)/(0.55+0.45*min(5,size/200000))
            self.cost[host]=0.75*self.cost.get(host,sample)+0.25*sample

routes=None
# Remember only latency, never book IDs, cookies or response bodies.
api_cost={}
api_defaults=tuple(jm.JmModuleConfig.DOMAIN_API_LIST)

def order_api():
    now=time.monotonic()
    def score(host):
        cost,when=api_cost.get(host,(1.5,now))
        return cost if now-when<300 else 1.5
    jm.JmModuleConfig.DOMAIN_API_LIST=sorted(api_defaults,key=score)


class Reply:
    def __init__(self,raw,info):
        info=json.loads(info)
        self.content=raw
        self.url=info['url']
        self.status_code=info['status']
        self.cookies=info.get('cookies',{})
        self.headers=info.get('headers',{})
        self.redirect_count=0
    @property
    def text(self): return self.content.decode('utf-8','replace')
    def json(self): return json.loads(self.content)

class AppleHTTP(Postman):
    postman_key='apple'
    def get(self,url,**kw):return self.send('GET',url,kw)
    def post(self,url,**kw):return self.send('POST',url,kw)
    def send(self,method,url,kw):
        if blocked.is_set() or _pocket.cancelled(): raise RuntimeError('stopped')
        opts=self.before_request(kw)
        if opts.get('params'): url+=('&' if '?' in url else '?')+urlencode(opts['params'],doseq=True)
        parts=urlsplit(url)
        if parts.scheme!='https' or not parts.hostname or parts.username: raise ValueError('HTTPS required')
        stage='图片' if '/media/' in parts.path else '章节' if 'photo' in parts.path else '作品' if 'album' in parts.path else '初始化'
        headers={str(k):str(v) for k,v in (opts.get('headers') or {}).items() if k.lower() not in ('host','content-length','accept-encoding','connection','cookie')}
        cookies=opts.get('cookies') or {}
        if cookies: headers['Cookie']='; '.join(f'{k}={v}' for k,v in cookies.items())
        body=opts.get('data') or ''
        if isinstance(body,dict):body=urlencode(body,doseq=True)
        if method=='POST':headers.setdefault('Content-Type','application/x-www-form-urlencoded')
        started=time.monotonic()
        try:
            reply=Reply(*_pocket.http(method,url,json.dumps(headers),body))
        except OSError as e:
            if parts.hostname in api_defaults and not _pocket.cancelled():
                api_cost[parts.hostname]=(30,time.monotonic())
            window.reduce()
            errors.append(stage+' · 网络错误 '+str(e.errno or ''))
            raise
        if parts.hostname in api_defaults and reply.status_code==200:
            api_cost[parts.hostname]=(time.monotonic()-started,time.monotonic())
        if routes is not None and stage=='图片':
            routes.complete(parts.hostname,time.monotonic()-started,len(reply.content) if reply.status_code==200 else 0)
        if reply.status_code>=500:window.reduce()
        if reply.status_code>=400:
            errors.append(stage+' · HTTP '+str(reply.status_code))
            if reply.status_code in (401,403,429,451):
                blocked.set()
                raise PermissionError('access denied')
        return reply

Postmans.register(AppleHTTP)

def _check_chapter(client, photo):
    if blocked.is_set() or _pocket.cancelled():
        raise RuntimeError('stopped')
    client.check_photo(photo)
    if blocked.is_set() or _pocket.cancelled():
        raise RuntimeError('stopped')
    return photo


def _ordered_chapters(client, album, saved_order, width=3):
    # Prime shared client metadata with the first unsaved request. Never submit
    # an album-sized pool or let out-of-order responses renumber pages.
    chapters = iter(album)
    for expected in saved_order:
        photo = next(chapters, None)
        if photo is None or str(photo.photo_id) != expected:
            raise ValueError('chapter order changed')
        yield photo
    first = next(chapters, None)
    if first is None:
        return
    yield _check_chapter(client, first)
    if width == 1:
        for photo in chapters:
            yield _check_chapter(client, photo)
        return
    with ThreadPoolExecutor(max_workers=width) as workers:
        waiting = deque()
        try:
            while True:
                while len(waiting) < width:
                    if blocked.is_set() or _pocket.cancelled():
                        raise RuntimeError('stopped')
                    photo = next(chapters, None)
                    if photo is None:
                        break
                    waiting.append(workers.submit(_check_chapter, client, photo))
                if not waiting:
                    return
                yield waiting.popleft().result()
        finally:
            for pending in waiting:
                pending.cancel()


class Progress(jm.JmDownloader):
    # Foreground: overlap one metadata request with the current chapter's images.
    # The engine still schedules one chapter of image downloads at a time.
    def download_by_album_detail(self, album):
        if len(album) < 2:
            return super().download_by_album_detail(album)
        self._next_chapter = None
        self._following = {id(album[i]): album[i+1] for i in range(len(album)-1)}
        with ThreadPoolExecutor(max_workers=1) as worker:
            self._metadata_worker = worker
            try:
                return super().download_by_album_detail(album)
            finally:
                self._following.clear()
                if self._next_chapter is not None:
                    self._next_chapter[1].cancel()
                self._next_chapter = None

    def download_by_photo_detail(self, photo):
        pending = getattr(self, '_next_chapter', None)
        if pending is not None and pending[0] is photo:
            self._next_chapter = None
            try:
                pending[1].result()
            except Exception:
                # A speculative failure must not bypass the normal chapter handler.
                if blocked.is_set() or _pocket.cancelled():
                    raise
        return super().download_by_photo_detail(photo)

    def before_photo(self,photo):
        super().before_photo(photo)
        self.layout[str(photo.photo_id)]=[None]*len(photo)
        following = getattr(self, '_following', {}).get(id(photo))
        if following is not None and not photo.skip and not blocked.is_set() and not _pocket.cancelled():
            self._next_chapter = (following, self._metadata_worker.submit(_check_chapter, self.client, following))
        if sum(map(len,self.layout.values()))>2000:
            blocked.set()
            errors.append('超过 2000 页')
            raise ValueError('limit')


    def create_client(self):
        client=super().create_client()
        if routes is not None and isinstance(client,jm.JmApiClient):
            default=client._pick_domain
            def pick(candidates,use_image_domains=False):
                if not use_image_domains or len(candidates)<2:
                    return default(candidates,use_image_domains)
                with client._domain_fail_lock:
                    fails=client._image_domain_fail_count.copy()
                best=min(fails.get(h,0) for h in candidates)
                return routes.pick([h for h in candidates if fails.get(h,0)==best])
            client._pick_domain=pick
        return client

    def before_album(self,album):
        global total
        super().before_album(album)
        self.layout={}
        self.reasons={}
        total=album.page_count or 0
        _pocket.stats(total,window.limit)

    def download_by_image_detail(self,image):
        window.enter()
        ok=False
        trace = getattr(_pocket, 'trace_position', None)
        try:
            if trace is not None:
                # One chapter is active at a time. No book or chapter IDs.
                try:
                    trace(len(self.layout), image.index)
                except (AttributeError, TypeError, OverflowError):
                    trace(0, 0)
            result=self.save_page(image)
            ok=True
            return result
        finally:
            if trace is not None:
                trace(0, 0)
            window.leave(ok)

    def save_page(self,image):
        global written
        if blocked.is_set() or _pocket.cancelled():raise RuntimeError('stopped')
        path=Path(self.option.decide_image_filepath(image))
        # The root and page may use different aliases for the same directory.
        root = current_root.resolve()
        resolved = path.resolve()
        if not resolved.is_relative_to(root):
            raise ValueError('path')
        verified = None
        if path.exists():
            try:
                verified = path.stat()
                if not 0<verified.st_size<=33554432:raise ValueError()
                _pocket.dimensions(path.read_bytes())
            except (OSError,ValueError):
                verified = None
                path.unlink(missing_ok=True)
        key=(str(image.aid),image.index)
        for attempt in range(2):
            if blocked.is_set() or _pocket.cancelled():raise RuntimeError('stopped')
            try:
                result=super().download_by_image_detail(image)
                actual = path.stat()
                if not 0 < actual.st_size <= 33554432: raise ValueError('size')
                if verified is None or (verified.st_ino, verified.st_mtime_ns, verified.st_size) != (actual.st_ino, actual.st_mtime_ns, actual.st_size):
                    _pocket.dimensions(path.read_bytes())
                break
            except Exception as exc:
                path.unlink(missing_ok=True)
                if attempt or blocked.is_set() or _pocket.cancelled():
                    self.reasons[key]='图片格式或内容异常' if isinstance(exc,ValueError) else '图片下载或解码失败'
                    raise
                time.sleep(0.25)
        with lock:
            written+=path.stat().st_size
            if written>1073741824 or _pocket.progress()>2000:
                blocked.set()
                errors.append('超过 1 GB 或 2000 页')
                raise ValueError('limit')
            self.layout[key[0]][key[1]-1]=str(resolved.relative_to(root))
        return result

def fixture(opt,partial=False):
    class Local:
        def get_album_detail(self,*a,**kw):return jm.JmAlbumDetail('1','0','Pocket JM Test',[('1','1','Test')],3,'','','0','0',0,[],[],[],[])
        def check_photo(self,p):
            p.page_arr=['001.png','002.png','003.png']
            p.data_original_domain='example.invalid'
            p.data_original_0='https://example.invalid/001.png?v=0'
        def download_by_image_detail(self,image,path,**kw):
            if partial and image.index==2:raise ValueError("test missing page")
            source=jm.JmImageTool.open_image(_pocket.sample())
            jm.JmImageTool.decode_and_save(0,source,path)
    opt.build_jm_client=lambda *a,**kw:Local()

def run(code,directory,mode=0):
    global written,window,total,routes,current_root
    if mode not in (0,2,4,8,12,16):mode=0
    routes=ImageRoutes() if mode==16 else None
    window=Window(mode)
    total=0
    written=0
    errors.clear()
    blocked.clear()
    current_root=Path(directory).resolve()
    try:
        test=code in ('sample','partial')
        if not test and not (code.isascii() and code.isdigit() and 1<=len(code)<=9 and not code.startswith('0')): raise ValueError('bad id')
        if not test: order_api()
        opt=jm.JmOption.construct({'log':False,'dir_rule':{'base_dir':str(current_root),'rule':'Bd / Pid'},
          'client':{'impl':'api','postman':{'type':'apple'},'retry_times':1},
          'download':{'cache':True,'threading':{'photo':1,'image':mode or 10}}})
        if test:fixture(opt,code=="partial")
        result=jm.download_album('1' if test else code,option=opt,downloader=Progress,login=False,check_exception=False)
        if blocked.is_set() or _pocket.cancelled():raise RuntimeError()
        d=result.downloader
        pages=[]
        lost_chapters=0
        for photo in result.detail:
            group=d.layout.get(str(photo.photo_id))
            if not group:
                lost_chapters+=1
                pages.append(None)
            else:
                pages.extend(group)
        if len(pages)>2000:raise ValueError()
        missing=[i+1 for i,item in enumerate(pages) if not item]
        reason=errors[-1] if errors else next(iter(d.reasons.values()),'章节信息未能获取')
        if not any(pages):
            return json.dumps({'error':reason+'。请重新输入相同编号续传。'})
        note=None
        if missing:
            where='缺少 '+str(lost_chapters)+' 章，页数待确认' if lost_chapters else '缺 '+str(len(missing))+' 页（第 '+ '、'.join(map(str,missing[:6]))+' 页等）'
            note=where+' · '+reason
        return json.dumps({'title':str(result.detail.name)[:100],'pages':pages,'warning':note})
    except Exception as e:
        if test:
            import traceback
            traceback.print_exc()
        reason=errors[-1] if errors else ('设备存储异常' if isinstance(e,OSError) else '获取作品或章节失败')
        return json.dumps({'error':reason+'。已保留下载进度，可重新输入相同编号。'})


# Background transfer planning deliberately does not download or decode any images.
# Keep the original foreground downloader unchanged.
def _background_page(client, opt, image):
    url=image.download_url
    parts=urlsplit(url)
    if parts.scheme!='https' or not parts.hostname or parts.username or not parts.path.startswith('/media/'):
        raise ValueError('invalid image URL')
    # Use the same image header hook as the foreground API client.
    kwargs={'headers':jm.JmModuleConfig.new_html_headers()}
    client.update_request_with_specify_domain(kwargs,parts.hostname,is_image=True)
    forbidden={'host','content-length','accept-encoding','connection','cookie','authorization','token','tokenparam'}
    headers={str(k):str(v) for k,v in kwargs['headers'].items() if k.lower() not in forbidden}
    suffix=Path(opt.decide_image_filepath(image,ensure_exists=False)).suffix.lower()
    if suffix not in ('.jpg','.jpeg','.webp','.png','.gif','.bmp','.heic'):
        raise ValueError('unsupported suffix')
    return {'url':url,'headers':headers,'scramble':int(image.scramble_id),
            'suffix':suffix,'decode':bool(opt.decide_download_image_decode(image)),
            'identity':parts.path}


def _chapter_identity(identity):
    parts=identity.split('/')
    if len(parts)<5 or parts[:3]!=['','media','photos'] or not parts[3].isdigit():
        raise ValueError('unknown chapter identity')
    return parts[3]


def background_plan(code, directory, mode):
    global window,total,routes
    blocked.clear()
    errors.clear()
    total=0
    window=Window(0)
    routes=None
    plan_started=time.monotonic()
    try:
        if not (code.isascii() and code.isdigit() and 1<=len(code)<=9 and not code.startswith('0')):
            raise ValueError('bad id')
        order_api()
        opt=jm.JmOption.construct({'log':False,
          'dir_rule':{'base_dir':str(Path(directory).resolve()),'rule':'Bd / Pid'},
          'client':{'impl':'api','postman':{'type':'apple'},'retry_times':1},
          'download':{'cache':True}})
        client=opt.build_jm_client()
        album=client.get_album_detail(code)
        album_seconds=time.monotonic()-plan_started
        first_chapter_seconds=None
        pages=[]
        chunks=Path(directory)/'plan-parts'
        hybrid=mode==-4
        streaming=mode in (-3,-4)
        def publish(name, items):
            chunk=chunks/name
            temporary=chunk.with_suffix('.tmp')
            temporary.write_text(json.dumps({'title':str(album.name)[:100],'pages':items}))
            temporary.replace(chunk)
        saved_by_chapter={}
        saved_order=[]
        if streaming:
            chunks.mkdir(parents=True,exist_ok=True)
            prefix=Path(directory)/'plan-prefix.json'
            if prefix.exists():
                if not 0<prefix.stat().st_size<=4*1024*1024: raise ValueError('bad saved prefix')
                saved=json.loads(prefix.read_text())['pages']
                if not 1<=len(saved)<=2000: raise ValueError('bad saved prefix count')
                for item in saved:
                    chapter=_chapter_identity(item['identity'])
                    if chapter not in saved_by_chapter: saved_order.append(chapter)
                    elif saved_order[-1]!=chapter: raise ValueError('noncontiguous chapter')
                    saved_by_chapter.setdefault(chapter,[]).append(item)
        ordered = _ordered_chapters(client, album, saved_order, 3 if streaming else 1)
        for chapter_index,photo in enumerate(ordered):
            start=len(pages)
            if blocked.is_set() or _pocket.cancelled():raise RuntimeError('stopped')
            if chapter_index<len(saved_order):
                chapter=str(photo.photo_id)
                if chapter!=saved_order[chapter_index]: raise ValueError('chapter order changed')
                pages.extend(saved_by_chapter[chapter])
            else:
                if first_chapter_seconds is None:
                    first_chapter_seconds=time.monotonic()-plan_started-album_seconds
                if not len(photo):raise ValueError('empty chapter')
                for image in photo:
                    if blocked.is_set() or _pocket.cancelled():raise RuntimeError('stopped')
                    item=_background_page(client,opt,image)
                    if hybrid and isinstance(client,getattr(jm,'JmApiClient',())):
                        media=jm.JmcomicText.parse_jm_media_url(item['url'],prefer_original=False)
                        if media:
                            # The same client-owned candidates as the foreground downloader.
                            item['hosts']=media[1][:3]
                    pages.append(item)
                    if hybrid and chapter_index==0 and len(pages)==16 and len(photo)>16:
                        # Preview is deliberately NOT a resumable complete chapter.
                        publish('preview.json',pages)
                    if len(pages)>2000:raise ValueError('too many pages')
            if len(pages)>2000:raise ValueError('too many pages')
            if streaming:
                publish(f'{chapter_index}.json',pages[start:])
        if not pages or len(pages)<sum(map(len,saved_by_chapter.values())):raise ValueError('empty or shortened work')
        result={'title':str(album.name)[:100],'pages':pages}
        if hybrid:
            result.update(albumSeconds=album_seconds,firstChapterSeconds=first_chapter_seconds)
        return json.dumps(result)
    except Exception:
        return json.dumps({'error':(errors[-1] if errors else '无法准备完整章节列表')+'。请在前台重试。'})
    finally:
        if 'ordered' in locals():
            ordered.close()


def background_refresh(code, directory, mode):
    """Refresh only confirmed stale addresses; verify the whole affected chapter layout."""
    global window,total,routes
    blocked.clear()
    errors.clear()
    total=0
    window=Window(0)
    routes=None
    try:
        if not (code.isascii() and code.isdigit() and 1<=len(code)<=9 and not code.startswith('0')):
            raise ValueError('bad id')
        request_path=Path(directory)/'refresh-request.json'
        if not 0<request_path.stat().st_size<=4*1024*1024: raise ValueError('bad refresh request')
        request=json.loads(request_path.read_text())
        targets=set(request['targets'])
        expected=request['pages']
        if not targets or not 1<=len(expected)<=2000: raise ValueError('bad refresh count')
        by_chapter={}
        for item in expected:
            by_chapter.setdefault(_chapter_identity(item['identity']),[]).append(item)
        chapters={_chapter_identity(identity) for identity in targets}
        if not chapters<=set(by_chapter): raise ValueError('unknown target')
        order_api()
        opt=jm.JmOption.construct({'log':False,
          'dir_rule':{'base_dir':str(Path(directory).resolve()),'rule':'Bd / Pid'},
          'client':{'impl':'api','postman':{'type':'apple'},'retry_times':1},
          'download':{'cache':True}})
        client=opt.build_jm_client()
        album=client.get_album_detail(code)
        updated={}
        for photo in album:
            if blocked.is_set() or _pocket.cancelled(): raise RuntimeError('stopped')
            chapter=str(photo.photo_id)
            if chapter not in chapters: continue
            client.check_photo(photo)
            fresh=[_background_page(client,opt,image) for image in photo]
            before=by_chapter[chapter]
            keys=('identity','scramble','suffix','decode')
            if len(fresh)!=len(before) or any(tuple(a[k] for k in keys)!=tuple(b[k] for k in keys) for a,b in zip(fresh,before)):
                raise ValueError('chapter layout changed')
            for item in fresh:
                if item['identity'] in targets:
                    updated[item['identity']]=item
        if set(updated)!=targets: raise ValueError('missing chapter or target')
        return json.dumps({'pages':list(updated.values())})
    except Exception:
        return json.dumps({'error':(errors[-1] if errors else '无法安全刷新指定章节，原始任务已保留')+'。请检查作品状态后重试。'})


def background_decode(raw_path, output_path, url, scramble, decode):
    """Use the existing restore implementation on a completed local transfer."""
    try:
        raw=Path(raw_path)
        if not 0<raw.stat().st_size<=33554432:raise ValueError('size')
        data=raw.read_bytes()
        _pocket.dimensions(data)
        reply=Reply(data,json.dumps({'url':url,'status':200}))
        from jmcomic.jm_client_interface import JmImageResp
        JmImageResp(reply).transfer_to(output_path,scramble,bool(decode),url)
        if not 0<Path(output_path).stat().st_size<=33554432:raise ValueError('size')
        _pocket.dimensions(Path(output_path).read_bytes())
        return ''
    except OSError:
        return '保存或读取文件失败'
    except Exception:
        return '图片还原失败'
