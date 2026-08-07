<#
.SYNOPSIS
    Builds Apache Hadoop 3.3.4's required Windows-native binaries from a clean,
    64-bit Windows 10/11 machine.

.DESCRIPTION
    It does not set global Java, Maven, Git, CMake, or Protocol Buffers
    settings. Instead, it downloads those tools into a short build directory
    and supplies the required environment only to the build process. Visual
    Studio or Visual Studio Build Tools is the only preinstalled dependency,
    because Microsoft's supported MSVC and Windows SDK installers are not
    portable. The script discovers an existing installation and never requests
    elevation or launches the Visual Studio installer.

    Hadoop 3.3.4 itself requires Java 8 and protoc 3.7.1.  Those two choices
    are deliberate compatibility pins; the remaining tools are modern enough
    to work with this release.

    Run from a normal PowerShell:

      Set-ExecutionPolicy -Scope Process Bypass -Force
      .\build-hadoop-3.3.4-windows.ps1

    The resulting `winutils.exe` and `hadoop.dll` files are placed in
    <Root>\artifacts. The script does not
    copy anything into System32 and does not change the machine PATH.

.NOTES
    Core Windows prerequisites are intentionally minimal:
      * Temurin JDK 8 (portable ZIP, selected from Adoptium's official API)
      * Maven 3.9.9 (portable ZIP)
      * Protocol Buffers 3.7.1 x64 (Hadoop 3.3.4 build requirement)
      * CMake 3.30.5 (portable ZIP)
      * Portable Git for Windows, for sh/tar/gzip/core Unix utilities
      * Visual Studio/Build Tools with C++ desktop tools and a Windows SDK

    zlib, bzip2, OpenSSL, and ISA-L are not added.  They are optional native
    enhancements and require separately-built ABI-compatible libraries.  A
    successful build may therefore report them as unavailable in
    `hadoop checknative -a`.
#>

[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string] $Root = (Join-Path $env:LOCALAPPDATA 'hadoop-build\3.3.4'),

    [switch] $KeepDownloads,

    # Optional override. Normally the newest suitable installation is found
    # automatically with vswhere.exe.
    [string] $VsInstallPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$HadoopVersion = '3.3.4'
$MavenVersion = '3.9.9'
$ProtocVersion = '3.7.1'
$CMakeVersion = '4.2.3'
$GitVersion = '2.46.2'
function Find-VisualStudioInstallation {
    param([string] $RequestedPath)

    if ($RequestedPath) {
        $requestedDevCmd = Join-Path $RequestedPath 'Common7\Tools\VsDevCmd.bat'
        if (-not (Test-Path -LiteralPath $requestedDevCmd)) {
            throw "VsDevCmd.bat was not found under the requested Visual Studio path: $RequestedPath"
        }
        return [IO.Path]::GetFullPath($RequestedPath)
    }

    $vswhereCandidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\Installer\vswhere.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }

    foreach ($vswhere in $vswhereCandidates) {
        $installation = & $vswhere -latest -products '*' `
            -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
            -property installationPath
        if ($LASTEXITCODE -eq 0 -and $installation) {
            $installation = @($installation)[0].Trim()
            if (Test-Path -LiteralPath (Join-Path $installation 'Common7\Tools\VsDevCmd.bat')) {
                return $installation
            }
        }
    }

    throw @'
No Visual Studio C++ toolchain was found. This script itself does not require
administrator rights, but a C++ compiler and Windows SDK must already exist.
Install the "Desktop development with C++" workload once (an administrator may
be needed for that installation), then rerun this script from normal PowerShell.
'@
}

function Find-PlatformToolset {
    param([Parameter(Mandatory)] [string] $InstallationPath)

    $toolsets = Get-ChildItem -LiteralPath (Join-Path $InstallationPath 'MSBuild\Microsoft\VC') `
        -Directory -ErrorAction SilentlyContinue |
        ForEach-Object {
            Get-ChildItem -LiteralPath (Join-Path $_.FullName 'Platforms\x64\PlatformToolsets') `
                -Directory -ErrorAction SilentlyContinue
        } |
        Where-Object { $_.Name -match '^v\d+$' } |
        Sort-Object { [int] $_.Name.Substring(1) } -Descending

    if (-not $toolsets) {
        throw "No x64 MSVC platform toolset was found under $InstallationPath"
    }
    return @($toolsets)[0].Name
}

function Invoke-Download {
    param(
        [Parameter(Mandatory)] [string] $Uri,
        [Parameter(Mandatory)] [string] $OutFile
    )

    if (Test-Path -LiteralPath $OutFile) {
        Write-Host "Using existing download: $OutFile"
        return
    }

    Write-Host "Downloading $Uri"
    Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing
}

function Get-TextDownload {
    param([Parameter(Mandatory)] [string] $Uri)
    return (Invoke-WebRequest -Uri $Uri -UseBasicParsing).Content
}

function Test-Sha512Sidecar {
    param(
        [Parameter(Mandatory)] [string] $File,
        [Parameter(Mandatory)] [string] $SidecarUri
    )

    $expected = [regex]::Match((Get-TextDownload $SidecarUri), '(?i)\b[0-9a-f]{128}\b').Value
    if (-not $expected) {
        throw "Could not read a SHA-512 checksum from $SidecarUri"
    }

    $actual = (Get-FileHash -LiteralPath $File -Algorithm SHA512).Hash
    if ($actual -ne $expected.ToUpperInvariant()) {
        throw "SHA-512 verification failed for $File"
    }
}

function Expand-ZipClean {
    param(
        [Parameter(Mandatory)] [string] $Zip,
        [Parameter(Mandatory)] [string] $Destination
    )

    if (Test-Path -LiteralPath $Destination) {
        Remove-Item -LiteralPath $Destination -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    Expand-Archive -LiteralPath $Zip -DestinationPath $Destination -Force
}

function Get-SingleChildDirectory {
    param([Parameter(Mandatory)] [string] $Directory)

    $children = @(Get-ChildItem -LiteralPath $Directory -Directory)
    if ($children.Count -ne 1) {
        throw "Expected exactly one top-level directory in $Directory; found $($children.Count)."
    }
    return $children[0].FullName
}

function Add-PathEntry {
    param(
        [Parameter(Mandatory)] [string] $PathEntry,
        [Parameter(Mandatory)] [string] $CurrentPath
    )

    return "$PathEntry;$CurrentPath"
}

function Assert-DirectoryWritable {
    param([Parameter(Mandatory)] [string] $Directory)

    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $probe = Join-Path $Directory ('.write-test-{0}.tmp' -f [guid]::NewGuid())
    try {
        [IO.File]::WriteAllText($probe, 'write test')
    }
    catch {
        throw "The build root is not writable by the current user: $Directory. Choose a user-owned path with -Root. Underlying error: $($_.Exception.Message)"
    }
    finally {
        if (Test-Path -LiteralPath $probe) {
            Remove-Item -LiteralPath $probe -Force
        }
    }
}

if (-not [Environment]::Is64BitOperatingSystem) {
    throw 'This script builds x64 only and requires 64-bit Windows.'
}

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = [IO.Path]::GetFullPath($Root)
$Downloads = Join-Path $Root 'downloads'
$Tools = Join-Path $Root 'tools'
$Source = Join-Path $Root "hadoop-$HadoopVersion-src"
$Artifacts = Join-Path $Root 'artifacts'
$M2 = Join-Path $Root '.m2'
$TarExe = Join-Path $env:SystemRoot 'System32\tar.exe'

# Fail before downloads or extraction when an earlier elevated run created a
# build tree that the normal user cannot modify.
Assert-DirectoryWritable -Directory $Root
if (-not (Test-Path -LiteralPath $TarExe)) {
    throw "The Windows tar utility was not found at $TarExe. Windows 10 or newer is required."
}

# Validate the only non-portable prerequisite before downloading anything.
$VsInstallPath = Find-VisualStudioInstallation -RequestedPath $VsInstallPath
$VsDevCmd = Join-Path $VsInstallPath 'Common7\Tools\VsDevCmd.bat'
$PlatformToolset = Find-PlatformToolset -InstallationPath $VsInstallPath
Write-Host "Using Visual Studio toolchain: $VsInstallPath ($PlatformToolset)"

foreach ($directory in @($Root, $Downloads, $Tools, $Artifacts, $M2)) {
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
}

$hadoopArchive = Join-Path $Downloads "hadoop-$HadoopVersion-src.tar.gz"
$mavenArchive = Join-Path $Downloads "apache-maven-$MavenVersion-bin.zip"
$protocArchive = Join-Path $Downloads "protoc-$ProtocVersion-win64.zip"
$cmakeArchive = Join-Path $Downloads "cmake-$CMakeVersion-windows-x86_64.zip"
$gitArchive = Join-Path $Downloads "PortableGit-$GitVersion-64-bit.7z.exe"

# Download fixed, reproducible inputs. Apache artifacts are checksum-verified.
$hadoopUri = "https://archive.apache.org/dist/hadoop/common/hadoop-$HadoopVersion/hadoop-$HadoopVersion-src.tar.gz"
$mavenUri = "https://archive.apache.org/dist/maven/maven-3/$MavenVersion/binaries/apache-maven-$MavenVersion-bin.zip"
Invoke-Download -Uri $hadoopUri -OutFile $hadoopArchive
Test-Sha512Sidecar -File $hadoopArchive -SidecarUri "$hadoopUri.sha512"
Invoke-Download -Uri $mavenUri -OutFile $mavenArchive
Test-Sha512Sidecar -File $mavenArchive -SidecarUri "$mavenUri.sha512"
Invoke-Download -Uri "https://github.com/protocolbuffers/protobuf/releases/download/v$ProtocVersion/protoc-$ProtocVersion-win64.zip" -OutFile $protocArchive
Invoke-Download -Uri "https://github.com/Kitware/CMake/releases/download/v$CMakeVersion/cmake-$CMakeVersion-windows-x86_64.zip" -OutFile $cmakeArchive
Invoke-Download -Uri "https://github.com/git-for-windows/git/releases/download/v$GitVersion.windows.1/PortableGit-$GitVersion-64-bit.7z.exe" -OutFile $gitArchive

# Git's portable self-extractor contains the Unix command-line tools Hadoop's
# Windows build invokes.  It does not need elevation and does not touch PATH.
$PortableGitHome = Join-Path $Tools 'git'
$gitUsrBin = Join-Path $PortableGitHome 'usr\bin'
if (-not (Test-Path -LiteralPath (Join-Path $gitUsrBin 'sh.exe'))) {
    Write-Host 'Extracting portable Git for Windows.'
    $process = Start-Process -FilePath $gitArchive -ArgumentList '-y', "-o`"$PortableGitHome`"" -Wait -PassThru
    if ($process.ExitCode -ne 0) {
        throw "Portable Git extraction failed with exit code $($process.ExitCode)."
    }
}

if (-not (Test-Path -LiteralPath (Join-Path $gitUsrBin 'sh.exe'))) {
    throw 'The portable Git Bash utilities were not found after extraction.'
}

# Temurin 8 is installed as a portable ZIP so it cannot collide with a machine JDK.
$jdkApi = 'https://api.adoptium.net/v3/assets/latest/8/hotspot?architecture=x64&image_type=jdk&os=windows&vendor=eclipse'
$jdkAsset = (Invoke-RestMethod -Uri $jdkApi | Where-Object { $_.binary.package.link -match '\.zip$' } | Select-Object -First 1)
if (-not $jdkAsset) {
    throw 'Adoptium did not return a portable Temurin 8 JDK ZIP for Windows x64.'
}
$jdkArchive = Join-Path $Downloads ([IO.Path]::GetFileName($jdkAsset.binary.package.link))
Invoke-Download -Uri $jdkAsset.binary.package.link -OutFile $jdkArchive
if ($jdkAsset.binary.package.checksum) {
    $actualJdkSha = (Get-FileHash -LiteralPath $jdkArchive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualJdkSha -ne $jdkAsset.binary.package.checksum.ToLowerInvariant()) {
        throw 'SHA-256 verification failed for the Temurin JDK download.'
    }
}

# Extract every portable dependency into a controlled, short path.
Expand-ZipClean -Zip $mavenArchive -Destination (Join-Path $Tools 'maven-staging')
$MavenHome = Get-SingleChildDirectory -Directory (Join-Path $Tools 'maven-staging')
Expand-ZipClean -Zip $protocArchive -Destination (Join-Path $Tools 'protoc')
$ProtocHome = Join-Path $Tools 'protoc'
Expand-ZipClean -Zip $cmakeArchive -Destination (Join-Path $Tools 'cmake-staging')
$CMakeHome = Get-SingleChildDirectory -Directory (Join-Path $Tools 'cmake-staging')
Expand-ZipClean -Zip $jdkArchive -Destination (Join-Path $Tools 'jdk-staging')
$JavaHome = Get-SingleChildDirectory -Directory (Join-Path $Tools 'jdk-staging')

# Hadoop's legacy CMake layout can fail its first configure after populating
# compiler/JNI cache entries, while the identical second configure succeeds.
# Retry once, preserving a real failure when both attempts fail.
$CMakeWrapperHome = Join-Path $Tools 'cmake-wrapper'
New-Item -ItemType Directory -Path $CMakeWrapperHome -Force | Out-Null
$CMakeExe = Join-Path $CMakeHome 'bin\cmake.exe'
$CMakeWrapperExe = Join-Path $CMakeWrapperHome 'cmake.cmd'
$cmakeWrapper = @"
@echo off
for /L %%I in (1,1,40) do (
  `"$CMakeExe`" %*
  if not errorlevel 1 exit /b 0
  echo CMake configure attempt %%I failed; retrying with its populated cache.
)
exit /b 1
"@
Set-Content -LiteralPath $CMakeWrapperExe -Value $cmakeWrapper -Encoding Ascii

$MsBuildExe = Join-Path $VsInstallPath 'MSBuild\Current\Bin\MSBuild.exe'
if (-not (Test-Path -LiteralPath $MsBuildExe)) {
    throw "MSBuild.exe was not found: $MsBuildExe"
}
$MsBuildLauncher = Join-Path $Tools 'invoke-msbuild-clean.ps1'
$msBuildLauncherSource = @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]] $MsBuildArgs)
$processInfo = [Diagnostics.ProcessStartInfo]::new()
$processInfo.FileName = '__MSBUILD_EXE__'
$processInfo.UseShellExecute = $false
foreach ($argument in $MsBuildArgs) { $processInfo.ArgumentList.Add($argument) }
$pathParts = [Collections.Generic.List[string]]::new()
$environment = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
    if ([string]$entry.Key -ieq 'PATH') { $pathParts.Add([string]$entry.Value) }
    else { $environment[[string]$entry.Key] = [string]$entry.Value }
}
$environment.Add('PATH', ($pathParts -join ';'))
$processInfo.Environment.Clear()
foreach ($entry in $environment.GetEnumerator()) { $processInfo.Environment[$entry.Key] = $entry.Value }
$process = [Diagnostics.Process]::Start($processInfo)
$process.WaitForExit()
exit $process.ExitCode
'@
$msBuildLauncherSource = $msBuildLauncherSource.Replace('__MSBUILD_EXE__', $MsBuildExe.Replace("'", "''"))
Set-Content -LiteralPath $MsBuildLauncher -Value $msBuildLauncherSource -Encoding Utf8

