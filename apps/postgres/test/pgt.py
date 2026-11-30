#!/usr/bin/env python3
"""Postgres app test driver (ORC8R).

Runs on the operator's machine and drives one ORC8R zone over its API: the pool under
test, a client node in the same project that runs the writer/monitor/verifier
(writer.py, mon.py, verify.py, pushed to $PGT_DIR on it), and node exec for faults.
Each scenario appends one JSON result line to $PGT_RESULTS and prints it.

Environment:
  ORC_URL         API base (default https://v0.orc8r.com)
  ORC_TOKEN_FILE  file holding the bearer token (never printed)
  PGT_ORG, PGT_PROJECT, PGT_POOL   pool under test (default sys / pgtest / pgt)
  PGT_CLIENT      node id of the client node (same project network)
  PGT_HOST        name the writer dials (default <pool>.<project>.internal)
  PGT_DIR         work dir on the client (default /srv/pgt)
  PGT_RESULTS     local results file (default ./results.jsonl)

usage: pgt.py push | nodes | load SCALE | checksum | sh SLOT CMD | wstart TAG | wstop TAG |
              verify TAG | rp | <scenario> [args]
Scenarios: s1 s2agent s2reboot s3 s4 s5 s6 s7 s9 s15 s17 s18 s19 lag upgrade downgrade s5off
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
URL = os.environ.get('ORC_URL', 'https://v0.orc8r.com')
TOKEN = open(os.environ['ORC_TOKEN_FILE']).read().strip()
ORG = os.environ.get('PGT_ORG', 'sys')
PROJ = os.environ.get('PGT_PROJECT', 'pgtest')
POOL = os.environ.get('PGT_POOL', 'pgt')
CLIENT = os.environ['PGT_CLIENT']
HOST = os.environ.get('PGT_HOST', f'{POOL}.{PROJ}.internal')
D = os.environ.get('PGT_DIR', '/srv/pgt')
RESULTS = os.environ.get('PGT_RESULTS', 'results.jsonl')
PGDATA = '/var/lib/orc-postgres/primary/pgdata'


def ts(t=None):
    return time.strftime('%H:%M:%S', time.gmtime(t if t is not None else time.time()))


def say(*a):
    print(ts(), *a, flush=True)


def api(method, path, body=None, timeout=60, retries=4):
    data = json.dumps(body).encode() if body is not None else None
    for attempt in range(retries):
        req = urllib.request.Request(URL + path, data=data, method=method)
        req.add_header('Authorization', 'Bearer ' + TOKEN)
        if data is not None:
            req.add_header('content-type', 'application/json')
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                raw = r.read()
                return json.loads(raw) if raw.strip() else {}
        except urllib.error.HTTPError as e:
            msg = e.read().decode(errors='replace')[:400]
            if e.code >= 500 and attempt + 1 < retries:
                time.sleep(3)
                continue
            raise RuntimeError(f'{method} {path}: HTTP {e.code} {msg}') from None
        except (urllib.error.URLError, TimeoutError, ConnectionError):
            if attempt + 1 < retries:
                time.sleep(3)
                continue
            raise


def nexec(node, cmd, stdin=None, timeout=40):
    if isinstance(cmd, str):
        cmd = ['sh', '-c', cmd]
    body = {'command': cmd, 'timeout_secs': timeout}
    if stdin is not None:
        body['stdin'] = stdin
    r = api('POST', f'/api/nodes/{node}/exec', body, timeout=timeout + 30, retries=1)
    return r.get('exit_code'), (r.get('stdout') or '') + (r.get('stderr') or '')


def csh(cmd, stdin=None, timeout=40):
    return nexec(CLIENT, cmd, stdin, timeout)


# ---------- pool and nodes ----------

def pool():
    return api('GET', f'/api/orgs/{ORG}/projects/{PROJ}/pools/{POOL}')


def nodes(all_states=False):
    out = []
    for n in api('GET', '/api/nodes/')['items']:
        if n['pool'] == POOL and n['project'] == PROJ and (all_states or n['state'] != 'ended'):
            out.append(n)
    return sorted(out, key=lambda n: (n.get('pool_slot') or 0, n['pool_index']))


def slot_node(slot, online=True):
    for n in nodes():
        if n.get('pool_slot') == slot and not n.get('baking') and (not online or n['state'] == 'online'):
            return n
    return None


def ssh(slot, cmd, timeout=40):
    n = slot_node(slot)
    if not n:
        raise RuntimeError(f'no online node in slot {slot}')
    return nexec(n['id'], cmd, timeout=timeout)


def put_pool(body):
    return api('PUT', f"/api/pools/{pool()['id']}", body)


def wait(pred, timeout, every=5, what=''):
    end = time.time() + timeout
    while time.time() < end:
        try:
            v = pred()
        except Exception as e:  # noqa: BLE001 - API hiccups while nodes come and go
            say('wait', what, 'error', str(e)[:120])
            v = None
        if v:
            return v
        time.sleep(every)
    raise TimeoutError(f'timed out after {timeout}s waiting for {what}')


def latest_rp(slot=1):
    r = api('GET', f'/api/orgs/{ORG}/projects/{PROJ}/pools/{POOL}/restore-points/?slot={slot}')
    pts = r.get('points', [])
    return max(pts, key=lambda p: p['committed_at']) if pts else None


def node_logs(node, since, grep=None, secs=25):
    """Retained node log lines (SSE `data:` JSON) from `since` (e.g. 10m)."""
    req = urllib.request.Request(f'{URL}/api/nodes/{node}/logs?mode=head&debug=true&since={since}')
    req.add_header('Authorization', 'Bearer ' + TOKEN)
    lines = []
    end = time.time() + secs
    try:
        with urllib.request.urlopen(req, timeout=secs) as r:
            for raw in r:
                if time.time() > end:
                    break
                raw = raw.decode(errors='replace').strip()
                if not raw.startswith('data:'):
                    continue
                try:
                    j = json.loads(raw[5:])
                except ValueError:
                    continue
                msg = j.get('message') or j.get('msg') or json.dumps(j)
                line = f"{j.get('ts') or j.get('time') or ''} {msg}"
                if j.get('fields'):
                    line += ' ' + json.dumps(j['fields'])
                if not grep or any(g in line for g in grep):
                    lines.append(line)
    except Exception:  # noqa: BLE001 - the stream ends by timeout
        pass
    return lines


# ---------- client side ----------

FILES = ['writer.py', 'mon.py', 'verify.py', 'gen-shop.sql', 'shop-checksum.sql']


def push():
    for f in FILES:
        code, out = csh(f'mkdir -p {D} && cat > {D}/{f}', stdin=open(os.path.join(HERE, f)).read())
        assert code == 0, out
    say('pushed', ' '.join(FILES), 'to', D)


def unit(name):
    return f'pgt-{name}'


def wstart(tag, host=None, sleep=0):
    start = int(time.time()) * 10_000_000
    code, out = csh(f'systemd-run --unit {unit("w-" + tag)} --property=WorkingDirectory={D} '
                    f'--setenv=PGT_DIR={D} python3 {D}/writer.py {host or HOST} {tag} {start} {sleep}')
    assert code == 0, out
    say('writer', tag, 'started', host or HOST)


def wstop(tag):
    csh(f'systemctl stop {unit("w-" + tag)}; systemctl reset-failed {unit("w-" + tag)} 2>/dev/null; true')


def mstart(tag, hosts):
    code, out = csh(f'systemd-run --unit {unit("m-" + tag)} --setenv=PGT_DIR={D} python3 {D}/mon.py {tag} '
                    + ' '.join(hosts))
    assert code == 0, out


def mstop(tag):
    csh(f'systemctl stop {unit("m-" + tag)}; systemctl reset-failed {unit("m-" + tag)} 2>/dev/null; true')


def ev(tag):
    # exec output is capped at 8 KiB: never cat the whole file (UNCERTAIN/PROGRESS lines pile up)
    code, out = csh(f"grep -E '^(START|DOWN|UP|CONN|AUTHFAIL) ' {D}/ev.{tag} | tail -n 60")
    return out.splitlines()


def acks_count(tag):
    code, out = csh(f'wc -l < {D}/acks.{tag}')
    return int(out.strip() or 0)


def verify(tag, host=None):
    def go():
        code, out = csh(f'PGT_DIR={D} python3 {D}/verify.py {host or HOST} {tag}', timeout=40)
        return json.loads(out.strip().splitlines()[-1]) if code == 0 else None
    return wait(go, 300, 10, f'verify {tag}')


def writer_state(tag):
    """'up' when the last DOWN has an UP after it (or none), else 'down'."""
    st = 'up'
    for line in ev(tag):
        if line.startswith('DOWN'):
            st = 'down'
        elif line.startswith('UP'):
            st = 'up'
    return st


def wait_outage_over(tag, timeout, min_downs=1):
    def done():
        lines = ev(tag)
        downs = sum(1 for x in lines if x.startswith('DOWN'))
        return downs >= min_downs and writer_state(tag) == 'up'
    return wait(done, timeout, 5, f'writer {tag} back up')


def wait_down(tag, timeout):
    return wait(lambda: any(x.startswith('DOWN') for x in ev(tag)), timeout, 2, f'writer {tag} down')


def checksum(host=None):
    code, out = csh(f'PGPASSWORD="$(cat {D}/pw)" psql -X -q "host={host or HOST} user=admin dbname=app '
                    f'sslmode=require connect_timeout=5" -f {D}/shop-checksum.sql', timeout=45)
    return out.strip() if code == 0 else f'ERROR {out.strip()[:200]}'


def load(scale):
    code, out = csh(f'systemd-run --unit {unit("load")} --setenv=PGPASSWORD="$(cat {D}/pw)" '
                    f'--property=StandardOutput=file:{D}/load.log --property=StandardError=file:{D}/load.log '
                    f'psql -X "host={HOST} user=admin dbname=app sslmode=require" -v scale={scale} '
                    f'-f {D}/gen-shop.sql')
    assert code == 0, out
    wait(lambda: csh(f'systemctl is-active {unit("load")} >/dev/null || echo done')[1].strip() == 'done',
         7200, 20, 'load')
    say(csh(f'tail -5 {D}/load.log')[1])
    csh(f'systemctl reset-failed {unit("load")} 2>/dev/null; true')


def record(res):
    res.setdefault('at', time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()))
    with open(RESULTS, 'a') as f:
        f.write(json.dumps(res) + '\n')
    print(json.dumps(res, indent=1), flush=True)
    return res


def rto_max(v):
    return v.get('rto_max_s', max((o['rto_s'] for o in v['outages']), default=0))


def judge(name, v, rto_limit, rpo_limit=0, extra=None, notes=''):
    ok = v['lost_acked'] <= (0 if rpo_limit == 0 else 10**12) and v.get('rpo_s', 0) <= rpo_limit \
        and rto_max(v) <= rto_limit and v.get('still_down_since') is None
    r = {'scenario': name, 'pass': ok, 'rpo_rows': v['lost_acked'], 'rpo_s': v.get('rpo_s', 0),
         'rto_s': rto_max(v), 'acked': v['acked'], 'outages': v['outages'], 'notes': notes}
    if extra:
        r.update(extra)
    return record(r)


# ---------- scenarios ----------

def postmaster_pid(slot=1):
    code, out = ssh(slot, f'head -1 {PGDATA}/postmaster.pid')
    return int(out.strip())


def s1(n='1'):
    """kill -9 the postmaster under writes. Target RPO 0, RTO <= 30 s."""
    tag = f's1{n}-{int(time.time())}'
    wstart(tag)
    time.sleep(20)
    pid = postmaster_pid()
    code, out = ssh(1, f'kill -9 {pid}')
    say('killed postmaster', pid, code, out)
    wait_down(tag, 30)
    wait_outage_over(tag, 300)
    time.sleep(10)
    wstop(tag)
    return judge('S1 kill -9 postmaster', verify(tag), 30, extra={'pid': pid})


def s2agent():
    """Agent restart under writes: postgres must not notice. RPO 0, RTO <= 120 s."""
    tag = f's2a-{int(time.time())}'
    before = postmaster_pid()
    wstart(tag)
    time.sleep(15)
    code, out = ssh(1, 'systemd-run --on-active=2 systemctl restart orc-agent')
    say('agent restart scheduled', code, out.strip())
    time.sleep(90)
    wait(lambda: slot_node(1), 300, 5, 'node 1 online')
    after = postmaster_pid()
    wstop(tag)
    return judge('S2 agent restart', verify(tag), 120,
                 extra={'postmaster_restarted': before != after})


def s2reboot():
    """Guest reboot under writes, disk intact. RPO 0, RTO <= 120 s."""
    tag = f's2r-{int(time.time())}'
    n0 = slot_node(1)
    wstart(tag)
    time.sleep(15)
    code, out = nexec(n0['id'], 'systemd-run --on-active=3 systemctl reboot')
    say('reboot scheduled on', n0['name'], code, out.strip())
    wait_down(tag, 120)
    wait_outage_over(tag, 1500)
    time.sleep(10)
    wstop(tag)
    n1 = slot_node(1)
    return judge('S2 node reboot', verify(tag), 120,
                 extra={'node_before': n0['name'], 'node_after': n1 and n1['name'],
                        'replaced': not n1 or n1['id'] != n0['id']})


def s3(n='1'):
    """Graceful terminate of node 1 under writes. RPO 0, RTO <= 10 min."""
    tag = f's3{n}-{int(time.time())}'
    sum0 = checksum()
    n0 = slot_node(1)
    wstart(tag)
    time.sleep(20)
    t0 = time.time()
    api('POST', f"/api/nodes/{n0['id']}/terminate", {'reason': 'pg harness S3'})
    say('terminate', n0['name'])
    wait_down(tag, 120)
    wait_outage_over(tag, 1800)
    t1 = time.time()
    time.sleep(10)
    wstop(tag)
    sum1 = checksum()
    n1 = slot_node(1)
    v = verify(tag)
    return judge('S3 graceful terminate', v, 600,
                 extra={'node_before': n0['name'], 'node_after': n1 and n1['name'],
                        'dataset_intact': sum0 == sum1, 'terminate_to_up_s': round(t1 - t0, 1)})


def sysrq_off(node_id):
    return nexec(node_id, "systemd-run --on-active=3 /bin/sh -c "
                          "'echo 1 > /proc/sys/kernel/sysrq; echo o > /proc/sysrq-trigger'")


def s4(n='1', pre='30'):
    """Hard loss of the only node (guest power-off via sysrq) after PRE seconds of writes.

    Phase A: RPO ~ age of the newest restore point (~5 min typical). `loss_window_s` is that age
    at the loss; `rpo_s` is the span of the writer's own acknowledged writes that were lost."""
    tag = f's4{n}-{int(time.time())}'
    sum0 = checksum()
    n0 = slot_node(1)
    wstart(tag)
    time.sleep(int(pre))
    rp = latest_rp()
    code, out = sysrq_off(n0['id'])
    t_kill = time.time() + 3
    say('sysrq power-off scheduled on', n0['name'], code, out.strip(), 'newest point',
        rp and ts(rp['committed_at']))
    wait_down(tag, 180)
    wait_outage_over(tag, 2400)
    time.sleep(10)
    wstop(tag)
    n1 = slot_node(1)
    v = verify(tag)
    sum1 = checksum()
    rp_age = round(t_kill - rp['committed_at'], 1) if rp else None
    warn = n1.get('warnings') if n1 else None
    restore = node_logs(n1['id'], '40m', ['App data restored', 'app data: restored']) if n1 else []
    res = {'scenario': 'S4 hard loss, single node', 'rpo_rows': v['lost_acked'], 'rpo_s': v.get('rpo_s', 0),
           'rto_s': rto_max(v), 'acked': v['acked'], 'outages': v['outages'],
           'restore_point_age_at_loss_s': rp_age, 'pre_kill_writes_s': int(pre), 'node_before': n0['name'],
           'node_after': n1 and n1['name'], 'dataset_intact': sum0 == sum1, 'new_node_warnings': warn,
           'restore_lines': restore[-6:]}
    # The real loss window runs from the restored point to the last acknowledged write that
    # did not survive; the writer's own span undercounts it when the writer started after the point.
    res['loss_window_s'] = round(v['last_lost_at'] - rp['created_at'], 1) if v['lost_acked'] and rp else 0
    res['pass'] = res['loss_window_s'] <= 300 and res['rto_s'] <= 900 + 120 and sum0 == sum1
    return record(res)


