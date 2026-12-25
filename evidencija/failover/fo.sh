#!/bin/bash
# Evidencija – Ausfall-Server (Failover) zwischen zwei Home-Assistant-Standorten.
# Gleiche Adresse (evidencija.<tailnet>.ts.net), zwei Server, immer nur EINER online.
#
#   fo.sh daemon            Hauptschleife (startet aus run.sh)
#   fo.sh <befehl> [...]    einzelne Aktionen (von api.php aufgerufen)
#
# Rollen:  aktivan  = betreibt die Evidencija-Adresse
#          pripravan = Standby, holt Kopien, übernimmt bei Ausfall
# Grundsatz: „wer läuft, bleibt“ – kein automatisches Zurückschalten.

set -u
OPT=/data/options.json
opt() { jq -r "$1 // empty" "$OPT" 2>/dev/null; }

FO=/data/failover
RUN=/run/fo
WARTUNG=/run/evidencija/wartung
CTLSOCK=/var/run/tailscale/ctl.sock
EVSOCK=/var/run/tailscale/tailscaled.sock
PROXY=http://127.0.0.1:1055
LOCK=$RUN/lock

GRACE=300          # Sekunden ohne Partner + ohne Adresse, bis übernommen wird
GRACE_HART=900     # wenn Tailscale den Knoten noch als „online“ meldet
GRACE_GEPLANT=1800 # nach angekündigtem Neustart des Partners
SYNC_STUNDEN="03 11 19"

# Öffentliche Seite antwortet nicht, obwohl beide Server laufen (z. B. Funnel-Freigabe weg):
SEITE_STUFE1=90        # aktiver Server: Funnel-Freigabe neu setzen
SEITE_STUFE2=180       # aktiver Server: Evidencija-Knoten neu starten …
SEITE_WIEDERHOLEN=600  # … höchstens alle 10 min
SEITE_WECHSEL=360      # Standby: geplanter Wechsel (mit frischer Kopie) …
SEITE_PARTNER=300      # … wenn der aktive Server die Seite selbst auch so lange nicht erreicht
SEITE_MELDUNG=420      # Meldung „Seite nicht erreichbar“
SEITE_VERSUCHE=3       # so viele automatische Wechsel-Versuche je Ausfall …
SEITE_PAUSE=900        # … mit dieser Pause dazwischen
AUTO_SPERRE=21600      # nach automatischem Wechsel 6 h kein automatisches Zurück (kein Ping-Pong)
PREDAJA_MAX=1200       # länger dauert kein Wechsel – danach gilt er als abgebrochen

LOK=$(opt '.failover_lokacija' | tr '[:lower:]' '[:upper:]')
PARTNER=$(opt '.failover_partner')
NOTIFY=$(opt '.failover_obavijest')
CTL_HOST="evidencija-ctl-$(echo "$LOK" | tr '[:upper:]' '[:lower:]')"
EV_HOST=$(opt '.tailscale_hostname'); [ -z "$EV_HOST" ] && EV_HOST=evidencija

mkdir -p "$FO" "$RUN" /run/evidencija /var/run/tailscale

log() { if [ -w /proc/1/fd/1 ]; then echo "[failover] $*" >> /proc/1/fd/1; else echo "[failover] $*" >&2; fi; }
jetzt() { date +%s; }
uloga() { cat "$FO/uloga" 2>/dev/null || echo ""; }
postavi_ulogu() {
  local alt; alt=$(uloga)
  echo "$1" > "$FO/uloga"
  if [ "$1" = aktivan ] && [ "$alt" != aktivan ]; then jetzt > "$FO/aktivan_od"; fi
  # neue Rolle → Seiten-Ausfall neu zählen
  [ "$1" = "$alt" ] || rm -f "$RUN/seite_aus_od" "$RUN/popravak_1" "$RUN/popravak_2"
}
alter() { local v; v=$(cat "$1" 2>/dev/null); echo $(( $(jetzt) - ${v:-0} )); } # Sekunden seit Zeitstempel in Datei
razvoj_lokal() { [ -f "$FO/razvoj" ]; }

verzija() {
  if [ ! -s "$RUN/verzija" ]; then
    curl -sf -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" http://supervisor/addons/self/info 2>/dev/null \
      | jq -r '.data.version // empty' > "$RUN/verzija.tmp" && mv "$RUN/verzija.tmp" "$RUN/verzija"
  fi
  cat "$RUN/verzija" 2>/dev/null
}
slug() {
  curl -sf -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" http://supervisor/addons/self/info 2>/dev/null | jq -r '.data.slug // empty'
}

# ---------------------------------------------------------------- Tailscale: Steuerknoten (immer an)
ctl() { tailscale --socket="$CTLSOCK" "$@"; }
ctl_laeuft() { [ "$(ctl status --json 2>/dev/null | jq -r '.BackendState')" = Running ]; }

ctl_start() {
  mkdir -p /data/tailscale-ctl
  if ! pgrep -f "socket=$CTLSOCK" >/dev/null; then
    log "Steuerknoten $CTL_HOST startet"
    tailscaled --tun=userspace-networking --statedir=/data/tailscale-ctl --socket="$CTLSOCK" --port=0 \
      --outbound-http-proxy-listen=127.0.0.1:1055 >/tmp/tailscaled-ctl.log 2>&1 &
    sleep 3
    ( ctl up --hostname="$CTL_HOST" --accept-dns=false 2>&1 | sed -u 's/^/[failover] Steuerknoten: /' ) &
  fi
}
ctl_serve() {
  # Steuer-API nur im Tailnet (kein Funnel)
  ctl serve status 2>/dev/null | grep -q 5081 || ctl serve --bg --http=80 http://127.0.0.1:5081 >/dev/null 2>&1
}
dns_suffix() { ctl status --json 2>/dev/null | jq -r '.MagicDNSSuffix // empty'; }

# Ist der Evidencija-Knoten gerade irgendwo online? (Sicht des Steuerknotens)
ev_online_irgendwo() {
  ctl status --json 2>/dev/null | jq -e --arg h "$EV_HOST." \
    '[.Peer[]? | select((.DNSName // "") | startswith($h)) | select(.Online == true)] | length > 0' >/dev/null
}

# ---------------------------------------------------------------- Tailscale: Evidencija-Knoten (nur aktiv)
ev() { tailscale --socket="$EVSOCK" "$@"; }
ev_laeuft_lokal() { pgrep -f "socket=$EVSOCK" >/dev/null; }