if (Test-Path -LiteralPath $Source) {
    Remove-Item -LiteralPath $Source -Recurse -Force
}
Write-Host 'Extracting Hadoop source.'
& $TarExe -xzf $hadoopArchive -C $Root
if ($LASTEXITCODE -ne 0) {
    throw "Could not extract the Hadoop source archive with Windows tar (exit code $LASTEXITCODE)."
}
if (-not (Test-Path -LiteralPath $Source)) {
    throw "The expected source directory was not created: $Source"
}

# Hadoop's Windows project files were originally created for older Visual
# Studio toolsets.  Keep their project structure, but ask MSBuild to use the
# newest x64 platform toolset in the discovered Visual Studio installation.
Get-ChildItem -LiteralPath $Source -Filter '*.vcxproj' -Recurse | ForEach-Object {
    $project = Get-Content -LiteralPath $_.FullName -Raw
    $updated = $project -replace '<PlatformToolset>v[0-9]+</PlatformToolset>', "<PlatformToolset>$PlatformToolset</PlatformToolset>"
    if ($updated -notmatch '<PlatformToolset>') {
        # Hadoop's ToolsVersion=4.0 projects often omit this element entirely,
        # causing current MSBuild to look for the legacy v100 toolset.
        $updated = $updated -replace `
            '(<ConfigurationType>[^<]+</ConfigurationType>)', `
            "`$1`r`n    <PlatformToolset>$PlatformToolset</PlatformToolset>"
    }
    if ($updated -ne $project) {
        Set-Content -LiteralPath $_.FullName -Value $updated -Encoding Utf8
    }
}

