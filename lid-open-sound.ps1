<#
.SYNOPSIS
    lid-open-sound: play a sound when the laptop lid is opened and you reach the desktop.

.DESCRIPTION
    Detects resume from sleep through real WMI power-management events instead of a
    wall-clock gap heuristic. The heuristic is what made the earlier version play at
    random times: any moment the machine got busy, the polling loop stalled for a
    couple of seconds and the script mistook that for a wake-up.

    After resume it waits for the lock screen to disappear (so the cue lands when you
    actually reach the desktop), warms the audio engine up through WASAPI, then
    renders sound.wav straight to the default audio endpoint. It then checks the
    endpoint peak meter to confirm the samples really reached the device, because
    both winmm and WASAPI happily report a successful play while the meter stays at
    zero on a machine whose audio engine has not come back yet.

    If the endpoint does not render yet, it keeps retrying for up to 90 seconds, so
    the cue plays the moment audio returns instead of being lost.

    The endpoint volume is never read, changed or restored.

    No admin rights required. Windows 10/11, Windows PowerShell 5.1.

.PARAMETER WavPath
    Sound file to play. Defaults to sound.wav next to this script.

.PARAMETER LogPath
    Log file. Defaults to events.log next to this script.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\lid-open-sound.ps1
#>

param(
    [string]$WavPath = (Join-Path $PSScriptRoot 'sound.wav'),
    [string]$LogPath = (Join-Path $PSScriptRoot 'events.log')
)

$ErrorActionPreference = 'SilentlyContinue'

$LidWav = $WavPath
$LidLog = $LogPath
$LidTrigger = Join-Path $PSScriptRoot 'play-now.flag'
function Write-LidLog {
    param([string]$Text)
    try {
        Add-Content -LiteralPath $LidLog -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Text)
    } catch { }
}

# --- CoreAudio: endpoint readiness + WASAPI silent warm-up -------------------
$LidCoreAudioCode = @'
using System;
using System.Runtime.InteropServices;

namespace LidCore
{
    public enum EDataFlow { eRender = 0, eCapture = 1, eAll = 2 }
    public enum ERole { eConsole = 0, eMultimedia = 1, eCommunications = 2 }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDeviceEnumerator
    {
        int EnumAudioEndpoints(EDataFlow dataFlow, int dwStateMask, out IntPtr ppDevices);
        int GetDefaultAudioEndpoint(EDataFlow dataFlow, ERole role, out IMMDevice ppEndpoint);
        int GetDevice(string pwstrId, out IMMDevice ppDevice);
        int RegisterEndpointNotificationCallback(IntPtr pClient);
        int UnregisterEndpointNotificationCallback(IntPtr pClient);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDevice
    {
        int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
        int OpenPropertyStore(int stgmAccess, out IntPtr ppProperties);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
        int GetState(out int pdwState);
    }

