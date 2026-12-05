@REM ----------------------------------------------------------------------------
@REM Maven Wrapper Batch Script for Windows
@REM ----------------------------------------------------------------------------
@echo off
setlocal

set "DIR=%~dp0"
set "MAVEN_VERSION=3.9.9"
set "MAVEN_HOME=%DIR%.mvn\wrapper\apache-maven-%MAVEN_VERSION%"

if not defined MAVEN_OPTS (
    set "MAVEN_OPTS=-Djava.net.preferIPv4Stack=true"
) else (
    set "MAVEN_OPTS=%MAVEN_OPTS% -Djava.net.preferIPv4Stack=true"
)

if exist "%MAVEN_HOME%\bin\mvn.cmd" (
    goto :runMaven
)

echo [INFO] Maven not found. Downloading Apache Maven %MAVEN_VERSION%...
if not exist "%DIR%.mvn\wrapper" mkdir "%DIR%.mvn\wrapper"

powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference = 'Stop'; $zip = Join-Path '%DIR%' '.mvn\wrapper\maven.zip'; $dest = Join-Path '%DIR%' '.mvn\wrapper'; $url = 'https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/%MAVEN_VERSION%/apache-maven-%MAVEN_VERSION%-bin.zip'; [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; Write-Host 'Downloading Maven from' $url; Invoke-WebRequest -Uri $url -OutFile $zip; Write-Host 'Extracting Maven...'; Expand-Archive -Path $zip -DestinationPath $dest -Force; Remove-Item $zip -Force"

:runMaven
"%MAVEN_HOME%\bin\mvn.cmd" %*
