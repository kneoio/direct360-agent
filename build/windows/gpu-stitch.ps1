# Builds gpu-stitch.exe (the pipeline's gpu-stitch/, NVIDIA NVDEC + CUDA + NVENC) on Windows with Visual Studio's
# compiler, NVIDIA's CUDA redistributables and an FFmpeg shared build. The output folder holds everything it needs;
# the user's computer needs only the NVIDIA driver.
#
#   pwsh build/windows/gpu-stitch.ps1 -Pipeline <direct360-pipeline checkout> -Out <folder>
param([Parameter(Mandatory)][string]$Pipeline, [Parameter(Mandatory)][string]$Out)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$cudaBase = 'https://developer.download.nvidia.com/compute/cuda/redist'
$cudaRelease = '12.9.1'
$ffmpegName = 'ffmpeg-n8.1-latest-win64-lgpl-shared-8.1'
$ffmpegUrl = "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/$ffmpegName.zip"

$work = Join-Path ([IO.Path]::GetTempPath()) "d360-gpu-$PID"
$cuda = Join-Path $work 'cuda'
New-Item -ItemType Directory -Force $cuda, $Out | Out-Null
$manifest = Invoke-RestMethod "$cudaBase/redistrib_$cudaRelease.json"
foreach ($name in 'cuda_nvcc', 'cuda_cudart') {
  $part = $manifest.$name.'windows-x86_64'
  if (-not $part) { throw "no $name for windows-x86_64 in CUDA $cudaRelease" }
  $zip = Join-Path $work "$name.zip"
  Invoke-WebRequest "$cudaBase/$($part.relative_path)" -OutFile $zip
  if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $part.sha256) { throw "${name}: checksum mismatch" }
  Expand-Archive $zip (Join-Path $work $name)
  Copy-Item (Join-Path $work "$name\*\*") $cuda -Recurse -Force
}
$zip = Join-Path $work 'ffmpeg.zip'
Invoke-WebRequest $ffmpegUrl -OutFile $zip
Expand-Archive $zip $work
$ff = Join-Path $work $ffmpegName

$vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -property installationPath
if (-not $vs) { throw 'Visual Studio with the C++ compiler is needed' }
$src = Join-Path $Pipeline 'gpu-stitch'
$exe = Join-Path $Out 'gpu-stitch.exe'
$cmd = Join-Path $work 'build.cmd'
@"
call "$vs\VC\Auxiliary\Build\vcvars64.bat" || exit /b 1
set "CUDA_PATH=$cuda"
"$cuda\bin\nvcc.exe" -O3 --std=c++17 --cudart static -arch=compute_75 -code=compute_75 -Xcompiler /Zc:preprocessor -I"$ff\include" -x cu "$src\main.cu" -o "$exe" -L"$ff\lib" -lavformat -lavcodec -lavutil || exit /b 1
"@ | Set-Content $cmd -Encoding ascii
cmd /c $cmd
if ($LASTEXITCODE -ne 0) { throw "nvcc failed ($LASTEXITCODE)" }

Copy-Item "$ff\bin\*.dll" $Out
Copy-Item "$ff\LICENSE.txt" (Join-Path $Out 'FFMPEG-LICENSE.txt')
"gpu-stitch.exe links the FFmpeg libraries beside it (LGPL, FFMPEG-LICENSE.txt). Build: $ffmpegUrl ; source: https://github.com/FFmpeg/FFmpeg (release/8.1).`r`nThe CUDA runtime is linked in under NVIDIA's CUDA EULA." | Set-Content (Join-Path $Out 'SOURCE.txt')

# Every DLL it needs is there: on a computer with no NVIDIA card it starts and says so.
$env:PATH = "$env:SystemRoot\System32"
$said = & $exe --version 2>&1 | Out-String
Write-Host $said
if ($said -notmatch 'gpu-stitch:') { throw "gpu-stitch.exe did not start (exit $LASTEXITCODE)" }
Remove-Item $work -Recurse -Force
exit 0
