#!/usr/bin/env bash

# GWS Ubuntu Patch Management v1.5-RC1 - Ubuntu 24.04 / Agent 2.
# No instala paquetes, no cambia Needrestart ni reinicia MySQL/Proxy/Ubuntu.

set -Eeuo pipefail
umask 077
mode=${1:---check}
[[ $# == 0 ]] || shift
rollback_path=
services_arg=
services_file=/etc/gws-patch-services.conf
policy=/etc/apt/apt.conf.d/99-gws-update-policy
base=/etc/zabbix/scripts
folder=$base/ubuntu
script=$folder/gws_apt_status.py
conf=/etc/zabbix/zabbix_agent2.d/gws_patch.conf
files=("$policy" "$script" "$conf")
dirs=("$base" "$folder")
timers=(apt-daily.timer apt-daily-upgrade.timer)
units=(mysql.service zabbix-proxy.service)
backup=; armed=0; agent_touched=0
say(){ printf '%s %s\n' "$(date -Is)" "$*"; }
die(){ say "ERROR: $*" >&2; exit 1; }
# Configuracion: una unidad .service por linea, sin ejecutar codigo externo.
load_services(){
  local raw="$services_arg" u
  if [[ -z $raw && -f $services_file ]]; then
    raw=$(awk 'NF && $1 !~ /^#/ {print $0}' "$services_file" | paste -sd, -)
    [[ -n $raw ]] || die 'Archivo de servicios vacio'
  fi
  if [[ -n $raw ]]; then
    [[ $raw != ,* && $raw != *, && $raw != *,,* ]] || die 'Lista de servicios invalida'
    IFS=, read -r -a units <<< "$raw"
  fi
  validate_services
}
validate_services(){
  local u
  local -A seen=()
  (( ${#units[@]} > 0 )) || die 'Lista de servicios vacia'
  for u in "${units[@]}"; do
    [[ $u =~ ^[a-zA-Z0-9][a-zA-Z0-9_.@-]*\.service$ && $u != zabbix-agent2.service ]] || die "Unidad invalida: $u"
    [[ ! ${seen[$u]+x} ]] || die "Unidad duplicada: $u"
    seen[$u]=1
  done
}
# Solo lectura. Topologias no reconocidas se rechazan, nunca se modifica Netplan.
check_network(){
  /usr/bin/python3 - <<'NETPY'
import json, subprocess, sys, yaml, fnmatch

def fail(msg):
    raise SystemExit('NETPLAN FAIL: '+msg)
try:
    cfg=yaml.safe_load(subprocess.check_output(['netplan','get'],text=True)) or {}
    net=cfg.get('network',cfg)
    links=json.loads(subprocess.check_output(['ip','-j','link','show'],text=True))
    if any(net.get(k) for k in ('bridges','bonds','vlans','wifis','tunnels','vrfs','modems','dummy-devices','virtual-ethernets')):
        fail('topologia avanzada fuera del alcance; requiere revision')
    eth=net.get('ethernets') or {}
    if not eth: fail('no hay interfaces Ethernet declaradas')
    claimed=set()
    for ident, spec in eth.items():
        spec=spec or {}; match=spec.get('match')
        if match is None:
            candidates=[l for l in links if l['ifname']==ident and l.get('link_type')=='ether']
        else:
            if not isinstance(match,dict) or not match or set(match)-{'name','macaddress'}:
                fail(f'{ident}: criterios match no soportados')
            candidates=[l for l in links if l.get('link_type')=='ether' and
                ('macaddress' not in match or l.get('address','').lower()==str(match['macaddress']).lower()) and
                ('name' not in match or fnmatch.fnmatchcase(l['ifname'],str(match['name'])))]
        if len(candidates)!=1: fail(f'{ident}: {len(candidates)} interfaces coincidentes; esperado 1')
        name=candidates[0]['ifname']
        if spec.get('set-name',name)!=name: fail(f'{ident}: set-name no coincide con interfaz actual {name}')
        if name in claimed: fail(f'{name}: configuracion duplicada')
        claimed.add(name)
        print(f'NETPLAN PASS: {ident} -> {name} MAC={candidates[0].get("address")}')
    for family in ('-4','-6'):
        routes=json.loads(subprocess.check_output(['ip',family,'-j','route','show','default'],text=True))
        for route in routes:
            if route.get('dev') not in claimed: fail(f'ruta por defecto fuera de interfaces verificadas: {route.get("dev")}')
except Exception as exc:
    fail(str(exc))
NETPY
}
# Comprueba Ubuntu Pro sin imprimir datos de cuenta o contrato.
check_esm(){
  /usr/bin/python3 - <<'ESMPY'
import json, shutil, subprocess, sys, apt
from datetime import datetime, timezone
suites={'esm-apps':'noble-apps-security','esm-infra':'noble-infra-security'}
if not shutil.which('pro'):
    print('ESM: cliente pro ausente'); sys.exit(0)
d=json.loads(subprocess.check_output(['pro','status','--format=json'],text=True,timeout=30))
if d.get('result','success')!='success': sys.exit('ESM FAIL: pro status')
if d.get('expires') and datetime.fromisoformat(d['expires'].replace('Z','+00:00')) <= datetime.now(timezone.utc):
    sys.exit('ESM FAIL: contrato vencido')
services={x['name']:x.get('status') for x in d.get('services',[])}
cache=apt.Cache() if any(services.get(x)=='enabled' for x in suites) else ()
for service,suite in suites.items():
    status=services.get(service,'n/a'); print(f'ESM {service}: {status}')
    if status=='warning': sys.exit(f'ESM FAIL: {service} warning')
    if status=='enabled':
        # Se muestran los metadatos efectivos, sin asumir el campo Origin.
        origins={(o.origin,o.archive,o.site,o.trusted) for p in cache for v in p.versions for o in v.origins if o.archive==suite}
        if not origins or any(not trusted or site!='esm.ubuntu.com' for _,_,site,trusted in origins):
            sys.exit(f'ESM FAIL: {suite} sin origen Canonical confiable en catalogo local')
        for origin,archive,site,trusted in sorted(origins): print(f'ESM ORIGIN: {origin} {archive} {site} trusted={trusted}')
ESMPY
}
# Comprobar requisitos antes de tocar configuraciones.
preflight(){
  [[ $EUID == 0 ]] || die 'Ejecutar como root'
  . /etc/os-release
  [[ $ID == ubuntu && $VERSION_ID == 24.04 ]] || die 'Requiere Ubuntu 24.04'
  for c in fuser flock zabbix_agent2 apt-config runuser systemctl install netplan ip; do command -v "$c" >/dev/null || die "Falta $c"; done
  /usr/bin/python3 -c 'import apt, apt_pkg, yaml' || die 'Falta python3-apt'
  id zabbix >/dev/null
  [[ -d ${conf%/*} ]] || die 'Falta directorio Agent 2'
  systemctl is-active --quiet zabbix-agent2 || die 'Agent 2 no activo'
  for f in "${files[@]}" "${dirs[@]}"; do [[ ! -L $f ]] || die "Enlace simbolico no admitido: $f"; done
  for t in "${timers[@]}"; do
    e=$(systemctl is-enabled "$t" || true); a=$(systemctl is-active "$t" || true)
    [[ $e == enabled || $e == disabled ]] || die "Estado no admitido $t: $e"
    [[ $a == active || $a == inactive ]] || die "Estado no admitido $t: $a"
  done
  check_network
  check_esm
  apt_idle
  for u in "${units[@]}"; do systemctl is-active --quiet "$u" || die "$u no activo; recuperar primero"; done
}
# No eliminar locks ni detener una instalacion en curso.
apt_idle(){
  local u l state
  for u in apt-daily.service apt-daily-upgrade.service; do
    state=$(systemctl show "$u" -p ActiveState --value)
    [[ $state == inactive || $state == failed ]] || die "APT ocupado: $u ($state)"
  done
  for l in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock /run/unattended-upgrades.lock; do
    if [[ -e $l ]] && fuser "$l" >/dev/null 2>&1; then die "APT ocupado: $l"; fi
  done
}
# Registrar estado exacto de archivos, directorios y timers antes de aplicar.
snapshot(){
  backup=$(mktemp -d /var/backups/gws-patch-v1.5-RC1-$(date +%Y%m%d-%H%M%S)-XXXXXX)
  mkdir "$backup/files"
  for f in "${files[@]}"; do
    if [[ -e $f ]]; then [[ -f $f ]] || die "No es archivo: $f"; cp -a --parents "$f" "$backup/files"; fi
  done
  for i in "${!dirs[@]}"; do
    if [[ -d ${dirs[i]} ]]; then stat -c '%u %g %a' "${dirs[i]}" > "$backup/dir-$i"; fi
  done
  for t in "${timers[@]}"; do
    systemctl is-enabled "$t" > "$backup/$t.enabled" || [[ $(cat "$backup/$t.enabled") == disabled ]]
    systemctl is-active "$t" > "$backup/$t.active" || [[ $(cat "$backup/$t.active") == inactive ]]
  done
  for u in "${units[@]}"; do systemctl show "$u" -p ActiveState -p SubState -p MainPID > "$backup/$u.state"; done
  printf '%s\n' "${units[@]}" > "$backup/services"
  cat /etc/machine-id > "$backup/machine-id"
  touch "$backup/complete"
  say "Respaldo: $backup"
}
# Restaurar archivos existentes o retirar solo los creados por esta instalacion.
# Cada fallo se registra; no declarar exito si alguna restauracion falla.
restore(){
  local bad=0 f i t e a uid gid perm
  for f in "${files[@]}"; do
    if [[ -f $backup/files$f ]]; then cp -a --remove-destination "$backup/files$f" "$f" || bad=1
    else rm -f -- "$f" || bad=1; fi
  done
  for i in 1 0; do
    if [[ -f $backup/dir-$i ]]; then
      read -r uid gid perm < "$backup/dir-$i"
      chown "$uid:$gid" "${dirs[i]}" || bad=1
      chmod "$perm" "${dirs[i]}" || bad=1
    elif [[ -d ${dirs[i]} ]]; then rmdir "${dirs[i]}" || bad=1; fi
  done
  for t in "${timers[@]}"; do
    e=$(cat "$backup/$t.enabled"); a=$(cat "$backup/$t.active")
    if [[ $e == enabled ]]; then systemctl enable "$t" || bad=1; else systemctl disable "$t" || bad=1; fi
    if [[ $a == active ]]; then systemctl start "$t" || bad=1; else systemctl stop "$t" || bad=1; fi
    [[ $(systemctl is-enabled "$t" || true) == "$e" ]] || bad=1
    [[ $(systemctl is-active "$t" || true) == "$a" ]] || bad=1
  done
  if (( agent_touched )); then systemctl restart zabbix-agent2 || bad=1; fi
  systemctl is-active --quiet zabbix-agent2 || bad=1
  for u in "${units[@]}"; do systemctl is-active --quiet "$u" || bad=1; done
  if (( bad )); then say "ROLLBACK INCOMPLETO: $backup"; return 1; fi
  say "ROLLBACK OK: $backup"
}
# EXIT captura errores y salidas explicitas; INT/TERM solicitan salida controlada.
on_exit(){
  local rc=$?
  trap - EXIT INT TERM
  if (( armed )); then
    set +e
    say "Fallo (codigo $rc); iniciando rollback"
    restore || rc=2
    (( rc != 0 )) || rc=1
  fi
  exit "$rc"
}
# Validar estructura y tipos del JSON, no solo el codigo de salida del agente.
validate_json(){ /usr/bin/python3 -c 'import json,sys; d=json.load(sys.stdin); assert all(type(d[k]) is int and d[k]>=0 for k in ("updates","security","automatic")); assert d["security"]<=d["updates"] and d["automatic"]==0 and isinstance(d["packages"],str)'; }
verify_policy(){
  local pair key expected actual
  for pair in 'APT::Periodic::Enable:1' 'APT::Periodic::Update-Package-Lists:1' 'APT::Periodic::Unattended-Upgrade:0' 'Unattended-Upgrade::Automatic-Reboot:false'; do
    key=${pair%:*}; expected=${pair##*:}; actual=$(apt-config shell VALUE "$key")
    [[ $actual == "VALUE='$expected'" ]] || die "Politica efectiva incorrecta: $key ($actual)"
  done
}
collector_source(){
cat <<'PY'
#!/usr/bin/python3
# GWS Ubuntu Patch Management v1.5-RC1 - recolector
# apt: catalogo local; apt_pkg: comparacion Debian; json: salida estructurada;
# subprocess: consulta de configuracion; sys: manejo de errores.
import apt, apt_pkg, json, subprocess, sys
try:
    # Abrir el catalogo local sin actualizarlo ni descargar paquetes.
    cache = apt.Cache()
    # Seleccionar paquetes instalados con una version candidata superior.
    pending = [p for p in cache if p.is_upgradable]
    # Buscar versiones de noble-security posteriores a la instalada y no
    # superiores a la candidata. Incluye los bolsillos ESM confiables presentes en APT.
    security = [p for p in pending if any(apt_pkg.version_compare(v.version, p.installed.version) > 0 and apt_pkg.version_compare(v.version, p.candidate.version) <= 0 and any(((o.trusted and o.origin == 'Ubuntu' and o.archive == 'noble-security') or (o.trusted and o.site == 'esm.ubuntu.com' and o.archive in ('noble-apps-security','noble-infra-security'))) for o in v.origins) for v in p.versions)]
    # Leer el valor efectivo de instalacion periodica desatendida.
    config = subprocess.check_output(['/usr/bin/apt-config','shell','VALUE','APT::Periodic::Unattended-Upgrade'], text=True).strip()
    # Interpretar la salida de apt-config shell respetando sus comillas.
    import shlex
    values = shlex.split(config)
    # Extraer el valor; si no esta definido, asumir cero (deshabilitado).
    value = values[0].split('=',1)[1].rstrip(';') if values else '0'
    # Emitir un JSON maestro: conteos, listado de versiones y bandera automatica.
    # Zabbix extrae estos campos mediante items dependientes.
    print(json.dumps({'updates':len(pending),'security':len(security),'packages': '\n'.join(p.name+' '+p.installed.version+' -> '+p.candidate.version for p in pending) or 'None','automatic':int(value != '0')}))
# Ante errores, devolver codigo distinto de cero en vez de simular cero parches.
except Exception as exc:
    print(str(exc), file=sys.stderr)
    sys.exit(1)
PY

}
policy_source(){
cat <<'CONF'
// Mantener consulta diaria del catalogo, sin instalacion desatendida.
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "0";
Unattended-Upgrade::Automatic-Reboot "false";
CONF

}
check_candidate(){
  local pair key expected actual candidate
  candidate=$(mktemp /tmp/gws-policy.XXXXXX)
  policy_source > "$candidate"
  for pair in 'APT::Periodic::Enable:1' 'APT::Periodic::Update-Package-Lists:1' 'APT::Periodic::Unattended-Upgrade:0' 'Unattended-Upgrade::Automatic-Reboot:false'; do
    key=${pair%:*}; expected=${pair##*:}
    actual=$(apt-config shell VALUE "$key") || { rm -f "$candidate"; return 1; }
    say "APT actual: $key ${actual:-no definido}"
    actual=$(apt-config -c "$candidate" shell VALUE "$key") || { rm -f "$candidate"; return 1; }
    [[ $actual == "VALUE='$expected'" ]] || { rm -f "$candidate"; die "Politica candidata incorrecta: $key"; }
  done
  rm -f "$candidate"
  say 'APT CANDIDATE PASS (override simulado; politica efectiva se verifica despues de aplicar)'
  if [[ -f $policy ]]; then
    if (verify_policy); then say 'APT CURRENT PASS'; else say 'APT CURRENT DRIFT: se intentara corregir con --apply'; fi
  fi
  collector_source | (cd /etc/zabbix && runuser -u zabbix -- /usr/bin/python3 -) | /usr/bin/python3 -c 'import json,sys; d=json.load(sys.stdin); assert all(type(d[k]) is int and d[k]>=0 for k in ("updates","security","automatic")); assert d["security"]<=d["updates"] and d["automatic"] in (0,1) and isinstance(d["packages"],str); print("COLLECTOR PASS: updates=%d security=%d automatic=%d"%(d["updates"],d["security"],d["automatic"]))'
  (cd /etc/zabbix && runuser -u zabbix -- zabbix_agent2 -c /etc/zabbix/zabbix_agent2.conf -t agent.ping) | grep -Eq '\[[us]\|1\]$' || die 'Agent 2: agent.ping no valido'
}
# Opciones despues del modo, sin eval ni source de archivos externos.
if [[ $mode == --rollback ]]; then
  [[ $# == 1 ]] || die 'Indicar ruta del respaldo'
  rollback_path=$1; shift
fi
while (( $# )); do
  case "$1" in
    --services) [[ $# -ge 2 && -n $2 ]] || die 'Indicar unidades separadas por coma'; services_arg=$2; shift 2;;
    *) die "Argumento desconocido: $1";;
  esac
done
[[ $EUID == 0 ]] || die 'Ejecutar como root'
if [[ $mode != --rollback ]]; then load_services; fi
case "$mode" in
  --check) preflight; check_candidate; say 'CHECK PASS (sin cambios persistentes)'; exit 0;;
  --apply|--test-rollback) ;;
  --rollback) ;;
  *) die 'Uso: --check | --apply | --test-rollback [--services unidad.service,otra.service] | --rollback RUTA';;
esac
[[ $EUID == 0 ]] || die 'Ejecutar como root'
# Serializar ejecuciones GWS; no sustituye los locks propios de APT.
exec 9>/run/lock/gws-patch-management.lock
flock -n 9 || die 'Otra ejecucion GWS activa'
exec > >(tee -a /var/log/gws-patch-management.log) 2>&1
if [[ $mode == --rollback ]]; then
  backup=$(realpath -e -- "$rollback_path")
  [[ $backup == /var/backups/gws-patch-v1.5-RC1-* && -f $backup/complete && $(stat -c %u "$backup") == 0 ]] || die 'Respaldo invalido'
  cmp -s /etc/machine-id "$backup/machine-id" || die 'Respaldo de otro servidor'
  [[ -f $backup/services ]] || die 'Respaldo sin manifiesto de servicios'
  mapfile -t units < "$backup/services"
  validate_services
  apt_idle
  agent_touched=1
  restore
  exit 0
fi
preflight
check_candidate
snapshot
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
armed=1
# Detener temporalmente ambos timers para reducir carreras durante la aplicacion.
systemctl stop "${timers[@]}"
apt_idle
# Crear override; no editar archivos originales del fabricante.
policy_source > "$policy"
chmod 644 "$policy"
verify_policy
systemctl disable --now apt-daily-upgrade.timer
# No cambiar permisos de directorios preexistentes.
[[ -d $base ]] || install -d -m 755 "$base"
[[ -d $folder ]] || install -d -o root -g zabbix -m 750 "$folder"
# Recolector de solo lectura, conserva el contrato JSON del template v1.5-RC1.
collector_source > "$script"
chown root:zabbix "$script"
chmod 640 "$script"
cat > "$conf" <<'CONF'
# GWS Ubuntu Patch Management v1.5-RC1; item maestro sin sudo.
UserParameter=gws.apt.status,/usr/bin/python3 /etc/zabbix/scripts/ubuntu/gws_apt_status.py
CONF
chown root:zabbix "$conf"
chmod 640 "$conf"
# Validar JSON con permisos reales y comprobar la key antes del reinicio.
runuser -u zabbix -- /usr/bin/python3 "$script" | validate_json
# Ejecutar desde un directorio accesible para el usuario zabbix.
# Evitar errores de permisos al resolver rutas relativas Include.
result=$(
    cd /etc/zabbix || exit 1
    runuser -u zabbix -- zabbix_agent2 \
        -c /etc/zabbix/zabbix_agent2.conf \
        -t gws.apt.status
)
printf '%s\n' "$result" | /usr/bin/python3 -c 'import sys,re; s=sys.stdin.read(); m=re.search(r"\[[st]\|(.*)\]\s*$",s,re.S); assert m, s; print(m.group(1))' | validate_json
agent_touched=1
systemctl restart zabbix-agent2
systemctl is-active --quiet zabbix-agent2
# Fallo deliberado exclusivamente para laboratorio.
[[ $mode != --test-rollback ]] || die 'Fallo de prueba intencional'
systemctl enable --now apt-daily.timer
verify_policy
[[ $(systemctl is-enabled apt-daily-upgrade.timer || true) == disabled ]]
[[ $(systemctl is-active apt-daily-upgrade.timer || true) == inactive ]]
[[ $(systemctl is-enabled apt-daily.timer) == enabled ]]
systemctl is-active --quiet apt-daily.timer
# Comprobar que los servicios criticos conservan estado y PID.
for u in "${units[@]}"; do
  systemctl show "$u" -p ActiveState -p SubState -p MainPID | cmp -s - "$backup/$u.state" || die "Cambio inesperado en $u"
done
armed=0
say "COMMIT PASS: $backup"
