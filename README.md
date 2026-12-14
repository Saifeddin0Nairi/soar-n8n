# SOAR platform with n8n: VirusTotal · MISP · Google Gemini · Email

A small **SOAR** (Security Orchestration, Automation and Response) platform built with **n8n**.
It receives security alerts, sorts them by severity and enriches them with threat intelligence
(**VirusTotal** and **MISP**). **Google Gemini** writes an analysis of each alert. The platform then
decides to **block** or **allow** the source and sends a **SOC report by email**.
A second workflow, the **controller**, emails the team when anything fails.

> Final project of the SOAR module, 5th year Cybersecurity Engineering, EPI Digital School (Sousse), 2026.
> Workflow names, node names and emails are in French, as in the course.

**SOC analyst report (PDF, 5 pages):** [docs/SOAR_SOC_Analyst_Report_v2.pdf](docs/SOAR_SOC_Analyst_Report_v2.pdf):
architecture and ports, the playbook, test evidence, a real incident, 8 rated findings, a remediation roadmap and the
business impact.

---

## Architecture

### Infrastructure and ports

![Architecture: Windows host, VirtualBox NAT, Ubuntu VM, Docker containers, public APIs and ports](docs/architecture_v2.png)

| From | To | Port and protocol | Purpose |
|---|---|---|---|
| PC browser | n8n | `127.0.0.1:5678` → VM 5678 → container 5678 (HTTP) | n8n editor, executions |
| PC browser | MISP | `127.0.0.1:8080` → VM 80 → misp-nginx 80 (HTTP) | MISP web interface |
| PC PowerShell | VM | `127.0.0.1:2222` → VM 22 (SSH) | admin shell, `scp` |
| Python script (in the VM) | n8n | `localhost:5678` (HTTP POST) | sends alerts to `/webhook/soar-alert` |
| n8n container | MISP | `10.0.2.15:80` (HTTP POST) | IOC search, `/attributes/restSearch` |
| n8n container | VirusTotal, Gemini | 443 (HTTPS, outbound NAT) | domain reputation, AI analysis |
| n8n container | Gmail | `smtp.gmail.com:465` (SMTP over SSL) | SOC reports and failure emails |

- The three VirtualBox forwarding rules listen on `127.0.0.1` only. n8n, MISP and SSH are reachable from
  the PC itself, not from the local network.
- Inside the n8n container, `localhost` is the container itself. So n8n calls MISP through the VM address
  `10.0.2.15`, where Docker publishes misp-nginx on port 80.

### Workflow logic

```mermaid
flowchart TD
    GEN["Python alert generator<br/>(simulated SIEM)"] -->|"POST + X-SOAR-Token"| WH["n8n Webhook<br/>/webhook/soar-alert"]
    WH --> SEV{"Severity HIGH<br/>or CRITICAL?"}
    SEV -->|no| NORM["Priority NORMAL<br/>no enrichment"]
    SEV -->|yes| VT["VirusTotal<br/>domain reputation"]
    VT -->|ok| MISP["MISP<br/>IP or domain known as IOC?"]
    VT -.->|API error| ERR["Enrichment error<br/>manual check"]
    MISP --> THR{"Threat found?<br/>VT malicious > 0<br/>or MISP match"}
    THR -->|yes| SUS["A_VERIFIER"]
    THR -->|no| CLEAN["ANALYSE_A_COMPLETER"]
    NORM --> REP["Report data"]
    ERR --> REP
    SUS --> REP
    CLEAN --> REP
    REP --> AI["Gemini analysis<br/>Basic LLM Chain"]
    AI --> DEC["Response decision<br/>BLOQUER or LAISSER PASSER"]
    DEC --> MAIL["SOC report email<br/>Gmail SMTP"]
    MAIL --> RES["JSON result<br/>sent back to the script"]
    FAIL(["Any node fails<br/>in a production run"]) -.-> CTRL["Controller<br/>Error Workflow"]
    CTRL -->|"PANNE email"| TEAM["SOC team"]
```

