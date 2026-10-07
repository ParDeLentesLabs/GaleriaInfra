#!/bin/bash
# Firewall de Galería (v2, 02/10/2026; v3, 03/10/2026) — los puertos internos solo atienden a las IP de la
# lista, y los «solo del servidor» (la base de datos) no atienden a ninguna IP de afuera.
#
# Uso:
#   galeria-firewall.sh                  aplica las reglas (lo corre galeria-firewall.service al arrancar)
#   galeria-firewall.sh permitir <ip>    agrega una IP marcada «auto» (se guardan las 2 últimas) y aplica
#   galeria-firewall.sh cerrar <puerto>  agrega un puerto a la lista de cerrados y aplica
#   galeria-firewall.sh abrir <puerto>   lo saca de la lista (vuelve a quedar abierto a internet) y aplica
#   galeria-firewall.sh solo <puerto>    lo deja solo para el servidor: cerrado también a las IP permitidas
#   galeria-firewall.sh compartir <puerto>  lo vuelve a abrir a las IP permitidas (sigue cerrado a internet)
#   galeria-firewall.sh estado           muestra las listas, las reglas y lo descartado por puerto
#
# Listas en /etc/galeria-firewall/:
#   permitidos        una IP o rango por línea, «#» para comentarios. Las líneas sin «# auto» son
#                     permanentes; las «# auto» las agrega permitir-mi-ip.ps1 desde la PC de desarrollo,
#                     cuya IP pública cambia, y solo se conservan las dos más recientes.
#   puertos-cerrados  un puerto por línea con su comentario. Quedan abiertos a internet solo los que no
#                     estén aquí (22 SSH, 80 y 443 nginx).
#   solo-servidor     (v3) puertos de puertos-cerrados que tampoco atienden a las IP permitidas: el 1433. A la
#                     base llegan solo las aplicaciones del propio servidor y, desde la PC de desarrollo, el
#                     túnel SSH (tunel-sql.ps1), que entra por el 22 con la llave de esa PC.
#
# Por qué así: Docker publica los puertos con DNAT, así que ese tráfico pasa por FORWARD y no por INPUT
# (ufw no lo ve). Se filtra en DOCKER-USER, que Docker no toca, y solo lo que entra por la interfaz
# pública: nginx y las APIs llegan a los contenedores por dentro del servidor y siguen funcionando igual.
# Lo descartado se anota en el registro del kernel con el prefijo «GALERIA-BLOQUEO P=<puerto>» (como
# máximo 6 por minuto por IP) para el monitor de seguridad.
set -u

DIR=/etc/galeria-firewall
LISTA=$DIR/permitidos
PUERTOS=$DIR/puertos-cerrados
SOLO=$DIR/solo-servidor
CADENA=GALERIA-CERRADOS
VIEJA=GALERIA-SQL
EXT=$(ip -o -4 route show to default | awk '{print $5; exit}')

lista_puertos() { sed -e 's/#.*//' "$PUERTOS" 2>/dev/null | tr -s ' \t' '\n' | grep -E '^[0-9]{1,5}$' | sort -un; }
lista_solo() { sed -e 's/#.*//' "$SOLO" 2>/dev/null | tr -s ' \t' '\n' | grep -E '^[0-9]{1,5}$' | sort -un; }

# Anota (como máximo 6 por minuto por IP) y descarta lo que llega de afuera a un puerto.
descartar() {
  local p=$1 nombre=$2
  iptables -A "$CADENA" -p tcp -m conntrack --ctorigdstport "$p" --ctdir ORIGINAL --ctstate NEW \
    -m hashlimit --hashlimit-upto 6/min --hashlimit-burst 6 --hashlimit-mode srcip --hashlimit-name "$nombre" \
    -m limit --limit 120/min --limit-burst 120 \
    -j LOG --log-prefix "GALERIA-BLOQUEO P=$p " --log-level 4
  iptables -A "$CADENA" -p tcp -m conntrack --ctorigdstport "$p" --ctdir ORIGINAL -j DROP
}

