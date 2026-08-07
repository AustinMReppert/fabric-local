# Hadoop 3.3.4 Windows native binaries

`build-hadoop-3.3.4-windows.ps1` builds only these Hadoop Common binaries:

- `winutils.exe`
- `hadoop.dll`

It is intentionally a small build driver. It downloads the Hadoop 3.3.4 source
archive automatically when the requested source tree is absent, but it does not
download or install build tools and it does not build a Hadoop distribution.

## Prerequisites

Install these once. Visual Studio installation normally needs administrator
rights; the build itself does not.

- Visual Studio Build Tools with **Desktop development with C++**, MSBuild,
  ATL, and a Windows SDK
- A JDK (JDK 8 is the upstream-tested version; newer JDKs are allowed but may
  encounter Hadoop build incompatibilities)
- Maven (`mvn` on `PATH`)
- CMake (`cmake` on `PATH`)
- Protocol Buffers compiler 3.7.x (`protoc` on `PATH`)
- Git for Windows (`git` on `PATH`)

The default toolset is `v145` for Visual Studio 2026. Pass the installed
toolset explicitly for another release, for example `-PlatformToolset v143`
for Visual Studio 2022. The script checks Java and protoc versions before it
starts Maven.

## Build

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
.\build.ps1 `
  -Output .\artifacts
```

By default, the source is downloaded and extracted next to the script as
`hadoop-3.3.4-src`. To reuse an existing checkout or extract the automatic
download elsewhere, pass `-Source C:\src\hadoop-3.3.4-src`. Use `-SourceUrl`
to point to a trusted internal mirror. Existing files in `-Output` are
overwritten.

JDK 8 is the upstream-tested build JDK. The script allows newer JDKs, including
JDK 21, but displays a warning because those combinations are unverified. To
select a specific JDK instead of the default `java` on `PATH`, use `-JavaHome`:

```powershell
.\build.ps1 -JavaHome 'C:\Program Files\Java\jdk1.8.0_XXX'
```

The script makes only three compatibility edits inside the supplied source
tree: retargets C++ projects to the chosen toolset, bypasses the obsolete
`devenv` upgrade helper, and renames a Hadoop helper that collides with recent
Windows SDKs. Treat the source tree as a build copy; use a clean extraction or
discard those edits with Git after building.

Outputs are written to the chosen `-Output` directory. The Maven build cache
and all other Hadoop artifacts remain in the source tree.
