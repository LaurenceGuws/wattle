"""Independent UTF-8 consumer edit oracle, not windowing runtime."""
from support import require
def unhex(s):return b'' if s=='-' else bytes.fromhex(s)
class Editor:
    # Consumer owns plain text and preedit separately. Byte slicing with
    # independent strict Python Unicode decode verifies codepoint boundaries.
    def __init__(self):self.reset('aé水')
    def reset(self,text):self.text=text.encode();self.cursor=3;self.preedit=b''
    def apply(self,row):
        _,field,serial,matched,before,after,pk,pre,begin,end,ck,commit=row
        before,after,begin,end=map(int,(before,after,begin,end));pre=unhex(pre);commit=unhex(commit)
        require(before<=self.cursor and after<=len(self.text)-self.cursor,'delete range')
        left=self.text[:self.cursor-before];right=self.text[self.cursor+after:]
        left.decode();right.decode();commit.decode();pre.decode()
        self.text=left+commit+right;self.cursor=len(left)+len(commit);self.preedit=pre
        if (begin,end)!=(-1,-1):
            require(0<=begin<=len(pre) and 0<=end<=len(pre),'preedit cursor range');pre[:begin].decode();pre[:end].decode()
        return {'field':int(field),'serial':int(serial),'matched':bool(int(matched)),'delete':[before,after],'preedit_kind':pk,'preedit':pre.decode(),'preedit_cursor':[begin,end],'commit_kind':ck,'commit':commit.decode(),'surrounding':self.text.decode(),'cursor':self.cursor,'display':(self.text[:self.cursor]+pre+self.text[self.cursor:]).decode()}
