# GWS Ubuntu Patch Management v1.5-RC1

**Candidato de laboratorio; no aprobado para producción.** Base: v1.4. Ubuntu 24.04 LTS / Zabbix Agent 2. No incluye creación de usuarios MySQL.

## Alcance
Deshabilita la instalación periódica desatendida de APT y su reinicio automático, conserva el refresco del catálogo mediante apt-daily.timer y habilita el recolector local `gws.apt.status`. No instala parches ni paquetes, no ejecuta apt update manualmente, no modifica needrestart ni Netplan, no reinicia MySQL, PostgreSQL, Proxy o Ubuntu. Reinicia únicamente Agent 2 al aplicar o restaurar cuando corresponde. No impide reinicios solicitados desde OpenStack, hipervisor, operador, otros agentes de gestión o mecanismos externos a unattended-upgrades. No garantiza que otros mecanismos de actualización estén deshabilitados.

## Uso
Ejecutar como root, con dependencias existentes: python3-apt, python3-yaml, netplan, iproute2, Agent 2 y servicios configurados. Verificar hash de distribución antes de ejecutar. No descargar desde el enlace de producción mientras se prueba esta candidata.

```bash
bash gws-ubuntu-patch-management.sh --check
bash gws-ubuntu-patch-management.sh --apply
# alternativa con PostgreSQL (ajustar nombre real de la unidad):
bash gws-ubuntu-patch-management.sh --check --services postgresql.service,zabbix-proxy.service
bash gws-ubuntu-patch-management.sh --apply --services postgresql.service,zabbix-proxy.service
```

Por defecto: mysql.service y zabbix-proxy.service. Alternativamente, `/etc/gws-patch-services.conf` contiene una unidad .service por línea, sin espacios, con comentarios en líneas independientes. `--services` prevalece. Incluir todos los servicios críticos; Agent 2 se valida por separado. En rollback se recupera la lista del respaldo RC1.

## Check
Verifica requisitos, servicios, Netplan efectivo, estado Pro, orígenes ESM si están habilitados, política actual y candidata (simulada mediante override temporal apt-config -c), colector candidato ejecutado como zabbix y agent.ping. No instala archivos persistentes ni reinicia servicios. La simulación APT no prueba el orden final de todos los archivos de configuración; la política efectiva se verifica durante --apply. Una política aún no aplicada o desviada se reporta, no constituye por sí sola un fallo de preflight. El recolector de prueba usa la política actual y admite automatic=0 o 1. Después de aplicar se exige automatic=0.

Netplan: Ethernet simple por nombre exacto o match de nombre/MAC, una coincidencia por declaración, set-name coherente y rutas por defecto sobre interfaces reconocidas. Topologías avanzadas, criterios de match adicionales o coincidencias ambiguas se rechazan conservadoramente. No prueba conectividad ni todas las rutas estáticas, no ejecuta netplan apply/generate.

ESM: `pro status --format=json`, con comprobación de contrato vencido y estado warning. El colector incluye versiones de los bolsillos noble-apps-security y noble-infra-security presentes en el catálogo APT, con sitio esm.ubuntu.com y origen confiable según python-apt; no presupone un valor fijo del campo Origin. No incluye parches no disponibles para el host ni repositorios de terceros. La correlación entre estado Pro, catálogo, nombres Origin reales y conteos queda pendiente de prueba en Ubuntu Pro real antes de liberar. El catálogo puede estar desactualizado.

## Rollback
```bash
bash gws-ubuntu-patch-management.sh --test-rollback
bash gws-ubuntu-patch-management.sh --rollback /var/backups/gws-patch-v1.5-RC1-...
```
Solo laboratorio para fallo deliberado. Esperar ROLLBACK OK y salida 1. El rollback puede restaurar temporizadores automáticos previos, por diseño. Usar v1.4 para sus respaldos anteriores. No restaura cambios externos ni protege contra apagado abrupto. Conserva comprobaciones de PID de servicios críticos al aplicar.

## Template
Versión objetivo v1.5-RC1. Contrato sin cambios: key gws.apt.status, JSON updates, security, packages, automatic. El archivo de template original no fue entregado; actualizar únicamente sus etiquetas de versión y descripción cuando se disponga de él, conservando UUID, items, triggers y macros. No se certifica importación ni se inventan items.

## Aceptación pendiente
Pruebas de Netplan correcto y erróneo, Ubuntu Pro habilitado/deshabilitado y orígenes efectivos, check en host limpio y configurado, servicios alternativos, instalación, rollback, segunda aplicación, métricas en Zabbix y estabilidad 48 horas. Validación sintáctica local no equivale a validación funcional.

Referencias: https://documentation.ubuntu.com/security/security-updates/esm/ ; https://manpages.ubuntu.com/manpages/noble/man8/netplan-get.8.html ; https://ubuntu.com/pro-client/docs/en/v30/explanations/status_columns/