def s15():
    """Password rotation via param under writes: old rejected, new accepted, RPO 0."""
    import secrets
    tag = f's15-{int(time.time())}'
    new = 'pgt-' + secrets.token_urlsafe(18)
    old = csh(f'cat {D}/pw')[1].strip()
    csh(f'umask 077; cat > {D}/pw.alt', stdin=new)
    wstart(tag)
    time.sleep(15)
    p = pool()
    apps = p['apps']
    for a in apps:
        if a['name'].startswith('postgres'):
            a['params']['db_password'] = new
    put_pool({'apps': apps})
    say('password param changed; pool version', pool()['version'])
    wait(lambda: any('pwfile=' + D + '/pw.alt' in x for x in ev(tag)), 900, 5, 'writer on new password')
    time.sleep(10)
    wstop(tag)
    code_old, out_old = csh(f'PGPASSWORD="$(cat {D}/pw)" psql -X -c "select 1" '
                            f'"host={HOST} user=admin dbname=app sslmode=require connect_timeout=5"')
    code_new, out_new = csh(f'PGPASSWORD="$(cat {D}/pw.alt)" psql -X -tAc "select 1" '
                            f'"host={HOST} user=admin dbname=app sslmode=require connect_timeout=5"')
    v = verify(tag)
    ok = code_old != 0 and 'password authentication failed' in out_old and code_new == 0
    csh(f'mv {D}/pw {D}/pw.prev && mv {D}/pw.alt {D}/pw')
    r = judge('S15 password rotation', v, 120,
              extra={'old_rejected': code_old != 0, 'old_error': out_old.strip()[-120:],
                     'new_accepted': code_new == 0})
    if not ok:
        r['pass'] = False
        record({'scenario': 'S15 password rotation (auth check)', 'pass': False, 'notes': 'see previous'})
    del old
    return r


