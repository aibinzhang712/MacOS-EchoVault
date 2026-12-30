#!/usr/bin/env python3
"""Summarize two-second snapshots and test event boundaries on the same Mach clock."""
import json, pathlib, statistics, sys
P=pathlib.Path
def summarize(rows):
    start,end=rows[0],rows[-1]
    span=end['elapsed_s']-start['elapsed_s']
    def diff(k): return end[k]-start[k]
    def mem(k): return [r[k]/1048576 for r in rows]
    phys=mem('phys_footprint_bytes')
    cpu=100*(diff('cpu_kernel_s')+diff('cpu_user_s'))/span
    rates=[x['interval_cpu_percent_one_core'] for x in rows[1:]]
    written=diff('disk_written_bytes')
    stats=dict(wall_s=span,cpu_pct_core=cpu,cpu_max_2s=max(rates),cpu_p95_2s=sorted(rates)[int(.95*len(rates))],
               footprint_mean_MiB=statistics.mean(phys),footprint_max_MiB=max(phys),
               footprint_start_MiB=phys[0],footprint_end_MiB=phys[-1],
               rss_mean_MiB=statistics.mean(mem('rss_bytes')),rss_max_MiB=max(mem('rss_bytes')),
               bytes_written=written,write_KiB_s=written/1024/span,bytes_read=diff('disk_read_bytes'),
               interrupt_wakes_s=diff('interrupt_wakeups')/span,instructions_M_s=diff('instructions')/span/1e6)
    return {k:round(v,4) for k,v in stats.items()}
def profile(path):
    file=path if path.is_file() else path/'samples.jsonl'
    rows=[json.loads(l) for l in file.read_text().splitlines()]
    assert len({(r['process_start_mach_ticks'],r['pid']) for r in rows})==1
    assert all(1.5 < r['interval_s'] < 2.5 for r in rows[1:])
    if path.is_file(): return summarize(rows)
    events={}
    labels=[]
    for line in (path/'events.log').read_text().splitlines():
        if line.startswith('EV_EVENT '):
            events[line.split()[1]]=float(line.split()[-1])
            labels.append(line)
    r=rows[-1]
    start=r['process_start_mach_ticks']*r['cpu_user_s']/r['cpu_user_mach_ticks']
    out={'events':labels}
    now=start+r['process_age_s']
    def phase(label,t0,t1):
        data=[r for r in rows if t0 <= start+r['process_age_s'] <= t1]
        if len(data)>1: out[label]=summarize(data)
    phase('standby',events['launch']+5,events.get('request',now))
    if 'inputStart' in events:
        t=events['inputStart']
        end=events.get('inputDone',now)
        phase('active',t+2,end)
        phase('first_180',t+2,min(end,t+180))
        for i in range(round((end-t)/60)):
            phase('minute_%02d'%(i+1),t+max(2,60*i),min(end,t+60*(i+1)))
        if 'saved' in events:
            phase('save_transition',end-2,events['saved']+2)
            phase('post_save',events['saved']+5,events.get('cooled',now))
            phase('including_start_save',events['request']-2,events['saved']+2)
    return out
if __name__=='__main__':
    print(json.dumps({p:profile(P(p)) for p in sys.argv[1:]},indent=2,ensure_ascii=False))
