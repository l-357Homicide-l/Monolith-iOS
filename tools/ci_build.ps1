param(
    [ValidateSet("xyz.nextalone.nagram", "app.swiftgram.ios", "ph.telegra.Telegraph")]
    [string]$BundleId = "xyz.nextalone.nagram",
    [string]$Label = "stage1",
    [string]$RunId = "",
    [switch]$NoInject,
    [switch]$Watch,
    [switch]$Download
)

$ErrorActionPreference = "Stop"
$Repo = "l-357Homicide-l/Monolith-iOS"
$Workflow = "monolith-build.yml"
$OutDir = Join-Path $PSScriptRoot "..\out"
$SideloadDir = Join-Path $PSScriptRoot "sideload"
$PatchScript = Join-Path $PSScriptRoot "patch_ipa_sideload.py"

if (-not $RunId) {
    Write-Host "[ci_build] Triggering $Workflow on $Repo (bundle_id=$BundleId, label=$Label)..."
    gh workflow run $Workflow -R $Repo `
        -f "bundle_id=$BundleId" `
        -f "release_label=$Label"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    Start-Sleep -Seconds 5
    $RunId = (gh run list -R $Repo --workflow $Workflow --limit 1 --json databaseId --jq '.[0].databaseId').Trim()
    if (-not $RunId) {
        Write-Host "[ci_build] Could not resolve run ID yet. Check: gh run list -R $Repo"
        exit 1
    }
}

Write-Host "[ci_build] Run ID: $RunId"
Write-Host "[ci_build] URL   : https://github.com/$Repo/actions/runs/$RunId"

if ($Watch -or $Download) {
    $status = (gh run view $RunId -R $Repo --json status --jq '.status').Trim()
    if ($status -ne "completed") {
        gh run watch $RunId -R $Repo --exit-status
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }
}

if ($Download) {
    $dlDir = Join-Path $OutDir "run_$RunId"
    New-Item -ItemType Directory -Force -Path $dlDir | Out-Null
    Write-Host "[ci_build] Downloading artifacts to $dlDir ..."
    gh run download $RunId -R $Repo --dir $dlDir
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    $unsignedIpas = Get-ChildItem -Path $dlDir -Recurse -Filter "*_unsigned.ipa"
    if (-not $unsignedIpas) {
        $unsignedIpas = Get-ChildItem -Path $dlDir -Recurse -Filter "*.ipa"
    }

    $hasZx = Test-Path (Join-Path $SideloadDir "zxPluginsInject.dylib")
    $hasSf = Test-Path (Join-Path $SideloadDir "sideloadFixerLol.dylib")

    if (-not $NoInject -and $hasZx -and $hasSf -and $unsignedIpas) {
        foreach ($ipa in $unsignedIpas) {
            $outName = ($ipa.BaseName -replace '_unsigned$', '') + "_feather.ipa"
            $outPath = Join-Path $OutDir $outName
            Write-Host "[ci_build] Locally patching $($ipa.Name) -> $outName ..."
            python $PatchScript --input $ipa.FullName --output $outPath --sideload-dir $SideloadDir
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        }
    } elseif (-not $NoInject -and (-not $hasZx -or -not $hasSf)) {
        Write-Host "[ci_build] Local sideload dylibs not found in $SideloadDir; leaving unsigned IPA as-is."
    }

    Get-ChildItem -Path $OutDir -Recurse -Filter "*.ipa" | Select-Object FullName, Length
}
