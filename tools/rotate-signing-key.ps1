# One-time signing key rotation for VideoVault WITHOUT losing data on the phone (Windows).
#
# Creates a NEW signing key and a "lineage" (proof of rotation) signed by the old key from the
# repository. Android 9+ accepts an APK signed with the new key plus this lineage as an update
# over the installed build with the old key - no reinstall, downloaded videos are kept.
#
# Needs: JDK / Android Studio (keytool) and Android SDK build-tools (apksigner).
# Run from the project root:
#   powershell -ExecutionPolicy Bypass -File tools\rotate-signing-key.ps1
# Output: folder signing-out\ (do NOT commit it). See SECURITY.md (in Russian).
#
# NOTE: this file is intentionally ASCII-only: Windows PowerShell 5.1 reads scripts without a
# BOM in the ANSI code page, which breaks any non-ASCII text.
param([string]$OutDir = "", [string]$ApkSigner = "")
$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $OutDir) { $OutDir = Join-Path $root 'signing-out' }
$oldKs = Join-Path $root 'android\keystore\videovault.keystore'
$oldPass = 'videovault123'
$oldAlias = 'videovault'
$newAlias = 'videovault'
if (-not (Test-Path $oldKs)) { throw "Old key not found: $oldKs (it is needed to sign the rotation lineage)" }

# keytool: PATH -> JAVA_HOME -> JDK bundled with Android Studio
$keytool = $null
$cmd = Get-Command keytool -ErrorAction SilentlyContinue
if ($cmd) { $keytool = $cmd.Source }
if (-not $keytool -and $env:JAVA_HOME) {
  $c = Join-Path $env:JAVA_HOME 'bin\keytool.exe'
  if (Test-Path $c) { $keytool = $c }
}
if (-not $keytool) {
  foreach ($p in @("$env:ProgramFiles\Android\Android Studio\jbr\bin\keytool.exe", "$env:ProgramFiles\Android\Android Studio\jre\bin\keytool.exe")) {
    if (Test-Path $p) { $keytool = $p; break }
  }
}
if (-not $keytool) { throw 'keytool not found (install JDK 17 or Android Studio)' }

# apksigner. Several SDK locations are tried in turn: the path Flutter / Android Studio wrote
# to android\local.properties (the most reliable), then ANDROID_HOME / ANDROID_SDK_ROOT
# (they are sometimes stale), then the default Android Studio folder.
$apksigner = $null
if ($ApkSigner) {
  if (-not (Test-Path $ApkSigner)) { throw "The path given in -ApkSigner does not exist: $ApkSigner" }
  $apksigner = $ApkSigner
}
$sdkCandidates = @()
$lp = Join-Path $root 'android\local.properties'
if (Test-Path $lp) {
  $line = Get-Content $lp | Where-Object { $_ -match '^sdk\.dir=' } | Select-Object -First 1
  if ($line) { $sdkCandidates += ($line.Substring(8) -replace '\\\\', '\' -replace '\\:', ':') }
}
$sdkCandidates += $env:ANDROID_HOME
$sdkCandidates += $env:ANDROID_SDK_ROOT
$sdkCandidates += (Join-Path $env:LOCALAPPDATA 'Android\Sdk')
$sdkCandidates = $sdkCandidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
foreach ($sdk in $sdkCandidates) {
  if ($apksigner) { break }
  $bt = Join-Path $sdk 'build-tools'
  if (Test-Path $bt) {
    $ver = Get-ChildItem $bt -Directory | Sort-Object { [version]($_.Name -replace '[^\d\.].*$', '') } | Select-Object -Last 1
    if ($ver) {
      $c = Join-Path $ver.FullName 'apksigner.bat'
      if (Test-Path $c) { $apksigner = $c }
    }
  }
  if (-not $apksigner) {
    # Not in the standard place - search the whole SDK folder
    $found = Get-ChildItem $sdk -Recurse -Filter apksigner.bat -Depth 4 -ErrorAction SilentlyContinue | Select-Object -Last 1
    if ($found) { $apksigner = $found.FullName }
  }
}
if (-not $apksigner) {
  $tried = if ($sdkCandidates) { $sdkCandidates -join '; ' } else { '(no SDK folder found)' }
  throw "apksigner not found. SDK folders tried: $tried. Install 'Android SDK Build-Tools' (Android Studio -> SDK Manager -> SDK Tools), or pass the path: -ApkSigner <path to apksigner.bat>"
}
Write-Host "Using apksigner: $apksigner"

New-Item -ItemType Directory -Force $OutDir | Out-Null
$newKs = Join-Path $OutDir 'release.keystore'
if (Test-Path $newKs) { throw "$newKs already exists - not overwriting. Delete the folder to start over." }

# Random password (PKCS12: store password and key password are the same)
$bytes = New-Object byte[] 24
$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
$rng.GetBytes($bytes)
$pass = [Convert]::ToBase64String($bytes).Replace('+', 'A').Replace('/', 'B').Replace('=', '')

# Native tools print progress to stderr; with 'Stop' Windows PowerShell 5.1 could treat that as an error,
# so errors are checked via $LASTEXITCODE instead.
$ErrorActionPreference = 'Continue'
& $keytool -genkeypair -keystore $newKs -storetype PKCS12 -alias $newAlias -keyalg RSA -keysize 4096 -validity 36500 -storepass $pass -keypass $pass -dname 'CN=VideoVault' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'keytool could not create the key' }

$lineage = Join-Path $OutDir 'lineage.bin'
& $apksigner rotate --out $lineage --old-signer --ks $oldKs --ks-key-alias $oldAlias --ks-pass "pass:$oldPass" --key-pass "pass:$oldPass" --new-signer --ks $newKs --ks-key-alias $newAlias --ks-pass "pass:$pass" --key-pass "pass:$pass"
if ($LASTEXITCODE -ne 0) { throw 'apksigner could not create the rotation lineage' }

$ErrorActionPreference = 'Stop'
function ToB64($f) { [Convert]::ToBase64String([IO.File]::ReadAllBytes($f)) }
Set-Content -NoNewline -Path (Join-Path $OutDir 'VV_KEYSTORE_BASE64.txt') -Value (ToB64 $newKs)
Set-Content -NoNewline -Path (Join-Path $OutDir 'VV_LINEAGE_BASE64.txt') -Value (ToB64 $lineage)

$secrets = @(
  'GitHub secrets (Settings -> Secrets and variables -> Actions -> New repository secret):',
  '',
  'VV_KEYSTORE_BASE64   = (contents of VV_KEYSTORE_BASE64.txt)',
  'VV_LINEAGE_BASE64    = (contents of VV_LINEAGE_BASE64.txt)',
  "VV_KEYSTORE_PASSWORD = $pass",
  "VV_KEY_ALIAS         = $newAlias",
  "VV_KEY_PASSWORD      = $pass"
)
Set-Content -Path (Join-Path $OutDir 'secrets.txt') -Value $secrets

Write-Host ''
Write-Host "Done: $OutDir"
Write-Host ' 1) Add the 5 secrets to GitHub (values are in secrets.txt and the *_BASE64.txt files).'
Write-Host ' 2) KEEP release.keystore and the password somewhere safe (password manager, USB stick).'
Write-Host '    If you lose the key you can no longer update the app in place.'
Write-Host ' 3) After adding the secrets delete the *_BASE64.txt files and secrets.txt. Never publish the folder.'