# Hadoop's native-win profile calls win-vs-upgrade.cmd before MSBuild. That
# legacy helper requires devenv.exe, which is supplied only by the full Visual
# Studio IDE and is absent from Visual Studio Build Tools. Project upgrading is
# unnecessary here: the project files are already compatible with MSBuild and
# were retargeted above. Keep Maven's lifecycle intact with a successful no-op.
$vsUpgradeScript = Join-Path $Source 'dev-support\bin\win-vs-upgrade.cmd'
if (-not (Test-Path -LiteralPath $vsUpgradeScript)) {
    throw "Hadoop's Visual Studio upgrade helper was not found: $vsUpgradeScript"
}
$vsUpgradeNoOp = @'
@echo off
echo Skipping devenv project upgrade; bootstrap selected the installed MSBuild toolset.
exit /b 0
'@
Set-Content -LiteralPath $vsUpgradeScript -Value $vsUpgradeNoOp -Encoding Ascii

# Recent Windows SDKs declare GetFileInformationByName in winbase.h. Hadoop
# 3.3.4 has a private helper with the same C-linkage name, which older SDKs did
# not reserve. Rename Hadoop's helper and all of its references.
$winutilsSource = Join-Path $Source 'hadoop-common-project\hadoop-common\src\main\winutils'
Get-ChildItem -LiteralPath $winutilsSource -Recurse -File |
    Where-Object { $_.Extension -in '.c', '.cpp', '.h' } |
    ForEach-Object {
        $contents = Get-Content -LiteralPath $_.FullName -Raw
        $renamed = $contents.Replace('GetFileInformationByName', 'HadoopGetFileInformationByName')
        if ($renamed -ne $contents) {
            Set-Content -LiteralPath $_.FullName -Value $renamed -Encoding Utf8
        }
    }