How it works:

1. `alert_generator_v4.py` plays the role of a SIEM. It sends an alert in JSON to the n8n webhook,
   with a secret header `X-SOAR-Token`. Without this token, n8n answers **403**.
2. **Triage:** HIGH and CRITICAL alerts get priority HAUTE and are enriched. Other alerts get
   priority NORMALE and are not enriched.
3. **Enrichment:** VirusTotal checks the domain reputation. MISP checks if the IP or the domain is
   already a known IOC (Indicator of Compromise). If VirusTotal fails (401, 404, 429), the alert
   still continues on an error branch.
4. **Decision:** if VirusTotal or MISP finds a threat, the status is `A_VERIFIER` and the action is
   **BLOQUER** (simulated). Otherwise the action is **LAISSER PASSER**, and the alert stays under
   monitoring. The decision is rule-based. Gemini does not decide.
5. **AI analysis:** Gemini writes a summary, a risk level, the MITRE ATT&CK technique and a
   recommendation. If a call fails, n8n retries it up to 3 times.
6. **Report:** an HTML email "Rapport SOC - Alerte de sécurité" goes to the SOC team, and the
   script receives a JSON summary.
7. **Controller (bonus):** if any node fails in production, the Error Workflow sends a
   "[SOAR] PANNE" email with the failed node and a link to the execution.

---

## Demo scenarios

| Command | Alert | Path in the workflow | Result |
|---|---|---|---|
| `python3 alert_generator_v4.py misp` | ALT-102, CRITICAL, SSH brute force from `203.0.113.66` (known in MISP) | HAUTE → VirusTotal → MISP → threat = true | **BLOQUER** + report email |
| `python3 alert_generator_v4.py vt` | ALT-101, HIGH, brute force, domain `google.com` | HAUTE → VirusTotal → MISP → threat = false | **LAISSER PASSER**, monitored |
| `python3 alert_generator_v4.py normale` | ALT-103, LOW, port scan | NORMALE, no enrichment | **LAISSER PASSER** |
| `python3 alert_generator_v4.py panne` | ALT-999, simulated failure | Stop and Error → controller | **[SOAR] PANNE** email |
| `python3 alert_generator_v4.py vt --no-token` | Fake alert without the secret header | Rejected by the webhook | **HTTP 403** |

Real output of the `misp` scenario:

```text
Alerte traitée : HTTP 200

----- Résultat SOAR -----
  alert_id              : ALT-102
  statut                : A_VERIFIER
  priorite              : HAUTE
  virustotal_malicious  : 0
  misp                  : IOC CONNU dans MISP
  reponse_action        : BLOQUER
  ia_recommandation     : BLOQUER L'IP, afin de stopper immédiatement les tentatives d'intrusion et de protéger le service SSH ciblé.
  email                 : Rapport SOC envoyé
-------------------------
```

VirusTotal found nothing for `example.com` (0 detections), but MISP knew the attacking IP.
This is why MISP is checked **before** the AI analysis.

`scripts/demo_live_v1.sh prod` runs all five scenarios step by step for a live demo.

---

## Screenshots

