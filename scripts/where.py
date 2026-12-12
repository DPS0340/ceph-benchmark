"""Count the client requests slower than 1 s in the slow-operation files of stage L, by the step that took
the most time. Usage: where.py <directory with the files of stage-l12.tar.gz> [runs to leave out, as L-1-4]"""
import json,glob,sys,re,collections
from datetime import datetime
D=sys.argv[1]; skip=set(sys.argv[2:])
def t(s): return datetime.strptime(s[:26],"%Y-%m-%dT%H:%M:%S.%f").timestamp()
tot=collections.Counter(); by=collections.defaultdict(collections.Counter); n=0; runs=set()
for f in sorted(glob.glob(D+"/L-*bfyes-osd*-slowops.json")):
    m=re.search(r"(L-\d+-\d+)-.*-osd(\d)-",f); run,osd=m.group(1),int(m.group(2))
    if run in skip: continue
    runs.add(run)
    for op in json.load(open(f))["ops"]:
        if not op["from_client"] or op["duration"]<=1: continue
        ev=op["events"]; best=(0,None,None)
        first=next((i for i,e in enumerate(ev) if e["event"]=="reached_pg"),len(ev))
        for i,(a,b) in enumerate(zip(ev,ev[1:])):
            g=t(b["time"])-t(a["time"])
            if g>best[0]: best=(g,"queued_for_pg" if i+1<=first else a["event"],"reached_pg" if i+1<=first else b["event"])
        _,a,b=best
        if b=="sub_op_commit_rec": k="commit of a replica"
        elif b=="op_commit": k="commit on the own drive"
        elif b=="reached_pg" and a=="queued_for_pg": k="wait before the PG"
        elif a.startswith("waiting for"): k=a
        else: k="other"
        tot[k]+=1; by[k][osd]+=1; n+=1
print(len(runs),"runs",n,"requests")
for k,v in tot.most_common(): print("  %-32s %5d %5.1f%%  by primary osd.0/1/2: %d/%d/%d"%(k,v,100*v/n,by[k][0],by[k][1],by[k][2]))