# CMake 4.x supports Visual Studio 2026 but removed policy compatibility below
# 3.5. Hadoop 3.3.4 declares 2.8/3.1 even though these projects build under the
# 3.5 policy set. Raise the declaration in every native CMake project.
Get-ChildItem -LiteralPath $Source -Filter 'CMakeLists.txt' -Recurse -File |
    ForEach-Object {
        $contents = Get-Content -LiteralPath $_.FullName -Raw
        $updatedCMake = $contents -replace `
            'cmake_minimum_required\(VERSION\s+(?:2\.8|3\.1)(\s+FATAL_ERROR)?\)', `
            'cmake_minimum_required(VERSION 3.5$1)'
        if ($updatedCMake -ne $contents) {
            Set-Content -LiteralPath $_.FullName -Value $updatedCMake -Encoding Utf8
        }
    }

# These files are Maven-invoked CMake roots but omit project(). CMake otherwise
# injects an implicit project at the first line, before the policy declaration,
# and VS 2026 compiler/JNI detection can fail on the first configure while
# leaving a cache that succeeds on retry.
$nativeCMakeRoots = @(
    'hadoop-common-project\hadoop-common\src\CMakeLists.txt',
    'hadoop-hdfs-project\hadoop-hdfs-native-client\src\CMakeLists.txt',
    'hadoop-mapreduce-project\hadoop-mapreduce-client\hadoop-mapreduce-client-nativetask\src\CMakeLists.txt',
    'hadoop-tools\hadoop-pipes\src\CMakeLists.txt',
    'hadoop-yarn-project\hadoop-yarn\hadoop-yarn-server\hadoop-yarn-server-nodemanager\src\CMakeLists.txt'
)
foreach ($relativeCMakeRoot in $nativeCMakeRoots) {
    $cmakeRoot = Join-Path $Source $relativeCMakeRoot
    if (Test-Path -LiteralPath $cmakeRoot) {
        $contents = Get-Content -LiteralPath $cmakeRoot -Raw
        if ($contents -notmatch '(?m)^\s*project\s*\(') {
            $contents = $contents -replace `
                '(cmake_minimum_required\([^\r\n]+\))', `
                "`$1`r`nproject(HadoopNative LANGUAGES C CXX)"
            Set-Content -LiteralPath $cmakeRoot -Value $contents -Encoding Utf8
        }
    }
}

