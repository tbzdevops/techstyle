# TechStyle Gesamtlösung: Kubernetes, cloud-init und Argo CD

Bezug: [Tag 20 – GitOps mit Argo CD](https://gitlab.com/ch-tbz-wb/Stud/devops/-/blob/main/0_Organisatorisches/Tagesplanungen/Tag20.md) mit dem Projektauftrag «TechStyle mit Argo CD».

Seit dieser Lösung deployt niemand mehr vom Laptop aus. Jede Änderung am Cluster läuft über einen Commit. Eine Master-Pipeline baut alles in vier Stufen auf:

1. **Infrastruktur vorbereiten:** S3-Bucket und DynamoDB-Tabelle für den Terraform State.
2. **Infrastruktur bauen:** Terraform erstellt 3 EC2-Nodes (1 Master, 2 Worker). cloud-init bildet daraus beim ersten Boot einen MicroK8s-Cluster mit Argo CD. SSH und Ansible braucht es dafür nicht.
3. **CI:** Tests, Image bauen und auf GHCR publizieren.
4. **CD:** Den neuen Image-Tag in `charts/techstyle/values.yaml` committen. Argo CD rollt ihn aus, die Pipeline prüft das Ergebnis.

Jede Stufe ist **idempotent**. Die Pipeline lässt sich beliebig oft starten, und was schon existiert oder schon ausgerollt ist, bleibt unverändert.

Wie die Teile zusammenhängen, woher jeder Wert kommt und wer wann was ausführt, erklärt das Kapitel [Hintergrund: Wie alles zusammenhängt](#hintergrund-wie-alles-zusammenhängt).

## Pipelines

```mermaid
flowchart LR
    P[0 Master-Pipeline<br/>pipeline.yml] --> S[1 State-Backend<br/>infra-state.yml]
    S -->|bucket| C[2 Cluster<br/>infra-cluster.yml]
    C --> CI[3 CI<br/>ci-image.yml]
    C -->|master_ip| CD[4 CD<br/>cd-gitops.yml]
    CI -->|image_tag| CD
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

Ein Push auf `day_21_solution` startet die Master-Pipeline mit `deploy`, **wenn er mindestens eine Datei ausserhalb der Doku ändert**. `paths-ignore` in `pipeline.yml` schliesst `**.md`, `docs/**` und `specs/**` aus. GitHub prüft dafür die geänderten Dateien. Ein **leerer Commit** (`git commit --allow-empty`) ändert keine Datei und startet die Pipeline deshalb **nicht**, ebenso wenig ein Push, der nur `.md`-Dateien enthält.

Manuell, ohne Code-Änderung und auch mit `destroy`, geht es über die GitHub CLI. Den Button *Run workflow* zeigt GitHub nur für Workflows, die auch auf dem Default-Branch (`main`) liegen. Deshalb fehlt er hier.

```powershell
winget install GitHub.cli      # einmalig, danach Terminal neu öffnen
gh auth login                  # einmalig

gh workflow run pipeline.yml --ref day_21_solution -f action=deploy  -R tbzdevops/techstyle
gh workflow run pipeline.yml --ref day_21_solution -f action=destroy -R tbzdevops/techstyle
gh run watch -R tbzdevops/techstyle
```

*Re-run* auf einer bestehenden Lauf-Seite startet den **alten** Commit mit den damaligen Workflow-Dateien.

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

**Argo CD UI:** Die UI ist bewusst nicht öffentlich. Es gibt zwei Wege:

- **Mit SSH-Schlüssel:** Der Befehl für den SSH-Tunnel steht in der Zusammenfassung der Stufe 2 (`terraform output argocd_ui`). Danach ist die UI unter https://localhost:8080 erreichbar.
- **Ohne SSH-Schlüssel:** *EC2 → Master markieren → Connect → EC2 Instance Connect* öffnet ein Terminal im Browser. Dort den Argo-CD-Server auf einen NodePort legen (die Security Group erlaubt 30000–32767), danach `https://<master-ip>:30443` öffnen:
  ```bash
  SVC=$(sudo microk8s kubectl -n argocd get svc -l app.kubernetes.io/component=server -o name)
  sudo microk8s kubectl -n argocd patch $SVC -p '{"spec":{"type":"NodePort","ports":[{"name":"https","port":443,"targetPort":8080,"nodePort":30443}]}}'
  ```
  Die UI ist damit aus dem Internet erreichbar und nur durch das Passwort geschützt.

Die Zertifikatswarnung im Browser kommt vom selbstsignierten Zertifikat. Benutzer `admin`, Passwort:

```bash
sudo microk8s kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

Das Passwort nach dem ersten Login ändern (*User Info → Update Password*) und danach das Secret `argocd-initial-admin-secret` löschen.

### 4. Abbauen

Mit der GitHub CLI `-f action=destroy` (siehe oben). Der Bucket und die Tabelle bleiben bestehen.

Alternativ in der AWS Console die drei EC2-Instanzen terminieren. Beim nächsten `deploy` erkennt Terraform, dass sie fehlen, und erstellt sie neu, cloud-init inklusive. **Nicht löschen:** S3-Bucket und DynamoDB-Tabelle. Ohne State weiss Terraform nichts mehr von bestehenden Ressourcen und versucht alles ein zweites Mal anzulegen.

## Hintergrund: Wie alles zusammenhängt

Dieses Kapitel erklärt die Abhängigkeiten der Lösung: woher jeder Wert kommt, welche Maschine wann was ausführt und warum die Teile so aufgeteilt sind.

### 1. Wo läuft was?

Es gibt drei Orte, an denen Code ausgeführt wird. Fast jede Frage nach dem «Wo» und «Wann» lässt sich mit dieser Tabelle beantworten:

| Ort | Was dort läuft | Wann |
|---|---|---|
| **GitHub-Runner** (frische Ubuntu-VM pro Job) | Pipeline-Schritte: AWS CLI, Terraform, pytest, `docker build`, `git commit` | bei jedem Pipeline-Lauf |
| **EC2-Nodes** (cloud-init) | MicroK8s installieren, Cluster bilden, Argo CD installieren, Root-App anwenden | **einmal**, beim ersten Boot der VM |
| **Im Cluster** (Argo CD) | Git lesen, Helm-Chart rendern, Kubernetes-Objekte anlegen und aktuell halten | dauernd, alle 3 Minuten und bei Abweichungen |

Die Pipeline hat **keinen Zugang zum Cluster**: kein kubeconfig, kein SSH, kein `kubectl`. Sie erstellt die VMs (Stufe 2) und schreibt in Git (Stufe 4). Alles dazwischen erledigen die Nodes und Argo CD selbst.

### 2. Der Weg der Werte: von GitHub bis in cloud-init

Konfigurationswerte durchlaufen fünf Stationen. Als Beispiel dient `GHCR_USERNAME`:

```
GitHub              Pipeline (Runner)           Terraform                    Template               EC2 (Bash)
────────            ─────────────────           ─────────                    ────────               ──────────
Variable            env:                        variable "ghcr_username"     ${ghcr_username}       --docker-username='<github-user>'
GHCR_USERNAME  ──►  TF_VAR_ghcr_username  ──►   (variables.tf)          ──►  (master.yaml.tftpl) ──► im user_data der Instanz
                    (infra-cluster.yml)         templatefile(..., {...})
                                                (main.tf)
```

1. **GitHub:** Secrets und Variables unter *Settings → Secrets and variables → Actions*. Secrets sind verschlüsselt und werden in Logs maskiert, Variables sind lesbar.
2. **Pipeline:** In [infra-cluster.yml](.github/workflows/infra-cluster.yml) werden sie als Umgebungsvariablen gesetzt, z. B. `TF_VAR_ghcr_username: ${{ vars.GHCR_USERNAME || github.actor }}`. `||` liefert einen Ersatzwert, wenn die Variable fehlt.
3. **Terraform:** Terraform übernimmt beim Start jede Umgebungsvariable `TF_VAR_<name>` als Wert der Eingabevariable `<name>` aus [variables.tf](infrastruktur-k8s/variables.tf), ohne `-var=…` auf der Kommandozeile.
4. **Template:** In [main.tf](infrastruktur-k8s/main.tf) übergibt `templatefile()` die Werte an die Vorlage. Links steht der Name im Template, rechts der Wert: `ghcr_username = var.ghcr_username`.
5. **cloud-init:** `templatefile()` ersetzt jedes `${name}` in der Vorlage und gibt fertigen Text zurück. Dieser Text wird das `user_data` der Instanz. cloud-init bekommt also **keine Variablen**, sondern bereits eingesetzte Werte. Kontrollieren lässt sich das in der AWS Console unter *Instanz → Actions → Instance settings → Edit user data*.

**Alle Werte im Überblick:**

| Wert | Quelle | Weg | Verwendet in |
|---|---|---|---|
| AWS-Credentials | Secrets `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` | Umgebungsvariablen der Stufen 1 und 2, gelesen von AWS CLI und Terraform-Provider | Bucket, Tabelle, EC2 |
| Region | Variable `AWS_REGION` (Standard `us-east-1`) | `AWS_REGION` und `TF_VAR_aws_region`, beim `init` zusätzlich `-backend-config="region=…"` | AWS CLI, Provider, Backend |
| State-Bucket | Variable `TF_STATE_BUCKET` oder `techstyle-tfstate-<Account-ID>` | Stufe 1 bestimmt den Namen → Job-Output `bucket` → Stufe 2 → `terraform init -backend-config="bucket=…"` | Terraform-Backend |
| SSH-Schlüssel | Variable `SSH_PUBLIC_KEY` | `TF_VAR_ssh_public_key` → `aws_key_pair` → `key_name` der Instanzen → cloud-init schreibt ihn nach `/home/ubuntu/.ssh/authorized_keys` | SSH-Zugang |
| GHCR-Zugang | Secret `GHCR_PULL_TOKEN`, Variable `GHCR_USERNAME` | `TF_VAR_…` → `templatefile` → Master-cloud-init legt das Secret `ghcr-pull` an | Image-Pull im Cluster |
| Join-Token | von Terraform erzeugt (`random_password`) | `templatefile` → Master und Worker | Cluster-Bildung |
| Master-IP | von AWS beim Erstellen vergeben | `aws_instance.master.private_ip` → Worker-Template | Worker-Join |
| DB-Passwort, `SECRET_KEY` | auf dem Master erzeugt (`openssl rand`) | Secret `techstyle-secrets` im Cluster → Chart (`existingSecret`) | Postgres, Web-App |
| Image-Tag | aus dem Commit (`sha-<7 Zeichen>`) | Stufe 3 → Job-Output `image_tag` → Stufe 4 → `values.yaml` in Git → Argo CD → Umgebungsvariable `APP_VERSION` im Pod | Deployment, `/version` |
| GHCR-Push-Recht | automatischer `GITHUB_TOKEN` | `docker/login-action` in Stufe 3 (`packages: write`) | Image hochladen |

Bewusst **nicht** mehr in GitHub nötig ist ein privater SSH-Schlüssel (früher `EC2_SSH_KEY`), weil keine Pipeline mehr per SSH auf die Server geht. `TOFU_STATE_BUCKET` gehört zu den Pipelines der Tage 8 bis 18 und wird hier nicht verwendet.

**Zwei Arten von Platzhaltern in den cloud-init-Vorlagen:**

| Schreibweise | Ersetzt durch | Zeitpunkt | Beispiele |
|---|---|---|---|
| `${name}` | Terraform | bei `apply`, auf dem Runner | `${master_ip}`, `${join_token}`, `${indent(6, root_app)}` |
| `%{ if … } … %{ endif }` | Terraform | bei `apply` | Block für das Pull-Secret nur mit Token |
| `$name`, `$(befehl)` | Bash | beim Boot, auf der VM | `$K`, `$attempt`, `$(hostname)` |

`$K` ist eine Bash-Variable, die das Master-Skript am Anfang setzt (`K="microk8s kubectl"`), damit die vielen Aufrufe kürzer sind. Bash-Variablen mit geschweiften Klammern (`${attempt}`) hielte Terraform für eigene Platzhalter und bräche ab. Braucht man die Form trotzdem, schreibt man `$${attempt}`.

### 3. Abhängigkeiten in Terraform

Terraform baut aus den Verweisen zwischen Ressourcen einen **Abhängigkeitsgraphen** und erstellt die Ressourcen in der richtigen Reihenfolge. Ein `depends_on` braucht es dafür nicht:

```
aws_vpc → aws_subnet, aws_internet_gateway → aws_route_table → aws_security_group
random_password.join_token ──┐
aws_key_pair (optional) ─────┼──► aws_instance.master ──► private_ip ──► aws_instance.worker[0..1]
```

> **Implizite Abhängigkeit: Worker erst nach dem Master.** Die Worker-Instanzen werden erst erstellt, **wenn die Master-Instanz fertig erstellt ist**, weil ihr `user_data` die IP-Adresse des Masters braucht:
>
> ```hcl
> resource "aws_instance" "worker" {
>   user_data = templatefile("${path.module}/cloud-init/worker.yaml.tftpl", {
>     master_ip = aws_instance.master.private_ip   # ← Verweis auf den Master
>     ...
>   })
> }
> ```
>
> Der Ausdruck `aws_instance.master.private_ip` genügt Terraform, um die Reihenfolge festzulegen. Man spricht von einer **impliziten Abhängigkeit**, weil sie aus dem Verweis entsteht und nicht aus einem ausdrücklichen `depends_on`. Terraform wartet, bis AWS die Master-Instanz bestätigt und ihre private IP zurückgegeben hat. Erst dann setzt es die IP ins Worker-Template ein und startet die Erstellung der Worker. Die beiden Worker hängen nicht voneinander ab und entstehen deshalb gleichzeitig.
>
> «Fertig» heisst hier: **in AWS erstellt**, nicht: Kubernetes läuft. Wenn die Worker booten, installiert der Master meist noch MicroK8s. Diese zweite, zeitliche Abhängigkeit kann Terraform nicht abbilden. Sie wird in cloud-init mit der Join-Schleife gelöst (siehe unten).
>
> Beim Abbauen (`destroy`) dreht Terraform die Reihenfolge um: erst die Worker, dann der Master.

**Wie kennen die Worker die Master-IP, wenn sie erst bei `apply` entsteht?** Im Worker-`user_data` steht `master_ip = aws_instance.master.private_ip`. Im `plan` ist der Wert noch `(known after apply)`. Bei `apply` erstellt Terraform zuerst den Master. AWS vergibt die private IP schon beim Erstellen, nicht erst nach dem Boot. Erst danach rendert Terraform die Worker-Vorlage mit der echten IP und erstellt die Worker. Im Log der Stufe 2 steht deshalb `aws_instance.master: Creation complete` vor `aws_instance.worker[0]: Creating...`.

Es ist die **private** IP, weil sie sich beim Stoppen und Starten nicht ändert (die öffentliche schon) und weil der Cluster-Verkehr im VPC bleibt. Port 25000 ist in der Security Group nur innerhalb der Gruppe offen (`self = true`).

**Die IP ist früh bekannt, der Master aber noch nicht bereit.** Wenn die Worker booten, installiert der Master noch MicroK8s. Darum versucht der Worker den Join bis zu 160-mal im Abstand von 15 Sekunden, also bis etwa 40 Minuten lang.

**`ignore_changes = [ami, user_data]`:** cloud-init läuft nur beim ersten Boot. Ohne diese Zeile würde Terraform bei jeder Änderung an einer Vorlage oder an `root-app.yaml` die Instanzen neu starten oder ersetzen, also den Cluster neu aufbauen. So bleibt der laufende Cluster unberührt. Für neue Instanzen gelten trotzdem die aktuellen Vorlagen.

**`microk8s_channel`** (Standard `1.32/stable`) legt die Kubernetes-Version fest. Snap-Channels bestehen aus Track (`1.32`, die Minor-Version) und Reifegrad (`stable`). Alle Nodes müssen dieselbe Version haben, sonst schlägt der Join fehl. Snap aktualisiert automatisch nur innerhalb des Tracks, z. B. auf `1.32.3`, nie auf `1.33`. Die Version bestimmt auch, welche Argo-CD-Version das Add-on installiert.

### 4. Der Join-Token: vorab erzeugt, später registriert

Normalerweise führt man auf dem Master `microk8s add-node` aus. Der Befehl würfelt einen Token und gibt einen Join-Befehl aus, den **ein Mensch** auf die Worker kopiert. Genau dieser Schritt lässt sich mit cloud-init nicht automatisieren, weil die Worker einen zufälligen Token nicht kennen können.

Darum ist die Reihenfolge hier umgedreht:

| Schritt | Wo | Was |
|---|---|---|
| 1. Erzeugen | Terraform, [main.tf](infrastruktur-k8s/main.tf) | `random_password.join_token`: 32 Zeichen, nur Buchstaben und Ziffern, wie MicroK8s es verlangt. Der Wert entsteht beim ersten `apply`, wird im State gespeichert und bleibt bei jedem weiteren Lauf gleich. |
| 2. Verteilen | `templatefile` | Der gleiche Wert geht in das `user_data` von Master und Workern |
| 3. Registrieren | cloud-init Master | `microk8s add-node --token <token> --token-ttl 7200`. Mit `--token` würfelt `add-node` keinen eigenen Token, sondern akzeptiert den vorgegebenen für 2 Stunden. |
| 4. Beitreten | cloud-init Worker | `microk8s join <master-ip>:25000/<token> --worker`, wiederholt, bis Schritt 3 erledigt ist |

Der Token ist ein **gemeinsames Geheimnis, das schon vor dem Boot feststeht**. kubeadm kennt dasselbe Muster mit `kubeadm init --token …` und `kubeadm join --token …`. Ein Worker, der später als 2 Stunden nach dem Aufbau ersetzt wird, braucht einen neuen Token (siehe Grenzen).

### 5. Zeitlicher Ablauf: wann wird Argo CD installiert und die Root-App angewendet?

Kein Pipeline-Schritt führt `kubectl apply` für Argo CD aus. Das macht **cloud-init auf dem Master**. Stufe 2 stösst es nur indirekt an, indem Terraform die Instanz mit dem `user_data` erstellt:

```
Stufe 2 (Runner)              EC2-Master (cloud-init, 1. Boot)                   Argo CD (im Cluster)
──────────────────            ─────────────────────────────────                  ────────────────────
terraform apply
  root-app.yaml einlesen
  (file() in main.tf)
  user_data ──────────────►   1 snap install microk8s
                              2 add-node --token          ◄── Worker: join
                              3 enable dns, ingress, hostpath-storage
                                enable community, argocd   ← Argo CD installiert
                                Node-Label für Postgres
                              4 warten, bis Argo CD bereit ist
                              5 Namespace techstyle, Secrets
                              6 kubectl apply root-app.yaml ─────────────────►  techstyle-root
warten, bis Port 80                                                                └► liest argocd/apps/
antwortet (nach Schritt 3)                                                             └► techstyle
                                                                                           └► Helm-Chart:
                                                                                              Postgres (Welle 0)
                                                                                              Seed-Job (Welle 1)
                                                                                              Web, Ingress (Welle 2)
Stufe 3: Image bauen
Stufe 4: image.tag ────────────────────── Git ◄──────── pollt alle 3 min ──────────  rollt neuen Tag aus
         committen,
         /version abfragen
```

- **Stufe 2 ist oft grün, bevor die App läuft.** Sie wartet nur, bis Port 80 antwortet. Das ist nach Schritt 3 der Fall, weil der Ingress läuft. cloud-init arbeitet danach asynchron weiter. Ob die App wirklich läuft, prüft erst Stufe 4 über `/version`.
- **`root-app.yaml` wirkt nur beim Bootstrap.** Terraform liest die Datei, bettet sie ins `user_data` ein, und cloud-init wendet sie einmal an. Eine spätere Änderung an `argocd/root-app.yaml` erreicht einen laufenden Cluster nicht. Änderungen an Dateien in `argocd/apps/` übernimmt Argo CD dagegen automatisch.
- **Fortschritt verfolgen:** `sudo tail -f /var/log/techstyle-bootstrap.log` auf dem Master. Jeder Schritt schreibt seine Ausgabe dorthin.

### 6. Warum zwei Applications in Argo CD? (App of Apps)

| Application | Datei | Verwaltet |
|---|---|---|
| `techstyle-root` | [argocd/root-app.yaml](argocd/root-app.yaml) | **andere Applications**: alles in `argocd/apps/` |
| `techstyle` | [argocd/apps/application-techstyle.yaml](argocd/apps/application-techstyle.yaml) | **die Anwendung**: das Helm-Chart `charts/techstyle` |

In der UI trägt `techstyle` das Label `argocd.argoproj.io/instance=techstyle-root`. Daran sieht man, dass die Root-App sie erzeugt hat. Die Vorteile:

1. **Nur eine App wird von Hand angelegt**, und das erledigt cloud-init. Alles Weitere kommt aus Git.
2. **Neue Anwendungen brauchen nur einen Commit.** Eine neue Datei in `argocd/apps/` wird zu einer neuen Application, eine gelöschte Datei entfernt sie wieder (`prune: true`).
3. **Auch die Argo-CD-Konfiguration liegt in Git.** Wer Auto-Sync der App `techstyle` von Hand abschaltet, wird von der Root-App zurückgesetzt (`selfHeal`). Darum muss man im Incident zuerst die Root-App pausieren (siehe Runbook).

### 7. Datenfluss zwischen den Pipeline-Stufen

**Jeder Job läuft auf einer eigenen, frischen VM.** Innerhalb eines Jobs teilen alle Steps dieselbe VM. Zwischen Jobs sieht keine VM die Dateien einer anderen. Daraus folgt:

- **Jeder Job, der Repo-Dateien braucht, macht seinen eigenen Checkout.** Der Code liegt zwar auf GitHub, aber GitHub ist nur der Speicherort. Ausgeführt wird auf dem Runner, und dort ist er anfangs leer. `actions/checkout` ist ein `git clone` auf diese VM. Ohne Parameter holt es das Repo, in dem die Pipeline läuft (`github.repository`), im Stand des auslösenden Commits (`github.sha`), mit dem automatischen `GITHUB_TOKEN` und nur diesem einen Commit (`fetch-depth: 1`). Der Job `verify` in Stufe 4 braucht keinen Code, nur `curl`, und hat deshalb keinen Checkout.
- **Aufgerufene Pipelines** (`workflow_call`) übernehmen den `github`-Kontext der Master-Pipeline. Alle Stufen arbeiten deshalb mit demselben Commit, und der Tag `sha-<commit>` passt genau zum getesteten Code. Einzige Ausnahme ist Stufe 4: Sie checkt mit `ref: ${{ github.ref_name }}` den **aktuellen Branch** aus, weil sie einen neuen Commit darauf pushen muss.
- **Kleine Werte** reisen als **Job-Outputs**: Ein Step schreibt `name=wert` in `$GITHUB_OUTPUT`, der Job reicht ihn unter `outputs:` weiter, und die Master-Pipeline übergibt ihn mit `needs.<job>.outputs.<name>` an die nächste Stufe. So wandern `bucket`, `master_ip` und `image_tag`.
- **Grosse Ergebnisse** liegen in externen Systemen: das Image auf GHCR, der State in S3, die gewünschte Version in Git.
- **Secrets** müssen an aufgerufene Pipelines ausdrücklich weitergegeben werden (`secrets: inherit` in `pipeline.yml`). **Rechte** auch: Die Master-Pipeline gibt `packages: write` nur an Stufe 3 und `contents: write` nur an Stufe 4.

### 8. Wie das Image entsteht (Stufe 3)

Der Job `test` prüft zuerst und verhindert so, dass ein fehlerhafter Stand gebaut wird:

- **pytest:** die Anwendungstests.
- **`azure/setup-helm` mit `helm lint` und `helm template`:** prüft das Chart. Argo CD rendert das Chart intern genau wie `helm template`. Ein Fehler im Chart fiele sonst erst in Argo CD auf (*ComparisonError*), und Stufe 4 liefe 25 Minuten in einen Timeout. Helm hat in der Pipeline nichts mit dem Cluster zu tun, es gibt kein `helm install`.

Erst wenn `test` grün ist (`needs: test`), baut der Job `publish`:

| Step | Wirkung |
|---|---|
| `actions/checkout` | Code auf den Runner holen |
| Tag bestimmen | `sha-${GITHUB_SHA::7}`, die ersten 7 Zeichen des Commit-Hashes, als Step-Output |
| `docker/setup-buildx-action` | Docker Buildx, nötig für den Build-Cache |
| `docker/login-action` | `docker login ghcr.io` mit dem `GITHUB_TOKEN` |
| `docker/metadata-action` | Namen `ghcr.io/tbzdevops/techstyle:sha-…` und `:day21` sowie OCI-Labels (Quell-Repo, Commit, Zeit) |
| `docker/build-push-action` | `docker build` plus `docker push`. `context: .` heisst: im Repo-Wurzelverzeichnis mit dem dortigen `Dockerfile` bauen. Das Dockerfile kopiert `app.py`, `database.py`, `seed_data.py`, `templates/` und `static/` ins Image. `cache-from/cache-to: type=gha` speichert die Schichten, damit `pip install` bei reinen Code-Änderungen nicht neu läuft. |

### 9. State-Locking mit DynamoDB

Terraform speichert in der State-Datei im S3-Bucket, welche AWS-Ressourcen es verwaltet. Liefen zwei `apply` gleichzeitig, etwa die Pipeline und ein Laptop, würden beide denselben alten State lesen, Ressourcen doppelt anlegen und sich gegenseitig den State überschreiben.

Mit `dynamodb_table = "terraformlock"` in [backend.conf](infrastruktur-k8s/backend.conf) schreibt Terraform vor jedem Lauf **automatisch** einen Eintrag (`LockID`) in die Tabelle und löscht ihn am Ende wieder. Ein zweiter Lauf findet den Eintrag und bricht mit «Error acquiring the state lock» ab. Programmieren muss man dafür nichts. Die Tabelle muss nur existieren und den Partition Key `LockID` (String) haben. Das stellt Stufe 1 sicher, und diese Ressourcen legt deshalb nicht das Terraform-Projekt selbst an (Henne-Ei-Problem). Die Master-Pipeline schützt sich zusätzlich mit `concurrency`. Das wirkt aber nur zwischen Pipeline-Läufen.

Seit Terraform 1.10 kann S3 das Locking auch selbst (`use_lockfile = true`). Diese Lösung bleibt bei DynamoDB, passend zu Tag 17/18.

### 10. Woher kommen die Zusammenfassungen der Pipeline-Läufe?

Jeder Step kann Markdown in die Datei schreiben, auf die `$GITHUB_STEP_SUMMARY` zeigt. GitHub zeigt den Inhalt pro Job auf der Übersichtsseite des Laufs.

| Block | Erzeugt in |
|---|---|
| «State-Backend» | Step «Zusammenfassung» in [infra-state.yml](.github/workflows/infra-state.yml) |
| «Kubernetes-Cluster» mit IPs und Argo-CD-Befehl | Step «Zusammenfassung» in [infra-cluster.yml](.github/workflows/infra-cluster.yml). Die Werte kommen per `terraform output` aus [outputs.tf](infrastruktur-k8s/outputs.tf). |
| «Image: …» | letzter Step in [ci-image.yml](.github/workflows/ci-image.yml) |
| «Docker Build summary» | automatisch von `docker/build-push-action` |
| «Deployment» | Job `verify` in [cd-gitops.yml](.github/workflows/cd-gitops.yml) |

Die Kopfzeilen setzen sich aus dem Job-Namen in `pipeline.yml` (z. B. `2 Cluster`) und dem in der Sub-Pipeline (z. B. `Terraform apply`) zusammen.

### 11. Besonderheiten im AWS Academy Learner Lab

| Situation | Ursache | Lösung |
|---|---|---|
| `AccessDenied … explicit deny … voc-cancel-cred` | Die Lab-Session ist beendet. Die Schlüssel sind formal gültig (`sts get-caller-identity` funktioniert), jede echte Aktion wird aber abgelehnt. | *Start Lab*, dann die drei AWS-Secrets mit den Werten aus *AWS Details → AWS CLI* ersetzen. Stufe 1 erkennt diesen Fall und meldet ihn klar. |
| Nach einer Pause hat die App eine andere IP | Beim Ende der Session werden die Instanzen gestoppt, nicht gelöscht. Nach dem Start haben sie neue öffentliche IPs. | Master-Pipeline erneut starten. Sie liest die IP jedes Mal frisch aus Terraform. Der Cluster selbst funktioniert weiter, weil er die privaten IPs nutzt. |
| Abbruch mitten in Terraform | Die Session ist während des Laufs abgelaufen | Mit frischen Credentials neu starten, Terraform setzt fort. Bleibt ein Lock hängen: `terraform force-unlock <ID>`. |
| OIDC statt Access Keys nicht möglich | Im Learner Lab dürfen keine IAM-Rollen angelegt werden | In der Praxis Standard, hier mit statischen Keys gelöst |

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