def s17():
    """TLS required: plain TCP refused; network superuser and replication role refused."""
    res = {}
    for name, conn in [('plain_tcp', f'host={HOST} user=admin dbname=app sslmode=disable'),
                       ('superuser_tls', f'host={HOST} user=postgres dbname=postgres sslmode=require'),
                       ('superuser_plain', f'host={HOST} user=postgres dbname=postgres sslmode=disable'),
                       ('app_tls', f'host={HOST} user=admin dbname=app sslmode=require')]:
        code, out = csh(f'PGPASSWORD="$(cat {D}/pw)" psql -X -tAc "select current_user, ssl from '
                        f'pg_stat_ssl where pid=pg_backend_pid()" "{conn} connect_timeout=5"')
        res[name] = {'ok': code == 0, 'out': out.strip()[-200:]}
    code, out = csh(f'PGPASSWORD="$(cat {D}/pw)" psql -X "host={HOST} user=replicator dbname=replication '
                    f'replication=true sslmode=require connect_timeout=5" -c "IDENTIFY_SYSTEM"')
    res['replication_no_cert'] = {'ok': code == 0, 'out': out.strip()[-200:]}
    ok = (not res['plain_tcp']['ok'] and not res['superuser_tls']['ok'] and not res['superuser_plain']['ok']
          and res['app_tls']['ok'] and not res['replication_no_cert']['ok'])
    return record({'scenario': 'S17 TLS required', 'pass': ok, 'checks': res})


def s18():
    """Exhaust max_connections from a second process, then confirm a clean error and recovery."""
    tag = f's18-{int(time.time())}'
    wstart(tag)
    time.sleep(5)
    hog = (f"import psycopg2,time\npw=open('{D}/pw').read().strip()\ncs=[]\n"
           f"while len(cs)<400:\n"
           f"  try: cs.append(psycopg2.connect(host='{HOST}',user='admin',dbname='app',password=pw,"
           f"sslmode='require',connect_timeout=5))\n"
           f"  except Exception as e: print(len(cs),'FULL',str(e).strip()[:200],flush=True); break\n"
           f"time.sleep(60)\n")
    csh(f'cat > {D}/hog.py', stdin=hog)
    csh(f'systemd-run --unit {unit("hog")} --property=StandardOutput=file:{D}/hog.log python3 {D}/hog.py')
    wait(lambda: 'FULL' in csh(f'cat {D}/hog.log')[1], 120, 3, 'connections exhausted')
    hog_out = csh(f'cat {D}/hog.log')[1].strip()
    code, newconn = csh(f'PGPASSWORD="$(cat {D}/pw)" psql -X -tAc "select 1" '
                        f'"host={HOST} user=admin dbname=app sslmode=require connect_timeout=5"')
    alive_during = acks_count(tag)
    time.sleep(5)
    alive_during = acks_count(tag) - alive_during
    csh(f'systemctl stop {unit("hog")}; systemctl reset-failed {unit("hog")} 2>/dev/null; true')
    time.sleep(3)
    code2, after = csh(f'PGPASSWORD="$(cat {D}/pw)" psql -X -tAc "select 1" '
                       f'"host={HOST} user=admin dbname=app sslmode=require connect_timeout=5"')
    wstop(tag)
    v = verify(tag)
    ok = code != 0 and code2 == 0 and v['lost_acked'] == 0
    return record({'scenario': 'S18 max_connections exhausted', 'pass': ok, 'hog': hog_out,
                   'new_conn_while_full': newconn.strip()[-200:], 'existing_writer_acks_in_5s': alive_during,
                   'new_conn_after_release_ok': code2 == 0, 'rpo_rows': v['lost_acked'],
                   'rto_s': rto_max(v)})


def s19(version):
    """App version change under writes. RPO 0, one short writer outage."""
    tag = f's19-{int(time.time())}'
    wstart(tag)
    time.sleep(15)
    p = pool()
    v0 = p['version']
    apps = p['apps']
    for a in apps:
        if a['name'].startswith('postgres'):
            a['version'] = version
    r = put_pool({'apps': apps})
    say('pool version', v0, '->', r.get('version'))
    wait_down(tag, 900)
    wait_outage_over(tag, 900)
    wait(lambda: not pool().get('park_reason'), 900, 10, 'pool settled')
    time.sleep(10)
    wstop(tag)
    return judge('S19 app version change', verify(tag), 120, extra={'to_version': version})


def resize(n):
    put_pool({'size': n})
    say('resize to', n)


def all_streaming(n):
    """node 1 reports n-1 streaming replicas."""
    code, out = ssh(1, "sudo -u postgres psql -X -tAc \"select count(*) from pg_stat_replication "
                       "where state='streaming'\" -h /var/run/postgresql")
    return code == 0 and out.strip().isdigit() and int(out.strip()) >= n - 1


def s7(seq='3,1'):
    """Resize through SEQ (e.g. 3,1 or 1,3) under writes: RPO 0, writer never down."""
    tag = f's7-{int(time.time())}'
    wstart(tag)
    time.sleep(10)
    steps = []
    for target in [int(x) for x in seq.split(',')]:
        t0 = time.time()
        resize(target)
        if target > 1:
            wait(lambda: all_streaming(target), 2400, 15, f'{target - 1} replicas streaming')
        wait(lambda: len([n for n in nodes() if not n.get('baking')]) == target
             and all(n['state'] == 'online' for n in nodes()), 1800, 10, f'{target} nodes')
        steps.append({'to': target, 'took_s': round(time.time() - t0)})
        say('reached', target, 'in', steps[-1]['took_s'], 's')
        time.sleep(20)
    wstop(tag)
    return judge(f'S7 scale {seq} under writes', verify(tag), 0, extra={'steps': steps})


def s6():
    """Terminate a replica under writes: writer unaffected, replica rebuilt."""
    tag = f's6-{int(time.time())}'
    wstart(tag)
    time.sleep(10)
    r = slot_node(2)
    t0 = time.time()
    api('POST', f"/api/nodes/{r['id']}/terminate", {'reason': 'pg harness S6'})
    say('terminated replica', r['name'])
    wait(lambda: (slot_node(2) or {}).get('id') not in (None, r['id']), 1800, 10, 'replacement slot 2 online')
    wait(lambda: all_streaming(3), 1200, 10, 'replica streaming again')
    t1 = time.time()
    wstop(tag)
    return judge('S6 replica loss', verify(tag), 0, extra={'rebuild_s': round(t1 - t0), 'replica': r['name']})


def s5():
    """Hard loss of node 1 with 2 replicas: RPO = replication lag (~0), RTO measured."""
    tag = f's5-{int(time.time())}'
    n0 = slot_node(1)
    wstart(tag)
    time.sleep(30)
    sysrq_off(n0['id'])
    say('sysrq power-off of node 1', n0['name'])
    wait_down(tag, 180)
    wait_outage_over(tag, 2400)
    time.sleep(10)
    wstop(tag)
    n1 = slot_node(1)
    decided = node_logs(n1['id'], '40m', ['postgres start:']) if n1 else []
    v = verify(tag)
    return judge('S5 writer loss, 2 replicas', v, 900, extra={'node_before': n0['name'],
                                                              'node_after': n1 and n1['name'],
                                                              'decision': decided[-4:]})


