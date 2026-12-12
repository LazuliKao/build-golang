# Build Golang from Source
# This script automates the process of cloning Go source and building it

param(
    [string]$GoVersion = "",
    [string]$SourceDir = "golang_src",
    [string]$BootstrapDir = "go-bootstrap",
    [string]$OutputDir = "go-build",
    [string[]]$Platforms = @("windows", "linux")
)

$ErrorActionPreference = "Stop"

function Write-Step {
    param([string]$Message)
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Write-Success {
    param([string]$Message)
    Write-Host "✓ $Message" -ForegroundColor Green
}

function Write-Error {
    param([string]$Message)
    Write-Host "✗ $Message" -ForegroundColor Red
}

# Clean up hanging processes in current directory
function Stop-HangingProcesses {
    Write-Step "Cleaning up hanging processes..."
    
    $currentDir = $PSScriptRoot
    $processesToKill = @()
    
    # Define process names to look for (common build-related processes)
    $targetProcessNames = @("compile", "link", "asm", "cgo", "go", "make")
    
    # Method 1: Find processes by name
    foreach ($procName in $targetProcessNames) {
        $procs = Get-Process -Name $procName -ErrorAction SilentlyContinue
        if ($procs) {
            foreach ($proc in $procs) {
                # Try to get the path and check if it's in current directory
                try {
                    if ($proc.Path -and ($proc.Path -like "$currentDir*")) {
                        $processesToKill += $proc
                    } elseif (-not $proc.Path) {
                        # If we can't get path, include it anyway (likely hanging)
                        $processesToKill += $proc
                    }
                } catch {
                    # If we can't access path, assume it might be hanging
                    $processesToKill += $proc
                }
            }
        }
    }
    
    # Method 2: Use WMI to find processes with working directory in current path
    try {
        $wmiProcesses = Get-WmiObject Win32_Process | Where-Object {
            $_.ExecutablePath -like "$currentDir*" -or
            $_.CommandLine -like "*$currentDir*"
        }
        
        foreach ($wmiProc in $wmiProcesses) {
            # Check if not already in list
            if ($processesToKill.Id -notcontains $wmiProc.ProcessId) {
                $proc = Get-Process -Id $wmiProc.ProcessId -ErrorAction SilentlyContinue
                if ($proc) {
                    $processesToKill += $proc
                }
            }
        }
    } catch {
        Write-Host "Note: WMI query failed, using process name matching only" -ForegroundColor Yellow
    }
    
    # Remove duplicates
    $processesToKill = $processesToKill | Sort-Object -Property Id -Unique
    
    if ($processesToKill.Count -eq 0) {
        Write-Success "No hanging processes found"
        return
    }
    
    Write-Host "Found $($processesToKill.Count) process(es) to terminate:"
    foreach ($proc in $processesToKill) {
        $pathInfo = if ($proc.Path) { "at $($proc.Path)" } else { "(path unavailable)" }
        Write-Host "  - $($proc.Name) (PID: $($proc.Id)) $pathInfo"
    }
    
    # Terminate processes
    $killedCount = 0
    foreach ($proc in $processesToKill) {
        try {
            Write-Host "Terminating $($proc.Name) (PID: $($proc.Id))..."
            Stop-Process -Id $proc.Id -Force -ErrorAction Stop
            $killedCount++
            Write-Success "Terminated $($proc.Name)"
        } catch {
            Write-Host "Warning: Failed to terminate $($proc.Name): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    
    # Wait a moment for processes to fully terminate
    Start-Sleep -Milliseconds 1000
    Write-Success "Process cleanup completed ($killedCount/$($processesToKill.Count) terminated)"
}

# Remove directory with retry mechanism for locked files
function Remove-DirectoryWithRetry {
    param(
        [string]$Path,
        [int]$MaxRetries = 5,
        [int]$RetryDelaySeconds = 2
    )
    
    if (-not (Test-Path $Path)) {
        return $true
    }
    
    $retryCount = 0
    while ($retryCount -lt $MaxRetries) {
        try {
            # Method 1: Try direct removal first
            Remove-Item $Path -Recurse -Force -ErrorAction Stop
            return $true
        } catch {
            $retryCount++
            Write-Host "Removal failed (attempt $retryCount/$MaxRetries): $($_.Exception.Message)" -ForegroundColor Yellow
            
            if ($retryCount -lt $MaxRetries) {
                # Method 2: Kill processes locking files
                try {
                    $processes = Get-Process | Where-Object { 
                        $_.Path -and $_.Path -like "$Path*" 
                    }
                    foreach ($proc in $processes) {
                        Write-Host "Terminating: $($proc.Name) (PID: $($proc.Id))"
                        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                    }
                } catch { }
                
                Start-Sleep -Seconds $RetryDelaySeconds
                
                # Method 3: Use robocopy to purge (more aggressive)
                if ($retryCount -ge 2) {
                    Write-Host "Trying robocopy purge method..." -ForegroundColor Yellow
                    $emptyDir = Join-Path $env:TEMP "empty_$(Get-Random)"
                    New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null
                    
                    # Use robocopy to mirror empty directory (effectively deletes everything)
                    robocopy $emptyDir $Path /MIR /R:0 /W:0 /NFL /NDL /NP /NJS /NJH | Out-Null
                    
                    Remove-Item $emptyDir -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 500
                    
                    # Try to remove the now-empty directory
                    try {
                        Remove-Item $Path -Force -ErrorAction Stop
                        return $true
                    } catch {
                        Write-Host "Robocopy purge partially succeeded, retrying..." -ForegroundColor Yellow
                    }
                }
            } else {
                throw "Failed to remove directory after $MaxRetries attempts: $($_.Exception.Message)"
            }
        }
    }
    return $false
}

# Check if Git is installed
function Test-Git {
    try {
        git --version | Out-Null
        return $true
    } catch {
        return $false
    }
}

# Get latest stable Go version
function Get-LatestStableVersion {
    Write-Host "Fetching latest stable Go version..."
    $versionContent = (Invoke-WebRequest -Uri "https://go.dev/VERSION?m=text" -UseBasicParsing).Content.Trim()
    # Extract just the version (e.g., "go1.21.5" from the first line)
    $latestVersion = $versionContent -split "`n" | Select-Object -First 1
    $latestVersion = $latestVersion.Trim()
    Write-Host "Latest stable version: $latestVersion"
    return $latestVersion
}

# Download and extract bootstrap Go
function Get-BootstrapGo {
    Write-Step "Downloading bootstrap Go runtime..."
    
    $bootstrapExe = if ($IsWindows) { 'go/bin/go.exe' } else { 'go/bin/go' }
    if (Test-Path (Join-Path $BootstrapDir $bootstrapExe)) {
        Write-Success "Bootstrap Go already exists at $BootstrapDir"
        return
    }
    if (Test-Path $BootstrapDir) { Remove-Item $BootstrapDir -Recurse -Force }

    $arch = Get-HostArchitecture
    $os = if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'darwin' } elseif ($IsLinux) { 'linux' } else { throw 'Unsupported host OS' }
    
    # Get latest stable version
    $latestVersion = Get-LatestStableVersion
    
    $extension = if ($IsWindows) { 'zip' } else { 'tar.gz' }
    $downloadUrl = "https://go.dev/dl/$latestVersion.$os-$arch.$extension"
    $archivePath = Join-Path $PSScriptRoot "go-bootstrap.$extension"
    
    Write-Host "Downloading from: $downloadUrl"
    Invoke-WebRequest -Uri $downloadUrl -OutFile $archivePath -UseBasicParsing
    
    Write-Host "Extracting to: $BootstrapDir"
    if ($IsWindows) {
        Expand-Archive -Path $archivePath -DestinationPath $BootstrapDir -Force
    } else {
        New-Item -ItemType Directory -Path $BootstrapDir -Force | Out-Null
        tar -xzf $archivePath -C $BootstrapDir
        if ($LASTEXITCODE -ne 0) { throw "Bootstrap extraction failed with exit code $LASTEXITCODE" }
    }
    
    Remove-Item $archivePath -Force
    Write-Success "Bootstrap Go downloaded and extracted"
}

# Clone Go source repository
function Get-GoSource {
    param([string]$Version)
    
    Write-Step "Cloning Go source repository..."
    
    if (Test-Path $SourceDir) {
        Write-Host "Source directory exists, pulling latest changes..."
        Push-Location $SourceDir
        
        # Reset to HEAD to remove any previous changes
        Write-Host "Resetting source to HEAD to remove previous changes..."
        git reset --hard HEAD
        git clean -fd
        Write-Success "Source code reset to clean state"
        try {
            git fetch origin
            git checkout $Version
            if ($Version -ne "master") {
                git pull origin $Version
            }
        } finally {
            Pop-Location
        }
        Write-Success "Go source updated to $Version"
    } else {
        Write-Host "Cloning Go repository (version: $Version)..."
        git clone --depth 1 --branch $Version https://go.googlesource.com/go $SourceDir
        if ($LASTEXITCODE -ne 0) { throw "Go source clone failed with exit code $LASTEXITCODE" }
        # git clone --branch $Version https://go.googlesource.com/go $SourceDir
        Write-Success "Go source cloned (version: $Version)"
    }
}

# Apply PR patch to Go source
function Apply-PRPatch {
    param([int]$PRNumber)
    
    Write-Step "Applying PR #$PRNumber patch..."
    
    $patchUrl = "https://github.com/golang/go/pull/$PRNumber.patch"
    $patchPath = Join-Path $PSScriptRoot "pr-$PRNumber.patch"
    
    try {
        Write-Host "Downloading patch from: $patchUrl"
        Invoke-WebRequest -Uri $patchUrl -OutFile $patchPath -UseBasicParsing
        
        Push-Location $SourceDir
        try {
            Write-Host "Applying patch to source..."
            
            # Use --reject to keep successful changes even if some hunks fail
            # Failed hunks will be saved as .rej files
            git apply --reject --whitespace=nowarn $patchPath
            $exitCode = $LASTEXITCODE
            
            if ($exitCode -ne 0) {
                Write-Host "`nPatch partially applied (exit code: $exitCode)" -ForegroundColor Yellow
                
                # Count .rej files to see what failed
                $rejFiles = Get-ChildItem -Path . -Filter "*.rej" -Recurse -ErrorAction SilentlyContinue
                if ($rejFiles) {
                    Write-Host "Failed to apply $($rejFiles.Count) hunk(s) - saved as .rej files" -ForegroundColor Yellow
                    Write-Host "This is expected for architecture-specific code (s390x, etc.)" -ForegroundColor Yellow
                }
                
                Write-Host "Successfully applied changes have been kept." -ForegroundColor Green
                Write-Host "Continuing with build..." -ForegroundColor Cyan
            } else {
                Write-Success "PR #$PRNumber patch applied successfully"
            }
        } finally {
            Pop-Location
        }
    } finally {
        # Clean up patch file
        if (Test-Path $patchPath) {
            Remove-Item $patchPath -Force
        }
    }
}

# Apply local patch from a file
function Apply-LocalPatch {
    param(
        [Parameter(Mandatory=$true)][string]$PatchFile,
        [switch]$RemoveAfter = $false
    )

    Write-Step "Applying local patch: $PatchFile"

    if (-not (Test-Path $PatchFile)) {
        throw "Patch file not found: $PatchFile"
    }

    $patchPath = (Resolve-Path $PatchFile).Path

    Push-Location $SourceDir
    try {
        Write-Host "Applying patch to source..."

        # A partially applied patch still builds, which silently produces a
        # broken toolchain, so require a clean apply.
        git apply --check --whitespace=nowarn $patchPath
        if ($LASTEXITCODE -ne 0) {
            throw "Patch does not apply cleanly to ${SourceDir}: $PatchFile"
        }

        git apply --whitespace=nowarn $patchPath
        if ($LASTEXITCODE -ne 0) {
            throw "git apply failed for $PatchFile (exit code $LASTEXITCODE)"
        }

        Write-Success "Local patch applied successfully"
    } finally {
        Pop-Location
    }

    if ($RemoveAfter -and (Test-Path $patchPath)) {
        try {
            Remove-Item $patchPath -Force
            Write-Host "Removed patch file: $patchPath" -ForegroundColor Cyan
        } catch {
            Write-Host "Warning: Failed to remove patch file: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

# Build Go from source
function Build-Go {
    param(
        [string]$OS = "windows",
        [string]$Arch = "amd64",
        [string]$SourceDirectory = $SourceDir
    )
    
    Write-Step "Building Go for $OS/$Arch..."
    
    $srcPath = Join-Path $SourceDirectory "src"
    
    if (-not (Test-Path $srcPath)) {
        throw "Source directory not found: $srcPath"
    }
    
    # Set environment variables
    $env:GOROOT_BOOTSTRAP = (Resolve-Path (Join-Path $BootstrapDir "go")).Path
    $env:GOROOT = (Resolve-Path $SourceDirectory).Path
    $env:GOOS = $OS
    $env:GOARCH = $Arch
    
    Write-Host "GOROOT_BOOTSTRAP: $env:GOROOT_BOOTSTRAP"
    Write-Host "GOROOT: $env:GOROOT"
    Write-Host "GOOS: $env:GOOS"
    Write-Host "GOARCH: $env:GOARCH"
    
    Push-Location $srcPath
    try {
        # Run the build script based on target OS
        if ($OS -eq "windows") {
            if (Test-Path ".\make.bat") {
                Write-Host "Running make.bat for Windows..."
                cmd /c "make.bat"
                if ($LASTEXITCODE -ne 0) {
                    throw "Build failed with exit code $LASTEXITCODE"
                }
            } else {
                throw "make.bat not found in $srcPath"
            }
        } elseif ($OS -eq "linux" -or $OS -eq "darwin") {
            # For Linux and Darwin (macOS)
            if ($IsWindows -or $PSVersionTable.Platform -eq "Win32NT") {
                # Cross-compiling from Windows - use make.bat with GOOS/GOARCH
                # make.bat will use gcc/mingw to cross-compile
                if (Test-Path ".\make.bat") {
                    Write-Host "Running make.bat for cross-compilation to $OS (from Windows)..."
                    cmd /c "make.bat"
                    if ($LASTEXITCODE -ne 0) {
                        throw "Build failed with exit code $LASTEXITCODE"
                    }
                } else {
                    throw "make.bat not found in $srcPath"
                }
            } else {
                # Running natively on Unix (macOS/Linux)
                if (Test-Path ".\make.bash") {
                    Write-Host "Running make.bash for $OS (native build)..."
                    bash make.bash
                    if ($LASTEXITCODE -ne 0) {
                        throw "Build failed with exit code $LASTEXITCODE"
                    }
                } else {
                    throw "make.bash not found in $srcPath"
                }
            }
        }
    } finally {
        Pop-Location
    }
    
    Write-Success "Go built successfully for $OS/$Arch"
}

# Copy built Go to output directory
function Copy-GoOutput {
    param(
        [string]$OS = "windows",
        [string]$Arch = "amd64",
        [string]$SourceDirectory = $SourceDir,
        [string]$DestinationDirectory = $OutputDir
    )
    
    Write-Step "Copying built Go to output directory..."
    
    $platformOutputDir = "$DestinationDirectory-$OS-$Arch"
    
    if (-not $IsWindows) {
        if (Test-Path $platformOutputDir) { Remove-Item $platformOutputDir -Recurse -Force }
        New-Item -ItemType Directory -Path $platformOutputDir -Force | Out-Null
        rsync -a --exclude=.git "$SourceDirectory/" "$platformOutputDir/"
        if ($LASTEXITCODE -ne 0) { throw "rsync failed with exit code $LASTEXITCODE" }
    } else {
        # Robocopy mirrors the source and excludes the repository metadata.
        Write-Host "Using robocopy to mirror source (excluding .git)..."
        $robocopyResult = robocopy $SourceDirectory $platformOutputDir /MIR /XD ".git" /R:1 /W:1 /NFL /NDL /NP
        # Robocopy exit codes 0-7 indicate success.
        if ($LASTEXITCODE -le 7) {
            Write-Success "Go ($OS/$Arch) copied to $platformOutputDir (excluded .git)"
        } else {
            throw "Robocopy failed with exit code $LASTEXITCODE"
        }
    }
    
    # Post-process for non-Windows builds
    if ($OS -eq "linux" -or $OS -eq "darwin") {
        Write-Step "Post-processing $OS build..."
        
        $binDir = Join-Path $platformOutputDir "bin"
        $platformBinDir = Join-Path $binDir "${OS}_${Arch}"
        
        # Remove Windows executables from bin/
        $windowsExes = Get-ChildItem -Path $binDir -Filter "*.exe" -ErrorAction SilentlyContinue
        foreach ($exe in $windowsExes) {
            Write-Host "Removing Windows executable: $($exe.Name)"
            Remove-Item $exe.FullName -Force
        }
        
        # Move platform-specific binaries from bin/os_arch/ to bin/
        if (Test-Path $platformBinDir) {
            $binaries = Get-ChildItem -Path $platformBinDir -File
            foreach ($binary in $binaries) {
                $destPath = Join-Path $binDir $binary.Name
                Write-Host "Moving $($binary.Name) to bin/"
                Move-Item $binary.FullName $destPath -Force
            }
            
            # Remove the now-empty platform subdirectory
            Remove-Item $platformBinDir -Force
            Write-Success "$OS binaries moved to bin/ and platform subdirectory removed"
        }

        # Remove Windows toolchain binaries from package
        $windowsToolDir = Join-Path $platformOutputDir "pkg/tool/windows_amd64"
        if (Test-Path $windowsToolDir) {
            Write-Host "Removing Windows toolchain from $OS package: $windowsToolDir"
            Remove-Item $windowsToolDir -Recurse -Force
            Write-Success "Removed pkg/tool/windows_amd64 from $OS package"
        }
    }
    
    return $platformOutputDir
}

# Verify the build
function Test-GoBuild {
    param(
        [string]$OS = "windows",
        [string]$Arch = "amd64",
        [string]$OutputDirectory = $OutputDir
    )
    
    Write-Step "Verifying Go build for $OS/$Arch..."
    
    $platformOutputDir = "$OutputDirectory-$OS-$Arch"
    
    if ($OS -eq "windows") {
        $goExe = Join-Path $platformOutputDir "bin\go.exe"
    } else {
        $goExe = Join-Path $platformOutputDir "bin\go"
    }
    
    if (-not (Test-Path $goExe)) {
        throw "Go executable not found: $goExe"
    }
    
    if (($OS -eq 'windows' -and $IsWindows) -or ($OS -eq 'darwin' -and $IsMacOS) -or ($OS -eq 'linux' -and $IsLinux)) {
        $version = & $goExe version
        if ($LASTEXITCODE -ne 0) { throw "Go version check failed with exit code $LASTEXITCODE" }
        Write-Host "Built version: $version"
    } else {
        Write-Host "Cross-compiled for $OS/$Arch (executable exists at: $goExe)"
    }
    
    Write-Success "Build verification passed for $OS/$Arch"
}

# Package Go into a zip file
function Package-Go {
    param(
        [string]$Version,
        [string]$OS = "windows",
        [string]$Architecture,
        [string]$OutputDirectory = $OutputDir
    )
    
    Write-Step "Packaging Go binary for $OS/$Architecture..."
    
    # Extract version number (remove "go" prefix)
    $versionNumber = $Version -replace "^go", ""
    
    $zipFileName = "go$versionNumber.$OS-$Architecture.zip"
    $tarFileName = "go$versionNumber.$OS-$Architecture.tar.gz"
    $zipPath = Join-Path $PSScriptRoot $zipFileName
    $tarPath = Join-Path $PSScriptRoot $tarFileName
    
    $platformOutputDir = "$OutputDirectory-$OS-$Architecture"
    
    if ($OS -ne 'windows' -and -not $IsWindows) {
        if (Test-Path $tarPath) { Remove-Item $tarPath -Force }
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) "go-package-$([guid]::NewGuid())"
        try {
            New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
            /bin/cp -R $platformOutputDir (Join-Path $tempDir 'go')
            if ($LASTEXITCODE -ne 0) { throw "Package copy failed with exit code $LASTEXITCODE" }
            tar -czf $tarPath -C $tempDir go
            if ($LASTEXITCODE -ne 0) { throw "Package creation failed with exit code $LASTEXITCODE" }
            Write-Success "Go packaged successfully: $tarFileName"
        } finally {
            if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force }
        }
    } elseif ($OS -eq "linux") {
        if (Test-Path $tarPath) { Remove-Item $tarPath -Force }
        Write-Host "Creating tar.gz file: $tarFileName"
        
        # Create temporary 'go' directory structure for tar
        $tempDir = Join-Path $env:TEMP "go-package-$(Get-Random)"
        $tempGoDir = Join-Path $tempDir "go"
        
        try {
            New-Item -ItemType Directory -Path $tempGoDir -Force | Out-Null
            
            # Copy contents to temp 'go' directory
            robocopy $platformOutputDir $tempGoDir /E /R:1 /W:1 /NFL /NDL /NP | Out-Null
            
            $pythonCmd = $null
            foreach ($p in @("python","python3","py")) {
                try { 
                    $null = Get-Command $p -ErrorAction Stop
                    $pythonCmd = $p
                    break 
                } catch {}
            }
            
            if (-not $pythonCmd) {
                throw "Python not found. Python is required to create tar.gz with proper permissions."
            }
            
            $createTarScript = Join-Path $PSScriptRoot "scripts\create_tar.py"
            if (-not (Test-Path $createTarScript)) {
                throw "create_tar.py script not found: $createTarScript"
            }
            
            Write-Host "Creating tar.gz with Python..."
            & $pythonCmd $createTarScript $tempGoDir $tarPath
            
            if ($LASTEXITCODE -ne 0) {
                throw "Python tar creation failed with exit code $LASTEXITCODE"
            }
            
            if (-not (Test-Path $tarPath)) {
                throw "tar.gz file was not created: $tarPath"
            }
            
            $tarSize = (Get-Item $tarPath).Length / 1MB
            Write-Success "Go packaged successfully: $tarFileName (Size: $([math]::Round($tarSize, 2)) MB)"
            Write-Host "Location: $tarPath"
        } finally {
            # Clean up temp directory
            if (Test-Path $tempDir) {
                Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    } else {
        if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
        Write-Host "Creating zip file: $zipFileName"
        
        # Create temporary 'go' directory structure for zip
        $tempDir = Join-Path $env:TEMP "go-package-$(Get-Random)"
        $tempGoDir = Join-Path $tempDir "go"
        
        try {
            New-Item -ItemType Directory -Path $tempGoDir -Force | Out-Null
            
            # Copy contents to temp 'go' directory
            robocopy $platformOutputDir $tempGoDir /E /R:1 /W:1 /NFL /NDL /NP | Out-Null
            
            # Create zip from temp directory
            Compress-Archive -Path $tempGoDir -DestinationPath $zipPath -Force
            
            # Verify zip was created successfully
            if (-not (Test-Path $zipPath)) { 
                throw "Failed to create zip file: $zipPath" 
            }
            
            $zipFileInfo = Get-Item $zipPath
            if ($zipFileInfo.Length -eq 0) {
                throw "zip file is empty (0 bytes)"
            }
            
            # Minimum expected size: 50MB
            $minSizeMB = 50
            $zipSizeMB = $zipFileInfo.Length / 1MB
            if ($zipSizeMB -lt $minSizeMB) {
                throw "zip file is too small ($([math]::Round($zipSizeMB, 2)) MB). Expected at least $minSizeMB MB"
            }
            
            Write-Success "Go packaged successfully: $zipFileName (Size: $([math]::Round($zipSizeMB, 2)) MB)"
            Write-Host "Location: $zipPath"
            
        } catch {
            Write-Host "Error during packaging: $($_.Exception.Message)" -ForegroundColor Red
            
            # Clean up failed zip file
            if (Test-Path $zipPath) {
                $failedSize = (Get-Item $zipPath).Length
                if ($failedSize -eq 0) {
                    Write-Host "Removing corrupted 0-byte zip file" -ForegroundColor Yellow
                    Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
                }
            }
            
            throw
        } finally {
            # Clean up temp directory
            if (Test-Path $tempDir) {
                Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Get-HostArchitecture {
    switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()) {
        'X64' { return 'amd64' }
        'X86' { return '386' }
        'Arm64' { return 'arm64' }
        default { throw 'Unsupported host architecture' }
    }
}

# Main execution
try {
    Write-Host @"
╔════════════════════════════════════════╗
║   Go Build Script for Windows          ║
╚════════════════════════════════════════╝
"@ -ForegroundColor Yellow

    # Clean up any hanging processes before starting
    # Stop-HangingProcesses

    # Determine version to build
    if ([string]::IsNullOrEmpty($GoVersion)) {
        $GoVersion = Get-LatestStableVersion
        Write-Host "Auto-detected version: $GoVersion" -ForegroundColor Cyan
    }

    # Detect architecture
    $arch = Get-HostArchitecture

    Write-Host "Configuration:"
    Write-Host "  Go Version: $GoVersion"
    Write-Host "  Architecture: $arch"
    Write-Host "  Source Dir: $SourceDir"
    Write-Host "  Bootstrap Dir: $BootstrapDir"
    Write-Host "  Platforms: $($Platforms -join ', ')"
    
    # Check prerequisites
    if (-not (Test-Git)) {
        Write-Error "Git is not installed or not in PATH"
        exit 1
    }
    
    # Execute build steps (clone and bootstrap once)
    Get-BootstrapGo
    Get-GoSource -Version $GoVersion
    # Apply-PRPatch -PRNumber 75048
    # Apply-PRPatch -PRNumber 69325
    # Apply-LocalPatch -PatchFile "b5154bd2ca19f98c7580e41eb4fc00113c79be1a.patch"
    Apply-LocalPatch -PatchFile "75048.patch"
    
    # Build and package for each platform
    foreach ($platform in $Platforms) {
        if ($platform -eq "windows") {
            Build-Go -OS "windows" -Arch $arch -SourceDirectory $SourceDir
            $outputPath = Copy-GoOutput -OS "windows" -Arch $arch -SourceDirectory $SourceDir -DestinationDirectory $OutputDir
            Test-GoBuild -OS "windows" -Arch $arch -OutputDirectory $OutputDir
            Package-Go -Version $GoVersion -OS "windows" -Architecture $arch -OutputDirectory $OutputDir
        } elseif ($platform -eq "linux") {
            Build-Go -OS "linux" -Arch $arch -SourceDirectory $SourceDir
            $outputPath = Copy-GoOutput -OS "linux" -Arch $arch -SourceDirectory $SourceDir -DestinationDirectory $OutputDir
            Test-GoBuild -OS "linux" -Arch $arch -OutputDirectory $OutputDir
            Package-Go -Version $GoVersion -OS "linux" -Architecture $arch -OutputDirectory $OutputDir
        } elseif ($platform -eq "darwin") {
            Build-Go -OS "darwin" -Arch $arch -SourceDirectory $SourceDir
            $outputPath = Copy-GoOutput -OS "darwin" -Arch $arch -SourceDirectory $SourceDir -DestinationDirectory $OutputDir
            Test-GoBuild -OS "darwin" -Arch $arch -OutputDirectory $OutputDir
            Package-Go -Version $GoVersion -OS "darwin" -Architecture $arch -OutputDirectory $OutputDir
        }
    }
    
    Write-Host "`n╔════════════════════════════════════════╗" -ForegroundColor Green
    Write-Host "║   Build completed successfully!        ║" -ForegroundColor Green
    Write-Host "╚════════════════════════════════════════╝" -ForegroundColor Green
    Write-Host "`nBuilt packages:" -ForegroundColor Cyan
    foreach ($platform in $Platforms) {
        $extension = if ($platform -eq 'linux' -or ($platform -eq 'darwin' -and -not $IsWindows)) { 'tar.gz' } else { 'zip' }
        Write-Host "  ✓ go$($GoVersion -replace '^go', '').$platform-$arch.$extension" -ForegroundColor Green
    }
    $global:LASTEXITCODE = 0
    
} catch {
    Write-Host "`n╔════════════════════════════════════════╗" -ForegroundColor Red
    Write-Host "║   Build failed!                        ║" -ForegroundColor Red
    Write-Host "╚════════════════════════════════════════╝" -ForegroundColor Red
    Write-Error $_.Exception.Message
    exit 1
}
