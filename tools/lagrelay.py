# UDP relay with delay/jitter/loss each way: relay.py <listen> <target> <one-way ms> <jitter ms> <loss %>
import socket,sys,time,random,heapq,select
L,T=int(sys.argv[1]),int(sys.argv[2]);D,J,P=[float(x) for x in sys.argv[3:6]]
a=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);a.bind(('127.0.0.1',L))
b=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);b.bind(('127.0.0.1',0))
for s in(a,b):
    s.setblocking(False)
    try:s.ioctl(0x9800000C,False)
    except Exception:pass
cl=None;q=[];n=0
while True:
    now=time.perf_counter()
    while q and q[0][0]<=now:
        _,_,s,d,to=heapq.heappop(q)
        try:s.sendto(d,to)
        except OSError:pass
    r,_,_=select.select([a,b],[],[],max(0,min(.001,(q[0][0]-now) if q else .001)))
    for s in r:
        try:d,frm=s.recvfrom(65535)
        except OSError:continue
        if s is a:cl=frm;o,to=b,('127.0.0.1',T)
        else:
            if not cl:continue
            o,to=a,cl
        if random.random()*100<P:continue
        n+=1;heapq.heappush(q,(time.perf_counter()+(D+random.random()*J)/1000,n,o,d,to))
