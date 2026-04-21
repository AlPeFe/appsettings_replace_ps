#Requires -Version 5.1
<#
.SYNOPSIS
    Configurador interactivo de appsettings.json para múltiples proyectos .NET.
    - Ignora secciones: Serilog, Logging, AllowedHosts.
    - Valores comunes entre ficheros: se pregunta una vez y se aplica a todos.
    - Valores distintos por fichero: se pregunta por separado.
    - ConnectionStrings: cada cadena se gestiona individualmente.
    - Pulsa ENTER (sin escribir nada) para conservar el valor actual.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

# ─── Secciones a ignorar completamente ─────────────────────────────────────────
$IGNORED_SECTIONS = @('Serilog', 'Logging', 'AllowedHosts')

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━  FUNCIONES  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

function Remove-JsonComments([string]$content) {
    # Elimina comentarios // preservando URLs (://)
    return $content -replace '(?m)(?<!:)//[^\r\n]*', ''
}

function Get-FlatLeaves {
    <#
        Aplana un PSCustomObject en un hashtable { "Seccion.SubSeccion.Clave" = valor }.
        Los arrays y escalares son hojas; los objetos anidados se recorren recursivamente.
    #>
    param(
        [Parameter(Mandatory)] $Node,
        [string]   $Prefix       = '',
        [string[]] $SkipTopLevel = @()
    )

    $result = [ordered]@{}

    if ($Node -isnot [System.Management.Automation.PSCustomObject]) {
        if ($Prefix) { $result[$Prefix] = $Node }
        return $result
    }

    foreach ($prop in $Node.PSObject.Properties) {
        $key  = $prop.Name
        $val  = $prop.Value
        $path = if ($Prefix) { "$Prefix.$key" } else { $key }

        # Saltar secciones ignoradas en el nivel raíz
        if (-not $Prefix -and $SkipTopLevel -contains $key) { continue }

        if ($val -is [System.Management.Automation.PSCustomObject]) {
            $nested = Get-FlatLeaves -Node $val -Prefix $path
            foreach ($k in $nested.Keys) { $result[$k] = $nested[$k] }
        } else {
            $result[$path] = $val   # escalar o array → hoja
        }
    }

    return $result
}

