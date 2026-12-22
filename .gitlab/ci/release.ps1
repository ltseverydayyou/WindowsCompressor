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
$ref = git rev-parse HEAD
if ($LASTEXITCODE) {throw 'Cannot determine source revision'}
gh release create $tag dist/Compressor.exe dist/SHA256SUMS.txt --repo ltseverydayyou/WindowsCompressor --target $ref --title "Windows Compressor $tag" --notes "Windows x64 standalone executable and SHA-256 checksum."
if ($LASTEXITCODE) {throw 'GitHub release failed'}
