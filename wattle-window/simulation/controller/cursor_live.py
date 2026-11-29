"""Real cursor shape/fallback visibility and focus ownership on frozen private Snowman."""
from pathlib import Path
import argparse,hashlib,json,os,subprocess,time
import numpy as np
from fixture import Fixture
from support import Pipe,sample,stop,wait,require,dump,digest

ap=argparse.ArgumentParser()
ap.add_argument("--out",type=Path,required=True)
ap.add_argument("--binary",type=Path,required=True)
ap.add_argument("--mode",choices=("prefer_shape","shm"),required=True)
ap.add_argument("--hash-only",action="store_true")
ap.add_argument("--backend",choices=("native","libwayland"));a=ap.parse_args()
out=a.out.resolve();out.mkdir(mode=0o700)
binary=a.binary.resolve(strict=True)
f=None;child=None
receipt={"result":"started","artifact":digest(binary),"mode":a.mode,"stages":[]}
A,B,C="HEADLESS-2","HEADLESS-1","HEADLESS-3"
blue=np.array((34,68,170),dtype=np.uint8)
# Independent logical arrow oracle, for exact 1x/2x capture.
arrow=np.zeros((24,24,4),dtype=np.uint8)
for y in range(24):
 for x in range(24):
  if 1<=y<=20 and x>=1 and (x<=min(y,13) or (y>=12 and 5<=x<=8)):
   arrow[y,x,:]=(255,255,255,255) if 3<=y<=17 and x>=2 and x+1<=min(y,12) else (21,21,21,255)

def capture(name,scale,logical,include_cursor):
 cmd=["grim","-o",name,"-s",str(scale),"-t","ppm"]
 if include_cursor:cmd.append("-c")
 raw=subprocess.check_output(cmd+["-"],env=f.env,stderr=subprocess.PIPE,timeout=5)
 magic,dims,maxval,data=raw.split(b"\n",3);w,h=map(int,dims.split())
 require(magic==b"P6" and maxval==b"255" and len(data)==w*h*3,"capture format")
 if (w,h)!=(int(logical[0]*scale),int(logical[1]*scale)):return None
 return raw,np.frombuffer(data,dtype=np.uint8).reshape(h,w,3)

def visual(name,scale,logical,pos,hidden=False,exact=True):
 def check():
  plain=capture(name,scale,logical,False)
  shown=capture(name,scale,logical,True)
  if plain is None or shown is None:return None
  raw_base,base=plain;raw_seen,seen=shown
  if not np.all(base==blue):return None
  diff=np.any(seen!=base,axis=2)
  if hidden:
   if diff.any():return None
   bounds=None
  else:
   if not diff.any():return None
   ys,xs=np.where(diff)
   bounds=[int(xs.min()),int(ys.min()),int(xs.max()+1),int(ys.max()+1)]
   px,py=(v*scale for v in pos)
   if not (px-64*scale<=bounds[0]<=px+32*scale and py-64*scale<=bounds[1]<=py+32*scale and
           bounds[2]<=px+64*scale and bounds[3]<=py+64*scale):
    return None
   if a.mode=="shm" and exact and scale in (1,2):
    factor=int(scale)
    mask=np.repeat(np.repeat(arrow,factor,axis=0),factor,axis=1)
    expected=base.copy()
    x=int((pos[0]-1)*scale);y=int((pos[1]-1)*scale)
    region=expected[y:y+24*factor,x:x+24*factor]
    region[mask[:,:,3]!=0]=mask[:,:,:3][mask[:,:,3]!=0]
    if not np.array_equal(expected,seen):
     dump(out/"last-mismatch.json",{"output":name,"scale":scale,"bounds":bounds,"diff_pixels":int(diff.sum()),"different_from_expected":int(np.any(expected!=seen,axis=2).sum())})
     (out/"last-mismatch.ppm").write_bytes(raw_seen)
     return None
  return {"plain":raw_base,"cursor":raw_seen,"bounds":bounds,"changed_pixels":int(diff.sum())}
 return wait(check,"exact cursor visibility "+name,6)

