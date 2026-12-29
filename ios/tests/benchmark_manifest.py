"""Controlled manifest-write workload; host filesystem/JSON only, not iPhone timing."""
import json, os, statistics, tempfile, time
from pathlib import Path

PAGES = [{"url":f"https://example.invalid/media/photos/{i//100}/{i:05}.png",
          "identity":f"/media/photos/{i//100}/{i:05}.png",
          "headers":{"Referer":"https://example.invalid/","User-Agent":"PocketJM synthetic fixture"},
          "scramble":123,"suffix":".png","decode":True} for i in range(1964)]

def trial(interval):
    with tempfile.TemporaryDirectory() as directory:
        out=Path(directory)/"job.json"
        tmp=out.with_suffix(".tmp")
        sizes={}
        writes=bytes_written=0
        started=time.perf_counter()
        last=0.0
        for i in range(1845):
            sizes[i]=150000
            logical_time=(i+1)/6.60 # same event timing as user's reported run
            if logical_time-last>=interval or i==1844:
                encoded=json.dumps({"pages":PAGES,"sizes":sizes},separators=(",",":")).encode()
                tmp.write_bytes(encoded); os.replace(tmp,out)
                writes+=1; bytes_written+=len(encoded); last=logical_time
        elapsed=time.perf_counter()-started
        assert len(json.loads(out.read_text())["sizes"])==1845
        return elapsed,writes,bytes_written

if __name__=="__main__":
    old,new=[],[]
    for i in range(3):
        old.append(trial(0))
        new.append(trial(.75))
    for label,result in (("per page",old),("750ms coalescing",new)):
        print(label, "median host CPU+I/O seconds:",round(statistics.median(x[0] for x in result),3),
              "writes:",result[0][1],"bytes:",result[0][2])
