#!/usr/bin/env bash
# =====================================================================================================================
#  Pase a producción en el servidor de QA. Corre en la PC (Git Bash) y entra al servidor por SSH con la llave de la PC.
#  Parámetros: produccion.conf (sin secretos). Procedimiento y orden: LEEME.md.
#
#    bash pase.sh revisar                        solo lectura: qué está listo y qué falta
#    bash pase.sh carpetas      [--aplicar]      carpeta de archivos y de respaldos de producción
#    bash pase.sh base          [--aplicar] [--reemplazar]   GaleriaProd desde el último respaldo de GaleriaQA
#    bash pase.sh arranque      ensayo|aplicar   arranque_desde_cero.sql con los parámetros de produccion.conf
#    bash pase.sh login         [--aplicar] [--rotar]        login SQL propio de producción (clave solo en el servidor)
#    bash pase.sh login-qa      [--aplicar] [--rotar]        lo mismo para QA (para que QA deje de usar sa)
#    bash pase.sh nginx         [--aplicar]      sitio del dominio hacia los contenedores de producción
#    bash pase.sh certificado   [--aplicar]      certificado de Let's Encrypt para el dominio (certbot --nginx)
#    bash pase.sh firewall      [--aplicar]      3000 y 5090 en la lista de puertos cerrados (además de 127.0.0.1)
#    bash pase.sh respaldos     [--aplicar]      respaldo de producción en el servidor (temporizadores) y uno de prueba
#    bash pase.sh verificar                      solo lectura, después del primer despliegue
#    bash pase.sh construccion  [estado|activar|quitar] [--aplicar]   cartel «en construcción»: nadie entra (nginx)
#
#  Sin --aplicar, cada paso solo muestra lo que haría (y comprueba lo que puede sin escribir nada).
#  Nunca imprime claves: la del login SQL se genera en el servidor y queda en /root/.galeria-prod/ (600).
# =====================================================================================================================
set -euo pipefail
export MSYS_NO_PATHCONV=1
AQUI="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
source "$AQUI/produccion.conf"
SQL_ARRANQUE="$AQUI/../../Backend/Database/produccion/arranque_desde_cero.sql"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=20 "root@$SERVIDOR")

PASO="${1:-}"; shift || true
APLICAR=0; REEMPLAZAR=0; ROTAR=0; MODO=""
for a in "$@"; do
  case "$a" in
    --aplicar) APLICAR=1 ;;
    --reemplazar) REEMPLAZAR=1 ;;
    --rotar) ROTAR=1 ;;
    ensayo|aplicar|estado|activar|quitar) MODO="$a" ;;
    *) echo "opción desconocida: $a" >&2; exit 2 ;;
  esac
done

titulo() { printf '\n== %s\n' "$*"; }
remoto() { "${SSH[@]}" "bash -s" ; }   # el script va por stdin

# sqlcmd dentro del contenedor SQL, con sa (su clave nunca sale del contenedor). El SQL va por stdin.
SQLCMD_DENTRO='/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$MSSQL_SA_PASSWORD" -C -b -I -W -s"|"'
SQLCMD="docker exec -i $CONTENEDOR_SQL bash -c '$SQLCMD_DENTRO -i /dev/stdin'"
# Igual, sin encabezados (para leer un valor suelto).
SQLCMD1="docker exec -i $CONTENEDOR_SQL bash -c '$SQLCMD_DENTRO -h -1 -i /dev/stdin'"

case "$PASO" in
# ---------------------------------------------------------------------------------------------------------------------
revisar)
  titulo "Revisión de solo lectura del servidor $SERVIDOR para $DOMINIO"
  remoto <<EOF
ok() { echo "  ✔ \$*"; }; no() { echo "  ✘ \$*"; }; ojo() { echo "  ⚠ \$*"; }
for d in $DOMINIO $DOMINIOS_REDIRIGEN; do
  ip=\$(getent hosts \$d | awk '{print \$1}' | head -1)
  [ "\$ip" = "$SERVIDOR" ] && ok "DNS: \$d → \$ip" || no "DNS: \$d → \${ip:-no resuelve} (debe ser $SERVIDOR: registro A en Hostinger)"
