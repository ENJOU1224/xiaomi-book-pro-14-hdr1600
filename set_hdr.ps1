<#
.SYNOPSIS
    Unlocks and calibrates the 1600-nit HDR mode on Xiaomi Book Pro 14 OLED (MONITOR\EDO4503).

.DESCRIPTION
    Couples a dynamically generated Windows Advanced Color (MHC2) ICC profile
    (3x3 linear scaling matrix + 2048-point ST.2084 PQ 1D LUT gamma compensation)
    with Intel IGCL eDP AUX brightness control (DPCD 0x0354).

    Requirements:
      - 64-bit Windows 11 with HDR enabled on the internal OLED panel (EDO4503)
      - Intel Graphics driver with IGCL (System32\ControlLib.dll)
      - Factory color profile installed at System32\spool\drivers\color\EDO4503_HDR.icc
      - Windows Brightness slider kept at 96% (VESA Brightness Slider Factor = 1.00, 0x0354 = 700)

.EXAMPLE
    .\set_hdr.ps1 1600        # Unlock full peak mode (alias: max / unlock)
    .\set_hdr.ps1             # Restore factory 700-nit mode (alias: default / reset / 700)
    .\set_hdr.ps1 status      # Inspect panel ID, active ICC, and DPCD registers
    .\set_hdr.ps1 uninstall   # Restore stock profile and remove all generated ICCs (Admin)
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Target = 'default',        # default|reset|700 | max|unlock|1600 | 700..1600 | status | uninstall

    [string]$PanelId = 'EDO4503',       # Expected EDID/PnP monitor hardware ID
    [uint16]$BaseNits = 700,            # Factory peak baseline at 96% brightness slider
    [uint16]$MaxAllowedNits = 1600,     # Maximum DPCD 0x0354 register target
    [double]$Effective1600Nits = 1502,  # Measured D65 10%-window physical peak at 0x0354=1600
    [double]$GammaExp = 0.951,          # Inverse PQ LUT exponent compensating 1.051x panel gamma shift
    [int]$DelayMs = 25,                 # Delay (ms) between ICC switch and DPCD write
    [switch]$Force,                     # Rebuild and hot-reload target ICC profile (Admin)
    [switch]$Uninstall,                 # Alias switch for 'uninstall' mode
    [switch]$SkipPanelCheck             # Bypass MONITOR\EDO4503 hardware ID verification
)

$ErrorActionPreference = 'Stop'

# 1. Parse operation mode and validate parameters
if (-not ($PanelId -match '^[A-Za-z0-9_-]+$')) {
    throw "Invalid PanelId '$PanelId'."
}
$PanelId = $PanelId.ToUpperInvariant()

$mode = 'switch'
[uint16]$Nits = $BaseNits
$cleanTarget = if ($null -eq $Target) { '' } else { $Target.Trim() }

if ($Uninstall -or $cleanTarget -match '^(uninstall|remove|clean)$') {
    $mode = 'uninstall'
} elseif ($cleanTarget -match '^(status|info)$') {
    $mode = 'status'
} elseif ([string]::IsNullOrWhiteSpace($cleanTarget) -or $cleanTarget -match '^(default|reset|stock)$') {
    $Nits = $BaseNits
} elseif ($cleanTarget -match '^(max|unlock)$') {
    $Nits = $MaxAllowedNits
} elseif ($cleanTarget -match '^\d+$') {
    $parsed = [int]$cleanTarget
    if ($parsed -lt $BaseNits -or $parsed -gt $MaxAllowedNits) {
        throw "Target '$parsed' is out of range [$BaseNits..$MaxAllowedNits]."
    }
    $Nits = [uint16]$parsed
} else {
    throw "Invalid target '$Target'. Usage: .\set_hdr.ps1 [default | max | 700..1600 | status | uninstall]"
}

if ($DelayMs -lt 0 -or $DelayMs -gt 1000) {
    throw "DelayMs ($DelayMs) must be between 0 and 1000 ms."
}
if ($GammaExp -lt 0.7 -or $GammaExp -gt 1.3) {
    throw "GammaExp ($GammaExp) is out of safe range [0.7..1.3]."
}

$colorDir  = Join-Path $env:SystemRoot 'System32\spool\drivers\color'
$igclPath  = Join-Path $env:SystemRoot 'System32\ControlLib.dll'
$stockName = "${PanelId}_HDR.icc"
$stockPath = Join-Path $colorDir $stockName

