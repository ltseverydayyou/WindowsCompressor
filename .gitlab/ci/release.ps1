$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'
$root = (Get-Location).Path
$tag = if ($env:CI_COMMIT_TAG) { $env:CI_COMMIT_TAG } else { $env:RELEASE_TAG }
if ($tag -notmatch '^v\d+\.\d+\.\d+$') { throw 'A semantic release tag is required.' }
$version = $tag.Substring(1)
[xml]$proj = Get-Content 'WindowsCompressor.csproj'
if ([string]$proj.Project.PropertyGroup.Version -ne $version) { throw 'Release tag does not match the project version.' }
git show-ref --verify --quiet "refs/tags/$tag"
if ($LASTEXITCODE -eq 0) {
    git diff --exit-code $tag HEAD -- WindowsCompressor.csproj App.xaml App.xaml.cs GlobalUsings.cs MainWindow.xaml MainWindow.xaml.cs Models Services Assets
    if ($LASTEXITCODE -ne 0) { throw 'The existing tag contains different application sources.' }
}
New-Item -ItemType Directory -Force 'dist', '.tools' | Out-Null
Invoke-WebRequest 'https://dot.net/v1/dotnet-install.ps1' -UseBasicParsing -OutFile '.tools/dotnet-install.ps1'
& '.tools/dotnet-install.ps1' -Channel '10.0' -InstallDir "$root/.tools/dotnet" -NoPath
if (-not (Test-Path "$root/.tools/dotnet/dotnet.exe")) { throw 'Installing the .NET SDK failed.' }
$env:DOTNET_ROOT = "$root/.tools/dotnet"
$env:PATH = "$env:DOTNET_ROOT;$env:PATH"
& "$env:DOTNET_ROOT/dotnet.exe" publish 'WindowsCompressor.csproj' -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -p:EnableCompressionInSingleFile=true -o "$root/dist"
if ($LASTEXITCODE -ne 0) { throw 'Publishing Compressor failed.' }
$exe = Join-Path $root 'dist/Compressor.exe'
if (-not (Test-Path $exe) -or (Get-Item $exe).Length -lt 1MB) { throw 'Compressor.exe is missing or incomplete.' }
$proc = Start-Process -FilePath $exe -WorkingDirectory "$root/dist" -PassThru
try {
    Start-Sleep -Seconds 5
    $proc.Refresh()
    if ($proc.HasExited) { throw "Compressor exited during its startup check ($($proc.ExitCode))." }
    Write-Host "Compressor startup check passed."
} finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
    $proc.Dispose()
}
$files = @('Compressor.exe')
$lines = @($files | ForEach-Object { "{0}  {1}" -f (Get-FileHash "dist/$_" -Algorithm SHA256).Hash.ToLowerInvariant(), $_ })
[IO.File]::WriteAllLines((Join-Path $root 'dist/SHA256SUMS.txt'), [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
$files += 'SHA256SUMS.txt'
$headers = @{ 'JOB-TOKEN' = $env:CI_JOB_TOKEN }
$base = "$env:CI_API_V4_URL/projects/$env:CI_PROJECT_ID"
$releaseUrl = "$base/releases/$tag"
function Read-Release {
    try { return Invoke-RestMethod -Uri $releaseUrl -Headers $headers }
    catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { return $null }
        throw
    }
}
$release = Read-Release
$links = @()
foreach ($name in $files) {
    $path = Join-Path $root "dist/$name"
    $url = "$base/packages/generic/windows-compressor/$version/$name"
    $check = Join-Path $root ".tools/check-$name"
    $found = $true
    try { Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -OutFile $check }
    catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { $found = $false }
        else { throw }
    }
    if (-not $found) {
        Invoke-RestMethod -Method Put -Uri $url -Headers $headers -ContentType 'application/octet-stream' -InFile $path | Out-Null
        Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -OutFile $check
    }
    if ((Get-FileHash $path -Algorithm SHA256).Hash -ne (Get-FileHash $check -Algorithm SHA256).Hash) { throw "Published checksum mismatch for $name. Use a new version if replacing an existing binary." }
    $links += @{ name = $name; url = $url; direct_asset_path = "/$name"; link_type = 'package' }
    Write-Host "Uploaded and verified $name"
}
if ($null -eq $release) {
    $body = @{ name = "WindowsCompressor $tag"; tag_name = $tag; ref = $env:CI_COMMIT_SHA; description = "Self-contained Windows x64 executable. Download and run Compressor.exe; no separate .NET installation is required.`n`nThis release moves automatic updates to GitLab and includes SHA-256 checksums."; assets = @{ links = $links } } | ConvertTo-Json -Depth 8
    Invoke-RestMethod -Method Post -Uri "$base/releases" -Headers $headers -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
} else {
    foreach ($link in $links) {
        $old = @($release.assets.links | Where-Object { $_.name -eq $link.name })
        $body = $link | ConvertTo-Json
        if ($old.Count -eq 0) {
            Invoke-RestMethod -Method Post -Uri "$releaseUrl/assets/links" -Headers $headers -ContentType 'application/json' -Body $body | Out-Null
        } elseif ($old[0].url -ne $link.url -or -not $old[0].direct_asset_url) {
            Invoke-RestMethod -Method Put -Uri "$releaseUrl/assets/links/$($old[0].id)" -Headers $headers -ContentType 'application/json' -Body $body | Out-Null
        }
    }
}
$release = Read-Release
foreach ($name in $files) {
    $link = @($release.assets.links | Where-Object { $_.name -eq $name })
    if ($link.Count -ne 1 -or -not $link[0].direct_asset_url) { throw "The release is missing $name." }
}
Write-Host "Published $env:CI_PROJECT_URL/-/releases/$tag"
