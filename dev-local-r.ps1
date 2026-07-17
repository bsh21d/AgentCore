#Requires -Version 5.1
<#
.SYNOPSIS
    Starts the AgentCore backend and frontend dev server locally.

.DESCRIPTION
    Validates AWS credentials, AWS CLI version, AgentCore region availability,
    Python, and Node.js, then installs dependencies and launches both the
    backend (strands_agent.py) and frontend (vite) as background jobs.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.NOTES
    Backend : http://localhost:8080
    Frontend: http://localhost:5173
    Stop with Ctrl+C.
#>

[CmdletBinding()]
param(
    [string]$MinAwsCliVersion = '2.31.13'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------

function Write-StepHeader {
    param(
        [Parameter(Mandatory)] [int]$StepNumber,
        [Parameter(Mandatory)] [int]$TotalSteps,
        [Parameter(Mandatory)] [string]$Title,
        [string]$Detail
    )
    Write-Host ""
    Write-Host "[$StepNumber/$TotalSteps] $Title..." -ForegroundColor Yellow
    if ($Detail) {
        Write-Host "      ($Detail)" -ForegroundColor Gray
    }
}

function Write-Success { param([string]$Message) Write-Host "      OK  $Message" -ForegroundColor Green }
function Write-Info    { param([string]$Message) Write-Host "      -   $Message" -ForegroundColor Gray }
function Write-WarningMsg { param([string]$Message) Write-Host "      !!  $Message" -ForegroundColor Yellow }
function Write-ErrorMsg   { param([string]$Message) Write-Host "      XX  $Message" -ForegroundColor Red }

function Exit-WithError {
    param([string]$Message)
    Write-ErrorMsg $Message
    exit 1
}

# ---------------------------------------------------------------------------
# Validation steps
# ---------------------------------------------------------------------------

function Test-AwsCredentials {
    Write-StepHeader -StepNumber 1 -TotalSteps 7 -Title 'Verifying AWS credentials' `
        -Detail 'Required for AWS service access when running the agent locally'

    if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
        Exit-WithError 'AWS CLI is not installed or not on PATH. Install it from https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html'
    }

    $rawIdentity = & aws sts get-caller-identity --output json 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-ErrorMsg 'AWS credentials are not configured or have expired.'
        Write-Host ""
        Write-Host 'Please configure AWS credentials using one of these methods:' -ForegroundColor Yellow
        Write-Host '  1. Run: aws configure' -ForegroundColor Cyan
        Write-Host '  2. Set environment variables: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY' -ForegroundColor Cyan
        Write-Host '  3. Use AWS SSO: aws sso login --profile <profile-name>' -ForegroundColor Cyan
        Write-Host ""
        Write-Host 'Details:' -ForegroundColor Gray
        Write-Host "  $rawIdentity" -ForegroundColor DarkGray
        exit 1
    }

    $identity = $null
    try {
        $identity = $rawIdentity | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Exit-WithError "Could not parse 'aws sts get-caller-identity' output as JSON: $($_.Exception.Message)"
    }

    if (-not $identity.Account -or -not $identity.Arn) {
        Exit-WithError 'AWS identity response is missing Account or Arn fields.'
    }

    Write-Success "Authenticated as: $($identity.Arn)"
    Write-Success "AWS Account: $($identity.Account)"
}

function Test-AwsCliVersionCompatible {
    param([Parameter(Mandatory)] [string]$MinVersion)

    Write-StepHeader -StepNumber 2 -TotalSteps 7 -Title 'Checking AWS CLI version' `
        -Detail 'Ensuring compatibility with the Bedrock service'

    $rawVersion = (& aws --version) 2>&1
    $pattern = 'aws-cli/(\d+)\.(\d+)\.(\d+)'
    $match = [regex]::Match($rawVersion, $pattern)

    if (-not $match.Success) {
        Write-WarningMsg 'Could not parse AWS CLI version, continuing anyway...'
        return
    }

    $current = [version]"$($match.Groups[1].Value).$($match.Groups[2].Value).$($match.Groups[3].Value)"
    $minimum = [version]$MinVersion

    Write-Info "Current version: aws-cli/$current"

    if ($current -lt $minimum) {
        Write-WarningMsg "AWS CLI version $MinVersion or later is recommended for Bedrock."
        Write-WarningMsg "Your current version: aws-cli/$current"
        Write-Info 'Consider upgrading: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html'
    }
    else {
        Write-Success 'AWS CLI version is compatible'
    }
}

function Test-AgentCoreRegionAvailability {
    Write-StepHeader -StepNumber 3 -TotalSteps 7 -Title 'Checking AgentCore availability in current region' `
        -Detail 'Verifying AgentCore service availability'

    $region = (& aws configure get region) 2>&1
    if ([string]::IsNullOrWhiteSpace($region) -or $LASTEXITCODE -ne 0) {
        Write-ErrorMsg 'No AWS region configured.'
        Write-Host ""
        Write-Host 'Please configure your AWS region using:' -ForegroundColor Yellow
        Write-Host '  aws configure set region <your-region>' -ForegroundColor Cyan
        Write-Host ""
        Write-Host 'For supported regions, see:' -ForegroundColor Gray
        Write-Host '  https://docs.aws.amazon.com/bedrock/latest/userguide/bedrock-regions.html' -ForegroundColor Gray
        exit 1
    }
    $region = $region.Trim()
    Write-Info "Target region: $region"

    $checkOutput = & aws bedrock-agentcore-control list-agent-runtimes --region $region --max-results 1 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-ErrorMsg "AgentCore is not available in region: $region"
        Write-Host ""
        Write-Host 'Error details:' -ForegroundColor Gray
        Write-Host "  $checkOutput" -ForegroundColor DarkGray
        Write-Host ""
        Write-Host 'For supported regions, see:' -ForegroundColor Gray
        Write-Host '  https://docs.aws.amazon.com/bedrock/latest/userguide/bedrock-regions.html' -ForegroundColor Gray
        exit 1
    }

    Write-Success "AgentCore is available in $region"
    return $region
}

function Test-PythonAvailable {
    Write-StepHeader -StepNumber 4 -TotalSteps 7 -Title 'Checking Python installation' `
        -Detail 'Required for running the agent locally'

    $pythonCmd = Get-Command python -ErrorAction SilentlyContinue
    if (-not $pythonCmd) {
        Write-ErrorMsg 'Python 3.8+ is required but not installed.'
        Write-Host ""
        Write-Host 'Please install Python 3.8 or later:' -ForegroundColor Yellow
        Write-Host '  https://www.python.org/downloads/' -ForegroundColor Cyan
        exit 1
    }

    $versionOutput = (& python --version) 2>&1
    Write-Success "$versionOutput"
    return $pythonCmd.Source
}

function Test-NodeAvailable {
    Write-StepHeader -StepNumber 5 -TotalSteps 7 -Title 'Checking Node.js installation' `
        -Detail 'Required for the frontend development server'

    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if (-not $nodeCmd) {
        Write-ErrorMsg 'Node.js 18+ is required but not installed.'
        Write-Host ""
        Write-Host 'Please install Node.js 18 or later:' -ForegroundColor Yellow
        Write-Host '  https://nodejs.org/en/download/' -ForegroundColor Cyan
        exit 1
    }

    $versionOutput = (& node --version) 2>&1
    Write-Success "Node.js $versionOutput"
}

# ---------------------------------------------------------------------------
# Dependency installation
# ---------------------------------------------------------------------------

function Install-AgentDependencies {
    param([Parameter(Mandatory)] [string]$AgentDir)

    $venvDir = Join-Path $AgentDir 'venv'
    $venvPython = Join-Path $venvDir (Join-Path 'Scripts' 'python.exe')
    $requirementsPath = Join-Path $AgentDir 'requirements.txt'

    if (-not (Test-Path $venvDir)) {
        Write-Info 'Creating Python virtual environment and installing dependencies...'
        Write-Info '(bedrock-agentcore for local HTTP server, strands-agents framework, boto3 for AWS)'

        # IMPORTANT: pipe native command output to Out-Host, not left bare.
        # Any uncaptured command output inside a function becomes part of
        # that function's *return value*, which would corrupt the
        # $venvPython string this function returns below.
        & python -m venv $venvDir | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Exit-WithError "Failed to create virtual environment at $venvDir"
        }

        if (-not (Test-Path $requirementsPath)) {
            Exit-WithError "requirements.txt not found at $requirementsPath"
        }

        & $venvPython -m pip install --upgrade pip | Out-Host
        & $venvPython -m pip install -r $requirementsPath | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Exit-WithError 'Failed to install agent dependencies.'
        }
    }
    else {
        Write-Info 'Virtual environment already exists'
    }

    if (-not (Test-Path $venvPython)) {
        Exit-WithError "Expected venv Python at $venvPython but it was not found."
    }

    return $venvPython
}

function Install-FrontendDependencies {
    param([Parameter(Mandatory)] [string]$FrontendDir)

    $nodeModulesDir = Join-Path $FrontendDir 'node_modules'

    if (-not (Test-Path $nodeModulesDir)) {
        Write-Info 'Installing frontend dependencies...'
        Push-Location $FrontendDir
        try {
            & npm install | Out-Host
            if ($LASTEXITCODE -ne 0) {
                Exit-WithError 'npm install failed for the frontend.'
            }
        }
        finally {
            Pop-Location
        }
    }
    else {
        Write-Info 'Frontend dependencies already installed'
    }
}

function Set-LocalFrontendEnv {
    param([Parameter(Mandatory)] [string]$FrontendDir)

    Write-Info 'Setting up local environment configuration...'

    $prodEnvPath = Join-Path $FrontendDir '.env.production.local'
    if (Test-Path $prodEnvPath) {
        Remove-Item $prodEnvPath -Force
    }

    $localEnvPath = Join-Path $FrontendDir '.env.local'
    $envContent = @(
        'VITE_LOCAL_DEV=true'
        'VITE_AGENT_RUNTIME_URL=/api'
    ) -join [Environment]::NewLine

    Set-Content -Path $localEnvPath -Value $envContent -Encoding UTF8
    Write-Success 'Created local development environment configuration'
}

# ---------------------------------------------------------------------------
# Service startup
# ---------------------------------------------------------------------------

function Start-BackendJob {
    param(
        [Parameter(Mandatory)] [string]$AgentDir,
        [Parameter(Mandatory)] [string]$VenvPython
    )

    $agentScript = Join-Path $AgentDir 'strands_agent.py'
    if (-not (Test-Path $agentScript)) {
        Exit-WithError "Agent entrypoint not found at $agentScript"
    }

    return Start-Job -Name 'AgentCoreBackend' -ScriptBlock {
        param($WorkDir, $PythonExe, $ScriptPath)
        Set-Location -Path $WorkDir
        $env:PYTHONIOENCODING = 'utf-8'
        & $PythonExe $ScriptPath
    } -ArgumentList $AgentDir, $VenvPython, $agentScript
}

function Start-FrontendJob {
    param([Parameter(Mandatory)] [string]$FrontendDir)

    return Start-Job -Name 'FrontendDevServer' -ScriptBlock {
        param($WorkDir)
        Set-Location -Path $WorkDir
        & npm run dev
    } -ArgumentList $FrontendDir
}

function Stop-DevJobs {
    param([Parameter(Mandatory)] [System.Management.Automation.Job[]]$Jobs)

    Write-Host ""
    Write-Host "Stopping services..." -ForegroundColor Red

    foreach ($job in $Jobs) {
        if ($null -ne $job) {
            Stop-Job -Job $job -ErrorAction SilentlyContinue | Out-Null
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue | Out-Null
        }
    }
}

function Watch-DevJobs {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Job]$BackendJob,
        [Parameter(Mandatory)] [System.Management.Automation.Job]$FrontendJob
    )

    while ($BackendJob.State -eq 'Running' -or $FrontendJob.State -eq 'Running') {
        Receive-Job -Job $BackendJob -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Host $_ -ForegroundColor Green
        }
        Receive-Job -Job $FrontendJob -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Host $_ -ForegroundColor Blue
        }
        Start-Sleep -Seconds 1
    }

    # Drain any remaining buffered output after jobs stop.
    Receive-Job -Job $BackendJob -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ -ForegroundColor Green }
    Receive-Job -Job $FrontendJob -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ -ForegroundColor Blue }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

function Main {
    Write-Host "=== Local Development Mode ===" -ForegroundColor Cyan

    # Resolve project root explicitly so background jobs don't depend on $PWD
    # at the moment they happen to start (avoids the $using:PWD race).
    $projectRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
    $agentDir = Join-Path $projectRoot 'agent'
    $frontendDir = Join-Path $projectRoot 'frontend'

    Test-AwsCredentials
    Test-AwsCliVersionCompatible -MinVersion $MinAwsCliVersion
    Test-AgentCoreRegionAvailability | Out-Null
    Test-PythonAvailable | Out-Null
    Test-NodeAvailable

    Write-StepHeader -StepNumber 6 -TotalSteps 7 -Title 'Installing dependencies'

    if (-not (Test-Path $agentDir)) {
        Exit-WithError "Agent directory not found at $agentDir"
    }
    if (-not (Test-Path $frontendDir)) {
        Exit-WithError "Frontend directory not found at $frontendDir"
    }

    $venvPython = Install-AgentDependencies -AgentDir $agentDir
    Install-FrontendDependencies -FrontendDir $frontendDir
    Set-LocalFrontendEnv -FrontendDir $frontendDir

    Write-StepHeader -StepNumber 7 -TotalSteps 7 -Title 'Starting local development services'

    Write-Host ""
    Write-Host "Backend will be available at:  http://localhost:8080" -ForegroundColor Cyan
    Write-Host "Frontend will be available at: http://localhost:5173" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Development Workflow:" -ForegroundColor Yellow
    Write-Host "  - Changes to frontend files -> immediate hot reload" -ForegroundColor Gray
    Write-Host "  - Changes to agent files    -> restart this script (Ctrl+C then re-run)" -ForegroundColor Gray
    Write-Host ""
    Write-Host "Press Ctrl+C to stop all services" -ForegroundColor Yellow

    Write-Host ""
    Write-Host "Starting AgentCore backend..." -ForegroundColor Blue
    $backendJob = Start-BackendJob -AgentDir $agentDir -VenvPython $venvPython

    Start-Sleep -Seconds 3

    Write-Host "Starting frontend dev server..." -ForegroundColor Magenta
    $frontendJob = Start-FrontendJob -FrontendDir $frontendDir

    $cleanupHandlerRegistered = $false
    try {
        $null = Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action {
            Stop-DevJobs -Jobs @($backendJob, $frontendJob)
        }
        $cleanupHandlerRegistered = $true

        Watch-DevJobs -BackendJob $backendJob -FrontendJob $frontendJob
    }
    finally {
        Stop-DevJobs -Jobs @($backendJob, $frontendJob)
        if ($cleanupHandlerRegistered) {
            Unregister-Event -SourceIdentifier PowerShell.Exiting -ErrorAction SilentlyContinue
        }
    }
}

Main