done
mem=\$(free -m | awk '/Mem:/{print \$7}'); [ "\$mem" -gt 400 ] && ok "RAM disponible \${mem} MB" || ojo "RAM disponible \${mem} MB (poca para sumar producción)"
disco=\$(df -BG / | awk 'NR==2{gsub("G","",\$4); print \$4}'); [ "\$disco" -gt 10 ] && ok "Disco libre \${disco} GB" || ojo "Disco libre \${disco} GB"
for p in $PUERTO_API $PUERTO_FRONT; do ss -ltn "( sport = :\$p )" | grep -q LISTEN && ojo "puerto \$p ya en uso: \$(ss -ltnp "( sport = :\$p )" | tail -1 | awk '{print \$4, \$6}')" || ok "puerto \$p libre"; done
ed=\$(echo "SET NOCOUNT ON; SELECT CAST(SERVERPROPERTY('Edition') AS nvarchar(60));" | $SQLCMD1 2>/dev/null | tr -s ' ' | head -1)
echo "  · SQL Server: \$ed (el mismo de QA, decidido el 14/11/2026)"
echo "SET NOCOUNT ON; SELECT name COLLATE DATABASE_DEFAULT + ' (' + recovery_model_desc COLLATE DATABASE_DEFAULT + ')' FROM sys.databases WHERE name IN ('GaleriaQA','$BASE');" | $SQLCMD1 2>/dev/null | sed 's/^/  · base: /'
echo "SET NOCOUNT ON; SELECT CASE WHEN SUSER_ID('$LOGIN_SQL') IS NULL THEN 'falta el login $LOGIN_SQL' ELSE 'login $LOGIN_SQL creado (sysadmin=' + CAST(IS_SRVROLEMEMBER('sysadmin','$LOGIN_SQL') AS varchar(1)) + ')' END;" | $SQLCMD1 2>/dev/null | sed 's/^/  · /'
[ -f /root/.galeria-prod/cadena-conexion ] && ok "cadena de conexión guardada en /root/.galeria-prod/cadena-conexion" || ojo "sin /root/.galeria-prod/cadena-conexion (paso login)"
ult=\$(ls -1t /data/galeria/qa/backups/GaleriaQA_*.bak 2>/dev/null | head -1); [ -n "\$ult" ] && ok "último respaldo de QA: \$(basename "\$ult")" || no "no hay respaldo de GaleriaQA en el servidor"
[ -d $CARPETA_ARCHIVOS ] && ok "carpeta de archivos $CARPETA_ARCHIVOS" || ojo "falta $CARPETA_ARCHIVOS (paso carpetas)"
[ -d $CARPETA_RESPALDOS ] && ok "carpeta de respaldos $CARPETA_RESPALDOS" || ojo "falta $CARPETA_RESPALDOS (paso carpetas)"
[ -f /etc/nginx/sites-enabled/$DOMINIO ] && ok "sitio nginx de $DOMINIO" || ojo "falta el sitio nginx de $DOMINIO (paso nginx)"
[ -d /etc/letsencrypt/live/$DOMINIO ] && ok "certificado de $DOMINIO" || ojo "falta el certificado de $DOMINIO (paso certificado)"
systemctl is-active -q galeria-respaldo-prod-completo.timer 2>/dev/null && ok "respaldos de producción programados" || ojo "respaldos de producción sin programar (paso respaldos)"
docker ps --format '{{.Names}} {{.Image}}' | grep -E 'galeria(api|frontend)-prod' | sed 's/^/  · contenedor: /' || ojo "todavía no hay contenedores de producción (los crea el primer despliegue)"
if [ -f /var/run/reboot-required ]; then ojo "el servidor pide reinicio: ventana de mantenimiento antes del pase"
elif [ "\$(uname -r)" = 5.4.0-29-generic ]; then ojo "kernel 5.4.0-29 de 2020 (S-04): instalar el nuevo y reiniciar en una ventana de mantenimiento"
else ok "sin reinicio pendiente"; fi
echo "  · kernel \$(uname -r), \$(. /etc/os-release; echo \$PRETTY_NAME)"
EOF
  ;;
