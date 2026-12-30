$ErrorActionPreference = 'Stop'
Write-Host '[windows-ort-package] Validate artifact files and CMake configuration'
$artifactDir = Join-Path $env:RUNNER_TEMP 'jarvis-windows-ort-artifact'
$dll = Join-Path $artifactDir 'onnxruntime.dll'
$lib = Join-Path $artifactDir 'onnxruntime.lib'
$config = Join-Path $artifactDir 'required_operators.config'
$manifestPath = Join-Path $artifactDir 'build-manifest.txt'
$sourceDll = $env:ORT_DLL_WINDOWS
$sourceLib = $env:ORT_LIB_WINDOWS
$cmakeCache = $env:ORT_CMAKE_CACHE_WINDOWS
if (-not $sourceDll -or -not $sourceLib -or -not $cmakeCache) {
  throw 'The Bash build step did not export the ONNX Runtime DLL, import library, and CMake cache paths'
}

foreach ($file in @($dll, $lib, $config, $manifestPath, $sourceDll, $sourceLib, $cmakeCache)) {
  if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Cannot package runtime: required build output is missing: $file" }
}

$sourceDllDirectory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($sourceDll))
$sourceLibDirectory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($sourceLib))
$cacheDirectory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($cmakeCache))
if ($sourceDllDirectory -ine $sourceLibDirectory) { throw 'ONNX Runtime DLL and import library are not from the same output directory' }
if ((Split-Path -Leaf $sourceDllDirectory) -ine 'Release') { throw "ONNX Runtime DLL output is not from a Release directory: $sourceDllDirectory" }
if ([IO.Path]::GetDirectoryName($sourceDllDirectory) -ine $cacheDirectory) {
  throw "CMake cache is not the build root for the Release DLL output: $cmakeCache"
}

$settings = Get-Content -LiteralPath $cmakeCache
function Assert-CMakeFlag([string]$Name, [string]$Value) {
  if (-not ($settings | Where-Object { $_ -match "^$([regex]::Escape($Name))(?::[^=]+)?=$([regex]::Escape($Value))$" })) {
    throw "CMake cache does not confirm $Name=$Value"
  }
}
Assert-CMakeFlag 'onnxruntime_USE_AVX' 'ON'
Assert-CMakeFlag 'onnxruntime_USE_AVX2' 'OFF'
Assert-CMakeFlag 'onnxruntime_USE_AVX512' 'OFF'
Assert-CMakeFlag 'onnxruntime_BUILD_SHARED_LIB' 'ON'
Assert-CMakeFlag 'CMAKE_GENERATOR' 'Visual Studio 17 2022'
if (-not ($settings | Where-Object { $_ -match '^CMAKE_CONFIGURATION_TYPES:STRING=.*(^|;)Release(;|$)' })) {
  throw 'CMake cache does not identify a Release configuration'
}

$bytes = [System.IO.File]::ReadAllBytes($dll)
Write-Host "[windows-ort-package] Validate x64 PE DLL: $dll"
if ($bytes.Length -lt 64 -or $bytes[0] -ne 0x4d -or $bytes[1] -ne 0x5a) { throw 'ONNX Runtime DLL is not a valid PE file' }
$peOffset = [BitConverter]::ToInt32($bytes, 0x3c)
if ($peOffset -lt 0 -or $peOffset + 6 -gt $bytes.Length -or $bytes[$peOffset] -ne 0x50 -or $bytes[$peOffset + 1] -ne 0x45 -or $bytes[$peOffset + 2] -ne 0 -or $bytes[$peOffset + 3] -ne 0) { throw 'ONNX Runtime DLL has an invalid PE header' }
$machine = [BitConverter]::ToUInt16($bytes, $peOffset + 4)
if ($machine -ne 0x8664) { throw ('ONNX Runtime DLL architecture is not x64 (PE machine 0x{0:X4})' -f $machine) }

