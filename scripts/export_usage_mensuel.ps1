[CmdletBinding()]
param(
    [ValidatePattern('^\d{4}-(0[1-9]|1[0-2])$')]
    [string]$Mois,

    [guid]$WorkspaceId,

    [string]$Requete = (Join-Path $PSScriptRoot '../deployment/usage_hebdomadaire.kql'),

    [string]$Dossier = 'build/exports-usage'
)

$ErrorActionPreference = 'Stop'
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "Azure CLI (az) est requis. Utiliser Azure Cloud Shell en mode PowerShell ou installer Azure CLI."
}

$fuseauId = if ($env:OS -eq 'Windows_NT') { 'Romance Standard Time' } else { 'Europe/Paris' }
$fuseauParis = [TimeZoneInfo]::FindSystemTimeZoneById($fuseauId)
$maintenantUtc = [datetime]::UtcNow
$maintenantParis = [TimeZoneInfo]::ConvertTimeFromUtc($maintenantUtc, $fuseauParis)
if (-not $Mois) {
    $Mois = $maintenantParis.AddMonths(-1).ToString('yyyy-MM', [Globalization.CultureInfo]::InvariantCulture)
}
$debutLocal = [datetime]::ParseExact("${Mois}-01", 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
if ($debutLocal -gt $maintenantParis) {
    throw "Le mois $Mois est dans le futur."
}
$finUtc = [TimeZoneInfo]::ConvertTimeToUtc($debutLocal.AddMonths(1), $fuseauParis)
if ($finUtc -gt $maintenantUtc) {
    $finUtc = $maintenantUtc
}

$source = Get-Content -LiteralPath $Requete -Raw -Encoding UTF8
$debutKql = $debutLocal.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
$finKql = $finUtc.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", [Globalization.CultureInfo]::InvariantCulture)
$bornes = [ordered]@{
    DebutLocal = $debutKql
    FinUtc     = $finKql
}
foreach ($nom in $bornes.Keys) {
    $motif = "(?m)^let $nom = [^;\r\n]+;[ \t]*\r?$"
    if ([regex]::Matches($source, $motif).Count -ne 1) {
        throw "La requete doit definir une seule fois $nom."
    }
    $source = [regex]::Replace($source, $motif, "let $nom = datetime($($bornes[$nom]));")
}
$derniereLigne = '(?m)^KpiHebdomadaires[ \t\r\n]*\z'
if (-not [regex]::IsMatch($source, $derniereLigne)) {
    throw "La derniere ligne de la requete doit etre KpiHebdomadaires."
}
$instructions = [regex]::Replace($source, $derniereLigne, '')

if (-not $WorkspaceId -or $WorkspaceId -eq [guid]::Empty) {
    $rechercheWorkspace = @(
        'monitor', 'log-analytics', 'workspace', 'show',
        '--resource-group', 'FR-RG-OPTIROUTE', '--workspace-name', 'log-analytics-optiroute',
        '--query', 'customerId', '--output', 'tsv', '--only-show-errors'
    )
    $identifiant = & az @rechercheWorkspace
    if ($LASTEXITCODE -ne 0 -or -not $identifiant) {
        throw "Workspace introuvable. Verifier la session az login et l'abonnement, ou fournir -WorkspaceId."
    }
    $WorkspaceId = [guid]$identifiant.Trim()
}

function Write-UsageCsv($Table, [string]$Path) {
    $colonnes = @($Table.columns | ForEach-Object { $_.name })
    $lignes = foreach ($valeurs in $Table.rows) {
        $ligne = [ordered]@{}
        for ($i = 0; $i -lt $colonnes.Count; $i++) {
            $ligne[$colonnes[$i]] = $valeurs[$i]
        }
        [pscustomobject]$ligne
    }
    $csv = if ($null -ne $lignes) {
        $lignes | ConvertTo-Csv -NoTypeInformation -Delimiter ';'
    }
    else {
        '"' + (($colonnes -replace '"', '""') -join '";"') + '"'
    }
    [IO.File]::WriteAllLines($Path, [string[]]@($csv), [Text.UTF8Encoding]::new($true))
}

$sorties = [ordered]@{
    'KpiMensuel.csv'       = 'KpiPeriode'
    'KpiHebdo.csv'         = 'KpiHebdomadaires'
    'UsageCompteHebdo.csv' = 'UsageParCompteParSemaine'
    'ApiHebdo.csv'         = 'AppelsApiParSemaine'
}
$endpoint = "https://api.loganalytics.azure.com/v1/workspaces/$WorkspaceId/query"
$tables = [ordered]@{}
$payloadPath = [IO.Path]::GetTempFileName()
$appelLogs = @(
    'rest', '--method', 'post', '--url', $endpoint, '--resource', 'https://api.loganalytics.io',
    '--headers', 'Content-Type=application/json', '--body', "@$payloadPath",
    '--output', 'json', '--only-show-errors'
)
try {
    foreach ($fichier in $sorties.Keys) {
        $payload = @{ query = $instructions + [Environment]::NewLine + $sorties[$fichier] } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText($payloadPath, $payload, [Text.UTF8Encoding]::new($false))
        $resultat = & az @appelLogs
        if ($LASTEXITCODE -ne 0) {
            throw "La requete $($sorties[$fichier]) a echoue."
        }
        $reponse = ($resultat -join [Environment]::NewLine) | ConvertFrom-Json
        if ($reponse.error) {
            throw "Resultat incomplet pour $($sorties[$fichier]) ($($reponse.error.code)) : $($reponse.error.message)"
        }
        $resultats = @($reponse.tables | Where-Object { $_.name -eq 'PrimaryResult' })
        if ($resultats.Count -ne 1 -or -not $resultats[0].columns) {
            throw "Table de resultats manquante pour $($sorties[$fichier])."
        }
        $tables[$fichier] = $resultats[0]
    }
}
finally {
    [IO.File]::Delete($payloadPath)
}

# Publier le dossier quand toutes les requetes et ecritures ont reussi.
$dossierMois = (New-Item -ItemType Directory -Path (Join-Path $Dossier $Mois) -Force).FullName
$suffixe = '{0:yyyyMMdd-HHmmss}-{1}' -f [datetime]::UtcNow, [guid]::NewGuid().ToString('N').Substring(0, 8)
$tempExport = (New-Item -ItemType Directory -Path (Join-Path $dossierMois ".en-cours-$suffixe")).FullName
foreach ($fichier in $tables.Keys) {
    Write-UsageCsv $tables[$fichier] (Join-Path $tempExport $fichier)
}
$nomArchive = "OptiRoute-usage-$Mois.zip"
$csvPaths = @($tables.Keys | ForEach-Object { Join-Path $tempExport $_ })
Compress-Archive -LiteralPath $csvPaths -DestinationPath (Join-Path $tempExport $nomArchive)

$export = Join-Path $dossierMois "export-$suffixe"
[IO.Directory]::Move($tempExport, $export)

if (@($tables['KpiMensuel.csv'].rows).Count -eq 0) {
    Write-Warning "Aucune trace accessible pour $Mois. Verifier la collecte et la retention de la table."
}
Write-Output (Join-Path $export $nomArchive)
