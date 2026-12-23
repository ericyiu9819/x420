#!/usr/bin/python3 -I
"""V2 出口调度器。Debian 12 / Ubuntu，单网卡，iproute2 + systemd，无外部下载。"""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
from math import isfinite
from pathlib import Path
from typing import Optional

os.environ["PATH"] = "/usr/sbin:/usr/bin:/sbin:/bin"
CLI = Path("/usr/local/sbin/v2-egress")
DATA = Path("/var/lib/v2-egress")
CONFIG = DATA / "config.json"
UNIT = Path("/etc/systemd/system/v2-egress.service")
ACTIVE = Path("/run/v2-egress-active.json")
REPORT = Path("/run/v2-egress-report.json")
LOCK = Path("/run/v2-egress.lock")
GUARD = DATA / "trial"
ROOT = "7b21:"
LEAF = "7b22:"
MEM = Path("/proc/sys/net/ipv4")
SERVICE = """[Unit]
Description=V2 egress pacing and adaptive bandwidth control
Wants=network-online.target
After=network-online.target

[Service]
Type=notify
NotifyAccess=main
ExecStart=/usr/local/sbin/v2-egress _run
ExecStopPost=/usr/local/sbin/v2-egress _restore
TimeoutStartSec=40
TimeoutStopSec=35
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_NET_ADMIN CAP_DAC_OVERRIDE
ProtectHome=yes
PrivateTmp=yes
UMask=0077
Restart=no

[Install]
WantedBy=multi-user.target
"""

class Stop(Exception):
    pass


def need(ok, why):
    if not ok:
        raise Stop(why)


def run(*args, timeout=7):
    p = subprocess.run(args, timeout=timeout, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       encoding="utf-8", errors="replace", env=dict(os.environ, LC_ALL="C"))
    if p.returncode:
        raise Stop(" ".join(args[:5]) + " — " + (p.stderr.strip() or p.stdout.strip() or str(p.returncode)))
    return p.stdout.strip()


def query(*args):
    data = json.loads(run(*args))
    need(isinstance(data, list) and all(isinstance(x, dict) for x in data), "iproute2 JSON 无效")
    return data


def write(path, value, mode=0o600):
    if not isinstance(value,bytes):
        value = (json.dumps(value,sort_keys=True,ensure_ascii=False)+"\n").encode()
    fd,tmp = tempfile.mkstemp(prefix='.v2-',dir=path.parent)
    try:
        with os.fdopen(fd,'wb') as f:
            f.write(value)
            os.fchmod(f.fileno(), mode)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp,path)
    finally:
        Path(tmp).unlink(missing_ok=True)


def read(path):
    need(path.is_file() and not path.is_symlink(), "所需文件缺失或不是普通文件 "+str(path))
    return json.loads(path.read_text())


def getdev():
    route = sum((query("ip","-j",af,"route","show","default") for af in ("-4","-6")),[])
    devs = {r.get('dev') for r in route}
    need(len(devs)==1 and None not in devs and not any(r.get("nexthops") for r in route),
         "未找到唯一默认出口，请用 --dev 指定实际网卡。")
    return devs.pop()


def ident(dev):
    need(re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}',dev) and dev!='lo', '网卡名无效')
    links=query('ip','-j','link','show','dev',dev)
    need(len(links)==1 and links[0].get('ifname')==dev and links[0].get("link_type")=="ether",
         "找不到以太网网卡")
    link=links[0]
    return (link['address'],link['mtu'])


def addresses(dev):
    return [i['local'] for row in query("ip","-j","address","show","dev",dev)
            for i in row["addr_info"] if i.get("scope")=="global" and i.get("local")]


def tree(dev):
    rows=query('tc','-j','qdisc','show','dev',dev)
    need(all(x['kind'] not in ('ingress','clsact') for x in rows),
         '已存在入口或 clsact 程序，无法确认安全性，未接管。')
    return sorted(rows,key=lambda q:not q.get('root',False))


def filters_empty(dev, child=False):
    for spec in ([('root',),('parent',LEAF)] if child else [('root',)]):
        need(not query('tc','-j','filter','show','dev',dev,*spec), '已有 tc 过滤器，拒绝覆盖。')


def read_mem(key):
    values=[int(x) for x in (MEM/key).read_text().split()]
    need(len(values)==3, "无法读取 TCP 自动缓冲参数")
    return values


def store_mem(key,values):
    (MEM/key).write_text(" ".join(map(str,values))+"\n")
    need(read_mem(key)==values, '内核未接受 '+key)


def shape_args(rate):
    return ['tbf','rate',str(rate)+'mbit','burst','131072','limit','1048576']


