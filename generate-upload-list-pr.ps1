#!/usr/bin/env pwsh
<#
Minimal: recibe -SourceBranch (rama con cambios) y -TargetBranch (rama destino)
y devuelve por stdout únicamente las líneas de `git diff --name-status target..source`.

Uso:
  .\generate-upload-list-pr.ps1 -SourceBranch develop -TargetBranch main

Salida:
  - si hay cambios: cada línea del diff (por ejemplo: "A\tpath/to/file.xml")
  - si no hay cambios: mensaje "No differences found between <targetRef> and <sourceRef>"
  - si no se pueden resolver las ramas: mensaje de error con detalle
#>

param(
    [Parameter(Mandatory=$true)][string]$SourceBranch,
    [Parameter(Mandatory=$true)][string]$TargetBranch
)

function Normalize-BranchName($b) {
    if (-not $b) { return $null }
    if ($b -match 'refs/heads/(?<name>.+)') { return $Matches['name'] }
    if ($b -match '^origin/') { return ($b -replace '^origin/','') }
    return $b
}

$SourceBranch = Normalize-BranchName $SourceBranch
$TargetBranch = Normalize-BranchName $TargetBranch

try {
    $gitRoot = (& git rev-parse --show-toplevel) 2>$null
} catch {
    Write-Output "ERROR: No se detectó un repositorio git. Ejecuta el script desde dentro de un repo."
    exit 1
}

Set-Location $gitRoot

# Resolver preferente: origin/<branch> si existe, sino la rama local
function ResolveRefForDiff($branch) {
    if (-not $branch) { return $null }
    & git show-ref --verify --quiet "refs/remotes/origin/$branch"
    if ($LASTEXITCODE -eq 0) { return "origin/$branch" }
    & git show-ref --verify --quiet "refs/heads/$branch"
    if ($LASTEXITCODE -eq 0) { return $branch }
    return $null
}

$sourceRef = ResolveRefForDiff $SourceBranch
$targetRef = ResolveRefForDiff $TargetBranch

if (-not $sourceRef -or -not $targetRef) {
    Write-Output "ERROR: no se pudo resolver una o ambas ramas. sourceResolved='$sourceRef' targetResolved='$targetRef'"
    exit 2
}

# Asegurarse de tener refs remotas actualizadas
git fetch origin --prune --quiet 2>$null

# Ejecutar diff forzado a no usar pager y capturar solo stdout
$diffLines = & git --no-pager -c core.pager=cat diff --name-status "$targetRef..$sourceRef" 2>$null
if (-not $diffLines -or $diffLines.Count -eq 0) {
    Write-Output "No differences found between $targetRef and $sourceRef"
    exit 0
}

foreach ($l in $diffLines) { Write-Output $l }

exit 0

    Write-Output "Archivo detectado: $path (status=$status)"

    # ------------------------- FILTRADO -------------------------
    # Queremos: todos los archivos bajo cualquier carpeta 'Metadata' (cualquier extensión)
    # y también conservar la detección de elementos AxClass/AxTable/AxForm/AxQuery/AxView
    $include = $false
    # 1) cualquier path que contenga una carpeta 'Metadata' (también si comienza por 'Metadata/')
    if ($path -match '(?i)(^|[\\/])Metadata([\\/]|$)') {
        $include = $true
    } else {
        # 2) si alguna parte del path coincide con keysPattern (AxClass, AxTable, ...)
        $parts = ($path -split '[\\/]') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }
        foreach ($p in $parts) {
            if ($p -match $keysPattern) { $include = $true; break }
        }
    }

    if (-not $include) {
        Write-Output "No coincide con el patrón (se omite): $path"
        continue
    }

    Write-Output "Archivo filtrado: $path"

    # obtener diff hunks para este archivo (si hay comparación de ramas)
    $ranges = New-Object System.Collections.ArrayList
    try {
        $diffForFile = & git diff -U0 $targetRef..$sourceRef -- "$path" 2>$null
        $diffText = $diffForFile -join "`n"
        $ranges = Parse-GitDiffLines $diffText
    } catch {
        $ranges = New-Object System.Collections.ArrayList
    }

    # si es archivo agregado y no hay info de diff, intentar calcular total de líneas consultando el blob en la referencia source
    if ($changeType -eq 'A' -and $ranges.Count -eq 0) {
        # primero intentar git show origin/source:./path
        $lineCount = 0
        try {
            # PowerShell interpolation treats $sourceRef:$path as an invalid variable name.
            # Build the refspec explicitly to avoid parser issues.
            $spec = "$($sourceRef):$path"
            $blob = (& git show $spec) 2>$null
            if ($blob) { $lineCount = ($blob -split "`n").Count }
        } catch { $lineCount = 0 }

        if ($lineCount -eq 0) {
            # fallback a archivo en el FS si existe
            if (Test-Path -LiteralPath $path) {
                try { $lineCount = (Get-Content -LiteralPath $path -ErrorAction Stop).Count } catch { $lineCount = 0 }
            }
        }

        if ($lineCount -gt 0) { $ranges.Add("1-$lineCount") | Out-Null }
    }

    # deleted files: mark as DELETED
    if ($changeType -eq 'D') {
        $rangeSpec = '(deleted)'
    } else {
        if ($ranges.Count -eq 0) { $rangeSpec = '(no-line-info)' } else { $rangeSpec = ($ranges -join ',') }
    }

    $entries += [pscustomobject]@{
        Path = $path
        Status = $changeType
        LineSpec = $rangeSpec
        Extra = $extra
    }
}

# Escribir salida
$outFile = Join-Path $gitRoot $OutFileName

$meta = @()
$meta += "# files-to-upload (PR compare) generated: $(Get-Date -Format u)"
$meta += "# repository root: $gitRoot"
$meta += "# source_branch: $SourceBranch (remote: $sourceRef)"
$meta += "# target_branch: $TargetBranch (remote: $targetRef)"
$meta += "# candidates_total: $($entries.Count)"
$meta += "# filter_pattern: $keysPattern"
$meta += ""

Set-Content -Path $outFile -Value $meta -Encoding UTF8

if ($entries.Count -eq 0) {
    Add-Content -Path $outFile -Value "# No matching files found between $targetRef and $sourceRef"
} else {
    foreach ($e in $entries | Sort-Object Path) {
        $line = "$($e.Path) : status=$($e.Status) | lines=$($e.LineSpec)"
        if ($e.Extra.ContainsKey('OldPath')) { $line += " | oldPath=$($e.Extra.OldPath)" }
        Add-Content -Path $outFile -Value $line
    }
}

Write-Output "Wrote $($entries.Count) entries to $outFile (source=$SourceBranch, target=$TargetBranch)"
