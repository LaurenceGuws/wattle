"""Common finite receipt and process-lifetime support for the simulator."""
from pathlib import Path
import hashlib,json,os,select,signal,subprocess,time

FIELDS=('live_bytes','peak_bytes','allocations','frees','payload_bytes','external_allocations')
def require(ok,msg):
    if not ok:raise RuntimeError(msg)
def digest(path):return hashlib.sha256(path.read_bytes()).hexdigest()
def dump(path,data):
    temp=path.with_suffix('.new');temp.write_text(json.dumps(data,indent=2)+'\n');temp.replace(path)
def numeric(path):
    d={}
    for line in path.read_text().splitlines():
        if ':' not in line:continue
        k,v=line.split(':',1);parts=v.split()
        if len(parts) in (1,2) and parts[0].isdigit() and (len(parts)==1 or parts[1]=='kB'):
            d[k+('_kib' if len(parts)==2 else '')]=int(parts[0])
    return d
def sample(pid):
    p=Path('/proc')/str(pid)
    a=(p/'stat').read_text().rsplit(')',1)[1].split()
    return {'cpu_ticks':int(a[11])+int(a[12]),'user_ticks':int(a[11]),'system_ticks':int(a[12]),
            'minor_faults':int(a[7]),'major_faults':int(a[9]),'threads':int(a[17]),
            'fd_count':len(list((p/'fd').iterdir())),'status':numeric(p/'status'),
            'smaps':numeric(p/'smaps_rollup'),'io':numeric(p/'io')}
def wait(fn,desc,seconds=10):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        a=fn()
        if a:return a
        time.sleep(.01)
    raise RuntimeError(desc)
class Pipe:
    def __init__(self,p):self.p=p;self.buf=b''
    def line(self):
        end=time.monotonic()+20
        while b'\n' not in self.buf:
            require(len(self.buf)<4096,'overlong receipt')
            if not select.select([self.p.stdout],[],[],max(0,end-time.monotonic()))[0]:
                raise RuntimeError('child receipt deadline')
            data=os.read(self.p.stdout.fileno(),4096)
            require(data,f'child EOF rc={self.p.poll()}')
            self.buf+=data
        line,self.buf=self.buf.split(b'\n',1);return line.decode().split()
    def send(self,b):
        self.p.stdin.write(b);self.p.stdin.flush()
    def stage(self,name,pid):
        a=self.line();require(a[0]==name and len(a)==7,f'bad stage: {a}')
        return {'alloc':dict(zip(FIELDS,map(int,a[1:]))),'proc':sample(pid) if pid else None}
def stop(p):
    if p.poll() is not None:return
    # Child process group is dedicated to this finite diagnostic.
    os.killpg(p.pid,signal.SIGTERM)
    try:p.wait(timeout=5)
    except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait(timeout=5)