migrar_v1() {
  # La v1 (02/10/2026, mañana) solo cerraba el 1433 con la cadena GALERIA-SQL y la lista sql-permitidos.
  if [ -f "$DIR/sql-permitidos" ] && [ ! -L "$DIR/sql-permitidos" ] && [ ! -f "$LISTA" ]; then
    mv "$DIR/sql-permitidos" "$LISTA" && ln -s permitidos "$DIR/sql-permitidos"
  fi
  while iptables -D DOCKER-USER -i "$EXT" -p tcp -m conntrack --ctorigdstport 1433 --ctdir ORIGINAL -j "$VIEJA" 2>/dev/null; do :; done
  while iptables -D INPUT -i "$EXT" -p tcp --dport 1433 -j "$VIEJA" 2>/dev/null; do :; done
  iptables -F "$VIEJA" 2>/dev/null && iptables -X "$VIEJA" 2>/dev/null
  return 0
}

aplicar() {
  mkdir -p "$DIR"
  [ -f "$LISTA" ] || [ -f "$DIR/sql-permitidos" ] || touch "$LISTA"
  [ -f "$PUERTOS" ] || echo "1433  # SQL Server" > "$PUERTOS"
  migrar_v1
  [ -f "$LISTA" ] || touch "$LISTA"
  local abiertos; abiertos=" $(lista_puertos | tr '\n' ' ') "

  iptables -N "$CADENA" 2>/dev/null || true
  iptables -F "$CADENA"
  # v3: los puertos solo del servidor se descartan antes de mirar las IP permitidas (ninguna IP de afuera entra).
  for p in $(lista_solo); do
    case "$abiertos" in
      *" $p "*) descartar "$p" "gals$p" ;;
      *) echo "aviso: el $p está en solo-servidor pero no en puertos-cerrados: no se engancha (agregarlo con «cerrar»)" ;;
    esac
  done
  while IFS= read -r linea || [ -n "$linea" ]; do
    ip=$(printf '%s' "${linea%%#*}" | tr -d '[:space:]')
    [ -n "$ip" ] && iptables -A "$CADENA" -s "$ip" -j RETURN
  done < "$LISTA"
  for p in $abiertos; do
    descartar "$p" "gal$p"
  done
  iptables -A "$CADENA" -j DROP

  # Enganches: los puertos publicados por Docker pasan por DOCKER-USER; los de procesos del propio
  # servidor (p. ej. nginx en el 3001 de dev), por INPUT. Primero se quitan los de puertos que salieron
  # de la lista, si no seguirían cerrados por el DROP final de la cadena.
  iptables -N DOCKER-USER 2>/dev/null || true
  iptables -S DOCKER-USER | grep -- "-j $CADENA" | while read -r regla; do
    p=$(printf '%s' "$regla" | grep -o -E -- '--ctorigdstport [0-9]+' | awk '{print $2}')
    case "$abiertos" in *" $p "*) ;; *) iptables -D DOCKER-USER ${regla#-A DOCKER-USER } ;; esac
  done
  iptables -S INPUT | grep -- "-j $CADENA" | while read -r regla; do
    p=$(printf '%s' "$regla" | grep -o -E -- '--dport [0-9]+' | awk '{print $2}')
    case "$abiertos" in *" $p "*) ;; *) iptables -D INPUT ${regla#-A INPUT } ;; esac
  done
  for p in $abiertos; do
    iptables -C DOCKER-USER -i "$EXT" -p tcp -m conntrack --ctorigdstport "$p" --ctdir ORIGINAL -j "$CADENA" 2>/dev/null \
      || iptables -I DOCKER-USER 1 -i "$EXT" -p tcp -m conntrack --ctorigdstport "$p" --ctdir ORIGINAL -j "$CADENA"
    iptables -C INPUT -i "$EXT" -p tcp --dport "$p" -j "$CADENA" 2>/dev/null \
      || iptables -I INPUT 1 -i "$EXT" -p tcp --dport "$p" -j "$CADENA"
  done

  echo "firewall aplicado en $EXT: $(lista_puertos | wc -l) puertos cerrados ($(lista_puertos | tr '\n' ' '| sed 's/ $//')), $(grep -c -v -E '^[[:space:]]*(#|$)' "$LISTA") IP permitidas, solo del servidor: $(lista_solo | tr '\n' ' ' | sed 's/ $//')"
}

