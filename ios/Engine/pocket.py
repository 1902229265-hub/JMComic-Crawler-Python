import json,os,threading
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
        try:
            reply=Reply(*_pocket.http(method,url,json.dumps(headers),body))
        except OSError as e:
            errors.append(stage+' · 网络错误 '+str(e.errno or ''))
            raise
        if reply.status_code>=400:
            errors.append(stage+' · HTTP '+str(reply.status_code))
            if reply.status_code in (401,403,429,451):
                blocked.set()
                raise PermissionError('access denied')
        return reply

Postmans.register(AppleHTTP)

class Progress(jm.JmDownloader):
    def download_by_image_detail(self,image):
        global written
        if blocked.is_set() or _pocket.cancelled():raise RuntimeError('stopped')
        result=super().download_by_image_detail(image)
        if getattr(image,'save_path',None) and os.path.isfile(image.save_path):
            with lock:
                written+=os.path.getsize(image.save_path)
                if written>1073741824 or _pocket.progress()>2000:
                    blocked.set()
                    errors.append('超过 1 GB 或 2000 页')
                    raise ValueError('limit')
        return result

def fixture(opt):
    class Local:
        def get_album_detail(self,*a,**kw):return jm.JmAlbumDetail('1','0','Pocket JM Test',[('1','1','Test')],3,'','','0','0',0,[],[],[],[])
        def check_photo(self,p):
            p.page_arr=['001.png','002.png','003.png']
            p.data_original_domain='example.invalid'
            p.data_original_0='https://example.invalid/001.png?v=0'
        def download_by_image_detail(self,image,path,**kw):
            source=jm.JmImageTool.open_image(_pocket.sample())
            jm.JmImageTool.decode_and_save(0,source,path)
    opt.build_jm_client=lambda *a,**kw:Local()

def run(code,directory):
    global written
    written=0
    errors.clear()
    blocked.clear()
    root=Path(directory).resolve()
    try:
        test=code=='sample'
        if not test and not (code.isascii() and code.isdigit() and 1<=len(code)<=9 and not code.startswith('0')): raise ValueError('bad id')
        opt=jm.JmOption.construct({'log':False,'dir_rule':{'base_dir':str(root),'rule':'Bd / Pid'},
          'client':{'impl':'api','postman':{'type':'apple'},'retry_times':1},
          'download':{'threading':{'photo':1,'image':2}}})
        if test:fixture(opt)
        result=jm.download_album('1' if test else code,option=opt,downloader=Progress,login=False)
        if blocked.is_set() or _pocket.cancelled():raise RuntimeError()
        images=[Path(p).resolve() for p in result.manifest.image_filepath_list]
        if not images or len(images)>2000:raise ValueError()
        chapters={str(p.photo_id):i for i,p in enumerate(result.detail)}
        images.sort(key=lambda p:(chapters.get(p.parent.name,9999),int(p.stem) if p.stem.isdigit() else 0,p.name))
        items=[str(p.relative_to(root)) for p in images if p.stat().st_size>0]
        if len(items)!=len(images): raise ValueError()
        return json.dumps({'title':str(result.detail.name)[:100],'pages':items})
    except Exception as e:
        if code=='sample':
            import traceback
            traceback.print_exc()
        return json.dumps({'error':errors[-1] if errors else '下载引擎 · '+type(e).__name__})