# ---------------------------------------------------------------------------------------------------------------------
carpetas)
  titulo "Carpetas de producción"
  echo "  $CARPETA_ARCHIVOS (root, 750): contratos firmados, fotos de galerías, documentos"
  echo "  $CARPETA_RESPALDOS (dueño 10001 = mssql del contenedor, 750): respaldos de GaleriaProd"
  [ $APLICAR = 1 ] || { echo "  (ensayo: agregar --aplicar)"; exit 0; }
  remoto <<EOF
set -e
mkdir -p $CARPETA_ARCHIVOS && chmod 750 $CARPETA_ARCHIVOS
mkdir -p $CARPETA_RESPALDOS && chown 10001:0 $CARPETA_RESPALDOS && chmod 750 $CARPETA_RESPALDOS
ls -ld $CARPETA_ARCHIVOS $CARPETA_RESPALDOS
EOF
  ;;
# ---------------------------------------------------------------------------------------------------------------------
base)
  titulo "Base $BASE desde el último respaldo de GaleriaQA"
  [ $APLICAR = 1 ] || {
    remoto <<EOF
ult=\$(ls -1t /data/galeria/qa/backups/GaleriaQA_*.bak 2>/dev/null | head -1)
echo "  respaldo a usar: \${ult:-NINGUNO}"
echo "SET NOCOUNT ON; SELECT CASE WHEN DB_ID('$BASE') IS NULL THEN '  $BASE no existe: se crea' ELSE '  $BASE YA EXISTE: solo con --reemplazar (y con la API de producción parada)' END;" | $SQLCMD1
EOF
    echo "  (ensayo: agregar --aplicar)"; exit 0; }
  remoto <<EOF
set -euo pipefail
ult=\$(ls -1t /data/galeria/qa/backups/GaleriaQA_*.bak | head -1); n=\$(basename "\$ult")
existe=\$(echo "SET NOCOUNT ON; SELECT CASE WHEN DB_ID('$BASE') IS NULL THEN 0 ELSE 1 END;" | $SQLCMD1 | head -1)
if [ "\$existe" = "1" ]; then
  [ $REEMPLAZAR = 1 ] || { echo "  $BASE ya existe: usar --reemplazar"; exit 1; }
  docker ps --format '{{.Names}}' | grep -qx galeriaapi-prod && { echo "  la API de producción está corriendo: pararla antes de reemplazar la base"; exit 1; }
fi
# Nombres lógicos de los archivos del respaldo (QA se armó desde una copia de dev: GaleriaDev y GaleriaDev_log).
logicos=\$(echo "SET NOCOUNT ON; RESTORE FILELISTONLY FROM DISK = N'/var/opt/mssql/backups/\$n';" | $SQLCMD1 | awk -F'|' 'NF>2{print \$1":"\$3}')
datos=\$(echo "\$logicos" | awk -F: '\$2=="D"{print \$1}' | head -1); registro=\$(echo "\$logicos" | awk -F: '\$2=="L"{print \$1}' | head -1)
echo "  restaurando \$n (archivos \$datos / \$registro) como $BASE"
$SQLCMD >/dev/null <<SQL
RESTORE DATABASE [$BASE] FROM DISK = N'/var/opt/mssql/backups/\$n'
  WITH MOVE N'\$datos' TO N'/var/opt/mssql/data/$BASE.mdf', MOVE N'\$registro' TO N'/var/opt/mssql/data/${BASE}_log.ldf',
       REPLACE, CHECKSUM, STATS = 25;
GO
ALTER DATABASE [$BASE] MODIFY FILE (NAME = N'\$datos', NEWNAME = N'$BASE');
ALTER DATABASE [$BASE] MODIFY FILE (NAME = N'\$registro', NEWNAME = N'${BASE}_log');
ALTER DATABASE [$BASE] SET RECOVERY FULL;
GO
SQL
echo "SET NOCOUNT ON; SELECT name, state_desc, recovery_model_desc FROM sys.databases WHERE name = '$BASE';" | $SQLCMD
EOF
  ;;