**Main workflow in n8n** (green path = the alert's real path)

![n8n workflow](docs/screenshots/01_workflow_n8n.png)

**SOC report email** (scenario `misp`)

![SOC report email](docs/screenshots/02_rapport_soc_email.png)

**Controller test:** the failure is simulated on purpose and the controller sends the PANNE email

![Executions with the simulated failure](docs/screenshots/03_executions_panne.png)

![PANNE email from the controller](docs/screenshots/04_email_panne_controleur.png)

**MISP dashboard** (test events, IOCs and sightings)

![MISP dashboard](docs/screenshots/05_misp_dashboard.png)

**Inbox after the demo**

![Gmail inbox](docs/screenshots/06_gmail_inbox.png)

---

## Repository content

```text
.
├── workflows/
│   ├── SOAR_Final_VT_MISP_Gemini_Email_v3.json   final: main workflow (18 nodes)
│   ├── SOAR_Controleur_Error_Workflow_v2.json    final: controller (Error Workflow, bonus)
│   ├── SOAR_Controle_Sante_v1.json               final: hourly health check (bonus)
│   ├── TP2_SOAR_First_Security_Alert_v1.json     TP2: Manual Trigger → Edit Fields → IF
│   ├── TP2_SOAR_Python_Alert_Generator_v1.json   TP2: Webhook → IF → priority HAUTE / NORMALE
│   ├── SOAR_TP_Classification_alertes.json       TP: alert classification (string, number, AND, OR, status)
│   └── TP3_SOAR_Integration_VirusTotal_v1.json   TP3: VirusTotal enrichment with an error branch
├── scripts/
│   ├── alert_generator_v4.py    final alert generator (scenarios vt, misp, normale, panne, --no-token)
│   ├── alert_generator_tp2.py   TP2 alert generator
│   ├── alert_generator_tp3.py   TP3 alert generator (adds a domain for VirusTotal)
│   ├── demo_live_v1.sh          guided live demo (test or prod mode)
│   ├── soar_install_v3.sh       all-in-one installer (MISP, keys, credentials, import, publish, tests)
│   └── fix_gemini_v1.sh         finds a Gemini model that answers now and updates the workflow
├── misp/
│   ├── SOAR_MISP_test_events_v1.json   the 9 test events used in the demo (fake IOCs, MITRE ATT&CK tags)
│   ├── SOAR_MISP_Dashboard_v2.json     MISP dashboard layout
│   └── misp.env.example                misp-docker settings (secrets left empty)
├── docker/
│   ├── docker-compose.yml       n8n in Docker (TP1)
│   └── .env.example
└── docs/
    ├── SOAR_SOC_Analyst_Report_v2.pdf   SOC analyst report (5 pages)
    ├── architecture_v2.png              architecture diagram
    └── screenshots/
```

The health check runs every hour. It tests MISP, VirusTotal, Gemini and the main webhook, and sends
an email only when something is down.

All IOCs in the MISP events are fake. They use documentation IP ranges (192.0.2.0/24,
198.51.100.0/24, 203.0.113.0/24) and `.example` domains.

---

## Tech stack

| Part | Tool |
|---|---|
| Lab | Ubuntu Server VM (VirtualBox, NAT + port forwarding), Docker Compose |
| Orchestration | n8n 2.44, self-hosted (`n8nio/n8n` image) |
| Threat intelligence | VirusTotal API v3, MISP 2.5 ([misp-docker](https://github.com/MISP/misp-docker)) |
| AI | Google Gemini (`gemini-3.5-flash-lite`) through the n8n Basic LLM Chain |
| Notification | Gmail SMTP (port 465, App Password) |
| Alert source | Python 3, standard library only |

---

## Run it

**Option A: installer.** In the Ubuntu VM, with n8n already running in Docker:

```bash
bash scripts/soar_install_v3.sh
```

It starts MISP, asks for the API keys (VirusTotal, Gemini, Gmail App Password) and creates the
n8n credentials. Then it imports and publishes the workflows and runs a full test. The files go
to `~/soar-project/final`.

**Option B: manual.**

1. Start n8n: in `docker/`, copy `.env.example` to `.env`, then run `docker compose up -d`.
   Open `http://localhost:5678`. n8n keeps its data in `docker/n8n-data/`. Never commit this
   folder: it holds the credentials and their encryption key.
2. Start MISP with [misp-docker](https://github.com/MISP/misp-docker): copy its `template.env` to
   `.env` and set the values from `misp/misp.env.example`. Create an API key and a test event with
   the IOC `203.0.113.66` (see `misp/SOAR_MISP_test_events_v1.json`).
3. In n8n, create these credentials. The names must match:

   | Credential name | Type | Value |
   |---|---|---|
   | `VirusTotal API (SOAR)` | Header Auth | name `x-apikey`, value = VirusTotal key |
   | `MISP API (SOAR)` | Header Auth | name `Authorization`, value = MISP key |
   | `Google Gemini API (SOAR)` | Google Gemini (PaLM) API | API key |
   | `Gmail SMTP (SOAR)` | SMTP | `smtp.gmail.com`, port 465, SSL, Gmail address + App Password |
   | `SOAR Webhook Token` | Header Auth | name `X-SOAR-Token`, value = the token below |

4. Create the token: `openssl rand -hex 24 > ~/.soar_token`.
5. Import the controller first, then the main workflow. In the email nodes, replace
   `saifeddinnairi@gmail.com` with your own address. In the node "MISP - Recherche IOC", set your MISP URL.
   In the main workflow settings, choose the controller as **Error Workflow**. Publish both.
6. Send an alert: `python3 scripts/alert_generator_v4.py misp`.

---

## Security choices

- **No secret in this repository.** API keys and passwords live only in n8n credentials, which n8n
  stores encrypted. The workflows refer to credentials by name only.
- **Protected webhook.** Only requests with the right `X-SOAR-Token` header are accepted. A fake
  alert gets HTTP 403.
- **Rule-based decision.** BLOQUER or LAISSER PASSER comes from VirusTotal and MISP, not from the
  AI. The AI explains, because an LLM can make mistakes.
- **Resilience.** VirusTotal errors go to an error branch, Gemini retries 3 times, and the
  controller reports any failure.
- `.gitignore` blocks `.env` files, tokens, key files and the n8n data folder.

## Impact for a company or startup

SOC teams receive more alerts than they can check by hand. This project automates the first level of
analysis with open-source tools.

- **Faster response:** triage, enrichment, AI analysis and report take 3 to 10 seconds per alert. The same
  manual checks (VirusTotal lookup, MISP search, writing the report) usually take an analyst several minutes.
- **Less alert fatigue:** low-severity alerts are handled automatically. Analysts get enriched, prioritised
  alerts with an AI summary and the MITRE ATT&CK technique.
- **Same quality every time:** one playbook for every alert, and every run is saved in n8n as an audit trail.
- **Own threat intelligence:** MISP keeps the company's IOCs and shares them with partners. In the demo, it
  caught an IP that VirusTotal did not flag.
- **Low cost:** n8n and MISP are free and open source. One VM and free API tiers are enough for a pilot,
  with no commercial SOAR licence.
- **Compliance:** supports ISO/IEC 27001:2022 incident management (A.5.24 to A.5.28) and monitoring (A.8.16).
- **Easy to grow:** the same pattern can plug in a real SIEM (Wazuh, Elastic), TheHive cases, a firewall or
  EDR API for real blocking, and a fallback AI model.

## Limits and next steps

- The blocking action is simulated. Next step: call a firewall API (pfSense, iptables) or an EDR.
- Add TheHive to open a case for each `A_VERIFIER` alert.
- Add a fallback AI model (for example OpenRouter) for when Gemini is overloaded.
- Put n8n and MISP behind HTTPS (reverse proxy) outside the lab.

---

## Course path

| Step | Work |
|---|---|
| TP1 | n8n in Docker on Ubuntu Server (persistent volume, NAT port forwarding): `docker/` |
| TP2 | Python alert generator → Webhook → IF on severity → priority HAUTE / NORMALE: `TP2_*` workflows, `alert_generator_tp2.py` |
| TP classification | IF conditions: string, number, AND, OR, status = NEW: `SOAR_TP_Classification_alertes.json` |
| TP3 | VirusTotal enrichment with an error branch: `TP3_SOAR_Integration_VirusTotal_v1.json`, `alert_generator_tp3.py` |
| TP4 | Gemini analysis + SOC report email (built into the final workflow) |
| Final | MISP before Gemini, BLOQUER / LAISSER PASSER, controller, health check, webhook token |

## Author

**Saif Eddin Nairi**, Cybersecurity Engineering student, EPI Digital School (Sousse, Tunisia).