def root_cmd(dev,op,rate):
    run('tc','qdisc',op,'dev',dev,'root','handle',ROOT,*shape_args(rate))


def plain(rows):
    return [{k:q.get(k) for k in ('kind','handle','root','parent','options')} for q in rows]


def replica(mtu):
    # 独立网络命名空间中建立默认 fq，并实际验证 TBF + fq 的添加、改速、还原。
    code="""
set -eu
ip link add egtest type dummy
ip link set dev egtest mtu "$1" up
tc qdisc add dev egtest root handle 8001: fq
tc -j qdisc show dev egtest
tc qdisc replace dev egtest root handle 7b21: tbf rate 990mbit burst 131072 limit 1048576
tc qdisc replace dev egtest parent 7b21:1 handle 7b22: fq limit 2048 flow_limit 96
tc qdisc change dev egtest root handle 7b21: tbf rate 550mbit burst 131072 limit 1048576
tc -j qdisc show dev egtest
tc qdisc replace dev egtest root handle 8001: fq
tc -j qdisc show dev egtest
"""
    raw=run('unshare','--net','--','/bin/sh','-ec',code,'egtest',str(mtu))
    d=json.JSONDecoder()
    result=[]
    for _ in range(3):
        row,end=d.raw_decode(raw)
        result.append(row)
        raw=raw[end:].strip()
    a,b,c=result
    need(a==c and len(a)==1 and len(b)==2 and b[0]['options']['rate']==550*125000 and
         b[1]['kind']=='fq' and b[1]['handle']==LEAF and b[1].get('parent')==ROOT+'1',
         "隔离队列自检失败")
    return a[0]['options']


def validate_before(rows,default_opts):
    need(len(rows)==1 and rows[0].get('root') is True, "仅支持独立单根队列，不改写多队列或自定义树。")
    q=rows[0]
    h=q.get('handle','')
    need(h not in (ROOT,LEAF) and re.fullmatch('[0-9a-f]{1,4}:',h), "句柄异常或冲突")
    if h=='0:':
        need(q.get('kind') in ('fq','fq_codel','pfifo_fast') and
             q['kind']==Path("/proc/sys/net/core/default_qdisc").read_text().strip(),
             "只允许可识别的内核默认队列。")
    else:
        need(q.get('kind')=='fq' and q.get('options')==default_opts,
             "当前队列带有自定义参数，不能完整回退，拒绝覆盖。")


