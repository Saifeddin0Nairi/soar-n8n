#!/usr/bin/env bash
# SOAR - Demo live (v1) - Saif Eddin Nairi
# bash demo_live_v1.sh       -> mode TEST : les noeuds s'allument dans l'editeur n8n
# bash demo_live_v1.sh prod  -> mode PRODUCTION : resultats dans l'onglet Executions
cd ~/soar-project/final 2>/dev/null || { echo "Dossier ~/soar-project/final introuvable"; exit 1; }
N8N_URL="${N8N_URL:-http://localhost:5678}"
MISP_LOCAL="${MISP_LOCAL:-http://localhost}"
MODE="${1:-test}"
C='\033[1;36m'; G='\033[1;32m'; R='\033[1;31m'; Y='\033[1;33m'; N='\033[0m'

title() { echo; echo -e "${C}============================================================"; echo "  $1"; echo -e "============================================================${N}"; }
pause() { echo; read -rp "  [Entree] pour continuer... " _; }
say()   { echo -e "  ${Y}>> $1${N}"; }

run() {
  local sc="$1"; shift
  while true; do
    if [ "$MODE" = test ] && [ "$*" = "" ]; then
      read -rp "  >> Clique 'Execute' dans l'editeur n8n, puis appuie sur [Entree]... " _ || return
      out=$(python3 alert_generator_v4.py "$sc" --test 2>&1 | tee /dev/tty)
    else
      out=$(python3 alert_generator_v4.py "$sc" "$@" 2>&1 | tee /dev/tty)
    fi
    if [ "$MODE" = test ] && [ "$*" = "" ] && echo "$out" | grep -q "HTTP 404"; then
      echo -e "  ${Y}!!${N} n8n n'ecoutait pas : clique 'Execute' (moins de 2 min avant) puis reessaie."
      read -rp "  Reessayer ? [O/n] " r || return; [ "${r,,}" = "n" ] && return
    else
      return
    fi
  done
}

clear
title "Verification avant la demo (mode : $MODE)"
curl -s -m 5 "$N8N_URL/healthz" | grep -q ok && echo -e "  ${G}OK${N}  n8n repond ($N8N_URL)" \
  || echo -e "  ${R}KO${N}  n8n ne repond pas -> docker restart n8n-server (attendre 1 min)"
code=$(curl -s -o /dev/null -w '%{http_code}' -m 8 -X POST -H 'Content-Type: application/json' -d '{}' "$N8N_URL/webhook/soar-alert")
case "$code" in
  401|403) echo -e "  ${G}OK${N}  workflow SOAR publie et protege (sans jeton -> $code)" ;;
  *)       echo -e "  ${R}KO${N}  webhook de production : HTTP $code -> ouvrir le workflow et cliquer Publish" ;;
esac
KEY=$(cat ~/misp-api-key.txt 2>/dev/null)
curl -s -m 8 -H "Authorization: $KEY" -H "Accept: application/json" "$MISP_LOCAL/servers/getVersion" | grep -q '"version"' \
  && echo -e "  ${G}OK${N}  MISP repond" || echo -e "  ${Y}!!${N}  MISP ne repond pas -> cd ~/misp-docker && docker compose up -d"
[ -s ~/.soar_token ] && echo -e "  ${G}OK${N}  jeton secret present (~/.soar_token)" || echo -e "  ${R}KO${N}  jeton ~/.soar_token absent"
pause

title "1/7 - Les services tournent dans Docker"
docker ps --format 'table {{.Names}}\t{{.Status}}' 2>/dev/null | grep -Ei 'NAMES|n8n|misp'
say "n8n = le cerveau SOAR ; MISP = la base de Threat Intelligence"
pause

title "2/7 - MISP : IOC deja connus (Threat Intelligence)"
MISP_KEY="$KEY" MISP_LOCAL="$MISP_LOCAL" python3 - <<'PY'
import json, os, urllib.request
req = urllib.request.Request(os.environ["MISP_LOCAL"] + "/attributes/restSearch",
    data=json.dumps({"returnFormat": "json", "value": ["203.0.113.66", "update-secure-login.example"]}).encode(),
    headers={"Authorization": os.environ["MISP_KEY"], "Accept": "application/json", "Content-Type": "application/json"})
try:
    for a in json.load(urllib.request.urlopen(req, timeout=30))["response"]["Attribute"]:
        print("  IOC %-28s %-7s event #%-3s %s" % (a["value"], a["type"], a["event_id"], a.get("Event", {}).get("info", "")))
except Exception as e:
    print("  MISP indisponible :", e)
PY
say "L'IP 203.0.113.66 est connue : elle sera BLOQUEE si elle attaque"
pause

title "3/7 - Alerte CRITICAL (Brute Force SSH) : IP connue dans MISP -> BLOQUER"
run misp
say "Montrer : chemin vert dans n8n, sortie MISP, analyse Gemini, puis l'email BLOQUER dans Gmail"
pause

title "4/7 - Alerte HIGH (Brute Force, google.com) : rien de connu -> LAISSER PASSER"
run vt
say "0 detection VirusTotal ne veut pas dire sur : on laisse passer SOUS SURVEILLANCE"
pause

title "5/7 - Alerte LOW (Port Scan) : priorite NORMALE -> surveillance"
run normale
say "Pas d'enrichissement pour une alerte faible : on garde VirusTotal et l'IA pour l'important"
pause

title "6/7 - Bonus CONTROLEUR : panne simulee (production, NE PAS cliquer Execute)"
run panne --prod
say "Ouvrir Gmail : email [SOAR] PANNE avec le noeud en echec et le lien de l'execution"
pause

title "7/7 - Bonus SECURITE : fausse alerte SANS jeton secret"
run vt --no-token
say "403 : le webhook refuse toute alerte sans jeton (anti-usurpation)"

title "FIN DE LA DEMO"
echo "  Gmail : rapports BLOQUER / LAISSER PASSER + email PANNE"
echo "  n8n   : onglet Executions = historique de chaque alerte"
echo
