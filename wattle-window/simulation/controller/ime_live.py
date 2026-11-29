"""Frozen real private reference provider + independent UTF-8 editor oracle."""
from pathlib import Path
import argparse, hashlib, json, os, select, subprocess, time
import numpy as np
from fixture import Fixture
from support import Pipe, sample, stop, require, dump, digest, wait
ap=argparse.ArgumentParser();ap.add_argument('--out',type=Path,required=True);ap.add_argument('--binary',type=Path,required=True);ap.add_argument("--backend",choices=("native","libwayland"));a=ap.parse_args()
out=a.out.resolve();out.mkdir(mode=0o700);binary=a.binary.resolve(strict=True)
class Actor:
    def __init__(self,f):
        self.buf=b'';self.events=[]
        with (out/'provider.stderr').open('wb') as err:
            self.p=subprocess.Popen(['taskset','-c','4',str(f.actor),'blue','0000ff','background'],env=f.env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=err,bufsize=0,start_new_session=True)
    def send(self,cmd):
        self.p.stdin.write((cmd+'\n').encode());self.p.stdin.flush()
    def until(self,event):
        end=time.monotonic()+8
        while time.monotonic()<end:
            while b'\n' in self.buf:
                line,self.buf=self.buf.split(b'\n',1)
                with (out/'provider.jsonl').open('ab') as log:log.write(line+b'\n')
                e=json.loads(line);self.events.append(e)
                if e['event']==event:return e
            if not select.select([self.p.stdout],[],[],max(0,end-time.monotonic()))[0]:break
            data=os.read(self.p.stdout.fileno(),8192);require(data,'provider EOF');self.buf+=data
        raise RuntimeError('provider deadline '+event)
    def command(self,cmd,event):self.send(cmd);return self.until(event)
    def sync(self):return self.command('sync','synced')
    def close(self):stop(self.p);self.p.stdin.close();self.p.stdout.close()

