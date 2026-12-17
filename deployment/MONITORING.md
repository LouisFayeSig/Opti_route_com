# Suivi d'utilisation Opti Route

## Collecte Azure

Conserver `Azure Monitor` comme destination des journaux de `env-optiroute`.
Log Analytics est le stockage et le moteur de requêtes utilisé derrière Azure Monitor.
Ne pas créer un deuxième workspace ou une seconde destination pour les mêmes événements.

Dans le portail Azure :

1. Ouvrir `env-optiroute` > Surveillance > Paramètres de diagnostic.
2. Vérifier les paramètres existants avant d'en ajouter un. Activer les catégories
   `ContainerAppConsoleLogs` et `ContainerAppSystemLogs` et l'envoi vers le workspace
   existant `log-analytics-optiroute`. Vérifier les droits sur les deux ressources.
3. Dans le workspace, vérifier la rétention de ces tables (cible initiale : 30 jours).
4. Déployer la version instrumentée de l'application. Ouvrir une session, lancer un
   calcul et demander un PDF. Attendre quelques minutes avant de consulter les logs.
5. Vérifier que `ContainerAppConsoleLogs` contient ces événements. Les tables ne
   sont pas nécessairement visibles avant la première ingestion.

Références Microsoft : [destinations et diagnostic](https://learn.microsoft.com/en-us/azure/container-apps/log-options),
[schéma de la table](https://learn.microsoft.com/en-us/azure/azure-monitor/reference/tables/containerappconsolelogs).
Avec Azure Monitor, la table s'appelle `ContainerAppConsoleLogs`, champ `Log`.
L'ancien chemin direct Log Analytics utilise `ContainerAppConsoleLogs_CL`, champ `Log_s`.
Les requêtes ci-dessous visent le chemin Azure Monitor retenu ici.

## Événements et limites

Les événements JSON `opti_route.usage.v1` sont écrits sur stdout, sans SDK ni stockage
applicatif supplémentaire. Chaque événement possède un UUID, une date UTC, un identifiant
de session, l'Object ID Entra et le tenant (ou l'identifiant du compte local), le rôle
et la méthode d'authentification. Le nom et l'e-mail ne sont pas enregistrés.

- `session_started` : une fois par session Streamlit et identité. Les interactions et
  reruns ne créent pas de connexion supplémentaire. Un rechargement, un autre onglet ou
  une reconnexion WebSocket peut créer une nouvelle session. Cela mesure les ouvertures
  de session applicative, pas les authentifications Microsoft ni la présence en ligne.
  L'événement précède les contrôles d'habilitation et le chargement du portefeuille.
- `api_call` : chaque appel serveur Azure Maps ou IGN, avec service, opération,
  statut HTTP final, succès HTTP, durée incluant les retries et nombre de retries
  disponibles dans la réponse. Une réponse HTTP 200 invalide pour le métier peut
  néanmoins être comptée comme un succès HTTP.
- `route_calculated` / `route_recalculated` : résultat et durée des fonctions de calcul.
  Un recalcul arrivé à l'étape de calcul émet les deux événements. Utiliser
  `route_calculated` pour compter les calculs et `route_recalculated` pour suivre les
  tentatives de recalcul, y compris celles rejetées avant le calcul.
- `pdf_download_requested` : clic de téléchargement, sans garantie d'enregistrement
  effectif du fichier par le navigateur.

Un appel journalisé n'est pas une unité de facturation : les retries et les éléments
de matrice peuvent modifier la consommation Azure. Les hits de cache sans appel réseau,
les tuiles chargées directement par le navigateur et les opérations Blob/Key Vault ne
sont pas comptés ici. Les comptes locaux partagés ne permettent pas de distinguer les
personnes : utiliser des comptes Entra individuels pour ce besoin.

Pour les authentifications réussies ou échouées, consulter les journaux Entra filtrés
sur l'application Opti Route. Leur envoi vers le workspace se configure séparément
dans Entra, selon les droits et licences du tenant. L'accès à l'application peut encore
être refusé par ses habilitations après une authentification Entra réussie.

Ne pas ajouter les paramètres HTTP, corps, adresses, jetons ou messages d'exception
aux événements. Les identifiants utilisateurs permettent une analyse individuelle :
limiter les droits de lecture du workspace aux personnes chargées de l'exploitation.

## Requêtes Log Analytics

Exécuter chaque bloc séparément. Les journées utilisent l'heure de Paris et suivent
les changements heure d'été / heure d'hiver. La période est limitée à 30 jours.
La déduplication par UUID protège contre une double ingestion du même événement.

### Sessions et utilisateurs actifs par jour

```kusto
ContainerAppConsoleLogs
| where TimeGenerated >= ago(30d) and ContainerAppName == "app-optiroute"
| extend e = parse_json(Log)
| where tostring(e.schema) == "opti_route.usage.v1" and tostring(e.event) == "session_started"
| summarize take_any(*) by EventId=tostring(e.event_id)
| extend Jour=startofday(datetime_utc_to_local(todatetime(e.timestamp), "Europe/Paris"))
| summarize Sessions=count(), UtilisateursActifs=dcount(tostring(e.user_id)) by Jour
| order by Jour asc
```

### Appels par utilisateur, jour et service

```kusto
ContainerAppConsoleLogs
| where TimeGenerated >= ago(30d) and ContainerAppName == "app-optiroute"
| extend e = parse_json(Log)
| where tostring(e.schema) == "opti_route.usage.v1" and tostring(e.event) == "api_call"
| summarize take_any(*) by EventId=tostring(e.event_id)
| extend Jour=startofday(datetime_utc_to_local(todatetime(e.timestamp), "Europe/Paris"))
| summarize Appels=count(), Erreurs=countif(tobool(e.success) == false),
    DureeMoyenneMs=avg(todouble(e.duration_ms)), P95Ms=percentile(todouble(e.duration_ms), 95),
    RetriesObserves=sum(toint(e.retry_count))
    by Jour, Utilisateur=tostring(e.user_id), Service=tostring(e.service), Operation=tostring(e.operation)
| order by Jour desc, Appels desc
```

### Calculs et téléchargements par utilisateur

```kusto
ContainerAppConsoleLogs
| where TimeGenerated >= ago(30d) and ContainerAppName == "app-optiroute"
| extend e = parse_json(Log)
| where tostring(e.schema) == "opti_route.usage.v1"
| where tostring(e.event) in ("route_calculated", "route_recalculated", "pdf_download_requested")
| summarize take_any(*) by EventId=tostring(e.event_id)
| extend Jour=startofday(datetime_utc_to_local(todatetime(e.timestamp), "Europe/Paris"))
| summarize Nombre=count(), Echecs=countif(tobool(e.success) == false)
    by Jour, Utilisateur=tostring(e.user_id), Evenement=tostring(e.event)
| order by Jour desc
```

Enregistrer ces requêtes dans le workspace, puis les ajouter à un Azure Workbook pour
obtenir un tableau de bord unique. `dcount` est une estimation des utilisateurs distincts.
Les journaux ne reconstituent pas l'usage antérieur au déploiement et à l'activation de
la collecte. Ils ne constituent pas un journal d'audit à livraison garantie.

## Export des KPI d'usage

| KPI | Définition |
|---|---|
| Comptes actifs | Comptes Entra distincts ayant réussi au moins un calcul de tournée sur la période |
| Volume d'usage | Calculs de tournée réussis, recalculs réussis compris |
| Sessions | Ouvertures de session et nombre de comptes Entra distincts qui en ont ouvert une |
| Demandes PDF | Clics sur « Télécharger PDF » |
| Taux de réussite des calculs | Calculs réussis / tentatives enregistrées par `route_calculated` × 100 |
| Taux d'adoption | Comptes habilités ayant réussi au moins un calcul / comptes habilités de la population suivie × 100 |

Cette requête produit une ligne agrégée sur les sept derniers jours complets, en heure
de Paris. Pour un bilan sur 30 jours, remplacer `7d` par `30d` et vérifier que la
rétention couvre la période. Dans **log-analytics-optiroute > Journaux**, utiliser le
mode KQL et choisir une plage de recherche couvrant la période ou définie dans la
requête. La requête compte uniquement les comptes Entra et inclut tous leurs rôles
par défaut. Pour suivre un rôle, activer le filtre commenté avec la valeur voulue.

```kusto
let Fuseau = "Europe/Paris";
let FinLocale = startofday(datetime_utc_to_local(now(), Fuseau));
let DebutLocale = FinLocale - 7d;
let DebutUtc = datetime_local_to_utc(DebutLocale, Fuseau);
let FinUtc = datetime_local_to_utc(FinLocale, Fuseau);
let ActiviteParCompte =
    ContainerAppConsoleLogs
    | where TimeGenerated >= DebutUtc and ContainerAppName == "app-optiroute"
    | extend e = parse_json(Log)
    | where tostring(e.schema) == "opti_route.usage.v1" and tostring(e.auth_method) == "entra"
    | extend Horodatage = todatetime(e.timestamp), Evenement = tostring(e.event)
    | where Horodatage >= DebutUtc and Horodatage < FinUtc
    | where Evenement in ("session_started", "route_calculated", "pdf_download_requested")
    // | where toupper(tostring(e.role)) == "ATC"
    | project EventId = tostring(e.event_id), TenantEntra = tolower(tostring(e.tenant_id)),
        ObjectId = tolower(tostring(e.user_id)), Evenement, Succes = tobool(e.success)
    | where isnotempty(EventId) and isnotempty(ObjectId)
    | summarize take_any(TenantEntra, ObjectId, Evenement, Succes) by EventId
    | summarize Sessions = countif(Evenement == "session_started"),
        TentativesCalcul = countif(Evenement == "route_calculated"),
        CalculsReussis = countif(Evenement == "route_calculated" and Succes == true),
        DemandesPdf = countif(Evenement == "pdf_download_requested")
        by TenantEntra, ObjectId;
ActiviteParCompte
| summarize ComptesActifs = countif(CalculsReussis > 0),
    ComptesAvecSession = countif(Sessions > 0), Sessions = sum(Sessions),
    TentativesCalcul = sum(TentativesCalcul), CalculsReussis = sum(CalculsReussis),
    DemandesPdf = sum(DemandesPdf)
| extend DebutInclus = format_datetime(DebutLocale, "yyyy-MM-dd"),
    FinExclue = format_datetime(FinLocale, "yyyy-MM-dd"),
    CalculsEchoues = TentativesCalcul - CalculsReussis,
    TauxReussiteCalculPct = iff(TentativesCalcul > 0,
        round(100.0 * CalculsReussis / TentativesCalcul, 1), real(null))
| project DebutInclus, FinExclue, ComptesActifs, ComptesAvecSession, Sessions,
    CalculsReussis, CalculsEchoues, TauxReussiteCalculPct, DemandesPdf
```

Après exécution, utiliser **Partager > Exporter en CSV** pour Excel, ou exporter
la requête M pour Power BI.
[Options d'export Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/logs/log-analytics-tutorial#export-and-copy-results)

### Calculer le taux d'adoption

1. Établir la liste dédupliquée des comptes éligibles pour la période à partir de
   l'[export des groupes Entra](EXPORT_ENTRA.md). Pour mesurer les accès réellement
   utilisables, conserver les comptes dont le rôle et les habilitations internes
   Opti Route sont valides. Garder la date de référence de la liste et appliquer le
   même périmètre de rôles que pour l'usage.
2. Pour l'export de rapprochement, remplacer le bloc final qui commence par
   `ActiviteParCompte` (sans `let`) par ces deux lignes.

   ```kusto
   ActiviteParCompte
   | where CalculsReussis > 0
   | project TenantEntra, ObjectId
   ```

3. Dans Excel ou Power BI, faire une jointure gauche de la liste des comptes
   habilités vers l'export des comptes actifs, sur l'Object ID Entra du même tenant.
   Diviser le nombre de comptes habilités retrouvés dans les logs par le nombre
   total de comptes habilités. Par exemple, 36 comptes correspondants sur 120
   habilités donnent **30 % d'adoption**. Laisser le taux vide si la liste des
   habilités est indisponible ou vide. Partager les résultats agrégés.

## Bilan hebdomadaire depuis le 9 novembre 2026

1. Copier [la requête hebdomadaire](usage_hebdomadaire.kql) dans
   **log-analytics-optiroute > Journaux** en mode KQL. Sélectionner la plage
   définie dans la requête, puis exécuter. La date de départ est le lundi 9 novembre
   2026 et les semaines vont du lundi au dimanche, en heure de Paris. La semaine
   en cours s'arrête à l'heure d'exécution et porte l'indicateur `SemaineEnCours`.
2. Exporter le résultat `KpiHebdomadaires` en CSV. Il contient les comptes Entra
   actifs, les comptes ayant ouvert une session, le volume de sessions, les calculs
   tentés, réussis et échoués, leur taux de réussite, les recalculs réussis et échoués
   et les clics PDF. Les recalculs réussis sont déjà compris dans les calculs réussis.
3. Pour les KPI techniques, remplacer la dernière ligne par `AppelsApiParSemaine`.
   Cet export donne les appels, les erreurs, le taux d'erreur, les durées moyenne et
   P95 et les retries observés par semaine, service et opération pour Azure Maps et IGN.

Le code de télémétrie a été ajouté au dépôt le 18 novembre 2026 (commit `e3a4132`).
Le workflow de ce jour indique que l'image `v1.1.5` a été publiée et que le
déploiement attendait la Container App.
[Exécution GitHub Actions du 18 novembre](https://github.com/LouisFayeSig/Opti_route_com/actions/runs/44270820151)

La première trace disponible dépend de la date de déploiement, de l'activation de la
collecte et de la rétention de la table. Une semaine sans événement accessible affiche
des KPI vides. Les colonnes de première et dernière trace bornent les événements
observés. Si la rétention interrogeable est de 30 jours, vérifier si les données plus
anciennes sont encore conservées en rétention longue durée avant de chercher à les
récupérer. [Rétention et recherche dans Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/logs/data-retention-configure)

### Obtenir le taux d'utilisation dans Excel ou Power BI

1. Importer le CSV `KpiHebdomadaires` dans Power Query sous le nom `KPIHebdo`.
2. Dans Azure, remplacer la dernière ligne par `ComptesActifsParSemaine`. Exporter
   le résultat en CSV et l'importer sous le nom `ActifsHebdo`. Exécuter les deux
   exports à la suite. Pour figer leur date de fin, remplacer `now()` par le même
   `datetime(...)` en UTC dans les deux requêtes.
3. Importer la liste historique des habilitations sous le nom `HabilitesHebdo`,
   avec les colonnes `Semaine`, `TenantEntra` et `ObjectId`. `Semaine` est la
   date du lundi au format `AAAA-MM-JJ`. Compter chaque compte disposant d'un accès
   valide à un moment de la semaine. Utiliser les habilitations historiques, avec
   l'[export Entra](EXPORT_ENTRA.md) conservé pour la période et les données
   d'habilitation Opti Route disponibles. Garder les en-têtes pour une liste vide.
4. Créer une requête vide et coller le contenu du
   [script Power Query](usage_hebdomadaire_adoption.pq) dans l'éditeur avancé.
   Il ajoute le nombre de comptes habilités, le nombre de comptes habilités ayant
   réussi au moins un calcul et leur ratio `TauxUtilisationObservePct`. Une semaine
   sans traces ou sans liste d'habilitations vérifiable garde un taux vide. Pour
   une semaine avec collecte partielle, le taux porte sur les calculs observés
   pendant la partie disponible.

### Détailler les actions par compte et par rôle

Dans la requête hebdomadaire, remplacer la dernière ligne par
`UsageParCompteParSemaine`. L'export donne une ligne par compte Entra et par semaine
avec les ouvertures de session, les calculs tentés, réussis et échoués, les recalculs
et les clics PDF. Les comptes qui ont seulement ouvert une session sont inclus.

Dans Excel ou Power BI, faire une jointure gauche de cet export vers la liste des
habilitations sur l'Object ID du même tenant pour ajouter le rôle. Vérifier que la
liste contient un rôle unique par compte et qu'elle correspond à la période suivie.
Un compte absent de la liste garde un rôle vide. Les volumes de calcul et
d'export PDF par rôle s'obtiennent ensuite par somme. Pour compter les comptes sur
plusieurs semaines, dédupliquer leurs identifiants sur l'ensemble de la période.

## Extraction du bilan mensuel

Depuis la racine du dépôt, ouvrir PowerShell avec Azure CLI et une session permettant
de lire le workspace `log-analytics-optiroute`. Sur un poste local, ouvrir la
session avec `az login`. Le script cherche le workspace dans le groupe
`FR-RG-OPTIROUTE` de l'abonnement sélectionné. On peut aussi passer directement
son ID de workspace avec `-WorkspaceId`.

```powershell
./scripts/export_usage_mensuel.ps1
```

Le mois civil précédent, en heure de Paris, est sélectionné automatiquement.
Pour rejouer un mois précis, utiliser `-Mois 2026-11`. Si le mois choisi est en
cours, la période s'arrête à l'instant de l'exécution. Les quatre CSV sont placés
dans un sous-dossier `export-...` de `build/exports-usage/AAAA-MM`. Le script
affiche le chemin du ZIP qui les contient. Dans Excel, les CSV s'importent en
UTF-8 avec le séparateur point-virgule.

| Fichier | Contenu |
|---|---|
| `KpiMensuel.csv` | Comptes distincts sur le mois, sessions, tentatives, calculs réussis et échoués, recalculs et clics PDF |
| `KpiHebdo.csv` | Mêmes dates, avec un détail semaine par semaine et les bornes des semaines partielles |
| `UsageCompteHebdo.csv` | Actions par compte et semaine pour le rapprochement avec `Users` |
| `ApiHebdo.csv` | Volumes, erreurs et latences par semaine, service et opération |

Azure Cloud Shell en mode **PowerShell** permet le même lancement depuis le
portail. Déposer les deux fichiers
[`export_usage_mensuel.ps1`](../scripts/export_usage_mensuel.ps1) et
[`usage_hebdomadaire.kql`](usage_hebdomadaire.kql) dans le même dossier, puis lancer
`./export_usage_mensuel.ps1 -Requete ./usage_hebdomadaire.kql`. Dans **Gérer les
fichiers > Télécharger**, coller le chemin du ZIP affiché.
[Gestion des fichiers dans Azure Cloud Shell](https://learn.microsoft.com/azure/cloud-shell/use-the-shell-window#manage-files-menu)

Le taux d'utilisation et le rôle de chaque compte se calculent avec la liste
d'habilitations datée du mois, selon la procédure de rapprochement ci-dessus.
Pour le taux mensuel, compter une seule fois chaque compte ayant réussi un calcul
pendant le mois.

### Planifier l'extraction dans Azure

Une Logic App peut lancer les requêtes le 1er de chaque mois, en heure de Paris,
avec un déclencheur **Récurrence**, une action **Azure Monitor Logs** puis une
écriture des fichiers dans Azure Blob Storage. Utiliser une identité autorisée
à lire le workspace et un stockage dont les droits couvrent les exports par
compte. Les bornes des requêtes sont le début du mois précédent et le début du
mois en cours, convertis en UTC. Une rétention interrogeable de 60 jours couvre
un mois de 31 jours et laisse une marge pour le rejouer.
[Export planifié avec Logic Apps](https://learn.microsoft.com/azure/azure-monitor/logs/logs-export-logic-app)

## Validation de la version

Avec l'environnement de développement installé :

```powershell
poetry run pytest tests/test_telemetry.py tests/test_azure_maps.py tests/test_ign_geocoding.py tests/test_optimizer_planner_exports.py
poetry run ruff check app.py src/opti_route/telemetry.py src/opti_route/azure_maps.py src/opti_route/ign_geocoding.py src/opti_route/planner.py tests/test_telemetry.py
```

Les tests couvrent le comptage unique des sessions, le changement d'identité,
l'isolation entre threads, les appels en erreur, les retries et l'absence de données
de requête ou de messages privés dans les événements. Vérifier également dans Azure
qu'une interaction Streamlit ne génère pas un second `session_started` et que les
appels de deux comptes distincts portent leurs identifiants respectifs.
