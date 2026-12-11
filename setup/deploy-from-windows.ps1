<#
.SYNOPSIS
Push the last commit of this repository to the ThinkPad and run its installer.
.DESCRIPTION
Run in an interactive PowerShell terminal: ssh and sudo may ask for passwords.
Only committed files are sent (git archive), so local config and keys never leave.
.EXAMPLE
.\setup\deploy-from-windows.ps1 -Relay user@thinkpad
#>
[CmdletBinding()]
param([string]$Relay = 'zwng@pwnbox-relay')
$ErrorActionPreference = 'Stop'
if ($Relay -notmatch '^([a-zA-Z0-9_.-]+@)?[a-zA-Z0-9_.-]+$') { throw 'Use [user@]hostname for -Relay.' }
$repo = Split-Path -Parent $PSScriptRoot
$archive = Join-Path ([IO.Path]::GetTempPath()) 'pwnbox-anywhere.tar.gz'
if (& git -C $repo status --porcelain) { Write-Warning 'Uncommitted changes are NOT deployed; commit them first.' }
& git -C $repo archive --format=tar.gz --prefix=pwnbox-anywhere/ -o $archive HEAD
if ($LASTEXITCODE -ne 0) { throw 'git archive failed.' }
try {
    & scp -o StrictHostKeyChecking=yes $archive "${Relay}:pwnbox-anywhere.tar.gz"
    if ($LASTEXITCODE -ne 0) { throw 'Upload failed; nothing was installed.' }
} finally { Remove-Item -LiteralPath $archive -ErrorAction SilentlyContinue }
# A scratch directory, removed after a successful install; a git clone on the ThinkPad is never touched.
# No double quotes inside: Windows PowerShell 5.1 drops them when calling ssh.exe.
$install = 'set -eu; src=$HOME/.cache/pwnbox-deploy; rm -rf -- $src; mkdir -p $src; ' +
    'tar -xzf $HOME/pwnbox-anywhere.tar.gz -C $src; rm -f $HOME/pwnbox-anywhere.tar.gz; ' +
    'bash $src/pwnbox-anywhere/setup/setup-thinkpad.sh; rm -rf -- $src'
& ssh -t -o StrictHostKeyChecking=yes $Relay $install
if ($LASTEXITCODE -ne 0) { throw 'Update incomplete; review the output above. No power command was sent.' }
