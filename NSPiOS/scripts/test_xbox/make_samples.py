"""Made-up Xbox discs, ZIPs, folders and IPAs (random data), good and broken, with what MCLA.unpack has to say about each."""
import os,struct,hashlib,json,zlib,zipfile,random,tarfile,plistlib,io,shutil
D='data/';shutil.rmtree(D,1);os.makedirs(D);random.seed(4)
def xex(title,n):
    b=bytearray(random.randbytes(n));b[:4]=b'XEX2';struct.pack_into('>I',b,20,2);struct.pack_into('>IIII',b,24,0x10100,5,0x40006,0x100);struct.pack_into('>I',b,0x10c,title);return bytes(b)
good=xex(0x545407F8,300001)
s=open('MCLA_t.swift').read().replace('@TEST@',hashlib.sha256(good).hexdigest());open('MCLA_t.swift','w').write(s)
F={'default.xex':good,'XArchive_Audio.rpf':random.randbytes(9_000_001),'xarchive_audlo.rpf':bytes(5_000_000),'xarchive_cache.rpf':random.randbytes(2048),'xarchive_music.rpf':b'm'*777}
F['Movies/Intro/a.bik']=random.randbytes(5000);F['Movies/empty.txt']=b''
for i in range(60): F[f'Movies/f{i:02}.bin']=random.randbytes(i*37+1)
EXTRA={'$SystemUpdate/su.bin':b'u'*4000}
def iso(files,base,name,cut=0):
    tree={}
    for p,c in files.items():
        t=tree
        *a,l=p.split('/')
        for x in a:t=t.setdefault(x,{})
        t[l]=c
    blocks={};nxt=[40]
    def alloc(data):
        if not data:return 0
        s=nxt[0];nxt[0]+=(len(data)+2047)//2048;blocks[s]=data;return s
    def build(t):
        names=sorted(t,key=str.upper);info=[]
        for n in names:
            if isinstance(t[n],dict): s,z=build(t[n]);info.append((n,s,z,0x10))
            else: info.append((n,alloc(t[n]),len(t[n]),0x80))
        out=bytearray();
        def node(lo,hi):
            if lo>=hi:return 0
            m=(lo+hi)//2;n,s,z,a=info[m];l=(14+len(n)+3)&~3
            if len(out)//2048!=(len(out)+l-1)//2048: out.extend(b'\xff'*(-len(out)%2048))
            at=len(out);out.extend(b'\0'*l);struct.pack_into('<HHIIBB',out,at,0,0,s,z,a,len(n));out[at+14:at+14+len(n)]=n.encode()
            L=node(lo,m);R=node(m+1,hi);struct.pack_into('<HH',out,at,L,R);return at//4
        node(0,len(info));out.extend(b'\xff'*(-len(out)%2048));return alloc(bytes(out)),len(out)
    rs,rz=build(tree)
    with open(D+name,'wb') as f:
        h=bytearray(2048);m=b'MICROSOFT*XBOX*MEDIA';h[:20]=m;struct.pack_into('<II',h,20,rs,rz);h[-20:]=m
        f.seek(base+32*2048);f.write(h)
        for s,b in blocks.items(): f.seek(base+s*2048);f.write(b)
        f.truncate(base+nxt[0]*2048-cut)
iso({**F,**EXTRA},0,'part.iso');iso({**F,**EXTRA},0xFD90000,'xgd2.iso');iso(F,0x2080000,'xgd3.iso');iso(F,0,'cut.iso',cut=9_100_000)
iso({**F,'default.xex':xex(0x545407F8,5000)},0,'otherversion.iso');iso({**F,'default.xex':xex(0x41414141,5000)},0,'othergame.iso')
iso({k:v for k,v in F.items() if 'cache' not in k},0,'missing.iso')
def z(name,files,m=zipfile.ZIP_DEFLATED,pre='',z64=False):
    with zipfile.ZipFile(D+name,'w',m) as q:
        for p,c in files.items():
            with q.open(zipfile.ZipInfo(pre+p) if False else (lambda i:(setattr(i,'compress_type',m),i)[1])(zipfile.ZipInfo(pre+p)),'w',force_zip64=z64) as o:o.write(c)
z('folder.zip',{**F,**EXTRA,'default.xexp':b'x','.DS_Store':b'd'},pre='My Game/MCLA/');z('root.zip',F);z('stored64.zip',F,zipfile.ZIP_STORED,z64=True)
i=open(D+'part.iso','rb').read()
z('iso_deflate.zip',{'a/readme.txt':b'hi','a/MCLA.ISO':i});z('iso_stored.zip',{'MCLA.iso':i},zipfile.ZIP_STORED);z('lzma.zip',F,zipfile.ZIP_LZMA);z('nothing.zip',{'a.txt':b'a'})
b=bytearray(open(D+'folder.zip','rb').read());b[2_000_000]^=255;open(D+'damaged.zip','wb').write(b);open(D+'cut.zip','wb').write(b[:3_000_000])
b=bytearray(open(D+'stored64.zip','rb').read());b[4_000_000]^=1;open(D+'bitflip.zip','wb').write(b)
def ipa(n,bid,v): z(n,{'Payload/M.app/Info.plist':plistlib.dumps({'CFBundleIdentifier':bid,'CFBundleExecutable':'M','CFBundleShortVersionString':v}),'Payload/M.app/M':b'x'*100})
ipa('ok.ipa','com.koreanseats.mcla','1.0.10');ipa('old.ipa','com.koreanseats.mcla','1.0.3');ipa('else.ipa','a.b','9')
for p,c in F.items(): q=D+'dir/Sub/'+p;os.makedirs(os.path.dirname(q),exist_ok=True);open(q,'wb').write(c)
os.makedirs(D+'isodir');shutil.copy(D+'part.iso',D+'isodir/x.iso')
with tarfile.open(D+'dir.rar','w') as t:t.add(D+'dir','g')
with tarfile.open(D+'iso.7z','w') as t:t.add(D+'part.iso','g/m.iso')
open(D+'junk.iso','wb').write(random.randbytes(300000));open(D+'tiny.zip','wb').write(b'PK')
json.dump({k.lower():'%08x'%zlib.crc32(v) for k,v in F.items()},open(D+'expect.json','w'))
g='game';open(D+'cases.txt','w').write('\n'.join('\t'.join(x) for x in [
 *[(n,g) for n in ['part.iso','xgd2.iso','xgd3.iso','folder.zip','root.zip','stored64.zip','iso_deflate.zip','iso_stored.zip','dir','isodir','dir.rar','iso.7z']],
 ('ok.ipa','engine M.app'),('old.ipa','engineVersion("1.0.3")'),('else.ipa','engineInvalid'),('cut.iso','incomplete'),('otherversion.iso','otherVersion'),('othergame.iso','otherGame'),
 ('missing.iso','missing("xarchive_cache.rpf")'),('lzma.zip','zipMethod'),('nothing.zip','notRecognised'),('damaged.zip','damaged'),('bitflip.zip','damaged'),('cut.zip','incomplete'),('junk.iso','notRecognised'),('tiny.zip','notRecognised'),
 ('part.iso','space(%d)'%(sum(map(len,F.values()))+(500<<20)),'1000'),('part.iso','cancelled',str(1<<40),'3'),('dir.rar','cancelled',str(1<<40),'0')]))
