param([string]$InputHash = '')

$ErrorActionPreference = 'Stop'
$ortVersion = (Get-Content -Raw '.github/ort-runtime-version.txt').Trim()
if ($ortVersion -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+$') { throw "Invalid ONNX Runtime version in .github/ort-runtime-version.txt: $ortVersion" }

$refs = git ls-remote 'https://github.com/microsoft/onnxruntime.git' "refs/tags/$ortVersion^{}" "refs/tags/$ortVersion"
if ($LASTEXITCODE -ne 0) { throw "Couldn't resolve ONNX Runtime source tag $ortVersion" }
$refLine = $refs | Where-Object { $_ -match "refs/tags/$([regex]::Escape($ortVersion))\^\{\}$" } | Select-Object -First 1
if (-not $refLine) { $refLine = $refs | Where-Object { $_ -match "refs/tags/$([regex]::Escape($ortVersion))$" } | Select-Object -First 1 }
if (-not $refLine) { throw "ONNX Runtime source tag $ortVersion was not found" }
$sourceCommit = ($refLine -split '\s+')[0]

$programFilesX86 = [Environment]::GetFolderPath('ProgramFilesX86')
$vswhere = Join-Path $programFilesX86 'Microsoft Visual Studio/Installer/vswhere.exe'
$vsPath = (& $vswhere -latest -products '*' -property installationPath).Trim()
$vsVersion = (& $vswhere -latest -products '*' -property installationVersion).Trim()
if (-not $vsPath -or -not $vsVersion) { throw 'Visual Studio 2022 was not found by vswhere' }
$msvcRoot = Join-Path $vsPath 'VC/Tools/MSVC'
$msvcVersion = Get-ChildItem -LiteralPath $msvcRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty Name
$sdkRoot = Join-Path $programFilesX86 'Windows Kits/10/Include'
$sdkVersion = Get-ChildItem -LiteralPath $sdkRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty Name
$cmakeVersion = ((cmake --version | Select-Object -First 1) -replace '^cmake version ', '').Trim()
if (-not $msvcVersion -or -not $sdkVersion -or -not $cmakeVersion) { throw 'Could not identify the MSVC, Windows SDK, and CMake toolchain versions' }

$inputFiles = @(
  '.github/ort-runtime-version.txt',
  '.github/requirements-ort-config.txt',
  '.github/parakeet-model.json',
  '.github/scripts/prepare-windows-ort.sh',
  '.github/scripts/fetch-parakeet-model.mjs',
  '.github/scripts/build-windows-ort.sh',
  '.github/scripts/resolve-windows-ort-runtime.ps1',
  '.github/scripts/smoke-parakeet-windows.ps1',
  '.github/scripts/package-windows-ort-runtime.ps1',
  '.github/workflows/build-ort-runtime.yml'
)
$inputLines = foreach ($file in $inputFiles) {
  if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Runtime input is missing: $file" }
  "$file=$((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant())"
}
$sha = [System.Security.Cryptography.SHA256]::Create()
try {
  $inputBytes = [System.Text.Encoding]::UTF8.GetBytes(($inputLines -join "`n"))
  $runtimeInputHash = [Convert]::ToHexString($sha.ComputeHash($inputBytes)).ToLowerInvariant()
} finally { $sha.Dispose() }
if ($InputHash -and $InputHash -ne $runtimeInputHash) { throw "Runtime input hash mismatch: supplied $InputHash, calculated $runtimeInputHash" }

$toolchainId = "vs$vsVersion-msvc$msvcVersion-sdk$sdkVersion-cmake$cmakeVersion" -replace '[^A-Za-z0-9_.-]', '_'
$runtimeTag = "jarvis-ort-win2022-$ortVersion-$sourceCommit-$runtimeInputHash-$toolchainId-avx1-avx2off-avx512off-shared"
"ORT_EXPECTED_COMMIT=$sourceCommit" >> $env:GITHUB_ENV
"ORT_RUNTIME_TAG=$runtimeTag" >> $env:GITHUB_ENV
"ORT_RUNTIME_INPUT_HASH=$runtimeInputHash" >> $env:GITHUB_ENV
"ORT_TOOLCHAIN_ID=$toolchainId" >> $env:GITHUB_ENV
"ort_version=$ortVersion" >> $env:GITHUB_OUTPUT
"source_commit=$sourceCommit" >> $env:GITHUB_OUTPUT
"input_hash=$runtimeInputHash" >> $env:GITHUB_OUTPUT
"toolchain_id=$toolchainId" >> $env:GITHUB_OUTPUT
"runtime_tag=$runtimeTag" >> $env:GITHUB_OUTPUT
Write-Host "Resolved immutable ONNX Runtime package $runtimeTag"