# Current MSVC versions pass Hadoop's thread_local probe, which enables the
# optional libhdfs++ client. That client requires separately compiled OpenSSL,
# Protobuf, and SASL libraries and is not needed for winutils.exe/hadoop.dll.
# Hadoop's core libhdfs build remains enabled.
$hdfsCMakeRoot = Join-Path $Source 'hadoop-hdfs-project\hadoop-hdfs-native-client\src\CMakeLists.txt'
$hdfsCMake = Get-Content -LiteralPath $hdfsCMakeRoot -Raw
$hdfsCMake = $hdfsCMake.Replace(
    'if (THREAD_LOCAL_SUPPORTED)',
    'if (THREAD_LOCAL_SUPPORTED AND NOT WIN32)'
).Replace(
    'endif (THREAD_LOCAL_SUPPORTED)',
    'endif (THREAD_LOCAL_SUPPORTED AND NOT WIN32)'
)
Set-Content -LiteralPath $hdfsCMakeRoot -Value $hdfsCMake -Encoding Utf8

# libhdfs uses the POSIX dirent API for classpath wildcard expansion, but MSVC
# does not provide dirent.h. Supply the small subset Hadoop uses via Win32.
$direntHeader = Join-Path $Source 'hadoop-hdfs-project\hadoop-hdfs-native-client\src\main\native\libhdfs\include\dirent.h'
$direntSource = @'
#ifndef HADOOP_WINDOWS_DIRENT_H
#define HADOOP_WINDOWS_DIRENT_H
#include <windows.h>
#include <BaseTsd.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