def begin(dev,capacity=1000):
    need(50<=capacity<=2000,'当前版本适用 50–2000 Mbps 出口。')
    mac,mtu=ident(dev)
    need(576<=mtu<=9000,'MTU 不在支持范围。')
    before=tree(dev)
    default_opts=replica(mtu)
    validate_before(before,default_opts)
    filters_empty(dev)
    test_sampler(addresses(dev))
    initial={k:read_mem(k) for k in ('tcp_wmem','tcp_rmem')}
    target={}
    # 保留现有初始值和最小值。仅在需要时增加上限，不预留内存。
    avail=int(next(x.split()[1] for x in Path('/proc/meminfo').read_text().splitlines()
                   if x.startswith('MemAvailable:')))
    for k,mult in [('tcp_wmem',1.7),('tcp_rmem',3.)]:
        v=initial[k].copy()
        if avail>=512*1024:
            v[2]=max(v[2],min(16*1024*1024,round(capacity*30*125*mult)))
        target[k]=v
    return dict(dev=dev,mac=mac,mtu=mtu,capacity=capacity,ceiling=int(capacity*.99),
                floor=max(25,capacity//2),before=before,mem=initial,target=target,
                default_opts=default_opts)


def identity_ok(s):
    need(ident(s['dev'])==(s['mac'],s['mtu']), '网卡身份或 MTU 已更改，停止操作。')


def check_tree(rows, expected, partial=False):
    need(len(rows) in ((1,2) if partial else (2,)), '队列结构已经改变')
    root=rows[0]
    op=root.get('options',{})
    need(root.get('root') and root.get('handle')==ROOT and root['kind']=='tbf' and
         op.get('rate') in [x*125000 for x in expected] and 128000<=op.get('burst',0)<=132000,
         '出口队列归属或参数已改变，不执行覆盖。')
    if len(rows)>1:
        q=rows[1]
        need(q['kind']=='fq' and q.get('handle')==LEAF and q.get('parent')==ROOT+'1' and
             q['options'].get('limit')==2048 and q['options'].get('flow_limit')==96,
             '内层 fq 不匹配，停止操作。')
    return root['options']['rate']//125000


def verify(s):
    identity_ok(s)
    rows=tree(s['dev'])
    rate=check_tree(rows,[s['rate']])
    need(plain(rows)==s['signature'],'发现其他工具改写，停止管理。')
    return rate


def changed_rate_matches(rows,signature):
    # tc 的 burst 用内核时钟取整，lat 由限额、速率、实际 burst 换算。
    if len(rows)!=2 or plain(rows)[1]!=signature[1]:
        return False
    a,b=plain(rows)[0],signature[0].copy()
    opt,previous=a.pop('options').copy(),b.pop('options').copy()
    if a!=b or set(opt)!=set(previous):
        return False
    rate=opt.get('rate',0)
    burst=opt.get('burst',0)
    if not rate or not 131072-rate/1e6-2<=burst<=131073:
        return False
    if 'lat' in opt and abs(opt['lat']-(1048576-burst)*1e6/rate)>2:
        return False
    return all(opt[k]==previous[k] for k in opt if k not in ('rate','burst','lat'))


def arm(cfg):
    need(not ACTIVE.exists(),'有上一次的运行状态。请先执行恢复检查。')
    dev=cfg['dev']
    identity_ok(cfg)
    need(plain(tree(dev))==plain(cfg['before']),'队列在检查后已发生变化。')
    filters_empty(dev)
    need(all(read_mem(k)==v for k,v in cfg['mem'].items()),'TCP 参数在检查后发生变化。')
    state=dict(cfg,rate=cfg['ceiling'],phase='starting')
    write(ACTIVE,state)
    try:
        # 原有非零句柄只允许与隔离副本逐项相同的单个 fq。
        root_cmd(dev,'add' if cfg['before'][0]['handle']=='0:' else 'replace',state['rate'])
        run('tc','qdisc','replace','dev',dev,'parent',ROOT+'1','handle',LEAF,
            'fq','limit','2048','flow_limit','96')
        rows=tree(dev)
        check_tree(rows,[state['rate']])
        state.update(signature=plain(rows),phase='live')
        write(ACTIVE,state)
        for k,v in state['target'].items():
            if state['mem'][k]!=v:
                store_mem(k,v)
        return state
    except BaseException:
        undo(state)
        raise


def undo(s):
    dev=s['dev']
    try:
        identity_ok(s)
        now=tree(dev)
        if plain(now)!=plain(s['before']):
            pending=s.get('next_rate')
            actual=check_tree(now,[s['rate']]+([pending] if pending else []),s['phase']=='starting')
            if s['phase']=='live':
                match=plain(now)==s['signature'] if actual==s['rate'] else changed_rate_matches(now,s['signature'])
                need(match,'外部配置有变化，保留现场。')
            filters_empty(dev,len(now)>1)
            old=s['before'][0]['handle']
            if old=='0:':
                validate_before(s['before'],s['default_opts'])
                run('tc','qdisc','del','dev',dev,'root','handle',ROOT)
            else:
                run('tc','qdisc','replace','dev',dev,'root','handle',old,'fq')
            need(plain(tree(dev))==plain(s['before']),'队列已解除，但内核恢复结果与原值不同。')
    finally:
        for k,v in s['mem'].items():
            if s['target'][k]!=v and read_mem(k)==s['target'][k]:
                store_mem(k,v)
    ACTIVE.unlink(missing_ok=True)
    REPORT.unlink(missing_ok=True)


def retune(state,rate):
    new=max(state['floor'], min(state['ceiling'], round(rate)))
    if new==state['rate']:
        return
    verify(state)
    state['next_rate']=new
    write(ACTIVE,state)
    root_cmd(state['dev'],'change',new)
    rows=tree(state['dev'])
    check_tree(rows,[new])
    need(changed_rate_matches(rows,state['signature']), '调速后队列发生意外变化。')
    state.update(rate=new, signature=plain(rows))
    state.pop('next_rate',None)
    write(ACTIVE,state)


"""Linux 6.1 只读采样。仅在内存中保留本机出口地址和 cookie 对应的计数器。"""
import ipaddress
import socket
import struct
import time


class TcpSampler:
    """同一实例顺序调用。None 表示本窗不可用；速率由调用者用实际时间差计算。"""

    _header = struct.Struct("=IHHII")
    _max_rows = 8192
    _timeout = 0.12

    def __init__(self, local_ips):
        if isinstance(local_ips, str):
            local_ips = [local_ips]
        self._ips = {self._ip(x) for x in local_ips}
        self._prev = {}

    @staticmethod
    def _ip(raw):
        ip = ipaddress.ip_address(raw)
        return getattr(ip, "ipv4_mapped", None) or ip

    @classmethod
    def _dump(cls, proto, request, response, body, deadline):
        # 每次新建独占的 Netlink 套接字，只请求内核快照，不订阅事件。
        msg = cls._header.pack(16 + len(body), request, 0x301, 1, 0) + body
        with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, proto) as s:
            s.settimeout(max(0, deadline - time.monotonic()))
            s.sendto(msg, (0, 0))
            count = 0
            while True:
                left = deadline - time.monotonic()
                if left <= 0:
                    raise TimeoutError
                s.settimeout(left)
                buf, _, flags, addr = s.recvmsg(131072)
                if not buf or flags & socket.MSG_TRUNC or addr[0] != 0:
                    raise ValueError
                pos = 0
                while pos < len(buf):
                    n, typ, flags, seq, _ = cls._header.unpack_from(buf, pos)
                    if n < 16 or pos + n > len(buf) or seq != 1 or flags & 0x10:
                        raise ValueError  # NLM_F_DUMP_INTR：快照不完整
                    data = memoryview(buf)[pos + 16:pos + n]
                    pos += (n + 3) & ~3
                    if typ == 3:  # NLMSG_DONE
                        if data and struct.unpack_from("=i", data)[0]:
                            raise ValueError
                        return
                    count += 1
                    if typ != response or count > cls._max_rows:
                        raise ValueError
                    yield data

    @staticmethod
    def _attrs(data, pos):
        while pos < len(data):
            n, typ = struct.unpack_from("=HH", data, pos)
            if n < 4 or pos + n > len(data):
                raise ValueError
            yield typ & 0x3fff, data[pos + 4:pos + n]
            pos += (n + 3) & ~3

    def _snapshot(self):
        deadline = time.monotonic() + self._timeout
        owned = set()
        # RTM_GETADDR：排除所有本地目的地址，包括其他网卡；点对点优先本端。
        for row in self._dump(0, 22, 20, bytes(8), deadline):
            if row[0] in (2, 10):
                fields = dict(self._attrs(row, 8))
                raw = fields.get(2, fields.get(1))
                if raw is not None:
                    owned.add(self._ip(bytes(raw)))
        eligible = {ip for ip in self._ips & owned
                    if not (ip.is_loopback or ip.is_unspecified or ip.is_link_local)}
        if not eligible:
            return {}
        out = {}
        # SOCK_DIAG_BY_FAMILY，协议 TCP，扩展 INET_DIAG_INFO，状态 ESTABLISHED。
        for family, width in ((2, 4), (10, 16)):
            req = struct.pack("=BBBBI48x", family, 6, 2, 0, 1 << 1)
            for row in self._dump(4, 20, 20, req, deadline):
                if len(row) < 72 or row[0] != family:
                    raise ValueError
                if row[1] != 1 or self._ip(bytes(row[8:8 + width])) not in eligible:
                    continue
                dst = self._ip(bytes(row[24:24 + width]))
                if dst in owned or dst.is_loopback or dst.is_link_local or dst.is_unspecified:
                    continue
                cookie = struct.unpack_from("=Q", row, 44)[0]
                if cookie in (0, 0xffffffffffffffff) or cookie in out:
                    raise ValueError
                info = next((v for t, v in self._attrs(row, 72) if t == 2), None)
                if info is None or len(info) < 216:
                    raise ValueError
                # Linux UAPI tcp_info，时间为微秒，载荷计数器为 64 位。
                rtt = struct.unpack_from("=I", info, 68)[0]
                acked = struct.unpack_from("=Q", info, 120)[0]
                notsent, base = struct.unpack_from("=II", info, 144)
                sent, retx = struct.unpack_from("=QQ", info, 200)
                out[cookie] = (acked, sent, retx, rtt, base, notsent)
        if time.monotonic() > deadline:
            raise TimeoutError
        return out

    def sample(self):
        try:
            rows = self._snapshot()
        except (OSError, ValueError, struct.error, IndexError, AttributeError):
            self._prev = {}  # 不得把跨越缺测窗口的增量算成单窗速率
            return None
        old, self._prev = self._prev, {k: v[:3] for k, v in rows.items()}
        acked = sent = retrans = excess = baseline = pending = flows = 0
        for key, (a, s, r, rtt, base, n) in rows.items():
            pending += n
            if key not in old:
                continue  # 新连接只建立基线，已关闭的连接不再估算
            a0, s0, r0 = old[key]
            da, ds, dr = a - a0, s - s0, r - r0
            if da < 0 or not 0 <= dr <= ds:
                return None
            if da and (not rtt or base in (0, 0xffffffff)):
                return None
            acked += da
            sent += ds
            retrans += dr
            flows += int(bool(da or ds))
            excess += da * max(0, rtt - base)
            baseline += da * base
        if not acked:
            return None
        return dict(acked=acked, sent=sent, retrans=retrans, flows=flows,
                    queue_ms=excess / acked / 1000, base_ms=baseline / acked / 1000,
                    notsent=pending)


