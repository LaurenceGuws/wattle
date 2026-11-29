"""Actual private keyboard/pointer event and XKB boundary witness."""
from pathlib import Path
import argparse,hashlib,json,os,subprocess,time
from fixture import Fixture
from support import Pipe,sample,stop,require,dump,digest
ap=argparse.ArgumentParser();ap.add_argument("--out",type=Path,required=True);ap.add_argument("--binary",type=Path,required=True);ap.add_argument("--trace",action="store_true");ap.add_argument("--baseline",action="store_true");ap.add_argument("--previous-owner",action="store_true");ap.add_argument("--compose",action="store_true");ap.add_argument("--backend",choices=("native","libwayland"));a=ap.parse_args()
out=a.out.resolve();out.mkdir(mode=0o700)
binary=a.binary.resolve(strict=True)
f=None;child=None;receipt={"result":"started","artifact":digest(binary),"baseline":a.baseline,"previous_owner":a.previous_owner,"compose":a.compose}
try:
 f=Fixture(out);receipt["config"]=f.config;receipt["compositor"]=digest(f.snow);receipt["actor"]=digest(f.actor)
 f.start_input();f.select_output(1)
 with (out/"canary.stderr").open("wb") as log:
  child=subprocess.Popen(["taskset","-c","5",str(binary)]+([a.backend] if a.backend else [])+["input"]+(["compose"] if a.compose else []),env={**f.env,**({"WAYLAND_DEBUG":"client"} if a.trace else {})},stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,bufsize=0,start_new_session=True)
 pipe=Pipe(child)
 def descriptors():return {n.name:os.readlink(n) for n in (Path("/proc")/str(child.pid)/"fd").iterdir()}
 def snapshot():
  proc=sample(child.pid)
  proc["main_task_runtime_ns"]=int((Path("/proc")/str(child.pid)/"schedstat").read_text().split()[0])
  return proc
 receipt["cold"]=pipe.stage("cold",child.pid);receipt["cold"]["descriptors"]=descriptors()
 receipt["cold_sample"]=snapshot()
 pipe.send(b"s")
 line=pipe.line();require(line[0]=="ready" and len(line)==5,str(line))
 receipt["ready"]=dict(zip(("maps","map_bytes","seat_stamp","surface_stamp"),map(int,line[1:])))
 require(receipt["ready"]["maps"]>0 and 0<receipt["ready"]["map_bytes"]<=1024*1024,"keymap receipt")
 receipt["ready_sample"]=snapshot()
 windows=f.call("window","list");require(len(windows)==1 and windows[0]["mapped"] and windows[0]["app_id"]=="wattle-input-probe","actual target window")
 def input_command(command,event):
  f.input.stdin.write(command.encode()+b"\n");f.input.stdin.flush()
  return f.wait_event(event)
 receipt["pointer"]=input_command("point 640 360 2304 720","motion_processed")
 receipt["press"]=input_command("hold","button_processed")
 receipt["release"]=input_command("release","button_processed")
 receipt["key"]=input_command("key-tab","key_processed")
 pipe.send(b"k")
 line=pipe.line();require(line[0]=="input" and len(line)==10,str(line))
 receipt["input"]=dict(zip(("press","release","key","symbol","button_press","button_release","button","x_fixed","y_fixed"),map(int,line[1:])))
 require([receipt["input"][k] for k in ("press","release","key","symbol","button_press","button_release","button")]==[1,1,15,0xff09,1,1,272],"exact input transitions")
 require((receipt["input"]["x_fixed"],receipt["input"]["y_fixed"])==(640*256,360*256),"exact logical pointer coordinates")
 if not a.baseline:
  line=pipe.line();require(line[0]=="frames" and len(line)==2 and int(line[1])>0,"pointer frame delivery")
  receipt["frames"]=int(line[1])
 if not a.baseline and not a.previous_owner:
  line=pipe.line();require(line==["composition",str(int(a.compose))],str(line))
 receipt["first_input_sample"]=snapshot()
 print(receipt["ready"],receipt["input"],flush=True)
 before=sample(child.pid);time.sleep(1);after=sample(child.pid)
 receipt["idle"]={k:after[k]-before[k] for k in ("cpu_ticks","user_ticks","system_ticks")};require(receipt["idle"]["cpu_ticks"]==0,"idle CPU")
 if not a.baseline and not a.previous_owner:
  input_command("key-a-down","key_processed")
  pipe.send(b"t")
  line=pipe.line();require(line[0]=="armed" and len(line)==4,str(line))
  rate,delay,ns=map(int,line[1:]);require((rate,delay,ns)==(25,600,600000000),"actual compositor repeat info")
  receipt["repeat"]={"rate":rate,"delay_ms":delay,"delay_ns":ns,"ticks_ns":[]}
  for i in range(1,4):
   line=pipe.line();require(line[:2]==["repeat",str(i)] and len(line)==3,str(line))
   receipt["repeat"]["ticks_ns"].append(int(line[2]))
  ticks=receipt["repeat"]["ticks_ns"];require(ticks[0]>=ns and all(b-a>=39000000 for a,b in zip(ticks,ticks[1:])),"repeat not early or catch-up")
  time.sleep(.075)
  input_command("key-a-up","key_processed")
  pipe.send(b"u")
  require(pipe.line()==["repeat-retired","3"],"real release before overdue timer")
  receipt["repeat"]["retired"]=3
  receipt["repeat_sample"]=snapshot()
  print("repeat",receipt["repeat"],flush=True)
  input_command("key-a-down","key_processed")
  pipe.send(b"c")
  line=pipe.line();require(line[0]=="cap-armed" and len(line)==4,str(line))
  old_key,old_ptr,seat=map(int,line[1:])
  f.stop_input()
  pipe.send(b"v")
  require(pipe.line()==["cap-lost","1","1"],"actual capability loss")
  f.start_input(recover=True)
  f.select_output(1)
  pipe.send(b"w")
  line=pipe.line();require(line[0]=="cap-reopened" and len(line)==5,str(line))
  new_key,new_ptr,new_seat,maps=map(int,line[1:])
  require(new_key!=old_key and new_ptr!=old_ptr and new_seat==seat and maps>=2,"fresh devices same seat")
  input_command("point 640 360 2304 720","motion_processed")
  input_command("hold","button_processed")
  input_command("release","button_processed")
  input_command("key-a-tap","key_processed")
  pipe.send(b"z")
  require(pipe.line()==["cap-input","2"],"real recovered key pair")
  receipt["capability"]={"old_keyboard":old_key,"old_pointer":old_ptr,"new_keyboard":new_key,"new_pointer":new_ptr,"seat":seat,"maps":maps,"fresh_keys":2}
  receipt["recovered_sample"]=snapshot()
  idle_before=sample(child.pid);time.sleep(1);idle_after=sample(child.pid)
  receipt["idle_after_repeat"]={k:idle_after[k]-idle_before[k] for k in ("cpu_ticks","user_ticks","system_ticks")}
  require(receipt["idle_after_repeat"]["cpu_ticks"]==0,"no timer after recovery")
  print("capability",receipt["capability"],flush=True)
 if not a.baseline:
  pipe.send(b"a")
  line=pipe.line();require(line[0]=="layer" and len(line)==3,str(line))
  layer_stamp,top_stamp=map(int,line[1:]);require(top_stamp==receipt["ready"]["surface_stamp"],"same original toplevel")
  input_command("point 1200 40 2304 720","motion_processed")
  input_command("hold","button_processed")
  input_command("release","button_processed")
  input_command("key-tab","key_processed")
  pipe.send(b"r")
  line=pipe.line();require(line==["sibling",str(layer_stamp),str(top_stamp),"2"],str(line))
  receipt["sibling"]={"retired_layer":layer_stamp,"surviving_top":top_stamp,"preserved_keys":2}
 pipe.send(b"q")
 receipt["released"]=pipe.stage("released",child.pid);receipt["released"]["descriptors"]=descriptors()
 require(receipt["cold"]["descriptors"]==receipt["released"]["descriptors"],"FD restoration")
 alloc=receipt["released"]["alloc"];require(alloc["live_bytes"]==0 and alloc["allocations"]==alloc["frees"],"tracked allocation retirement")
 require("memfd:wattle-cpu-buffer" not in (Path("/proc")/str(child.pid)/"maps").read_text(),"mapping retirement")
 pipe.send(b"x");require(child.wait(timeout=6)==0,"canary exit")
 require(f.call("window","list")==[],"target retired")
 require(f.server.poll() is None and "error in client communication" not in (out/"compositor.log").read_text(),"protocol")
 receipt["result"]="pass"
 print("PASS actual private seat0 keymap, XKB Tab, pointer and button pair",flush=True)
except BaseException as err:
 receipt["result"]="failed";receipt["error"]=str(err);raise
finally:
 if child:stop(child)
 if f:f.close();receipt["runtime_cleaned"]=not f.root.exists()
 dump(out/"receipt.json",receipt)