    [ComImport, Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioClient
    {
        int Initialize(int ShareMode, int StreamFlags, long hnsBufferDuration, long hnsPeriodicity, IntPtr pFormat, IntPtr AudioSessionGuid);
        int GetBufferSize(out uint pNumBufferFrames);
        int GetStreamLatency(out long phnsLatency);
        int GetCurrentPadding(out uint pNumPaddingFrames);
        int IsFormatSupported(int ShareMode, IntPtr pFormat, out IntPtr ppClosestMatch);
        int GetMixFormat(out IntPtr ppDeviceFormat);
        int GetDevicePeriod(out long phnsDefaultDevicePeriod, out long phnsMinimumDevicePeriod);
        int Start();
        int Stop();
        int Reset();
        int SetEventHandle(IntPtr eventHandle);
        int GetService(ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object ppv);
    }

    [ComImport, Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioRenderClient
    {
        int GetBuffer(uint NumFramesRequested, out IntPtr ppData);
        int ReleaseBuffer(uint NumFramesWritten, uint dwFlags);
    }

    [ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioMeterInformation
    {
        int GetPeakValue(out float pfPeak);
        int GetMeteringChannelCount(out int pnChannelCount);
        int GetChannelsPeakValues(int u32ChannelCount, [Out] float[] afPeakValues);
        int QueryHardwareSupport(out int pdwHardwareSupportMask);
    }

    public static class Api
    {
        static IMMDevice GetDefaultDevice()
        {
            try
            {
                var t = Type.GetTypeFromCLSID(new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E"));
                var e = (IMMDeviceEnumerator)Activator.CreateInstance(t);
                IMMDevice dev;
                if (e.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out dev) != 0) return null;
                return dev;
            }
            catch { return null; }
        }

        static IAudioClient GetAudioClient(IMMDevice dev)
        {
            try
            {
                var iid = new Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2");
                object o;
                if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0 || o == null) return null;
                return (IAudioClient)o;
            }
            catch { return null; }
        }

        // True when the default endpoint exists and its audio engine can be reached.
        public static bool IsEndpointReady()
        {
            var dev = GetDefaultDevice();
            if (dev == null) return false;
            int state;
            if (dev.GetState(out state) != 0) return false;
            if (state != 1) return false;          // DEVICE_STATE_ACTIVE
            var ac = GetAudioClient(dev);
            return ac != null;
        }

        // Peak level currently seen by the render endpoint (0..1), -1 when unreadable.
        // This tells apart "samples never reached the device" (0) from "the device
        // received them but produced no sound" (>0, i.e. DAC/driver side).
        public static float EndpointPeak()
        {
            try
            {
                var dev = GetDefaultDevice();
                if (dev == null) return -1f;
                var iid = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064");
                object o;
                if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0 || o == null) return -1f;
                var m = (IAudioMeterInformation)o;
                float peak;
                if (m.GetPeakValue(out peak) != 0) return -1f;
                return peak;
            }
            catch { return -1f; }
        }

        // Render a short stretch of silence through WASAPI so audiodg holds a real
        // stream on the endpoint and the DAC is awake before SoundPlayer starts.
        public static string WarmUp()
        {
            var dev = GetDefaultDevice();
            if (dev == null) return "no-device";
            var ac = GetAudioClient(dev);
            if (ac == null) return "no-audio-client";

            IntPtr pFormat = IntPtr.Zero;
            try
            {
                if (ac.GetMixFormat(out pFormat) != 0 || pFormat == IntPtr.Zero) return "no-mix-format";

                // shared mode, no event callback, 1s engine buffer, device format
                int hr = ac.Initialize(0, 0, 10000000, 0, pFormat, IntPtr.Zero);
                if (hr != 0) return "init-failed 0x" + hr.ToString("X8");

                uint frames;
                if (ac.GetBufferSize(out frames) != 0 || frames == 0) { ac.Stop(); return "no-buffer"; }

                int blockAlign = Marshal.ReadInt16(pFormat, 12);
                if (blockAlign <= 0) blockAlign = 4;

                var rid = new Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2");
                object ro;
                if (ac.GetService(ref rid, out ro) != 0 || ro == null) { ac.Stop(); return "no-render-client"; }
                var rc = (IAudioRenderClient)ro;

                IntPtr data;
                if (rc.GetBuffer(frames, out data) != 0 || data == IntPtr.Zero) { ac.Stop(); return "no-buffer-pointer"; }

                // zero-fill = silence
                int bytes = checked((int)(frames * (uint)blockAlign));
                for (int i = 0; i < bytes; i++) Marshal.WriteByte(data, i, 0);
                rc.ReleaseBuffer(frames, 0);

                int startHr = ac.Start();
                if (startHr != 0) return "start-failed 0x" + startHr.ToString("X8");

                System.Threading.Thread.Sleep(350);
                ac.Stop();
                return "ok";
            }
            catch (Exception ex)
            {
                return "exception " + ex.Message;
            }
            finally
            {
                if (pFormat != IntPtr.Zero) { try { Marshal.FreeCoTaskMem(pFormat); } catch { } }
            }
        }

        // Render a wav straight to the default endpoint with WASAPI shared mode.
        // winmm/SoundPlayer reported a full play while the endpoint meter stayed at
        // 0.0000 right after resume, so the cue goes through the same audio client
        // the engine uses. The mix format is used for Initialize (this Conexant
        // driver rejects AUTOCONVERT_PCM), and 16-bit PCM is converted to float here.
        // Returns "ok;frames=..;peak=..;ms=..;mode=.." or "err;reason".
        public static string PlayWav(string path)
        {
            try
            {
                byte[] file = System.IO.File.ReadAllBytes(path);
                if (file.Length < 44) return "err;file-too-small";

                int pos = 12, fmtOff = -1, dataOff = -1, dataLen = 0;
                while (pos + 8 <= file.Length)
                {
                    string id = System.Text.Encoding.ASCII.GetString(file, pos, 4);
                    int size = BitConverter.ToInt32(file, pos + 4);
                    if (id == "fmt ") fmtOff = pos + 8;
                    else if (id == "data")
                    {
                        dataOff = pos + 8;
                        dataLen = Math.Min(size, file.Length - (pos + 8));
                        break;
                    }
                    pos += 8 + size + (size % 2);
                }
                if (fmtOff < 0 || dataOff < 0) return "err;bad-wav";

                short wavTag = BitConverter.ToInt16(file, fmtOff);
                short wavCh = BitConverter.ToInt16(file, fmtOff + 2);
                int wavRate = BitConverter.ToInt32(file, fmtOff + 4);
                short wavBits = BitConverter.ToInt16(file, fmtOff + 14);
                if (wavCh <= 0 || wavBits <= 0 || wavRate <= 0) return "err;bad-format";

                var dev = GetDefaultDevice();
                if (dev == null) return "err;no-device";
                var ac = GetAudioClient(dev);
                if (ac == null) return "err;no-audio-client";

                IntPtr pFormat = IntPtr.Zero;
                try
                {
                    if (ac.GetMixFormat(out pFormat) != 0 || pFormat == IntPtr.Zero) return "err;no-mix-format";

                    short mixTagRaw = Marshal.ReadInt16(pFormat, 0);
                    short mixCh = Marshal.ReadInt16(pFormat, 2);
                    int mixRate = Marshal.ReadInt32(pFormat, 4);
                    short mixBits = Marshal.ReadInt16(pFormat, 14);
                    int mixBlock = Marshal.ReadInt16(pFormat, 12);
                    short mixCode = mixTagRaw;
                    // WAVE_FORMAT_EXTENSIBLE keeps the real code in the SubFormat GUID
                    short cbSize = Marshal.ReadInt16(pFormat, 16);
                    if (mixTagRaw == -2 && cbSize >= 22) mixCode = Marshal.ReadInt16(pFormat, 24);

                    bool direct = (mixCode == 1 && mixBits == wavBits && mixCh == wavCh && mixRate == wavRate);
                    bool toFloat = (mixCode == 3 && mixBits == 32 && mixCh == wavCh && mixRate == wavRate && wavBits == 16);
                    if (!direct && !toFloat)
                        return string.Format("err;unsupported-mix code={0} ch={1} rate={2} bits={3}", mixCode, mixCh, mixRate, mixBits);

                    int hr = ac.Initialize(0, 0, 10000000, 0, pFormat, IntPtr.Zero);
                    if (hr != 0) return "err;init 0x" + hr.ToString("X8");

                    uint bufferFrames;
                    if (ac.GetBufferSize(out bufferFrames) != 0 || bufferFrames == 0) return "err;no-buffer";

                    var rid = new Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2");
                    object ro;
                    if (ac.GetService(ref rid, out ro) != 0 || ro == null) return "err;no-render-client";
                    var rc = (IAudioRenderClient)ro;

                    int srcFrameBytes = wavCh * wavBits / 8;
                    int totalFrames = dataLen / srcFrameBytes;
                    int written = 0;
                    float peakSeen = 0f;

                    if (ac.Start() != 0) return "err;start-failed";
                    var sw = System.Diagnostics.Stopwatch.StartNew();

                    while (written < totalFrames && sw.ElapsedMilliseconds < 8000)
                    {
                        uint padding;
                        if (ac.GetCurrentPadding(out padding) != 0) break;
                        uint avail = bufferFrames - padding;
                        if (avail == 0) { System.Threading.Thread.Sleep(10); continue; }

                        uint frames = (uint)Math.Min((int)avail, totalFrames - written);
                        IntPtr data;
                        if (rc.GetBuffer(frames, out data) != 0 || data == IntPtr.Zero) break;

                        int srcStart = dataOff + written * srcFrameBytes;
                        int nsamp = (int)frames * wavCh;

                        if (direct)
                        {
                            Marshal.Copy(file, srcStart, data, (int)frames * mixBlock);
                        }
                        else
                        {
                            byte[] outBuf = new byte[nsamp * 4];
                            for (int i = 0; i < nsamp; i++)
                            {
                                short s = BitConverter.ToInt16(file, srcStart + i * 2);
                                float f = s / 32768f;
                                byte[] fb = BitConverter.GetBytes(f);
                                int o = i * 4;
                                outBuf[o] = fb[0]; outBuf[o + 1] = fb[1]; outBuf[o + 2] = fb[2]; outBuf[o + 3] = fb[3];
                            }
                            Marshal.Copy(outBuf, 0, data, outBuf.Length);
                        }

                        rc.ReleaseBuffer(frames, 0);
                        written += (int)frames;

                        float pk = EndpointPeak();
                        if (pk > peakSeen) peakSeen = pk;
                        System.Threading.Thread.Sleep(5);
                    }

                    // Let the engine drain the whole cue before stopping: the 1s
                    // engine buffer may still hold most of it right after the writes.
                    int drainMs = (int)(1000.0 * totalFrames / wavRate) + 250;
                    var drainSw = System.Diagnostics.Stopwatch.StartNew();
                    while (drainSw.ElapsedMilliseconds < drainMs)
                    {
                        float pk = EndpointPeak();
                        if (pk > peakSeen) peakSeen = pk;
                        System.Threading.Thread.Sleep(50);
                    }
                    ac.Stop();

                    return string.Format("ok;frames={0}/{1};peak={2:F4};ms={3};mode={4}",
                        written, totalFrames, peakSeen, sw.ElapsedMilliseconds, direct ? "direct" : "float");
                }
                finally
                {
                    if (pFormat != IntPtr.Zero) { try { Marshal.FreeCoTaskMem(pFormat); } catch { } }
                }
            }
            catch (Exception ex)
            {
                return "err;exception " + ex.Message;
            }
        }
    }
}
'@

$LidCoreAudio = $false
try {
    Add-Type -TypeDefinition $LidCoreAudioCode -Language CSharp -ErrorAction Stop
    $LidCoreAudio = $true
} catch {
    Write-LidLog ("WARN CoreAudio unavailable: {0}" -f $_.Exception.Message)
}

function Wait-LidAudioReady {
    param([int]$MaxMs = 12000)
    $LidWaited = 0
    $LidSvcReady = $false
    while ($LidWaited -lt $MaxMs) {
        if (-not $LidSvcReady) {
            $LidSvc = Get-Service -Name 'Audiosrv' -ErrorAction SilentlyContinue
            if ($LidSvc -and $LidSvc.Status -eq 'Running') { $LidSvcReady = $true }
        }
        if ($LidSvcReady -and $LidCoreAudio) {
            try {
                if ([LidCore.Api]::IsEndpointReady()) { return $true }
            } catch { }
        } elseif ($LidSvcReady) {
            return $true
        }
        Start-Sleep -Milliseconds 300
        $LidWaited += 300
    }
    return $false
}

function Invoke-LidWarmUp {
    param([int]$Attempts = 3)
    if (-not $LidCoreAudio) { return $false }
    for ($LidI = 1; $LidI -le $Attempts; $LidI++) {
        $LidResult = 'n/a'
        try { $LidResult = [LidCore.Api]::WarmUp() } catch { $LidResult = "exception $($_.Exception.Message)" }
        Write-LidLog ("  audio warm-up attempt {0}: {1}" -f $LidI, $LidResult)
        if ($LidResult -eq 'ok') { return $true }
        Start-Sleep -Milliseconds 700
    }
    return $false
}

function Play-LidSound {
    param([string]$Reason, [switch]$WarmUp)

    if ($WarmUp) {
        [void](Invoke-LidWarmUp)
        # give the just-opened engine stream a beat to settle into the endpoint
        Start-Sleep -Milliseconds 250
    }

    # Preferred path: render through WASAPI. It targets the default endpoint
    # directly instead of trusting winmm's cached session, and it reports the
    # meter value actually observed at the endpoint.
    if ($LidCoreAudio) {
        for ($LidTry = 1; $LidTry -le 3; $LidTry++) {
            $LidResult = 'n/a'
            try { $LidResult = [LidCore.Api]::PlayWav($LidWav) } catch { $LidResult = "err;exception $($_.Exception.Message)" }
            Write-LidLog ("WASAPI play ({0}) attempt {1}: {2}" -f $Reason, $LidTry, $LidResult)

            if ($LidResult -like 'ok;*') {
                $LidPeakOk = $false
                if ($LidResult -match 'peak=([0-9.]+)') {
                    if ([double]$Matches[1] -ge 0.01) { $LidPeakOk = $true }
                }
                if ($LidPeakOk) { return $true }
                Write-LidLog "  -> WASAPI wrote the data but the endpoint peak stayed at 0, re-warming"
                [void](Invoke-LidWarmUp)
                Start-Sleep -Milliseconds 500
                continue
            }
            Start-Sleep -Milliseconds 800
        }
    }

    # Fallback: winmm path (fine in normal operation, unreliable right after resume).
    for ($LidTry = 1; $LidTry -le 3; $LidTry++) {
        try {
            $LidPlayer = New-Object System.Media.SoundPlayer($LidWav)
            $LidPlayer.Load()
            $LidStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $LidPlayer.PlaySync()
            $LidStopwatch.Stop()
            $LidMs = $LidStopwatch.ElapsedMilliseconds
            Write-LidLog ("PLAY(winmm) open.wav ({0}) attempt {1} {2}ms" -f $Reason, $LidTry, $LidMs)
            if ($LidMs -ge 500) { return $true }
            Start-Sleep -Milliseconds 1200
        } catch {
            Write-LidLog ("ERROR winmm attempt {0}: {1}" -f $LidTry, $_.Exception.Message)
            Start-Sleep -Milliseconds 1500
        }
    }
    return $false
}

# single instance guard
$LidMutex = New-Object System.Threading.Mutex($false, 'LidOpenSoundSingleInstance')
$LidOwner = $false
try { $LidOwner = $LidMutex.WaitOne(0) } catch { $LidOwner = $true }
if (-not $LidOwner) {
    Write-LidLog "another instance already running, exit"
    exit 0
}

Write-LidLog ("LidOpenSound v3 started (endpoint-ready wait + WASAPI warm-up, volume untouched), wav={0}" -f $LidWav)

$LidPreload = New-Object System.Media.SoundPlayer($LidWav)
$LidPreload.Load()

# Register once. Win32_PowerManagementEvent.EventType: 4=suspend, 7=resume.
try { Unregister-Event -SourceIdentifier 'LidOpenPower' -ErrorAction SilentlyContinue } catch { }
Register-WmiEvent -Class Win32_PowerManagementEvent -SourceIdentifier 'LidOpenPower' | Out-Null
Write-LidLog "WMI power event watcher registered"

$LidLastPlay = [DateTime]::MinValue

while ($true) {
    # manual test trigger: creating play-now.flag plays the cue right now
    if (Test-Path -LiteralPath $LidTrigger) {
        Remove-Item -LiteralPath $LidTrigger -Force -ErrorAction SilentlyContinue
        Write-LidLog "MANUAL trigger: playing open.wav"
        [void](Play-LidSound 'manual trigger' -WarmUp)
        $LidLastPlay = [DateTime]::UtcNow
        continue
    }

    $LidFired = Wait-Event -SourceIdentifier 'LidOpenPower' -Timeout 5
    if (-not $LidFired) { continue }

    $LidType = $null
    try { $LidType = $LidFired.SourceEventArgs.NewEvent.EventType } catch { }

    if ($LidType -eq 7) {
        $LidSinceLast = ([DateTime]::UtcNow - $LidLastPlay).TotalSeconds
        Write-LidLog ("RESUME event, {0:N0}s since last play" -f $LidSinceLast)
        if ($LidSinceLast -gt 8) {
            $LidReady = Wait-LidAudioReady -MaxMs 12000
            Write-LidLog ("  audio endpoint ready={0}" -f $LidReady)

            # Wait until the machine is really usable again: the lock screen showed
            # up and is gone (the user reached the desktop), or 15s when no lock
            # screen is used. The audio engine on this box only starts rendering
            # long after resume, so playing while still locked is wasted.
            $LidWakeAt = [DateTime]::UtcNow
            $LidSawLock = $false
            while (([DateTime]::UtcNow - $LidWakeAt).TotalSeconds -lt 180) {
                $LidLocked = (@(Get-Process -Name LogonUI -ErrorAction SilentlyContinue).Count -gt 0)
                if ($LidLocked) { $LidSawLock = $true }
                if ($LidSawLock -and -not $LidLocked) { break }
                if (-not $LidSawLock -and ([DateTime]::UtcNow - $LidWakeAt).TotalSeconds -ge 15) { break }
                Start-Sleep -Milliseconds 300
            }
            Write-LidLog ("  desktop reached after {0:N1}s (saw lock={1})" -f ([DateTime]::UtcNow - $LidWakeAt).TotalSeconds, $LidSawLock)

            Start-Sleep -Seconds 2
            [void](Invoke-LidWarmUp)

            # On this machine the render engine needs tens of seconds after an S3
            # resume before it actually renders: WASAPI accepts every frame and
            # Start() succeeds while the endpoint meter stays at 0.0000. Keep
            # retrying until the meter moves, so the cue is already playing the
            # moment the audio comes back instead of being lost on attempt 1.
            $LidDeadline = [DateTime]::UtcNow.AddSeconds(90)
            $LidPlayed = $false
            $LidAttempt = 0
            while ([DateTime]::UtcNow -lt $LidDeadline) {
                $LidAttempt++
                if ($LidCoreAudio) {
                    $LidRes = 'n/a'
                    try { $LidRes = [LidCore.Api]::PlayWav($LidWav) } catch { $LidRes = "err;exception $($_.Exception.Message)" }
                    $LidPeakVal = 0.0
                    if ($LidRes -match 'peak=([0-9.]+)') { $LidPeakVal = [double]$Matches[1] }
                    Write-LidLog ("  wake play #{0}: {1}" -f $LidAttempt, $LidRes)
                    if ($LidPeakVal -ge 0.01) { $LidPlayed = $true; break }
                } else {
                    [void](Play-LidSound 'resume from sleep')
                    $LidPlayed = $true
                    break
                }
                Start-Sleep -Seconds 4
            }
            Write-LidLog ("  wake playback succeeded={0} after {1} attempts" -f $LidPlayed, $LidAttempt)
            if (-not $LidPlayed) { [void](Play-LidSound 'resume fallback') }
            $LidLastPlay = [DateTime]::UtcNow
        } else {
            Write-LidLog "  suppressed (played recently)"
        }
    } else {
        Write-LidLog ("power event type={0} ignored" -f $LidType)
    }

    Remove-Event -EventIdentifier $LidFired.EventIdentifier -ErrorAction SilentlyContinue
}