def s5off(hold='600'):
    """Cloud writer powered off from inside the guest (sysrq o) in a pool of 3: the machine stays
    at the provider, powered off. The node and the pool must warn that it is powered off at the
    provider and it must not be replaced. After HOLD seconds it is terminated; its replacement
    takes slot 1, copies from the freshest replica and writes resume with RPO 0."""
    tag = f's5off-{int(time.time())}'
    n0 = slot_node(1)
    wstart(tag)
    time.sleep(30)
    sysrq_off(n0['id'])
    t_off = time.time() + 3
    say('sysrq power-off of node 1', n0['name'])
    wait_down(tag, 180)
    first_node_warn = first_pool_warn = None
    replaced_early = []
    samples = []
    end = t_off + int(hold)
    while time.time() < end:
        try:
            cur = [x for x in nodes(all_states=True) if x['id'] == n0['id']]
            p = pool()
            nw = cur[0].get('warnings') if cur else None
            pw = p.get('warnings')
            el = round(time.time() - t_off)
            if nw and first_node_warn is None:
                first_node_warn = {'after_s': el, 'warnings': nw}
                say('node warning', nw)
            if pw and first_pool_warn is None:
                first_pool_warn = {'after_s': el, 'warnings': pw}
                say('pool warning', pw)
            others = [x['name'] for x in nodes() if x.get('pool_slot') == 1 and x['id'] != n0['id']]
            if others:
                replaced_early = others
            samples.append({'t': el, 'state': cur[0]['state'] if cur else 'gone', 'node_warn': nw,
                            'pool_warn': pw, 'slot1_others': others})
        except Exception as e:  # noqa: BLE001
            say('poll error', e)
        time.sleep(30)
    t_term = time.time()
    api('POST', f"/api/nodes/{n0['id']}/terminate", {'reason': 'pg harness S5 powered-off writer'})
    say('terminated', n0['name'])
    errors = []
    try:
        wait_outage_over(tag, 2400)
    except TimeoutError as e:
        errors.append(str(e))
    t_up = time.time()
    time.sleep(10)
    wstop(tag)
    n1 = slot_node(1)
    decided = node_logs(n1['id'], '40m', ['postgres start:'], secs=30) if n1 else []
    v = verify(tag)
    return judge('S5 writer powered off at provider (cloud, pool of 3)', v, 10**6,
                 extra={'node_before': n0['name'], 'node_after': n1 and n1['name'],
                        'first_node_warning': first_node_warn, 'first_pool_warning': first_pool_warn,
                        'replaced_before_terminate': replaced_early, 'hold_s': int(hold),
                        'terminate_to_writes_s': round(t_up - t_term, 1), 'samples': samples[::4] + samples[-1:],
                        'decision': decided[-6:], 'errors': errors})


PROBE = r'''
import socket,ssl,struct,sys
host=sys.argv[1]; port=int(sys.argv[2]) if len(sys.argv)>2 else 5432
try:
    ip=socket.getaddrinfo(host,port,proto=socket.IPPROTO_TCP)[0][4][0]
except Exception as e:
    print('DNS_FAIL',e); sys.exit(3)
try:
    s=socket.create_connection((ip,port),timeout=5)
    s.sendall(struct.pack('!ii',8,80877103))
    r=s.recv(1)
    print('REACHED',ip,'sslrequest_reply',r)
except Exception as e:
    print('TCP_FAIL',ip,e); sys.exit(4)
'''


def probe_from(node_id, host, port=5432):
    """Postgres-level reachability from any node (python3 only): DNS, TCP, SSLRequest -> b'S'."""
    return nexec(node_id, ['python3', '-c', PROBE, host, str(port)])


def set_expose(expose, name=None):
    p = pool()
    apps = p['apps']
    for a in apps:
        if a['name'].startswith('postgres'):
            ep = {'expose': expose}
            if name:
                ep['name'] = name
            a['endpoints'] = {'pg': ep}
    r = put_pool({'apps': apps})
    say('expose', expose, name, 'pool version', r.get('version'))
    return r


def endpoints():
    return api('GET', f"/api/pools/{pool()['id']}/endpoints")['items']


FILL = '/var/lib/orc-postgres/primary/pgt-fill.bin'


def s9_fill():
    """Fill node 1's App-data file system (fallocate, nothing written to the host) under writes."""
    tag = f's9-{int(time.time())}'
    wstart(tag)
    time.sleep(10)
    code, out = ssh(1, f"avail=$(df -B1 --output=avail /var/lib/orc-postgres/primary | tail -1); "
                       f"fallocate -l $((avail - 8*1024*1024)) {FILL}; df -h /var/lib/orc-postgres/primary | tail -1")
    say('filled', code, out.strip())
    try:
        wait_down(tag, 300)
    except TimeoutError:
        say('writer never failed while full')
    time.sleep(20)
    print('\n'.join(ev(tag)[-6:]))
    return tag


def s9(grow_to='12'):
    """Fill the App-data fs under writes, then grow it; ENOSPC must surface cleanly and writes resume."""
    n0 = slot_node(1)
    tag = s9_fill()
    code, out = ssh(1, "df -h /var/lib/orc-postgres/primary | tail -1; systemctl is-active postgres; systemctl show postgres -p NRestarts")
    say('while full:', out.strip())
    time.sleep(60)
    code, out = ssh(1, "df -h /var/lib/orc-postgres/primary | tail -1; systemctl is-active postgres; systemctl show postgres -p NRestarts")
    say('after 60s full:', out.strip())
    full_logs = node_logs(n0['id'], '3m', ['No space', 'ENOSPC', 'PANIC', 'could not', 'app failed', 'termination'])
    t0 = time.time()
    r = put_pool({'app_data_gib': int(grow_to)})
    say('app_data_gib ->', grow_to, 'version', r.get('version'))
    try:
        wait_outage_over(tag, 2400)
        up = True
    except TimeoutError as e:
        up = False
        say(e)
    t1 = time.time()
    time.sleep(10)
    wstop(tag)
    n1 = slot_node(1)
    code, out = ssh(1, "df -h /var/lib/orc-postgres/primary | tail -1; ls -la /var/lib/orc-postgres/primary/ | head") if n1 else (None, '')
    v = verify(tag)
    enospc = any('No space left' in e for e in [o['error'] for o in v['outages']])
    record({'scenario': 'S9 app-data disk full', 'pass': up and enospc and v['lost_acked'] == 0, 'writer_errors': [o['error'] for o in v['outages']],
                'outages': v['outages'], 'rpo_rows': v['lost_acked'], 'recovered': up,
                'resize_to_writes_s': round(t1 - t0), 'node_before': n0['name'], 'node_after': n1 and n1['name'],
                'after': out.strip(), 'full_logs': full_logs[-15:], 'checksum': checksum()})


def lag_load(rows=1_000_000, pad=2000):
    """One big INSERT on the writer (WAL burst) from the client, as a unit."""
    sql = (f"INSERT INTO ledger(id,writer,pad) SELECT 9000000000000000000-g,'lag',repeat(md5(g::text),{pad // 32}) "
           f"FROM generate_series(1,{rows}) g")
    code, out = csh(f'systemd-run --unit {unit("lag")} --setenv=PGPASSWORD="$(cat {D}/pw)" '
                    f'--property=StandardOutput=file:{D}/lag.log --property=StandardError=file:{D}/lag.log '
                    f'psql -X "host={HOST} user=admin dbname=app sslmode=require" -c "{sql}"')
    assert code == 0, out


def lag(rows='1000000', secs='240'):
    """WAL burst on the writer; sample replica lag on node 1 and look for the lag warning.

    ROWS x ~2 KB lands on the writer as heap plus WAL: 3M rows (6 GB) filled a 10 GiB App-data
    volume, so the default is 1M (~2 GB)."""
    tag = f'lag-{int(time.time())}'
    t0 = time.time()
    wstart(tag)
    lag_load(int(rows))
    samples = []
    end = time.time() + int(secs)
    q = ("select coalesce(max(extract(epoch from flush_lag)),0)::numeric(10,2), "
         "coalesce(max(pg_wal_lsn_diff(pg_current_wal_lsn(),flush_lsn)),0)::bigint from pg_stat_replication")
    while time.time() < end:
        code, out = ssh(1, f'sudo -u postgres psql -X -tA -F " " -h /var/run/postgresql -c "{q}"')
        if code == 0 and out.strip():
            f, b = out.split()[:2]
            samples.append((round(time.time() - t0), float(f), int(b)))
        time.sleep(5)
    csh(f'systemctl stop {unit("lag")}; systemctl reset-failed {unit("lag")} 2>/dev/null; true')
    wstop(tag)
    n1 = slot_node(1)
    lines = node_logs(n1['id'], f'{int(time.time() - t0) + 60}s', ['postgres lag:'])
    warns = [n.get('warnings') for n in nodes()]
    sustained = max((s[1] for s in samples), default=0)
    v = verify(tag)
    return record({'scenario': 'replication lag under load', 'max_flush_lag_s': sustained,
                   'max_bytes_behind': max((s[2] for s in samples), default=0), 'samples': samples[::3],
                   'lag_log_lines': lines[-8:], 'node_warnings': warns, 'rpo_rows': v['lost_acked'],
                   'load': csh(f'cat {D}/lag.log')[1].strip()[-200:],
                   'pass': (sustained < 1) or any('WARNING' in x for x in lines)})