# ---------------------------------------------------------------------------------------------------------------------
arranque)
  [ -n "$MODO" ] || { echo "uso: pase.sh arranque ensayo|aplicar" >&2; exit 2; }
  titulo "arranque_desde_cero.sql en $BASE ($MODO)"
  [ -f "$SQL_ARRANQUE" ] || { echo "no está $SQL_ARRANQUE (repo del Backend al lado de Infra)" >&2; exit 1; }
  # Con MSYS_NO_PATHCONV=1 Git Bash no convierte /d/... para Python (de Windows): se le pasa la ruta de Windows.
  W() { command -v cygpath >/dev/null && cygpath -w "$1" || printf '%s' "$1"; }
  python "$(W "$AQUI/parametros_arranque.py")" "$(W "$AQUI/produccion.conf")" "$(W "$SQL_ARRANQUE")" "$MODO" \
    | "${SSH[@]}" "docker exec -i $CONTENEDOR_SQL bash -c '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P \"\$MSSQL_SA_PASSWORD\" -C -b -I -W -s\"|\" -d $BASE -i /dev/stdin'"
  ;;
# ---------------------------------------------------------------------------------------------------------------------
login|login-qa)
  if [ "$PASO" = login ]; then B=$BASE; L=$LOGIN_SQL; DIRC=/root/.galeria-prod; SECRETO=DB_CONNECTION_STRING_PROD
  else B=GaleriaQA; L=galeria_qa; DIRC=/root/.galeria-qa; SECRETO=DB_CONNECTION_STRING_RELEASE; fi
  titulo "Login SQL $L (db_owner solo de $B + VIEW SERVER STATE)"
  echo "  La clave se genera en el servidor y queda, con la cadena de conexión completa, en $DIRC/cadena-conexion (600)."
  echo "  Después: copiarla al secreto $SECRETO de GitHub (LEEME.md) sin pegarla en ningún chat."
  [ $APLICAR = 1 ] || { echo "  (ensayo: agregar --aplicar)"; exit 0; }
  remoto <<EOF
set -euo pipefail
existe=\$(echo "SET NOCOUNT ON; SELECT CASE WHEN SUSER_ID('$L') IS NULL THEN 0 ELSE 1 END;" | $SQLCMD1 | head -1)
if [ "\$existe" = "1" ] && [ $ROTAR = 0 ]; then echo "  el login $L ya existe (para cambiarle la clave: --rotar)"; exit 0; fi
echo "SET NOCOUNT ON; IF DB_ID('$B') IS NULL RAISERROR('falta la base $B', 16, 1);" | $SQLCMD >/dev/null
CLAVE="\$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40)Aa1#"
mkdir -p $DIRC && chmod 700 $DIRC
if [ "\$existe" = "1" ]; then
  printf "ALTER LOGIN [$L] WITH PASSWORD = N'%s';\n" "\$CLAVE" | $SQLCMD >/dev/null
else
  printf "CREATE LOGIN [$L] WITH PASSWORD = N'%s', CHECK_POLICY = ON, DEFAULT_DATABASE = [$B];\nGRANT VIEW SERVER STATE TO [$L];\nGO\nUSE [$B];\nIF USER_ID('$L') IS NOT NULL DROP USER [$L];\nCREATE USER [$L] FOR LOGIN [$L];\nALTER ROLE db_owner ADD MEMBER [$L];\n" "\$CLAVE" | $SQLCMD >/dev/null
fi
# La API llega al SQL por la IP del propio servidor (como QA); el tráfico no pasa por eth0, el firewall no la frena.
printf 'Server=%s,1433;Database=%s;User Id=%s;Password=%s;TrustServerCertificate=True;Encrypt=True\n' "$SERVIDOR" "$B" "$L" "\$CLAVE" > $DIRC/cadena-conexion
chmod 600 $DIRC/cadena-conexion; unset CLAVE
echo "SET NOCOUNT ON; SELECT name, IS_SRVROLEMEMBER('sysadmin', name) AS sysadmin, default_database_name FROM sys.server_principals WHERE name = '$L';" | $SQLCMD
echo "  ✔ cadena guardada en $DIRC/cadena-conexion"
EOF
  ;;
