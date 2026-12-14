import json
import urllib.request
import urllib.error
from datetime import datetime, timezone

# Remplacer par l'URL exacte du Webhook n8n
WEBHOOK_URL = (
    "http://localhost:5678/webhook/security-alert"
)

# Alerte fictive pour le laboratoire
alert = {
    "alert_id": "ALT-001",
    "attack_type": "Brute Force",
    "severity": "HIGH",
    "source_ip": "192.168.10.25",
    "failed_attempts": 20,
    "domain": "google.com",
    "timestamp": datetime.now(timezone.utc).isoformat()
}

# Conversion de l'alerte en JSON
data = json.dumps(alert).encode("utf-8")

# Préparation de la requête HTTP POST
request = urllib.request.Request(
    WEBHOOK_URL,
    data=data,
    headers={"Content-Type": "application/json"},
    method="POST"
)

# Envoi de l'alerte à n8n
try:
    with urllib.request.urlopen(request, timeout=10) as response:
        print("Alerte envoyée avec succès !")
        print("Code HTTP :", response.status)
        print("Réponse n8n :", response.read().decode("utf-8"))

except urllib.error.URLError as error:
    print("Erreur lors de l'envoi :", error)
