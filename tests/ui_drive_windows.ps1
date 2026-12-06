# Run the driver's actual C# against fake Win32 calls. No desktop is used.
param([Parameter(Mandatory=$true)][string]$Driver)
$ErrorActionPreference = 'Stop'
$script:source = [regex]::Match((Get-Content -Raw -LiteralPath $Driver), "(?ms)^Add-Type @'\r?\n(.*?)\r?\n'@\r?$").Groups[1].Value
function Stub([string]$name, [string]$body) {
    $pattern = '(?m)^    \[DllImport\("user32\.dll"[^\r\n]*\)\] [^\r\n]*\b' + $name + '\([^\r\n]*\);\r?$'
    $replace = [regex]$pattern
    if ($replace.Matches($script:source).Count -ne 1) { throw "Missing native declaration: $name" }
    $script:source = $replace.Replace($script:source, $body)
}
Stub SetCursorPos '    static bool SetCursorPos(int x, int y) { return true; }'
Stub SendInput @'
    public static int InitialCount, FailReleases, Attempts;
    public static string Events = "";
    static uint SendInput(uint count, Input[] inputs, int size) {
        int accepted = Attempts++ == 0 ? InitialCount : (FailReleases-- > 0 ? 0 : (int)count);
        for (int i = 0; i < accepted; ++i) {
            Input entry = inputs[i];
            if (entry.Type == 0) Events += "M" + entry.Data.Mouse.Flags + ";";
            else Events += "K" + entry.Data.Key.Vk + ":" + entry.Data.Key.Scan + ":" + entry.Data.Key.Flags + ";";
        }
        return (uint)accepted;
    }
'@
Stub IsIconic @'
    public static bool Minimized, RefuseFocus;
    public static int RestoreCalls, RestorePolls, ActivateCalls, ForegroundPolls;
    static bool IsIconic(IntPtr window) { return Minimized && (RestoreCalls == 0 || ++RestorePolls < 3); }
'@
Stub ShowWindowAsync '    static bool ShowWindowAsync(IntPtr window, int command) { ++RestoreCalls; return true; }'
Stub SetForegroundWindow '    static bool SetForegroundWindow(IntPtr window) { ++ActivateCalls; return true; }'
Stub GetForegroundWindow @'
    static IntPtr GetForegroundWindow() {
        return ActivateCalls != 0 && ++ForegroundPolls >= 3 && !RefuseFocus ? new IntPtr(42) : IntPtr.Zero;
    }
'@
Add-Type -TypeDefinition $source

function Check-ShortInput([int]$count, [int]$failedReleases, [scriptblock]$call, [string]$events, [int]$attempts, [string]$errorText = 'Windows rejected input') {
    [Desktop]::InitialCount = $count
    [Desktop]::FailReleases = $failedReleases
    [Desktop]::Attempts = 0
    [Desktop]::Events = ''
    try {
        & $call
        throw 'Unexpected input success'
    } catch {
        if ($_.Exception.GetBaseException().Message -notlike "*$errorText*") { throw }
    }
    if ([Desktop]::Events -ne $events -or [Desktop]::Attempts -ne $attempts) {
        throw "Wrong recovery: $([Desktop]::Events) in $([Desktop]::Attempts) calls (expected $events in $attempts)"
    }
}
$key = { [Desktop]::KeyCombo([ushort[]]@(17, 16, 65)) }
Check-ShortInput 0 0 $key '' 1
Check-ShortInput 2 0 $key 'K17:0:0;K16:0:0;K16:0:2;K17:0:2;' 3
Check-ShortInput 4 1 $key 'K17:0:0;K16:0:0;K65:0:0;K65:0:2;K16:0:2;K17:0:2;' 4
Check-ShortInput 2 2 $key 'K17:0:0;K16:0:0;K17:0:2;' 4 'could not release all pressed'
Check-ShortInput 1 0 { [Desktop]::Click(1, 2) } 'M2;M4;' 2
Check-ShortInput 1 0 { [Desktop]::TypeText('A') } 'K0:65:4;K0:65:6;' 2

[Desktop]::Minimized = $true
[Desktop]::Focus([IntPtr]42)
if ([Desktop]::RestoreCalls -ne 1 -or [Desktop]::RestorePolls -lt 3 -or [Desktop]::ActivateCalls -ne 1 -or [Desktop]::ForegroundPolls -lt 3) {
    throw 'Focus did not wait for both delayed restore and delayed foreground activation'
}
[Desktop]::RefuseFocus = $true
$watch = [Diagnostics.Stopwatch]::StartNew()
try {
    [Desktop]::Focus([IntPtr]42)
    throw 'Unexpected focus success'
} catch {
    if ($_.Exception.GetBaseException().Message -ne 'Windows refused to focus the selected window') { throw }
}
if ($watch.ElapsedMilliseconds -lt 600) { throw 'Focus refused before its wait elapsed' }