# ---------------------------------------------------------------------------------------------------------------------
nginx)
  titulo "Sitio nginx de $DOMINIO → 127.0.0.1:$PUERTO_FRONT (app) y 127.0.0.1:$PUERTO_API (/api/)"
  REDIRIGEN="${DOMINIOS_REDIRIGEN:-}"
  SITIO=$(sed -e "s/__DOMINIO__/$DOMINIO/g" -e "s/__PUERTO_API__/$PUERTO_API/g" -e "s/__PUERTO_FRONT__/$PUERTO_FRONT/g" "$AQUI/servidor/sitio-nginx.conf.plantilla")
  # Sin nombres que redirigen, fuera el bloque de la redirección (va entre las marcas «redirigen»).
  if [ -n "$REDIRIGEN" ]; then SITIO=$(printf '%s\n' "$SITIO" | sed "s/__REDIRIGEN__/$REDIRIGEN/g" | grep -v '# redirigen:')
  else SITIO=$(printf '%s\n' "$SITIO" | sed '/# redirigen: desde/,/# redirigen: hasta/d'); fi
  if [ $APLICAR = 0 ]; then echo "$SITIO" | sed 's/^/  | /'; echo "  (ensayo: agregar --aplicar)"; exit 0; fi
  { echo "set -euo pipefail"
    echo "for d in $DOMINIO $REDIRIGEN; do ip=\$(getent hosts \$d | awk '{print \$1}' | head -1); [ \"\$ip\" = \"$SERVIDOR\" ] || { echo \"  ✘ \$d no apunta a $SERVIDOR (\$ip)\"; exit 1; }; done"
    echo "[ -f /etc/nginx/sites-available/$DOMINIO ] && cp /etc/nginx/sites-available/$DOMINIO /root/nginx-$DOMINIO.antes-\$(date +%Y%m%d%H%M)"
    echo "cat > /etc/nginx/sites-available/$DOMINIO <<'SITIO'"; echo "$SITIO"; echo "SITIO"
    echo "ln -sf /etc/nginx/sites-available/$DOMINIO /etc/nginx/sites-enabled/$DOMINIO"
    echo "if nginx -t 2>&1 | tail -2; then systemctl reload nginx && echo '  ✔ nginx recargado'; else rm -f /etc/nginx/sites-enabled/$DOMINIO; echo '  ✘ nginx -t falló: sitio desactivado'; exit 1; fi"
  } | remoto
  ;;
# ---------------------------------------------------------------------------------------------------------------------
certificado)
  titulo "Certificado de Let's Encrypt para $DOMINIO"
  echo "  certbot --nginx con la cuenta que ya usa el servidor (la de qa.arrendandogamarra.com); el filtro por país se abre"
  echo "  unos minutos para que Let's Encrypt valide (galeria-geo acme) y se cierra solo. Renovación: automática, como QA."
  [ $APLICAR = 1 ] || { echo "  (ensayo: agregar --aplicar)"; exit 0; }
  # -tt: sin terminal, certbot espera un rato al azar (hasta ~8 min) antes de pedir el certificado.
  NOMBRES="-d $DOMINIO"; for d in ${DOMINIOS_REDIRIGEN:-}; do NOMBRES="$NOMBRES -d $d"; done
  ssh -tt -o BatchMode=yes -o ConnectTimeout=20 "root@$SERVIDOR" "galeria-geo acme abrir; certbot --nginx $NOMBRES --cert-name $DOMINIO --redirect --non-interactive --keep-until-expiring; r=\$?; galeria-geo acme cerrar; nginx -t && systemctl reload nginx; exit \$r"
  ;;
# ---------------------------------------------------------------------------------------------------------------------
firewall)
  titulo "Puertos de producción en la lista de cerrados ($PUERTO_API, $PUERTO_FRONT)"
  echo "  Los contenedores ya escuchan solo en 127.0.0.1; esto es una segunda barrera por si alguien los publica en 0.0.0.0."
  [ $APLICAR = 1 ] || { echo "  (ensayo: agregar --aplicar)"; exit 0; }
  remoto <<EOF
set -e
for p in $PUERTO_API $PUERTO_FRONT; do
  grep -qE "^\$p\b" /etc/galeria-firewall/puertos-cerrados || galeria-firewall.sh cerrar \$p
done
grep -E "^($PUERTO_API|$PUERTO_FRONT)\b" /etc/galeria-firewall/puertos-cerrados
EOF
  ;;