solo() {
  local p="${1:-}" nota="${2:-}"
  [[ "$p" =~ ^[0-9]{1,5}$ ]] || { echo "puerto no válido: '$p'"; exit 1; }
  lista_puertos | grep -qx "$p" || echo "$p  # ${nota:-cerrado el $(date +%F)}" >> "$PUERTOS"
  if lista_solo | grep -qx "$p"; then echo "ya era solo del servidor: $p"; else echo "$p  # ${nota:-solo del servidor desde el $(date +%F)}" >> "$SOLO"; fi
  aplicar
}

compartir() {
  local p="${1:-}"
  [[ "$p" =~ ^[0-9]{1,5}$ ]] || { echo "puerto no válido: '$p'"; exit 1; }
  [ -f "$SOLO" ] && sed -i -E "/^[[:space:]]*$p([[:space:]#]|$)/d" "$SOLO"
  aplicar
}

permitir() {
  local ip="${1:-}"
  if ! [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; then
    echo "IP no válida: '$ip'"; exit 1
  fi
  mkdir -p "$DIR"; migrar_v1; [ -f "$LISTA" ] || touch "$LISTA"
  if grep -q -E "^${ip//./\\.}([[:space:]#]|$)" "$LISTA"; then
    echo "ya estaba: $ip"
  else
    echo "$ip # auto $(date +%F)" >> "$LISTA"
    local tmp; tmp=$(mktemp)
    grep -v "# auto" "$LISTA" > "$tmp"
    grep "# auto" "$LISTA" | tail -2 >> "$tmp"
    cat "$tmp" > "$LISTA"; rm -f "$tmp"
    echo "agregada: $ip"
  fi
  aplicar
}

cerrar() {
  local p="${1:-}" nota="${2:-}"
  [[ "$p" =~ ^[0-9]{1,5}$ ]] || { echo "puerto no válido: '$p'"; exit 1; }
  if lista_puertos | grep -qx "$p"; then echo "ya estaba cerrado: $p"; else echo "$p  # ${nota:-cerrado el $(date +%F)}" >> "$PUERTOS"; fi
  aplicar
}

abrir() {
  local p="${1:-}"
  [[ "$p" =~ ^[0-9]{1,5}$ ]] || { echo "puerto no válido: '$p'"; exit 1; }
  sed -i -E "/^[[:space:]]*$p([[:space:]#]|$)/d" "$PUERTOS"
  aplicar
}

estado() {
  echo "-- IP permitidas ($LISTA)"; cat "$LISTA" 2>/dev/null
  echo "-- puertos cerrados a internet ($PUERTOS)"; cat "$PUERTOS" 2>/dev/null
  echo "-- solo del servidor, cerrados también a las IP permitidas ($SOLO)"; cat "$SOLO" 2>/dev/null
  echo "-- descartado por puerto desde que se aplicó (paquetes; un puerto solo del servidor aparece dos veces: la primera regla cuenta lo de todos)"
  iptables -L "$CADENA" -v -n -x 2>/dev/null | awk '$3 == "DROP" && /ctorigdstport/ {for (i = 1; i <= NF; i++) if ($i == "ctorigdstport") print "   " $(i + 1) ": " $1}'
  echo "-- enganches: $(iptables -S DOCKER-USER 2>/dev/null | grep -c -- "-j $CADENA") en DOCKER-USER, $(iptables -S INPUT 2>/dev/null | grep -c -- "-j $CADENA") en INPUT"
}

case "${1:-aplicar}" in
  aplicar)  aplicar ;;
  permitir) permitir "${2:-}" ;;
  cerrar)   cerrar "${2:-}" "${3:-}" ;;
  abrir)    abrir "${2:-}" ;;
  solo)     solo "${2:-}" "${3:-}" ;;
  compartir) compartir "${2:-}" ;;
  estado)   estado ;;
  *) echo "uso: $0 [aplicar|permitir <ip>|cerrar <puerto> [nota]|abrir <puerto>|solo <puerto> [nota]|compartir <puerto>|estado]"; exit 1 ;;
esac
