@echo off
rem Runs ./dt with the bash of Git for Windows, for PowerShell and cmd. In PowerShell, quote every
rem argument that contains a comma, as PowerShell would split it:
rem   .\dt.cmd up ENV=alice 'CIDRS=203.0.113.0/24,198.51.100.7/32'
rem TODO(verify): not yet run on Windows (README, Verification notes).
setlocal
set "DT_BASH=%ProgramFiles%\Git\bin\bash.exe"
if not exist "%DT_BASH%" set "DT_BASH=%LocalAppData%\Programs\Git\bin\bash.exe"
if not exist "%DT_BASH%" (
  echo error: bash.exe of Git for Windows not found. Install Git for Windows, or use Git Bash or WSL. 1>&2
  exit /b 1
)
rem Forward slashes: bash takes the directory of the script from this path.
set "DT_SCRIPT=%~dp0dt"
set "DT_SCRIPT=%DT_SCRIPT:\=/%"
"%DT_BASH%" "%DT_SCRIPT%" %*
exit /b %ERRORLEVEL%
