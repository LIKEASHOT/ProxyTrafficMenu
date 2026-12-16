"""Read-only IPv4 route probes for ProxyTrafficMenu. No persistent identifiers."""
import concurrent.futures
import http.client
import ipaddress
import json
import os
import re
import secrets
import socket
import ssl
import struct
import subprocess
import sys
from pathlib import Path

COOKIE = b'\x21\x12\xa4\x42'
SERVERS = [('小米', 'stun.miwifi.com', 3478), ('哔哩哔哩', 'stun.chat.bilibili.com', 3478),
           ('Google', 'stun.l.google.com', 19302), ('Cloudflare', 'stun.cloudflare.com', 3478)]
CONF = Path.home()/'Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/clash-verge.yaml'

def run(*args, timeout=8):
    r = subprocess.run(args, capture_output=True, text=True, timeout=timeout, check=True)
    return r.stdout.strip()

def public(value):
    try:
        addr = ipaddress.ip_address(value)
        return str(addr) if addr.is_global and not addr.is_multicast else None
    except ValueError:
        return None

def decode_reply(data, tx):
    if len(data)<20 or data[:2]!=b'\x01\x01' or data[4:20]!=COOKIE+tx:
        return None
    size = int.from_bytes(data[2:4], 'big')
    if size%4 or len(data)!=20+size:
        return None
    offset = 20
    mapped = None
    while offset<len(data):
        kind,n = struct.unpack_from('!HH',data,offset)
        offset += 4
        if offset+n>len(data): return None
        if kind in (1,32) and n==8 and data[offset:offset+2]==b'\x00\x01':
            raw = data[offset+4:offset+8]
            if kind==32: raw=bytes(x^y for x,y in zip(raw,COOKIE))
            addr=public(socket.inet_ntoa(raw))
            if kind==32 and addr:return addr
            mapped=addr
        offset+=(n+3)&~3
    return mapped

def stun(host,port):
    tx=secrets.token_bytes(12)
    request=b'\x00\x01\x00\x00'+COOKIE+tx
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
        sock.settimeout(2)
        sock.connect((host,port))
        for attempt in range(2):
            sock.send(request)
            try:
                return decode_reply(sock.recv(2048),tx)
            except socket.timeout:
                continue
    return None

def safe(fn,*args):
    try:return fn(*args)
    except (OSError, ValueError, KeyError, IndexError, TypeError, subprocess.SubprocessError, http.client.HTTPException):
        return None

def direct_reference():
    # Pin both the real destination and the physical network interface. This is
    # the only probe that deliberately bypasses the tunnel, to an IP echo service.
    route=run('/sbin/route','-n','get','default')
    iface=re.search(r'\binterface:\s*(\w+)',route)
    if not iface or not re.fullmatch(r'en\d+',iface[1]):return None
    host='api-ipv4.ip.sb'
    answers=json.loads(run('/usr/bin/curl','-q','-fsS','--max-time','5',
                           'https://dns.google/resolve?name='+host+'&type=A')).get('Answer',[])
    ips=[r['data'] for r in answers if r.get('type')==1 and public(r['data'])]
    for ip in ips[:2]:
        try:
            with socket.socket(socket.AF_INET,socket.SOCK_STREAM) as raw:
                raw.settimeout(4)
                raw.setsockopt(socket.IPPROTO_IP,25,socket.if_nametoindex(iface[1]))
                raw.connect((ip,443))
                with ssl.create_default_context().wrap_socket(raw,server_hostname=host) as tls:
                    tls.sendall(f'GET / HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n'.encode())
                    with http.client.HTTPResponse(tls) as response:
                        response.begin()
                        if response.status==200:return public(response.read(128).decode().strip())
        except (OSError,http.client.HTTPException):continue
    return None

def system_answers(host):
    return sorted({a[4][0] for a in socket.getaddrinfo(host,None,socket.AF_INET)})

def country(ip):
    value=safe(run,'/usr/bin/curl','-q','-fsS','--max-time','4','https://ipinfo.io/'+ip+'/country')
    return value if value and re.fullmatch('[A-Z]{2}',value) else '?'


def encrypted_report():
    name=secrets.token_hex(16)+'.edns.ip-api.com'
    response=json.loads(run('/usr/bin/curl','-q','--noproxy','*','--proto','=https','-fsS',
                            '--max-time','6','https://'+name+'/json'))
    dns=response.get('dns') or {}
    ip=public(dns.get('ip'))
    if not ip:return None
    geo=str(dns.get('geo','')).split(' - ',1)[0]
    code={'China':'CN','United States':'US'}.get(geo)
    return ip,code or country(ip)


