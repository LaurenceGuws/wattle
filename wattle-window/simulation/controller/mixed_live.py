"""Two actual backend connections in one process/domain; exact output oracle."""
from pathlib import Path
import argparse,hashlib,json,os,subprocess,time
from fixture import Fixture
from support import Pipe,sample,stop,wait,require,dump,digest

ap=argparse.ArgumentParser()
ap.add_argument("--out",type=Path,required=True)
ap.add_argument("--binary",type=Path,required=True)
a=ap.parse_args()
out=a.out.resolve();out.mkdir(mode=0o700)
binary=a.binary.resolve(strict=True)
f=None;child=None
receipt={"result":"started","artifact":digest(binary),"stages":[]}
def capture(name,scale,logical,color):
    raw=subprocess.check_output(["grim","-o",name,"-s",str(scale),"-t","ppm","-"],env=f.env,stderr=subprocess.PIPE,timeout=5)
    magic,dims,maxval,data=raw.split(b"\n",3);w,h=map(int,dims.split())
    require(magic==b"P6" and maxval==b"255" and len(data)==w*h*3,"capture format")
    if (w,h)!=(int(logical[0]*scale),int(logical[1]*scale)):return None
    blank=bytes(w*3)
    if color:
        margin=int(16*scale);lw=int(128*scale);lh=int(64*scale)
        require(margin+lw<=w and margin+lh<=h,"capture rectangle bounds")
        row=bytes((w-margin-lw)*3)+bytes(color)*lw+bytes(margin*3)
        expected=blank*margin+row*lh+blank*(h-margin-lh)
    else:
        expected=blank*h
    if expected!=data:
        (out/"last-mismatch.ppm").write_bytes(raw)
        return None
    return raw
try:
    f=Fixture(out);receipt["config"]=f.config;receipt["compositor"]=digest(f.snow)
    with (out/"canary.stderr").open("wb") as log:
        child=subprocess.Popen(["taskset","-c","5",str(binary),"mixed"],env=f.env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,bufsize=0,start_new_session=True)
    pipe=Pipe(child)
    def descriptors():return {n.name:os.readlink(n) for n in (Path("/proc")/str(child.pid)/"fd").iterdir()}
    receipt["cold"]=pipe.stage("cold",child.pid)
    receipt["cold"]["descriptors"]=descriptors()
    stamps={}
    for command,stage,roles,count,ac,bc in (
        ("s","both",("a","b"),2,(17,204,85),(204,153,51)),
        ("r","survivor",("b",),1,None,(153,51,204)),
        ("n","reopened",("a","b"),2,(17,204,85),(153,51,204)),
    ):
        pipe.send(command.encode())
        state={}
        for n in roles:
            line=pipe.line();require(line[:2]==["layer",n] and len(line)==9,str(line))
            d=dict(zip(("stamp","scale","presents","frames","releases","width","height"),map(int,line[2:])))
            require(d["presents"]==d["frames"]==d["releases"] and d["presents"]>0,"pacing")
            require((d["scale"],d["width"],d["height"])==((120,128,64) if n=="a" else (180,192,96)),"scale/layout")
            if n=="a" and stage=="reopened":
                require(d["stamp"]!=stamps["a"],"new Zig occurrence")
                stamps["a"]=d["stamp"]
            else:require(d["stamp"]==stamps.setdefault(n,d["stamp"]),"surviving role stamp")
            state[n]=d
        line=pipe.line();require(line[:2]==["stage",stage] and len(line)==4,str(line))
        owners,mapped=map(int,line[2:])
        require(owners==count,"shared claim count")
        require(mapped==sum(x["width"]*x["height"]*4 for x in state.values()),"settled mapped bytes")
        caps={}
        for name,scale,logical,color in (("HEADLESS-2",1,(1280,720),ac),("HEADLESS-1",1.5,(1024,640),bc)):
            raw=wait(lambda:capture(name,scale,logical,color),"exact mixed pixels "+name,6)
            caps[name]=hashlib.sha256(raw).hexdigest()
            (out/f"{stage}-{name}.ppm").write_bytes(raw)
        receipt["stages"].append({"stage":stage,"roles":state,"owners":owners,"mapped_bytes":mapped,"captures":caps,"proc":sample(child.pid)})
        dump(out/"receipt.json",receipt)
        print(stage,state,"owners",owners,"mapped",mapped,flush=True)
    before=sample(child.pid);time.sleep(1);after=sample(child.pid)
    receipt["idle"]={k:after[k]-before[k] for k in ("cpu_ticks","user_ticks","system_ticks")}
    require(receipt["idle"]["cpu_ticks"]==0,"idle CPU")
    pipe.send(b"q")
    line=pipe.line();require(line[0]=="leases" and len(line)==5,str(line))
    receipt["leases"]=dict(zip(("prepared","completed","cancelled","blocked"),map(int,line[1:])))
    require(receipt["leases"]["prepared"]==receipt["leases"]["completed"]+receipt["leases"]["cancelled"],"lease retirement")
    receipt["released"]=pipe.stage("released",child.pid);receipt["released"]["descriptors"]=descriptors()
    require(receipt["released"]["descriptors"]==receipt["cold"]["descriptors"],"FD restoration")
    alloc=receipt["released"]["alloc"];require(alloc["live_bytes"]==0 and alloc["allocations"]==alloc["frees"],"allocations")
    require("memfd:wattle-cpu-buffer" not in (Path("/proc")/str(child.pid)/"maps").read_text(),"SHM retirement")
    receipt["retired"]={}
    for name,scale,logical in (("HEADLESS-2",1,(1280,720)),("HEADLESS-1",1.5,(1024,640))):
        raw=wait(lambda:capture(name,scale,logical,None),"empty output "+name,6)
        (out/f"retired-{name}.ppm").write_bytes(raw)
        receipt["retired"][name]=hashlib.sha256(raw).hexdigest()
    pipe.send(b"x");require(child.wait(timeout=6)==0,"canary exit")
    require(f.server.poll() is None and "error in client communication" not in (out/"compositor.log").read_text(),"protocol")
    receipt["result"]="pass"
    print("PASS same process, one domain, 2->1->2->0 owners, 8 exact captures",flush=True)
except BaseException as err:
    receipt["result"]="failed";receipt["error"]=str(err);raise
finally:
    if child:stop(child)
    if f:f.close();receipt["runtime_cleaned"]=not f.root.exists()
    dump(out/"receipt.json",receipt)
