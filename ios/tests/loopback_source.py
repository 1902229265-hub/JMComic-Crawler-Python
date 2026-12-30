# Appended ONLY to a separate simulator .app after the normal integration tests.
# No production import or patch. Reuse jmcomic parsing and the app's native transport.
def fixture(opt, partial=False):
    class Local:
        def get_album_detail(self, code, *args, **kwargs):
            self.n = 384 if str(code) == "99384" else 128
            return jm.JmAlbumDetail('1','999999','PJLoopback',[('1','1','Test')],self.n,'','','0','0',0,[],[],[],[])

        def check_photo(self, p):
            p.page_arr=[f'{i:04d}.png' for i in range(self.n)]
            p.data_original_domain='127.0.0.1:24853'
            p.data_original_0='https://127.0.0.1:24853/media/photos/1/0000.png?v=1'
            p.scramble_id = '999999'

        def update_request_with_specify_domain(self, kwargs, host, **kw):
            assert host == '127.0.0.1'
            kwargs['headers']={}

        def download_by_image_detail(self, image, path, **kwargs):
            assert urlsplit(image.download_url).netloc == '127.0.0.1:24853'
            data,info = _pocket.http("GET",image.download_url,"{}","")
            from jmcomic.jm_client_interface import JmImageResp
            JmImageResp(Reply(data,info)).transfer_to(path,999999,False,image.download_url)
    client=Local()
    opt.build_jm_client=lambda *args,**kw: client
    opt.decide_download_image_decode=lambda *args,**kw: False
    return client

def _pj_test_client(self,*args,**kwargs):
    return fixture(self)

jm.JmOption.build_jm_client = _pj_test_client
