# TechStyle Gesamtlösung: Kubernetes, cloud-init und Argo CD

Bezug: [Tag 20 – GitOps mit Argo CD](https://gitlab.com/ch-tbz-wb/Stud/devops/-/blob/main/0_Organisatorisches/Tagesplanungen/Tag20.md) mit dem Projektauftrag «TechStyle mit Argo CD».

Seit dieser Lösung deployt niemand mehr vom Laptop aus. Jede Änderung am Cluster läuft über einen Commit. Eine Master-Pipeline baut alles in vier Stufen auf:

1. **Infrastruktur vorbereiten:** S3-Bucket und DynamoDB-Tabelle für den Terraform State.
2. **Infrastruktur bauen:** Terraform erstellt 3 EC2-Nodes (1 Master, 2 Worker). cloud-init bildet daraus beim ersten Boot einen MicroK8s-Cluster mit Argo CD. SSH und Ansible braucht es dafür nicht.
3. **CI:** Tests, Image bauen und auf GHCR publizieren.
4. **CD:** Den neuen Image-Tag in `charts/techstyle/values.yaml` committen. Argo CD rollt ihn aus, die Pipeline prüft das Ergebnis.

Jede Stufe ist **idempotent**. Die Pipeline lässt sich beliebig oft starten, und was schon existiert oder schon ausgerollt ist, bleibt unverändert.

## Pipelines

```mermaid
flowchart LR
    P[0 Master-Pipeline<br/>pipeline.yml] --> S[1 State-Backend<br/>infra-state.yml]
    S -->|bucket| C[2 Cluster<br/>infra-cluster.yml]
    C -->|master_ip| CI[3 CI<br/>ci-image.yml]
    CI -->|image_tag| CD[4 CD<br/>cd-gitops.yml]
```

| Stufe | Datei | Was | Warum idempotent |
|---|---|---|---|
| 0 | [`pipeline.yml`](.github/workflows/pipeline.yml) | Ruft die Stufen der Reihe nach auf. Startet bei jedem Push auf `day_21_solution` (ausser reinen Doku-Änderungen) oder manuell mit `deploy`/`destroy`. | `concurrency` verhindert parallele Läufe |
| 1 | [`infra-state.yml`](.github/workflows/infra-state.yml) | S3-Bucket `techstyle-tfstate-<Account-ID>` (versioniert, verschlüsselt, nicht öffentlich) und DynamoDB-Tabelle `terraformlock` | Prüft zuerst, ob Bucket und Tabelle existieren, und legt sie nur an, wenn sie fehlen |
| 2 | [`infra-cluster.yml`](.github/workflows/infra-cluster.yml) | `terraform apply` (oder `destroy`), wartet, bis der Ingress antwortet | Terraform vergleicht mit dem State. Läuft der Cluster schon, meldet es «No changes». |
| 3 | [`ci-image.yml`](.github/workflows/ci-image.yml) | pytest, `helm lint`, Image `ghcr.io/tbzdevops/techstyle:sha-<commit>` | Der Tag hängt am Commit, ein erneuter Lauf erzeugt dasselbe Image |
| 4 | [`cd-gitops.yml`](.github/workflows/cd-gitops.yml) | Committet `image.tag`, wartet, bis `/version` den neuen Tag meldet | Ist der Tag schon gesetzt, entsteht kein Commit |

`destroy` baut nur den Cluster ab. Das State-Backend bleibt bestehen, weil darin der State liegt.

Die CD-Stufe hat keinen Zugriff auf den Cluster. Sie schreibt nur in Git, Argo CD holt sich die Änderung (Pull-Prinzip). Der Bot-Commit löst keine neue Pipeline aus, weil Commits mit dem `GITHUB_TOKEN` keine Workflows starten.

## Architektur

```mermaid
flowchart LR
    Dev[Entwickler:in] -->|git push| GH[(GitHub Repo)]
    GH --> PL[Master-Pipeline]
    PL -->|S3 + DynamoDB, EC2| AWS
    PL -->|Image sha-xxxxxxx| GHCR[(GHCR)]
    PL -->|Commit image.tag| GH

    subgraph AWS [AWS VPC 10.0.0.0/16]
      M[Master<br/>MicroK8s, Argo CD,<br/>Ingress, Postgres]
      W1[Worker 1]
      W2[Worker 2]
      W1 -->|microk8s join :25000| M
      W2 -->|microk8s join :25000| M
    end

    M -.->|pollt alle 3 min| GH
    M -.->|pull| GHCR
    User[Kunde] -->|HTTP :80| M & W1 & W2
```

### Ablauf beim Aufbau des Clusters

| Schritt | Wer | Was |
|---|---|---|
| 1 | Terraform | VPC, Subnet, Security Group, 3 × `t3.medium` mit 20 GiB gp3. Erzeugt einen zufälligen 32-stelligen Join-Token. |
| 2 | cloud-init Master | MicroK8s installieren, `microk8s add-node --token …` registriert den Token |
| 3 | cloud-init Worker | MicroK8s installieren, `microk8s join <master>:25000/<token> --worker` wiederholen, bis der Master bereit ist |
| 4 | cloud-init Master | Add-ons `dns`, `ingress`, `hostpath-storage`, `community`, `argocd` aktivieren |
| 5 | cloud-init Master | Namespace `techstyle` und Secret `techstyle-secrets` (zufällige Passwörter) anlegen |
| 6 | cloud-init Master | `argocd/root-app.yaml` anwenden. Ab hier übernimmt Argo CD. |
| 7 | Argo CD | Root-App synchronisiert `argocd/apps/`, darin die Application `techstyle` |
| 8 | Argo CD | Helm-Chart in Sync-Waves ausrollen: Postgres (0), Seed-Job (1), Web und Ingress (2) |

Ein neuer Cluster braucht etwa 10 bis 20 Minuten.

**Warum vorab erzeugter Token?** Normalerweise erzeugt `microk8s add-node` den Token auf dem Master, und jemand muss den Join-Befehl auf die Worker kopieren. Weil Terraform den Token kennt, bekommt jeder Node ihn über sein `user_data`, und der Cluster bildet sich ohne manuellen Eingriff. Der Token gilt 2 Stunden (`join_token_ttl`).

**Warum DynamoDB?** Die Tabelle sperrt den Terraform State während eines Laufs (State-Locking). So können zwei gleichzeitige `apply` (Pipeline und Laptop) den State nicht gegenseitig überschreiben. Terraform nutzt sie automatisch, weil `dynamodb_table` in `backend.conf` steht.

## Dateien

| Pfad | Zweck |
|---|---|
| [`.github/workflows/`](.github/workflows/) | Master-Pipeline und die vier Stufen (siehe oben) |
| [`infrastruktur-k8s/main.tf`](infrastruktur-k8s/main.tf) | Netzwerk, Security Group, Join-Token, Master und Worker mit cloud-init |
| [`infrastruktur-k8s/cloud-init/master.yaml.tftpl`](infrastruktur-k8s/cloud-init/master.yaml.tftpl) | Bootstrap Master: MicroK8s, Add-ons, Argo CD, Secrets, Root-App |
| [`infrastruktur-k8s/cloud-init/worker.yaml.tftpl`](infrastruktur-k8s/cloud-init/worker.yaml.tftpl) | Bootstrap Worker: MicroK8s, Join als Worker |
| [`infrastruktur-k8s/backend.conf`](infrastruktur-k8s/backend.conf) | S3-Backend mit Locking über DynamoDB (Bucket-Name kommt von der Pipeline) |
| [`argocd/root-app.yaml`](argocd/root-app.yaml) | Root-Application (App of Apps), wird von cloud-init angewendet |
| [`argocd/apps/application-techstyle.yaml`](argocd/apps/application-techstyle.yaml) | Application `techstyle`: Auto-Sync, `prune`, `selfHeal` |
| [`charts/techstyle/`](charts/techstyle/) | Helm-Chart: Postgres-StatefulSet, Seed-Job, Web-Deployment, Service, Ingress |

Die Tag-18-Lösung mit Ansible und kubeadm (`ansible/`, `k8s/`) ist durch diese Lösung ersetzt. Sie bleibt im Branch `day_18_solution` erhalten.

## Einrichtung

### 1. GitHub konfigurieren

*Settings → Secrets and variables → Actions*

| Typ | Name | Inhalt |
|---|---|---|
| Secret | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` | AWS-Academy-Credentials (laufen nach jeder Lab-Session ab) |
| Variable | `SSH_PUBLIC_KEY` | empfohlen: öffentlicher SSH-Schlüssel für den Zugriff auf die Nodes |
| Variable | `AWS_REGION` | optional, Standard `us-east-1` |
| Variable | `TF_STATE_BUCKET` | optional, eigener Bucket-Name statt `techstyle-tfstate-<Account-ID>` |
| Secret | `GHCR_PULL_TOKEN` | nötig, wenn das GHCR-Package privat ist: Classic PAT mit `read:packages` |
| Variable | `GHCR_USERNAME` | optional, Besitzer des Tokens (Standard: wer die Pipeline startet) |

Die Pipeline committet den Image-Tag selbst auf `day_21_solution`. Ein Branch-Schutz, der direkte Pushes verbietet, würde die CD-Stufe blockieren.

### 2. Pipeline starten

Pushen genügt, oder *Actions → 0 Master-Pipeline → Run workflow → deploy*.

**Privates Image auf GHCR:** Das Chart verwendet das Pull-Secret `ghcr-pull`. cloud-init legt es beim Aufbau des Clusters an, wenn das GitHub-Secret `GHCR_PULL_TOKEN` gesetzt ist:

1. GitHub → *Settings → Developer settings → Personal access tokens → Tokens (classic)* → Token mit nur **`read:packages`** erstellen. Der Account muss das Package lesen dürfen.
2. Im Repo das Secret `GHCR_PULL_TOKEN` mit diesem Token anlegen. Gehört der Token nicht dem Account, der die Pipeline startet, zusätzlich die Variable `GHCR_USERNAME` setzen.

cloud-init läuft nur beim ersten Boot. Für einen **bereits laufenden** Cluster das Secret einmalig von Hand anlegen (oder die Master-Pipeline mit `destroy` und danach `deploy` starten):

```bash
kubectl -n techstyle create secret docker-registry ghcr-pull \
  --docker-server=ghcr.io --docker-username=<github-user> --docker-password=<token>
kubectl -n techstyle delete pod -l app.kubernetes.io/name=seed   # Pull sofort neu versuchen
```

Ist das Package öffentlich, braucht es keinen Token. Kubernetes zieht das Image dann ohne Anmeldung, der Verweis auf das fehlende Secret erzeugt nur eine Warnung.

> **Wichtig:** Nach jedem Lauf liegt ein Bot-Commit auf `day_21_solution`. Vor dem nächsten eigenen Commit `git pull` ausführen.

Terraform lokal (optional):

```bash
cd infrastruktur-k8s
terraform init -backend-config=backend.conf \
  -backend-config="bucket=techstyle-tfstate-$(aws sts get-caller-identity --query Account --output text)"
terraform plan
```

### 3. Prüfen

Die URL der App steht in der Zusammenfassung des Pipeline-Laufs.

```bash
curl http://<master-ip>/version                   # {"version":"sha-…"}
ssh ubuntu@<master-ip>
sudo tail -f /var/log/techstyle-bootstrap.log    # Fortschritt cloud-init
kubectl get nodes                                 # 3 Nodes Ready
kubectl -n argocd get applications                # techstyle-root, techstyle: Synced/Healthy
kubectl -n techstyle get pods,svc,ingress
```

**Argo CD UI:** Der Befehl für den SSH-Tunnel steht in der Zusammenfassung der Stufe 2 (`terraform output argocd_ui`). Danach ist die UI unter https://localhost:8080 erreichbar. Benutzer `admin`, Passwort:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

Das Passwort nach dem ersten Login ändern (*User Info → Update Password*) und danach das Secret `argocd-initial-admin-secret` löschen.

### 4. Abbauen

*Actions → 0 Master-Pipeline → Run workflow → destroy*. Der Bucket und die Tabelle bleiben bestehen.

## Runbook (Aktualisierung des Tag-16-Runbooks)

Grundregel: **Der Cluster wird nur über Git geändert.** `kubectl edit`, `kubectl scale` oder `helm upgrade` setzt Argo CD wegen `selfHeal: true` innerhalb von Sekunden zurück.

| Situation | Vorgehen |
|---|---|
| Neue Version ausrollen | Code pushen. Die Master-Pipeline baut das Image, committet `image.tag` und wartet, bis die Version läuft. Argo CD rollt per RollingUpdate aus (`maxUnavailable: 0`). |
| Konfiguration ändern (Replicas, Ressourcen, Ingress) | `charts/techstyle/values.yaml` ändern und committen, am besten per Pull Request |
| **Rollback** | `git log --oneline -- charts/techstyle/values.yaml`, dann `git revert <hash>` und `git push`. Argo CD rollt die vorherige Version aus. Kein `kubectl rollout undo`, kein `helm rollback`, kein Force-Push. |
| Fehlerhaftes Image (Pods starten nicht) | Die alten Pods laufen weiter, weil `maxUnavailable: 0` sie erst ersetzt, wenn neue bereit sind. Argo CD zeigt *Synced*, aber *Progressing/Degraded*. Rollback per `git revert`. |
| Sofortmassnahme im Incident | Auto-Sync bewusst pausieren, zuerst bei der Root-App (sonst setzt sie die Application zurück), dann bei `techstyle`: `for app in techstyle-root techstyle; do kubectl -n argocd patch application $app --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'; done`. Danach die Massnahme als Commit nachziehen und Auto-Sync wieder aktivieren: `kubectl apply -f argocd/root-app.yaml` (die Root-App stellt dann auch `techstyle` wieder her). |
| Sync sofort statt nach 3 Minuten | In der UI *Refresh*, oder `kubectl -n argocd annotate application techstyle argocd.argoproj.io/refresh=normal --overwrite` |
| Cluster kaputt | Master-Pipeline mit `destroy`, danach mit `deploy`. Die Anwendung kommt aus Git zurück. **Achtung:** Die Postgres-Daten liegen auf der Master-Disk und gehen dabei verloren (siehe Grenzen). |

Ein Rollback per Git stellt Code und Konfiguration wieder her, aber keine Daten, keine Schema-Migrationen und keine externen Seiteneffekte. Dafür braucht es Backups.

### Self-Heal vorführen

```bash
kubectl -n techstyle scale deployment techstyle-web --replicas=1
kubectl -n techstyle get pods -w        # nach wenigen Sekunden wieder 2 Pods
kubectl -n techstyle delete service techstyle-web
kubectl -n techstyle get svc -w         # Service wird sofort neu angelegt
```

In der Argo-CD-UI erscheint die Application kurz *OutOfSync* und kehrt dann ohne Eingriff zu *Synced* zurück.

## Test und Produktion trennen

Empfehlung: **ein Cluster pro Umgebung**, weil Test-Experimente (Last, Add-on-Updates, Kubernetes-Upgrade) sonst die Produktion treffen. Für ein kleines Team genügt zu Beginn ein Cluster mit zwei Namespaces.

| | Test | Produktion |
|---|---|---|
| Values | `values.yaml` + `values-test.yaml` (1 Replica, kleine Ressourcen, Host `test.techstyle…`) | `values.yaml` + `values-prod.yaml` (3 Replicas, grössere Limits, eigener Host, TLS) |
| Image-Tag | Setzt die CI automatisch bei jedem Push | Wird per Pull Request übernommen, sobald Test grün ist (Promotion) |
| Application | `techstyle-test`, Destination Namespace `techstyle-test` bzw. Test-Cluster | `techstyle-prod`, Destination Prod-Cluster (`argocd cluster add`) |
| Sync | Auto-Sync mit `selfHeal` | Auto-Sync, aber Änderungen nur per freigegebenem Pull Request |

## Grenzen dieser Lösung

- **Ein Master:** Fällt er aus, ist die Control Plane weg. Für Hochverfügbarkeit braucht MicroK8s 3 Control-Plane-Nodes.
- **Datenbank im Cluster mit hostPath:** Postgres ist an den Master gebunden und hat kein Backup. In der Produktion besser Amazon RDS oder ein Operator mit Backups.
- **Kein TLS:** Die App läuft über HTTP. Nächster Schritt: cert-manager mit Let's Encrypt und eigener Domain.
- **Secrets:** Werden beim Bootstrap im Cluster erzeugt und sind nicht versioniert. Der GHCR-Token steht zudem im `user_data` des Masters und ist für alle mit EC2-Leserechten sichtbar. Für GitOps-Secrets eignen sich Sealed Secrets oder der External Secrets Operator.
- **Join-Token im user_data:** Lesbar für alle mit EC2-Rechten und nach Ablauf (2 h) wertlos. Ein Worker, der später ersetzt wird, braucht einen neuen Token (`terraform apply -replace=random_password.join_token` und Master neu aufsetzen, oder Token manuell mit `microk8s add-node` erzeugen).
- **cloud-init läuft nur beim ersten Boot.** Terraform ignoriert spätere Änderungen an `user_data`, damit ein Commit den Cluster nicht neu aufsetzt.

## Lessons Learned

- **Pull statt Push:** Die CI-Pipeline braucht keine Cluster-Credentials mehr. Sie schreibt nur in Git, das verkleinert die Angriffsfläche deutlich.
- **Git-History ist das Deployment-Log:** Wer wann was ausgerollt hat, steht im Commit des Image-Tags. `git revert` ist ein nachvollziehbarer Rollback.
- **Synced ist nicht Healthy:** Ein Commit mit falschem Image-Tag ist korrekt synchronisiert, die Pods kommen aber nie hoch. Readiness-Probes und `maxUnavailable: 0` verhindern den Ausfall.
- **Bootstrap gehört zur Infrastruktur, alles danach zu Git:** cloud-init macht genau so viel, dass Argo CD laufen kann. Alles andere liegt im Repo.
- **Nächste Schritte:** Test- und Prod-Umgebung trennen, TLS, verwaltete Datenbank, Secrets per Sealed Secrets, Benachrichtigungen bei Sync-Fehlern (Argo CD Notifications).