if (-not (Test-Path -LiteralPath $igclPath)) {
    throw "Intel IGCL runtime not found at '$igclPath'. Please install the Intel Graphics DCH driver."
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 2. Big-Endian ICC binary helpers and MHC2 (Matrix + 2048-pt ST.2084 PQ 1D LUT) builder
function Read-U32([byte[]]$b, [int]$o) {
    [BitConverter]::ToUInt32([byte[]]@($b[$o+3], $b[$o+2], $b[$o+1], $b[$o]), 0)
}
function Read-S15F16([byte[]]$b, [int]$o) {
    [BitConverter]::ToInt32([byte[]]@($b[$o+3], $b[$o+2], $b[$o+1], $b[$o]), 0) / 65536.0
}
function Write-U32([byte[]]$b, [int]$o, [uint32]$v) {
    $b[$o]   = [byte](($v -shr 24) -band 0xFF); $b[$o+1] = [byte](($v -shr 16) -band 0xFF)
    $b[$o+2] = [byte](($v -shr 8)  -band 0xFF); $b[$o+3] = [byte]($v -band 0xFF)
}
function Write-S15F16([byte[]]$b, [int]$o, [double]$v) {
    [int32]$fx = [Math]::Round($v * 65536.0)
    Write-U32 $b $o ([BitConverter]::ToUInt32([BitConverter]::GetBytes($fx), 0))
}

function New-ScaledHdrIcc([string]$src, [string]$dst, [double]$effPeak, [double]$base, [double]$gammaExp, [string]$label) {
    $scale = $base / $effPeak
    $b = [IO.File]::ReadAllBytes($src)
    if ($b.Length -lt 132) { throw "Corrupted source ICC file: $src" }

    $cnt = [int](Read-U32 $b 128)
    $origMhcOff = -1
    for ($i = 0; $i -lt $cnt; $i++) {
        $to = 132 + $i * 12
        if ([Text.Encoding]::ASCII.GetString($b, $to, 4) -eq 'MHC2') {
            $origMhcOff = [int](Read-U32 $b ($to + 4))
            break
        }
    }
    if ($origMhcOff -lt 0) { throw "MHC2 tag not found in source ICC: $src" }

    $origMatOff = [int](Read-U32 $b ($origMhcOff + 20))
    if ($origMatOff -le 0 -or ($origMhcOff + $origMatOff + 48) -gt $b.Length) {
        throw "Source MHC2 tag lacks a valid 3x4 matrix (MatOff=$origMatOff)."
    }

    # Build MHC2 tag: 36B Header + 48B Matrix + 3 x (8B 'sf32' + 2048 x 4B LUT)
    $lutCount   = 2048
    $lutBlockSz = 8 + $lutCount * 4
    $newMhc     = New-Object byte[] (36 + 48 + 3 * $lutBlockSz)

    [Array]::Copy([Text.Encoding]::ASCII.GetBytes('MHC2'), 0, $newMhc, 0, 4)
    Write-U32    $newMhc 8  ([uint32]$lutCount)
    [Array]::Copy($b, $origMhcOff + 12, $newMhc, 12, 4) # Preserve MinLuminance
    Write-S15F16 $newMhc 16 $effPeak
    Write-U32    $newMhc 20 36
    Write-U32    $newMhc 24 84
    Write-U32    $newMhc 28 ([uint32](84 + $lutBlockSz))
    Write-U32    $newMhc 32 ([uint32](84 + 2 * $lutBlockSz))

    for ($idx = 0; $idx -lt 12; $idx++) {
        $origVal = Read-S15F16 $b ($origMhcOff + $origMatOff + $idx * 4)
        $newVal  = if ($idx -in 3,7,11) { $origVal } else { $origVal * $scale }
        Write-S15F16 $newMhc (36 + $idx * 4) $newVal
    }

    # ST.2084 PQ constants
    $m1 = 2610.0 / 16384.0
    $m2 = (2523.0 / 4096.0) * 128.0
    $c1 = 3424.0 / 4096.0
    $c2 = (2413.0 / 4096.0) * 32.0
    $c3 = (2392.0 / 4096.0) * 32.0
    $useGamma = [Math]::Abs($gammaExp - 1.0) -gt 1e-6

    $lutBuf = New-Object byte[] $lutBlockSz
    [Array]::Copy([Text.Encoding]::ASCII.GetBytes('sf32'), 0, $lutBuf, 0, 4)

    for ($i = 0; $i -lt $lutCount; $i++) {
        if ($i -eq 0) {
            $vOut = 0.0
        } elseif ($i -eq ($lutCount - 1)) {
            $vOut = 1.0
        } elseif (-not $useGamma) {
            $vOut = $i / [double]($lutCount - 1)
        } else {
            $vIn  = $i / [double]($lutCount - 1)
            $vp   = [Math]::Pow($vIn, 1.0 / $m2)
            $lMat = 10000.0 * [Math]::Pow([Math]::Max($vp - $c1, 0.0) / ($c2 - $c3 * $vp), 1.0 / $m1)
            $lSend = if ($lMat -gt 0.0 -and $lMat -lt $base) {
                $base * [Math]::Pow($lMat / $base, $gammaExp)
            } else {
                $lMat
            }
            $ym   = [Math]::Pow([Math]::Min([Math]::Max($lSend / 10000.0, 0.0), 1.0), $m1)
            $vOut = [Math]::Pow(($c1 + $c2 * $ym) / (1.0 + $c3 * $ym), $m2)
            $vOut = [Math]::Min([Math]::Max($vOut, 0.0), 1.0)
        }
        Write-S15F16 $lutBuf (8 + $i * 4) $vOut
    }

    [Array]::Copy($lutBuf, 0, $newMhc, 84,                   $lutBlockSz)
    [Array]::Copy($lutBuf, 0, $newMhc, 84 + $lutBlockSz,     $lutBlockSz)
    [Array]::Copy($lutBuf, 0, $newMhc, 84 + 2 * $lutBlockSz, $lutBlockSz)

    # Repack ICC tag table with 4-byte alignment and preserved shared-tag offsets
    $ms = New-Object System.IO.MemoryStream
    try {
        $ms.Write($b, 0, 132 + $cnt * 12)
        while (($ms.Length -band 3) -ne 0) { $ms.WriteByte(0) }

        $seen = @{}
        $newOffsets = New-Object uint32[] $cnt
        $newSizes   = New-Object uint32[] $cnt

        for ($i = 0; $i -lt $cnt; $i++) {
            $to    = 132 + $i * 12
            $sig   = [Text.Encoding]::ASCII.GetString($b, $to, 4)
            $oldOf = [int](Read-U32 $b ($to + 4))
            $oldSz = [int](Read-U32 $b ($to + 8))

            if ($sig -eq 'MHC2') {
                $newOffsets[$i] = [uint32]$ms.Length
                $newSizes[$i]   = [uint32]$newMhc.Length
                $ms.Write($newMhc, 0, $newMhc.Length)
                while (($ms.Length -band 3) -ne 0) { $ms.WriteByte(0) }
            }
            elseif ($sig -eq 'desc' -and [Text.Encoding]::ASCII.GetString($b, $oldOf, 4) -eq 'mluc') {
                $descBuf = New-Object byte[] $oldSz
                [Array]::Copy($b, $oldOf, $descBuf, 0, $oldSz)
                $recCnt = [int](Read-U32 $descBuf 8)
                $strOff = [int](Read-U32 $descBuf 24)
                $avail  = $oldSz - $strOff
                $utf16  = [Text.Encoding]::BigEndianUnicode.GetBytes($label)
                if ($recCnt -lt 1 -or $strOff -lt 28 -or $utf16.Length -gt $avail) {
                    throw "Insufficient space in desc(mluc) tag ($avail B < $($utf16.Length) B)."
                }
                [Array]::Clear($descBuf, $strOff, $avail)
                [Array]::Copy($utf16, 0, $descBuf, $strOff, $utf16.Length)
                Write-U32 $descBuf 8  1
                Write-U32 $descBuf 20 ([uint32]$utf16.Length)

                $newOffsets[$i] = [uint32]$ms.Length
                $newSizes[$i]   = [uint32]$descBuf.Length
                $ms.Write($descBuf, 0, $descBuf.Length)
                while (($ms.Length -band 3) -ne 0) { $ms.WriteByte(0) }
            }
            else {
                $key = "$oldOf`:$oldSz"
                if ($seen.ContainsKey($key)) {
                    $newOffsets[$i] = $seen[$key]
                    $newSizes[$i]   = [uint32]$oldSz
                } else {
                    $curPos = [uint32]$ms.Length
                    $seen[$key]     = $curPos
                    $newOffsets[$i] = $curPos
                    $newSizes[$i]   = [uint32]$oldSz
                    $ms.Write($b, $oldOf, $oldSz)
                    while (($ms.Length -band 3) -ne 0) { $ms.WriteByte(0) }
                }
            }
        }

        $out = $ms.ToArray()
    } finally {
        $ms.Dispose()
    }

    Write-U32 $out 0 ([uint32]$out.Length)
    for ($i = 0; $i -lt $cnt; $i++) {
        $to = 132 + $i * 12
        Write-U32 $out ($to + 4) $newOffsets[$i]
        Write-U32 $out ($to + 8) $newSizes[$i]
    }

    $tmp = [byte[]]$out.Clone()
    foreach ($z in (44..47 + 64..67 + 84..99)) { $tmp[$z] = 0 }
    $md5 = [Security.Cryptography.MD5]::Create()
    try {
        $hash = $md5.ComputeHash([byte[]]$tmp)
    } finally {
        $md5.Dispose()
    }
    [Array]::Copy($hash, 0, $out, 84, 16)
    [IO.File]::WriteAllBytes($dst, $out)
}

# 3. Win32 DisplayConfig / WCS Color API and Intel IGCL DPCD Engine (C# 5 compatible)
if (-not ('HdrEngineV3' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

public static class HdrEngineV3 {
    public struct StateInfo {
        public string PanelId;
        public string DevicePath;
        public bool HdrActive;
        public string ActiveProfile;
        public bool AuxValid;
        public ushort Cur034C;
        public ushort Cur034E;
        public ushort Cur0354;
    }

    [StructLayout(LayoutKind.Sequential)] public struct LUID { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] struct Rational { public uint Num, Den; }
    [StructLayout(LayoutKind.Sequential)] struct PathSource { public LUID AdapterId; public uint Id, ModeIdx, StatusFlags; }
    [StructLayout(LayoutKind.Sequential)] struct PathTarget {
        public LUID AdapterId; public uint Id, ModeIdx, OutputTech, Rotation, Scaling;
        public Rational RefreshRate; public uint ScanLineOrdering; public int Available; public uint StatusFlags;
    }
    [StructLayout(LayoutKind.Sequential)] struct PathInfo { public PathSource Src; public PathTarget Tgt; public uint Flags; }
    [StructLayout(LayoutKind.Sequential)] struct ModeInfo { public uint InfoType, Id; public LUID AdapterId; public ulong D0,D1,D2,D3,D4,D5; }

    [StructLayout(LayoutKind.Sequential)] struct DeviceInfoHeader { public int Type; public uint Size; public LUID AdapterId; public uint Id; }
    [StructLayout(LayoutKind.Sequential)] struct AdvColorInfo { public DeviceInfoHeader Header; public uint Value, ColorEncoding, BitsPerColorChannel; }
    [StructLayout(LayoutKind.Sequential)] struct AdvColorInfo2 {
        public DeviceInfoHeader Header; public uint Value, ColorEncoding, BitsPerColorChannel; public int ActiveColorMode;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct TargetDeviceName {
        public DeviceInfoHeader Header;
        public uint Flags;
        public uint OutputTech;
        public ushort EdidMfgId;
        public ushort EdidProdId;
        public uint ConnectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string FriendlyName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DevicePath;
    }

    [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPaths, out uint numModes);
    [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint flags, ref uint numPaths, [Out] PathInfo[] paths, ref uint numModes, [Out] ModeInfo[] modes, IntPtr topo);
    [DllImport("user32.dll", EntryPoint = "DisplayConfigGetDeviceInfo")] static extern int GetAdvColorInfo(ref AdvColorInfo packet);
    [DllImport("user32.dll", EntryPoint = "DisplayConfigGetDeviceInfo")] static extern int GetAdvColorInfo2(ref AdvColorInfo2 packet);
    [DllImport("user32.dll", EntryPoint = "DisplayConfigGetDeviceInfo", CharSet = CharSet.Unicode)] static extern int GetTargetName(ref TargetDeviceName packet);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr hMem);

    [DllImport("mscms.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool InstallColorProfileW(string machine, string profilePath);
    [DllImport("mscms.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool UninstallColorProfileW(string machine, string profilePath, bool deleteFile);
    [DllImport("mscms.dll", CharSet = CharSet.Unicode)] static extern int ColorProfileGetDisplayDefault(uint scope, LUID targetAdapterId, uint sourceId, uint profileType, uint profileSubType, out IntPtr profileName);
    [DllImport("mscms.dll", CharSet = CharSet.Unicode)] static extern int ColorProfileAddDisplayAssociation(uint scope, string profileName, LUID targetAdapterId, uint sourceId, bool setAsDefault, bool asAdvancedColor);
    [DllImport("mscms.dll", CharSet = CharSet.Unicode)] static extern int ColorProfileRemoveDisplayAssociation(uint scope, string profileName, LUID targetAdapterId, uint sourceId, bool dissociateAdvancedColor);
    [DllImport("mscms.dll", CharSet = CharSet.Unicode)] static extern int ColorProfileSetDisplayDefaultAssociation(uint scope, string profileName, uint profileType, uint profileSubType, LUID targetAdapterId, uint sourceId);

    [StructLayout(LayoutKind.Sequential)] struct CtlInitArgs { public uint Size; public byte Version; public uint AppVersion, Flags, SupportedVersion; public Guid AppUID; }
    [StructLayout(LayoutKind.Sequential)] struct CtlAuxArgs {
        public uint Size; public byte Version; public uint OpType, Flags, Address; public ulong RAD; public uint PortID, DataSize;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 132)] public byte[] Data;
    }

    [DllImport("ControlLib.dll", CallingConvention = CallingConvention.Cdecl)] static extern uint ctlInit(ref CtlInitArgs args, out IntPtr hApi);
    [DllImport("ControlLib.dll", CallingConvention = CallingConvention.Cdecl)] static extern uint ctlClose(IntPtr hApi);
    [DllImport("ControlLib.dll", CallingConvention = CallingConvention.Cdecl)] static extern uint ctlEnumerateDevices(IntPtr hApi, ref uint cnt, IntPtr[] devs);
    [DllImport("ControlLib.dll", CallingConvention = CallingConvention.Cdecl)] static extern uint ctlEnumerateDisplayOutputs(IntPtr hDev, ref uint cnt, IntPtr[] outs);
    [DllImport("ControlLib.dll", CallingConvention = CallingConvention.Cdecl)] static extern uint ctlAUXAccess(IntPtr hDisp, ref CtlAuxArgs args);

    static HdrEngineV3() {
        if (IntPtr.Size != 8) throw new Exception("64-bit PowerShell is required to run this script.");
        if (Marshal.SizeOf(typeof(PathInfo)) != 72 ||
            Marshal.SizeOf(typeof(ModeInfo)) != 64 ||
            Marshal.SizeOf(typeof(AdvColorInfo)) != 32 ||
            Marshal.SizeOf(typeof(AdvColorInfo2)) != 36 ||
            Marshal.SizeOf(typeof(TargetDeviceName)) != 420) {
            throw new Exception("Win32 DisplayConfig struct alignment check failed.");
        }
    }

    static bool IsEmbeddedTech(uint tech) {
        if (tech == 0x80000000u) return true;
        uint baseTech = tech & 0x7FFFFFFFu;
        return baseTech == 11u || baseTech == 6u || baseTech == 13u;
    }

    static PathInfo FindInternalDisplay() {
        uint pCnt, mCnt;
        if (GetDisplayConfigBufferSizes(2, out pCnt, out mCnt) != 0 || pCnt == 0)
            throw new Exception("GetDisplayConfigBufferSizes failed.");

        var paths = new PathInfo[pCnt];
        var modes = new ModeInfo[mCnt];
        if (QueryDisplayConfig(2, ref pCnt, paths, ref mCnt, modes, IntPtr.Zero) != 0)
            throw new Exception("QueryDisplayConfig failed.");

        for (int i = 0; i < pCnt; i++) {
            if (IsEmbeddedTech(paths[i].Tgt.OutputTech)) return paths[i];
        }
        throw new InvalidOperationException("No active internal laptop display (eDP) detected.");
    }

    static void QueryPanelIdentity(PathInfo disp, out string panelId, out string devicePath) {
        var t = new TargetDeviceName();
        t.Header.Type = 2; // DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME
        t.Header.Size = (uint)Marshal.SizeOf(typeof(TargetDeviceName));
        t.Header.AdapterId = disp.Tgt.AdapterId;
        t.Header.Id = disp.Tgt.Id;

        int err = GetTargetName(ref t);
        if (err != 0) {
            throw new Exception(string.Format("Failed to query display hardware ID: Win32Error={0}", err));
        }

        devicePath = t.DevicePath ?? "";
        if (devicePath.Length > 0) {
            string[] parts = devicePath.Split('#');
            if (parts.Length >= 2 && parts[1].Length > 0) {
                panelId = parts[1].ToUpperInvariant();
                return;
            }
        }
        if (t.EdidMfgId != 0) {
            ushort be = (ushort)(((t.EdidMfgId & 0xFF) << 8) | (t.EdidMfgId >> 8));
            char c1 = (char)('@' + ((be >> 10) & 0x1F));
            char c2 = (char)('@' + ((be >> 5) & 0x1F));
            char c3 = (char)('@' + (be & 0x1F));
            panelId = string.Format("{0}{1}{2}{3:X4}", c1, c2, c3, t.EdidProdId);
            return;
        }
        panelId = "UNKNOWN";
    }

    static void AssertPanelMatches(PathInfo disp, string expectedPanelId, bool skipCheck, out string actualId, out string devPath) {
        QueryPanelIdentity(disp, out actualId, out devPath);
        if (!skipCheck && !string.Equals(actualId, expectedPanelId, StringComparison.OrdinalIgnoreCase)) {
            throw new InvalidOperationException(string.Format(
                "Hardware mismatch: detected MONITOR\\{0}, but this tool is calibrated strictly for MONITOR\\{1}. (Use -SkipPanelCheck only if adapting parameters manually.)",
                actualId, expectedPanelId));
        }
    }

    static bool CheckHdrActive(PathInfo disp) {
        var info2 = new AdvColorInfo2();
        info2.Header.Type = 15;
        info2.Header.Size = (uint)Marshal.SizeOf(typeof(AdvColorInfo2));
        info2.Header.AdapterId = disp.Tgt.AdapterId;
        info2.Header.Id = disp.Tgt.Id;

        if (GetAdvColorInfo2(ref info2) == 0) {
            return info2.ActiveColorMode == 2;
        }

        var info1 = new AdvColorInfo();
        info1.Header.Type = 9;
        info1.Header.Size = (uint)Marshal.SizeOf(typeof(AdvColorInfo));
        info1.Header.AdapterId = disp.Tgt.AdapterId;
        info1.Header.Id = disp.Tgt.Id;

        if (GetAdvColorInfo(ref info1) != 0) return false;
        return (info1.Value & 2u) != 0;
    }

    static string GetActiveHdrProfileInternal(PathInfo disp) {
        IntPtr ptr = IntPtr.Zero;
        int hr = ColorProfileGetDisplayDefault(1, disp.Tgt.AdapterId, disp.Src.Id, 0, 8, out ptr);
        if (hr != 0 || ptr == IntPtr.Zero) {
            hr = ColorProfileGetDisplayDefault(0, disp.Tgt.AdapterId, disp.Src.Id, 0, 8, out ptr);
        }
        if (hr != 0 || ptr == IntPtr.Zero) return "";
        try { return Marshal.PtrToStringUni(ptr) ?? ""; }
        finally { LocalFree(ptr); }
    }

    static void SetHdrIccInternal(PathInfo disp, string profileFileName) {
        int hr = ColorProfileSetDisplayDefaultAssociation(1, profileFileName, 0, 8, disp.Tgt.AdapterId, disp.Src.Id);
        if (hr != 0) {
            hr = ColorProfileAddDisplayAssociation(1, profileFileName, disp.Tgt.AdapterId, disp.Src.Id, true, true);
            if (hr != 0) {
                throw new Exception(string.Format("Failed to associate HDR ICC '{0}': HRESULT=0x{1:X8}", profileFileName, hr));
            }
        }
    }

    static CtlAuxArgs NewAux(uint op, uint addr, uint len) {
        return new CtlAuxArgs {
            Size = (uint)Marshal.SizeOf(typeof(CtlAuxArgs)),
            OpType = op, Flags = 1, Address = addr, DataSize = len, Data = new byte[132]
        };
    }

    static ushort ReadU16(IntPtr hDisp, uint addr) {
        var a = NewAux(1, addr, 2);
        uint r = ctlAUXAccess(hDisp, ref a);
        if (r != 0) throw new Exception(string.Format("DPCD read failed (addr=0x{0:X4}, res=0x{1:X8})", addr, r));
        return BitConverter.ToUInt16(a.Data, 0);
    }

    static void WriteU16(IntPtr hDisp, uint addr, ushort val) {
        var a = NewAux(2, addr, 2);
        a.Data[0] = (byte)(val & 0xFF);
        a.Data[1] = (byte)(val >> 8);
        uint r = ctlAUXAccess(hDisp, ref a);
        if (r != 0) throw new Exception(string.Format("DPCD write failed (addr=0x{0:X4}, val={1}, res=0x{2:X8})", addr, val, r));
    }

    static void WriteTarget(IntPtr hDisp, ushort nits) {
        WriteU16(hDisp, 0x034C, nits);
        WriteU16(hDisp, 0x034E, nits);
        WriteU16(hDisp, 0x0354, nits);
    }

    static IntPtr FindEdpOutput(IntPtr hApi) {
        uint devCnt = 0;
        uint r = ctlEnumerateDevices(hApi, ref devCnt, null);
        if (r != 0 || devCnt == 0)
            throw new Exception(string.Format("IGCL found no Intel GPU devices (res=0x{0:X8}, count={1})", r, devCnt));

        var devs = new IntPtr[devCnt];
        r = ctlEnumerateDevices(hApi, ref devCnt, devs);
        if (r != 0) throw new Exception(string.Format("ctlEnumerateDevices failed: 0x{0:X8}", r));

        IntPtr fallback = IntPtr.Zero;
        for (int d = 0; d < devCnt; d++) {
            uint outCnt = 0;
            if (ctlEnumerateDisplayOutputs(devs[d], ref outCnt, null) != 0 || outCnt == 0) continue;
            var outs = new IntPtr[outCnt];
            if (ctlEnumerateDisplayOutputs(devs[d], ref outCnt, outs) != 0) continue;

            for (int o = 0; o < outCnt; o++) {
                var probe = NewAux(1, 0x034C, 10);
                if (ctlAUXAccess(outs[o], ref probe) != 0) continue;

                ushort capNits = BitConverter.ToUInt16(probe.Data, 0);
                ushort curNits = BitConverter.ToUInt16(probe.Data, 8);

                var edpCap = NewAux(1, 0x000D, 1);
                if (ctlAUXAccess(outs[o], ref edpCap) == 0 && edpCap.Data[0] != 0) return outs[o];
                if (fallback == IntPtr.Zero && capNits >= 400 && capNits <= 4000 && curNits > 0) fallback = outs[o];
            }
        }
        if (fallback != IntPtr.Zero) return fallback;
        throw new Exception("No internal eDP panel supporting AUX luminance control was found.");
    }

    public static void InstallIcc(string fullPath) {
        if (!InstallColorProfileW(null, fullPath)) {
            int err = Marshal.GetLastWin32Error();
            throw new Exception(string.Format("InstallColorProfileW failed, Win32Error={0}", err));
        }
    }

    public static void UninstallIcc(string fullPath) {
        UninstallColorProfileW(null, fullPath, true);
    }

    public static void DissociateHdrIcc(string profileFileName) {
        var disp = FindInternalDisplay();
        ColorProfileRemoveDisplayAssociation(1, profileFileName, disp.Tgt.AdapterId, disp.Src.Id, true);
        ColorProfileRemoveDisplayAssociation(0, profileFileName, disp.Tgt.AdapterId, disp.Src.Id, true);
    }

    public static void SwitchIccOnly(string profileFileName, bool ignoreErrors) {
        var disp = FindInternalDisplay();
        int hr = ColorProfileSetDisplayDefaultAssociation(1, profileFileName, 0, 8, disp.Tgt.AdapterId, disp.Src.Id);
        if (hr != 0) {
            hr = ColorProfileAddDisplayAssociation(1, profileFileName, disp.Tgt.AdapterId, disp.Src.Id, true, true);
            if (hr != 0 && !ignoreErrors) {
                throw new Exception(string.Format("Failed to associate HDR ICC '{0}': HRESULT=0x{1:X8}", profileFileName, hr));
            }
        }
    }

    public static StateInfo InspectState(string expectedPanelId, bool skipPanelCheck, bool requireHdr) {
        var disp = FindInternalDisplay();
        string panelId, devPath;
        AssertPanelMatches(disp, expectedPanelId, skipPanelCheck, out panelId, out devPath);

        var info = new StateInfo();
        info.PanelId = panelId;
        info.DevicePath = devPath;
        info.HdrActive = CheckHdrActive(disp);
        info.ActiveProfile = GetActiveHdrProfileInternal(disp);

        if (requireHdr && !info.HdrActive) {
            throw new InvalidOperationException("HDR is currently OFF on the internal display. Enable Windows HDR before switching.");
        }

        if (info.HdrActive) {
            var init = new CtlInitArgs { Size = (uint)Marshal.SizeOf(typeof(CtlInitArgs)), AppVersion = 0x00010000 };
            IntPtr hApi;
            uint r = ctlInit(ref init, out hApi);
            if (r != 0) {
                if (requireHdr) throw new Exception(string.Format("ctlInit failed: 0x{0:X8}", r));
                return info;
            }
            try {
                IntPtr hDisp = FindEdpOutput(hApi);
                info.Cur034C = ReadU16(hDisp, 0x034C);
                info.Cur034E = ReadU16(hDisp, 0x034E);
                info.Cur0354 = ReadU16(hDisp, 0x0354);
                info.AuxValid = true;
            } catch {
                if (requireHdr) throw;
            } finally {
                ctlClose(hApi);
            }
        }
        return info;
    }

    public static void Apply(string expectedPanelId, bool skipPanelCheck, string profileFileName, ushort targetNits, int delayMs, bool skipIccSwitch) {
        var disp = FindInternalDisplay();
        string panelId, devPath;
        AssertPanelMatches(disp, expectedPanelId, skipPanelCheck, out panelId, out devPath);

        if (!CheckHdrActive(disp)) {
            throw new InvalidOperationException("HDR is currently OFF on the internal display. Refusing to write DPCD registers.");
        }

        var init = new CtlInitArgs { Size = (uint)Marshal.SizeOf(typeof(CtlInitArgs)), AppVersion = 0x00010000 };
        IntPtr hApi;
        uint r = ctlInit(ref init, out hApi);
        if (r != 0) throw new Exception(string.Format("ctlInit failed: 0x{0:X8}", r));

        try {
            IntPtr hDisp = FindEdpOutput(hApi);

            if (!skipIccSwitch) {
                SetHdrIccInternal(disp, profileFileName);
                if (delayMs > 0) Thread.Sleep(delayMs);
            }

            WriteTarget(hDisp, targetNits);

            int resets = 0;
            var sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < 350) {
                Thread.Sleep(8);
                if (ReadU16(hDisp, 0x0354) != targetNits) {
                    WriteTarget(hDisp, targetNits);
                    resets++;
                }
            }

            ushort finalNits = ReadU16(hDisp, 0x0354);
            if (finalNits != targetNits) {
                throw new Exception(string.Format("DPCD verification mismatch: expected {0} nit, read {1} nit", targetNits, finalNits));
            }

            Console.WriteLine(string.Format("[HDR] Applied -> Panel={0} | ICC={1} | 0x0354={2} nit{3}",
                panelId, profileFileName, finalNits,
                resets > 0 ? string.Format(" (intercepted {0} driver reset(s))", resets) : ""));
        } finally {
            ctlClose(hApi);
        }
    }
}
'@
}

# 4. Handle 'status' mode (read-only diagnostic)
if ($mode -eq 'status') {
    $st = [HdrEngineV3]::InspectState($PanelId, $SkipPanelCheck, $false)
    $actName = if ([string]::IsNullOrEmpty($st.ActiveProfile)) { '(none)' } else { [IO.Path]::GetFileName($st.ActiveProfile) }
    Write-Host ("Panel ID      : MONITOR\{0}" -f $st.PanelId) -ForegroundColor Cyan
    Write-Host ("Device Path   : {0}" -f $st.DevicePath)
    Write-Host ("HDR Active    : {0}" -f $st.HdrActive)
    Write-Host ("Stock ICC     : {0} ({1})" -f $stockName, $(if (Test-Path -LiteralPath $stockPath) { 'found' } else { 'missing' }))
    Write-Host ("Active ICC    : {0}" -f $actName)
    if ($st.AuxValid) {
        Write-Host ("DPCD 0x034C   : {0} nit" -f $st.Cur034C)
        Write-Host ("DPCD 0x034E   : {0} nit" -f $st.Cur034E)
        Write-Host ("DPCD 0x0354   : {0} nit" -f $st.Cur0354)
    } else {
        Write-Host "DPCD AUX      : (unavailable while HDR is off)"
    }
    return
}

# 5. Handle 'uninstall' mode (unconditional rollback, ignores HDR/slider guardrails)
if ($mode -eq 'uninstall') {
    $st = [HdrEngineV3]::InspectState($PanelId, $SkipPanelCheck, $false)
    $rxCustom = "^$([Regex]::Escape($PanelId))_HDR\d+\.icc$"
    $customFiles = @(Get-ChildItem -LiteralPath $colorDir -Filter "${PanelId}_HDR*.icc" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match $rxCustom })

    $activeFile = [IO.Path]::GetFileName($st.ActiveProfile)
    if (($customFiles.Count -gt 0) -and (-not (Test-IsAdmin))) {
        throw "Administrator privileges are required to remove installed ICC profiles from System32. Please run PowerShell as Administrator."
    }

    if (Test-Path -LiteralPath $stockPath) {
        [HdrEngineV3]::SwitchIccOnly($stockName, $true)
        Start-Sleep -Milliseconds 50
    } else {
        Write-Warning "Stock profile '$stockPath' was not found; dissociating custom profiles only."
    }

    # Only write DPCD 700 if panel matches expected ID, HDR is active, and 0x0354 is currently boosted above BaseNits
    if ([string]::Equals($st.PanelId, $PanelId, [StringComparison]::OrdinalIgnoreCase) -and
        $st.HdrActive -and $st.AuxValid -and ($st.Cur0354 -gt $BaseNits)) {
        [HdrEngineV3]::Apply($PanelId, $SkipPanelCheck, $stockName, $BaseNits, 0, $true)
    }

    $namesToClean = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
    foreach ($f in $customFiles) { [void]$namesToClean.Add($f.Name) }
    if ($activeFile -match $rxCustom) { [void]$namesToClean.Add($activeFile) }

    foreach ($name in $namesToClean) {
        $full = Join-Path $colorDir $name
        [HdrEngineV3]::DissociateHdrIcc($name)
        if (Test-Path -LiteralPath $full) {
            [HdrEngineV3]::UninstallIcc($full)
            Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        }
        Write-Host ("[Uninstall] Removed custom profile: {0}" -f $name) -ForegroundColor Yellow
    }

    Write-Host ("[Uninstall] Restored factory HDR configuration ({0})." -f $stockName) -ForegroundColor Green
    return
}

# 6. Pre-flight check for normal switching: stock ICC presence, HDR active, and 96% brightness slider
if (-not (Test-Path -LiteralPath $stockPath)) {
    throw "Factory color profile not found at '$stockPath'. Install the OEM display/color driver package first."
}

$state = [HdrEngineV3]::InspectState($PanelId, $SkipPanelCheck, $true)
$activeFile = [IO.Path]::GetFileName($state.ActiveProfile)
$expectedReg = $BaseNits
if ($activeFile -match "^$([Regex]::Escape($PanelId))_HDR(\d+)\.icc$") {
    $expectedReg = [uint16]$Matches[1]
}
$isValidSlider = ($state.Cur0354 -eq $BaseNits) -or
                 ($state.Cur0354 -eq $expectedReg) -or
                 (($state.Cur0354 -gt $BaseNits) -and ($state.Cur0354 -eq $state.Cur034C))
if (-not $isValidSlider) {
    throw ("Refusing to switch: current 0x0354 = {0} nit (expected {1}/{2} nit baseline). Set Windows Brightness slider to 96% (Slider Factor 1.00) first." -f
        $state.Cur0354, $BaseNits, $expectedReg)
}

# 7. Compute target ICC name, physical peak luminance, and inverse PQ LUT gamma
if ($Nits -eq $BaseNits) {
    $targetIcc = $stockName
    $effPeak   = [double]$BaseNits
    $effGamma  = 1.0
} else {
    $label     = "${PanelId}_HDR$Nits"
    $targetIcc = "$label.icc"
    $ratio     = ($Nits - $BaseNits) / [double]($MaxAllowedNits - $BaseNits)
    $effPeak   = if ($Nits -eq $MaxAllowedNits) { $Effective1600Nits } else { $BaseNits + $ratio * ($Effective1600Nits - $BaseNits) }
    $effGamma  = if ($Nits -eq $MaxAllowedNits) { $GammaExp }          else { 1.0 + $ratio * ($GammaExp - 1.0) }
}

if ((-not $Force) -and ($activeFile -ieq $targetIcc) -and ($state.Cur0354 -eq $Nits)) {
    Write-Host ("[HDR] Already in target state: ICC={0} | 0x0354={1} nit (no-op)" -f $targetIcc, $Nits) -ForegroundColor Cyan
    return
}

# 8. Build / hot-reload custom ICC profile on demand
if ($Nits -ne $BaseNits) {
    $installed = Join-Path $colorDir $targetIcc
    if ($Force -or -not (Test-Path -LiteralPath $installed)) {
        if (-not (Test-IsAdmin)) {
            throw "Initial installation or -Force update of '$targetIcc' requires Administrator privileges once; daily switching does not."
        }

        $tmpDir  = Join-Path $env:TEMP ("hdr_icc_" + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
        $tmpFile = Join-Path $tmpDir $targetIcc

        try {
            New-ScaledHdrIcc -src $stockPath -dst $tmpFile -effPeak $effPeak -base $BaseNits -gammaExp $effGamma -label $label
            if (Test-Path -LiteralPath $installed) {
                if ($activeFile -ieq $targetIcc) {
                    [HdrEngineV3]::SwitchIccOnly($stockName, $false)
                    $activeFile = $stockName
                    Start-Sleep -Milliseconds 60
                }
                [HdrEngineV3]::DissociateHdrIcc($targetIcc)
                [HdrEngineV3]::UninstallIcc($installed)
                Remove-Item -LiteralPath $installed -Force -ErrorAction SilentlyContinue
            }
            [HdrEngineV3]::InstallIcc($tmpFile)
            if (-not (Test-Path -LiteralPath $installed)) {
                throw "ICC profile was not found in System32 color directory after installation: $installed"
            }
            Write-Host ("[ICC] Installed: {0} (Peak={1:F0} nit, MatScale={2:F4}, LutGamma={3:F4})" -f
                $targetIcc, $effPeak, ($BaseNits / $effPeak), $effGamma) -ForegroundColor Green
        } finally {
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# 9. Apply synchronized ICC + DPCD switch
$skipIccSwitch = (-not $Force) -and ($activeFile -ieq $targetIcc)
[HdrEngineV3]::Apply($PanelId, $SkipPanelCheck, $targetIcc, $Nits, $DelayMs, $skipIccSwitch)