def _check(x, low=0.0, high=float("inf")):
    if not isfinite(x) or not low <= x <= high:
        raise ValueError(f"参数超出范围 [{low}, {high}]，实际为 {x}")


def retrans_fraction(sent_bytes: int, retrans_bytes: int) -> Optional[float]:
    """同方向、同时间窗的 TCP 载荷增量。sent_bytes 已包含重传部分。"""
    _check(sent_bytes)
    _check(retrans_bytes, 0, sent_bytes)
    return retrans_bytes / sent_bytes if sent_bytes >= 256 * 1024 else None


class RateController:
    """每个出口方向各一份。支持 30–250 ms 的真实交付窗口，单位 Mbps 和 ms。

    initial_mbps 是可持续的净荷速率先验，max_mbps 是不可超出的硬上限。
    探测分两步，先用短时小幅增量验证容量，再向已知稳定速率恢复。
    """
    def __init__(self, initial_mbps, max_mbps, min_mbps):
        _check(min_mbps, 1e-6)
        _check(max_mbps, min_mbps)
        _check(initial_mbps, min_mbps, max_mbps)
        self.low, self.high = min_mbps, max_mbps
        self.rate_mbps = self.reference = initial_mbps
        self._probe = None
        self._held = self._healthy = self._bad = 0.0
        self._age = 0.0
        self._drain_to = None
        self._drain_left = 0.
        self._recovery = False
        self._reset_interval()

    def _reset_interval(self):
        self._period = self._amount = self._area = 0.0
        self._loss = False

    def _set(self, rate, hold=0.0, probe=False):
        prev = self.rate_mbps
        self.rate_mbps = min(self.high, max(self.low, rate))
        self._probe = prev if probe and self.rate_mbps > prev else None
        self._held = hold
        self._healthy = self._bad = 0.0
        self._reset_interval()
        return self.rate_mbps

    def update(self, *, queue_ms: Optional[float], busy: bool,
               retrans: Optional[float] = None, delivered_mbps: Optional[float] = None,
               window_s: float = 0.2, base_rtt_ms: float = 30.0):
        """传入同一个已完成窗口的排队、是否有持续需求、重传占比及新交付速率。
        当采样失效或缺失时撤销未验证的探测。长间隔应在调用方丢弃并重建基线。
        """
        _check(window_s, 1e-6)
        _check(base_rtt_ms)
        if type(busy) is not bool:
            raise ValueError("busy 必须为布尔值")
        if retrans is not None:
            _check(retrans, 0, 1)
        for value in (queue_ms, delivered_mbps):
            if value is not None:
                _check(value)
        rate = self.rate_mbps
        if not busy or queue_ms is None or delivered_mbps is None or window_s > 3:
            self._age = 0.
            reset_rate = self._drain_to or self._probe or rate
            self._drain_to = None
            return self._set(reset_rate)
        q, g = queue_ms, delivered_mbps
        loss = retrans is not None and retrans >= .01
        self._age += window_s
        period = max(.135, 4 * base_rtt_ms / 1000)
        # 第一个 RTT 尚未产生完整交付，不用握手或初期的短样本降速。
        if self._age < max(.35, period) and not loss:
            return rate
        # 临时让出部分带宽使积压迅速排空，然后回到估算的可持续速率。
        if self._drain_to is not None:
            self._drain_left -= window_s
            if self._drain_left <= 0 or (q < 1.5 and g > .75*rate):
                back = self._drain_to
                self._drain_to = None
                return self._set(back, period/2)
            return rate
        self._held = max(0., self._held-window_s)
        probing = self._probe is not None
        large_drop = q >= 5 and .15 * rate < g < .84 * rate
        over_probe = probing and q >= 3 and .35 * rate < g < .956 * rate
        if not self._held and (large_drop or over_probe or (q >= 6 and loss and g < .97*rate)):
            self._recovery = True
            target = min(self._probe or rate, .975 * g)
            self._drain_to = max(.50*rate, target)
            self._drain_left = min(.22, max(.065, q/230 + base_rtt_ms/1000))
            return self._set(.80 * self._drain_to)
        self._period += window_s
        self._amount += g * window_s
        self._area += q * window_s
        self._loss |= loss
        if self._period < period:
            return rate
        duration = self._period
        g, q, loss = self._amount / duration, self._area / duration, self._loss
        self._reset_interval()
        if self._held > 0:
            return rate
        # 高交付、低排队时，允许短测后快速回到先前证实过的容量。
        ok = q < 1.8 and not loss and g >= .97 * rate
        if self._probe is not None:
            if not ok:
                restore = self._probe
                if q > 3 and g < rate:
                    restore = min(restore, .97 * g)
                return self._set(max(.50 * rate, restore), period)
            self._probe = None
            if rate < self.reference * .999:
                return self._set(min(self.reference, rate * 1.15), probe=True)
            self.reference = max(self.reference, min(g, rate))
            self._recovery = False
            return self._set(rate, period)
        pressure = (q >= 5 and g <= 1.005 * rate) or q > 12 or (q >= 4 and loss)
        self._bad = self._bad + duration if pressure else 0
        if self._bad >= period * 1.5 and g <= rate * 1.005:
            self._recovery = True
            self._drain_to = max(.50*rate, min(g * .99, rate * .985))
            self._drain_left = min(.20, max(.06, q/150 + base_rtt_ms/1000))
            return self._set(.86 * self._drain_to)
        self._healthy = self._healthy + duration if ok else 0
        if self._recovery and rate < self.reference * .999:
            if self._healthy >= max(.38, period * 2):
                return self._set(min(self.reference, rate * 1.045), probe=True)
        elif self._healthy >= max(6., 6 * period) and rate < .94 * self.high:
            return self._set(rate * 1.015, probe=True)
        return rate



