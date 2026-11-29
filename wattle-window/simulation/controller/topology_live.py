"""Actual mixed-density and replug proof; one shared canary per lane."""
from fixture import Fixture
from support import Pipe,sample,stop,wait,require,dump,digest
from pathlib import Path
import argparse,hashlib,json,os,subprocess,time
import numpy as np

ap=argparse.ArgumentParser()
ap.add_argument("--out",type=Path,required=True)
ap.add_argument("--binary",type=Path,required=True)
ap.add_argument("--hash-only",action="store_true")
ap.add_argument("--backend",choices=("native","libwayland"))
a=ap.parse_args()
out=a.out.resolve();out.mkdir(mode=0o700)
binary=a.binary.resolve(strict=True)
f=None;child=None
receipt={"result":"started","artifact":digest(binary),"selection":a.backend,"stages":[]}
A,B,C="HEADLESS-2","HEADLESS-1","HEADLESS-3"
top_color=(34,68,170);colors={"a":(17,204,85),"b":(204,153,51)}
specs=(
 ("s",A,180,True,True,True),
 ("d",A,210,True,True,True),
 ("m",B,210,True,True,True),
 ("a",A,210,True,True,True),
 ("o",A,210,True,False,False),
 ("e",A,210,True,True,True),
 ("t",B,210,True,True,True),
 ("h",B,210,False,True,True),
 ("n",B,210,True,True,True),
 ("r",B,210,False,True,True),
 ("l",B,210,False,False,True),
 ("q",None,210,False,False,True),
)
def capture(name,logical,scale,has_top,layer):
    raw=subprocess.check_output(["grim","-o",name,"-s",str(scale/120),"-t","ppm","-"],env=f.env,stderr=subprocess.PIPE,timeout=5)
    magic,dims,maxval,data=raw.split(b"\n",3);w,h=map(int,dims.split())
    require(magic==b"P6" and maxval==b"255" and len(data)==w*h*3,"capture format")
    if (w,h)!=(logical[0]*scale//120,logical[1]*scale//120):return None
    expected=np.empty((h,w,3),dtype=np.uint8);expected[:]=top_color if has_top else (0,0,0)
    if layer:
        margin=16*scale//120;lw=128*scale//120;lh=64*scale//120
        expected[margin:margin+lh,w-margin-lw:w-margin]=colors[layer]
    observed=np.frombuffer(data,dtype=np.uint8).reshape(h,w,3)
    if not np.array_equal(observed,expected):
        (out/"last-mismatch.ppm").write_bytes(raw)
        (out/"last-mismatch.json").write_text(json.dumps({"name":name,"size":[w,h],"different":int(np.any(expected!=observed,axis=2).sum()),"colors":np.unique(observed[::16,::16].reshape(-1,3),axis=0).tolist()[:30]})+"\n")
        return None
    return raw
try:
    f=Fixture(out)
    receipt["config"]=f.config
    receipt["compositor"]=digest(f.snow)
    receipt["input_fixture"]=digest(f.actor)
    receipt["initial_monitors"]=f.call("monitor","list")
    require([(m["id"],m["name"]) for m in receipt["initial_monitors"]]==[(1,A),(2,B)],"frozen output identity")
    f.start_input()
    f.select_output(1)
    receipt["before"]=f.call("session","status")
    with (out/"canary.stderr").open("wb") as log:
        child=subprocess.Popen(["taskset","-c","5",str(binary)]+([a.backend] if a.backend else [])+["topology"],env=f.env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,bufsize=0,start_new_session=True)
    pipe=Pipe(child)
    def descriptors():return {n.name:os.readlink(n) for n in (Path("/proc")/str(child.pid)/"fd").iterdir()}
    receipt["cold"]=pipe.stage("cold",child.pid)
    receipt["cold"]["descriptors"]=descriptors()
    stamps={};output_stamps={};window_id=None;workspace_id=None;prior=None
    fields=("stamp","scale","logical_width","logical_height","physical_width","physical_height","configures","presents","frames","releases")
    for i,(cmd,top_output,bscale,layer_a,layer_b,b_enabled) in enumerate(specs):
        change=None
        t0=time.monotonic_ns()
        if cmd=="d":
            status=f.call("session","status")
            payload={"schema":"snowman-display-config/v1","display_revision":status["display_revision"],"heads":[
                {"id":1,"enabled":True,"custom_mode":{"width":1280,"height":720,"refresh_mhz":60000},"scale":1,"at":{"x":0,"y":0}},
                {"id":2,"enabled":True,"custom_mode":{"width":1792,"height":1120,"refresh_mhz":60000},"scale":1.75,"at":{"x":1280,"y":0}}]}
            path=f.root/"display.json";path.write_text(json.dumps(payload))
            result=f.call("display","apply",path);require(result["status"]=="applied",str(result))
            change={"request":payload,"result":result}
        elif cmd in ("m","a","t"):
            target=1 if cmd=="a" else 2
            change=f.migrate(workspace_id,target)
            if cmd=="t":f.stop_input()
        elif cmd=="o":
            change=f.call("monitor","disable",B)
            require(change["id"]==2 and not change["enabled"] and change["changed"],"disable connected monitor")
        elif cmd=="e":
            change=f.call("monitor","enable",B)
            require(change["id"]==2 and change["enabled"] and change["changed"],"same connected monitor reenabled")
        elif cmd=="h":
            pipe.send(b"p")
            line=pipe.line();require(line[0]=="armed" and len(line)==4,str(line))
            receipt["armed"]=list(map(int,line[1:]))
            require(receipt["armed"][0]==stamps["a"] and receipt["armed"][2]>=1,"outstanding local frame+buffer")
            t0=time.monotonic_ns()
            f.replug()
            change=wait(lambda:(m if len(m:=f.call("monitor","list"))==1 else None),"actual backend destruction")
            require(change[0]["id"]==2 and change[0]["name"]==B,"actual surviving output")
        elif cmd=="n":
            f.replug()
            change=wait(lambda:(m if len(m:=f.call("monitor","list"))==2 else None),"actual backend replacement")
            require({(m["id"],m["name"]) for m in change}=={(2,B),(3,C)},"fresh monitor occurrence")
        pipe.send(cmd.encode())
        if cmd=="h":
            line=pipe.line();require(line[0]=="closed-pending" and len(line)==4,str(line))
            receipt["closed_pending"]=dict(zip(("presents","frames","releases"),map(int,line[1:])))
        roles={}
        wanted=(["top"] if top_output else [])+(["a"] if layer_a else [])+(["b"] if layer_b else [])
        for name in wanted:
            line=pipe.line();require(line[:2]==["role",name] and len(line)==12,str(line))
            role=dict(zip(fields,map(int,line[2:])))
            scale=120 if name=="a" or (name=="top" and top_output==A) else bscale
            logical=(1280,720) if name=="top" and top_output==A else (1024,640) if name=="top" else (128,64)
            require(role["scale"]==scale and (role["logical_width"],role["logical_height"])==logical,str(role))
            require((role["physical_width"],role["physical_height"])==(logical[0]*scale//120,logical[1]*scale//120),str(role))
            require(role["frames"]==role["presents"]==role["releases"] and role["presents"]>0 and role["configures"]>0,"role pacing")
            if (cmd=="e" and name=="b") or (cmd=="n" and name=="a"):
                require(role["stamp"]!=stamps[name],"fresh recovered layer")
                stamps[name]=role["stamp"]
            else:require(role["stamp"]==stamps.setdefault(name,role["stamp"]),"unaffected surface identity")
            roles[name]=role
        line=pipe.line();require(line[0]=="outputs" and len(line)==4,str(line))
        seen=dict(zip((A,B,C),map(int,line[1:])))
        expected_active={A,B} if i<4 or 5<=i<7 else {A} if i==4 else {B} if i==7 else {B,C}
        require({name for name,stamp in seen.items() if stamp}==expected_active,str(seen))
        for name,stamp in seen.items():
            if not stamp:continue
            if cmd=="e" and name==B:
                require(stamp!=output_stamps[B],"new wl_output after temporary disable")
                output_stamps[B]=stamp
            elif name==C and cmd=="n":
                require(stamp not in output_stamps.values(),"replacement output stamp")
                output_stamps[C]=stamp
            else:require(stamp==output_stamps.setdefault(name,stamp),"unaffected wl_output occurrence")
        alloc=pipe.stage("sample",child.pid)
        line=pipe.line();require(line[:3]==["stage",str(i),cmd] and len(line)==7,str(line))
        cpu_ns,client_wall_ns,mapped,peak=map(int,line[3:])
        control_to_settle_ns=time.monotonic_ns()-t0
        require(mapped==sum(r["physical_width"]*r["physical_height"]*4 for r in roles.values()),"exact settled mapping bytes")
        windows=f.call("window","list")
        if top_output:
            require(len(windows)==1 and windows[0]["app_id"]=="wattle-mixed-topology" and windows[0]["mapped"],"one original XDG window")
            w=windows[0]
            if window_id is None:window_id=w["id"];workspace_id=w["workspace_id"]
            require(w["id"]==window_id and w["workspace_id"]==workspace_id,"window/workspace identity")
            require(w["output_id"]==(1 if top_output==A else 2),"actual migration output")
            require((w["geometry"]["width"],w["geometry"]["height"])==((1280,720) if top_output==A else (1024,640)),"actual logical extent")
        else:require(windows==[],"window retirement")
        monitors=f.call("monitor","list")
        output_records=f.call("output","list")
        require({m["name"] for m in monitors if m["enabled"]}==expected_active,"native topology")
        if cmd=="o":require(len(monitors)==2 and next(m for m in monitors if m["name"]==B)["id"]==2,"connected disabled monitor preserved")
        captures={}
        for name in sorted(expected_active):
            logical=(1024,640) if name==B else (1280,720)
            scale=bscale if name==B else 120
            layer=("b" if layer_b else None) if name==B else ("a" if layer_a else None)
            raw=wait(lambda:capture(name,logical,scale,name==top_output,layer),"exact output pixels "+name,6)
            captures[name]=hashlib.sha256(raw).hexdigest()
            if not a.hash_only:(out/f"{i:02d}-{name}.ppm").write_bytes(raw)
        if cmd=="d":
            require(roles["a"]["presents"]==prior["roles"]["a"]["presents"] and roles["top"]["presents"]==prior["roles"]["top"]["presents"],"B scale must not repaint A")
        row={"stage":i,"action":cmd,"change":change,"roles":roles,"outputs":seen,"monitors":monitors,"output_records":output_records,"windows":windows,"captures":captures,"client_cpu_ns":cpu_ns,"client_settle_ns":client_wall_ns,"control_to_settle_ns":control_to_settle_ns,"control_to_visible_ns":time.monotonic_ns()-t0,"mapped_bytes":mapped,"peak_mapped_bytes":peak,"proc":sample(child.pid),"alloc":alloc["alloc"]}
        receipt["stages"].append(row);dump(out/"receipt.json",receipt);prior=row
        print(cmd,"outputs",seen,"roles",[(n,r["scale"],r["presents"],r["stamp"]) for n,r in roles.items()],"CPU us",round(cpu_ns/1000,1),"mapped",mapped,flush=True)
        if cmd=="n":
            before=sample(child.pid);time.sleep(1);after=sample(child.pid)
            receipt["idle"]={k:after[k]-before[k] for k in ("cpu_ticks","user_ticks","system_ticks")}
            require(receipt["idle"]["cpu_ticks"]==0,"idle CPU")
    line=pipe.line();require(line[0]=="leases" and len(line)==5,str(line))
    receipt["leases"]=dict(zip(("prepared","completed","cancelled","blocked"),map(int,line[1:])))
    require(receipt["leases"]["prepared"]==receipt["leases"]["completed"]+receipt["leases"]["cancelled"],"unretired read")
    receipt["released"]=pipe.stage("released",child.pid);receipt["released"]["descriptors"]=descriptors()
    require(receipt["released"]["descriptors"]==receipt["cold"]["descriptors"],"descriptor ownership drift")
    require(receipt["released"]["alloc"]["live_bytes"]==0 and receipt["released"]["alloc"]["allocations"]==receipt["released"]["alloc"]["frees"],"allocator cleanup")
    require("memfd:wattle-cpu-buffer" not in (Path("/proc")/str(child.pid)/"maps").read_text(),"SHM mapping leak")
    pipe.send(b"x");require(child.wait(timeout=6)==0,"canary exit")
    receipt["after"]=f.call("session","status");require(receipt["after"]["window_count"]==0,"window leak")
    log=(out/"compositor.log").read_text(errors="replace")
    receipt["hotplug_log"]=[s for s in log.splitlines() if "SNOWMAN_HEADLESS_OBJECT_" in s]
    require(len(receipt["hotplug_log"])==2,"actual output object receipts")
    require("error in client communication" not in log and f.server.poll() is None,"compositor protocol/lifetime")
    receipt["result"]="pass"
    print("PASS",len(receipt["stages"]),"topology stages",sum(len(x["captures"]) for x in receipt["stages"]),"exact full-output captures",flush=True)
except BaseException as err:
    receipt["result"]="failed";receipt["error"]=str(err);raise
finally:
    if child:stop(child)
    if f:f.close();receipt["runtime_cleaned"]=not f.root.exists()
    dump(out/"receipt.json",receipt)
