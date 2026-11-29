"""Finite independent input-method-v2 wire oracle for the private fixture.
Only registry, named seat, context receipt and commit; no runtime adapter.
Request/event numbers from the pinned Snowman vendor XML (see REPORT).
"""
import socket,struct,json,time
from pathlib import Path
from support import require

def words(*values):return struct.pack('='+str(len(values))+'I',*values)
def ints(*values):return struct.pack('='+str(len(values))+'i',*values)
def text(value):
    b=value.encode('utf-8')+b'\0';return words(len(b))+b+b'\0'*((-len(b))%4)
def unpack_string(b):
    require(len(b)>=4,'string header');n=struct.unpack_from('=I',b)[0];end=4+((n+3)//4)*4
    require(1<=n<=4001 and end<=len(b) and b[3+n]==0,'string extent')
    v=b[4:3+n];require(b'\0' not in v,'embedded NUL');return v.decode('utf-8'),b[end:]
class Provider:
    def __init__(self,env,out):
        self.sock=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM);self.sock.settimeout(5)
        self.log=out/'feedback-peer.jsonl';self.next_id=3;self.globals={};self.seats={};self.seat_names={};self.callbacks=set();self.completed=set();self.serial=0;self.active=False;self.context={};self.method=None
        try:
            self.sock.connect(str(Path(env['XDG_RUNTIME_DIR'])/env['WAYLAND_DISPLAY']));self.send(1,1,words(2));self.sync()
            managers=[(g,v) for g,(name,v) in self.globals.items() if name=='zwp_input_method_manager_v2']
            require(len(managers)==1 and managers[0][1]>=1,'unique provider manager')
            self.manager=self.bind(managers[0][0],'zwp_input_method_manager_v2',1)
            for g,(name,v) in self.globals.items():
                if name=='wl_seat' and v>=2:self.seats[self.bind(g,'wl_seat',2)]=g
            self.sync();chosen=[s for s,n in self.seat_names.items() if n=='seat0'];require(len(chosen)==1,'named seat0')
            self.method=self.new_id();self.send(self.manager,0,words(chosen[0],self.method));self.sync()
        except BaseException:self.sock.close();raise
    def new_id(self):
        value=self.next_id;require(value<256,'fixture id limit');self.next_id+=1;return value
    def record(self,kind,**data):
        with self.log.open('a') as f:f.write(json.dumps({'kind':kind,**data},ensure_ascii=False)+'\n')
    def send(self,obj,op,payload=b''):
        require(len(payload)%4==0 and len(payload)+8<=4096,'request extent');self.sock.sendall(words(obj,((len(payload)+8)<<16)|op)+payload)
        self.record('request',object=obj,opcode=op,payload_hex=payload.hex())
    def read(self,n):
        b=bytearray()
        while len(b)<n:
            part=self.sock.recv(n-len(b));require(part,'peer EOF');b.extend(part)
        return bytes(b)
    def event(self):
        obj,h=struct.unpack('=II',self.read(8));size=h>>16;op=h&65535;require(8<=size<=4096 and size%4==0,'event extent');p=self.read(size-8)
        self.record('event',object=obj,opcode=op,payload_hex=p.hex())
        if obj==1:
            require(op==1 and len(p)==4,'display error or unsupported event');return
        if obj==2:
            require(op==0,'registry event');g=struct.unpack_from('=I',p)[0];name,tail=unpack_string(p[4:]);require(len(tail)==4,'global version');self.globals[g]=(name,struct.unpack('=I',tail)[0]);return
        if obj in self.callbacks:
            require(op==0 and len(p)==4,'callback');self.callbacks.remove(obj);self.completed.add(obj);return
        if obj in self.seats:
            if op==1:
                name,tail=unpack_string(p);require(not tail,'seat name');self.seat_names[obj]=name
            else:require(op==0 and len(p)==4,'seat caps')
            return
        require(obj==self.method,'unexpected protocol object')
        if op==0:require(not p,'activate');self.active=True;self.context={}
        elif op==1:require(not p,'deactivate');self.active=False
        elif op==2:
            value,tail=unpack_string(p);require(len(tail)==8,'surrounding offsets');cur,anchor=struct.unpack('=II',tail);self.context.update(text=value,cursor=cur,anchor=anchor)
        elif op==3:require(len(p)==4,'change cause');self.context['cause']=struct.unpack('=I',p)[0]
        elif op==4:require(len(p)==8,'content');self.context['hint'],self.context['purpose']=struct.unpack('=II',p)
        elif op==5:
            require(not p,'done');self.serial+=1;self.record('context_done',serial=self.serial,active=self.active,context=self.context.copy())
        else:raise RuntimeError('provider unavailable or unknown event '+str(op))
    def sync(self):
        cb=self.new_id();self.callbacks.add(cb);self.send(1,0,words(cb));limit=time.monotonic()+6
        while cb not in self.completed:
            require(time.monotonic()<limit,'provider sync deadline');self.event()
        self.completed.remove(cb)
    def bind(self,g,name,version):
        obj=self.new_id();self.send(2,0,words(g)+text(name)+words(version,obj));return obj
    def compose(self,commit,preedit,before,after):
        require(self.active and self.serial>0,'active provider');self.send(self.method,0,text(commit));self.send(self.method,1,text(preedit)+ints(0,len(preedit.encode())));self.send(self.method,2,words(before,after));self.send(self.method,3,words(self.serial));self.sync()
    def close(self):self.sock.close()
