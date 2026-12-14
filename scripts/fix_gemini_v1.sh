#!/usr/bin/env bash
cd ~/soar-project/final 2>/dev/null || { echo "Dossier ~/soar-project/final introuvable"; exit 1; }
CT=n8n-server; WF=soarFinalMainWf1
SRC=SOAR_Final_VT_MISP_Gemini_Email_v2.json; DST=SOAR_Final_VT_MISP_Gemini_Email_v3.json
N8N_URL="${N8N_URL:-http://localhost:5678}"; LOG=fix_gemini_v1.log
[ -f "$SRC" ] || { echo "$SRC introuvable dans ~/soar-project/final"; exit 1; }
: > "$LOG"
echo "== 1/4 Cle Gemini lue dans n8n (jamais affichee)"
docker exec $CT n8n export:credentials --all --decrypted --output=/tmp/.soar_export.json >>"$LOG" 2>&1
GEMINI_KEY=$(docker exec $CT node -e "const fs=require('fs'),f='/tmp/.soar_export.json';try{process.stdout.write(fs.readFileSync(f,'utf8'))}finally{fs.rmSync(f,{force:true})}" 2>>"$LOG" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
creds = [c for c in (data if isinstance(data, list) else []) if c.get("type") == "googlePalmApi" and (c.get("data") or {}).get("apiKey")]
creds.sort(key=lambda c: 0 if c.get("id") == "soarCredGemini01" else 1)
if creds:
    print(creds[0]["data"]["apiKey"].strip())
')
[ -n "$GEMINI_KEY" ] || { echo "   Cle Gemini introuvable dans n8n (voir $LOG)"; exit 1; }
echo "   OK"
echo "== 2/4 Test des modeles Gemini (le 1er qui repond est garde)"
MODEL=$(GEMINI_KEY="$GEMINI_KEY" GEMINI_BASE="${GEMINI_BASE:-https://generativelanguage.googleapis.com/v1beta/}" python3 - <<'PY'
import json, os, re, sys, time, urllib.request, urllib.error
key, base = os.environ["GEMINI_KEY"], os.environ["GEMINI_BASE"]
def call(path, body=None, t=40):
    req = urllib.request.Request(base + path, headers={"x-goog-api-key": key, "Content-Type": "application/json"},
                                 data=json.dumps(body).encode() if body else None)
    with urllib.request.urlopen(req, timeout=t) as r:
        return json.load(r)
try:
    models = call("models?pageSize=1000").get("models", [])
except Exception as e:
    print("   liste des modeles impossible : %s" % e, file=sys.stderr)
    models = []
bad = ("image", "tts", "audio", "live", "embedding", "native", "robotics", "computer")
cands = []
for m in models:
    n = m.get("name", ""); low = n.lower()
    if "generateContent" not in m.get("supportedGenerationMethods", []):
        continue
    if "gemini" not in low or "flash" not in low or any(b in low for b in bad):
        continue
    nums = re.findall(r"\d+(?:\.\d+)?", low.replace("models/", ""))
    stable = "preview" not in low and "exp" not in low
    cands.append((stable, float(nums[0]) if nums else 0.0, "lite" in low, n))
cands.sort(reverse=True)
order = ["models/gemini-3.8-flash"] + [c[-1] for c in cands]
seen = set()
for n in order:
    if n in seen:
        continue
    seen.add(n)
    if len(seen) > 8:
        break
    t0 = time.time()
    try:
        ok = bool(call(n + ":generateContent", {"contents": [{"parts": [{"text": "Reponds juste OK"}]}]}).get("candidates"))
        code = 200
    except urllib.error.HTTPError as e:
        ok, code = False, e.code
    except Exception as e:
        ok, code = False, type(e).__name__
    print("   %s %-8s %5.1fs  %s" % ("OK" if ok else "--", code, time.time() - t0, n), file=sys.stderr)
    if ok:
        print(n)
        break
PY
)
unset GEMINI_KEY
[ -n "$MODEL" ] || { echo "   Aucun modele ne repond maintenant (surcharge/quota Google). Rien n'a ete modifie. Reessaie dans 1-2 min."; exit 1; }
echo "   >> modele choisi : $MODEL"
echo "== 3/4 Workflow v3 (modele + Retry On Fail) : import, publication, redemarrage n8n"
python3 - "$SRC" "$DST" "$MODEL" <<'PY' || { echo "   Modification du JSON impossible"; exit 1; }
import json, sys
src, dst, model = sys.argv[1:4]
w = json.load(open(src, encoding="utf-8"))
for wf in (w if isinstance(w, list) else [w]):
    for n in wf["nodes"]:
        if n["type"].endswith("lmChatGoogleGemini"):
            n["parameters"]["modelName"] = model
        if n["type"].endswith("chainLlm"):
            n.update(retryOnFail=True, maxTries=3, waitBetweenTries=5000)
json.dump(w, open(dst, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("   " + dst + " ecrit")
PY
docker exec -i $CT node -e "require('fs').writeFileSync('/tmp/m.json', require('fs').readFileSync(0))" < "$DST" 2>>"$LOG"
docker exec $CT n8n import:workflow --input=/tmp/m.json >>"$LOG" 2>&1 || { echo "   Import refuse :"; tail -5 "$LOG"; exit 1; }
docker exec $CT n8n publish:workflow --id=$WF >>"$LOG" 2>&1 \
  || docker exec $CT n8n update:workflow --id=$WF --active=true >>"$LOG" 2>&1 \
  || { echo "   Publication refusee :"; tail -5 "$LOG"; exit 1; }
docker restart $CT >>"$LOG" 2>&1
printf "   attente de n8n"
c=000
for i in $(seq 1 60); do
  c=$(curl -s -o /dev/null -m 5 -w "%{http_code}" -X POST -H "Content-Type: application/json" -d '{}' "$N8N_URL/webhook/soar-alert")
  case "$c" in 401|403) break ;; esac
  printf "."; sleep 3
done
case "$c" in 401|403) echo " pret (webhook protege : $c)" ;; *) echo " webhook pas encore pret ($c), on tente quand meme" ;; esac
echo "== 4/4 Test reel (production) : scenario misp"
python3 alert_generator_v4.py misp
echo
echo "Modele Gemini utilise : $MODEL"
echo "Si HTTP 200 + BLOQUER : c'est bon. Rafraichis n8n (F5) avant de toucher au workflow."
echo "Demo : bash ~/soar-project/final/demo_live_v1.sh prod"