def test_sampler(ips):
    need(ips,'未找到出口地址')
    for _ in range(3):
        try:
            TcpSampler(ips)._snapshot()
            return
        except (OSError,ValueError,struct.error,IndexError,AttributeError):
            time.sleep(.08)
    raise Stop('无法读取完整的 TCP 与地址快照，已取消启动。')


class Policy:
    """按总出口的实际发送口径估算。只有覆盖充分的重负载 TCP 窗口参与反馈。"""
    def __init__(self,cfg):
        self.top=cfg['ceiling']
        self.floor=cfg['floor']
        self.valid=0
        self.reset()

    def reset(self):
        self.ctrl=RateController(self.top,self.top,self.floor)
        self.recent=0.
        self.unknown=0.
        self.missing=0

    def offer(self,dt,tx,stats):
        if not 0 < dt <= 1.2 or tx < 0:
            self.reset()
            return self.top,'reset'
        mbps=8*tx/dt/1e6
        current=self.ctrl.rate_mbps
        self.recent=max(0.,self.recent-dt)
        if mbps>=current*.85:
            self.recent=1.0
        coverage=stats['sent']/tx if stats and tx else 0
        good=bool(stats and .88<=coverage<=1.10 and stats['sent']>=262144
                  and 0 < stats['base_ms'] < 500 and stats['acked']<=2.0*stats['sent'])
        busy=bool(good and (self.recent>0 or (stats['notsent']>=131072 and mbps>=current*.50)))
        if not busy:
            self.unknown+=dt
            self.missing=self.missing+1 if mbps>=current*.28 else 0
            if self.unknown>=2. or self.missing>=3 or (tx and stats and coverage<.65):
                self.reset()
                return self.top,'baseline'
            return current,'idle' if mbps<current*.15 else 'insufficient-feedback'
        self.valid+=1
        self.unknown=0.
        self.missing=0
        # 按 TCP 载荷 / 出口发送量折算协议头；不可把 UDP 流量当作已确认的数据。
        g=stats['acked']*8/dt/1e6 / min(1.,max(.93,coverage))
        frac=retrans_fraction(stats['sent'],stats['retrans'])
        # 高交付、极低重传时，避免把本机整形带来的温和 RTT 增量当作外部拥塞。
        if (current>=.999*self.top and mbps>=.965*current and g>=.985*current
                and frac is not None and frac<.005 and stats['queue_ms']<18):
            self.ctrl=RateController(self.top,self.top,self.floor)
            return self.top,'at-capacity'
        rate=self.ctrl.update(queue_ms=stats['queue_ms'],busy=True,
                              delivered_mbps=g,retrans=frac,window_s=dt,
                              base_rtt_ms=stats['base_ms'])
        return rate,'tcp-feedback'


