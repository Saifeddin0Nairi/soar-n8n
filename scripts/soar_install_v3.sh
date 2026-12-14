#!/usr/bin/env bash
# =====================================================================
#  SOAR - Projet final : installation automatique (v3)
#  Saif Eddin Nairi - 5e annee Cybersecurite - EPI Digital School
#  Python -> n8n -> VirusTotal -> MISP -> Gemini -> Email (+ Controleur)
#  Usage (dans la VM) :  bash soar_install_v3.sh
# =====================================================================
set -uo pipefail

SOAR_DIR="$HOME/soar-project/final"
MISP_DIR="${MISP_DIR:-$HOME/misp-docker}"
N8N_URL="${N8N_URL:-http://localhost:5678}"
MAIN_ID="soarFinalMainWf1"
CTRL_ID="soarControllerW1"
LOG="$SOAR_DIR/install.log"

G='\033[1;32m'; R='\033[1;31m'; Y='\033[1;33m'; B='\033[1;36m'; N='\033[0m'
ok()   { echo -e "  ${G}OK${N}  $*"; }
warn() { echo -e "  ${Y}!!${N}  $*"; }
err()  { echo -e "  ${R}KO${N}  $*"; }
step() { echo; echo -e "${B}==> $*${N}"; }
die()  { err "$*"; echo "      Journal : $LOG"; exit 1; }

