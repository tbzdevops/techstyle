# TechStyle Online Shop

## Tag 18 – Infrastructure as Code & Kubernetes Cluster mit ArgoCD

Dieser Branch enthält die Musterlösung für Tag 18:
- **Terraform State Management** mit AWS S3 Backend und DynamoDB Locking in [`infrastruktur-k8s/`](infrastruktur-k8s).
- **Ansible Dynamic Inventory** mit dem AWS EC2 Plugin und automatisiertes Cluster Setup in [`ansible/`](ansible).
- **Kubernetes Manifeste** für die TechStyle Applikation (`Deployment`, `Service`) und GitOps via ArgoCD Application in [`k8s/`](k8s).
- **CI/CD Pipeline** zur Automatisierung unter [`.github/workflows/k8s-cluster.yml`](.github/workflows/k8s-cluster.yml).
- Vollständige Dokumentation siehe [docs/DAY_18_COMPLETION.md](docs/DAY_18_COMPLETION.md).

## Tag 16 – DORA-Metriken

Dieser Branch ergänzt die Tag-15-Musterlösung um eine Messpipeline für die fünf
DORA-Metriken: Der Deploy-Job meldet `environment: production`, Vorfälle laufen
über die Issue-Vorlage [`incident.yml`](.github/ISSUE_TEMPLATE/incident.yml),
[`scripts/dora_collect.py`](scripts/dora_collect.py) holt die Daten aus der GitHub
REST API, [`scripts/dora.py`](scripts/dora.py) rechnet, und
[`.github/workflows/dora.yml`](.github/workflows/dora.yml) schreibt jeden Montag
einen Bericht. Die Auswertung steht in [`DORA.md`](DORA.md), Ablauf und
Abnahmekriterien in [docs/DAY_16_COMPLETION.md](docs/DAY_16_COMPLETION.md).

## Tag 14 – Deployment auf AWS (ECR + EC2)

Dieser Branch ergänzt die Tag-13-Musterlösung um eine Pipeline, die den Shop bei
jedem Push auf `main` testet, das Image mit dem Commit-SHA nach AWS ECR pusht und
mit Docker Compose auf einer EC2-Instanz ausrollt:
[`.github/workflows/deploy-aws.yml`](.github/workflows/deploy-aws.yml),
[`docker-compose.prod.yml`](docker-compose.prod.yml) und
[`DEPLOYMENT.md`](DEPLOYMENT.md). Anleitung, Abnahmetests und Fehlersuche stehen in
[docs/DAY_14_COMPLETION.md](docs/DAY_14_COMPLETION.md).

## Tag 13 – Container-Musterlösung

Die vollständige Anleitung mit Architekturvergleich, Voraussetzungen, Startbefehlen,
Abnahmetests und GHCR-Veröffentlichung findest Du in
[docs/DAY_13_COMPLETION.md](docs/DAY_13_COMPLETION.md).
Dieser Branch zeigt eine Musterlösung mit Webanwendung und PostgreSQL und integriert
hierfür die Tag12-Musterlösung. Im Unterricht arbeitet Ihr in Eurem eigenen,
an Tag01 angelegten und seither weiterentwickelten Team-Repository.
Alle `day_xx_solution`-Branches sind Referenzen und jederzeit optionale
Wiedereinstiegspunkte bei Problemen. Ein Wechsel auf diese Branches ist keine
Voraussetzung für den Projektauftrag. Der folgende historische Quick Start
beschreibt die Ausführung der Referenz ohne Container mit SQLite.

A fashion e-commerce app for developers. Built with Python Flask + SQLite..

## Quick Start

**macOS / Linux**

```bash
./run_dev.sh
```

**Windows (PowerShell)**

```powershell
powershell -ExecutionPolicy Bypass -File .\run_dev.ps1
```

This creates a virtual environment, installs dependencies, seeds the database, and starts the dev server.

Open http://localhost:5001

### Manual setup (without the script)

**macOS / Linux**

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
python seed_data.py
python app.py
```

**Windows (PowerShell)**

```powershell
python -m venv .venv          # falls "python" nicht gefunden wird: py -3 -m venv .venv
.venv\Scripts\Activate.ps1
pip install -r requirements.txt
python seed_data.py
python app.py
```

> Wenn PowerShell die Aktivierung blockiert (`... cannot be loaded because running scripts is disabled`):
> `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` ausführen und den Befehl wiederholen.

## Deploy to Production

```bash
./deploy.sh
```

Make sure `~/.ssh/techstyle_prod.pem` exists and the server IP in `deploy.sh` is correct.

## Building a Release Artifact

TechStyle can be built into a versioned Python package (sdist + wheel) instead of being deployed as loose source files:

```bash
pip install build
python -m build          # creates dist/techstyle-<version>-py3-none-any.whl and .tar.gz
pip install dist/techstyle-*.whl
run-techstyle             # console-script entry point, starts the dev server
```

The GitHub Actions pipeline (`.github/workflows/ci.yml`) builds this artifact automatically after tests pass and uploads it via `actions/upload-artifact`. Pushing a `v*` tag additionally publishes it to a self-hosted PEP 503 package index on GitHub Pages (`.github/workflows/publish-pages.yml`) — see `docs/DAY_6_COMPLETION.md` for details.

## Features

- Product catalogue (20 items, multiple categories)
- Session-based shopping cart
- Checkout (no real payment)
- Admin panel at /admin

## Notes

- Without `DATABASE_URL`, the database is stored in the operating system's temporary directory as `techstyle.db`. Compose uses PostgreSQL instead.
- Run `python seed_data.py --if-empty` to initialise without resetting products.
- Run `python seed_data.py` only when you deliberately want to replace the product catalogue.
- Admin panel has no login — it's fine for now


