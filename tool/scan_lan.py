import socket, concurrent.futures as cf
PORTS=[80,443,554,8000,8080,9000,1935,8554,2000]
HOSTS=[f"192.168.178.{i}" for i in range(1,255)]
def probe(a):
    h,p=a
    s=socket.socket(); s.settimeout(2.0)
    try:
        s.connect((h,p)); return (h,p)
    except Exception: return None
    finally: s.close()
tasks=[(h,p) for h in HOSTS for p in PORTS]
res={}
with cf.ThreadPoolExecutor(max_workers=80) as ex:
    for r in ex.map(probe, tasks):
        if r: res.setdefault(r[0],[]).append(r[1])
for h in sorted(res, key=lambda x:int(x.split('.')[-1])):
    print(h, sorted(res[h]))