# ---------------------------------------------------------------- 0. files
mkdir -p "$SOAR_DIR"
: > "$LOG"
PAYLOAD_LINE=$(grep -an '^__SOAR_PAYLOAD__$' "$0" | tail -1 | cut -d: -f1)
[ -n "$PAYLOAD_LINE" ] || die "Fichier incomplet : retelecharge soar_install_v3.sh"
tail -n +"$((PAYLOAD_LINE + 1))" "$0" | base64 -d | tar xz -C "$SOAR_DIR" || die "Extraction impossible"
chmod +x "$SOAR_DIR"/*.sh 2>/dev/null
TMPD=$(mktemp -d); chmod 700 "$TMPD"
trap 'rm -rf "$TMPD"' EXIT

echo -e "${B}"
echo "  ============================================================"
echo "    SOAR - installation automatique (v3)"
echo "    n8n + VirusTotal + MISP + Gemini + Gmail + Controleur"
echo "  ============================================================"
echo -e "${N}  Fichiers du projet : $SOAR_DIR"

# ---------------------------------------------------------------- 1. checks
step "1/9 Verification de la VM"
command -v docker >/dev/null || die "Docker introuvable"
docker info >/dev/null 2>&1 || die "Docker inaccessible pour $USER (sudo usermod -aG docker $USER, puis reconnecte-toi)"
docker compose version >/dev/null 2>&1 || die "docker compose introuvable"
command -v python3 >/dev/null || die "python3 introuvable"
for t in curl openssl; do
  command -v "$t" >/dev/null || sudo apt-get install -y "$t" >>"$LOG" 2>&1 || die "$t introuvable"
done
[ -f "$MISP_DIR/docker-compose.yml" ] || die "MISP introuvable dans $MISP_DIR (git clone fait ?)"
[ -f "$MISP_DIR/.env" ] || cp "$MISP_DIR/template.env" "$MISP_DIR/.env"
ok "Docker, docker compose, python3, curl, openssl"

N8N_CT="${N8N_CT:-}"
if [ -z "$N8N_CT" ]; then
  for c in n8n-server n8n; do
    docker ps -a --format '{{.Names}}' | grep -qx "$c" && { N8N_CT="$c"; break; }
  done
fi
[ -n "$N8N_CT" ] || N8N_CT=$(docker ps -a --format '{{.Names}} {{.Image}}' | awk '$2 ~ /n8nio\/n8n(:|$)/ {print $1; exit}')
[ -n "$N8N_CT" ] || die "Conteneur n8n introuvable (docker ps -a)"
if [ "$(docker inspect -f '{{.State.Running}}' "$N8N_CT" 2>/dev/null)" != "true" ]; then
  docker start "$N8N_CT" >>"$LOG" 2>&1 || die "Impossible de demarrer $N8N_CT"
  sleep 8
fi
N8N_VER=$(docker exec "$N8N_CT" n8n --version 2>/dev/null | tail -1)
ok "n8n : conteneur $N8N_CT, version ${N8N_VER:-?}"

VM_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
[ -n "$VM_IP" ] || VM_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
ok "IP de la VM : ${VM_IP:-?}"

# ---------------------------------------------------------------- 2. memory
step "2/9 Memoire (MISP + n8n ont besoin d'environ 4 Go)"
mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
swap_mb=$(awk '/SwapTotal/ {print int($2/1024)}' /proc/meminfo)
ok "RAM ${mem_mb} Mo, swap ${swap_mb} Mo"
if [ $((mem_mb + swap_mb)) -lt 5800 ] && ! swapon --show=NAME --noheadings 2>/dev/null | grep -q swapfile_soar; then
  add_gb=$(( (6144 - mem_mb - swap_mb + 1023) / 1024 )); [ "$add_gb" -lt 2 ] && add_gb=2
  free_gb=$(df --output=avail -BG / | tail -1 | tr -dc '0-9')
  if [ "${free_gb:-0}" -gt $((add_gb + 4)) ]; then
    warn "Ajout d'un swap de ${add_gb} Go (mot de passe sudo demande) pour eviter que MISP manque de memoire"
    if sudo fallocate -l "${add_gb}G" /swapfile_soar && sudo chmod 600 /swapfile_soar \
       && sudo mkswap /swapfile_soar >>"$LOG" 2>&1 && sudo swapon /swapfile_soar; then
      grep -q swapfile_soar /etc/fstab || echo '/swapfile_soar none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
      ok "Swap active"
    else
      warn "Swap non cree : si MISP reste 'unhealthy', passe la VM a 4096 Mo dans VirtualBox"
    fi
  else
    warn "Disque presque plein : pas de swap ajoute"
  fi
fi

# ---------------------------------------------------------------- 3. MISP start
step "3/9 Demarrage de MISP en arriere-plan (premier demarrage : 5 a 15 min)"
envget() { grep -E "^$1=" "$MISP_DIR/.env" | tail -1 | cut -d= -f2-; }
envset() {
  if grep -qE "^$1=" "$MISP_DIR/.env"; then sed -i "s|^$1=.*|$1=$2|" "$MISP_DIR/.env"
  else echo "$1=$2" >> "$MISP_DIR/.env"; fi
}
MISP_KEY=$(envget ADMIN_KEY)
if [ "${#MISP_KEY}" -ne 40 ]; then
  MISP_KEY=$(openssl rand -hex 20); envset ADMIN_KEY "$MISP_KEY"; warn "Nouvelle cle API MISP generee"
fi
case "$(envget BASE_URL)" in http://*) ;; *) envset BASE_URL "http://localhost:8080" ;; esac
[ -n "$(envget INNODB_BUFFER_POOL_SIZE)" ] || envset INNODB_BUFFER_POOL_SIZE 256M
[ -n "$(envget ADMIN_ORG)" ] || envset ADMIN_ORG EPI-SOC
[ -n "$(envget ADMIN_PASSWORD)" ] || envset ADMIN_PASSWORD "$(openssl rand -base64 18 | tr -d "/+=")"
( umask 077; echo "$MISP_KEY" > "$HOME/misp-api-key.txt" )
MISP_PORT=$(envget NGINX_HTTP_PORT); MISP_PORT=${MISP_PORT:-80}
MISP_LOCAL="http://localhost:$MISP_PORT"
( cd "$MISP_DIR" && docker compose up -d >>"$LOG" 2>&1 ) &
ok "MISP demarre ($MISP_DIR). On prepare les cles pendant ce temps."

# ---------------------------------------------------------------- 4. secrets
step "4/9 Cles API (rien n'est affiche, rien n'est ecrit dans les workflows)"
VT_KEY=""
docker exec "$N8N_CT" n8n export:credentials --all --decrypted --output=/tmp/.soar_export.json >>"$LOG" 2>&1 \
  && VT_KEY=$(docker exec "$N8N_CT" node -e "const fs=require('fs'),f='/tmp/.soar_export.json';try{process.stdout.write(fs.readFileSync(f,'utf8'))}finally{fs.rmSync(f,{force:true})}" 2>>"$LOG" \
  | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for c in data if isinstance(data, list) else []:
    d = c.get("data") or {}
    if c.get("type") == "httpHeaderAuth" and str(d.get("name", "")).strip().lower() == "x-apikey" and d.get("value"):
        print(d["value"].strip()); break
')
if [ -n "$VT_KEY" ]; then
  ok "Cle VirusTotal du TP3 retrouvee dans n8n : reutilisee"
fi
vt_check() { printf 'header = "x-apikey: %s"\n' "$1" | curl -s -o /dev/null -w '%{http_code}' -m 20 -K - \
  "https://www.virustotal.com/api/v3/domains/example.com"; }
for i in 1 2 3; do
  if [ -z "$VT_KEY" ]; then read -rsp "  Cle API VirusTotal (virustotal.com > profil > API key) : " VT_KEY; echo; fi
  code=$(vt_check "$VT_KEY")
  case "$code" in
    200) ok "VirusTotal : cle valide"; break ;;
    429) ok "VirusTotal : cle valide (quota/minute atteint, normal)"; break ;;
    *)   err "VirusTotal a repondu HTTP $code (cle fausse ?)"; VT_KEY="" ;;
  esac
done
[ -n "$VT_KEY" ] || die "Cle VirusTotal obligatoire"

GEMINI_MODEL=""
for i in 1 2 3; do
  read -rsp "  Cle API Gemini (https://aistudio.google.com/apikey > Create API key) : " GEMINI_KEY; echo
  GEMINI_KEY=$(echo "$GEMINI_KEY" | tr -d '[:space:]')
  GEMINI_MODEL=$(GEMINI_KEY="$GEMINI_KEY" python3 - <<'PY'
import json, os, re, urllib.request, urllib.error
key = os.environ["GEMINI_KEY"]
base = "https://generativelanguage.googleapis.com/v1beta/"
def call(path, body=None):
    req = urllib.request.Request(base + path, headers={"x-goog-api-key": key, "Content-Type": "application/json"},
                                 data=json.dumps(body).encode() if body else None)
    with urllib.request.urlopen(req, timeout=40) as r:
        return json.load(r)
try:
    models = call("models?pageSize=1000").get("models", [])
except urllib.error.HTTPError as e:
    print("ERR HTTP %s %s" % (e.code, e.read().decode("utf-8", "replace")[:160].replace("\n", " ")))
    raise SystemExit
except Exception as e:
    print("ERR %s" % e)
    raise SystemExit
bad = ("image", "tts", "audio", "live", "thinking", "embedding", "native", "robotics", "computer", "exp")
cands = []
for m in models:
    name = m.get("name", "")
    low = name.lower()
    if "generateContent" not in m.get("supportedGenerationMethods", []):
        continue
    if "gemini" not in low or "flash" not in low or any(b in low for b in bad):
        continue
    nums = re.findall(r"\d+(?:\.\d+)?", low.replace("models/", ""))
    ver = float(nums[0]) if nums else 0.0
    cands.append(("preview" not in low, "lite" not in low, ver, "latest" not in low, name))
cands.sort(reverse=True)
for c in cands[:8]:
    try:
        r = call(c[-1] + ":generateContent", {"contents": [{"parts": [{"text": "Reponds juste OK"}]}]})
        if r.get("candidates"):
            print(c[-1])
            raise SystemExit
    except urllib.error.HTTPError:
        continue
    except SystemExit:
        raise
    except Exception:
        continue
print("ERR aucun modele Flash utilisable avec cette cle")
PY
)
  case "$GEMINI_MODEL" in
    models/*) ok "Gemini : cle valide, modele choisi automatiquement : $GEMINI_MODEL"; break ;;
    *) err "Gemini : ${GEMINI_MODEL:-pas de reponse}"; GEMINI_MODEL="" ;;
  esac
done
if [ -z "$GEMINI_MODEL" ]; then
  warn "Gemini non verifie : on continue avec models/gemini-flash-latest (a corriger dans n8n si erreur)"
  GEMINI_MODEL="models/gemini-flash-latest"
fi

SMTP_OK=0
for i in 1 2 3; do
  read -rp  "  Ton adresse Gmail : " GMAIL_USER
  GMAIL_USER=$(echo "$GMAIL_USER" | tr -d '[:space:]')
  read -rsp "  Mot de passe d'application Gmail (16 lettres, https://myaccount.google.com/apppasswords) : " GMAIL_PASS; echo
  GMAIL_PASS=$(echo "$GMAIL_PASS" | tr -d '[:space:]')
  res=$(GMAIL_USER="$GMAIL_USER" GMAIL_PASS="$GMAIL_PASS" python3 - <<'PY'
import os, smtplib, ssl
try:
    s = smtplib.SMTP_SSL("smtp.gmail.com", 465, timeout=20, context=ssl.create_default_context())
    s.login(os.environ["GMAIL_USER"], os.environ["GMAIL_PASS"])
    s.quit()
    print("OK")
except smtplib.SMTPAuthenticationError as e:
    print("AUTH %s" % e.smtp_code)
except Exception as e:
    print("ERR %s" % e)
PY
)
  case "$res" in
    OK) ok "Gmail SMTP : connexion reussie"; SMTP_OK=1; break ;;
    AUTH*) err "Gmail refuse ($res) : il faut un MOT DE PASSE D'APPLICATION (validation en 2 etapes activee), pas ton mot de passe normal" ;;
    *) err "SMTP : $res" ;;
  esac
done
[ "$SMTP_OK" = 1 ] || warn "Gmail non verifie : les emails echoueront tant que la credential 'Gmail SMTP (SOAR)' n'est pas corrigee"
[ -n "$GMAIL_USER" ] || die "Adresse Gmail obligatoire"

if [ ! -s "$HOME/.soar_token" ]; then ( umask 077; openssl rand -hex 24 > "$HOME/.soar_token" ); fi
SOAR_TOKEN=$(cat "$HOME/.soar_token")
ok "Jeton secret du webhook : ~/.soar_token (droits 600)"

# ---------------------------------------------------------------- 5. n8n import (before MISP is ready)
if [ "$MISP_PORT" = 80 ]; then MISP_URL="http://$VM_IP"; else MISP_URL="http://$VM_IP:$MISP_PORT"; fi
n8n_import() {
:
VT_KEY="$VT_KEY" MISP_KEY="$MISP_KEY" GEMINI_KEY="$GEMINI_KEY" GMAIL_USER="$GMAIL_USER" GMAIL_PASS="$GMAIL_PASS" \
SOAR_TOKEN="$SOAR_TOKEN" MISP_URL="$MISP_URL" GEMINI_MODEL="$GEMINI_MODEL" SOAR_DIR="$SOAR_DIR" TMPD="$TMPD" \
python3 - <<'PY' || die "Preparation des fichiers n8n impossible"
import json, os
e = os.environ
creds = [
    {"id": "soarCredVirusTot", "name": "VirusTotal API (SOAR)", "type": "httpHeaderAuth",
     "data": {"name": "x-apikey", "value": e["VT_KEY"]}},
    {"id": "soarCredMispApi1", "name": "MISP API (SOAR)", "type": "httpHeaderAuth",
     "data": {"name": "Authorization", "value": e["MISP_KEY"]}},
    {"id": "soarCredGemini01", "name": "Google Gemini API (SOAR)", "type": "googlePalmApi",
     "data": {"host": "https://generativelanguage.googleapis.com", "apiKey": e["GEMINI_KEY"]}},
    {"id": "soarCredSmtpMail", "name": "Gmail SMTP (SOAR)", "type": "smtp",
     "data": {"user": e["GMAIL_USER"], "password": e["GMAIL_PASS"], "host": "smtp.gmail.com", "port": 465,
              "secure": True, "disableStartTls": False}},
    {"id": "soarCredWebhookT", "name": "SOAR Webhook Token", "type": "httpHeaderAuth",
     "data": {"name": "X-SOAR-Token", "value": e["SOAR_TOKEN"]}},
]
fd = os.open(os.path.join(e["TMPD"], "creds.json"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(creds, f)
for name in ("SOAR_Final_VT_MISP_Gemini_Email_v2.json", "SOAR_Controleur_Error_Workflow_v2.json"):
    txt = open(os.path.join(e["SOAR_DIR"], "templates", name), encoding="utf-8").read()
    txt = (txt.replace("__MISP_URL__", e["MISP_URL"]).replace("__GEMINI_MODEL__", e["GEMINI_MODEL"])
              .replace("__EMAIL__", e["GMAIL_USER"]))
    json.loads(txt)
    open(os.path.join(e["SOAR_DIR"], name), "w", encoding="utf-8").write(txt)
PY
ct_put() { docker exec -i "$N8N_CT" node -e "require('fs').writeFileSync(process.argv[1], require('fs').readFileSync(0), {mode: 0o600})" "$2" < "$1"; }
ct_rm()  { docker exec "$N8N_CT" node -e "for (const f of process.argv.slice(1)) require('fs').rmSync(f, {force: true})" "$@" >/dev/null 2>&1; }
n8n_cli() { docker exec "$N8N_CT" n8n "$@" >>"$LOG" 2>&1; }

ct_put "$TMPD/creds.json" /tmp/soar_creds.json || die "Copie des credentials impossible"
n8n_cli import:credentials --input=/tmp/soar_creds.json; rc=$?
ct_rm /tmp/soar_creds.json; rm -f "$TMPD/creds.json"
[ $rc = 0 ] || die "Import des credentials refuse par n8n"
ok "5 credentials importees et chiffrees par n8n (VirusTotal, MISP, Gemini, Gmail, jeton webhook)"

ct_put "$SOAR_DIR/SOAR_Controleur_Error_Workflow_v2.json" /tmp/soar_ctrl.json
ct_put "$SOAR_DIR/SOAR_Final_VT_MISP_Gemini_Email_v2.json" /tmp/soar_main.json
n8n_cli import:workflow --input=/tmp/soar_ctrl.json || die "Import du controleur refuse"
n8n_cli import:workflow --input=/tmp/soar_main.json || die "Import du workflow principal refuse"
ct_rm /tmp/soar_ctrl.json /tmp/soar_main.json
ok "2 workflows importes (controleur + architecture finale)"

publish() {
  n8n_cli publish:workflow --id="$1" || n8n_cli update:workflow --id="$1" --active=true
}
publish "$CTRL_ID" && publish "$MAIN_ID" || die "Publication refusee : publie les 2 workflows dans l'interface n8n"
ok "Workflows publies (controleur d'abord, puis principal avec Settings > Error workflow = controleur)"

docker restart "$N8N_CT" >>"$LOG" 2>&1
for i in $(seq 1 60); do
  curl -s -m 3 "$N8N_URL/healthz" 2>/dev/null | grep -q ok && break; sleep 3
done
sleep 5
ok "n8n redemarre : $N8N_URL"
}
step "5/9 n8n : credentials + workflows + publication (MISP sera branche ensuite)"
n8n_import

# ---------------------------------------------------------------- 6. quick test
step "6/9 Test rapide de n8n (sans attendre MISP)"
code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -X POST -H 'Content-Type: application/json' -d '{}' \
  "$N8N_URL/webhook/soar-alert")
case "$code" in
  403|401) ok "Webhook publie et protege : alerte sans jeton rejetee (HTTP $code)" ;;
  404) warn "Webhook introuvable (404) : ouvre le workflow dans n8n et clique Publish" ;;
  *) warn "Webhook : HTTP $code" ;;
esac
( cd "$SOAR_DIR" && python3 alert_generator_v4.py normale | sed 's/^/      /' )
ok "n8n est pret : tu peux deja ouvrir n8n et Gmail (le scenario misp attend MISP)"

# ---------------------------------------------------------------- 5. wait MISP
step "7/9 Attente de MISP (API $MISP_LOCAL) - max 15 min"
misp_ready() {
  printf 'header = "Authorization: %s"\nheader = "Accept: application/json"\n' "$MISP_KEY" \
    | curl -s -m 8 -K - "$MISP_LOCAL/servers/getVersion" 2>/dev/null | grep -q '"version"'
}
MISP_OK=0; start=$(date +%s)
while true; do
  if misp_ready; then MISP_OK=1; echo; ok "MISP repond (API + cle OK)"; break; fi
  el=$(( $(date +%s) - start ))
  [ "$el" -gt 900 ] && { echo; break; }
  st=$(cd "$MISP_DIR" && docker compose ps --format '{{.Service}}={{.State}}/{{.Health}}' 2>/dev/null | tr '\n' ' ')
  printf "\r  ... %2d min %02d s  %s" $((el / 60)) $((el % 60)) "${st:0:90}"
  sleep 10
done
if [ "$MISP_OK" != 1 ]; then
  warn "MISP n'est pas pret apres 15 min. Le workflow marche quand meme (section MISP = 'MISP indisponible')."
  warn "Plus tard : cd ~/misp-docker && docker compose ps ; puis relance ce script."
  (cd "$MISP_DIR" && docker compose ps) | tee -a "$LOG"
fi

# ---------------------------------------------------------------- 6. MISP seed
step "8/9 MISP : evenement de test + connexion n8n -> MISP"
if [ "$MISP_OK" = 1 ]; then
  MISP_KEY="$MISP_KEY" MISP_LOCAL="$MISP_LOCAL" python3 - <<'PY' | tee -a "$LOG"
import json, os, urllib.request
key, base = os.environ["MISP_KEY"], os.environ["MISP_LOCAL"]
H = {"Authorization": key, "Accept": "application/json", "Content-Type": "application/json"}
def post(path, body):
    req = urllib.request.Request(base + path, data=json.dumps(body).encode(), headers=H, method="POST")
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)
found = post("/attributes/restSearch", {"returnFormat": "json", "value": "203.0.113.66"})
if found.get("response", {}).get("Attribute"):
    print("  OK  IOC deja presents dans MISP (event #%s)" % found["response"]["Attribute"][0]["event_id"])
else:
    ev = post("/events/add", {"Event": {
        "info": "TP SOAR - Campagne brute force SSH (IOC de test)",
        "distribution": 0, "threat_level_id": 1, "analysis": 2,
        "Attribute": [
            {"type": "ip-src", "category": "Network activity", "value": "203.0.113.66", "to_ids": True,
             "comment": "IP source de brute force observee par le SOC"},
            {"type": "domain", "category": "Network activity", "value": "update-secure-login.example",
             "to_ids": True, "comment": "Domaine de phishing lie a la campagne"}]}})
    print("  OK  Evenement MISP cree : #%s %s" % (ev["Event"]["id"], ev["Event"]["info"]))
check = post("/attributes/restSearch", {"returnFormat": "json", "value": ["example.com", "203.0.113.66"]})
print("  OK  Verification restSearch : %d IOC trouve(s) pour 203.0.113.66" % len(check.get("response", {}).get("Attribute", [])))
PY
else
  warn "Ignore (MISP pas pret)"
fi

ct_misp() {
  docker exec -e K="$MISP_KEY" -e U="$1" "$N8N_CT" node -e "fetch(process.env.U+'/servers/getVersion',{headers:{Authorization:process.env.K,Accept:'application/json'},signal:AbortSignal.timeout(8000)}).then(r=>r.text()).then(t=>process.exit(t.includes('\"version\"')?0:2)).catch(()=>process.exit(1))" >/dev/null 2>&1
}
if [ "$MISP_OK" = 1 ]; then
  if ct_misp "$MISP_URL"; then
    ok "n8n joint MISP via $MISP_URL"
  else
    NGINX_CID=$(cd "$MISP_DIR" && docker compose ps -q misp-nginx 2>/dev/null)
    MISP_NET=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$NGINX_CID" 2>/dev/null | awk '{print $1}')
    [ -n "$MISP_NET" ] && docker network connect "$MISP_NET" "$N8N_CT" >>"$LOG" 2>&1
    if ct_misp "http://misp-nginx:8080"; then
      MISP_URL="http://misp-nginx:8080"; ok "n8n joint MISP via le reseau Docker $MISP_NET ($MISP_URL)"
      n8n_import
    else
      warn "n8n ne joint pas MISP : on garde $MISP_URL (section MISP = 'MISP indisponible')"
    fi
  fi
else
  warn "MISP pas pret : URL par defaut $MISP_URL"
fi


# ---------------------------------------------------------------- 9. tests
step "9/9 Test complet"
cd "$SOAR_DIR" || exit 1
if [ "$MISP_OK" = 1 ]; then
  echo "  Test complet avec le scenario 'misp' (VirusTotal + MISP + Gemini + email) :"
  python3 alert_generator_v4.py misp | sed 's/^/      /'
else
  warn "MISP pas pret : relance plus tard  python3 alert_generator_v4.py misp  (ou relance ce script)"
fi

cat <<EOF

$(echo -e "${G}")  ============================================================
    INSTALLATION TERMINEE
  ============================================================$(echo -e "${N}")
  n8n         : $N8N_URL  (workflows "SOAR - Architecture finale" + "SOAR - Controleur")
  MISP (API)  : $MISP_URL  depuis n8n
  Gmail       : $GMAIL_USER  -> regarde ta boite de reception
  Dossier     : $SOAR_DIR

  Demo video (pas a pas) :  bash $SOAR_DIR/demo_soar_v1.sh
  Une alerte  :  cd $SOAR_DIR && python3 alert_generator_v4.py vt|misp|normale|panne
  Sans jeton  :  python3 alert_generator_v4.py vt --no-token     (doit etre REJETEE)

  Interface MISP depuis Windows (PowerShell, nouvelle fenetre, la laisser ouverte) :
      ssh -p 2222 -L 8080:localhost:$MISP_PORT $USER@127.0.0.1
  puis navigateur : http://localhost:8080  (admin@admin.test / mot de passe : ADMIN_PASSWORD dans ~/misp-docker/.env)
EOF
exit 0
__SOAR_PAYLOAD__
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