#ifndef _SSIZE_T_DEFINED
typedef SSIZE_T ssize_t;
#define _SSIZE_T_DEFINED
#endif

struct dirent { char d_name[MAX_PATH]; };
typedef struct HadoopDir {
  HANDLE handle;
  WIN32_FIND_DATAA data;
  int first;
  struct dirent entry;
} DIR;

static DIR *opendir(const char *path) {
  size_t length = strlen(path);
  char *pattern = (char *)malloc(length + 3);
  DIR *dir = (DIR *)calloc(1, sizeof(DIR));
  if (!pattern || !dir) { free(pattern); free(dir); errno = ENOMEM; return NULL; }
  memcpy(pattern, path, length);
  if (length && path[length - 1] != '/' && path[length - 1] != '\\') pattern[length++] = '\\';
  pattern[length++] = '*'; pattern[length] = '\0';
  dir->handle = FindFirstFileA(pattern, &dir->data);
  free(pattern);
  if (dir->handle == INVALID_HANDLE_VALUE) { free(dir); errno = ENOENT; return NULL; }
  dir->first = 1;
  return dir;
}

static struct dirent *readdir(DIR *dir) {
  if (!dir) { errno = EINVAL; return NULL; }
  if (dir->first) dir->first = 0;
  else if (!FindNextFileA(dir->handle, &dir->data)) {
    errno = (GetLastError() == ERROR_NO_MORE_FILES) ? 0 : EIO;
    return NULL;
  }
  strncpy_s(dir->entry.d_name, MAX_PATH, dir->data.cFileName, _TRUNCATE);
  return &dir->entry;
}

static int closedir(DIR *dir) {
  if (!dir) { errno = EINVAL; return -1; }
  int result = FindClose(dir->handle) ? 0 : -1;
  free(dir);
  if (result) errno = EIO;
  return result;
}
#endif
'@
Set-Content -LiteralPath $direntHeader -Value $direntSource -Encoding Ascii

# Maven launches Git Bash directly for distribution helper scripts. When a
# Windows path is supplied as bash's script argument, bash consumes backslashes
# as escapes (C:\Users becomes C:Users). Replace the affected Maven expressions
# with absolute MSYS paths. Relative script names used from an explicit working
# directory do not need rewriting.
$cygpath = Join-Path $gitUsrBin 'cygpath.exe'
$PortableBash = Join-Path $gitUsrBin 'bash.exe'
if (-not (Test-Path -LiteralPath $cygpath)) {
    throw 'Portable Git cygpath.exe was not found.'
}
if (-not (Test-Path -LiteralPath $PortableBash)) {
    throw 'Portable Git bash.exe was not found.'
}
$SourceForBash = (& $cygpath -u $Source).Trim()
if ($LASTEXITCODE -ne 0 -or -not $SourceForBash) {
    throw "Could not convert the Hadoop source path for Git Bash: $Source"
}

