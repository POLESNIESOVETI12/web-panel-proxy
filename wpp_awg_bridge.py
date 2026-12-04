"""Isolated AWG bridge verification; never reuse a client's private key.

A temporary client lives in a network namespace. Its UDP socket is proxied
through the actual RU chain, while plaintext has no route outside AWG.
Existing server peers, default routes and persistent profiles are untouched.
"""
import array
from contextlib import ExitStack
import copy
import ctypes
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import selectors
import socket
import subprocess
import sys
import tempfile
import threading
import time

import wpp_awg as awg

IP='/usr/sbin/ip'
GO='/usr/local/bin/amneziawg-go'
TRACE_URL='https://1.1.1.1/cdn-cgi/trace'


class ProbeError(RuntimeError):pass


def run(*args,input_text=None,check=True,timeout=15):
    result=subprocess.run(args,input=input_text,text=True,capture_output=True,timeout=timeout)
    if check and result.returncode:raise ProbeError('Не выполнен этап проверки AWG: '+Path(str(args[0])).name)
    return result


class DatagramBridge:
    """Opaque, bidirectional UDP between an isolated client and a fixed RU."""
    def __init__(self,inside,target):
        self.inside=inside;self.outside=socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
        self.outside.connect(target);self.stop=threading.Event();self.peer=None
        self.thread=threading.Thread(target=self.loop,daemon=True)
    def loop(self):
        with selectors.DefaultSelector() as ready:
            ready.register(self.inside,selectors.EVENT_READ);ready.register(self.outside,selectors.EVENT_READ)
            while not self.stop.is_set():
                for key,_ in ready.select(.1):
                    try:
                        if key.fileobj is self.inside:
                            data,peer=self.inside.recvfrom(65535)
                            if self.peer is None:self.peer=peer
                            if peer==self.peer:self.outside.send(data)
                        elif self.peer:self.inside.sendto(self.outside.recv(65535),self.peer)
                    except OSError:pass
    def __enter__(self):self.thread.start();return self
    def __exit__(self,*_):
        self.stop.set();self.thread.join(2);self.outside.close();self.inside.close()