ev_start() {
  mkdir -p /data/tailscale
  if ! ev_laeuft_lokal; then
    log "Evidencija-Adresse ($EV_HOST) wird hier gestartet"
    tailscaled --tun=userspace-networking --statedir=/data/tailscale --socket="$EVSOCK" --port=0 >/tmp/tailscaled.log 2>&1 &
    sleep 3
  fi
  ev up --hostname="$EV_HOST" --accept-dns=false >/dev/null 2>&1 &
  for _ in $(seq 1 60); do
    if [ "$(ev status --json 2>/dev/null | jq -r '.BackendState')" = Running ]; then
      ev funnel --bg 5080 >/dev/null 2>&1
      local ime adresa
      ime=$(ev status --json | jq -r '.Self.DNSName' | sed 's/\.$//')
      adresa="https://$ime/"
      [ "$(cat /data/javna_adresa 2>/dev/null)" != "$adresa" ] && echo "$adresa" > /data/javna_adresa
      echo "$adresa" > "$FO/adresa"
      log "Evidencija online: $adresa"
      return 0
    fi
    sleep 2
  done
  log "WARNUNG: Evidencija-Knoten kam nicht hoch (Anmeldung nötig? siehe /tmp/tailscaled.log)"
  return 1
}

ev_stop() {
  if ev_laeuft_lokal; then
    log "Evidencija-Adresse wird hier abgeschaltet"
    ev funnel --https=443 off >/dev/null 2>&1
    ev down >/dev/null 2>&1
    pkill -TERM -f "socket=$EVSOCK"; sleep 2; pkill -KILL -f "socket=$EVSOCK" 2>/dev/null
  fi
  return 0
}

# ---------------------------------------------------------------- Partner
partner_url() { local s; s=$(dns_suffix); [ -n "$PARTNER" ] && [ -n "$s" ] && echo "http://$PARTNER.$s"; }
pc() { # pc GET|POST /pfad [timeout] [zusätzliche curl-Optionen…]
  local m=$1 p=$2 t=${3:-15}; shift 3 2>/dev/null || shift $#
  local u; u=$(partner_url) || return 1; [ -z "$u" ] && return 1
  curl -sf --max-time "$t" --proxy "$PROXY" -X "$m" "$@" "$u$p"
}
partner_status() { pc GET /status 10 > "$RUN/partner.json.tmp" && mv "$RUN/partner.json.tmp" "$RUN/partner.json" && jetzt > "$RUN/partner_ok"; }
pj() { jq -r "$1 // empty" "$RUN/partner.json" 2>/dev/null; }
partner_frisch() { [ $(( $(jetzt) - $(cat "$RUN/partner_ok" 2>/dev/null || echo 0) )) -lt 120 ]; }

adresse_erreichbar() {
  local a; a=$(cat "$FO/adresa" 2>/dev/null); [ -z "$a" ] && a=$(cat /data/javna_adresa 2>/dev/null)
  [ -z "$a" ] && return 1
  local kod; kod=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$a")
  [ "$kod" != 000 ] && [ "$kod" -lt 500 ] 2>/dev/null
}

