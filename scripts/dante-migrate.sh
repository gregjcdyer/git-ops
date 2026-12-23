#!/usr/bin/env bash
# Run on Dante with sudo. Keep this file outside the directories being backed up.
set -eu
exec python3 - "$@" <<'PY'
import argparse, fcntl, json, os, shutil, socket, subprocess, sys, time
from pathlib import Path

HOME = Path('/home/serveradmin')
ROOT = Path('/var/backups/dante-docker')
SNAP = '/snap/bin/docker'
CE = '/usr/bin/docker'
OLD = '/var/snap/docker/common/var-lib-docker'
NEW = '/var/lib/docker'
PROJECTS = {
    'traefik': ['traefik'], 'unifi-network-application': ['unifi-db','unifi-network-application'],
    'portainer': ['portainer'], 'heimdall': ['heimdall'], 'homebridge': ['homebridge-homebridge-1'],
    'prometheus': ['prometheus'], 'grafana': ['grafana'], 'node-exporter': ['node_exporter','cadvisor'],
    'doco-cd': ['doco-cd-doco-cd-1']
}
DIRS = 'traefik unifi-app portainer heimdall homebridge prometheus grafana node-exporter doco-cd'.split()
PACKAGES = 'docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin'.split()
PREFIX = 'com.docker.compose.'

def check(ok, msg):
    if not ok:
        raise SystemExit(msg)

def run(*args, output=None, capture=False):
    result = subprocess.run(list(map(str,args)), check=True,
                            stdout=subprocess.PIPE if capture else output)
    if capture:
        return result.stdout.decode().strip()

def get(*args):
    return run(*args, capture=True)

def snap(*args):
    return ['sudo','-H','-u','serveradmin','--',SNAP,*args]

def write(path, obj):
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(obj, indent=2))
    temp.replace(path)

def labels(c):
    return c['Config']['Labels']

def proxy_args(net):
    check(net['Driver']=='bridge' and not net['Ingress'] and not net['EnableIPv6']
          and net['IPAM']['Driver']=='default' and not net['IPAM'].get('Options')
          and net.get('EnableIPv4',True) and not net.get('ConfigOnly')
          and not net.get('ConfigFrom',{}).get('Network'), 'Unsupported proxy network settings')
    args = ['network','create','--driver','bridge']
    for flag,key in [('--internal','Internal'),('--attachable','Attachable')]:
        if net[key]:
            args.append(flag)
    for flag,key in [('--opt','Options'),('--label','Labels')]:
        for k,v in (net.get(key) or {}).items():
            args.extend([flag,k+'='+v])
    for pool in net['IPAM']['Config']:
        check(not set(pool)-{'Subnet','Gateway','IPRange','AuxiliaryAddresses'}, 'Unknown IPAM option')
        for flag,key in [('--subnet','Subnet'),('--gateway','Gateway'),('--ip-range','IPRange')]:
            if pool.get(key):
                args.extend([flag,pool[key]])
        for k,v in (pool.get('AuxiliaryAddresses') or {}).items():
            args.extend(['--aux-address',k+'='+v])
    return args+['proxy']

