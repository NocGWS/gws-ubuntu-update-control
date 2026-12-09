#!/usr/bin/env bash

# GWS Ubuntu Patch Management v1.4 - Ubuntu 24.04 / Agent 2.
# No instala paquetes, no cambia Needrestart ni reinicia MySQL/Proxy/Ubuntu.

set -Eeuo pipefail
umask 077
mode=${1:---check}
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
# Comprobar requisitos antes de tocar configuraciones.
preflight(){
  [[ $EUID == 0 ]] || die 'Ejecutar como root'
  . /etc/os-release
  [[ $ID == ubuntu && $VERSION_ID == 24.04 ]] || die 'Requiere Ubuntu 24.04'
  for c in fuser flock zabbix_agent2 apt-config runuser systemctl install; do command -v "$c" >/dev/null || die "Falta $c"; done
  /usr/bin/python3 -c 'import apt, apt_pkg' || die 'Falta python3-apt'
  id zabbix >/dev/null
  [[ -d ${conf%/*} ]] || die 'Falta directorio Agent 2'
  systemctl is-active --quiet zabbix-agent2 || die 'Agent 2 no activo'
  for f in "${files[@]}" "${dirs[@]}"; do [[ ! -L $f ]] || die "Enlace simbolico no admitido: $f"; done
  for t in "${timers[@]}"; do
    e=$(systemctl is-enabled "$t" || true); a=$(systemctl is-active "$t" || true)
    [[ $e == enabled || $e == disabled ]] || die "Estado no admitido $t: $e"
    [[ $a == active || $a == inactive ]] || die "Estado no admitido $t: $a"
  done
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
  backup=$(mktemp -d /var/backups/gws-patch-v1.4-$(date +%Y%m%d-%H%M%S)-XXXXXX)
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
case "$mode" in
  --check) [[ $# -le 1 ]] || die 'Argumentos invalidos'; preflight; say 'CHECK PASS (sin cambios)'; exit 0;;
  --apply|--test-rollback) [[ $# == 1 ]] || die 'Argumentos invalidos';;
  --rollback) [[ $# == 2 ]] || die 'Indicar ruta del respaldo';;
  *) die 'Uso: --check | --apply | --test-rollback | --rollback RUTA';;
esac
[[ $EUID == 0 ]] || die 'Ejecutar como root'
# Serializar ejecuciones GWS; no sustituye los locks propios de APT.
exec 9>/run/lock/gws-patch-management.lock
flock -n 9 || die 'Otra ejecucion GWS activa'
exec > >(tee -a /var/log/gws-patch-management.log) 2>&1
if [[ $mode == --rollback ]]; then
  backup=$(realpath -e -- "$2")
  [[ $backup == /var/backups/gws-patch-v1.4-* && -f $backup/complete && $(stat -c %u "$backup") == 0 ]] || die 'Respaldo invalido'
  cmp -s /etc/machine-id "$backup/machine-id" || die 'Respaldo de otro servidor'
  apt_idle
  agent_touched=1
  restore
  exit 0
fi
preflight
snapshot
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
armed=1
# Detener temporalmente ambos timers para reducir carreras durante la aplicacion.
systemctl stop "${timers[@]}"
apt_idle
# Crear override; no editar archivos originales del fabricante.
cat > "$policy" <<'CONF'
// Mantener consulta diaria del catalogo, sin instalacion desatendida.
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "0";
Unattended-Upgrade::Automatic-Reboot "false";
CONF
chmod 644 "$policy"
verify_policy
systemctl disable --now apt-daily-upgrade.timer
# No cambiar permisos de directorios preexistentes.
[[ -d $base ]] || install -d -m 755 "$base"
[[ -d $folder ]] || install -d -o root -g zabbix -m 750 "$folder"
# Recolector de solo lectura, conserva el contrato JSON del template v1.2.
cat > "$script" <<'PY'
#!/usr/bin/python3
# apt: catalogo local; apt_pkg: comparacion Debian; json: salida estructurada;
# subprocess: consulta de configuracion; sys: manejo de errores.
import apt, apt_pkg, json, subprocess, sys
try:
    # Abrir el catalogo local sin actualizarlo ni descargar paquetes.
    cache = apt.Cache()
    # Seleccionar paquetes instalados con una version candidata superior.
    pending = [p for p in cache if p.is_upgradable]
    # Buscar versiones de noble-security posteriores a la instalada y no
    # superiores a la candidata. No cubre todos los repositorios ni Ubuntu Pro.
    security = [p for p in pending if any(apt_pkg.version_compare(v.version, p.installed.version) > 0 and apt_pkg.version_compare(v.version, p.candidate.version) <= 0 and any(o.origin == 'Ubuntu' and o.archive == 'noble-security' for o in v.origins) for v in p.versions)]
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
chown root:zabbix "$script"
chmod 640 "$script"
cat > "$conf" <<'CONF'
# Item maestro del template GWS; no requiere sudo.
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