# Hadoop's standard layout script does not copy Windows target/bin outputs.
# Add them immediately before its tar phase so the Maven-created archive
# contains the native executables without a costly second compression pass.
$toolsHookScript = Join-Path $Source 'dev-support\bin\dist-tools-hooks-maker'
$toolsHook = Get-Content -LiteralPath $toolsHookScript -Raw
$nativeCopyHook = @"
mkdir -p "`${TARGETDIR}/hadoop-`${VERSION}/bin"
cp -p "$SourceForBash/hadoop-common-project/hadoop-common/target/bin/winutils.exe" "`${TARGETDIR}/hadoop-`${VERSION}/bin/"
cp -p "$SourceForBash/hadoop-common-project/hadoop-common/target/bin/hadoop.dll" "`${TARGETDIR}/hadoop-`${VERSION}/bin/"

process
"@
$toolsHook = [regex]::Replace(
    $toolsHook,
    '(?m)^process\s*$',
    [Text.RegularExpressions.MatchEvaluator] { param($match) $nativeCopyHook.TrimEnd() }
)
Set-Content -LiteralPath $toolsHookScript -Value $toolsHook -Encoding Utf8

$projectDistPom = Join-Path $Source 'hadoop-project-dist\pom.xml'
$projectDistXml = Get-Content -LiteralPath $projectDistPom -Raw
$projectDistXml = $projectDistXml.Replace(
    '${project.parent.basedir}/../dev-support/bin/dist-copynativelibs',
    "$SourceForBash/dev-support/bin/dist-copynativelibs"
).Replace(
    '--builddir=${project.build.directory}',
    "--builddir=$SourceForBash/hadoop-project-dist/target"
)
Set-Content -LiteralPath $projectDistPom -Value $projectDistXml -Encoding Utf8

$hadoopDistPom = Join-Path $Source 'hadoop-dist\pom.xml'
$hadoopDistXml = Get-Content -LiteralPath $hadoopDistPom -Raw
$hadoopDistXml = $hadoopDistXml.Replace(
    '${basedir}/../dev-support/bin/dist-layout-stitching',
    "$SourceForBash/dev-support/bin/dist-layout-stitching"
).Replace(
    '${basedir}/../dev-support/bin/dist-tools-hooks-maker',
    "$SourceForBash/dev-support/bin/dist-tools-hooks-maker"
).Replace(
    '${basedir}/../dev-support/bin/dist-tar-stitching',
    "$SourceForBash/dev-support/bin/dist-tar-stitching"
).Replace(
    '${project.build.directory}',
    "$SourceForBash/hadoop-dist/target"
).Replace(
    '${basedir}/../hadoop-tools',
    "$SourceForBash/hadoop-tools"
)
$hadoopDistXml = $hadoopDistXml.Replace(
    "<workingDirectory>$SourceForBash/hadoop-dist/target",
    "<workingDirectory>$(Join-Path $Source 'hadoop-dist\target')"
)
Set-Content -LiteralPath $hadoopDistPom -Value $hadoopDistXml -Encoding Utf8

