#!/usr/bin/env python3
"""Actual independently presented Zoo windows on a private three-output fixture."""
import argparse, hashlib, json, os, re, subprocess, sys, time
from pathlib import Path
import numpy as np
ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/"wattle-window/simulation/controller"))
from fixture import Fixture
from support import Pipe,digest,dump,require,sample,stop,wait
from controller import freeze_binaries

def main():
    p=argparse.ArgumentParser(description=__doc__)
    for flag in ("binary","cpu-reference","fixture-root","fixture-manifest","scratch","render-node","out"):
        p.add_argument("--"+flag,type=Path,required=True)
    p.add_argument("--mode",choices=("shared","separate"),required=True)
    p.add_argument("--transport",choices=("wsi","dmabuf"),default="wsi")
    p.add_argument("--modifier",help="Exact 16-digit hexadecimal modifier for DMA-BUF")
    p.add_argument("--bridge",choices=("transfer","timeline"),help="Explicit DRM sync-file bridge selection")
    p.add_argument("--timing",action="store_true")
    p.add_argument("--fault",choices=("present_oom","attach_surface","attach_queue","attach_semaphore_first","attach_semaphore_second","attach_fence","disconnect","cross_connection"))
    p.add_argument("--interposer",type=Path,help="Explicit private diagnostic fault library")
    p.add_argument("--controller-cpu",type=int,default=0)
    p.add_argument("--server-cpu",type=int,default=3)
    p.add_argument("--client-cpu",type=int,default=11)
    args=p.parse_args()
    require(not args.fault or (args.mode=="shared" and not args.timing),"fault mode requires traced shared owner")
    direct=args.transport=="dmabuf"
    require((args.modifier is not None)==direct,"explicit direct modifier")
    require(args.bridge is None or direct,"direct bridge only")
    if direct:
        require(re.fullmatch(r"[0-9a-f]{16}",args.modifier) is not None,"canonical modifier")
        require(args.fault in (None,"disconnect") and args.interposer is None,"direct diagnostic fault selection")
    else:
        require((args.interposer is not None)==(args.fault is not None and args.fault!="cross_connection"),"explicit fault library")
    cpus={args.controller_cpu,args.server_cpu,args.client_cpu}
    require(len(cpus)==3 and cpus<=os.sched_getaffinity(0),"distinct admitted CPUs")
    args.binary=args.binary.resolve(strict=True);args.cpu_reference=args.cpu_reference.resolve(strict=True)
    out=args.out.resolve();out.mkdir(mode=0o700)
    inputs={"candidate":args.binary,"cpu":args.cpu_reference}
    if args.interposer is not None:
        inputs["fault_library"]=args.interposer.resolve(strict=True)
    # The fault library is deliberately not a benchmark executable.
    binaries,identities=freeze_binaries(out,{k:v for k,v in inputs.items() if k!="fault_library"})
    args.binary=binaries["candidate"];args.cpu_reference=binaries["cpu"]
    if args.interposer is not None:
        import shutil
        original=inputs["fault_library"]
        library=out/"bin"/"fault.so"
        expected=digest(original);shutil.copy2(original,library)
        require(digest(library)==expected,"fault library changed while copying")
        args.interposer=library
        identities["fault_library"]={"source":str(original),"sha256":expected,"bytes":library.stat().st_size}
    os.environ.update(WATTLE_SIM_FIXTURE_ROOT=str(args.fixture_root.resolve(strict=True)),WATTLE_SIM_FIXTURE_MANIFEST=str(args.fixture_manifest.resolve(strict=True)),WATTLE_SIM_SCRATCH=str(args.scratch.resolve(strict=True)))
    os.sched_setaffinity(0,{args.controller_cpu})
    receipt={"result":"started","mode":args.mode,"binary":digest(args.binary),
             "cpu_reference":digest(args.cpu_reference),"fixture_manifest":args.fixture_manifest.read_text(),
             "render_node":str(args.render_node.resolve(strict=True)),"cpus":{"client":args.client_cpu,"server":args.server_cpu,"controller":args.controller_cpu},
             "timing":args.timing,"fault":args.fault,"epochs":[],"inputs":identities,
             "transport":args.transport,"modifier":args.modifier,"bridge":args.bridge,"imports":[]}
    f=child=None
    names=["HEADLESS-1","HEADLESS-2","HEADLESS-3"]
    apps=["wattle-multi-primary","wattle-multi-occasional","wattle-multi-idle"]
    specs=[{"name":n,"mode":{"width":720,"height":520,"refresh_mhz":60000},"scale":{"numerator":1,"denominator":1},"at":{"x":720*i,"y":0}} for i,n in enumerate(names)]
    def cpu_ref(r):
        binary=args.cpu_reference
        proc=subprocess.run([str(binary),"--frames",str(r["iteration"]+1),"--seed",str(r["seed"]),"--dose","128","--width",str(r["width"]),"--height",str(r["height"])],env={k:v for k,v in f.env.items() if k not in ("WAYLAND_DISPLAY","WATTLE_SIM_RUNTIME")},capture_output=True,check=True,timeout=15)
        j=json.loads(proc.stderr)
        require(j["sha256"]==r["sha256"],"CPU and GPU pixels differ")
        return j
    def capture(name,r):
        raw=subprocess.check_output(["grim","-o",name,"-s","1","-t","ppm","-"],env=f.env,stderr=subprocess.PIPE,timeout=5)
        magic,dims,maximum,data=raw.split(b"\n",3);w,h=map(int,dims.split())
        require(magic==b"P6" and maximum==b"255" and len(data)==w*h*3,"capture format")
        if (w,h)!=(r["width"],r["height"]):return None
        rgb=np.frombuffer(data,dtype=np.uint8).reshape(h,w,3)
        pixels=rgb[:,:,0].astype("<u4")<<16 | rgb[:,:,1].astype("<u4")<<8 | rgb[:,:,2].astype("<u4")
        actual=hashlib.sha256(pixels.tobytes()).hexdigest()
        (out/f"stage-{r['stage']}-role-{r['role']}.ppm").write_bytes(raw)
        return actual if actual==r["sha256"] else None
    try:
        f=Fixture(out,output_specs=specs,gpu_render_node=args.render_node,server_cpu=args.server_cpu)
        receipt["config"]=f.config
        monitors=f.call("monitor","list")
        receipt["monitors"]=monitors
        ids={m["name"]:m["id"] for m in monitors}
        require(set(ids)==set(names),"exact output topology")
        f.start_input()
        client_env=dict(f.env)
        if not args.timing:
            client_env.update(VK_INSTANCE_LAYERS="VK_LAYER_KHRONOS_validation",VK_LAYER_VALIDATE_SYNC="1")
            if not direct:client_env["WAYLAND_DEBUG"]="client"
        extra=[]
        if args.fault and not direct:
            require(args.mode=="shared" and not args.timing,"fault admission")
            extra=[args.fault]
            if args.fault=="present_oom":
                client_env.update(LD_PRELOAD=str(args.interposer.resolve(strict=True)),WATTLE_WSI_FAULT="present_oom")
            elif args.fault.startswith("attach_"):
                client_env.update(LD_PRELOAD=str(args.interposer.resolve(strict=True)),WATTLE_ATTACH_FAULT=args.fault)
            elif args.fault=="disconnect":
                client_env.update(LD_PRELOAD=str(args.interposer.resolve(strict=True)))
        if direct:
            extra=[str(args.render_node.resolve(strict=True)),args.modifier,args.fault or "none","timing" if args.timing else "watch"]
            if args.bridge:extra.append(args.bridge)
        with (out/"client.stderr").open("wb") as err, (out/"client.stdout").open("w") as log:
            child=subprocess.Popen(["taskset","-c",str(args.client_cpu),str(args.binary),args.mode,*extra],env=client_env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=err,start_new_session=True,bufsize=0)
            pipe=Pipe(child,timeout=25,line_limit=2048)
            def rec(name):
                fields=pipe.line();log.write(" ".join(fields)+"\n");log.flush()
                while fields[0] in ("RECOVER","ATTACH_RECOVER","CROSS_CONNECTION","BUFFER","WATCH","SOURCE_REPLACE"):
                    value=json.loads(" ".join(fields[1:]))
                    if fields[0]=="BUFFER":
                        require(direct and value["modifier"]==args.modifier,"direct import receipt")
                        receipt["imports"].append(value)
                    elif fields[0]=="SOURCE_REPLACE":
                        require(direct and not args.timing and value["retained_exports"]==2,"exact source replacement")
                        receipt.setdefault("source_replacements",[]).append(value)
                    else:
                        require(fields[0].lower() not in receipt,"duplicate special receipt")
                        receipt[fields[0].lower()]=value
                    fields=pipe.line();log.write(" ".join(fields)+"\n");log.flush()
                require(fields[0]==name,f"expected {name}: {fields}")
                j=json.loads(" ".join(fields[1:]));print(name,j,flush=True);return j
            def create(index):
                require(rec("CREATE")["role"]==index,"create role")
                f.select_output(ids[names[index]])
                pipe.send(b"n")
            for index in range(3):create(index)
            receipt["stages"]=[]
            for stage in range(1 if args.fault=="disconnect" else 4):
                if stage==3:create(1)
                if stage in (1,3):
                    epoch=rec("EPOCH")
                    require(epoch["primary"]==120 and epoch["occasional"]==15,"epoch work")
                    receipt["epochs"].append(epoch)
                info=rec("STAGE")
                require(info["stage"]==stage and info["owners"]==(1 if args.mode=="shared" else 3) and info["targets"]==info["bindings"]==3,"owner census")
                memory=sample(child.pid);compositor=sample(f.server.pid)
                # Memory sampled before diagnostic readback in this stage.
                idle=None
                if args.timing and stage in (1,3):
                    start=sample(child.pid)["cpu_ticks"]
                    wall=time.monotonic_ns();time.sleep(1)
                    idle={"wall_ns":time.monotonic_ns()-wall,
                          "cpu_ticks":sample(child.pid)["cpu_ticks"]-start}
                pipe.send(b"n")
                windows=f.call("window","list","--mapped")
                require(len(windows)==3,"three mapped windows")
                rows=[]
                for index in range(3):
                    r=rec("ROLE")
                    require(r["stage"]==stage and r["role"]==index,"role receipt")
                    expected=(800,520) if stage>=2 and index==1 else (720,520)
                    require((r["width"],r["height"])==expected,"exact extent")
                    w=next(w for w in windows if w["app_id"]==apps[index])
                    require(w["output_id"]==ids[names[index]] and (w["geometry"]["width"],w["geometry"]["height"])==expected,"independent mapped role geometry")
                    ref=cpu_ref(r)
                    cap=wait(lambda:capture(names[index],r),"exact compositor capture",8)
                    rows.append({"gpu":r,"cpu":ref,"capture":cap,"window":w})
                if stage>0:
                    old=receipt["stages"][-1]["roles"][2]["gpu"]
                    require(rows[2]["gpu"]["sha256"]==old["sha256"] and rows[2]["gpu"]["presents"]==old["presents"],"idle role unchanged")
                if stage==2:
                    old=receipt["stages"][-1]["roles"][0]["gpu"]
                    require(rows[0]["gpu"]["sha256"]==old["sha256"] and rows[0]["gpu"]["presents"]==old["presents"],"primary unaffected by resize")
                    generation="pool_generation" if direct else "swapchain_generation"
                    require(rows[1]["gpu"][generation]>receipt["stages"][-1]["roles"][1]["gpu"][generation],"new presentation generation")
                expected_counts=((2,2,2),(122,17,2),(122,18,2),(242,17,2))[stage]
                require(tuple(v["gpu"]["frames"] for v in rows)==expected_counts and
                        tuple(v["gpu"]["presents"] for v in rows)==expected_counts,"role callback/present census")
                if stage==3 and args.mode=="shared":
                    previous=receipt["stages"][2]["roles"][1]["gpu"]
                    fresh=rows[1]["gpu"]
                    binding="surface_stamp" if direct else "binding"
                    require((fresh["target_slot"],fresh["target_generation"])==(previous["target_slot"],previous["target_generation"]) and
                            fresh[binding]!=previous[binding],"fresh binding on retained target")
                receipt["stages"].append({"info":info,"memory":memory,"compositor":compositor,"roles":rows,"idle":idle})
                dump(out/"receipt.json",receipt)
                if stage==1:
                    status=f.call("session","status")
                    heads=[]
                    x=0
                    for i,name in enumerate(names):
                        width=800 if i==1 else 720
                        heads.append({"id":ids[name],"enabled":True,"custom_mode":{"width":width,"height":520,"refresh_mhz":60000},"scale":1,"at":{"x":x,"y":0}})
                        x+=width
                    config={"schema":"snowman-display-config/v1","display_revision":status["display_revision"],"heads":heads}
                    path=f.root/"display.json";path.write_text(json.dumps(config))
                    receipt["resize"]=f.call("display","apply",path)
                    require(receipt["resize"]["status"]=="applied","real independent output resize")
                pipe.send(b"n")
            if args.fault=="disconnect" and direct:
                receipt["disconnect"]=rec("DISCONNECT")
                require(receipt["disconnect"]["pending_before"]>0 and receipt["disconnect"]["observed_releases"]==3,"real terminal releases")
            elif args.fault=="disconnect":
                receipt["disconnect"]=rec("DISCONNECT")
                receipt["pending_neighbour"]=rec("PENDING_NEIGHBOUR")
                require(receipt["pending_neighbour"]=={"binding":1,"presents":3,"frames":2},"neighbour callback retained until retirement")
                receipt["detached"]=rec("RETIRED")
                require(receipt["disconnect"]=={"binding":2,"surface_lost":True},"exact rejected binding")
                require(receipt["detached"]=={"bindings":0,"reserved_bytes":0},"all bindings retired")
            receipt["retire"]=rec("PASS")
            if direct:
                require(receipt["retire"]=={"exports":0,"import_bytes":0},"direct owner retirement")
                require(len(receipt["imports"])==(12 if args.fault=="disconnect" else 18),"import allocation census")
                imports=receipt["imports"]
                require(len({(x["owner_identity"],x["image_slot"],x["image_generation"]) for x in imports})==len(imports),"unique export occurrences")
                require(len({(x["surface_stamp"],x["buffer_slot"],x["buffer_serial"]) for x in imports})==len(imports),"unique import occurrences")
                from collections import Counter
                by_surface=Counter(x["surface_stamp"] for x in imports)
                require(sorted(by_surface.values())==([4,4,4] if args.fault=="disconnect" else [4,4,4,6]),"per-role import lifetime census")
                receipt["imports_by_surface"]=dict(by_surface)
                if not args.timing and not args.fault:
                    require(receipt["watch"]["pending_before"] and receipt["watch"]["signalled_after"] and receipt["watch"]["idle_still_pending"],"actual eventfd wake")
                    require(sum(e["stale_watches"] for e in receipt["epochs"])>0,"stale watch refusal")
            require(child.wait(timeout=10)==0,"client retirement")
            wait(lambda:f.call("window","list","--mapped")==[],"retired all roles")
            require(f.server.poll() is None,"private compositor survived")
        stderr=(out/"client.stderr").read_text(errors="replace")
        require(not any(x in stderr for x in ("Validation Error","SYNC-HAZARD","VUID-","panic:","leaked [")),"validation")
        if not direct and not args.timing and args.fault!="disconnect":
            require(".create_pool(" not in stderr,"CPU SHM observed")
            if args.fault=="cross_connection":
                # libwayland logs do not name the owning connection; the
                # second connection may reuse numeric proxy IDs. Do not
                # pretend these IDs constitute a shared identity namespace.
                receipt["wire"]={"identity_scope":"two connections, aggregate only",
                                 "attaches":len(re.findall(r"wl_surface[#@]\d+\.attach\(wl_buffer",stderr)),
                                 "creates":len(re.findall(r"zwp_linux_buffer_params_v1[#@]\d+\.create_immed\(",stderr)),
                                 "destroys":len(re.findall(r"wl_buffer[#@]\d+\.destroy\(",stderr))}
                require(receipt["wire"]["attaches"]==279 and receipt["wire"]["creates"]==receipt["wire"]["destroys"]==27,"wire counts")
            else:
                from multi_wire import census
                receipt["wire"]=census(stderr)
        if args.fault=="present_oom":
            require(receipt.get("recover")=={"binding":2,"neighbour":1},"exact recovery receipt")
            marks=[line.split("WSI_FAULT ",1)[1] for line in stderr.splitlines() if line.startswith("WSI_FAULT ")]
            for name in ("present_oom","drain_copy","cancellation_fence_complete","release_exact_acquired_image"):
                require(marks.count(name)==1,"exact "+name)
            receipt["fault_markers"]=marks
        if args.fault and args.fault.startswith("attach_"):
            require(receipt.get("attach_recover")=={"fault":args.fault,"reserved_bytes":16777216},"exact rollback and retry")
            marks=[line.split("WSI_ATTACH ",1)[1] for line in stderr.splitlines() if line.startswith("WSI_ATTACH ")]
            expected={
                "attach_surface":["attach_surface"],
                "attach_queue":["surface_created","attach_queue","surface_destroyed"],
                "attach_semaphore_first":["surface_created","attach_semaphore_first","surface_destroyed"],
                "attach_semaphore_second":["surface_created","semaphore_first_created","attach_semaphore_second","semaphore_first_destroyed","surface_destroyed"],
                "attach_fence":["surface_created","semaphore_first_created","semaphore_second_created","attach_fence","semaphore_second_destroyed","semaphore_first_destroyed","surface_destroyed"],
            }[args.fault]
            require(marks==expected,str(marks));receipt["attach_markers"]=marks
            require(receipt["stages"][0]["roles"][1]["gpu"]["binding"]==2,"serial not consumed by refusal")
        if not direct and args.fault=="disconnect":
            marks=[line.split("WSI_DISCONNECT ",1)[1] for line in stderr.splitlines() if line.startswith("WSI_DISCONNECT ")]
            require(marks.count("surface_destroyed")==3 and marks.count("swapchain_destroyed")==6 and marks.count("exact_surface_chain_census")==1,"actual Vulkan surface/chain retirement")
            require("actual present 8 result -1000000000" in marks,str(marks));receipt["disconnect_markers"]=marks
            require(stderr.count("WSI_ROLE_RETIRE transport")==3,"retired three poisoned turns")
        if args.fault=="cross_connection":
            require(receipt.get("cross_connection")=={"bindings":1},"real other connection refusal")
        receipt["result"]="pass"
    except BaseException as e:
        receipt["result"]="failed";receipt["error"]=str(e);raise
    finally:
        if child:stop(child);child.stdin.close();child.stdout.close()
        if f:f.close();receipt["runtime_cleaned"]=not f.root.exists()
        dump(out/"receipt.json",receipt)
    print("PASS independent GPU surfaces",args.mode,flush=True)


if __name__ == "__main__":
    main()