def majors():
    """{slot: server_version} of every online node, read over the local socket."""
    out = {}
    for n in nodes():
        if n['state'] != 'online' or n.get('baking'):
            continue
        code, v = nexec(n['id'], 'sudo -u postgres psql -X -tAc "show server_version" -h /var/run/postgresql')
        out[n.get('pool_slot')] = v.strip() if code == 0 else f'ERR {v.strip()[-80:]}'
    return out


def set_version(version):
    p = pool()
    apps = p['apps']
    for a in apps:
        if a['name'].startswith('postgres'):
            a['version'] = version
    return put_pool({'apps': apps})


UPGRADE_GREP = ['upgrade:', 'postgres upgrade:', 'HOLD:', 'decided', 'copying', 'streaming from', 'parked',
                'PARKED', 'refused', 'older major']


def upgrade(version='19', settle='3600'):
    """Major upgrade under writes: save the pool naming a newer major. RPO 0, one writer outage
    (pg_upgrade --link on node 1); replicas copy afresh; every node ends on the new major; the
    shop data set is unchanged."""
    tag = f'up{version}-{int(time.time())}'
    sum0 = checksum()
    before = majors()
    say('before', before, 'checksum', sum0)
    wstart(tag)
    time.sleep(20)
    t0 = time.time()
    r = set_version(version)
    say('pool version', r.get('version'), 'apps', [(a['name'], a.get('version')) for a in r.get('apps', [])])
    errors = []
    t_down = t_up = t_all = t_rm = None
    try:
        wait_down(tag, 2400)
        t_down = time.time()
        wait_outage_over(tag, 2400)
        t_up = time.time()
        say('writes back after', round(t_up - t0), 's from save')

        def all_new():
            m = majors()
            return len(m) == 3 and all(str(v).split('.')[0] == str(version) for v in m.values()) \
                and all_streaming(3)
        wait(all_new, int(settle), 15, f'every node on {version} and streaming')
        t_all = time.time()
        # The app never removes the old major's packages any more; nothing to wait for.
    except Exception as e:  # noqa: BLE001 - one-way change: always record what was seen
        errors.append(str(e)[:300])
        say('ERROR', e)
    time.sleep(10)
    wstop(tag)
    v = verify(tag)
    sum1 = checksum()
    logs = {}
    for n in nodes():
        logs[n.get('pool_slot')] = node_logs(n['id'], f'{int(time.time() - t0) + 120}s', UPGRADE_GREP, secs=40)[-40:]
    pkgs = {}
    for n in nodes():
        if n['state'] == 'online':
            pkgs[n.get('pool_slot')] = nexec(n['id'], "dpkg-query -W -f '${Package} ${Version} ${db:Status-Abbrev}\\n' "
                                                      "'postgresql-1*' 2>/dev/null | grep -v '^postgresql-1[0-9]*-' ")[1].strip()

    def rel(t):
        return round(t - t0, 1) if t else None
    return judge(f'major upgrade to {version} under writes', v, 900,
                 extra={'before': before, 'after': majors(), 'dataset_intact': sum0 == sum1, 'checksum': sum1,
                        'save_to_first_fail_s': rel(t_down), 'save_to_writes_back_s': rel(t_up),
                        'save_to_all_new_streaming_s': rel(t_all), 'save_to_old_removed_s': rel(t_rm),
                        'errors': errors, 'logs': logs, 'packages': pkgs})


def downgrade(version='18', back='19', watch='600'):
    """Save the pool naming an older major: the save is refused, or the start HOLDs with the
    documented message and no data is touched. Then the newer major is put back."""
    tag = f'down{version}-{int(time.time())}'
    sum0 = checksum()
    wstart(tag)
    time.sleep(15)
    t0 = time.time()
    try:
        r = set_version(version)
        refused = None
        say('saved', r.get('version'))
    except RuntimeError as e:
        refused = str(e)
        say('save refused', refused)
    seen = []
    if refused is None:
        end = time.time() + int(watch)
        while time.time() < end:
            hold = []
            for n in nodes():
                hold += node_logs(n['id'], f'{int(time.time() - t0) + 60}s', ['HOLD:', 'older major'], secs=10)
            if hold:
                seen = hold
                break
            time.sleep(20)
        say('hold lines', seen[-4:])
        p = pool()
        state = {'park_reason': p.get('park_reason'), 'warnings': p.get('warnings'), 'majors': majors(),
                 'nodes': [(n['name'], n.get('pool_slot'), n['state'], n.get('warnings')) for n in nodes()]}
        r = set_version(back)
        say('put back', back, r.get('version'))
        try:
            wait(lambda: writer_state(tag) == 'up' and len(majors()) == 3 and all_streaming(3), 2400, 15, 'settled')
        except TimeoutError as e:
            say(e)
    else:
        state = {'majors': majors()}
    time.sleep(10)
    wstop(tag)
    v = verify(tag)
    sum1 = checksum()
    ok = (refused is not None or any('older major is refused' in x for x in seen)) and v['lost_acked'] == 0 \
        and sum0 == sum1
    return record({'scenario': f'downgrade to {version} refused', 'pass': ok, 'refused_at_save': refused,
                   'hold_lines': seen[-6:], 'state_while_held': state, 'after': majors(),
                   'rpo_rows': v['lost_acked'], 'rto_s': rto_max(v), 'outages': v['outages'],
                   'dataset_intact': sum0 == sum1})


# ---------- v0.14.3-rc2 run: topology, primary rebuilt under running replicas, full disk ----------

def psql_local(node_id, sql, timeout=40):
    code, out = nexec(node_id, f'sudo -u postgres psql -X -tA -F "|" -h /var/run/postgresql -c "{sql}"',
                      timeout=timeout)
    return code, out.strip()