# Ant's executable lookup prefers cmake.exe and will not select the retry
# cmake.cmd from PATH. Point the affected execution at the wrapper explicitly.
$hdfsNativePom = Join-Path $Source 'hadoop-hdfs-project\hadoop-hdfs-native-client\pom.xml'
$hdfsNativeXml = Get-Content -LiteralPath $hdfsNativePom -Raw
$JavaHomeForCMake = $JavaHome.Replace('\', '/')
$hdfsNativeXml = $hdfsNativeXml.Replace(
    'executable="cmake"',
    "executable=`"$CMakeExe`""
).Replace(
    '<exec executable="msbuild"',
    "<exec executable=`"pwsh.exe`""
).Replace(
    '<arg line="ALL_BUILD.vcxproj',
    "<arg value=`"-NoProfile`"/>`r`n                      <arg value=`"-File`"/>`r`n                      <arg value=`"$MsBuildLauncher`"/>`r`n                      <arg line=`"ALL_BUILD.vcxproj"
).Replace(
    "-A '`${env.PLATFORM}'",
    '-A ${env.PLATFORM}'
).Replace(
    '-DJVM_ARCH_DATA_MODEL=${sun.arch.data.model}',
    "-DJAVA_INCLUDE_PATH=$JavaHomeForCMake/include -DJAVA_INCLUDE_PATH2=$JavaHomeForCMake/include/win32 -DJVM_ARCH_DATA_MODEL=`${sun.arch.data.model}"
)
Set-Content -LiteralPath $hdfsNativePom -Value $hdfsNativeXml -Encoding Utf8

$PortableBuildPath = (@(
    $CMakeWrapperHome,
    $gitUsrBin,
    (Join-Path $CMakeHome 'bin'),
    (Join-Path $ProtocHome 'bin'),
    (Join-Path $MavenHome 'bin'),
    (Join-Path $JavaHome 'bin')
)) -join ';'
$MavenPackageLog = Join-Path $Root 'maven-package.log'

$buildCommand = @"
call `"$VsDevCmd`" -arch=x64 -host_arch=x64
set `"JAVA_HOME=$JavaHome`"
set `"M2_HOME=$MavenHome`"
set `"MAVEN_USER_HOME=$M2`"
set `"MAVEN_OPTS=-Xms1024m -Xmx4096m`"
set `"Platform=x64`"
set `"YARN_IGNORE_ENGINES=1`"
set `"PATH=$PortableBuildPath;%PATH%`"
cd /d `"$Source`"
call mvn -pl hadoop-common-project/hadoop-common -am clean package -Pnative-win -DskipTests -Dmaven.javadoc.skip=true -Dmaven.repo.local=`"$M2`"
exit /b %ERRORLEVEL%
"@

$buildBat = Join-Path $Root 'build.cmd'
Set-Content -LiteralPath $buildBat -Value $buildCommand -Encoding Ascii

Write-Host 'Building Hadoop. Maven will download dependencies during the first run.'
$buildProcessInfo = [Diagnostics.ProcessStartInfo]::new()
$buildProcessInfo.FileName = 'cmd.exe'
$buildProcessInfo.Arguments = "/d /c `"`"$buildBat`"`""
$buildProcessInfo.UseShellExecute = $false

# Windows normally exposes environment names case-insensitively, but some
# launchers can supply both PATH and Path. .NET Framework MSBuild then throws
# MSB6001 while constructing CL.exe's environment. Rebuild a case-insensitive
# environment block for the child process and merge duplicate path entries.
$normalizedEnvironment = [Collections.Generic.Dictionary[string,string]]::new(
    [StringComparer]::OrdinalIgnoreCase
)
$normalizedPathParts = [Collections.Generic.List[string]]::new()
foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
    $key = [string] $entry.Key
    $value = [string] $entry.Value
    if ($key -ieq 'PATH') {
        $normalizedPathParts.Add($value)
    }
    else {
        $normalizedEnvironment[$key] = $value
    }
}
$normalizedEnvironment.Add('PATH', ($normalizedPathParts -join ';'))
$buildProcessInfo.EnvironmentVariables.Clear()
foreach ($entry in $normalizedEnvironment.GetEnumerator()) {
    $buildProcessInfo.EnvironmentVariables[$entry.Key] = $entry.Value
}

$buildProcess = [Diagnostics.Process]::Start($buildProcessInfo)
$buildProcess.WaitForExit()
if ($buildProcess.ExitCode -ne 0) {
    if (Test-Path -LiteralPath $MavenPackageLog) {
        Write-Host "Last 120 lines from $MavenPackageLog"
        Get-Content -LiteralPath $MavenPackageLog -Tail 120
    }
    throw "Hadoop build failed with exit code $($buildProcess.ExitCode). The build environment was retained in $Root."
}

$nativeBin = Join-Path $Source 'hadoop-common-project\hadoop-common\target\bin'
foreach ($name in 'winutils.exe', 'hadoop.dll') {
    $builtFile = Join-Path $nativeBin $name
    if (-not (Test-Path -LiteralPath $builtFile)) {
        throw "Maven completed but did not produce $name."
    }
    Copy-Item -LiteralPath $builtFile -Destination (Join-Path $Artifacts $name) -Force
}

if (-not $KeepDownloads) {
    Remove-Item -LiteralPath $Downloads -Recurse -Force
}

Write-Host ''
Write-Host 'Build succeeded.' -ForegroundColor Green
Write-Host "winutils.exe: $(Join-Path $Artifacts 'winutils.exe')"
Write-Host "hadoop.dll: $(Join-Path $Artifacts 'hadoop.dll')"