from editor_oracle import Editor
f=None;provider=None;child=None;receipt={'result':'started','artifact':digest(binary),'steps':[]};editor=Editor()
try:
    f=Fixture(out,text_input=True);receipt.update(config=f.config,compositor=digest(f.snow),actor=digest(f.actor))
    f.start_input();f.select_output(2);provider=Actor(f);provider.until('committed');f.select_output(1)
    with (out/'canary.stderr').open('wb') as log:
        child=subprocess.Popen(['taskset','-c','5',str(binary)]+([a.backend] if a.backend else [])+['ime'],env=f.env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,bufsize=0,start_new_session=True)
    pipe=Pipe(child)
    def descriptors():return {n.name:os.readlink(n) for n in (Path('/proc')/str(child.pid)/'fd').iterdir()}
    def snap():
        d=sample(child.pid);d['main_task_runtime_ns']=int((Path('/proc')/str(child.pid)/'schedstat').read_text().split()[0]);return d
    receipt['cold']=pipe.stage('cold',child.pid);receipt['cold']['descriptors']=descriptors();receipt['cold_sample']=snap();pipe.send(b's')
    ready=pipe.line();require(ready[0]=='ready' and len(ready)==4,'ready '+str(ready));receipt['ready']=list(map(int,ready[1:]))
    def drain(label,command=None):
        if command is not None:pipe.send(command.encode())
        rows=[]
        while True:
            row=pipe.line()
            if row[0]=='status':break
            require(row[0] in ['enter','leave','batch','key','enabled','updated','refused'],str(row));rows.append(row)
        status=dict(zip(('focus','field','serial','drain','queued','held','repeat'),map(int,row[1:])))
        require(status['drain']==status['queued']==0,'drained '+str(status))
        step={'label':label,'rows':rows,'status':status};receipt['steps'].append(step);print(label,rows,status,flush=True);return step
    def batches(step):return [r for r in step['rows'] if r[0]=='batch']
    def keys(step):return [r for r in step['rows'] if r[0]=='key']
    def no_edits(step):require(not batches(step),'unexpected IME edit '+step['label'])
    def composition(label):
        provider.command('ime-compose','ime_compose');provider.sync();step=drain(label,'b');rows=batches(step);require(len(rows)==1,'one composition transaction '+label)
        result=editor.apply(rows[0]);step['oracle']=result;require(result['matched'] and result['preedit']=='日本' and result['commit']=='é' and result['delete']==[2,0] and result['preedit_cursor']==[0,6] and result['surrounding']=='aé水' and result['display']=='aé日本水','composition oracle')
        require(result['field']==step['status']['field'],'exact current field');return step
    def source_tap():f.input.stdin.write(b'key-a-tap\n');f.input.stdin.flush();f.wait_event('key_processed')
    def exact_pair(step,field):
        pair=keys(step);require(len(pair)==2,'forwarded key pair '+step['label'])
        require(pair[0]==['key','30','1','0',str(field),'97','61'] and pair[1]==['key','30','0','0',str(field),'97','-'],'exact forwarded a '+str(pair))
    initial=drain('initial');focus=initial['status']['focus'];require(focus>0 and initial['status']['field']==0 and len([r for r in initial['rows'] if r[0]=='enter'])==1,'initial focus')
    windows=f.call('window','list');target=next(x for x in windows if x['app_id']=='wattle-ime-probe');wid=target['id'];require(target['mapped'],'actual target')
    receipt['ready_sample']=snap()
    enabled=drain('enable-red','e');field=enabled['status']['field'];require(field>0 and enabled['status']['serial']==1,'first field')
    provider.command('ime-connect','ime_connected');provider.until('ime_red');composition('compose-red')
    provider.command('ime-return-create','ime_return_created');provider.command('ime-grab','ime_grab_ready')
    provider.command('key-a-tap','key_processed');provider.sync();wrong=drain('wrong-return-map','b');no_edits(wrong);require(not keys(wrong),'wrong-map suppression')
    provider.command('ime-return-keymap','ime_return_keymap')
    source_tap();provider.until('ime_key_up');provider.sync();grabbed=drain('source-grabbed','b');require(not keys(grabbed),'grabbed key not duplicated');no_edits(grabbed)
    provider.command('key-a-tap','key_processed');provider.sync();returned=drain('provider-return','b');no_edits(returned);exact_pair(returned,field)
    provider.command('ime-return-destroy','ime_return_destroyed');provider.command('ime-release-grab','ime_grab_released')
    source_tap();ordinary=drain('ordinary-forwarded','b');no_edits(ordinary);exact_pair(ordinary,field)
    # Explicit external editor replacement, legitimate other cause. Frozen
    # actor recognizes exactly these two context strings and indices.
    editor.reset('bß猫');updated=drain('external-context-green','u');require(['updated','1'] in updated['rows'],'green update');provider.until('ime_green')
    paused=drain('mismatch-ready','m');require(pipe.line()==['paused'],'ordered reactor gate')
    old_serial=paused['status']['serial']
    provider.command('ime-compose','ime_compose');provider.sync()
    # Valid edit emitted using previous green context; external model now
    # changes to red before the held client consumes the old done.
    editor.reset('aé水');mismatch=drain('real-client-serial-mismatch','v');rows=batches(mismatch)
    require(['updated','1'] in mismatch['rows'] and len(rows)==1,'context advanced before old done')
    result=editor.apply(rows[0]);mismatch['oracle']=result
    require(not result['matched'] and result['serial']==old_serial and mismatch['status']['serial']==old_serial+1 and result['field']==field,'actual old client serial')
    require(result['preedit']=='日本' and result['commit']=='é' and result['delete']==[2,0] and result['display']=='aé日本水','mismatch applied normally')
    provider.until('ime_red')
    editor.reset('bß猫');blocked=drain('deferred-context','u');require(['updated','0'] in blocked['rows'] and blocked['status']['serial']==old_serial+1,'deferred context without commit')
    provider.command('ime-empty-current','ime_empty_current');provider.sync();matched=drain('matching-done-reopens','b');rows=batches(matched);require(len(rows)==1,'matching clear')
    result=editor.apply(rows[0]);matched['oracle']=result;require(result['matched'] and result['serial']==old_serial+1 and result['surrounding']=='bß猫' and result['preedit']==result['commit']=='','matching done recovery')
    sent=drain('deferred-context-published','u');require(['updated','1'] in sent['rows'] and sent['status']['serial']==old_serial+2,'deferred state committed');provider.until('ime_green')
    editor.reset('aé水');updated=drain('external-context-red','v');require(['updated','1'] in updated['rows'],'red update');provider.until('ime_red')
    provider.command('ime-stage-stale','ime_staged')
    disabled=drain('disable','d');require(disabled['status']['field']==0,'disable field retired');editor.preedit=b'';provider.until('ime_inactive')
    provider.command('ime-inactive-commit','ime_inactive_sent');no_edits(drain('inactive-provider-refusal','b'))
    refused=drain('disabled-field-refusal','x');require(['refused','ImeInactive'] in refused['rows'],'disabled old field refusal')
    enabled=drain('same-surface-reenable','e');new_field=enabled['status']['field'];require(new_field!=field and enabled['status']['focus']==focus,'fresh field same focus');provider.until('ime_red')
    provider.command('ime-stale-serial','ime_stale_sent');no_edits(drain('provider-stale-serial-refusal','b'))
    composition('compose-reenabled')
    f.select_output(2);left=drain('focus-leave','b');require(left['status']['focus']==left['status']['field']==0 and ['leave',ready[1],str(focus)] in left['rows'],'exact leave');editor.preedit=b'';provider.until('ime_inactive')
    refused=drain('old-focus-refusal','x');require(['refused','ImeFocus'] in refused['rows'],'stale focus')
    f.call('window','focus',wid,'--sticky');entered=drain('focus-return','b');new_focus=entered['status']['focus'];require(new_focus>0 and new_focus!=focus and entered['status']['field']==0,'new focus')
    enabled=drain('focus-reenable','e');require(enabled['status']['field']!=new_field,'new field');provider.until('ime_red');composition('compose-returned-focus')
    provider.command('ime-destroy','ime_destroyed');cleared=drain('provider-destroy-clear','b');rows=batches(cleared);require(len(rows)==1,'one clear transaction');result=editor.apply(rows[0]);cleared['oracle']=result;require(result['matched'] and result['preedit']==result['commit']=='' and result['preedit_kind']=='null' and result['surrounding']=='aé水','clear oracle')
    provider.command('ime-connect','ime_connected');provider.until('ime_red');composition('compose-reconnected-provider')
    receipt['final_sample']=snap()
    # Uniform test surface; not a rendered-preedit glyph claim.
    def pixel():
        raw=subprocess.check_output(['grim','-o','HEADLESS-2','-t','ppm','-'],env=f.env,stderr=subprocess.PIPE,timeout=5)
        magic,dim,maxval,data=raw.split(b'\n',3);require(magic==b'P6' and maxval==b'255' and dim==b'1280 720','raster format')
        return hashlib.sha256(raw).hexdigest() if np.all(np.frombuffer(data,dtype=np.uint8).reshape(-1,3)==(34,68,170)) else None
    receipt['pixel_hash']=wait(pixel,'exact unchanged test surface',6)
    before=snap();time.sleep(1);after=snap();receipt['idle']={k:after[k]-before[k] for k in ('cpu_ticks','user_ticks','system_ticks')};require(receipt['idle']['cpu_ticks']==0,'idle CPU')
    pipe.send(b'q');line=pipe.line();require(line[0]=='leases' and len(line)==5,str(line));receipt['leases']=dict(zip(('prepared','completed','cancelled','blocked'),map(int,line[1:])));require(receipt['leases']['prepared']==receipt['leases']['completed']+receipt['leases']['cancelled'],'lease balance')
    receipt['released']=pipe.stage('released',child.pid);receipt['released']['descriptors']=descriptors();require(receipt['released']['descriptors']==receipt['cold']['descriptors'],'FD restoration');require(receipt['released']['alloc']['live_bytes']==0 and receipt['released']['alloc']['allocations']==receipt['released']['alloc']['frees'],'allocation restoration');require('memfd:wattle-cpu-buffer' not in (Path('/proc')/str(child.pid)/'maps').read_text(),'mapping restoration')
    provider.until('ime_inactive');pipe.send(b'z');require(child.wait(timeout=6)==0,'client exit');require(provider.p.poll() is None and f.server.poll() is None,'peer survival')
    receipt['result']='pass';print('PASS actual private IME reference, field/focus lifecycle, grab/return and cleanup',flush=True)
except BaseException as err:
    receipt['result']='failed';receipt['error']=str(err);raise
finally:
    if child:stop(child)
    if provider:provider.close()
    if f:f.close();receipt['runtime_cleaned']=not f.root.exists()
    dump(out/'receipt.json',receipt)