def namespace_socket(namespace):
    """Get a UDP FD born inside the namespace, without changing this process."""
    parent,child=socket.socketpair()
    process=None;received=[]
    try:
        parent.settimeout(10)
        process=subprocess.Popen([sys.executable,__file__,'--socket',namespace,str(child.fileno())],
            pass_fds=(child.fileno(),),stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        child.close()
        data,ancillary,_,_=parent.recvmsg(32,socket.CMSG_SPACE(array.array('i').itemsize))
        for level,kind,value in ancillary:
            if level==socket.SOL_SOCKET and kind==socket.SCM_RIGHTS:
                fds=array.array('i');fds.frombytes(value[:len(value)//fds.itemsize*fds.itemsize]);received.extend(fds)
        if len(received)!=1:raise ProbeError('Не удалось подготовить изолированную проверку UDP.')
        process.wait(timeout=5)
        if process.returncode:raise ProbeError('Не удалось подготовить изолированную проверку UDP.')
        endpoint=socket.socket(fileno=received.pop())
        return endpoint,int(data)
    finally:
        parent.close();child.close()
        for fd in received:os.close(fd)
        if process is not None and process.poll() is None:process.kill();process.wait(timeout=5)


def send_namespace_socket(namespace,fd):
    if not re.fullmatch(r'wpp-awg-[a-f0-9]{8}',namespace):raise ProbeError('Invalid namespace')
    descriptor=os.open('/run/netns/'+namespace,os.O_RDONLY)
    try:
        libc=ctypes.CDLL(None,use_errno=True)
        if libc.setns(descriptor,0x40000000):raise OSError(ctypes.get_errno(),'setns failed')
    finally:os.close(descriptor)
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as udp,socket.socket(fileno=fd) as channel:
        udp.bind(('127.0.0.1',0))
        channel.sendmsg([str(udp.getsockname()[1]).encode()],[(socket.SOL_SOCKET,socket.SCM_RIGHTS,array.array('i',[udp.fileno()]))])


def _start(stack,iface,namespace=None):
    if run(IP,'link','show','dev',iface,check=False).returncode==0:raise ProbeError('Тестовый интерфейс уже занят.')
    if any((Path(base)/(iface+'.sock')).exists() for base in ('/run/amneziawg','/run/wireguard')):
        raise ProbeError('Служебное имя тестового интерфейса уже занято. Повторите проверку.')
    args=([IP,'netns','exec',namespace] if namespace else [])+[GO,'-f',iface]
    process=subprocess.Popen(args,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,
                             env={**os.environ,'WG_PROCESS_FOREGROUND':'1','LOG_LEVEL':'error'})
    def stop():
        if process.poll() is None:
            process.terminate()
            try:process.wait(timeout=5)
            except subprocess.TimeoutExpired:process.kill();process.wait(timeout=5)
        run(*([IP,'-n',namespace] if namespace else [IP]),'link','delete',iface,check=False)
    stack.callback(stop)
    deadline=time.monotonic()+12
    prefix=[IP,'netns','exec',namespace] if namespace else []
    while time.monotonic()<deadline:
        if process.poll() is not None:raise ProbeError('Не запустился тестовый интерфейс AmneziaWG.')
        if run(*prefix,awg.AWG,'show',iface,'public-key',check=False,timeout=2).returncode==0:return
        time.sleep(.1)
    raise ProbeError('AmneziaWG не подготовил тестовый интерфейс вовремя.')


def _secret_file(folder,name,value):
    path=folder/name;path.write_text(value,encoding='ascii');os.chmod(path,0o600);return str(path)


def _firewall(stack,iface,address,listen_port,token,temporary_server):
    table='wpp_awg_probe_'+token
    text=f'''table ip {table} {{
 chain forward {{ type filter hook forward priority -21; policy accept;
  iifname "{iface}" ip saddr {address} accept
  oifname "{iface}" ip daddr {address} ct state established,related accept
 }}
 chain nat {{ type nat hook postrouting priority srcnat; policy accept;
  ip saddr {address} oifname != "{iface}" masquerade
 }}
}}'''
    run('nft','-f','-',input_text=text)
    stack.callback(lambda:run('nft','delete','table','ip',table,check=False))
    # Active profiles already own their interface/port rules. Only a temporary
    # server may need temporary UFW allows, each removed by its unique comment.
    try:enabled=re.search(r'(?mi)^\s*ENABLED\s*=\s*yes\s*$',Path('/etc/ufw/ufw.conf').read_text())
    except OSError:enabled=False
    if not temporary_server or not enabled:return
    added=run('ufw','show','added').stdout
    comment='WPP-AWG-probe-'+token
    spec=str(listen_port)+'/udp'
    if not re.search(r'(?m)^ufw\s+allow\s+(?:in\s+)?'+re.escape(spec)+r'(?:\s|$)',added):
        run('ufw','allow',spec,'comment',comment)
        stack.callback(lambda:run('ufw','--force','delete','allow',spec,'comment',comment,check=False))
    route=run(IP,'-4','route','get','1.1.1.1').stdout
    match=re.search(r'\bdev\s+([a-zA-Z0-9_.:-]{1,15})\b',route)
    if not match:raise ProbeError('Не найден внешний интерфейс VPS.')
    external=match[1]
    run('ufw','route','allow','in','on',iface,'out','on',external,'comment',comment)
    stack.callback(lambda:run('ufw','--force','route','delete','allow','in','on',iface,'out','on',external,'comment',comment,check=False))


def client_status(user):
    """Read only the configured customer's peer, never the temporary key."""
    if user is None:
        return {'state':'missing'}
    result={'id':user['id'],'state':'unknown'}
    key=user['public_key']
    commands={'latest-handshakes':('handshake',1),'transfer':('traffic',2),'endpoints':('endpoint',1)}
    for action,(label,columns) in commands.items():
        current=run(awg.AWG,'show',user['awg_interface'],action,check=False)
        if current.returncode:
            return result
        value=next((parts[1:] for line in current.stdout.splitlines()
                    if len(parts:=line.split())==columns+1 and parts[0]==key),None)
        if value is None:
            return result
        if label=='handshake':
            if not value[0].isdigit():
                return result
            result['handshake_at']=int(value[0])
        elif label=='traffic' and all(part.isdigit() for part in value):
            result['received'],result['sent']=map(int,value)
        elif label=='endpoint' and ':' in value[0]:
            try: result['peer_ip']=str(ipaddress.ip_address(value[0].rsplit(':',1)[0].strip('[]')))
            except ValueError: pass
    result['state']='observed'
    return result


def probe(connection,users,host,listen_port):
    """Verify a fresh AWG peer through the real bridge, with complete cleanup."""
    protocol=connection.get('protocol')
    if protocol not in awg.PROTOCOLS:raise ProbeError('Выберите AWG 2.0 или 3.1.')
    target=ipaddress.ip_address(host)
    if target.version!=4 or not target.is_global or target.is_multicast:raise ProbeError('Некорректный входной адрес моста.')
    if type(listen_port) is not int or not 1<=listen_port<=65535:raise ProbeError('Некорректный входной порт.')
    backend=int(connection.get('config',{}).get('port',0))
    if not awg.PORT_FIRST<=backend<=awg.PORT_LAST:raise ProbeError('Сначала назначьте UDP-порт подключению AWG.')
    users=list(users)
    existing=next((u for u in users if u.get('connection_id')==connection['id'] and u.get('protocol')==protocol and u.get('enabled',True)),None)
    token=secrets.token_hex(4);namespace='wpp-awg-'+token;client_iface='wpc'+token
    phase='prepare'
    try:
        with ExitStack() as stack:
            folder=Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='wpp-awg-probe-')))
            if run('/usr/sbin/sysctl','-n','net.ipv4.ip_forward').stdout.strip()!='1':
                raise ProbeError('На выходном VPS отключена IP-маршрутизация. Повторите установку компонента AWG.')
            if existing:
                server=copy.deepcopy(existing);awg._validate_user(server)
                if int(server['backend_port'])!=backend:raise ProbeError('UDP-порт AWG-профиля не совпадает с подключением.')
                if run('systemctl','is-active','--quiet',awg.service_for(server),check=False).returncode:
                    raise ProbeError('Включите AWG-профиль: его служба не запущена.')
                allowed=run(awg.AWG,'show',server['awg_interface'],'allowed-ips').stdout
                networks=[]
                for value in re.findall(r'\d+\.\d+\.\d+\.\d+/\d+',allowed):networks.append(ipaddress.ip_network(value,strict=False))
                address=next((f'10.83.255.{n}' for n in range(1,255) if not any(ipaddress.ip_address(f'10.83.255.{n}') in network for network in networks)),None)
                if not address:raise ProbeError('Нет свободного адреса для изолированной проверки.')
                private=awg._key();public=awg._public(private);psk=awg._key('genpsk')
                key_file=_secret_file(folder,'peer.psk',psk+'\n')
                run(awg.AWG,'set',server['awg_interface'],'peer',public,'preshared-key',key_file,'allowed-ips',address+'/32')
                stack.callback(lambda:run(awg.AWG,'set',server['awg_interface'],'peer',public,'remove',check=False))
                run(IP,'route','add',address+'/32','dev',server['awg_interface'])
                stack.callback(lambda:run(IP,'route','delete',address+'/32','dev',server['awg_interface'],check=False))
            else:
                uid=secrets.token_hex(8)
                server={'id':uid,'protocol':protocol,**awg.new_user(protocol,users,uid,backend)}
                _start(stack,server['awg_interface'])
                config=_secret_file(folder,'server.conf',awg._server_config(server))
                run(awg.AWG,'setconf',server['awg_interface'],config)
                run(IP,'address','add',server['server_address'],'dev',server['awg_interface'])
                run(IP,'link','set','dev',server['awg_interface'],'mtu',str(awg._mtu(server)),'up')
                address=str(ipaddress.ip_interface(server['address']).ip)
                private=server['secret'];psk=server['preshared_key']
            _firewall(stack,server['awg_interface'],address,backend,token,existing is None)
            run(IP,'netns','add',namespace)
            stack.callback(lambda:run(IP,'netns','delete',namespace,check=False))
            run(IP,'-n',namespace,'link','set','lo','up')
            inside,proxy_port=namespace_socket(namespace)
            stack.enter_context(DatagramBridge(inside,(str(target),listen_port)))
            _start(stack,client_iface,namespace)
            config='\n'.join(['[Interface]','PrivateKey = '+private,*awg._parameter_lines(server['awg_parameters']),
                '[Peer]','PublicKey = '+server['server_public_key'],'PresharedKey = '+psk,
                f'Endpoint = 127.0.0.1:{proxy_port}','AllowedIPs = 0.0.0.0/0','PersistentKeepalive = 1',''])
            path=_secret_file(folder,'client.conf',config)
            run(IP,'netns','exec',namespace,awg.AWG,'setconf',client_iface,path)
            run(IP,'-n',namespace,'address','add',address+'/32','dev',client_iface)
            run(IP,'-n',namespace,'link','set','dev',client_iface,'mtu',str(awg._mtu(server)),'up')
            run(IP,'-n',namespace,'route','add','default','dev',client_iface)
            phase='internet'
            response=run(IP,'netns','exec',namespace,'curl','-4fsS','--connect-timeout','5','--max-time','15',
                '--max-filesize','4096','--noproxy','*',TRACE_URL,check=False,timeout=20)
            handshakes=run(IP,'netns','exec',namespace,awg.AWG,'show',client_iface,'latest-handshakes').stdout
            handshake=any(len(parts:=line.split())==2 and parts[1].isdigit() and int(parts[1])>0 for line in handshakes.splitlines())
            if not handshake:raise ProbeError('AWG не завершил рукопожатие через RU. Проверьте UDP-порты на RU и выходном VPS.')
            if response.returncode:raise ProbeError('Рукопожатие AWG прошло, но тестовый запрос в интернет не выполнен.')
            match=re.search(r'(?m)^ip=([^\r\n]+)$',response.stdout)
            if not match or not ipaddress.ip_address(match[1]).is_global:raise ProbeError('Не удалось подтвердить внешний IP через AWG.')
            result={'ok':True,'internet':True,'handshake':True,'exit_ip':match[1],
                    'protocol':protocol,'verification':'isolated-awg-peer'}
        try: result['client']=client_status(existing)
        except (OSError,ValueError,subprocess.SubprocessError): result['client']={'state':'unknown'}
        return result
    except (OSError,ValueError,RuntimeError,subprocess.SubprocessError) as error:
        message=str(error) if isinstance(error,ProbeError) else 'Изолированная проверка AWG не завершилась. Проверьте компоненты AWG и журнал панели.'
        return {'ok':False,'internet':False,'phase':phase,'message':message}


if __name__=='__main__' and len(sys.argv)==4 and sys.argv[1]=='--socket':send_namespace_socket(sys.argv[2],int(sys.argv[3]))