$manifest = @{}
foreach ($line in Get-Content -LiteralPath $manifestPath) {
  $parts = $line -split '=', 2
  if ($parts.Count -ne 2 -or -not $parts[0]) { throw "Runtime manifest contains an invalid entry: '$line'" }
  if ($manifest.ContainsKey($parts[0])) { throw "Runtime manifest contains a duplicate field: $($parts[0])" }
  $manifest[$parts[0]] = $parts[1]
}
$expectedManifest = @{
  runtime_tag = $env:ORT_RUNTIME_TAG
  onnxruntime_commit = $env:ORT_EXPECTED_COMMIT
  runtime_input_hash = $env:ORT_RUNTIME_INPUT_HASH
  toolchain_id = $env:ORT_TOOLCHAIN_ID
  cmake_generator = 'Visual Studio 17 2022'
  onnxruntime_USE_AVX = 'ON'
  onnxruntime_USE_AVX2 = 'OFF'
  onnxruntime_USE_AVX512 = 'OFF'
  onnxruntime_BUILD_SHARED_LIB = 'ON'
  operator_config_sha256 = $null
  encoder_model_sha256 = $null
  decoder_model_sha256 = $null
  onnxruntime_dll_sha256 = $null
  onnxruntime_lib_sha256 = $null
}
$missingManifestFields = @($expectedManifest.Keys | Where-Object { -not $manifest.ContainsKey($_) -or [string]::IsNullOrWhiteSpace([string]$manifest[$_]) })
if ($missingManifestFields.Count -gt 0) {
  throw "Runtime manifest is missing required field(s): $($missingManifestFields -join ', ')"
}
foreach ($key in $expectedManifest.Keys) {
  $expectedValue = $expectedManifest[$key]
  if ($null -ne $expectedValue -and $manifest[$key] -ne $expectedValue) {
    throw "Runtime manifest mismatch for $key`: expected '$expectedValue', found '$($manifest[$key])'"
  }
}

$actualDllHash = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash.ToLowerInvariant()
$actualLibHash = (Get-FileHash -LiteralPath $lib -Algorithm SHA256).Hash.ToLowerInvariant()
$actualConfigHash = (Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualDllHash -ne $manifest['onnxruntime_dll_sha256']) { throw 'ONNX Runtime DLL SHA-256 does not match its build manifest' }
if ($actualLibHash -ne $manifest['onnxruntime_lib_sha256']) { throw 'ONNX Runtime import library SHA-256 does not match its build manifest' }
if ($actualConfigHash -ne $manifest['operator_config_sha256']) { throw 'Operator config SHA-256 does not match its build manifest' }
foreach ($pair in @{
  encoder_model_sha256 = 'encoder-model.int8.onnx'
  decoder_model_sha256 = 'decoder_joint-model.int8.onnx'
}.GetEnumerator()) {
  $modelPath = Join-Path $env:VOICE_MODEL_DIR_WINDOWS $pair.Value
  if ((Get-FileHash -LiteralPath $modelPath -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest[$pair.Key]) {
    throw "Parakeet model SHA-256 does not match build manifest: $($pair.Value)"
  }
}

$stage = Join-Path $env:RUNNER_TEMP 'jarvis-windows-ort-package'
$zip = Join-Path $env:RUNNER_TEMP 'jarvis-windows-ort-runtime.zip'
Write-Host "[windows-ort-package] Stage validated runtime package at $stage"
Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $stage | Out-Null
Copy-Item -LiteralPath $dll, $lib, $config, $manifestPath -Destination $stage
$licenseDir = Join-Path $stage 'licenses'
New-Item -ItemType Directory -Force $licenseDir | Out-Null
foreach ($license in @('LICENSE', 'ThirdPartyNotices.txt')) {
  $source = Join-Path $env:ORT_SOURCE_WINDOWS $license
  if (Test-Path -LiteralPath $source -PathType Leaf) { Copy-Item -LiteralPath $source -Destination $licenseDir }
}
Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -CompressionLevel Optimal

$repo = $env:GITHUB_REPOSITORY
Write-Host "[windows-ort-package] Publish immutable runtime prerelease $env:ORT_RUNTIME_TAG to $repo"
gh release view $env:ORT_RUNTIME_TAG --repo $repo *> $null
if ($LASTEXITCODE -eq 0) {
  throw "Runtime release $env:ORT_RUNTIME_TAG already exists. It is immutable; refusing to replace or modify it."
}
gh release create $env:ORT_RUNTIME_TAG $zip --repo $repo --prerelease --target $env:GITHUB_SHA --title "Jarvis Windows ONNX Runtime $env:ORT_RUNTIME_TAG" --notes 'Immutable AVX-only ONNX Runtime package built by this repository.'
if ($LASTEXITCODE -ne 0) { throw "Could not publish runtime release $env:ORT_RUNTIME_TAG" }
Write-Host "Published private prerelease $env:ORT_RUNTIME_TAG with x64 DLL and import library (DLL SHA-256 $actualDllHash)"