# ---------------------------------------------------------------------------------------------------------------------
respaldos)
  titulo "Respaldos de producción en el servidor"
  echo "  /usr/local/sbin/galeria-respaldo-prod.sh + temporizadores: completo 02:30 cada noche y registro cada 30 min."
  echo "  En la PC: Infra/produccion/instalar-tarea-prod.ps1 (baja uno por día a D:\\Respaldos\\GaleriaProd, 90 días)."
  [ $APLICAR = 1 ] || { echo "  (ensayo: agregar --aplicar)"; exit 0; }
  scp -q -o BatchMode=yes "$AQUI/servidor/galeria-respaldo-prod.sh" "root@$SERVIDOR:/usr/local/sbin/galeria-respaldo-prod.sh"
  scp -q -o BatchMode=yes "$AQUI"/servidor/galeria-respaldo-prod-*.service "$AQUI"/servidor/galeria-respaldo-prod-*.timer "root@$SERVIDOR:/etc/systemd/system/"
  remoto <<EOF
set -e
sed -i 's/\r$//' /usr/local/sbin/galeria-respaldo-prod.sh /etc/systemd/system/galeria-respaldo-prod-*
chmod 700 /usr/local/sbin/galeria-respaldo-prod.sh
sed -i "s/^Environment=RETENCION_DIAS=.*/Environment=RETENCION_DIAS=$RETENCION_DIAS/" /etc/systemd/system/galeria-respaldo-prod-completo.service
systemctl daemon-reload
echo "  respaldo de prueba:"; /usr/local/sbin/galeria-respaldo-prod.sh completo | sed 's/^/    /'
systemctl enable --now galeria-respaldo-prod-completo.timer galeria-respaldo-prod-log.timer
systemctl list-timers 'galeria-respaldo-prod-*' --no-pager | head -4
EOF
  ;;
# ---------------------------------------------------------------------------------------------------------------------
construccion)
  # Cartel «en construcción» (pedido del 26/11/2026: producción publicada, pero que nadie pueda ingresar todavía).
  # Va en nginx: no toca los contenedores ni la base, y se quita en segundos. Detalle en servidor/galeria-construccion.conf.
  SNIP=/etc/nginx/snippets/galeria-construccion.conf
  SITIO=/etc/nginx/sites-available/$DOMINIO
  case "${MODO:-estado}" in
  estado)
    titulo "Modo «en construcción» de $DOMINIO (solo lectura)"
    remoto <<EOF
[ -f $SNIP ] && echo "  · ACTIVO: el dominio muestra el cartel y nadie puede ingresar" || echo "  · apagado: el sitio funciona normal"
grep -q 'galeria-construccion' $SITIO && echo "  · el sitio incluye el fragmento" || echo "  · el sitio todavía no incluye el fragmento (lo agrega «activar»)"
echo "  · https://$DOMINIO/ → \$(curl -s -o /dev/null -w '%{http_code}' https://$DOMINIO/) · /api/auth/verify → \$(curl -s -o /dev/null -w '%{http_code}' https://$DOMINIO/api/auth/verify)"
EOF
    ;;
  activar)
    titulo "Activar «en construcción» en $DOMINIO: el cartel en todas las páginas y la API en 503"
    echo "  Cartel:    servidor/construccion/index.html → /var/www/galeria-construccion/index.html"
    echo "  Fragmento: servidor/galeria-construccion.conf → $SNIP"
    echo "  Sitio:     «include snippets/galeria-construccion*.conf;» después de los bloqueos, si falta (respaldo en /root)."
    echo "  Los contenedores siguen corriendo; los despliegues de master siguen funcionando (comprueban por 127.0.0.1)."
    [ $APLICAR = 1 ] || { echo "  (ensayo: agregar --aplicar)"; exit 0; }
    "${SSH[@]}" "mkdir -p /var/www/galeria-construccion"
    scp -q -o BatchMode=yes "$AQUI/servidor/construccion/index.html" "root@$SERVIDOR:/var/www/galeria-construccion/index.html"
    scp -q -o BatchMode=yes "$AQUI/servidor/galeria-construccion.conf" "root@$SERVIDOR:$SNIP.nuevo"
    remoto <<EOF
set -e
chmod 644 /var/www/galeria-construccion/index.html
if ! grep -q 'galeria-construccion' $SITIO; then
  cp $SITIO /root/nginx-$DOMINIO.antes-construccion-\$(date +%Y%m%d%H%M)
  # Solo en el primer bloque server (el del dominio, con su 443): el de www. solo redirige al dominio.
  sed -i '0,/include snippets\/galeria-bloqueos\*\.conf;/s//include snippets\/galeria-bloqueos*.conf;\n    # Modo «en construcción» (pase.sh construccion): solo actúa si existe snippets\/galeria-construccion.conf.\n    include snippets\/galeria-construccion*.conf;/' $SITIO
  echo "  ✔ el sitio incluye el fragmento"