def notify_ready():
    address=os.environ.get('NOTIFY_SOCKET')
    if address:
        if address.startswith('@'):
            address='\0'+address[1:]
        with socket.socket(socket.AF_UNIX,socket.SOCK_DGRAM) as n:
            n.connect(address)
            n.send(b'READY=1\nSTATUS=V2 egress active')


def tick_loop(cfg,state,stop_at=None):
    dev=cfg['dev']
    policy=Policy(cfg)
    timer=time.monotonic
    txfile=Path('/sys/class/net')/dev/'statistics'/'tx_bytes'
    # 不能用 /sys 的宿主机视图读取隔离命名空间内的计数。
    if stop_at is not None:
        def count():
            for line in Path('/proc/net/dev').read_text().splitlines():
                parts=line.split(':')
                if len(parts)==2 and parts[0].strip()==dev:
                    return int(parts[1].split()[8])
            raise Stop('测试网卡消失')
    else:
        def count():
            return int(txfile.read_text())
    ips=addresses(dev)
    sampler=TcpSampler(ips)
    sampler.sample()
    tx0=count()
    t0=timer()
    check_at=t0+10
    publish=t0+2
    samples=changes=0
    last_change=t0
    fast_until=t0+1
    mode='baseline'
    mbps=0
    def publish_state():
        write(REPORT,dict(dev=dev,rate_mbps=state['rate'],mode=mode,valid=policy.valid,
                          samples=samples,changes=changes,last_tx_mbps=round(mbps,2),
                          updated=int(time.time()),controller='V2'))
    publish_state()
    notify_ready()
    while stop_at is None or timer()<stop_at:
        time.sleep(.065 if timer()<fast_until else .4)
        tx=count()
        now=timer()
        dt=now-t0
        delta=tx-tx0
        mbps=8*delta/max(.0001,dt)/1e6
        tx0,t0=tx,now
        if mbps>state['rate']*.28:
            fast_until=now+2
        metrics=sampler.sample() if now<fast_until else None
        if now>=fast_until:
            sampler._prev.clear()
        samples+=1
        target,mode=policy.offer(dt,delta,metrics)
        if ((abs(target-state['rate'])>=max(1,state['rate']*.008)
             or (target==policy.top and state['rate']!=policy.top))
                and now-last_change>=.10):
            retune(state,target)
            changes+=1
            last_change=now
            publish=now
        if now>=check_at:
            verify(state)
            filters_empty(dev,True)
            current=addresses(dev)
            if current!=ips:
                ips=current
                sampler=TcpSampler(ips)
                policy.reset()
            check_at=now+12
        if now>=publish:
            publish_state()
            publish=now+3
    publish_state()


