@echo off
rem Builds tools\release\sdmp_lan.dll (Visual Studio 2022, x64, no runtime needed)
for /d %%d in ("%ProgramFiles%\Microsoft Visual Studio\2022\*") do if exist "%%~d\VC\Auxiliary\Build\vcvars64.bat" set "VCV=%%~d\VC\Auxiliary\Build\vcvars64.bat"
call "%VCV%" >nul || exit /b 1
cd /d "%~dp0"
if not exist ..\dist mkdir ..\dist
cl /nologo /W4 /O2 /MT /LD /D_WINSOCK_DEPRECATED_NO_WARNINGS sdmp_lan.c /Fo..\dist\sdmp_lan.obj /Fe..\dist\sdmp_lan.dll /link ws2_32.lib iphlpapi.lib user32.lib || exit /b 1
copy /y ..\dist\sdmp_lan.dll ..\tools\release\sdmp_lan.dll >nul