fi
mv $SNIP.nuevo $SNIP
if nginx -t 2>/dev/null; then systemctl reload nginx; echo "  ✔ activo: nginx recargado"
else nginx -t 2>&1 | tail -3; rm -f $SNIP; echo "  ✘ nginx -t falló: se quitó el fragmento y el sitio sigue como estaba"; exit 1; fi
EOF
    ;;
  quitar)
    titulo "Quitar «en construcción» de $DOMINIO: la aplicación vuelve a atender"
    [ $APLICAR = 1 ] || { echo "  (ensayo: agregar --aplicar)"; exit 0; }
    remoto <<EOF
set -e
[ -f $SNIP ] || { echo "  · ya estaba apagado"; exit 0; }
mv $SNIP /root/galeria-construccion.conf.quitado-\$(date +%Y%m%d%H%M)
if nginx -t 2>/dev/null; then systemctl reload nginx; echo "  ✔ quitado: nginx recargado, la aplicación vuelve a responder"
else nginx -t 2>&1 | tail -3; echo "  ✘ nginx -t falló"; exit 1; fi
EOF
    ;;
  *) echo "uso: pase.sh construccion [estado|activar|quitar] [--aplicar]" >&2; exit 2 ;;
  esac
  ;;
# ---------------------------------------------------------------------------------------------------------------------
verificar)
  titulo "Verificación de producción ($DOMINIO), solo lectura"
  remoto <<EOF
ok() { echo "  ✔ \$*"; }; no() { echo "  ✘ \$*"; }
for c in galeriaapi-prod galeriafrontend-prod; do
  img=\$(docker inspect \$c -f '{{.Config.Image}} rev={{index .Config.Labels "org.opencontainers.image.revision"}} {{.State.Status}}' 2>/dev/null) && ok "\$c: \$img" || no "\$c no existe"
  docker port \$c 2>/dev/null | grep -q '0.0.0.0' && no "\$c publicado en 0.0.0.0" || true
done
docker inspect galeriaapi-prod -f '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | grep -E '^(ASPNETCORE_ENVIRONMENT|Cors__AllowedOrigins__[0-9]+|Seguridad__SuperAdminsPermitidos)=' | sed 's/^/  · /'
docker logs galeriaapi-prod 2>&1 | grep -q 'Esquema al d' && ok "la API dejó el esquema al día" || no "la API no anotó «Esquema al día»"
if [ -f /etc/nginx/snippets/galeria-construccion.conf ]; then
  # Modo «en construcción» (pase.sh construccion): el dominio muestra el cartel y la API no atiende por fuera;
  # por dentro (127.0.0.1) la aplicación tiene que seguir viva, lista para abrir.
  echo "  ⚠ MODO EN CONSTRUCCIÓN activo: nadie puede ingresar (para abrir: pase.sh construccion quitar --aplicar)"
  c=\$(curl -s -o /tmp/cartel.html -w '%{http_code}' https://$DOMINIO/); [ "\$c" = 503 ] && grep -q 'En construcción' /tmp/cartel.html && ok "https://$DOMINIO → 503 con el cartel" || no "https://$DOMINIO → \$c (se esperaba el cartel con 503)"
  c=\$(curl -s -o /tmp/cartel.html -w '%{http_code}' https://$DOMINIO/login); [ "\$c" = 503 ] && grep -q 'En construcción' /tmp/cartel.html && ok "cualquier ruta (/login) → el cartel" || no "/login → \$c"
  rm -f /tmp/cartel.html
  c=\$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{}' https://$DOMINIO/api/auth/login); [ "\$c" = 503 ] && ok "https://$DOMINIO/api/auth/login → 503 (no se puede ingresar)" || no "/api/auth/login → \$c"
  c=\$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PUERTO_API/api/auth/verify); [ "\$c" = 401 ] && ok "por dentro, la API responde (401 sin sesión)" || no "por dentro, la API → \$c"
  c=\$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PUERTO_FRONT/); [ "\$c" = 200 ] && ok "por dentro, el front responde (200)" || no "por dentro, el front → \$c"
  CORS_URL=http://127.0.0.1:$PUERTO_API/api/auth/login
