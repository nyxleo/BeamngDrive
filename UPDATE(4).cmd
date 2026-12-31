@echo off
setlocal DisableDelayedExpansion
title BeamNG and KISS Multiplayer Updater
set "NYX_CMD=%~f0"
set "NYX_BUSY="
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "try { $s=[IO.File]::ReadAllText($env:NYX_CMD); & ([scriptblock]::Create(($s -split '(?m)^# POWERSHELL_START\r?$',2)[1])); if($env:NYX_BUSY){exit 2}; exit 0 } catch { Write-Host ('UPDATE FAILED - '+$_.Exception.Message) -ForegroundColor Red; Write-Host $_.ScriptStackTrace; exit 1 }"
set "rc=%errorlevel%"
echo.
pause
exit /b %rc%
# POWERSHELL_START
$ErrorActionPreference='Stop'
# Own only the updater process tree. The non-inheritable job handle stays
# open for this PowerShell process's lifetime, including abrupt termination.
if($env:OS -eq 'Windows_NT'){
 Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
public static class NyxUpdateLifetime {
 [StructLayout(LayoutKind.Sequential)]
 struct Limits {
  public long ProcessTime, JobTime;
  public uint Flags;
  public UIntPtr MinWorkingSet, MaxWorkingSet;
  public uint ActiveProcesses;
  public UIntPtr Affinity;
  public uint PriorityClass, SchedulingClass;
 }
 [StructLayout(LayoutKind.Sequential)]
 struct Extended {
  public Limits Basic;
  public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
  public UIntPtr ProcessMemory, JobMemory, PeakProcess, PeakJob;
 }
 delegate bool Control(uint signal);
 static readonly Control handler = OnControl;
 static IntPtr job;
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
 static extern IntPtr CreateJobObject(IntPtr attrs, string name);
 [DllImport("kernel32.dll", SetLastError=true)]
 static extern bool SetInformationJobObject(IntPtr h,int kind,ref Extended info,int size);
 [DllImport("kernel32.dll", SetLastError=true)]
 static extern bool AssignProcessToJobObject(IntPtr h,IntPtr process);
 [DllImport("kernel32.dll", SetLastError=true)]
 static extern bool SetConsoleCtrlHandler(Control callback,bool add);
 [DllImport("kernel32.dll")] static extern bool TerminateJobObject(IntPtr h,uint status);
 static bool OnControl(uint signal) {
  if(signal<=2 || signal==5 || signal==6) TerminateJobObject(job,130);
  return false;
 }
 public static void Start(Process parent) {
  job=CreateJobObject(IntPtr.Zero,null);
  if(job==IntPtr.Zero) throw new Win32Exception();
  Extended info=new Extended();
  info.Basic.Flags=0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
  if(!SetInformationJobObject(job,9,ref info,Marshal.SizeOf(typeof(Extended)))) throw new Win32Exception();
  if(!AssignProcessToJobObject(job,Process.GetCurrentProcess().Handle)) throw new Win32Exception();
  if(!SetConsoleCtrlHandler(handler,true)) throw new Win32Exception();
  if(parent!=null) {
   Thread watcher=new Thread(delegate() {
    parent.WaitForExit();
    TerminateJobObject(job,130);
   });
   watcher.IsBackground=true;
   watcher.Start();
  }
 }
}
'@
 $parentCmd=$null
 $self=Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue
 if($self -and $self.ParentProcessId){
  $parentCmd=[Diagnostics.Process]::GetProcessById([int]$self.ParentProcessId)
  if($parentCmd.StartTime -gt [Diagnostics.Process]::GetCurrentProcess().StartTime){throw 'Original command window closed.'}
 }
 [NyxUpdateLifetime]::Start($parentCmd)
}
$source='https://github.com/nyxleo/BeamngDrive.git'
$here=Split-Path -Parent $env:NYX_CMD
$base=Join-Path $env:LOCALAPPDATA 'NyxLeo-BeamNG'
$cache=Join-Path $base 'packages.git'
$state=Join-Path $base 'locations.json'
$backup=Join-Path $base ('Backups/'+(Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
$stage=Join-Path $base ([guid]::NewGuid().ToString('N'))
$repo=Join-Path $stage 'repo'
$pending=Join-Path $base 'unfinished.json'
$fetchFlag=Join-Path $base 'fetching'
$utf=New-Object System.Text.UTF8Encoding($false)
Add-Type -AssemblyName System.IO.Compression.FileSystem
function Folder($p){[void][IO.Directory]::CreateDirectory($p)}
function IsFile($p){[IO.File]::Exists($p)}
function IsDir($p){[IO.Directory]::Exists($p)}
function ReadObject($p){
 $obj=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($p))
 if($obj -isnot [pscustomobject]){throw "Expected a JSON object in $p"}
 return $obj
}
function MergeKeys($obj,$defaults){
 foreach($prop in $defaults.PSObject.Properties){
  $item=$obj.PSObject.Properties[$prop.Name]
  if($null -eq $item){
   Add-Member -InputObject $obj -MemberType NoteProperty -Name $prop.Name -Value $prop.Value
   $script:added++
  }elseif($item.Value -is [pscustomobject] -and $prop.Value -is [pscustomobject]){
   MergeKeys $item.Value $prop.Value
  }
 }
}
function FindGit {
 $gitCmd=Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
 if($gitCmd){return $gitCmd.Source}
 foreach($g in @("$env:ProgramFiles\Git\cmd\git.exe","$env:LOCALAPPDATA\Programs\Git\cmd\git.exe")){
  if(IsFile $g){return $g}
 }
}
function RunGit {
 & $git @args
 if($LASTEXITCODE -ne 0){throw 'Git failed. Check your connection and repository access.'}
}
function Fetch {
 $git=FindGit
 if(!$git){
  Write-Host 'Installing Git for Windows with WinGet...'
  if(!(Get-Command winget.exe -ErrorAction SilentlyContinue)){throw 'Install Microsoft App Installer (WinGet) or Git for Windows and run again.'}
  & winget.exe install --id Git.Git --exact --source winget --silent --accept-source-agreements --accept-package-agreements
  $git=FindGit
  if(!$git){throw 'Git installation did not finish. Reopen the updater after Git is installed.'}
 }
 Folder $repo
 # A force-closed Git process can leave an index or shallow lock behind.
 if((IsFile $fetchFlag) -and (IsDir $cache)){
  if(Get-ChildItem -LiteralPath $cache -Recurse -Force -File -Filter '*.lock' | Select-Object -First 1){
   [IO.Directory]::Move($cache,($cache+'.interrupted-'+[guid]::NewGuid().ToString('N')))
  }
 }
 [IO.File]::WriteAllText($fetchFlag,'active')
 if(!(IsFile (Join-Path $cache HEAD))){RunGit init --bare --quiet $cache}
 Write-Host 'Checking nyxleo/BeamngDrive on GitHub...'
 RunGit "--git-dir=$cache" fetch --no-tags --depth=1 $source +refs/heads/main:refs/remotes/origin/main
 RunGit "--git-dir=$cache" "--work-tree=$repo" -c core.symlinks=false -c core.autocrlf=false checkout -f refs/remotes/origin/main -- .
 [IO.File]::Delete($fetchFlag)
}
function ModsPath {
 if($env:BEAMNG_MODS){return $env:BEAMNG_MODS}
 $dir=Join-Path $env:LOCALAPPDATA BeamNG
 $ini=Join-Path $dir 'BeamNG.drive.ini'
 if(IsFile $ini){
  foreach($line in [IO.File]::ReadAllLines($ini)){
   if($line -match '^\s*userFolder\s*=\s*(.+)$'){
    $v=[Environment]::ExpandEnvironmentVariables($Matches[1].Trim().Trim('"'))
    if(!$v){continue}
    if(![IO.Path]::IsPathRooted($v)){$v=Join-Path $dir $v}
    if((IsDir (Join-Path $v current)) -and !(IsDir (Join-Path $v mods))){$v=Join-Path $v current}
    return Join-Path $v mods
   }
  }
 }
 $cur=Join-Path $dir 'BeamNG.drive/current'
 if(IsDir $cur){return Join-Path $cur mods}
 if($saved.mods -and (IsDir $saved.mods)){return $saved.mods}
 $legacy=Join-Path $env:LOCALAPPDATA 'BeamNG.drive'
 $old=Get-ChildItem -LiteralPath $legacy -Directory -ErrorAction SilentlyContinue | Where-Object {$_.Name -match '^\d+\.\d+$'} | Sort-Object {[version]$_.Name} -Descending | Select-Object -First 1
 if($old){return Join-Path $old.FullName mods}
 $p=Read-Host "BeamNG mods folder not detected. Paste the mods path or press Enter for $cur\mods"
 if($p){return $p.Trim().Trim('"')}
 return Join-Path $cur mods
}
function DownloadsPath {
 $default=Join-Path $env:USERPROFILE Downloads
 $key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
 $name='{374DE290-123F-4565-9164-39C4925E467B}'
 $v=(Get-ItemProperty -LiteralPath $key -Name $name -ErrorAction SilentlyContinue).$name
 if($v){
  $p=[Environment]::ExpandEnvironmentVariables($v)
  if([IO.Path]::IsPathRooted($p)){return $p}
 }
 return $default
}
function PreviousInstall {
 if(IsFile (Join-Path $app 'kissmp-server.exe')){return}
 $legacy=Join-Path $env:LOCALAPPDATA 'KissMP/windows'
 foreach($dir in @($saved.app,$env:KISSMP_DIR,$legacy)){
  if($dir -and $dir -ne $app -and (IsDir $dir)){return $dir}
 }
 $hits=@()
 foreach($dir in @($here,$downloads,[Environment]::GetFolderPath('Desktop'),[Environment]::GetFolderPath('MyDocuments'))){
  if(!$dir -or !(IsDir $dir)){continue}
  $paths=@($dir)
  $paths+=@(Get-ChildItem -LiteralPath $dir -Directory -Filter '*kiss*' -ErrorAction SilentlyContinue | ForEach-Object {$_.FullName})
  foreach($d in $paths){
   foreach($p in @($d,(Join-Path $d windows))){
    if($p -ne $app -and (IsFile (Join-Path $p 'kissmp-server.exe'))){$hits+=$p}
   }
  }
 }
 $hits=@($hits|Sort-Object -Unique)
 if($hits.Count -eq 1){return $hits[0]}
 if($hits.Count -gt 1){Write-Warning 'Multiple older installs found. Leaving their private settings in place.'}
}
function ModVersion($p){
 if(!(IsFile $p)){return}
 $z=[IO.Compression.ZipFile]::OpenRead($p)
 try{
  $e=$z.GetEntry('lua/ge/extensions/kissmp/version.lua')
  if($e -and $e.Length -lt 65536){
   $r=New-Object IO.StreamReader($e.Open())
   try{if($r.ReadToEnd() -match 'VERSION_STR\s*=\s*["''](\d+\.\d+\.\d+(?:\.\d+)?)'){return [version]$Matches[1]}}finally{$r.Dispose()}
  }
 }finally{$z.Dispose()}
}
function SafeExtract($zip,$dest){
 Folder $dest
 $prefix=$dest+[IO.Path]::DirectorySeparatorChar
 $z=[IO.Compression.ZipFile]::OpenRead($zip)
 try{
  foreach($e in $z.Entries){
   $n=$e.FullName.Replace('\','/')
   if($n -match '(^/|:|(^|/)\.\.(/|$))'){throw "Unsafe archive path $n"}
   $path=[IO.Path]::GetFullPath((Join-Path $dest $n))
   if(!$path.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)){throw "Invalid archive path $n"}
   if($n.EndsWith('/')){continue}
   Folder ([IO.Path]::GetDirectoryName($path))
   [IO.Compression.ZipFileExtensions]::ExtractToFile($e,$path)
  }
 }finally{$z.Dispose()}
}
# Identify a car by its complete set of vehicle folders. Ignore shared assets.
function IdentifyCar($file){
 $ids=@{}; $roots=@{}; $parts=@{}
 $z=[IO.Compression.ZipFile]::OpenRead($file.FullName)
 try{
  foreach($entry in $z.Entries){
   $path=$entry.FullName.Replace('\','/').ToLowerInvariant()
   if($path -notmatch '^vehicles/([^/]+)/(.+)$'){continue}
   $id=$Matches[1];$leaf=$Matches[2]
   if($id -in @('common','common.zip','.','..') -or $id.Contains('|')){continue}
   if($leaf -eq 'info.json' -or $leaf -eq "$id.jbeam"){$roots[$id]=1}
   if($leaf.EndsWith('.jbeam')){$ids[$id]=1;$parts[$path]=1}
  }
 }finally{$z.Dispose()}
 if(!$ids.Count){return}
 $full=$true
 foreach($id in $ids.Keys){if(!$roots.ContainsKey($id)){$full=$false}}
 return [pscustomobject]@{key=(($ids.Keys|Sort-Object) -join '|');full=$full;parts=$parts;file=$file}
}
function SameCar($a,$b){
 if($a.key -ne $b.key){return $false}
 if($a.full -and $b.full){return $true}
 if($a.full -ne $b.full){return $false}
 foreach($part in $a.parts.Keys){if($b.parts.ContainsKey($part)){return $true}}
 return $false
}
function CarVersion($n){
 if($n -match '(?i)[ _.-]+v?(\d+\.\d+(?:\.\d+){0,2})$'){return [version]$Matches[1]}
 return [version]'0.0'
}
function Hash($p){(Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash}
$plan=@{}
function Plan($src,$dst,$label){
 $dst=[IO.Path]::GetFullPath($dst)
 if($plan.ContainsKey($dst)){throw "Duplicate package destination $dst"}
 if((IsFile $dst) -and $src -and (Hash $src) -eq (Hash $dst)){return}
 if(IsDir $dst){throw "A directory blocks $dst"}
 $plan[$dst]=[pscustomobject]@{src=$src;dst=$dst;label=$label;old=$null;newHash=$null;tmp=($dst+"."+[guid]::NewGuid().ToString("N")+".tmp")}
}
function RecoverUpdate {
 if(!(IsFile $pending)){return}
 if(Get-Process -Name 'BeamNG*','kissmp-server','kissmp-bridge' -ErrorAction SilentlyContinue){throw 'Close BeamNG and KISS to recover the interrupted update.'}
 Write-Host 'Restoring the files from the interrupted update...'
 $entries=@(ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($pending)))
 [array]::Reverse($entries)
 foreach($it in $entries){
  $dst=$it.dst
  if(!$dst -or !$it.tmp -or !$it.tmp.StartsWith($dst+'.') -or !$it.tmp.EndsWith('.tmp')){throw 'Invalid recovery record.'}
  $restore=$it.tmp+'.restore'
  $exists=IsFile $dst
  $current=if($exists){Hash $dst}else{$null}
  if($it.old){
   if(!(IsFile $it.old)){throw "Missing backup - $($it.old)"}
   $original=Hash $it.old
   if($current -ne $original){
    if($exists -and $current -ne $it.newHash){throw "File changed after interruption. Review before restoring $dst from $($it.old)"}
    [IO.File]::Copy($it.old,$restore,$true)
    if($exists){[IO.File]::Replace($restore,$dst,($it.tmp+'.undo'))}
    else{[IO.File]::Move($restore,$dst)}
   }
  }elseif($exists -and $current -eq $it.newHash){[IO.File]::Delete($dst)}
  foreach($suffix in @('','.prev','.restore','.undo')){if(IsFile ($it.tmp+$suffix)){[IO.File]::Delete(($it.tmp+$suffix))}}
 }
 [IO.File]::Delete($pending)
}
# Remove loose copies only after the installed file and backup are verified.
$looseChecks=@{}
function RemoveLooseMods($sourceFile,$installedFile,$olderFiles){
 $expected=Hash $sourceFile
 $allowed=@{}
 foreach($path in (@($sourceFile)+@($olderFiles))){
  if(!$path -or !(IsFile $path)){continue}
  $length=(Get-Item -LiteralPath $path).Length
  $allowed[$length]=@($allowed[$length])+(Hash $path)
 }
 foreach($loose in $looseFiles){
  if(!$allowed.ContainsKey($loose.Length) -or $loose.FullName -eq $installedFile -or $plan.ContainsKey($loose.FullName)){continue}
  $digest=Hash $loose.FullName
  if($allowed[$loose.Length] -notcontains $digest){continue}
  Plan $null $loose.FullName 'Remove verified loose mod copy'
  $looseChecks[$loose.FullName]=@{dest=$installedFile;hash=$expected;original=$digest}
 }
}
function Commit {
 if(!$plan.Count){return}
 if(Get-Process -Name 'BeamNG*','kissmp-server','kissmp-bridge' -ErrorAction SilentlyContinue){throw 'Close BeamNG, KISS server and bridge, then run again.'}
 Folder $backup
 $items=@($plan.Values|Sort-Object {if(!$_.src){2}elseif($_.dst -eq $state){3}else{1}})
 $i=0
 foreach($it in $items){
  if($it.src){$it.newHash=Hash $it.src}
  if(IsFile $it.dst){
   $i++
   $it.old=Join-Path $backup ("$i-"+[IO.Path]::GetFileName($it.dst))
   [IO.File]::Copy($it.dst,$it.old)
  }
 }
 [IO.File]::WriteAllText((Join-Path $backup 'restore-map.json'),(ConvertTo-Json -InputObject $items -Depth 5),$utf)
 Write-Host "Backup location - $backup"
 # Publish the complete recovery record before the first file swap.
 [IO.File]::Copy((Join-Path $backup 'restore-map.json'),($pending+'.writing'),$true)
 [IO.File]::Move(($pending+'.writing'),$pending)
 try{
  foreach($it in $items){
   if($it.src){
    Folder ([IO.Path]::GetDirectoryName($it.dst))
    $tmp=$it.tmp
    try{
     [IO.File]::Copy($it.src,$tmp)
     if((Hash $tmp) -ne $it.newHash){throw 'Copy verification failed.'}
     if($it.old){[IO.File]::Replace($tmp,$it.dst,($tmp+'.prev'));[IO.File]::Delete($tmp+'.prev')}
     else{[IO.File]::Move($tmp,$it.dst)}
    }finally{if(IsFile $tmp){[IO.File]::Delete($tmp)}}
   }else{
    $check=$looseChecks[$it.dst]
    if($check){
     if((Hash $check.dest) -ne $check.hash -or (Hash $it.old) -ne $check.original -or (Hash $it.dst) -ne $check.original){throw "Loose mod verification failed for $($it.dst)"}
    }
    [IO.File]::Delete($it.dst)
   }
   Write-Host "  $($it.label) - $($it.dst)"
  }
  [IO.File]::Delete($pending)
 }catch{
  $why=$_.Exception.Message
  RecoverUpdate
  throw "Update rolled back. $why"
 }
}
function Main {
 $saved=$null
 if(IsFile $state){$saved=ReadObject $state}
 Fetch
 $all=@(Get-ChildItem -LiteralPath $repo -Recurse -File -Filter '*.zip')
 $releases=@{}
 $cars=@{}
 foreach($file in $all){
  if($file.BaseName -match '^KissMP[ _.-]*v?(\d+\.\d+\.\d+(?:\.\d+)?)$'){
   $num=[version]$Matches[1]
   if($releases.ContainsKey($num)){throw "Duplicate KISS version $num"}
   $releases[$num]=$file
  }elseif($file.Name -notmatch '^KISS(Multiplayer|MP)'){
   $car=IdentifyCar $file
   if(!$car){Write-Host "Skipping unrecognized ZIP - $($file.Name)";continue}
   $key=$car.key
   $prev=$cars[$key]
   if($prev -and (CarVersion $file.BaseName) -eq (CarVersion $prev.file.BaseName)){throw "Ambiguous GitHub ZIPs for vehicles/$key. Keep just the current release or add version suffixes."}
   if(!$prev -or (CarVersion $file.BaseName) -gt (CarVersion $prev.file.BaseName)){$cars[$key]=$car}
  }
 }
 if(!$releases.Count){throw 'No KissMP_vX.Y.Z.zip found on main.'}
 $latest=$releases.Keys | Sort-Object -Descending | Select-Object -First 1
 $pkg=$releases[$latest]
 $mods=[IO.Path]::GetFullPath((ModsPath))
 $downloads=DownloadsPath
 $root=Join-Path $downloads 'KissMP'
 $app=Join-Path $root 'windows'
 $previous=PreviousInstall
 if($mods -eq $app -or $mods -eq $root -or $mods -eq (Join-Path $app mods)){throw 'BeamNG mods must be separate from the KISS server installation.'}
 if($mods -eq $downloads){throw 'BeamNG mods and Downloads must be separate folders.'}
 $looseFiles=@(foreach($dir in @($downloads,$root)){
  if(IsDir $dir){
   Get-ChildItem -LiteralPath $dir -File -Filter '*.zip' | Where-Object {
    $_.Name -notmatch '^KissMP[ _.-]*v?\d+\.' -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
   }
  }
 })
 Write-Host "BeamNG mods - $mods"
 Write-Host "KISS application - $app"
 $inner='KISSMultiplayer.zip'
 $gameZip=Join-Path $mods $inner
 $appZip=Join-Path $root $inner
 $installed=@()
 if($previous){
  Write-Host "Previous installation - $previous"
  $oldRoot=$previous
  if((Split-Path $previous -Leaf) -eq 'windows'){$oldRoot=Split-Path $previous -Parent}
  $oldVersion=ModVersion (Join-Path $oldRoot $inner)
  if($oldVersion){$installed+=$oldVersion}
  if($saved.app -eq $previous -and $saved.version){$installed+=[version]$saved.version}
 }
 foreach($p in @($gameZip,$appZip)){
  $v=ModVersion $p
  if($v){$installed+=$v}
 }
 if($saved.app -eq $app -and $saved.version -and (IsFile (Join-Path $app 'kissmp-server.exe'))){$installed+=[version]$saved.version}
 $current=$installed|Sort-Object -Descending|Select-Object -First 1
 # Repair an existing newer release from its saved archive without downgrading.
 if($current -and $current -gt $latest){
  $cached=Join-Path $downloads ("KissMP_v"+$current.ToString()+".zip")
  if(IsFile $cached){
   $pkg=Get-Item -LiteralPath $cached
   $latest=$current
   Write-Host "Using saved $current archive for local repair. GitHub is older."
  }
 }
 $record=$latest
 if($current -and $current -gt $latest){
  Write-Host "KISS $current is newer than GitHub $latest. Skipping downgrade." -ForegroundColor Yellow
  $record=$current
  if((ModVersion $gameZip) -eq $current){RemoveLooseMods $gameZip $gameZip @()}
  elseif((ModVersion $appZip) -eq $current){
   Plan $appZip $gameZip 'Sync newer local KISS mod'
   RemoveLooseMods $appZip $gameZip @()
  }
 }else{
  $extract=Join-Path $stage unpack
  SafeExtract $pkg.FullName $extract
  $found=@(Get-ChildItem -LiteralPath $extract -Recurse -File -Filter $inner)
  if($found.Count -ne 1 -or (ModVersion $found[0].FullName) -ne $latest){throw 'KISS archive and embedded mod version do not match.'}
  $dist=$found[0].DirectoryName
  $win=Join-Path $dist windows
  foreach($binary in 'kissmp-server.exe','kissmp-bridge.exe'){
   if(!(IsFile (Join-Path $win $binary))){throw "Missing $binary in package"}
  }
  # Preserve the entire release tree except the client ZIP and private settings.
  foreach($f in Get-ChildItem -LiteralPath $dist -File -Recurse -Force){
   $rel=$f.FullName.Substring($dist.Length+1)
   if($f.FullName -eq $found[0].FullName -or $rel -match '^(?:(?:windows|linux|linux-arm)[/\\])?(?:(?:mods|addons)(?:[/\\]|$)|config\.json$)'){continue}
   Plan $f.FullName (Join-Path $root $rel) 'Restore release file'
  }
  Plan $found[0].FullName $gameZip 'Update BeamNG KISS mod'
  $oldClients=@($gameZip)
  if(IsFile $appZip){
   $oldVersion=ModVersion $appZip
   if($oldVersion -and $oldVersion -lt $latest){$oldClients+=$appZip}
  }
  RemoveLooseMods $found[0].FullName $gameZip $oldClients
  if(!$plan.Count){Write-Host "KISS $latest - You're on the latest version." -ForegroundColor Green}
  else{Write-Host "Installing or repairing KISS $latest"}
  $archive=Join-Path $downloads $pkg.Name
  Plan $pkg.FullName $archive 'Save KISS ZIP'
  Write-Host "KISS archive - $archive"
  $config=Join-Path $app 'config.json'
  if($previous){
   foreach($name in 'mods','addons'){
    $from=Join-Path $previous $name
    if(!(IsDir $from)){continue}
    foreach($item in Get-ChildItem -LiteralPath $from -File -Recurse -Force){
     $to=Join-Path (Join-Path $app $name) $item.FullName.Substring($from.Length+1)
     if(!(IsFile $to)){Plan $item.FullName $to 'Carry over server file'}
    }
   }
  }
  $cfg=[pscustomobject]@{}
  if(IsFile $config){$cfg=ReadObject $config}
  $carry=$false
  if($previous -and !(IsFile $config)){
   $oldConfig=Join-Path $previous config.json
   if(IsFile $oldConfig){$cfg=ReadObject $oldConfig;$carry=$true}
  }
  $script:added=0
  foreach($path in @((Join-Path $win config.json),(Join-Path $dist config.json),(Join-Path $repo config.json))){
   if(IsFile $path){MergeKeys $cfg (ReadObject $path)}
  }
  if($script:added){
   $newCfg=Join-Path $stage 'merged.json'
   [IO.File]::WriteAllText($newCfg,(ConvertTo-Json -InputObject $cfg -Depth 100),$utf)
   Plan $newCfg $config "Merge $script:added missing settings"
  }elseif($carry){Plan $oldConfig $config 'Carry over server config'}
  elseif(IsFile $config){Write-Host 'Existing config preserved.'}
  else{Write-Host 'No config supplied. KISS creates config.json on first server launch.'}
 }
 $local=@(Get-ChildItem -LiteralPath $mods -File -Filter '*.zip' -ErrorAction SilentlyContinue)
 $known=@{}
 foreach($old in $local){
  if($old.Name -eq $inner){continue}
  try{$desc=IdentifyCar $old;if($desc){$known[$old.Name]=$desc}}
  catch{Write-Warning "Skipping unreadable local ZIP - $($old.Name)"}
 }
 $tracked=@()
 foreach($key in ($cars.Keys|Sort-Object)){
  $car=$cars[$key];$file=$car.file
  $dst=Join-Path $mods $file.Name
  $owned=@{}
  foreach($prior in $saved.cars){
   if($prior -and $prior.id -eq $key -and $known[$prior.name] -and $known[$prior.name].key -eq $key){
    $priorFile=$known[$prior.name].file
    if((Hash $priorFile.FullName) -eq $prior.hash){$owned[$prior.name]=$prior}
   }
  }
  $matchesLocal=@($known.Values|Where-Object { $_.key -eq $key -and ($owned.ContainsKey($_.file.Name) -or (SameCar $car $_)) }|ForEach-Object {$_.file})
  if((IsFile $dst) -and !($matchesLocal.Name -contains $file.Name)){
   Write-Warning "Keeping conflicting local ZIP - $dst"
   $tracked+=@($owned.Values);continue
  }
  $ver=CarVersion $file.BaseName
  if($ver -gt [version]'0.0' -and ($matchesLocal|Where-Object {(CarVersion $_.BaseName) -gt $ver})){Write-Host "$key - keeping newer local car";$tracked+=@($owned.Values);continue}
  Plan $file.FullName $dst 'Install car'
  if(!$plan.ContainsKey($dst)){Write-Host "$key - already up to date"}
  $tracked+=[pscustomobject]@{id=$key;name=$file.Name;hash=(Hash $file.FullName)}
  $oldCars=@($dst)
  $others=@($matchesLocal|Where-Object {$_.Name -ne $file.Name})
  foreach($old in $others){
   if($owned.ContainsKey($old.Name) -or ($matchesLocal.Count -eq 1 -and !$owned.Count)){
    $oldCars+=$old.FullName
    Plan $null $old.FullName 'Remove superseded car'
   }else{Write-Warning "Ambiguous local copy, leaving $($old.Name) in place"}
  }
  RemoveLooseMods $file.FullName $dst $oldCars
 }
 $settings=Join-Path $stage 'paths.json'
 [IO.File]::WriteAllText($settings,([ordered]@{app=$app;mods=$mods;version=$record.ToString();cars=$tracked}|ConvertTo-Json -Depth 6),$utf)
 Plan $settings $state 'Remember installation'
 Commit
 if(IsDir $app){Folder (Join-Path $app mods);Folder (Join-Path $app addons)}
 Write-Host 'Update check complete. Server mods and addons preserved.' -ForegroundColor Green
}
Folder $base
$lockPath=Join-Path $base 'update.lock'
$lock=$null
$wait=[Diagnostics.Stopwatch]::StartNew()
$notice=0
try{
 while($null -eq $lock){
  try{
   $lock=[IO.File]::Open($lockPath,'OpenOrCreate','ReadWrite','None')
  }catch{
   $cause=$_.Exception.GetBaseException()
   $code=$cause.HResult -band 65535
   if($cause -isnot [IO.IOException] -or $code -notin @(32,33,11)){throw}
   $seconds=[int][Math]::Floor($wait.Elapsed.TotalSeconds)
   if($seconds -ge 60){
    Write-Host 'Update skipped. Another process still holds the updater lock.' -ForegroundColor Yellow
    Write-Host 'Check the other updater window for a prompt. Let it finish or close it if stuck, then run UPDATE.cmd once.'
    Write-Host 'This copy did not change your installation.'
    $env:NYX_BUSY='1'
    return
   }
   if($seconds -ge $notice){
    Write-Host "Updater busy. Waiting for the other process to finish ($seconds of 60 seconds). Check the other window for prompts." -ForegroundColor Yellow
    $notice=$seconds+10
   }
   Start-Sleep -Milliseconds 500
  }
 }
 if($notice){Write-Host 'Lock released. Checking installed files now.'}
 RecoverUpdate
 Main
}finally{
 if($null -ne $lock){$lock.Dispose()}
 if(IsDir $stage){Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue}
}
