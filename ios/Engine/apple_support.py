"""Minimal platform backends for the synchronous client. No network discovery here."""
import json
import _pocket

class AES:
    MODE_ECB=1
    @classmethod
    def new(cls,key,mode):
        if mode!=cls.MODE_ECB: raise ValueError('Unsupported mode')
        return cls(key)
    def __init__(self,key): self.key=key
    def decrypt(self,data): return _pocket.aes(self.key,data)

class Surface:
    def __init__(self,size,raw=None):
        self.size=size
        self.raw=raw
        self.draw=[]
    def crop(self,rect): return self.raw,rect
    def paste(self,part,dest):
        raw,src=part
        if self.raw is not None and self.raw is not raw: raise ValueError()
        self.raw=raw
        self.draw.append([src,dest])
    def save(self,path):
        _pocket.render(self.raw,json.dumps(self.draw),str(path))
    def close(self): self.raw=None

class Image:
    Image=Surface
    @staticmethod
    def open(fp):
        if isinstance(fp,str):
            with open(fp,'rb') as file: raw=file.read()
        else: raw=fp.read()
        return Surface(_pocket.dimensions(raw),raw)
    @staticmethod
    def new(mode,size): return Surface(size)