def serve():
    cfg=read(CONFIG)
    identity_ok(cfg)
    test_sampler(addresses(cfg['dev']))
    rows=tree(cfg['dev'])
    validate_before(rows,cfg['default_opts'])
    filters_empty(cfg['dev'])
    need(plain(rows)==plain(cfg['before']) or rows[0]['handle']=='0:',
         '上次保存后队列出现变更，未接管')
    cfg['before']=rows
    for k in cfg['mem']:
        old=read_mem(k)
        cfg['mem'][k]=old
        cfg['target'][k]=old[:2]+[max(old[2],cfg['target'][k][2])]
    state=arm(cfg)
    tick_loop(cfg,state)


def ctl(*args):
    return run('systemctl',*args,timeout=55)


def service_files():
    cfg=read(CONFIG)
    need(UNIT.is_file() and not UNIT.is_symlink() and UNIT.read_text()==SERVICE,
         '服务文件被修改，停止自动管理。')
    need(CLI.is_file() and not CLI.is_symlink() and
         hashlib.sha256(CLI.read_bytes()).hexdigest()==cfg['digest'],
         '管理脚本被修改，停止自动管理。')
    return cfg


def health():
    cfg=service_files()
    need(ctl('is-active',UNIT.name)=='active','服务未运行。')
    state=read(ACTIVE)
    verify(state)
    test_sampler(addresses(cfg['dev']))
    report=read(REPORT)
    need(0<=time.time()-report['updated']<15,'采样器未及时更新。')
    need(all(read_mem(k)==v for k,v in state['target'].items()),'缓冲参数与本次设置不同。')
    return cfg,report


def status():
    cfg,report=health()
    print(json.dumps(report,ensure_ascii=False))
    print('出口总上限 %d Mbps，下限 %d Mbps，当前为 %s。' %
          (cfg['ceiling'],cfg['floor'],'临时验证' if GUARD.exists() else '已确认'))
    print(run('tc','-s','qdisc','show','dev',cfg['dev']))


def stop_service():
    ctl("disable","--now",UNIT.name)
    if ACTIVE.exists():
        undo(read(ACTIVE))
    need(not ACTIVE.exists(),'未完成回退，请保留文件。')


def timer_name(key):
    need(bool(re.fullmatch('[0-9a-f]{16}',key)),'guard id')
    return 'v2-egress-guard-'+key


def cancel_guard():
    if GUARD.exists():
        key=read(GUARD)['key']
        GUARD.unlink()
        with contextlib.suppress(Stop):
            ctl('stop',timer_name(key)+'.timer')


def commit():
    need(GUARD.is_file(),'没有待确认的试装。')
    cfg,report=health()
    need(report['samples']>=3,'采样器尚未完成启动。')
    ctl('enable',UNIT.name)
    need(ctl('is-enabled',UNIT.name)=='enabled','开机启动检查失败')
    health()
    cancel_guard()
    print('已启用持久服务。查看 sudo v2-egress status，回退 sudo v2-egress uninstall。')


