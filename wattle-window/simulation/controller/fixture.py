"""Private frozen compositor fixture, never the physical session."""
from pathlib import Path
import os,shutil,signal,stat,subprocess,tempfile,json,time,select
from support import wait,stop,require,digest
def fixture_root():
    # The caller supplies exact frozen artifacts, never PATH discovery or
    # the physical Wayland environment. The manifest is an explicit input.
    root=Path(os.environ["WATTLE_SIM_FIXTURE_ROOT"]).resolve(strict=True)
    manifest=Path(os.environ["WATTLE_SIM_FIXTURE_MANIFEST"]).resolve(strict=True)
    expected={"bin/snowman-desktop-dev","bin/snowman","bin/snowman-sim-client","lib/snowman/dev/libwlroots-0.20-snowman.so"}
    seen=set()
    for line in manifest.read_text().splitlines():
        sha,name=line.split("  ",1)
        require(name in expected and name not in seen,"fixture manifest path")
        require(digest(root/name)==sha,"fixture artifact hash: "+name)
        seen.add(name)
    require(seen==expected,"complete fixture manifest")
    return root

class Fixture:
    def __init__(self,out,text_input=False,*,single_output=False,gpu_render_node=None,server_cpu=3,output_specs=None):
        if output_specs is not None:
            require(not single_output and 1 <= len(output_specs) <= 8,"explicit fixture output count")
        self.out=out
        base=fixture_root()
        scratch=Path(os.environ["WATTLE_SIM_SCRATCH"]).resolve(strict=True)
        require(scratch.is_dir() and scratch.stat().st_uid==os.getuid(),"owned scratch root")
        self.snow=base/"bin/snowman-desktop-dev"
        self.cli=base/"bin/snowman"
        self.actor=base/"bin/snowman-sim-client"
        self.server=None;self.input=None
        self.root=Path(tempfile.mkdtemp(prefix="mx.",dir=scratch))
        try:
            self.root.chmod(0o700)
            for n in ("r","h","c","d","cache","state"):(self.root/n).mkdir(mode=0o700)
            runtime=self.root/"r"
            require(len(str(runtime/"snowman-command-wayland-0.sock"))<108,"socket length")
        except BaseException:
            self.close();raise
        self.config={"backend":{"driver":"headless","input":"none","headless_outputs":2},
            "publish_session_environment":False,"children":[],
            "private":{"display_control":True,"headless_output_replug":True,"second_seat":True},
            "outputs":[{"name":"HEADLESS-2","mode":{"width":1280,"height":720,"refresh_mhz":60000},
                         "scale":{"numerator":1,"denominator":1},"at":{"x":0,"y":0}},
                       {"name":"HEADLESS-1","mode":{"width":1536,"height":960,"refresh_mhz":60000},
                         "scale":{"numerator":3,"denominator":2},"at":{"x":1280,"y":0}}]}
        if output_specs is not None:
            self.config={"backend":{"driver":"headless","input":"none","headless_outputs":len(output_specs)},
                         "publish_session_environment":False,"children":[],
                         "private":{"display_control":True,"second_seat":True},"initial_workspaces":len(output_specs),"outputs":output_specs}
        if single_output:
            # Match the finite live Zoo control: initial toplevel configure,
            # then the compositor's ordinary full-output replacement.
            self.config={"backend":{"driver":"headless","input":"none","headless_outputs":1},
                         "publish_session_environment":False,"children":[]}
        if text_input:self.config["experimental_text_input"]=True
        path=self.root/"snowman.json";path.write_text(json.dumps(self.config))
        self.env={"PATH":"/usr/bin:/bin","LANG":"C.UTF-8","HOME":str(self.root/"h"),
             "XDG_CONFIG_HOME":str(self.root/"c"),"XDG_DATA_HOME":str(self.root/"d"),
             "XDG_DATA_DIRS":"/usr/share","XDG_CACHE_HOME":str(self.root/"cache"),
             "XDG_STATE_HOME":str(self.root/"state"),"XDG_RUNTIME_DIR":str(runtime)}
        try:
            if gpu_render_node is not None:
                node=Path(gpu_render_node).resolve(strict=True)
                require(node.parent==Path("/dev/dri") and node.name.startswith("renderD") and stat.S_ISCHR(node.stat().st_mode),"explicit DRM render node")
                self.env.update(WLR_RENDERER="gles2",WLR_RENDER_DRM_DEVICE=str(node))
            with (out/"compositor.log").open("wb") as log:
                self.server=subprocess.Popen(["taskset","-c",str(server_cpu),str(self.snow),"--config",str(path)],env=self.env,
                    stdin=subprocess.DEVNULL,stdout=log,stderr=log,start_new_session=True)
            wait(lambda:self.server.poll() is None and (runtime/"snowman-command-wayland-0.sock").is_socket(),"private compositor startup")
            if gpu_render_node is not None:
                expected_library=base/"lib/snowman/dev/libwlroots-0.20-snowman.so"
                mappings={line.split(maxsplit=5)[-1].strip() for line in Path(f"/proc/{self.server.pid}/maps").read_text().splitlines() if "libwlroots-0.20-snowman.so" in line}
                require(mappings=={str(expected_library)},f"unexpected backend mappings {mappings}")
            self.env["WAYLAND_DISPLAY"]="wayland-0"
            self.env["WATTLE_SIM_RUNTIME"]=str(runtime)
        except BaseException:
            self.close();raise
    def call(self,*args):
        p=subprocess.run([str(self.cli),*map(str,args)],env=self.env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=5)
        data=json.loads(p.stdout)
        with (self.out/"cli.jsonl").open("a") as log:log.write(json.dumps({"args":list(map(str,args)),"result":data})+"\n")
        require(p.returncode==0 and data["ok"],str(data))
        return data["data"]
    def start_input(self,recover=False):
        # Background-only fixture produces no toplevel or overlapping UI.
        # It owns its virtual devices on this private compositor only.
        with (self.out/"input.stderr").open("ab") as err:
            self.input=subprocess.Popen([str(self.actor),"topology-input","000000","background"],env=self.env,
                stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=err,bufsize=0,start_new_session=True)
        self.input_buf=b""
        self.wait_event("committed" if recover else "frame_done")
        self.input.stdin.write(b"input\n");self.input.stdin.flush()
        self.wait_event("input_ready")
    def wait_event(self,event):
        end=time.monotonic()+8
        while time.monotonic()<end:
            while b"\n" in self.input_buf:
                line,self.input_buf=self.input_buf.split(b"\n",1)
                with (self.out/"input.jsonl").open("ab") as f:f.write(line+b"\n")
                data=json.loads(line)
                if data.get("event")==event:return data
            if not select.select([self.input.stdout],[],[],max(0,end-time.monotonic()))[0]:break
            chunk=os.read(self.input.stdout.fileno(),8192)
            if not chunk:raise RuntimeError("private input fixture EOF")
            self.input_buf+=chunk
        raise RuntimeError("input fixture event deadline "+event)
    def select_output(self,id):
        outputs=self.call("output","list")
        target=next(x for x in outputs if x["id"]==id)
        result=self.call("workspace","focus",target["presented_workspace_id"],"--sticky")
        require(result["output_id"]==id,"sticky target")
        return result
    def migrate(self,workspace,id):
        self.select_output(id)
        result=self.call("workspace","focus",workspace,"--greedy")
        require(result["output_id"]==id,"greedy presentation target")
        return result
    def stop_input(self):
        if self.input:
            stop(self.input)
            self.input.stdin.close();self.input.stdout.close()
            self.input=None
    def replug(self):
        require(self.server is not None and self.server.poll() is None,"private server lifetime")
        # Exact frozen child handle; never signal a PID discovered from host.
        self.server.send_signal(signal.SIGUSR2)
    def close(self):
        self.stop_input()
        if self.server:stop(self.server);self.server=None
        shutil.rmtree(self.root)