def check(expect='3'):
    """Topology of the pool: replicas streaming (application_name), no replication slots,
    wal_keep_size against the data file system, the disk reserve, versions and roles."""
    expect = int(expect)
    n1 = slot_node(1)
    out = {'scenario': f'topology check ({expect} node)', 'nodes': {}}
    for n in nodes():
        if n['state'] != 'online' or n.get('baking'):
            continue
        sl = n.get('pool_slot')
        row = {'name': n['name'], 'agent': n.get('agent_version'), 'warnings': n.get('warnings')}
        row['version'] = psql_local(n['id'], 'show server_version')[1]
        row['in_recovery'] = psql_local(n['id'], 'select pg_is_in_recovery()')[1]
        row['wal_keep_size'] = psql_local(n['id'], 'show wal_keep_size')[1]
        row['max_slot_wal_keep_size'] = psql_local(n['id'], 'show max_slot_wal_keep_size')[1]
        row['slots'] = psql_local(n['id'], 'select count(*) from pg_replication_slots')[1]
        row['df'] = nexec(n['id'], 'df -Pk /var/lib/orc-postgres/primary | tail -1; '
                                   'ls -la /var/lib/orc-postgres/reserve/ 2>&1 | tail -n +2; '
                                   'systemctl show postgres -p NRestarts')[1].strip()
        row['log'] = node_logs(n['id'], '2h', ['reserve', 'decided', 'streaming', 'primary', 'replica',
                                               'slot', 'WARN', 'HOLD', 'PARKED'], secs=15)[-12:]
        out['nodes'][sl] = row
    code, rep = psql_local(n1['id'], 'select application_name, state, sync_state, client_addr '
                                     'from pg_stat_replication order by 1')
    out['pg_stat_replication'] = rep.splitlines()
    out['streaming'] = sum(1 for x in rep.splitlines() if '|streaming|' in x)
    # wal_keep_size = data file system / 8, clamped to 96 MB .. 2 GB
    fs_kb = int(out['nodes'][1]['df'].split()[1])
    want_mb = max(96, min(2048, fs_kb // 8 // 1024))
    out['wal_keep_expected_mb'] = want_mb
    names = sorted(r['name'] for s, r in out['nodes'].items() if s != 1)
    apps = sorted(x.split('|')[0] for x in rep.splitlines() if x)
    out['pass'] = (out['streaming'] == expect - 1 and all(r['slots'] == '0' for r in out['nodes'].values())
                   and out['nodes'][1]['in_recovery'] == 'f'
                   and all(r['in_recovery'] == 't' for s, r in out['nodes'].items() if s != 1))
    out['application_names'] = apps
    out['replica_names'] = names
    return record(out)


def pm_start(node_id):
    return psql_local(node_id, 'select pg_postmaster_start_time()')[1]


def s2rep(n='1'):
    """Terminate the slot-1 machine under writes while the replicas run: the replacement
    restores, and the RUNNING replicas reconnect and stream again without a restart and
    without any replication-slot error. RPO 0."""
    tag = f's2rep{n}-{int(time.time())}'
    sum0 = checksum()
    n0 = slot_node(1)
    reps = {s: slot_node(s) for s in (2, 3)}
    before = {s: pm_start(r['id']) for s, r in reps.items()}
    wstart(tag)
    time.sleep(20)
    t0 = time.time()
    api('POST', f"/api/nodes/{n0['id']}/terminate", {'reason': 'pg harness S2 primary rebuilt'})
    say('terminate', n0['name'], 'replicas', {s: r['name'] for s, r in reps.items()})
    wait_down(tag, 180)
    wait_outage_over(tag, 1800)
    t_up = time.time()
    say('writes back after', round(t_up - t0), 's')
    err = None
    try:
        wait(lambda: all_streaming(3), 900, 10, 'both replicas streaming again')
    except TimeoutError as e:
        err = str(e)
    t_stream = time.time()
    time.sleep(10)
    wstop(tag)
    n1 = slot_node(1)
    after = {s: pm_start(r['id']) for s, r in reps.items()}
    rlogs = {s: node_logs(r['id'], f'{int(time.time() - t0) + 60}s',
                          ['slot', 'streaming', 'replication', 'FATAL', 'PARKED', 'copying', 'restart'], secs=20)[-25:]
             for s, r in reps.items()}
    slot_errs = [x for v in rlogs.values() for x in v if 'replication slot' in x]
    p1logs = node_logs(n1['id'], f'{int(time.time() - t0) + 60}s',
                       ['restored', 'decided', 'replica_', 'slot', 'timeline', 'WAIT', 'HOLD'], secs=20)[-20:] if n1 else []
    rep = psql_local(n1['id'], 'select application_name, state from pg_stat_replication')[1] if n1 else ''
    v = verify(tag)
    sum1 = checksum()
    r = judge('S2 primary rebuilt under running replicas', v, 900,
              extra={'node_before': n0['name'], 'node_after': n1 and n1['name'],
                     'terminate_to_writes_s': round(t_up - t0, 1), 'terminate_to_all_streaming_s': round(t_stream - t0, 1),
                     'replica_postmaster_start_before': before, 'replica_postmaster_start_after': after,
                     'replicas_restarted': before != after, 'replication_slot_errors': slot_errs,
                     'pg_stat_replication': rep.splitlines(), 'dataset_intact': sum0 == sum1,
                     'errors': [err] if err else [], 'replica_logs': rlogs, 'primary_logs': p1logs})
    if err or slot_errs or before != after or sum0 != sum1:
        r['pass'] = False
        record({'scenario': 'S2 primary rebuilt (replica criteria)', 'pass': False,
                'notes': 'see previous row: streaming/slot errors/replica restart/data set'})
    return r


PROBE_FIND = "find / -xdev -name probe-postgres.sh -path '*postgres*' 2>/dev/null | head -1"
FILL2 = '/var/lib/orc-postgres/reserve/pgt-fill.reserve'


def readiness(n):
    """Probe exit code on the node, the pool's endpoints, and what the names resolve to."""
    code, out = nexec(n['id'], f'p=$({PROBE_FIND}); cd $(dirname $p) && ./probe-postgres.sh; echo "probe_exit=$?"; '
                               'ls /var/lib/orc-postgres/state/ 2>/dev/null || ls /var/lib/orc-postgres/')
    try:
        eps = endpoints()
    except Exception as e:  # noqa: BLE001
        eps = str(e)
    res = csh(f'getent ahostsv4 {HOST} | head -3; echo ---; getent ahostsv4 {POOL}-{n.get("pool_slot")}.{PROJ}.internal | head -1')[1]
    return {'probe': out.strip()[-400:], 'endpoints': eps, 'resolve': res.strip()}


def slot_map():
    return {n.get('pool_slot'): f"{n['name']}:{n['state']}{':baking' if n.get('baking') else ''}" for n in nodes()}


def diskfull(grow_to='20', burst='300000', hold='60', cap='1500'):
    """Fill the primary's App-data file system under writes until PostgreSQL panics. Expect a
    restart READ-ONLY (DISK FULL warning, default_transaction_read_only on, reserve given back,
    probe unready), reads served, writes refused. Then grow app_data_gib: the roll takes the
    not-serving slot-1 machine first, writes come back, 0 acked rows lost.
    The fill file sits under reserve/ as *.reserve, which no capture takes."""
    import threading
    n0 = slot_node(1)
    # slot names (<pool>-<slot>) are the DNS names; a replacement node's own name is not
    own = f"{POOL}-1.{PROJ}.internal"
    multi = len([n for n in nodes() if not n.get('baking')]) > 1
    sum0 = checksum()
    tag = f'df-{int(time.time())}'
    code, dev = nexec(n0['id'], 'stat -L -c %d /var/lib/orc-postgres/primary /var/lib/orc-postgres/reserve; '
                                'ls -la /var/lib/orc-postgres/reserve; systemctl show postgres -p NRestarts')
    say('devices/reserve', dev.strip())
    wstart(tag)
    time.sleep(10)
    code, out = nexec(n0['id'], f"avail=$(df -B1 --output=avail /var/lib/orc-postgres/primary | tail -1); "
                                f"fallocate -l $((avail - 64*1024*1024)) {FILL2}; df -h /var/lib/orc-postgres/primary | tail -1")
    say('filled to 64 MB free', code, out.strip())
    t_fill = time.time()
    lag_load(int(burst), 2000)
    try:
        wait_down(tag, 600)
    except TimeoutError:
        say('writer never failed while full')
    t_down = time.time()
    csh(f'systemctl stop {unit("lag")}; systemctl reset-failed {unit("lag")} 2>/dev/null; true')

    def ro():
        c, o = psql_local(n0['id'], 'show default_transaction_read_only')
        return o if c == 0 and o == 'on' else None
    try:
        wait(ro, 600, 5, 'node 1 back up read-only')
        t_ro = time.time()
    except TimeoutError:
        t_ro = None
    say('read-only at', t_ro and round(t_ro - t_down, 1))
    time.sleep(15)
    st = {'read_only': psql_local(n0['id'], 'show default_transaction_read_only')[1],
          'nrestarts_1': nexec(n0['id'], 'systemctl show postgres -p NRestarts; systemctl is-active postgres; '
                                         'df -h /var/lib/orc-postgres/primary | tail -1; '
                                         'ls -la /var/lib/orc-postgres/reserve')[1].strip()}
    st['readiness'] = readiness(n0)
    pw = f'PGPASSWORD="$(cat {D}/pw)"'
    st['read_via_own_name'] = csh(f'{pw} psql -X -tAc "select count(*) from ledger" '
                                  f'"host={own} user=admin dbname=app sslmode=require connect_timeout=5" 2>&1')[1].strip()[-200:]
    st['write_via_own_name'] = csh(f'{pw} psql -X -tAc "insert into ledger(id,writer) values (1,\'df\')" '
                                   f'"host={own} user=admin dbname=app sslmode=require connect_timeout=5" 2>&1')[1].strip()[-200:]
    st['write_via_pool_name'] = csh(f'{pw} psql -X -tAc "insert into ledger(id,writer) values (2,\'df\')" '
                                    f'"host={HOST} user=admin dbname=app sslmode=require connect_timeout=5" 2>&1')[1].strip()[-200:]
    st['logs'] = node_logs(n0['id'], f'{int(time.time() - t_fill) + 60}s',
                           ['No space', 'PANIC', 'DISK FULL', 'READ-ONLY', 'read-only', 'reserve', 'HOLD',
                            'app failed', 'terminat'], secs=20)[-20:]
    st['writer_events'] = ev(tag)[-6:]
    st['pool_warnings'] = pool().get('warnings')
    st['node_warnings'] = (slot_node(1) or {}).get('warnings')
    if multi:
        st['replicas'] = psql_local(n0['id'], 'select application_name, state from pg_stat_replication')[1]
    say('while read-only', json.dumps(st, indent=1)[:3000])
    time.sleep(int(hold))
    st['nrestarts_2'] = nexec(n0['id'], 'systemctl show postgres -p NRestarts; systemctl is-active postgres')[1].strip()
    # the grow, with the slot -> machine map sampled every 5 s
    seen = []
    stop = threading.Event()

    def sampler():
        last = None
        while not stop.is_set():
            try:
                m = slot_map()
                if m != last:
                    seen.append((round(time.time() - t_grow, 1), m))
                    say('slots', m)
                    last = m
            except Exception:  # noqa: BLE001
                pass
            stop.wait(5)
    t_grow = time.time()
    r = put_pool({'app_data_gib': int(grow_to)})
    say('app_data_gib ->', grow_to, 'version', r.get('version'))
    th = threading.Thread(target=sampler, daemon=True)
    th.start()
    up = True
    try:
        wait(lambda: writer_state(tag) == 'up', int(cap), 5, 'writes back')
    except TimeoutError as e:
        up = False
        say(e)
    t_up = time.time()
    settle_err = None
    if multi and up:
        try:
            wait(lambda: all_streaming(3) and len([n for n in nodes() if not n.get('baking')]) == 3
                 and all(n['state'] == 'online' for n in nodes()), int(cap), 10, 'roll done, 2 streaming')
        except TimeoutError as e:
            settle_err = str(e)
    t_done = time.time()
    stop.set()
    time.sleep(10)
    wstop(tag)
    n1 = slot_node(1)
    after = nexec(n1['id'], "df -h /var/lib/orc-postgres/primary | tail -1; ls -la /var/lib/orc-postgres/reserve; "
                            "sudo -u postgres psql -X -tAc 'show default_transaction_read_only' -h /var/run/postgresql"
                  )[1].strip() if n1 else None
    first_changed = None
    if seen:
        base = seen[0][1]
        for t, m in seen[1:]:
            ch = [s for s in m if m.get(s) != base.get(s)]
            if ch:
                first_changed = {'t': t, 'slots': ch, 'map': m}
                break
    v = verify(tag)
    sum1 = checksum()
    res = {'scenario': f'disk full on the primary ({"3" if multi else "1"} node)', 'rpo_rows': v['lost_acked'],
           'outages': v['outages'], 'acked': v['acked'], 'rto_s': rto_max(v),
           'fill_to_writer_down_s': round(t_down - t_fill, 1), 'down_to_read_only_s': t_ro and round(t_ro - t_down, 1),
           'while_read_only': st, 'grow_to_writes_s': round(t_up - t_grow, 1), 'grow_to_settled_s': round(t_done - t_grow, 1),
           'recovered': up, 'settle_error': settle_err, 'first_replaced': first_changed, 'slot_timeline': seen,
           'node_before': n0['name'], 'node_after': n1 and n1['name'], 'after': after,
           'dataset_intact': sum0 == sum1, 'method': 'fallocate reserve/pgt-fill.reserve to 64 MB free + bulk INSERT'}
    ro_ok = st['read_only'] == 'on' and 'read-only' in st['write_via_own_name'] and st['read_via_own_name'].isdigit()
    probe_unready = 'probe_exit=0' not in st['readiness']['probe']
    res['read_only_ok'] = ro_ok
    res['probe_unready'] = probe_unready
    res['first_replaced_slot1'] = bool(first_changed and first_changed['slots'] == [1]) if multi else None
    res['pass'] = up and ro_ok and probe_unready and v['lost_acked'] == 0 and sum0 == sum1 \
        and (not multi or (res['first_replaced_slot1'] and not settle_err))
    return record(res)


def heap_load(rows=3_000_000, pad=2000):
    """Fills table data with no WAL: one INSERT into an UNLOGGED table, so the heap meets ENOSPC
    before pg_wal needs a new segment and PostgreSQL does not panic."""
    # The table is created in its own transaction (a failed INSERT in the same one would drop it and
    # give the space back) and without autovacuum (which would truncate the aborted pages).
    mk = "CREATE UNLOGGED TABLE IF NOT EXISTS pgt_fill(id bigint, pad text) WITH (autovacuum_enabled = false)"
    sql = f"INSERT INTO pgt_fill SELECT g, repeat(md5(g::text),{pad // 32}) FROM generate_series(1,{rows}) g"
    code, out = csh(f'systemd-run --unit {unit("heap")} --setenv=PGPASSWORD="$(cat {D}/pw)" '
                    f'--property=StandardOutput=file:{D}/heap.log --property=StandardError=file:{D}/heap.log '
                    f'psql -X "host={HOST} user=admin dbname=app sslmode=require" -c "{mk}" -c "{sql}"')
    assert code == 0, out


PROBE_CMD = ('p=$(' + PROBE_FIND + '); cd $(dirname $p) && ./probe-postgres.sh >/dev/null 2>&1; echo "probe=$?"; '
             'df -Pk /var/lib/orc-postgres/primary | awk \'NR==2{print "fs_kb="$2" free_kb="$4}\'; '
             'echo "nrestarts=$(systemctl show postgres -p NRestarts --value)"; ls /var/lib/orc-postgres/state | tr "\\n" " "')


def walwarm(mb='1500'):
    """Logged filler of MB megabytes, then two checkpoints: pg_wal reaches its steady size and holds
    recycled segments, so later WAL needs no new space (the state of a primary that has run a while)."""
    rows = int(mb) * 1024 * 1024 // 2100
    code, out = csh(f'PGPASSWORD="$(cat {D}/pw)" timeout 40 psql -X -q "host={HOST} user=admin dbname=app sslmode=require" '
                    f'-c "create table if not exists pgt_warm(id bigint, pad text)"', timeout=45)
    csh(f'systemd-run --unit {unit("warm")} --setenv=PGPASSWORD="$(cat {D}/pw)" '
        f'--property=StandardOutput=file:{D}/warm.log --property=StandardError=file:{D}/warm.log '
        f'psql -X "host={HOST} user=admin dbname=app sslmode=require" '
        f'-c "insert into pgt_warm select g, repeat(md5(g::text),62) from generate_series(1,{rows}) g" -c checkpoint -c checkpoint')
    wait(lambda: csh(f'systemctl is-active {unit("warm")} >/dev/null || echo done')[1].strip() == 'done', 1800, 10, 'warm')
    say(csh(f'cat {D}/warm.log; systemctl reset-failed {unit("warm")} 2>/dev/null')[1].strip())
    say(ssh(1, 'du -sh /var/lib/orc-postgres/primary/pgdata/pg_wal; df -h /var/lib/orc-postgres/primary | tail -1')[1].strip())


def fillheap(grow_to='8', leave_mb='700', hold_max='420', cap='1500', pause='0'):
    """Fill the primary's App-data volume with TABLE data under writes (no WAL, no PANIC): the
    server keeps running while new connections fail. Expect the probe unready within seconds of
    free < half the reserve, a node warning app_data_nearly_full ~2 min after free <= min(15 %,
    10 GiB), then a grow (slot 1 first) brings writes back with 0 acked rows lost.
    leave_mb: what fallocate leaves free before the table insert (sets the threshold crossing)."""
    import threading
    n0 = slot_node(1)
    multi = len([n for n in nodes() if not n.get('baking')]) > 1
    own = f"{POOL}-1.{PROJ}.internal"
    sum0 = checksum()
    tag = f'fh-{int(time.time())}'
    samples = []
    stop = threading.Event()
    t0 = time.time()

    def sampler():
        while not stop.is_set():
            row = {'t': round(time.time() - t0, 1)}
            try:
                n = api('GET', f"/api/nodes/{n0['id']}")
                row['warnings'] = n.get('warnings')
                row['state'] = n.get('state')
                code, out = nexec(n0['id'], PROBE_CMD, timeout=15)
                row['node'] = ' '.join(out.split())
            except Exception as e:  # noqa: BLE001
                row['err'] = str(e)[:120]
            samples.append(row)
            print(ts(), json.dumps(row)[:400], flush=True)
            stop.wait(5)
    wstart(tag)
    time.sleep(10)
    th = threading.Thread(target=sampler, daemon=True)
    th.start()
    if pause == '1':
        # the writer's WAL would otherwise need a new segment while the bulk fill holds the volume at 0
        # and PANIC first; paused, its next INSERT meets the full volume as a table extension
        csh(f'systemctl kill -s SIGSTOP {unit("w-" + tag)}')
        say('writer paused')
    code, out = nexec(n0['id'], f"avail=$(df -B1 --output=avail /var/lib/orc-postgres/primary | tail -1); "
                                f"fallocate -l $((avail - {int(leave_mb)}*1024*1024)) {FILL2}; df -h /var/lib/orc-postgres/primary | tail -1")
    t_cross = time.time()
    say('fallocate to', leave_mb, 'MB free', code, out.strip())
    heap_load()
    t_heap = time.time()
    # the bulk INSERT stops with up to tens of MB left (it extends in chunks): fill the rest in
    # 200 KB steps until a step fails, so the server meets ENOSPC on table data, not on WAL
    wait(lambda: csh(f'systemctl is-active {unit("heap")} >/dev/null || echo done')[1].strip() == 'done', 600, 3, 'bulk fill')
    csh(f'systemctl reset-failed {unit("heap")} 2>/dev/null; '
        f'systemd-run --unit {unit("heap2")} --setenv=PGPASSWORD="$(cat {D}/pw)" '
        f'--property=StandardOutput=file:{D}/heap2.log --property=StandardError=file:{D}/heap2.log '
        f'sh -c \'for i in $(seq 1 3000); do psql -X -q "host={HOST} user=admin dbname=app sslmode=require" '
        f'-c "insert into pgt_fill select g, repeat(md5(g::text),62) from generate_series(1,100) g" || exit 0; done\'')
    if pause == '1':
        wait(lambda: csh(f'systemctl is-active {unit("heap2")} >/dev/null || echo done')[1].strip() == 'done', 600, 3, 'step fill')
        say('volume after the fill', ssh(1, 'df -k --output=avail /var/lib/orc-postgres/primary | tail -1')[1].strip(), 'KB')
        csh(f'systemctl kill -s SIGCONT {unit("w-" + tag)}')
        say('writer resumed')
    try:
        wait_down(tag, 900)
    except TimeoutError:
        say('writer never failed')
    t_down = time.time()
    say('writer down', round(t_down - t_heap, 1), 's after the heap load began')
    # the state while full: new connections, reads/writes on existing local socket, endpoint
    time.sleep(10)
    pw = f'PGPASSWORD="$(cat {D}/pw)"'
    st = {'new_conn_slot_name': csh(f'{pw} psql -X -tAc "select count(*) from ledger" '
                                    f'"host={own} user=admin dbname=app sslmode=require connect_timeout=5" 2>&1')[1].strip()[-200:],
          'local_read': nexec(n0['id'], 'sudo -u postgres psql -X -d app -tAc "select count(*) from ledger" '
                                          '-h /var/run/postgresql')[1].strip()[-200:],
          'resolve': csh(f'getent ahostsv4 {HOST} | head -1')[1].strip(),
          'heap_log': csh(f'cat {D}/heap.log')[1].strip()[-300:]}
    say('while full', json.dumps(st))

    def warned():
        return any('app_data' in json.dumps(r.get('warnings') or '') or 'nearly full' in json.dumps(r.get('warnings') or '')
                   for r in samples[-3:])
    try:
        wait(warned, int(hold_max), 5, 'app_data_nearly_full warning')
    except TimeoutError:
        say('no warning within', hold_max, 's')
    t_warn_seen = time.time()
    csh(f'systemctl stop {unit("heap")} {unit("heap2")}; systemctl reset-failed {unit("heap")} {unit("heap2")} 2>/dev/null; true')
    st['writer_events'] = ev(tag)[-4:]
    st['node_logs'] = [l for l in node_logs(n0['id'], f'{int(time.time() - t0) + 30}s',
                                            ['No space', 'PANIC', 'DISK FULL', 'READ-ONLY', 'endpoint is now', 'nearly full',
                                             'could not write init file', 'hook_pre', 'app_data'], secs=25)
                       if 'CREATE TABLE' not in l]
    seen = []

    def slots():
        last = None
        while not stop.is_set():
            try:
                m = slot_map()
                if m != last:
                    seen.append((round(time.time() - t_grow, 1), m))
                    last = m
            except Exception:  # noqa: BLE001
                pass
            stop.wait(5)
    t_grow = time.time()
    r = put_pool({'app_data_gib': int(grow_to)})
    say('app_data_gib ->', grow_to, 'version', r.get('version'))
    th2 = threading.Thread(target=slots, daemon=True)
    th2.start()
    up = True
    try:
        wait(lambda: writer_state(tag) == 'up', int(cap), 5, 'writes back')
    except TimeoutError as e:
        up = False
        say(e)
    t_up = time.time()
    settle_err = None
    if multi and up:
        try:
            wait(lambda: len(seen) and all(':' in v and v.endswith(':online') for v in seen[-1][1].values())
                 and len(seen[-1][1]) == 3 and {v.split(':')[0] for v in seen[-1][1].values()}.isdisjoint(
                     {v.split(':')[0] for v in seen[0][1].values()}) and all_streaming(3), int(cap), 10, 'roll done')
        except TimeoutError as e:
            settle_err = str(e)
    t_done = time.time()
    stop.set()
    time.sleep(10)
    wstop(tag)
    v = verify(tag)
    sum1 = checksum()
    # derived timings, all relative to t0
    def first(pred):
        for r in samples:
            if pred(r):
                return r['t']
        return None
    thr_kb = None
    probe_unready_t = first(lambda r: 'probe=1' in r.get('node', ''))
    below_half_t = first(lambda r: 'free_kb=' in r.get('node', '') and
                         int(r['node'].split('free_kb=')[1].split()[0]) < int(r['node'].split('fs_kb=')[1].split()[0]) // 100)
    warn_t = first(lambda r: 'nearly full' in json.dumps(r.get('warnings') or '') or 'app_data' in json.dumps(r.get('warnings') or ''))
    warn_text = next((r['warnings'] for r in samples if r.get('warnings')), None)
    order = []
    for t, m in seen[1:]:
        for s_, val in m.items():
            if s_ not in order and val.split(':')[0] != dict(seen[0][1]).get(s_, '').split(':')[0]:
                order.append(s_)
    res = {'scenario': f'table-data-first full disk ({"3" if multi else "1"} node)', 'rpo_rows': v['lost_acked'],
           'acked': v['acked'], 'outages': v['outages'], 'rto_s': rto_max(v),
           'cross_15pct_t': round(t_cross - t0, 1), 'heap_load_t': round(t_heap - t0, 1), 'writer_down_t': round(t_down - t0, 1),
           'below_half_reserve_t': below_half_t, 'probe_unready_t': probe_unready_t, 'warning_t': warn_t,
           'warning_after_cross_s': warn_t and round(warn_t - (t_cross - t0), 1), 'warning_text': warn_text,
           'while_full': st, 'grow_t': round(t_grow - t0, 1), 'grow_to_writes_s': round(t_up - t_grow, 1),
           'grow_to_settled_s': round(t_done - t_grow, 1), 'settle_error': settle_err, 'roll_order': order,
           'slot_timeline': seen, 'recovered': up, 'dataset_intact': sum0 == sum1,
           'samples': samples[::2]}
    res['pass'] = bool(up and v['lost_acked'] == 0 and sum0 == sum1 and probe_unready_t is not None and warn_t is not None
                       and (not multi or (order[:1] == [1] and not settle_err)))
    return record(res)


SCENARIOS = {'lag', 's9', 's1', 's2agent', 's2reboot', 's3', 's4', 's5', 's6', 's7', 's15', 's17', 's18', 's19',
             'upgrade', 'downgrade', 's5off', 'check', 's2rep', 'diskfull', 'fillheap', 'walwarm'}


def main():
    a = sys.argv[1:]
    cmd = a[0] if a else 'help'
    if cmd == 'push':
        push()
    elif cmd == 'nodes':
        for n in nodes():
            print(n['id'], n['name'], n.get('pool_slot'), n['state'], n.get('baking'), n.get('ip'),
                  n.get('warnings'))
    elif cmd == 'load':
        load(a[1])
    elif cmd == 'checksum':
        print(checksum())
    elif cmd == 'sh':
        print(*ssh(int(a[1]), ' '.join(a[2:])))
    elif cmd == 'wstart':
        wstart(a[1])
    elif cmd == 'wstop':
        wstop(a[1])
    elif cmd == 'verify':
        print(json.dumps(verify(a[1])))
    elif cmd == 'majors':
        print(json.dumps(majors()))
    elif cmd == 'rp':
        print(latest_rp())
    elif cmd in SCENARIOS:
        globals()[cmd](*a[1:])
    else:
        print(__doc__)


if __name__ == '__main__':
    main()