def erase():
    for p in (UNIT,CLI,CONFIG,GUARD):
        p.unlink(missing_ok=True)
    with contextlib.suppress(OSError):
        DATA.rmdir()
    ctl('daemon-reload')


def uninstall():
    if not CONFIG.exists() and not CLI.exists() and not UNIT.exists():
        print('未安装。')
        return
    service_files()
    stop_service()
    cancel_guard()
    erase()
    print('已解除 V2 调度并恢复启动前队列，移除管理程序和开机服务。')


def guard(key):
    if GUARD.exists() and read(GUARD)['key']==key:
        stop_service()
        GUARD.unlink(missing_ok=True)
        print('试装超时，已停用并恢复配置。可运行 uninstall 移除文件。')


def check(a):
    need(Path('/run/systemd/system').is_dir(),'需要运行中的 systemd')
    cfg=begin(a.dev or getdev(),a.capacity)
    print('出口 %s，原队列 %s %s，计划总上限 %d Mbps。' %
          (cfg['dev'],cfg['before'][0]['kind'],cfg['before'][0]['handle'],cfg['ceiling']))
    print('自动缓冲调整目标',cfg['target'])
    return cfg


def install(a):
    if CONFIG.exists():
        cfg=service_files()
        need((not a.dev or a.dev==cfg['dev']) and a.capacity==cfg['capacity'],
             '已有不同的安装参数，请先卸载。')
        status()
        return
    for p in (ACTIVE,REPORT,UNIT,CLI,DATA):
        need(not p.exists() and not p.is_symlink(),'不覆盖已有文件 '+str(p))
    need(not any(line.strip() and line.split()[0]==UNIT.name for line in
                 ctl('list-unit-files','--no-pager','--no-legend','--type=service').splitlines()),
         'systemd 已有同名服务。')
    cfg=check(a)
    content=Path(__file__).read_bytes()
    cfg['digest']=hashlib.sha256(content).hexdigest()
    key=secrets.token_hex(8)
    CLI.parent.mkdir(parents=True,exist_ok=True)
    DATA.mkdir(mode=0o700)
    try:
        write(CLI,content,0o755)
        write(CONFIG,cfg)
        write(UNIT,SERVICE.encode(),0o644)
        ctl('daemon-reload')
        write(GUARD,{'key':key})
        run('systemd-run','--quiet','--unit='+timer_name(key),'--on-active=300s',
            '--timer-property=AccuracySec=1s',str(CLI),'_guard',key,timeout=20)
        need(ctl('is-active',timer_name(key)+'.timer')=='active','回退保护未启动')
        ctl('start',UNIT.name)
        time.sleep(2.5)
        health()
        if a.trial:
            print('试装生效。5 分钟内运行 sudo v2-egress commit 保留，超时自动恢复。')
        else:
            commit()
    except BaseException:
        if UNIT.is_file():
            stop_service()
        cancel_guard()
        erase()
        raise


def main():
    parser=argparse.ArgumentParser(description='V2 出口调度。以 root 身份安装或管理。')
    sub=parser.add_subparsers(dest='command',required=True)
    for cmd in ('install','check'):
        p=sub.add_parser(cmd)
        p.add_argument('--dev',help='默认自动识别唯一出口')
        p.add_argument('--capacity',type=int,default=1000,help='实测出口带宽 Mbps，默认 1000')
        if cmd=='install':
            p.add_argument('--trial',action='store_true',help='等待人工确认，否则 5 分钟后停用')
    for cmd in ('status','commit','uninstall','rollback','_run','_restore'):
        sub.add_parser(cmd)
    sub.add_parser('_guard').add_argument('key')
    a=parser.parse_args()
    need(sys.platform=='linux' and os.geteuid()==0,'请在 Linux VPS 上使用 root 权限运行。')
    os.umask(0o077)
    if a.command=='_run':
        need('NOTIFY_SOCKET' in os.environ,'请通过 systemd 启动。')
        return serve()
    if a.command=='_restore':
        if ACTIVE.exists():
            undo(read(ACTIVE))
        return
    if a.command=='status':
        return status()
    if a.command=='check':
        return check(a)
    with LOCK.open('a') as f:
        fcntl.flock(f,fcntl.LOCK_EX)
        if a.command=='install':
            install(a)
        elif a.command=='_guard':
            guard(a.key)
        elif a.command=='commit':
            commit()
        else:
            uninstall()


if __name__=='__main__':
    try:
        main()
    except (Stop,ValueError,KeyError,OSError,subprocess.TimeoutExpired) as exc:
        sys.exit('操作未完成：'+str(exc))
