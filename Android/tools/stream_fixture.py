#!/usr/bin/env python3
"""Local synthetic fixture only; no Mac display capture or real pairing secret.
Requires ffmpeg clips at --video and --audio. Binds127.0.0.1:49734 via OpenSSL.
Use only TEST key0123456789abcdef0123456789abcdef and emulator host10.0.2.2.
Never point this fixture at a production helper or use its real pairing code.
"""
import argparse,json,struct,subprocess,threading,time,re,collections
p=argparse.ArgumentParser();p.add_argument('--video',required=True);p.add_argument('--audio',required=True);p.add_argument('--seconds',type=int,default=120);args=p.parse_args()
nals=[n for n in re.split(b'\x00\x00\x00?\x01',open(args.video,'rb').read()) if n]
sps=next(n for n in nals if n[0]&31==7);pps=next(n for n in nals if n[0]&31==8)
frames=[];current=[]
for n in nals:
 if n[0]&31==9 and current:frames.append(current);current=[]
 current.append(n)
if current:frames.append(current)
aac=open(args.audio,'rb').read();audios=[];at=0
while at+7<=len(aac):
 size=((aac[at+3]&3)<<11)|(aac[at+4]<<3)|(aac[at+5]>>5);header=7 if aac[at+1]&1 else 9
 if size<=header:break
 audios.append(aac[at+header:at+size]);at+=size
received=collections.Counter();ready=threading.Event();stopped=threading.Event()
log=open('/tmp/mirroring-fixture-tls.log','wb')
server=subprocess.Popen(['/opt/homebrew/bin/openssl','s_server','-quiet','-accept','127.0.0.1:49734','-nocert','-tls1_2','-cipher','PSK-AES128-GCM-SHA256','-psk','0123456789abcdef0123456789abcdef','-psk_identity','BareRemote-v1','-naccept','1'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log)
def read():
 try:
  while True:
   header=server.stdout.read(4)
   if len(header)!=4:break
   length=struct.unpack('>I',header)[0]
   if not 1<=length<=16777216:break
   data=server.stdout.read(length)
   received[data[0]]+=1
   if data[0]==59:ready.set()
   if data[0]==111:print('VIEWPORT',json.loads(data[1:]),flush=True)
 except Exception as e:print('READ',type(e).__name__,flush=True)
 finally:stopped.set()
threading.Thread(target=read,daemon=True).start()
def packet(t,data=b''):
 server.stdin.write(struct.pack('>IB',len(data)+1,t)+data);server.stdin.flush()
try:
 print('WAITING_FOR_TEST_CLIENT',flush=True)
 if not ready.wait(args.seconds):raise TimeoutError('No TLS client')
 print('PSK_HANDSHAKE_AND_CONTROL_CONFIRMED',flush=True)
 packet(8,json.dumps({'name':'Synthetic desktop fixture','desktopViewport':'v1','rawKeyboard':'v1','windowScreenshot':'v1'}).encode())
 packet(44,json.dumps({'width':660,'height':550}).encode())
 packet(1,struct.pack('>I',len(sps))+sps+struct.pack('>I',len(pps))+pps)
 start=time.monotonic();index=0;audio_index=0
 while time.monotonic()-start<args.seconds and not stopped.is_set():
  frame=frames[index%len(frames)];payload=b''.join(struct.pack('>I',len(n))+n for n in frame)
  packet(83,struct.pack('>Q',index));packet(2,payload)
  while audio_index/46.875<(index+1)/30:
   packet(71,b'AAC1\0\0'+audios[audio_index%len(audios)]);audio_index+=1
  index+=1;time.sleep(max(0,start+index/30-time.monotonic()))
 print('SENT_VIDEO',index,'SENT_AAC',audio_index,flush=True)
except Exception as e:print('FIXTURE_END',type(e).__name__,str(e),flush=True)
finally:
 print('RECEIVED_PACKET_COUNTS',dict(received),flush=True)
 server.terminate();server.wait(timeout=5);log.close()
