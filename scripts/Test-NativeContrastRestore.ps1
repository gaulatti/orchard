param(
    [ValidateSet('baseline', 'metadata-empty-registry', 'registry-reload', 'empty-variants')]
    [string]$Mode = 'metadata-empty-registry',
    [switch]$ReadOnly,
    [string]$Output = 'artifacts/contrast-restore/result.json'
)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:CI -ne 'true' -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Native contrast mutation requires an isolated GitHub-hosted Windows runner.'
}
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class ContrastRestoreProbe {
    public sealed class State {
        public uint Flags { get; }
        public string Scheme { get; }
        public bool Enabled => (Flags & 1u) != 0;
        public State(uint flags, string scheme) { Flags = flags; Scheme = scheme; }
    }
    [StructLayout(LayoutKind.Sequential)] private struct HighContrast {
        public uint Size, Flags; public IntPtr Scheme;
    }
    [DllImport("user32.dll", EntryPoint="SystemParametersInfoW", SetLastError=true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SystemParametersInfo(uint action, uint size, ref HighContrast value, uint flags);
    [DllImport("user32.dll")] private static extern uint GetSysColor(int index);
    // Undocumented user32 export used by userinit at logon to load per-user
    // system parameters (including HIGHCONTRAST) from HKCU.
    [DllImport("user32.dll", EntryPoint="UpdatePerUserSystemParameters", SetLastError=true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UpdatePerUserSystemParametersNative(uint flags, [MarshalAs(UnmanagedType.Bool)] bool userLoggedOn);
    public static int ReloadPerUser() {
        if (!UpdatePerUserSystemParametersNative(1u, true)) return Marshal.GetLastWin32Error();
        return 0;
    }
    public static State Read() {
        var value = new HighContrast { Size=(uint)Marshal.SizeOf<HighContrast>() };
        if (!SystemParametersInfo(0x42,value.Size,ref value,0)) throw new Win32Exception(Marshal.GetLastWin32Error());
        // Preserve the catalog's tested immediate-copy getter and ownership.
        return new State(value.Flags,value.Scheme==IntPtr.Zero?null:Marshal.PtrToStringUni(value.Scheme));
    }
    public static void Write(State state) {
        var pointer=state.Scheme==null?IntPtr.Zero:Marshal.StringToHGlobalUni(state.Scheme);
        try {
            var value=new HighContrast { Size=(uint)Marshal.SizeOf<HighContrast>(), Flags=state.Flags, Scheme=pointer };
            if (!SystemParametersInfo(0x43,value.Size,ref value,2)) throw new Win32Exception(Marshal.GetLastWin32Error());
        } finally { if (pointer!=IntPtr.Zero) Marshal.FreeHGlobal(pointer); }
    }
    public static bool WriteRaw(uint flags, string scheme, uint winIni, out int error) {
        var pointer=scheme==null?IntPtr.Zero:Marshal.StringToHGlobalUni(scheme);
        try {
            var value=new HighContrast { Size=(uint)Marshal.SizeOf<HighContrast>(), Flags=flags, Scheme=pointer };
            var ok=SystemParametersInfo(0x43,value.Size,ref value,winIni);
            error=ok?0:Marshal.GetLastWin32Error();
            return ok;
        } finally { if (pointer!=IntPtr.Zero) Marshal.FreeHGlobal(pointer); }
    }
    public static bool Equal(State first,State second) => first.Flags==second.Flags && String.Equals(first.Scheme,second.Scheme,StringComparison.Ordinal);
    public static uint[] Palette() {
        var values=new uint[31];
        for(var index=0;index<values.Length;index++) values[index]=GetSysColor(index);
        return values;
    }
}
'@
$registryPath = 'Control Panel\Accessibility\HighContrast'
$registryNames = @('Flags', 'High Contrast Scheme')
function Read-ContrastRegistry {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($registryPath, $false)
    $values = [ordered]@{}
    try {
        foreach ($name in $registryNames) {
            $present = $null -ne $key -and @($key.GetValueNames()) -contains $name
            $values[$name] = [ordered]@{
                present = $present
                kind = if ($present) { $key.GetValueKind($name).ToString() } else { $null }
                value = if ($present) { $key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } else { $null }
            }
        }
        return [ordered]@{ keyPresent = $null -ne $key; values = $values }
    } finally { if ($null -ne $key) { $key.Dispose() } }
}
function Read-Snapshot {
    return [ordered]@{ native = [ContrastRestoreProbe]::Read(); palette = [ContrastRestoreProbe]::Palette(); registry = Read-ContrastRegistry }
}
if ($ReadOnly) {
    Read-Snapshot | ConvertTo-Json -Depth 12 -Compress
    return
}
function Read-FreshProcess {
    $raw = & (Join-Path $PSHOME 'pwsh.exe') -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -ReadOnly 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Fresh native read failed: $raw" }
    return ([string]::Join([Environment]::NewLine, [string[]]$raw) | ConvertFrom-Json)
}
function Same-Json($First, $Second) {
    return ($First | ConvertTo-Json -Depth 12 -Compress) -ceq ($Second | ConvertTo-Json -Depth 12 -Compress)
}
function Restore-RegistryValue([string]$Name, $Expected) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($registryPath, $true)
    try {
        if ($Expected.present) {
            if ($null -eq $key) { $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($registryPath) }
            $kind = [Enum]::Parse([Microsoft.Win32.RegistryValueKind], [string]$Expected.kind)
            $key.SetValue($Name, $Expected.value, $kind)
        } elseif ($null -ne $key) {
            $key.DeleteValue($Name, $false)
        }
    } finally { if ($null -ne $key) { $key.Dispose() } }
}
function Restore-Metadata($Original) {
    $current = [ContrastRestoreProbe]::Read()
    if ($current.Enabled -or $current.Flags -ne $Original.Flags) {
        throw 'Metadata-only update requires the original disabled mode and flags first.'
    }
    # HCF_OPTION_NOTHEMECHANGE is used only while mode is already unchanged.
    # Keep the original scheme representation: an empty string is not null.
    [ContrastRestoreProbe]::Write([ContrastRestoreProbe+State]::new(($Original.Flags -bor 0x1000u), $Original.Scheme))
}
$original = Read-Snapshot
if ($original.native.Enabled -or ($original.native.Flags -band 2u) -eq 0) {
    throw 'Contrast must be available and initially disabled.'
}
for ($index = 0; $index -lt 32; $index++) {
    if (-not (Same-Json $original (Read-Snapshot))) { throw 'Original native state is not stable.' }
}
$report = [ordered]@{
    diagnosticOnly = $true; componentAcceptance = $false; mode = $Mode
    architecture = [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()
    original = $original; originalFreshProcess = Read-FreshProcess
    passed = $false; cleanupErrors = [Collections.Generic.List[string]]::new()
}
if (-not (Same-Json $original $report.originalFreshProcess)) { throw 'Caller and original fresh-process native snapshots differ.' }
$changed = $false
try {
    $changed = $true
    [ContrastRestoreProbe]::Write([ContrastRestoreProbe+State]::new(($original.native.Flags -bor 1u), $original.native.Scheme))
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $active = Read-Snapshot
        if ($active.native.Enabled -and -not (Same-Json $original.palette $active.palette)) { break }
        Start-Sleep -Milliseconds 50
    } while ($clock.ElapsedMilliseconds -lt 5000)
    $report.active = $active
    if (-not $active.native.Enabled -or (Same-Json $original.palette $active.palette)) { throw 'Actual enabled mode and changed Windows palette were not observed.' }

    [ContrastRestoreProbe]::Write($original.native)
    $clock.Restart()
    do {
        $ordinary = Read-Snapshot
        if (-not $ordinary.native.Enabled -and $ordinary.native.Flags -eq $original.native.Flags -and (Same-Json $original.palette $ordinary.palette)) { break }
        Start-Sleep -Milliseconds 50
    } while ($clock.ElapsedMilliseconds -lt 5000)
    $report.ordinaryRestore = $ordinary
    if ($ordinary.native.Enabled -or $ordinary.native.Flags -ne $original.native.Flags -or -not (Same-Json $original.palette $ordinary.palette)) {
        throw 'Ordinary mode, flags and palette restoration did not settle.'
    }
    if ($Mode -eq 'metadata-empty-registry') {
        Restore-Metadata $original.native
        $report.afterMetadata = Read-Snapshot
        foreach ($name in $registryNames) {
            try { Restore-RegistryValue $name $original.registry.values[$name] }
            catch { $report.cleanupErrors.Add("Registry restore $name`: $($_.Exception)") }
        }
    }
    if ($Mode -eq 'empty-variants') {
        # Each variant re-supplies the original empty scheme while the
        # original disabled flags are already in effect; record whether the
        # native getter returns to the original value after each one.
        $variants = [Collections.Generic.List[object]]::new()
        foreach ($variant in @(
            @{ name = 'no-broadcast'; flags = $original.native.Flags; winIni = 0u },
            @{ name = 'update-ini'; flags = $original.native.Flags; winIni = 1u },
            @{ name = 'update-ini-broadcast'; flags = $original.native.Flags; winIni = 3u },
            @{ name = 'nothemechange-update-ini'; flags = ($original.native.Flags -bor 0x1000u); winIni = 3u })) {
            $err = 0
            $ok = [ContrastRestoreProbe]::WriteRaw([uint32]$variant.flags, $original.native.Scheme, [uint32]$variant.winIni, [ref]$err)
            Start-Sleep -Milliseconds 1500
            $variants.Add([ordered]@{ name = $variant.name; ok = $ok; error = $err; after = Read-Snapshot })
        }
        $report.variants = $variants
        foreach ($name in $registryNames) {
            try { Restore-RegistryValue $name $original.registry.values[$name] }
            catch { $report.cleanupErrors.Add("Registry restore $name`: $($_.Exception)") }
        }
    }
    if ($Mode -eq 'registry-reload') {
        # Restore both typed values first, then ask user32 to reload the
        # per-user parameters from HKCU (the logon path), so the in-session
        # scheme is re-derived from the original persisted value.
        foreach ($name in $registryNames) {
            try { Restore-RegistryValue $name $original.registry.values[$name] }
            catch { $report.cleanupErrors.Add("Registry restore $name`: $($_.Exception)") }
        }
        $report.afterRegistry = Read-Snapshot
        $report.reloadError = [ContrastRestoreProbe]::ReloadPerUser()
        $report.afterReload = Read-Snapshot
    }
    $clock.Restart()
    do {
        $restored = Read-Snapshot
        if (Same-Json $original $restored) { break }
        Start-Sleep -Milliseconds 50
    } while ($clock.ElapsedMilliseconds -lt 5000)
    $report.restored = $restored
    $report.restoredFreshProcess = Read-FreshProcess
    $report.callerExact = Same-Json $original $restored
    $report.freshExact = Same-Json $report.originalFreshProcess $report.restoredFreshProcess
    $report.passed = $report.callerExact -and $report.freshExact -and $report.cleanupErrors.Count -eq 0
    if (-not $report.passed) { throw 'Original caller/fresh native flags, scheme, palette or typed registry values did not restore exactly.' }
} catch {
    $report.primaryFailure = $_.Exception.ToString()
    $report.passed = $false
} finally {
    if ($changed) {
        # Cleanup attempts are independent. They cannot replace a primary error
        # or turn a failed measured result into a pass.
        try { [ContrastRestoreProbe]::Write($original.native) }
        catch { $report.cleanupErrors.Add("Native mode restore: $($_.Exception)") }
        if ($Mode -eq 'metadata-empty-registry') {
            try { Restore-Metadata $original.native }
            catch { $report.cleanupErrors.Add("Native metadata restore: $($_.Exception)") }
        }
        foreach ($name in $registryNames) {
            try { Restore-RegistryValue $name $original.registry.values[$name] }
            catch { $report.cleanupErrors.Add("Registry cleanup $name`: $($_.Exception)") }
        }
        if ($Mode -eq 'registry-reload') {
            try { $code = [ContrastRestoreProbe]::ReloadPerUser(); if ($code -ne 0) { $report.cleanupErrors.Add("Per-user reload cleanup: Win32 $code") } }
            catch { $report.cleanupErrors.Add("Per-user reload cleanup: $($_.Exception)") }
        }
        try {
            $report.afterCleanup = Read-Snapshot
            $report.afterCleanupFreshProcess = Read-FreshProcess
            if (-not (Same-Json $original $report.afterCleanup) -or -not (Same-Json $report.originalFreshProcess $report.afterCleanupFreshProcess)) { $report.passed = $false }
        } catch { $report.cleanupErrors.Add("Cleanup observation: $($_.Exception)") }
        if ($report.cleanupErrors.Count -ne 0) { $report.passed = $false }
    }
    $path = [IO.Path]::GetFullPath($Output)
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path)) | Out-Null
    $json = $report | ConvertTo-Json -Depth 16
    [IO.File]::WriteAllText($path, $json)
    Write-Host $json
}
if (-not $report.passed) { throw 'Native contrast restore failed; retain the primary failure and cleanup evidence.' }