else
  c=\$(curl -s -o /dev/null -w '%{http_code}' https://$DOMINIO/); [ "\$c" = 200 ] && ok "https://$DOMINIO → 200" || no "https://$DOMINIO → \$c"
  c=\$(curl -s -o /dev/null -w '%{http_code}' https://$DOMINIO/api/auth/verify); [ "\$c" = 401 ] && ok "https://$DOMINIO/api/auth/verify → 401 (pide sesión)" || no "/api/auth/verify → \$c"
  CORS_URL=https://$DOMINIO/api/auth/login
fi
c=\$(curl -s -o /dev/null -w '%{http_code}' http://$DOMINIO/); [ "\$c" = 301 ] && ok "http → https (301)" || no "http://$DOMINIO → \$c"
for d in ${DOMINIOS_REDIRIGEN:-}; do
  r=\$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' https://\$d/); case "\$r" in "301 https://$DOMINIO/"*) ok "https://\$d → https://$DOMINIO (301)";; *) no "https://\$d → \$r";; esac
done
h=\$(curl -sI https://$DOMINIO/); for x in Strict-Transport-Security X-Frame-Options X-Content-Type-Options Referrer-Policy; do echo "\$h" | grep -qi "^\$x:" && ok "cabecera \$x" || no "falta la cabecera \$x"; done
o=\$(curl -s -o /dev/null -D - -X OPTIONS -H "Origin: https://$DOMINIO" -H 'Access-Control-Request-Method: POST' \$CORS_URL | grep -i '^access-control-allow-origin' | tr -d '\r'); [ -n "\$o" ] && ok "CORS acepta https://$DOMINIO" || no "CORS no acepta https://$DOMINIO"
o=\$(curl -s -o /dev/null -D - -X OPTIONS -H 'Origin: http://localhost:5173' -H 'Access-Control-Request-Method: POST' \$CORS_URL | grep -ci '^access-control-allow-origin'); [ "\$o" = 0 ] && ok "CORS rechaza localhost" || no "CORS acepta localhost"
grep -lE 'qa\.arrendandogamarra|localhost:5094' <(docker exec galeriafrontend-prod sh -c 'cat /usr/share/nginx/html/assets/*.js') >/dev/null 2>&1 && no "el front apunta a QA o a localhost" || ok "el front no apunta a QA ni a localhost"
exp=\$(echo | openssl s_client -servername $DOMINIO -connect $DOMINIO:443 2>/dev/null | openssl x509 -noout -enddate | cut -d= -f2); [ -n "\$exp" ] && ok "certificado vence: \$exp" || no "sin certificado"
echo "SET NOCOUNT ON; SELECT recovery_model_desc FROM sys.databases WHERE name='$BASE'; SELECT IS_SRVROLEMEMBER('sysadmin','$LOGIN_SQL');" | $SQLCMD1 | tr -s ' \n' ' ' | sed 's/^/  · recuperación y sysadmin del login: /'; echo
s=\$(echo "SET NOCOUNT ON; SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE login_name = 'sa' AND database_id = DB_ID('$BASE') AND program_name NOT LIKE 'SQLCMD%';" | $SQLCMD1 | head -1); [ "\$s" = 0 ] && ok "nadie usa $BASE con sa" || no "\$s sesiones con sa en $BASE"
ult=\$(ls -1t $CARPETA_RESPALDOS/${BASE}_*.bak 2>/dev/null | head -1); [ -n "\$ult" ] && ok "último respaldo completo: \$(basename \$ult)" || no "sin respaldos de $BASE"
lg=\$(ls -1t $CARPETA_RESPALDOS/${BASE}_log_*.trn 2>/dev/null | head -1); [ -n "\$lg" ] && ok "último registro: \$(basename \$lg)" || echo "  · todavía sin respaldos del registro"
free -m | awk '/Mem:/{print "  · RAM disponible: " \$7 " MB"}'
docker stats --no-stream --format '  · {{.Name}} {{.MemUsage}}' | grep -E 'galeria'
EOF
  ;;
*)
  sed -n '3,20p' "$0"; exit 2 ;;
esac