def inventory():
    check(get(*snap('info','--format','{{.DockerRootDir}}'))==OLD, 'Unexpected Docker data root')
    ids = get(*snap('ps','-aq','--no-trunc')).split()
    check(ids, 'No Snap containers')
    items = json.loads(get(*snap('inspect',*ids)))
    containers = {c['Name'][1:]:c for c in items}
    demo = containers.pop('my-app-app-1',None)
    check(not demo or demo['State']['Status']=='created', 'Unexpected demo state')
    expected = {n for names in PROJECTS.values() for n in names}
    check(set(containers)==expected, 'Inventory changed: '+str(set(containers)^expected))
    nets = json.loads(get(*snap('network','inspect',*get(*snap('network','ls','-q')).split())))
    proxy = next((n for n in nets if n['Name']=='proxy'),None)
    check(proxy, 'Missing proxy network')
    proxy_args(proxy)
    for network in nets:
        check(network['Name'] in ('none','host','bridge','proxy','my-app_default') or
              (network.get('Labels') or {}).get(PREFIX+'project') in PROJECTS,
              'Review additional network '+network['Name'])
    configs, volumes = {}, []
    for project,names in PROJECTS.items():
        first = labels(containers[names[0]])
        path = Path(first[PREFIX+'project.config_files'])
        check(path.is_file() and HOME in path.resolve().parents, 'Missing Compose file '+str(path))
        cfg = json.loads(get(*snap('compose','-p',project,'-f',path,'config','--format','json')))
        services = cfg['services']
        check(set(services)=={labels(containers[n])[PREFIX+'service'] for n in names},
              'Service list changed for '+project)
        for name in names:
            c = containers[name]
            check(c['State']['Status']=='running' and c['State'].get('Health',{}).get('Status','healthy')=='healthy',
                  name+' is not ready')
            check(labels(c)[PREFIX+'project']==project and labels(c)[PREFIX+'project.config_files']==str(path),
                  'Project mismatch for '+name)
            svc = services[labels(c)[PREFIX+'service']]
            check('build' not in svc and 'extends' not in svc, 'Review build for '+name)
            # Snapshot the running image, even if a moving tag now points elsewhere.
            svc['image'] = 'dante-local/'+name+':migration'
            svc.pop('pull_policy',None)
            mounts = {m['Destination']:m for m in c['Mounts']}
            for v in svc.get('volumes',[]):
                m = mounts.pop(v['target'],None)
                check(m and v['type']==m['Type']=='bind' and
                      os.path.realpath(v['source'])==os.path.realpath(m['Source']) and
                      bool(v.get('read_only'))== (not m['RW']), 'Mount drift for '+name+' '+v['target'])
                src = Path(v['source'])
                check(src.exists(), 'Missing '+str(src))
                if str(src)==OLD and name=='cadvisor':
                    v['source']=v['target']=NEW
                elif not any(HOME/d in src.resolve().parents or src.resolve()==HOME/d for d in DIRS):
                    check(str(src) in ('/var/run/docker.sock','/run/docker.sock','/etc/localtime','/','/run','/sys','/sys/fs/cgroup','/dev/disk'),
                          'Unaccounted bind '+str(src))
            if name=='unifi-db':
                vol = mounts.pop('/data/configdb',{})
                check(vol.get('Type')=='volume' and Path(vol['Source']).is_dir(), 'Missing Mongo config volume')
                volumes.append(vol)
                svc.setdefault('volumes',[]).append({'type':'volume','source':'migration-configdb','target':'/data/configdb'})
                cfg.setdefault('volumes',{})['migration-configdb']={'external':True,'name':'dante-unifi-configdb'}
            check(not mounts, 'Unexpected mounts for '+name+' '+str(list(mounts)))
            if project=='doco-cd':
                # Retain managed deployment metadata from the bootstrap container.
                for k,v in labels(c).items():
                    if not k.startswith(PREFIX):
                        svc.setdefault('labels',{})[k]=v.replace('$','$$')
        configs[project]=cfg
        print(project, path, flush=True)
    check(get(*snap('volume','ls','-q')).split()==[volumes[0]['Name']], 'Unexpected Docker volumes')
    check(any(v['source']==NEW and v['target']==NEW
              for v in configs['node-exporter']['services'][labels(containers['cadvisor'])[PREFIX+'service']].get('volumes',[])
              if v['type']=='bind'), 'Missing cAdvisor Docker root')
    check(all((HOME/d).is_dir() and not (HOME/d).is_symlink() for d in DIRS), 'Missing or linked project directory')
    return containers,configs,nets,proxy,volumes[0]

def prepare(suite):
    print('Preparing Docker packages while Snap is still running',flush=True)
    key = Path('/etc/apt/keyrings/docker.asc')
    key.parent.mkdir(mode=0o755,parents=True,exist_ok=True)
    check(key.parent.stat().st_mode & 0o001, 'APT key directory is not traversable')
    data = get('curl','-fsSL','https://download.docker.com/linux/ubuntu/gpg')
    check('BEGIN PGP PUBLIC KEY BLOCK' in data, 'Invalid Docker APT key')
    key.write_text(data+'\n')
    key.chmod(0o644)
    src = Path('/etc/apt/sources.list.d/docker.sources')
    src.write_text('Types: deb\nURIs: https://download.docker.com/linux/ubuntu\nSuites: '+suite+
                   '\nComponents: stable\nArchitectures: '+get('dpkg','--print-architecture')+
                   '\nSigned-By: '+str(key)+'\n')
    src.chmod(0o644)
    run('apt-get','update')
    run('apt-get','--no-remove','--download-only','-y','install',*PACKAGES)

