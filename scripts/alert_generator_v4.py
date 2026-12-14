"""SOAR lab - Python alert generator v4 (simulates a SIEM / IDS / firewall / EDR).

v4: final architecture (webhook path "soar-alert", secret token, shows the SOAR result).

Usage (in the VM):
    python3 alert_generator_v4.py vt         # HIGH, domain google.com      -> VirusTotal + MISP + Gemini + email
    python3 alert_generator_v4.py misp       # CRITICAL, IP known in MISP   -> A_VERIFIER -> BLOQUER
    python3 alert_generator_v4.py normale    # LOW                          -> priorite NORMALE -> LAISSER PASSER
    python3 alert_generator_v4.py panne      # self-test: simulated failure -> controller email (bonus)
    python3 alert_generator_v4.py vt --no-token   # fake alert without the secret token -> rejected (403)
"""
import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

BASE = os.environ.get("N8N_BASE", "http://localhost:5678")
PATH = "soar-alert"
TOKEN_HEADER = "X-SOAR-Token"
TOKEN_FILE = Path.home() / ".soar_token"

SCENARIOS = {
    "vt": {"alert_id": "ALT-101", "attack_type": "Brute Force", "severity": "HIGH",
           "source_ip": "192.168.10.25", "failed_attempts": 20, "domain": "google.com"},
    "misp": {"alert_id": "ALT-102", "attack_type": "Brute Force SSH", "severity": "CRITICAL",
             "source_ip": "203.0.113.66", "failed_attempts": 57, "domain": "example.com"},
    "normale": {"alert_id": "ALT-103", "attack_type": "Port Scan", "severity": "LOW",
                "source_ip": "192.168.10.40", "failed_attempts": 0, "domain": "example.org"},
    "panne": {"alert_id": "ALT-999", "attack_type": "TEST_CONTROLEUR", "severity": "HIGH",
              "source_ip": "127.0.0.1", "failed_attempts": 0, "domain": "example.com"},
}


def read_token():
    token = os.environ.get("SOAR_TOKEN", "").strip()
    if not token and TOKEN_FILE.exists():
        token = TOKEN_FILE.read_text(encoding="utf-8").strip()
    return token


def show_result(raw):
    try:
        data = json.loads(raw)
    except ValueError:
        print("Réponse n8n :", raw[:300])
        return
    if isinstance(data, list) and data:
        data = data[0]
    if not isinstance(data, dict):
        print("Réponse n8n :", raw[:300])
        return
    print("\n----- Résultat SOAR -----")
    for key in ("alert_id", "statut", "priorite", "virustotal_malicious", "misp", "reponse_action",
                "ia_recommandation", "email", "execution_n8n"):
        if key in data:
            print(f"  {key:22}: {data[key]}")
    if not any(k in data for k in ("statut", "alert_id")):
        print("  " + json.dumps(data, ensure_ascii=False)[:300])
    print("-------------------------")


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    scenario = args[0] if args else "vt"
    if scenario not in SCENARIOS:
        print("Scenario inconnu. Choisir parmi :", ", ".join(SCENARIOS))
        sys.exit(1)

    mode = "webhook-test" if "--test" in sys.argv else "webhook"
    url = f"{BASE}/{mode}/{PATH}"

    alert = dict(SCENARIOS[scenario])
    alert["timestamp"] = datetime.now(timezone.utc).isoformat()

    headers = {"Content-Type": "application/json"}
    if "--no-token" in sys.argv:
        print("Mode attaque : envoi SANS jeton secret (fausse alerte)")
    else:
        token = read_token()
        if token:
            headers[TOKEN_HEADER] = token
        else:
            print("Attention : aucun jeton trouvé (~/.soar_token ou SOAR_TOKEN).")

    print(f"Scenario : {scenario}  ->  POST {url}")
    print(json.dumps(alert, indent=2, ensure_ascii=False))
    print("Traitement SOAR en cours (VirusTotal, MISP, Gemini, email)...")

    request = urllib.request.Request(url, data=json.dumps(alert).encode("utf-8"), headers=headers, method="POST")
    try:
        with urllib.request.urlopen(request, timeout=300) as response:
            print("Alerte traitée : HTTP", response.status)
            show_result(response.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as error:
        body = error.read().decode("utf-8", "replace")[:300]
        print("HTTP", error.code, error.reason, "-", body)
        if error.code in (401, 403):
            print("-> Alerte REJETÉE : jeton absent ou faux (webhook protégé). C'est le comportement attendu.")
        elif error.code == 404:
            print("-> Workflow non publié, ou mauvais chemin de webhook.")
        elif error.code == 500 and scenario == "panne":
            print("-> Panne simulée : le contrôleur SOAR envoie l'email \"[SOAR] PANNE\". C'est le comportement attendu.")
        elif error.code == 500:
            print("-> Le workflow a échoué : voir n8n > Executions. Le contrôleur envoie un email de panne.")
    except urllib.error.URLError as error:
        print("Erreur lors de l'envoi :", error)


if __name__ == "__main__":
    main()