# Hat dieser Server selbst Internet? (Tailscale-Zentrale – ohne sie wäre eine Übernahme ohnehin unmöglich)
internet_da() { curl -s -o /dev/null --max-time 8 https://controlplane.tailscale.com/; }

# Seit wie vielen Sekunden antwortet die öffentliche Seite nicht? 0 = sie antwortet, -1 = nicht geprüft
seite_aus_sek() {
  if [ ! -f "$RUN/seite_geprueft" ] || [ "$(alter "$RUN/seite_geprueft")" -gt 300 ]; then echo -1
  elif [ -f "$RUN/seite_aus_od" ]; then local s; s=$(alter "$RUN/seite_aus_od"); echo $(( s > 0 ? s : 1 ))
  else echo 0; fi
}
predaja_u_tijeku() { [ -f "$RUN/predaja_od" ] && [ "$(alter "$RUN/predaja_od")" -lt $PREDAJA_MAX ]; }
popravak_u_tijeku() { [ -f "$RUN/popravak" ] && [ "$(alter "$RUN/popravak")" -lt 300 ]; }

razvoj_aktiv() { razvoj_lokal || { partner_frisch && [ "$(pj .razvoj)" = true ]; }; }

# ---------------------------------------------------------------- Home Assistant
ha_state() { # ha_state entity state [attributes-json]
  local attrs=${3:-'{}'}
  curl -sf --max-time 5 -X POST -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg s "$2" --argjson a "$attrs" '{state:$s, attributes:$a}')" \
    "http://supervisor/core/api/states/$1" >/dev/null 2>&1
}
ha_get() { curl -sf --max-time 5 -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" "http://supervisor/core/api/states/$1" 2>/dev/null | jq -r '.state // empty'; }
melde() { # melde "Titel" "Text"
  log "MELDUNG: $1 – $2"
  local body; body=$(jq -cn --arg t "$1" --arg m "$2" '{title:$t, message:$m}')
  curl -sf --max-time 5 -X POST -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" -H 'Content-Type: application/json' \
    -d "$body" http://supervisor/core/api/services/persistent_notification/create >/dev/null 2>&1
  if [ -n "$NOTIFY" ]; then
    curl -sf --max-time 5 -X POST -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" -H 'Content-Type: application/json' \
      -d "$body" "http://supervisor/core/api/services/notify/${NOTIFY#notify.}" >/dev/null 2>&1
  fi
}

# ---------------------------------------------------------------- Kopie (Snapshot)
snimka() { # snimka [seit] – erzeugt Snapshot, gibt Pfad aus. seit = Unix-Zeit: nur seither geänderte Dateien (Datenbank immer)
  local seit=${1:-} t neuer=() rc; t=$(mktemp -d "$FO/snimka.XXXX")
  [ -n "$seit" ] && neuer=(--newer="@$((seit - 2))")
  touch /data/javna_adresa; mkdir -p /data/tailscale
  php /failover/snimka.php "$t" "$(verzija)" "$LOK" >/dev/null || { rm -rf "$t"; return 1; }
  popis_datoteka /data/Podaci > "$t/popis.txt"
  tar czf "$t.tgz" "${neuer[@]}" --exclude='Podaci/evidencija.db' --exclude='Podaci/evidencija.db-*' \
      --exclude='Podaci/kopije' -C /data Podaci tailscale javna_adresa -C "$t" evidencija.db meta.json popis.txt 2>/dev/null
  rc=$?; rm -rf "$t"
  # 1 = nur Warnung (Datei hat sich beim Lesen geändert, z. B. Tailscale-Protokoll), ab 2 = echter Fehler
  [ $rc -le 1 ] || { rm -f "$t.tgz"; return 1; }
  echo "$t.tgz"
}
popis_datoteka() { # Liste „Pfad<Tab>Größe“ aller übertragenen Dateien eines Podaci-Ordners
  ( cd "$1" && find . -path ./kopije -prune -o -type f ! -name 'evidencija.db' ! -name 'evidencija.db-*' -printf '%P\t%s\n' ) | LC_ALL=C sort
}

# Kopie in Stücken holen: reißt die Verbindung ab, geht es beim letzten Stück weiter statt von vorne.
DIO=1048576        # Stückgröße 1 MB
dohvati() { # dohvati ziel.tgz höchstdauer_s [seit]
  local ziel=$1 rok=$(( $(jetzt) + $2 )) seit=${3:-} info id vel sha od=0 n prekida=0 pocetak rc
  pocetak=$(jetzt); rm -f "$ziel" "$ziel.dio"; : > "$ziel"
  info=$(pc GET "/snimka/nova?seit=$seit" 180) || { log "Kopie holen: Partner konnte keine Kopie erstellen (curl $?)"; return 1; }
  id=$(jq -r '.id // empty' <<<"$info"); vel=$(jq -r '.velicina // 0' <<<"$info"); sha=$(jq -r '.sha256 // empty' <<<"$info")
  [ -n "$id" ] && [ "$vel" -gt 0 ] || { log "Kopie holen: ungültige Antwort"; return 1; }
  while [ "$od" -lt "$vel" ]; do
    if [ "$(jetzt)" -ge "$rok" ]; then
      log "Kopie holen: Zeit abgelaufen bei $((od / 1024)) von $((vel / 1024)) KB ($prekida Abbrüche)"
      rm -f "$ziel" "$ziel.dio"; pc POST /snimka/gotovo 10 >/dev/null; return 1
    fi
    n=$(( vel - od < DIO ? vel - od : DIO ))
    pc GET "/snimka/dio?id=$id&od=$od&n=$n" 60 --connect-timeout 10 --speed-limit 1000 --speed-time 12 -o "$ziel.dio"; rc=$?
    if [ $rc = 0 ] && [ "$(stat -c %s "$ziel.dio" 2>/dev/null)" = "$n" ]; then
      cat "$ziel.dio" >> "$ziel"; od=$((od + n))
    else
      prekida=$((prekida + 1)); [ $prekida -le 3 ] && log "Kopie holen: Abriss bei $((od / 1024)) KB (curl $rc) – weiter ab dort"
      sleep 2
    fi
  done
  rm -f "$ziel.dio"; pc POST /snimka/gotovo 10 >/dev/null
  if [ "$(sha256sum "$ziel" | cut -d' ' -f1)" != "$sha" ]; then log "Kopie holen: Prüfsumme falsch"; rm -f "$ziel"; return 1; fi
  log "Kopie geholt: $((vel / 1024)) KB in $(( $(jetzt) - pocetak )) s, $prekida Abbrüche"
}

uvoz() { # uvoz datei.tgz [arhiviraj]
  local n="$FO/novo"; rm -rf "$n"; mkdir -p "$n"
  tar xzf "$1" -C "$n" || { log "Import: Archiv defekt"; rm -rf "$n"; return 1; }
  ugradi "${2:-0}"
}
primijeni_razliku() { # primijeni_razliku datei.tgz – Änderungen in die vorab geholte Kopie ($FO/novo) einarbeiten
  local n="$FO/novo" p
  tar xzf "$1" -C "$n" || { log "Import: Änderungen defekt"; return 1; }
  # inzwischen gelöschte Dateien entfernen, danach muss die Liste genau stimmen
  popis_datoteka "$n/Podaci" | cut -f1 | LC_ALL=C sort > "$RUN/imam"; cut -f1 "$n/popis.txt" | LC_ALL=C sort > "$RUN/treba"
  LC_ALL=C comm -23 "$RUN/imam" "$RUN/treba" | while IFS= read -r p; do rm -f -- "$n/Podaci/$p"; done
  rm -f "$RUN/imam" "$RUN/treba"
  popis_datoteka "$n/Podaci" | cmp -s - "$n/popis.txt" || { log "Import: Dateien stimmen nicht mit dem Partner überein"; return 1; }
}
ugradi() { # ugradi [arhiviraj] – geprüften Stand aus $FO/novo einspielen
  local arh=${1:-0} n="$FO/novo"
  [ "$(uloga)" = aktivan ] && { log "Import abgelehnt: dieser Server ist aktiv"; rm -rf "$n"; return 1; }
  local v; v=$(jq -r '.verzija' "$n/meta.json" 2>/dev/null)
  if [ "$v" != "$(verzija)" ]; then
    log "Import abgelehnt: Version Kopie $v ≠ hier $(verzija)"; rm -rf "$n"; echo "$v" > "$RUN/sync_fehler"; return 2
  fi
  php /failover/provjera.php "$n/evidencija.db" || { log "Import: Datenbank-Prüfung fehlgeschlagen"; rm -rf "$n"; return 1; }
  mv "$n/evidencija.db" "$n/Podaci/evidencija.db"
  local staro=""
  if [ "$arh" = 1 ] && [ -d /data/Podaci ]; then
    mkdir -p "$FO/arhiva"; local ziel; ziel="$FO/arhiva/$(date +%Y%m%d-%H%M%S)"
    mv /data/Podaci "$ziel"; staro="$ziel"; log "Alter Stand archiviert: $ziel"
    ls -1d "$FO"/arhiva/* 2>/dev/null | head -n -2 | xargs -r rm -rf   # nur die letzten 2
  else
    rm -rf "$FO/prethodno"; [ -d /data/Podaci ] && { mv /data/Podaci "$FO/prethodno"; staro="$FO/prethodno"; }
  fi
  mv "$n/Podaci" /data/Podaci
  # Lokale Sicherungskopien (werden nicht übertragen) aus dem gerade ersetzten Stand mitnehmen (verschieben: im alten Stand bleiben keine)
  [ -n "$staro" ] && [ -d "$staro/kopije" ] && [ ! -d /data/Podaci/kopije ] && mv "$staro/kopije" /data/Podaci/
  rm -rf "$FO/partner_ts"; [ -d "$n/tailscale" ] && mv "$n/tailscale" "$FO/partner_ts"
  [ -f "$n/javna_adresa" ] && cp "$n/javna_adresa" "$FO/adresa"
  chown -R www-data:www-data /data/Podaci
  rm -rf "$n" "$RUN/sync_fehler"
  date -Iseconds > "$FO/zadnja_sink"
  log "Import fertig ($(du -sh /data/Podaci | cut -f1))"
  ocisti_klartext
  return 0
}

# ---------------------------------------------------------------- Unverschlüsselte alte Stände
# Ist die Verschlüsselung in der App eingeschaltet, werden alte Stände in $FO/prethodno und $FO/arhiva gelöscht, die noch
# von vor dem Einschalten stammen – ebenso unverschlüsselte Tageskopien darin. Im Zweifel (nicht lesbar) bleibt alles liegen.
# Gleiches für Ausweis-Fotos und Unterschriften, sobald deren Verschlüsselung in der App eingeschaltet ist.
ist_klartext() { # ist_klartext datenbank [datoteke] -> 0 = sicher unverschlüsselt · 1 = verschlüsselt · 2 = unklar
  php /failover/klartext.php "$1" "${2:-}" >/dev/null 2>&1
  case $? in 10) return 0 ;; 0) return 1 ;; *) return 2 ;; esac
}
ocisti_klartext() { # nur unter Sperre aufrufen; liefert immer 0
  razvoj_aktiv && return 0   # „Entwicklung“ an → nichts löschen
  php /failover/klartext.php /data/Podaci/evidencija.db zivo >/dev/null 2>&1 || return 0   # laufende Datenbank heil + verschlüsselt?
  local s k r ime kopija=0 slika=0 unklar="" datoteke=0
  php /failover/klartext.php /data/Podaci/evidencija.db datoteke >/dev/null 2>&1 && datoteke=1   # auch Bilder verschlüsselt?
  for s in "$FO/prethodno" "$FO"/arhiva/*; do
    [ -d "$s" ] && [ ! -L "$s" ] || continue
    ime=${s#"$FO"/}
    ist_klartext "$s/evidencija.db"; r=$?
    if [ $r = 1 ] && [ $datoteke = 1 ]; then ist_klartext "$s/evidencija.db" datoteke; r=$?; fi
    if [ $r = 0 ]; then
      rm -rf "$s" && log "Unverschlüsselter alter Stand gelöscht: $ime"
      continue
    fi
    [ $r = 2 ] && unklar="$unklar $ime"
    for k in "$s"/kopije/*.db; do
      [ -f "$k" ] && [ ! -L "$k" ] || continue
      ist_klartext "$k"; r=$?
      [ $r = 0 ] && rm -f "$k" "$k-wal" "$k-shm" && kopija=$((kopija + 1))
      [ $r = 2 ] && unklar="$unklar $ime/kopije"
    done
    # einzelne offene Bilder in einem sonst verschlüsselten Stand
    [ $datoteke = 1 ] || continue
    for k in "$s"/foto/cdok-* "$s"/foto/potpis-* "$s"/foto/glpotpis-* "$s"/foto/dezpotpis-*; do
      [ -f "$k" ] && [ ! -L "$k" ] && [ -s "$k" ] || continue
      [ "$(head -c 4 "$k" | tr -d '\000')" = "php:" ] || { rm -f "$k" && slika=$((slika + 1)); }
    done
  done
  [ $slika -gt 0 ] && log "Unverschlüsselte Ausweis-Fotos/Unterschriften in alten Ständen gelöscht: $slika"
  [ $kopija -gt 0 ] && log "Unverschlüsselte Tageskopien in alten Ständen gelöscht: $kopija"
  # Reste abgebrochener Läufe (älter als 2 h – ein laufender Vorgang ist nie so alt)
  find "$FO" -maxdepth 1 \( -name 'snimka.*' -o -name 'izlaz.*' -o -name novo -o -name 'dolazna.tgz*' \) -mmin +120 -exec rm -rf {} + 2>/dev/null
  # nicht lesbare Stände: nichts löschen, nur einmal melden
  unklar=$(echo "$unklar" | tr ' ' '
' | sed '/^$/d' | sort -u | paste -sd' ' -)
  if [ -n "$unklar" ] && [ "$unklar" != "$(cat "$FO/klartext_unklar" 2>/dev/null)" ]; then
    melde "Evidencija: alter Stand nicht lesbar" "$LOK: Verschlüsselung nicht prüfbar, nichts gelöscht: $unklar"
  fi
  if [ -n "$unklar" ]; then echo "$unklar" > "$FO/klartext_unklar"; else rm -f "$FO/klartext_unklar"; fi
  return 0
}
ocisti_taeglich() { # beim Start und 1× am Tag; ist gerade ein anderer Vorgang am Laufen, beim nächsten Mal
  local d; d=$(date +%F)
  [ "$(cat "$RUN/klartext_tag" 2>/dev/null)" = "$d" ] && return 0
  razvoj_aktiv && return 0
  flock -o -n "$LOCK" /failover/fo.sh ocisti_klartext && echo "$d" > "$RUN/klartext_tag"
}

povuci() { # povuci [arhiviraj]  – Kopie vom aktiven Partner holen und einspielen
  local f="$FO/dolazna.tgz"
  dohvati "$f" 1200 || { log "Kopie holen fehlgeschlagen"; rm -f "$f"; return 1; }
  uvoz "$f" "${1:-0}"; local r=$?; rm -f "$f"; return $r
}

# ---------------------------------------------------------------- Rollenwechsel
preuzmi() { # Übernahme mit der zuletzt kopierten Identität
  [ -d "$FO/partner_ts" ] && { rm -rf /data/tailscale; cp -a "$FO/partner_ts" /data/tailscale; }
  [ -d /data/tailscale ] || { log "Übernahme unmöglich: keine Tailscale-Identität vorhanden"; return 1; }
  postavi_ulogu aktivan
  if ev_start; then rm -f "$WARTUNG"; return 0; fi
  return 1
}

predaja_prekini() { # predaja_prekini "Grund" – Partner bleibt aktiv
  log "Wechsel abgebrochen: $1"
  rm -rf "$FO/novo" "$FO/dolazna.tgz"
  pc POST /predaja/odustani 30 >/dev/null
  return 1
}
planirana_predaja() { # dieser Server übernimmt geplant vom aktiven Partner
  local f="$FO/dolazna.tgz" n="$FO/novo" seit
  log "Geplanter Wechsel: $PARTNER → $LOK"
  [ "$(uloga)" = pripravan ] || return 1
  # 1. Ganze Kopie holen, während die Seite beim Partner normal weiterläuft
  partner_status
  [ "$(pj .verzija)" = "$(verzija)" ] || { predaja_prekini "Versionen ungleich"; return 1; }
  dohvati "$f" 1200 || { predaja_prekini "Kopie nicht vollständig"; return 1; }
  rm -rf "$n"; mkdir -p "$n"
  tar xzf "$f" -C "$n" || { predaja_prekini "Archiv defekt"; return 1; }
  seit=$(date -d "$(jq -r .vrijeme "$n/meta.json")" +%s) || { predaja_prekini "Zeitstempel fehlt"; return 1; }
  # 2. Wartungsmodus, nur noch die letzten Änderungen holen
  # „odustani“ auch hier: die Anfrage kann beim Partner verspätet doch noch angekommen sein
  pc POST /predaja/priprema 30 >/dev/null || { predaja_prekini "Partner antwortet nicht"; return 1; }
  dohvati "$f" 240 "$seit" || { predaja_prekini "letzte Änderungen nicht vollständig"; return 1; }
  primijeni_razliku "$f" || { predaja_prekini "letzte Änderungen passen nicht"; return 1; }
  rm -f "$f"
  ugradi 1 || { predaja_prekini "Import fehlgeschlagen"; return 1; }
  if ! pc POST /predaja/otpusti 60 >/dev/null; then pc POST /predaja/odustani 30 >/dev/null; return 1; fi
  for _ in $(seq 1 45); do ev_online_irgendwo || break; sleep 2; done
  if preuzmi; then
    melde "Evidencija: Wechsel fertig" "Aktiver Server ist jetzt $LOK."
    return 0
  fi
  log "Übernahme fehlgeschlagen – Partner übernimmt wieder"
  postavi_ulogu pripravan; touch "$WARTUNG"; ev_stop
  pc POST /predaja/vrati 60 >/dev/null
  melde "Evidencija: Wechsel fehlgeschlagen" "$LOK konnte nicht starten, $PARTNER ist wieder aktiv."
  return 1
}

# Befehle, die der Partner über api.php auslöst (laufen unter Sperre)
cmd_priprema() { [ "$(uloga)" = aktivan ] || return 1; jetzt > "$RUN/predaja_od"; touch "$WARTUNG"; log "Wechsel angefragt – Wartungsmodus"; }
cmd_odustani() {
  rm -f "$RUN/predaja_od" "$FO"/izlaz.*
  [ "$(uloga)" = aktivan ] || { log "Wechsel abgebrochen"; return 0; }
  rm -f "$WARTUNG"
  melde "Evidencija: Wechsel abgebrochen" "$PARTNER konnte nicht übernehmen (Grund steht dort im Log). $LOK bleibt aktiv."
}
cmd_otpusti()  { ev_stop; postavi_ulogu pripravan; touch "$WARTUNG"; rm -f "$RUN/predaja_od"; log "Übergeben an $PARTNER – hier Standby"; }
cmd_vrati()    { rm -f "$RUN/predaja_od"; postavi_ulogu aktivan; ev_start && rm -f "$WARTUNG"; }
cmd_preuzmi_od_mene() { # Partner bittet: übernimm du (wird asynchron ausgeführt)
  [ "$(uloga)" = pripravan ] || return 1
  razvoj_lokal && return 1
  flock -n "$LOCK" true || { log "Wechsel-Anfrage abgelehnt: gerade beschäftigt"; return 1; }
  ( flock -o -n "$LOCK" /failover/fo.sh planirana_predaja ) >/dev/null 2>&1 &
}
cmd_popravi() { # popravi 1|2 – Selbstheilung des aktiven Servers (unter Sperre)
  [ "$(uloga)" = aktivan ] || return 1
  predaja_u_tijeku && return 1
  jetzt > "$RUN/popravak"
  local ok=1
  if [ "$1" = 1 ] && [ "$(ev status --json 2>/dev/null | jq -r '.BackendState')" = Running ]; then
    ev funnel --https=443 off >/dev/null 2>&1
    ev funnel --bg 5080 >/dev/null 2>&1 && ok=0
  else
    ev_stop
    ev_start && ok=0
  fi
  # hängen gebliebener Wartungsmodus (z. B. Knoten kam beim Start zu spät hoch)
  [ $ok = 0 ] && rm -f "$WARTUNG" "$RUN/predaja_od"
  rm -f "$RUN/popravak"
  return $ok
}
najava_gotova() { # Partner ist nach der Ankündigung wieder da → bei einem echten Ausfall gilt wieder die normale Wartezeit
  local d; d=$(cat "$RUN/najava_do" 2>/dev/null); [ -n "$d" ] || return 0
  # in den ersten 2 min antwortet er evtl. noch, weil er gerade erst herunterfährt
  [ $(( $(jetzt) - d + GRACE_GEPLANT )) -ge 120 ] || return 0
  rm -f "$RUN/najava_do"; log "Partner nach Neustart wieder da"
}
cmd_najava() { echo $(( $(jetzt) + GRACE_GEPLANT )) > "$RUN/najava_do"; log "Partner kündigt Neustart an"; }

azuriraj_sebe() {
  local s; s=$(slug); [ -z "$s" ] && return 1
  log "Add-on-Update wird angestoßen ($s)"
  curl -sf --max-time 60 -X POST -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" http://supervisor/store/reload >/dev/null
  curl -sf --max-time 5 -X POST -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" -H 'Content-Type: application/json' \
    -d '{"backup":false}' "http://supervisor/store/addons/$s/update" >/dev/null
  return 0
}

# ---------------------------------------------------------------- Anzeige in Home Assistant
objavi() {
  local u; u=$(uloga)
  local aktivni="keiner" ok=false pver="" pul="" rv=false
  partner_frisch && { ok=true; pver=$(pj .verzija); pul=$(pj .uloga); }
  if [ "$u" = aktivan ]; then aktivni=$LOK
  elif [ "$pul" = aktivan ]; then aktivni=$PARTNER_LOK
  elif adresse_erreichbar; then aktivni="unbekannt"; fi
  [ -f "$RUN/predaja" ] && aktivni="Übergabe"
  razvoj_aktiv && rv=true
  local status="OK"
  if $rv; then status="Entwicklung – keine Übernahme"
  elif ! $ok; then status="Partner nicht erreichbar"
  elif [ -n "$pver" ] && [ "$pver" != "$(verzija)" ]; then status="Versionen ungleich – Sync gestoppt"
  elif [ "$u" = aktivan ]; then [ "$(pj .sync_fehler)" = true ] && status="Sync-Fehler ($PARTNER_LOK)"
  elif [ -f "$RUN/sync_fehler" ]; then status="Sync-Fehler"; fi
  local zs; zs=$( [ "$u" = aktivan ] && pj .zadnja_sink || cat "$FO/zadnja_sink" 2>/dev/null )
  local starije=""
  if [ -n "$pver" ] && [ "$pver" != "$(verzija)" ]; then
    if [ "$(printf '%s\n%s\n' "$pver" "$(verzija)" | sort -V | head -1)" = "$(verzija)" ]; then starije=$LOK; else starije=$PARTNER_LOK; fi
  fi
  ha_state sensor.evidencija_aktiver_server "$aktivni" "$(jq -cn \
    --arg ich "$LOK" --arg rolle "$u" --arg partner "$PARTNER_LOK" --argjson pok "$ok" --arg pr "$pul" \
    --arg vl "$(verzija)" --arg vp "$pver" --arg st "$status" --argjson rv "$rv" --arg zs "$zs" --arg alt "$starije" \
    '{friendly_name:"Evidencija aktiver Server", icon:"mdi:server-network", dieser_server:$ich, rolle_hier:$rolle,
      partner:$partner, partner_erreichbar:$pok, rolle_partner:$pr, version_hier:$vl, version_partner:$vp,
      status:$st, entwicklung:$rv, letzter_sync:$zs, aelter:$alt}')"
  ha_state sensor.evidencija_failover_status "$status" '{"friendly_name":"Evidencija Ausfall-Server","icon":"mdi:shield-sync"}'
  [ -n "$zs" ] && ha_state sensor.evidencija_letzter_sync "$zs" '{"friendly_name":"Evidencija letzter Sync","device_class":"timestamp"}'
  ha_state binary_sensor.evidencija_partner_erreichbar "$($ok && echo on || echo off)" \
    "{\"friendly_name\":\"Evidencija Partner ($PARTNER_LOK) erreichbar\",\"device_class\":\"connectivity\"}"
}

# Erreichbarkeit der öffentlichen Seite (so wie die Jäger sie sehen); ausgewertet in wache_seite()
pruefe_seite() {
  local a; a=$(cat "$FO/adresa" 2>/dev/null); [ -z "$a" ] && a=$(cat /data/javna_adresa 2>/dev/null)
  [ -z "$a" ] && return 0
  local r kod ms
  r=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 15 "$a" 2>/dev/null); kod=${r%% *}
  ms=$(awk -v t="${r##* }" 'BEGIN{printf "%d", t*1000}')
  local ok=false; [ "$kod" != 000 ] && [ "$kod" -lt 500 ] 2>/dev/null && ok=true
  # Zähler für die Selbstheilung: keine Verbindung / Funnel ohne Ziel / Wartung.
  # 500 zählt nicht – ein Programmfehler wäre nach einem Wechsel auch auf dem anderen Server da.
  # Ohne eigenes Internet sagt die Prüfung nichts über die Seite aus → gilt als „nicht geprüft“.
  if [ "$kod" = 000 ] && ! internet_da; then
    rm -f "$RUN/seite_aus_od" "$RUN/seite_geprueft"
  else
    case "$kod" in
      000|502|503|504) [ -f "$RUN/seite_aus_od" ] || jetzt > "$RUN/seite_aus_od" ;;
      *) rm -f "$RUN/seite_aus_od" ;;
    esac
    jetzt > "$RUN/seite_geprueft"
  fi
  local f="$FO/seite_aus_seit" t; t=$(date -Iseconds)
  if $ok; then
    if [ -f "$f" ]; then # Ausfall vorbei → festhalten
      local von; von=$(cat "$f"); rm -f "$f"
      local dauer=$(( ( $(date +%s) - $(date -d "$von" +%s) + 59 ) / 60 ))
      jq -cn --arg von "$von" --arg bis "$t" --argjson d "$dauer" '{von:$von, bis:$bis, dauer_min:$d}' > "$FO/seite_letzter_ausfall"
      log "Seite war nicht erreichbar: $von – $t (~$dauer min)"
    fi
  else
    [ -f "$f" ] || echo "$t" > "$f"
  fi
  ha_state binary_sensor.evidencija_seite_erreichbar "$($ok && echo on || echo off)" "$(jq -cn \
    --arg k "$kod" --argjson ms "${ms:-0}" --arg von "$LOK" --arg seit "$(cat "$f" 2>/dev/null)" \
    '{friendly_name:"Evidencija Seite erreichbar", device_class:"connectivity", http_code:$k,
      antwortzeit_ms:$ms, geprueft_von:$von, nicht_erreichbar_seit:$seit}')"
  if [ -f "$FO/seite_letzter_ausfall" ]; then
    local la; la=$(cat "$FO/seite_letzter_ausfall")
    ha_state sensor.evidencija_letzter_ausfall "$(jq -r .von <<<"$la")" "$(jq -c \
      '{friendly_name:"Evidencija letzter Ausfall", device_class:"timestamp", icon:"mdi:web-off", bis:.bis, dauer_min:.dauer_min}' <<<"$la")"
  fi
}

# ---------------------------------------------------------------- Seite antwortet nicht, obwohl beide Server laufen
wache_seite() {
  local aus; aus=$(seite_aus_sek)
  if [ "$aus" -le 0 ]; then
    [ "$aus" = 0 ] || return 0
    rm -f "$RUN/popravak_1" "$RUN/popravak_2" "$RUN/seite_versuche"
    if [ -f "$RUN/seite_gemeldet" ]; then
      rm -f "$RUN/seite_gemeldet"
      melde "Evidencija: Seite wieder erreichbar" "Die öffentliche Seite antwortet wieder (aktiv: $(aktivni_lok))."
    fi
    return 0
  fi
  if [ "$(uloga)" = aktivan ]; then selbstheilung "$aus"; else wechsel_wegen_seite "$aus"; fi
  if [ "$(seite_aus_sek)" -ge $SEITE_MELDUNG ] && [ ! -f "$RUN/seite_gemeldet" ] && internet_da; then
    touch "$RUN/seite_gemeldet"
    melde "Evidencija: Seite nicht erreichbar" "Die öffentliche Seite antwortet seit $(( $(seite_aus_sek) / 60 )) min nicht (aktiv: $(aktivni_lok))."
  fi
  return 0
}
aktivni_lok() {
  if [ "$(uloga)" = aktivan ]; then echo "$LOK"
  elif partner_frisch && [ "$(pj .uloga)" = aktivan ]; then echo "$PARTNER_LOK"
  else echo "unbekannt"; fi
}

selbstheilung() { # aktiver Server: erst Funnel neu setzen, dann Knoten neu starten
  local aus=$1 stufe=0
  if [ "$aus" -ge $SEITE_STUFE2 ]; then
    [ "$(alter "$RUN/popravak_2")" -ge $SEITE_WIEDERHOLEN ] && stufe=2
  elif [ "$aus" -ge $SEITE_STUFE1 ] && [ ! -f "$RUN/popravak_1" ]; then
    stufe=1
  fi
  [ $stufe = 0 ] && return 0
  predaja_u_tijeku && return 0
  partner_frisch && [ "$(pj .seite_aus_sek)" = 0 ] && return 0  # Partner sieht die Seite → nichts anfassen
  internet_da || return 0                                        # eigenes Internet weg → Neustart hilft nicht
  jetzt > "$RUN/popravak_$stufe"
  log "Seite seit $aus s nicht erreichbar – Selbstheilung Stufe $stufe"
  flock -o -n "$LOCK" /failover/fo.sh popravi "$stufe" || log "Selbstheilung Stufe $stufe nicht gelungen"
}

wechsel_wegen_seite() { # Standby: Partner läuft, aber die Seite ist für beide weg → geplanter Wechsel
  local aus=$1
  [ "$aus" -ge $SEITE_WECHSEL ] || return 0
  razvoj_aktiv && return 0
  partner_frisch && [ "$(pj .uloga)" = aktivan ] || return 0     # Partner ganz weg → normale Übernahme
  local paus; paus=$(pj .seite_aus_sek)
  [ "${paus:-0}" -ge $SEITE_PARTNER ] || return 0
  [ "$(pj .popravak)" = true ] && return 0
  [ "$(pj .verzija)" = "$(verzija)" ] || return 0                # Kopie ginge nicht – es bleibt bei der Meldung
  local auto; auto=$(pj .auto_predaja)
  [ $(( $(jetzt) - ${auto:-0} )) -ge $AUTO_SPERRE ] || return 0
  local n; n=$(cat "$RUN/seite_versuche" 2>/dev/null || echo 0)
  [ "$n" -lt $SEITE_VERSUCHE ] || return 0
  [ "$(alter "$RUN/seite_versuch_od")" -ge $SEITE_PAUSE ] || return 0
  internet_da || return 0
  log "Seite seit $aus s nicht erreichbar, $PARTNER_LOK läuft aber – automatischer Wechsel (Versuch $((n + 1)))"
  jetzt > "$RUN/seite_versuch_od"; echo $((n + 1)) > "$RUN/seite_versuche"
  if flock -o -n "$LOCK" /failover/fo.sh planirana_predaja; then
    jetzt > "$FO/auto_predaja"
  else
    log "Automatischer Wechsel nicht gelungen"
  fi
}

# Tasten/Schalter im Dashboard (nur dort, wo die Helfer existieren)
taste() { # taste entity -> 0 wenn neu gedrückt
  local v; v=$(ha_get "$1"); [ -z "$v" ] && return 1
  local f="$RUN/btn_$1"
  if [ ! -f "$f" ]; then echo "$v" > "$f"; return 1; fi
  [ "$(cat "$f")" = "$v" ] && return 1
  echo "$v" > "$f"; [ "$v" != unavailable ] && [ "$v" != unknown ]
}
dashboard() {
  local e; e=$(ha_get input_boolean.evidencija_entwicklung)
  if [ "$e" = on ] && ! razvoj_lokal; then jetzt > "$FO/razvoj"; log "Entwicklung EIN – keine Übernahme, kein Sync"; fi
  if [ "$e" = off ] && razvoj_lokal; then rm -f "$FO/razvoj"; log "Entwicklung AUS – Versionsvergleich"; jetzt > "$RUN/sync_jetzt"; fi
  if taste input_button.evidencija_wechseln; then
    if [ "$(uloga)" = pripravan ]; then
      ( flock -o -n "$LOCK" /failover/fo.sh planirana_predaja || log "Wechsel nicht gestartet: gerade beschäftigt" ) &
    else
      pc POST /predaja/preuzmi_od_mene 30 >/dev/null && log "Partner übernimmt jetzt" || melde "Evidencija" "Wechsel nicht möglich – Partner nicht bereit."
    fi
  fi
  taste input_button.evidencija_sync_jetzt && jetzt > "$RUN/sync_jetzt"
  if taste input_button.evidencija_aktualisieren; then
    local pv; pv=$(pj .verzija)
    if [ -z "$pv" ] || [ "$pv" = "$(verzija)" ]; then melde "Evidencija" "Beide Server haben dieselbe Version."
    elif [ "$(printf '%s\n%s\n' "$pv" "$(verzija)" | sort -V | head -1)" = "$(verzija)" ]; then azuriraj_sebe
    else pc POST /azuriraj 30 >/dev/null && log "Update beim Partner angestoßen"; fi
  fi
}

# ---------------------------------------------------------------- Hauptschleife
daemon() {
  PARTNER_LOK=$(echo "$PARTNER" | sed 's/^evidencija-ctl-//' | tr '[:lower:]' '[:upper:]')
  export PARTNER_LOK
  [ -z "$(uloga)" ] && postavi_ulogu "$(opt '.failover_pocetna_uloga' | sed 's/^$/aktivan/')"
  log "Start – Standort $LOK, Partner $PARTNER, Rolle $(uloga)"
  touch "$WARTUNG"            # sicher starten
  rm -f "$RUN"/seite_* "$RUN"/popravak* "$RUN/predaja_od" "$RUN/klartext_tag" "$FO"/izlaz.* "$FO"/snimka.*.tgz
  ctl_start

  # warten, bis der Steuerknoten läuft (max. 3 min)
  # (bei noch nie angemeldetem Steuerknoten nicht warten – Anmeldelink kommt im Log)
  for _ in $(seq 1 90); do
    ctl_laeuft && break
    [ "$(ctl status --json 2>/dev/null | jq -r '.BackendState')" = NeedsLogin ] && break
    sleep 2
  done
  if ctl_laeuft; then ctl_serve; partner_status; else log "WARNUNG: Steuerknoten nicht angemeldet – Anmeldelink im Log"; fi

  if [ "$(uloga)" = aktivan ]; then
    # Partner erreichbar → nur seine eigene Rolle zählt (der eigene alte Evidencija-Knoten
    # wird nach einem Neustart noch minutenlang als „online“ gemeldet – gleiche Identität)
    if ctl_laeuft && { if partner_frisch; then [ "$(pj .uloga)" = aktivan ]; else ev_online_irgendwo; fi; }; then
      log "Partner ist inzwischen aktiv – dieser Server wird Standby"
      postavi_ulogu pripravan; touch "$FO/povratak"
      melde "Evidencija: $LOK wieder online" "$LOK läuft als Standby, $PARTNER_LOK bleibt aktiv. Daten werden vollständig übernommen."
    else
      ev_start && rm -f "$WARTUNG"
    fi
  fi

  local bez_partnera bez_adrese zadnji_sat=""
  # bez_adrese=0: beim Start sofort prüfen, ob die Adresse fehlt (z. B. nach abgebrochenem Wechsel)
  bez_partnera=$(jetzt); bez_adrese=0
  while true; do
    ctl_laeuft && ctl_serve
    if partner_status; then bez_partnera=$(jetzt); najava_gotova; fi

    if [ "$(uloga)" = aktivan ]; then
      ev_laeuft_lokal || { log "Evidencija-Knoten weg – Neustart"; ev_start; }
      # beide aktiv? Wer später aktiv wurde, bleibt.
      if partner_frisch && [ "$(pj .uloga)" = aktivan ] && [ "$(pj .aktivan_od)" -gt "$(cat "$FO/aktivan_od" 2>/dev/null || echo 0)" ] 2>/dev/null; then
        log "Doppelt aktiv – Partner ist neuer, dieser Server geht in Standby"
        ( flock -o "$LOCK" /failover/fo.sh otpusti ); touch "$FO/povratak"
      fi
      bez_adrese=$(jetzt)
    else
      adresse_erreichbar && bez_adrese=$(jetzt)
      # --- Sync
      local sat; sat=$(date +%H)
      local faellig=0
      [ -f "$RUN/sync_jetzt" ] && faellig=1
      [ -f "$FO/povratak" ] && faellig=1
      [ ! -f "$FO/zadnja_sink" ] && faellig=1
      if echo " $SYNC_STUNDEN " | grep -q " $sat " && [ "$zadnji_sat" != "$sat" ]; then faellig=1; zadnji_sat=$sat; fi
      if [ $faellig = 1 ] && ! razvoj_aktiv && partner_frisch && [ "$(pj .uloga)" = aktivan ]; then
        if [ "$(pj .verzija)" = "$(verzija)" ]; then
          log "Sync: Kopie von $PARTNER_LOK"
          if ( flock -o "$LOCK" /failover/fo.sh povuci "$( [ -f "$FO/povratak" ] && echo 1 || echo 0)" ); then
            rm -f "$FO/povratak" "$RUN/sync_jetzt"
          else
            [ -f "$RUN/sync_fehler" ] || echo "fehler" > "$RUN/sync_fehler"
          fi
        else
          echo "$(pj .verzija)" > "$RUN/sync_fehler"; rm -f "$RUN/sync_jetzt"
        fi
      fi
      # --- beide Standby (z. B. abgebrochener Wechsel): wer zuletzt aktiv war, hat die neuesten Daten
      if ! razvoj_aktiv && partner_frisch && [ "$(pj .uloga)" = pripravan ] && [ $(( $(jetzt) - bez_adrese )) -ge 120 ] \
         && ctl_laeuft && ! ev_online_irgendwo; then
        local moj tvoj; moj=$(cat "$FO/aktivan_od" 2>/dev/null || echo 0); tvoj=$(pj .aktivan_od); tvoj=${tvoj:-0}
        if [ "$moj" -gt "$tvoj" ] || { [ "$moj" -eq "$tvoj" ] && [[ "$LOK" < "$PARTNER_LOK" ]]; }; then
          log "Beide Server im Standby – $LOK war zuletzt aktiv und übernimmt"
          if ( flock -o "$LOCK" /failover/fo.sh preuzmi ); then
            melde "Evidencija: $LOK hat übernommen" "Beide Server standen auf Standby; $LOK (zuletzt aktiv) läuft jetzt."
          fi
          bez_partnera=$(jetzt); bez_adrese=$(jetzt)
        fi
      fi
      # --- Übernahme bei Ausfall
      local t; t=$(jetzt)
      # eigenes Internet weg → nicht der Partner ist ausgefallen, sondern dieser Server: Wartezeit neu beginnen
      if [ $((t - bez_partnera)) -ge 60 ] && [ $((t - bez_adrese)) -ge 60 ] && ! internet_da; then
        t=$(jetzt); bez_partnera=$t; bez_adrese=$t
      fi
      local grace=$GRACE
      [ "$(cat "$RUN/najava_do" 2>/dev/null || echo 0)" -gt "$t" ] 2>/dev/null && grace=$GRACE_GEPLANT
      if ! razvoj_aktiv && [ $((t - bez_partnera)) -ge $grace ] && [ $((t - bez_adrese)) -ge $grace ] && ctl_laeuft; then
        if ! ev_online_irgendwo || [ $((t - bez_adrese)) -ge $GRACE_HART ]; then
          log "AUSFALL: $PARTNER_LOK seit $(( (t - bez_partnera) / 60 )) min weg – Übernahme"
          if ( flock -o "$LOCK" /failover/fo.sh preuzmi ); then
            melde "Evidencija: $LOK hat übernommen" "$PARTNER_LOK ist ausgefallen. Evidencija läuft jetzt auf $LOK (Stand: $(cat "$FO/zadnja_sink" 2>/dev/null))."
          fi
          bez_partnera=$(jetzt); bez_adrese=$(jetzt)
        fi
      fi
    fi

    # Erinnerung: Entwicklung zu lange an
    if razvoj_lokal && [ $(( $(jetzt) - $(cat "$FO/razvoj") )) -gt 259200 ] && [ "$(date +%H%M)" = "1800" ]; then
      melde "Evidencija: Entwicklung noch an" "Seit über 3 Tagen ist die automatische Übernahme aus."
    fi

    dashboard
    objavi
    pruefe_seite
    wache_seite
    ocisti_taeglich
    sleep 30
  done
}

zaustavljanje() { # beim Stoppen des Add-ons: Partner vorwarnen
  if [ "$(uloga)" = aktivan ] && ctl_laeuft; then
    pc POST /najava 5 >/dev/null 2>&1 && log "Partner vorgewarnt – Neustart" || log "Partner nicht erreichbar – keine Vorwarnung"
  fi
  flock -w 8 "$LOCK" true   # laufenden Import/Wechsel möglichst noch fertig werden lassen
  ev_stop
}

# ---------------------------------------------------------------- Aufruf
case "${1:-}" in
  daemon) daemon ;;
  snimka) snimka "${2:-}" ;;
  povuci) povuci "${2:-0}" ;;
  preuzmi) preuzmi ;;
  planirana_predaja) touch "$RUN/predaja"; PARTNER_LOK=$(echo "$PARTNER" | sed 's/^evidencija-ctl-//' | tr '[:lower:]' '[:upper:]'); planirana_predaja; r=$?; rm -f "$RUN/predaja"; exit $r ;;
  priprema) cmd_priprema ;;
  odustani) cmd_odustani ;;
  otpusti) cmd_otpusti ;;
  vrati) cmd_vrati ;;
  preuzmi_od_mene) cmd_preuzmi_od_mene ;;
  najava) cmd_najava ;;
  ocisti_klartext) ocisti_klartext ;;
  popravi) cmd_popravi "${2:-1}" ;;
  azuriraj) azuriraj_sebe ;;
  zaustavljanje) zaustavljanje ;;
  status)
    jq -cn --arg lok "$LOK" --arg ul "$(uloga)" --arg v "$(verzija)" --arg zs "$(cat "$FO/zadnja_sink" 2>/dev/null)" \
      --arg od "$(cat "$FO/aktivan_od" 2>/dev/null || echo 0)" --argjson rv "$(razvoj_lokal && echo true || echo false)" \
      --argjson ev "$(ev_laeuft_lokal && echo true || echo false)" --arg adr "$(cat "$FO/adresa" 2>/dev/null)" \
      --argjson sa "$(seite_aus_sek)" --argjson pop "$(popravak_u_tijeku && echo true || echo false)" \
      --arg ap "$(cat "$FO/auto_predaja" 2>/dev/null || echo 0)" \
      --argjson sf "$([ -f "$RUN/sync_fehler" ] && echo true || echo false)" \
      '{lokacija:$lok, uloga:$ul, verzija:$v, zadnja_sink:$zs, aktivan_od:($od|tonumber), razvoj:$rv, ev_radi:$ev, adresa:$adr,
        seite_aus_sek:$sa, popravak:$pop, auto_predaja:($ap|tonumber), sync_fehler:$sf}' ;;
  *) echo "Befehl?"; exit 1 ;;
esac