def rollback():
    state = json.loads((ROOT/'state.json').read_text())
    check(state['phase']!='rolled-back','Already rolled back')
    if state['phase'] in ('installing','active'):
        if subprocess.run(['systemctl','is-active','--quiet','docker.service']).returncode==0:
            check(get(CE,'info','--format','{{.DockerRootDir}}')==NEW, 'Unexpected Docker daemon')
            names = get(CE,'ps','--format','{{.Names}}').split()
            check(set(names)<=set(state['ids']), 'Unknown CE containers, inspect before rollback')
            for n in reversed(list(state['ids'])):
                if n in names:
                    run(CE,'stop','-t','90',n)
        for unit in ['docker.socket','docker.service','containerd.service']:
            if get('systemctl','show','-p','LoadState','--value',unit)!='not-found':
                run('systemctl','disable','--now',unit)
        for unit in ['docker.socket','docker.service','containerd.service']:
            check(get('systemctl','show','-p','ActiveState','--value',unit) in ('inactive','failed'),
                  'Refusing to enable Snap while CE is active')
    if 'disabled' in get('snap','list','docker').splitlines()[-1]:
        run('snap','enable','docker')
    run('snap','start','docker')
    wait_engine(snap(), OLD)
    for n,cid in state['ids'].items():
        if get(*snap('inspect','-f','{{.State.Running}}',cid))!='true':
            run(*snap('start',cid))
    verify(snap(),state)
    state['phase']='rolled-back'
    write(ROOT/'state.json',state)
    print('Snap restored. Use /snap/bin/docker explicitly until the CE CLI is removed.')