def dns_authority(binary):
    # TXT queries and an HTTPS test can legitimately resolve at different exits.
    # Label observations separately, especially when Mihomo resolves at a node.
    observed=safe(lambda: json.loads(run(binary,'--dns-observe',timeout=18))) or []
    rows=[('系统 TXT / 加密回报',ip,country(ip)) for ip in observed[:3] if public(ip)]
    report=safe(encrypted_report)
    if report:rows.append(('HTTPS EDNS 探针',*report))
    return rows


def proxy_reference(config):
    port=re.search(r'(?m)^mixed-port:\s*(\d+)',config)
    if not port:return None
    return public(run('/usr/bin/curl','-q','--noproxy','','--proxy','http://127.0.0.1:'+port[1],
                      '-fsS','--max-time','6','https://api-ipv4.ip.sb/ip'))


def expected_bili_direct(config):
    return bool(re.search(r'(?m)^- DOMAIN-SUFFIX,bilibili\.com,DIRECT\s*$',config))

def stun_result(name,ip,wan,default_ip,config):
    text=name+' STUN：'+(ip or '未测得')
    if not ip:return text,None
    if name=='哔哩哔哩' and expected_bili_direct(config):
        return text+'（B 站按现有直连规则，出口可不同）',None
    if wan and ip==wan:return text,name+' UDP 探针暴露宽带 IPv4'
    if default_ip and ip!=default_ip:return text,name+' UDP 与 HTTPS 对照出口不同'
    return text,None

def claude_dns_policy_present(config, group):
    # Check the generated runtime's specific name-server policy entries.
    for domain in ('anthropic.com','claude.ai','claude.com','claudeusercontent.com'):
        pattern=r'(?m)^    \+\.'+re.escape(domain)+r':\s*\n((?:    - [^\n]+\n)+)'
        match=re.search(pattern,config)
        if not match:return False
        lines=match[1].splitlines()
        if not lines or not all('https://' in line and line.strip().strip(chr(34)).endswith('#'+group) for line in lines):return False
    return True

def audit(binary, group):
    rows=[]; warnings=[]; unknown=False
    def row(text,missing=False):
        nonlocal unknown
        rows.append(text);unknown |= missing
    config=CONF.read_text()
    match=re.search(r'(?m)^  fake-ip-range:\s*([^ #\n]+)',config)
    net=ipaddress.ip_network(match[1].strip('"\'') if match else '198.18.0.1/16',strict=False)
    with concurrent.futures.ThreadPoolExecutor(max_workers=9) as pool:
        reference=pool.submit(safe,direct_reference)
        proxy=pool.submit(safe,proxy_reference,config)
        dns=pool.submit(safe,dns_authority,binary)
        udp=[(name,pool.submit(safe,stun,host,port)) for name,host,port in SERVERS]
        for host in ('api.anthropic.com','claude.ai'):
            ips=safe(system_answers,host)
            if not ips: row(host+'：未取得系统 IPv4 回答',True)
            elif all(ipaddress.ip_address(ip) in net for ip in ips): row(host+'：Fake-IP '+', '.join(ips))
            else:
                row(host+'：'+', '.join(ips))
                warnings.append(host+' 的系统 DNS 回答超出 Fake-IP 池')
        wan=reference.result()
        row('本轮宽带 IPv4：'+(wan or '无法验证'),not wan)
        default_ip=proxy.result()
        row('Clash HTTPS 对照：'+(default_ip or '未测得'),not default_ip)
        for name,future in udp:
            ip=future.result()
            text,issue=stun_result(name,ip,wan,default_ip,config)
            row(text,not ip)
            if issue:warnings.append(issue)
        resolvers=dns.result() or []
        if not resolvers:row('权威 DNS：未取得加密回报',True)
        scoped_dns=claude_dns_policy_present(config, group)
        row('Claude 核心域名独立 DoH：'+('已配置 '+group if scoped_dns else '未确认'))
        for source,ip,region in resolvers:
            note='（系统探针，仅供参考）' if region=='CN' else ''
            row(source+' 递归 DNS：'+ip+' · '+region+note,region=='?')
        if not scoped_dns and any(region=='CN' for _,_,region in resolvers):
            warnings.append('Claude 专属 DoH 未确认，且系统 DNS 探针显示国内解析器')
    return dict(rows=rows,warnings=warnings,incomplete=unknown)

if __name__=='__main__':
    print(json.dumps(audit(sys.argv[1], sys.argv[2]),ensure_ascii=False))
