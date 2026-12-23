"""Bundle the repository's synchronous jmcomic engine, without desktop extensions."""
from pathlib import Path
import shutil,sys
src=Path(sys.argv[1]) if len(sys.argv)>1 else Path('../src/jmcomic')
out=Path('Embedded/jmcomic')
if out.exists(): shutil.rmtree(out)
out.mkdir(parents=True)
for p in src.glob('*.py'):
    code=p.read_text('utf-8')
    if p.name=='__init__.py':
        code='\n'.join(x for x in code.splitlines() if not x.startswith('from .jm_async_client import'))+'\n'
    if p.name=='jm_toolkit.py':
        assert 'from PIL import Image' in code and 'from Crypto.Cipher import AES' in code
        code=code.replace('from PIL import Image','from apple_support import Image').replace('from Crypto.Cipher import AES','from apple_support import AES')
    (out/p.name).write_text(code,encoding='utf-8')
for name in ('apple_support.py','pocket.py'): shutil.copyfile('Engine/'+name,'Embedded/'+name)
for path in [Path('../LICENSE'),Path('../LICENSE.txt')]:
    if path.exists(): shutil.copyfile(path,'Embedded/JM-LICENSE.txt')