try:
 f=Fixture(out);receipt["config"]=f.config;receipt["compositor"]=digest(f.snow)
 f.start_input()
 with (out/"canary.stderr").open("wb") as log:
  child=subprocess.Popen(["taskset","-c","5",str(binary)]+([a.backend] if a.backend else [])+["cursor",a.mode],env=f.env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,bufsize=0,start_new_session=True)
 pipe=Pipe(child)
 def descriptors():return {n.name:os.readlink(n) for n in (Path("/proc")/str(child.pid)/"fd").iterdir()}
 def snapshot():
  p=sample(child.pid)
  p["main_task_runtime_ns"]=int((Path("/proc")/str(child.pid)/"schedstat").read_text().split()[0])
  return p
 receipt["cold"]=pipe.stage("cold",child.pid);receipt["cold"]["descriptors"]=descriptors()
 receipt["cold_sample"]=snapshot()
 pipe.send(b"s")
 line=pipe.line();require(line[0]=="ready" and len(line)==3,str(line));stamp_a,stamp_b=map(int,line[1:])
 def point(name,x,y):
  mons=f.call("monitor","list");outputs=f.call("output","list")
  wanted=next(m for m in mons if m["name"]==name)["id"]
  r=next(o["bounds"] for o in outputs if o["id"]==wanted)
  rects=[o["bounds"] for o in outputs];minx=min(r["x"] for r in rects);miny=min(r["y"] for r in rects)
  maxx=max(r["x"]+r["width"] for r in rects);maxy=max(r["y"]+r["height"] for r in rects)
  cmd=f'point {r["x"]+x-minx} {r["y"]+y-miny} {maxx-minx} {maxy-miny}'
  f.input.stdin.write(cmd.encode()+b"\n");f.input.stdin.flush();f.wait_event("motion_processed")
 def stage(command,label,name,scale,logical,pos,stamp,hidden=False):
  if command:pipe.send(command.encode())
  line=pipe.line();require(line[:2]==["cursor",label] and len(line)==15,str(line))
  r={"state":line[2],**dict(zip(("surface","pointer","occurrence","serial","buffer","device","allocations","publications","scale","x","y","manager"),map(int,line[3:])))}
  require(r["surface"]==stamp and r["scale"]==int(scale*120) and (r["x"],r["y"])==(pos[0]*256,pos[1]*256),str(r))
  expect="hidden" if hidden else "shape" if a.mode=="prefer_shape" else "fallback"
  require(r["state"]==expect,"actual selected path")
  if a.mode=="shm":require(r["allocations"]==1 and r["buffer"]!=0 and r["manager"]==r["device"]==0,"immutable fallback owner")
  else:require(r["allocations"]==r["buffer"]==0 and r["manager"]!=0 and r["device"]!=0,"shape-only owner")
  v=visual(name,scale,logical,pos,hidden)
  captures={k:hashlib.sha256(v[k]).hexdigest() for k in ("plain","cursor")}
  if not a.hash_only:
   for k in captures:(out/f"{label}-{k}.ppm").write_bytes(v[k])
  r.update(label=label,output=name,captures=captures,bounds=v["bounds"],changed_pixels=v["changed_pixels"],proc=snapshot())
  receipt["stages"].append(r);dump(out/"receipt.json",receipt)
  print(label,r["state"],r["bounds"],r["changed_pixels"],"buffer",r["buffer"],"device",r["device"],flush=True)
  return r
 point(A,640,360)
 first=stage("f","default",A,1,(1280,720),(640,360),stamp_a)
 text=stage("t","text",A,1,(1280,720),(640,360),stamp_a)
 require((text["captures"]["cursor"]!=first["captures"]["cursor"])==(a.mode=="prefer_shape"),"shape change or explicit unsupported refusal")
 hidden=stage("h","hidden",A,1,(1280,720),(640,360),stamp_a,True)
 require(hidden["captures"]["cursor"]==hidden["captures"]["plain"],"hidden exact")
 restored=stage("r","restored",A,1,(1280,720),(640,360),stamp_a)
 require(restored["captures"]["cursor"]==first["captures"]["cursor"],"show restores original cursor")
 status=f.call("session","status")
 payload={"schema":"snowman-display-config/v1","display_revision":status["display_revision"],"heads":[
 {"id":1,"enabled":True,"custom_mode":{"width":2560,"height":1440,"refresh_mhz":60000},"scale":2,"at":{"x":0,"y":0}},
 {"id":2,"enabled":True,"custom_mode":{"width":1792,"height":1120,"refresh_mhz":60000},"scale":1.75,"at":{"x":1280,"y":0}}]}
 path=f.root/"display.json";path.write_text(json.dumps(payload));result=f.call("display","apply",path);require(result["status"]=="applied","density change")
 point(A,640,360)
 dense=stage("d","dense",A,2,(1280,720),(640,360),stamp_a)
 point(B,512,320)
 migrated=stage("m","migrated",B,1.75,(1024,640),(512,320),stamp_b)
 require(migrated["pointer"]==first["pointer"] and migrated["occurrence"]!=first["occurrence"],"same pointer fresh target")
 f.select_output(2)
 f.stop_input();pipe.send(b"c")
 line=pipe.line();require(line[:1]==["lost"] and len(line)==3,str(line))
 require(int(line[1])==first["buffer"] and int(line[2])==first["allocations"],"retained immutable storage")
 receipt["lost"]=list(map(int,line[1:]))
 f.start_input(recover=True)
 point(B,512,320)
 recovered=stage("n","recovered",B,1.75,(1024,640),(512,320),stamp_b)
 require(recovered["pointer"]!=first["pointer"],"fresh pointer after loss")
 require(recovered["captures"]["cursor"]==migrated["captures"]["cursor"],"same recovered cursor pixels")
 point(A,640,360)
 pre=stage("a","before-hotplug",A,2,(1280,720),(640,360),stamp_a)
 f.replug()
 removed=wait(lambda:(m if len(m:=f.call("monitor","list"))==1 else None),"actual output removal")
 require(removed[0]["id"]==2,"surviving output")
 pipe.send(b"x")
 require(pipe.line()==["output-retired",str(stamp_a),str(stamp_b)],"retired exact output target")
 # The recovered actor was created on surviving B; retain its
 # actual device across the removal of A.
 require(f.input.poll() is None,"surviving input actor")
 f.replug()
 replacement=wait(lambda:(m if len(m:=f.call("monitor","list"))==2 else None),"actual output replug")
 require({(m["id"],m["name"]) for m in replacement}=={(2,B),(3,C)},"fresh output")
 pipe.send(b"y")
 line=pipe.line();require(line[:1]==["replacement"] and len(line)==3 and int(line[1])!=stamp_a and int(line[2])==stamp_b,str(line))
 stamp_c=int(line[1])
 point(C,640,360)
 repl=stage("p","replacement",C,1,(1280,720),(640,360),stamp_c)
 require(repl["captures"]["cursor"]==first["captures"]["cursor"],"same replacement cursor")
 require(repl["pointer"]==pre["pointer"] and repl["device"]==pre["device"] and repl["occurrence"]!=pre["occurrence"],"hotplug preserves surviving pointer/device, fresh focus")
 if a.mode=="shm":
  require({x["buffer"] for x in receipt["stages"]}=={first["buffer"]},"one immutable buffer throughout")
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
 maps=(Path("/proc")/str(child.pid)/"maps").read_text()
 require("memfd:wattle-cpu-buffer" not in maps and "memfd:wattle-cursor" not in maps,"mapping restoration")
 receipt["retired"]={}
 for name,scale,logical in ((B,1.75,(1024,640)),(C,1,(1280,720))):
  def black():
   result=capture(name,scale,logical,False)
   return result[0] if result is not None and not np.any(result[1]) else None
  raw=wait(black,"retired empty output "+name,6)
  receipt["retired"][name]=hashlib.sha256(raw).hexdigest()
  if not a.hash_only:(out/f"retired-{name}.ppm").write_bytes(raw)
 pipe.send(b"z");require(child.wait(timeout=6)==0,"canary exit")
 log=(out/"compositor.log").read_text(errors="replace")
 receipt["hotplug_log"]=[s for s in log.splitlines() if "SNOWMAN_HEADLESS_OBJECT_" in s]
 require(len(receipt["hotplug_log"])==2 and "error in client communication" not in log and f.server.poll() is None,"actual hook/protocol")
 receipt["result"]="pass"
 print("PASS 9 cursor stages, 20 captures, actual density/device/hotplug and retirement",flush=True)
except BaseException as err:
 receipt["result"]="failed";receipt["error"]=str(err);raise
finally:
 if child:stop(child)
 if f:f.close();receipt["runtime_cleaned"]=not f.root.exists()
 dump(out/"receipt.json",receipt)