def wait_engine(cmd, root):
    for _ in range(45):
        p=subprocess.run([*cmd,'info','--format','{{.DockerRootDir}}'],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        if p.returncode==0:
            check(p.stdout.decode().strip()==root,'Wrong daemon')
            return
        time.sleep(2)
    raise SystemExit('Docker did not become ready')

def verify(cmd,state):
    for _ in range(60):
        pending=[]
        for n,image in state['images'].items():
            c=json.loads(get(*cmd,'inspect',n))[0]
            check(c['Image']==image, 'Image changed for '+n)
            if c['State']['Status']!='running' or c['State'].get('Health',{}).get('Status','healthy')!='healthy':
                pending.append(n)
        if not pending:
            run(*cmd,'ps')
            return
        time.sleep(2)
    raise SystemExit('Not healthy: '+str(pending))

def validate_created(before, after):
    name=before['Name']
    check(after['Image']==before['Image'], 'Wrong image for '+name)
    def env(c):
        return sorted(c['Config'].get('Env') or [])
    check(env(before)==env(after), 'Environment drift for '+name+' (values withheld)')
    for key in ['Cmd','Entrypoint','User','WorkingDir']:
        check(before['Config'].get(key)==after['Config'].get(key), 'Changed '+key+' for '+name)
    for key in ['PortBindings','Privileged','RestartPolicy']:
        check((before['HostConfig'].get(key) or {})==(after['HostConfig'].get(key) or {}),
              'Changed '+key+' for '+name)

def migrate(suite,inventory_result):
    containers,configs,nets,proxy,volume = inventory_result
    ROOT.mkdir(mode=0o700)
    # Backups include secrets. Never allow the parent to be traversed by other users.
    check(ROOT.stat().st_mode & 0o077 == 0, 'Unsafe backup permissions')
    write(ROOT/'containers.json',containers)
    write(ROOT/'networks.json',nets)
    for project,cfg in configs.items():
        # Compose config already escapes literal dollars for reuse.
        (ROOT/(project+'.json')).write_text(json.dumps(cfg,indent=2))
    order=[n for names in PROJECTS.values() for n in names]
    state={'ids':{n:containers[n]['Id'] for n in order},'images':{n:containers[n]['Image'] for n in order}}
    prepare(suite)
    with (ROOT/'images.tar').open('wb') as f:
        run(*snap('image','save',*sorted(set(state['images'].values()))),output=f)
    run('tar','-tf',ROOT/'images.tar',output=subprocess.DEVNULL)
    check({c['Id'] for c in containers.values()}==set(get(*snap('ps','-q','--no-trunc')).split()),'Running containers changed')
    def phase(value):
        state['phase']=value
        write(ROOT/'state.json',state)
        print(value,flush=True)
    phase('stopping')
    for name in reversed(order):
        run(*snap('stop','-t','90',state['ids'][name]))
    check(not get(*snap('ps','-q')), 'Snap still has running containers')
    for archive,base,files in [('home',HOME,DIRS),('configdb',volume['Source'],['.'])]:
        dest=ROOT/(archive+'.tar')
        run('tar','--acls','--xattrs','--numeric-owner','-cpf',dest,'-C',base,*files)
        run('tar','-tf',dest,output=subprocess.DEVNULL)
    run('sync')
    run('snap','disable','docker')
    check('disabled' in get('snap','list','docker').splitlines()[-1], 'Snap still enabled')
    check(not Path('/run/docker.sock').exists(), 'Snap socket still present, check daemon')
    phase('installing')
    run('apt-get','--no-remove','--no-download','-y','install',*PACKAGES)
    run('systemctl','enable','--now','docker.service','containerd.service')
    wait_engine([CE],NEW)
    check(not get(CE,'ps','-aq') and not get(CE,'volume','ls','-q'), 'CE store is not empty')
    run(CE,'load','-i',ROOT/'images.tar')
    for n,image in state['images'].items():
        run(CE,'tag',image,'dante-local/'+n+':migration')
    run(CE,*proxy_args(proxy))
    run(CE,'volume','create','dante-unifi-configdb')
    dest=get(CE,'volume','inspect','-f','{{.Mountpoint}}','dante-unifi-configdb')
    run('tar','--acls','--xattrs','--numeric-owner','-xpf',ROOT/'configdb.tar','-C',dest)
    for project in PROJECTS:
        run(CE,'compose','-p',project,'-f',ROOT/(project+'.json'),'create','--pull','never','--no-build')
        for name in PROJECTS[project]:
            validate_created(containers[name],json.loads(get(CE,'inspect',name))[0])
    for project in PROJECTS:
        run(CE,'compose','-p',project,'-f',ROOT/(project+'.json'),'up','-d','--pull','never',
            '--no-build','--no-recreate','--wait','--wait-timeout','180')
    verify([CE],state)
    phase('active')
    print('Check UI access, UniFi, metrics, routing and Doco-CD logs. Keep Snap disabled.')

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('mode',choices=['preflight','migrate','rollback'],nargs='?',default='preflight')
    mode=parser.parse_args().mode
    check(os.geteuid()==0 and socket.gethostname().split('.')[0]=='dante','Run with sudo on dante')
    os.chdir(HOME)
    os.umask(0o022)
    os.environ.clear()
    os.environ.update(PATH='/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin',HOME='/root',LC_ALL='C',DEBIAN_FRONTEND='noninteractive')
    lock=os.open('/run/lock',os.O_RDONLY)
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    if mode=='rollback':
        rollback()
        return
    check(not ROOT.exists(), 'Backup path already exists, preserve it before retrying: '+str(ROOT))
    release=dict(line.split('=',1) for line in Path('/etc/os-release').read_text().splitlines() if '=' in line)
    suite=release.get('VERSION_CODENAME','').strip('"')
    check(release['ID'].strip('"')=='ubuntu' and suite in ('jammy','noble','resolute'), 'Review Ubuntu release')
    for tool in ['curl','sudo','snap','tar','apt-get','systemctl']:
        check(shutil.which(tool),'Missing '+tool)
    for path in [CE,NEW,'/var/lib/containerd','/etc/docker/daemon.json','/usr/bin/containerd','/etc/apt/keyrings/docker.asc','/etc/apt/sources.list.d/docker.sources','/etc/apt/sources.list.d/docker.list']:
        check(not Path(path).exists(), 'Review existing installation or APT source: '+path)
    check(ROOT.parent.is_dir(), 'Missing /var/backups')
    result=inventory()
    total=sum(int(line.split()[0]) for line in get('du','-sb',*[HOME/d for d in DIRS],result[-1]['Source']).splitlines())
    images=json.loads(get(*snap('image','inspect',*sorted({c['Image'] for c in result[0].values()}))))
    size=sum(i['Size'] for i in images)
    free=shutil.disk_usage(ROOT.parent).free
    need=total+3*size+3*1024**3
    print('Estimated space budget %.1f GiB, free %.1f GiB'%(need/1024**3,free/1024**3),flush=True)
    check(free>need,'Insufficient space')
    if mode=='migrate':
        migrate(suite,result)
    else:
        print('Preflight passed. Review the runbook before scheduling downtime.')

if __name__=='__main__':
    try:
        main()
    except (Exception,SystemExit) as err:
        if (ROOT/'state.json').is_file():
            print('State saved. Check phase in /var/backups/dante-docker/state.json before rollback.',file=sys.stderr)
        raise
PY