function Format-LeafValue($val) {
    if ($null -eq $val)          { return '(null)' }
    if ($val -is [bool])         { return $val.ToString().ToLower() }
    if ($val -is [System.Array]) {
        $items = $val | ForEach-Object { if ($_ -is [string]) { "`"$_`"" } else { "$_" } }
        return '[' + ($items -join ', ') + ']'
    }
    return "$val"
}

function Convert-InputToTyped([string]$Raw, $OriginalVal) {
    $trimmed = $Raw.Trim()
    if ($OriginalVal -is [bool]) {
        switch ($trimmed.ToLower()) {
            'true'  { return $true  }
            'false' { return $false }
            default { return $OriginalVal }
        }
    }
    if ($OriginalVal -is [int]) {
        $n = 0; if ([int]::TryParse($trimmed, [ref]$n)) { return $n }
    }
    if ($OriginalVal -is [long]) {
        $n = 0L; if ([long]::TryParse($trimmed, [ref]$n)) { return $n }
    }
    if ($OriginalVal -is [double]) {
        $n = 0.0
        if ([double]::TryParse($trimmed, [System.Globalization.NumberStyles]::Any,
            [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $n }
    }
    if ($OriginalVal -is [System.Array]) {
        # El usuario puede introducir valores separados por coma
        $items = $trimmed -split ',' | ForEach-Object { $_.Trim().Trim('"').Trim("'") }
        if ($OriginalVal.Count -gt 0 -and $OriginalVal[0] -is [int]) {
            return , @($items | ForEach-Object { [int]$_ })
        }
        return , @($items)
    }
    return $trimmed
}

function Set-JsonLeaf {
    <# Navega el árbol PSCustomObject y asigna el valor en la hoja indicada. #>
    param(
        [Parameter(Mandatory)] $Root,
        [string[]] $Parts,
        $NewVal
    )
    $node = $Root
    for ($i = 0; $i -lt ($Parts.Count - 1); $i++) {
        $node = $node.($Parts[$i])
    }
    $node.PSObject.Properties[$Parts[-1]].Value = $NewVal
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━  INICIO  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

Write-Host ""
Write-Host "╔══════════════════════════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║        AppSettings Interactive Configurator                  ║" -ForegroundColor Cyan
Write-Host "║  Pulsa ENTER para conservar el valor actual                  ║" -ForegroundColor DarkCyan
Write-Host "╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Cyan
Write-Host ""

# ─── Localizar ficheros ────────────────────────────────────────────────────────
$searchRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

$jsonFiles = Get-ChildItem -Path $searchRoot -Filter 'appsettings*.json' -Recurse -File |
             Sort-Object FullName

if ($jsonFiles.Count -eq 0) {
    Write-Warning "No se encontraron ficheros appsettings*.json en: $searchRoot"
    exit 1
}

Write-Host "Ficheros encontrados:" -ForegroundColor Green
foreach ($f in $jsonFiles) {
    $rel = $f.FullName.Substring($searchRoot.Length).TrimStart('\', '/')
    Write-Host "  • $rel" -ForegroundColor DarkGray
}
Write-Host ""

# ─── Cargar y aplanar ─────────────────────────────────────────────────────────
$store = @{}   # filePath -> @{ File; Parsed; Leaves; Changed }

foreach ($f in $jsonFiles) {
    $raw = Get-Content $f.FullName -Raw -Encoding UTF8
    $raw = Remove-JsonComments $raw

    try {
        $parsed = $raw | ConvertFrom-Json
    }
    catch {
        Write-Warning "Omitiendo $($f.FullName) (error de parseo): $_"
        continue
    }

    $store[$f.FullName] = @{
        File    = $f
        Parsed  = $parsed
        Leaves  = (Get-FlatLeaves -Node $parsed -SkipTopLevel $IGNORED_SECTIONS)
        Changed = $false
    }
}

# ─── Construir índice: keyPath → { filePath → valor } ─────────────────────────
$keyIndex = [ordered]@{}

# Recolectar todas las claves únicas, ConnectionStrings primero
$allKeys = ($store.Values | ForEach-Object { $_.Leaves.Keys }) |
           Sort-Object -Unique { if ($_ -like 'ConnectionStrings.*') { "0_$_" } else { "1_$_" } }

foreach ($key in $allKeys) {
    $keyIndex[$key] = @{}
    foreach ($fp in $store.Keys) {
        if ($store[$fp].Leaves.Contains($key)) {
            $keyIndex[$key][$fp] = $store[$fp].Leaves[$key]
        }
    }
}

# ─── Interacción campo a campo ─────────────────────────────────────────────────
$pendingChanges = @{}   # filePath → @{ keyPath → valorTipado }
$lastSection    = ''

foreach ($keyPath in $keyIndex.Keys) {

    $fileVals  = $keyIndex[$keyPath]          # filePath → valor actual
    $filePaths = @($fileVals.Keys)
    $topSection = $keyPath.Split('.')[0]

    # ── Cabecera de sección ──
    if ($topSection -ne $lastSection) {
        $bar = '═' * [Math]::Max(2, 52 - $topSection.Length)
        Write-Host ""
        Write-Host "  ══ $topSection $bar" -ForegroundColor Magenta
        $lastSection = $topSection
    }

    # ── Calcular si todos los ficheros comparten el mismo valor ──
    $formattedVals = @($filePaths | ForEach-Object { Format-LeafValue $fileVals[$_] } | Sort-Object -Unique)
    $allSame       = ($formattedVals.Count -eq 1)

    # ── Nombre de proyectos que contienen esta clave ──
    $projects = $filePaths | ForEach-Object { Split-Path (Split-Path $_ -Parent) -Leaf }

    Write-Host ""
    Write-Host "  ► " -NoNewline -ForegroundColor Cyan
    Write-Host $keyPath -NoNewline -ForegroundColor White
    Write-Host "  " -NoNewline

    if ($filePaths.Count -gt 1) {
        Write-Host "[$($projects -join ', ')]" -ForegroundColor DarkCyan
    } else {
        Write-Host "[solo: $($projects[0])]" -ForegroundColor DarkYellow
    }

    if ($allSame) {
        # ── Valor idéntico en todos: mostrar una vez ──
        Write-Host "    Actual  : " -NoNewline -ForegroundColor DarkGray
        Write-Host $formattedVals[0] -ForegroundColor Green
    } else {
        # ── Valores distintos: mostrar cada uno como referencia ──
        foreach ($fp in $filePaths) {
            $proj    = Split-Path (Split-Path $fp -Parent) -Leaf
            $current = Format-LeafValue $fileVals[$fp]
            Write-Host "    [$proj] Actual  : " -NoNewline -ForegroundColor DarkGray
            Write-Host $current -ForegroundColor Green
        }
    }

    # ── Preguntar UNA SOLA VEZ y aplicar a todos los ficheros ──
    $answer = Read-Host "    Nuevo   "

    if ($answer.Trim() -ne '') {
        foreach ($fp in $filePaths) {
            $typed = Convert-InputToTyped -Raw $answer -OriginalVal $fileVals[$fp]
            if (-not $pendingChanges.ContainsKey($fp)) { $pendingChanges[$fp] = @{} }
            $pendingChanges[$fp][$keyPath] = $typed
        }
    }
}

# ─── Aplicar y guardar ─────────────────────────────────────────────────────────
Write-Host ""
Write-Host ""

if ($pendingChanges.Count -eq 0) {
    Write-Host "  Sin cambios. No se modificó ningún fichero." -ForegroundColor Yellow
    exit 0
}

Write-Host "  Aplicando cambios..." -ForegroundColor Cyan
Write-Host ""

foreach ($fp in $pendingChanges.Keys) {
    $data = $store[$fp]

    foreach ($keyPath in $pendingChanges[$fp].Keys) {
        $parts  = $keyPath -split '\.'
        $newVal = $pendingChanges[$fp][$keyPath]

        try {
            Set-JsonLeaf -Root $data.Parsed -Parts $parts -NewVal $newVal
            $data.Changed = $true
        }
        catch {
            Write-Warning "  No se pudo establecer '$keyPath' en $fp : $_"
        }
    }
}

$utf8NoBom = New-Object System.Text.UTF8Encoding $false

foreach ($fp in $store.Keys) {
    if (-not $store[$fp].Changed) { continue }

    $rel  = $fp.Substring($searchRoot.Length).TrimStart('\', '/')
    $json = $store[$fp].Parsed | ConvertTo-Json -Depth 20

    [System.IO.File]::WriteAllText($fp, $json, $utf8NoBom)

    Write-Host "  ✓ " -NoNewline -ForegroundColor Green
    Write-Host $rel -ForegroundColor White
}

Write-Host ""
Write-Host "  ✔  ¡Completado!" -ForegroundColor Green
Write-Host ""
