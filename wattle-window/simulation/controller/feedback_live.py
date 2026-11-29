"""Actual independent provider with arbitrary feedback; exact new client."""
from pathlib import Path
import argparse,json,os,subprocess,time
from fixture import Fixture
from support import Pipe,require,sample,stop,digest,dump
from editor_oracle import Editor
from feedback_peer import Provider
ap=argparse.ArgumentParser();ap.add_argument('--out',type=Path,required=True);ap.add_argument('--binary',type=Path,required=True);ap.add_argument("--backend",choices=("native","libwayland"));a=ap.parse_args()
out=a.out.resolve();out.mkdir(mode=0o700);binary=a.binary.resolve(strict=True)
f=None;peer=None;child=None;r={'result':'started','artifact':digest(binary),'steps':[]};editor=Editor();editor.reset('bß猫')
try:
    f=Fixture(out,text_input=True);r.update(compositor=digest(f.snow),actor=digest(f.actor),config=f.config);f.start_input();f.select_output(1)
    with (out/'canary.stderr').open('wb') as log:child=subprocess.Popen(['taskset','-c','5',str(binary)]+([a.backend] if a.backend else [])+['ime'],env=f.env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,bufsize=0,start_new_session=True)
    pipe=Pipe(child)
    def descriptors():return {n.name:os.readlink(n) for n in (Path('/proc')/str(child.pid)/'fd').iterdir()}
    r['cold']=pipe.stage('cold',child.pid);r['cold']['descriptors']=descriptors();pipe.send(b's');require(pipe.line()[0]=='ready','client ready')
    def drain(label,cmd=None):
        if cmd is not None:pipe.send(cmd)
        rows=[]
        while True:
            row=pipe.line()
            if row[0]=='status':break
            rows.append(row)
        s=dict(zip(('focus','field','serial','drain','queued','held','repeat'),map(int,row[1:])));require(s['drain']==s['queued']==0,'drained')
        rec={'label':label,'rows':rows,'status':s};r['steps'].append(rec);print(label,rows,s,flush=True);return rec
    drain('initial');enabled=drain('enable-green',b'g');field=enabled['status']['field'];require(field>0,'field')
    peer=Provider(f.env,out);require(peer.active and peer.context==dict(text='bß猫',cursor=3,anchor=3,cause=1,hint=1,purpose=0),'initial actual provider context')
    for commit,preedit,before,after,expected,cursor in [('界','日本',2,3,'b界',4),('🙂','',3,0,'b🙂',5)]:
        peer.compose(commit,preedit,before,after);step=drain('composition',b'b');rows=[x for x in step['rows'] if x[0]=='batch'];require(len(rows)==1,'single actual transaction')
        result=editor.apply(rows[0]);step['oracle']=result
        require(result['field']==field and result['matched'] and result['delete']==[before,after] and result['commit']==commit and result['preedit']==preedit and result['surrounding']==expected and result['cursor']==cursor,'exact changed text oracle')
        context=editor.text;command=b'c'+bytes([len(context),editor.cursor])+context
        update=drain('actual-derived-context',command);require(['updated','1'] in update['rows'],'context update');peer.sync()
        require(peer.active and peer.context==dict(text=expected,cursor=cursor,anchor=cursor,cause=0,hint=1,purpose=0),'provider observed exact IME-caused feedback')
        update['observed_provider']=peer.context.copy()
    peer.close();peer=None
    cleared=drain('provider-closed',b'b');rows=[x for x in cleared['rows'] if x[0]=='batch'];require(len(rows)==1,'provider clear');result=editor.apply(rows[0]);cleared['oracle']=result;require(result['surrounding']=='b🙂' and result['preedit']=='','clear final state')
    pipe.send(b'q');leases=pipe.line();require(leases[0]=='leases','leases');r['leases']=list(map(int,leases[1:]));require(r['leases'][0]==r['leases'][1]+r['leases'][2],'lease balance');r['released']=pipe.stage('released',child.pid);require(r['released']['alloc']['live_bytes']==0 and descriptors()==r['cold']['descriptors'],'exact retirement');pipe.send(b'z');require(child.wait(timeout=6)==0,'client exit')
    r['result']='pass';print('PASS actual changed UTF-8 context feedback, both-side deletion, provider close',flush=True)
except BaseException as e:r['result']='failed';r['error']=str(e);raise
finally:
    if child:stop(child)
    if peer:peer.close()
    if f:f.close();r['runtime_cleaned']=not f.root.exists()
    dump(out/'receipt.json',r)
