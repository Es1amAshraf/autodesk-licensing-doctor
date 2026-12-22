<#
    AdskDoctor.Tests.ps1
    ---------------------------------------------------------------------------
    Guards the promises the toolkit makes to a reseller's machine:

      1. PREVIEW really changes nothing      (read-only by default)
      2. The backup is a complete safety net (manifest + runnable UNDO.ps1)
      3. UNDO.ps1 really rolls back
      4. The diagnostic stays read-only, produces a valid report and reports
         the licensing sections it claims to
      5. An old AdskLicensing build is flagged (the cracked-install case)
      6. The two field bugs that reached users cannot come back
      7. License mode lists the registered products and previews / applies a
         license-type switch through the official helper (stub-tested)

    The toolkit itself ships as Windows PowerShell 5.1, so every script under
    test is launched with powershell.exe even when Pester runs on PowerShell 7.

    Run:  Invoke-Pester ./tests
#>

BeforeAll {
    $script:Root  = Split-Path -Parent $PSScriptRoot
    $script:PsExe = 'powershell'
    $script:Tmp   = Join-Path $env:TEMP ('adskdoctor-tests-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $script:Tmp | Out-Null

    $script:Hosts     = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
    $script:HostsHash = (Get-FileHash -LiteralPath $script:Hosts -Algorithm SHA256).Hash

    # Some checks need an elevated shell (Program Files, ProgramData, hosts).
    # CI runs as administrator; a developer shell may not, so those steps skip.
    $script:IsAdmin = (New-Object Security.Principal.WindowsPrincipal(
        [Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)

    # the fake licensing stack this suite may create (removed again in AfterAll)
    $script:CommonFiles = Join-Path ${env:ProgramFiles(x86)} 'Common Files\Autodesk Shared'
    $script:FakeLic     = Join-Path $script:CommonFiles 'AdskLicensing'
    $script:FakeLicMade = $false

    function Invoke-ToolScript {
        param([string]$Name, [string[]]$Arguments = @())
        $path = Join-Path $script:Root $Name
        & $script:PsExe -NoProfile -ExecutionPolicy Bypass -File $path @Arguments 2>&1 | Out-String
    }

    function Get-HostsHash { (Get-FileHash -LiteralPath $script:Hosts -Algorithm SHA256).Hash }
    function Get-HostsText { Get-Content -LiteralPath $script:Hosts -Raw }

    # The action scripts write an operation log on every run; the suite turns
    # that off for everything it launches (the logging test flips it back on).
    $env:ADSKDOCTOR_NOLOG = '1'
}

AfterAll {
    Remove-Item Env:\ADSKDOCTOR_NOLOG -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $script:Tmp -Recurse -Force -ErrorAction SilentlyContinue
    if ($script:FakeLicMade) {
        Remove-Item -LiteralPath $script:FakeLic -Recurse -Force -ErrorAction SilentlyContinue
        # only remove the parents if we left them behind empty
        foreach ($p in @($script:CommonFiles, (Split-Path -Parent $script:CommonFiles))) {
            if ((Test-Path -LiteralPath $p) -and -not (Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

Describe 'Preview mode' {
    It 'Clean.ps1 without -Apply does not change the machine' {
        # A leftover folder that a cleanup would normally delete. Only an
        # elevated shell may create one under ProgramData.
        $marker = Join-Path $env:ProgramData 'FLEXnet\adskdoctor-preview-marker.txt'
        $markerMade = $false
        if ($script:IsAdmin) {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $marker) | Out-Null
            Set-Content -LiteralPath $marker -Value 'preview must not delete me' -Encoding ASCII
            $markerMade = $true
        }

        $out = Invoke-ToolScript 'Clean.ps1'

        $out | Should -Match 'PREVIEW'
        if ($markerMade) {
            Test-Path -LiteralPath $marker | Should -BeTrue -Because 'a preview must not delete leftover folders'
        }
        Get-HostsHash | Should -Be $script:HostsHash -Because 'a preview must not rewrite the hosts file'
    }

    It 'Repair.ps1 without -Apply does not change the machine' {
        $out = Invoke-ToolScript 'Repair.ps1'
        $out | Should -Match 'PREVIEW'
        Get-HostsHash | Should -Be $script:HostsHash
    }
}

Describe 'Layered backup and UNDO' {
    It 'writes a manifest and a runnable UNDO script' {
        $out = Invoke-ToolScript 'Backup.ps1' @('-SkipRestorePoint', '-BackupRoot', $script:Tmp, '-Label', 'ci')
        $out | Should -Match 'BACKUP SUMMARY'

        $dir = Get-ChildItem -LiteralPath $script:Tmp -Directory |
               Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $dir | Should -Not -BeNullOrEmpty -Because 'the backup must create its own folder'
        $script:BackupDir = $dir.FullName

        $manifestPath = Join-Path $script:BackupDir 'manifest.json'
        Test-Path -LiteralPath $manifestPath | Should -BeTrue
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json   # must be valid JSON
        @($manifest.Items).Count | Should -BeGreaterThan 0
        # Compare folder names: a runner reports %TEMP% once as "RUNNER~1" and
        # once as "runneradmin", so the full paths are allowed to differ.
        Split-Path -Leaf $manifest.BackupFolder | Should -Be (Split-Path -Leaf $script:BackupDir)
        Test-Path -LiteralPath $manifest.BackupFolder | Should -BeTrue -Because 'the manifest has to point at the backup folder'

        $undo = Join-Path $script:BackupDir 'UNDO.ps1'
        Test-Path -LiteralPath $undo | Should -BeTrue
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($undo, [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0 -Because 'UNDO.ps1 has to be runnable'
        # A service that the clean-up deletes cannot come back from a file copy,
        # so UNDO has to recreate it from the snapshot.
        (Get-Content -LiteralPath $undo -Raw) | Should -Match 'Restoring services'
    }

    It 'keeps a copy of the hosts file' {
        Test-Path -LiteralPath (Join-Path $script:BackupDir 'files\hosts') | Should -BeTrue
    }

    It 'UNDO.ps1 rolls a changed hosts file back' {
        if (-not $script:IsAdmin) {
            Set-ItResult -Skipped -Because 'restoring the hosts file needs an elevated shell'
            return
        }
        Add-Content -LiteralPath $script:Hosts -Value '127.0.0.1 adskdoctor-undo-test.invalid'
        Get-HostsText | Should -Match 'adskdoctor-undo-test'

        [void](& $script:PsExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:BackupDir 'UNDO.ps1') 2>&1)

        Get-HostsText | Should -Not -Match 'adskdoctor-undo-test'
        Get-HostsHash | Should -Be $script:HostsHash -Because 'UNDO has to restore the captured state'
    }
}

Describe 'Diagnostic report' {
    It 'stays read-only and produces a valid report' {
        $json = Join-Path $script:Tmp 'report.json'
        [void](Invoke-ToolScript 'AdskDoctor.ps1' @('-Json', $json))

        Get-HostsHash | Should -Be $script:HostsHash -Because 'the diagnostic is read-only'
        Test-Path -LiteralPath $json | Should -BeTrue
        $report = Get-Content -LiteralPath $json -Raw | ConvertFrom-Json
        @($report.Findings).Count | Should -BeGreaterThan 5
        @($report.Findings | Select-Object -ExpandProperty Category -Unique) | Should -Contain 'IFEO'
        @($report.Findings | Select-Object -ExpandProperty Category -Unique) | Should -Contain 'Licensing'
    }

    It 'flags an AdskLicensing build older than the named-user baseline' {
        if (-not $script:IsAdmin) {
            Set-ItResult -Skipped -Because 'the licensing stack lives under Program Files (needs elevation)'
            return
        }
        if (Test-Path -LiteralPath $script:FakeLic) {
            Set-ItResult -Skipped -Because 'a real AdskLicensing folder is installed here'
            return
        }
        New-Item -ItemType Directory -Force -Path $script:FakeLic | Out-Null
        Set-Content -LiteralPath (Join-Path $script:FakeLic 'version.ini') -Value 'Version=9.1.0.0' -Encoding ASCII
        $script:FakeLicMade = $true

        $out = Invoke-ToolScript 'AdskDoctor.ps1'

        $out | Should -Match 'AdskLicensing \(ADLS\) is 9\.1\.0\.0'
        $out | Should -Match 'older than the 10\.0\.0\.0 baseline'
    }

    It 'does not report data files as signature failures (this reached a customer as 322 FAILs)' {
        if (-not $script:IsAdmin) {
            Set-ItResult -Skipped -Because 'the licensing stack lives under Program Files (needs elevation)'
            return
        }
        if (Test-Path -LiteralPath $script:FakeLic) { Remove-Item -LiteralPath $script:FakeLic -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Force -Path $script:FakeLic | Out-Null
        # Data files carry no Authenticode signature at all: none of them may be
        # reported as invalid, no matter what the signature API answers.
        Set-Content -LiteralPath (Join-Path $script:FakeLic 'version.ini')         -Value 'Version=16.0.3.14414' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $script:FakeLic 'sdk-msg-en-US.json') -Value '{ }' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $script:FakeLic 'avatar.png')         -Value 'png' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $script:FakeLic 'artifakt.ttf')       -Value 'ttf' -Encoding ASCII
        $script:FakeLicMade = $true

        $json = Join-Path $script:Tmp 'sigreport.json'
        [void](Invoke-ToolScript 'AdskDoctor.ps1' @('-Json', $json))
        $rep = Get-Content -LiteralPath $json -Raw | ConvertFrom-Json
        $sigBad = @($rep.Findings | Where-Object { $_.Status -eq 'BAD' -and $_.Category -eq 'Signatures' })
        $sigBad.Count | Should -Be 0 -Because 'a JSON, PNG or font file has no signature to be invalid'
    }
}

Describe 'Regression guards' {
    It 'the Undo picker dialog declares the x namespace (it silently killed the whole dialog)' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'xmlns:x="http://schemas\.microsoft\.com/winfx/2006/xaml"'
    }

    It 'the UI still opens in English' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match "\[string\]\`$Lang\s*=\s*'en'"
    }

    It 'the product picker uses an ItemTemplate, not DisplayMemberPath (the custom combo template ignores it)' {
        # DisplayMemberPath left SelectionBoxItemTemplate null with the custom
        # ControlTemplate, so the combo showed "@{Product=; Display=...}".
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Not -Match 'LicProductCombo[^>]*DisplayMemberPath'
        $gui | Should -Match 'LicProductCombo[\s\S]{0,600}?<TextBlock Text="\{Binding Display\}"'
    }

    It 'the release workflow installs ps2exe for Windows PowerShell 5.1 (the build used to fail)' {
        $wf = Get-Content -LiteralPath (Join-Path $script:Root '.github\workflows\release-sign.yml') -Raw
        $wf | Should -Match 'Install-Module ps2exe -Scope CurrentUser -Force'
        $wf | Should -Match 'powershell -NoProfile -ExecutionPolicy Bypass -Command'
    }

    It 'never pairs -Include with -LiteralPath (Get-ChildItem silently ignores the filter)' {
        # A folder scan that used "-LiteralPath ... -Include *.exe" really scanned
        # every file, and every JSON/font/PNG came back as "INVALID signature":
        # 322 of those reached a customer on a healthy machine.
        foreach ($name in @('AdskDoctor.ps1', 'Clean.ps1', 'Purge.ps1', 'Repair.ps1', 'Backup.ps1')) {
            $text = Get-Content -LiteralPath (Join-Path $script:Root $name) -Raw
            $text | Should -Not -Match '-LiteralPath[^\r\n]*-Include' -Because "$name must filter file lists itself"
        }
    }

    It 'the cleanup resets the legacy ADLM licence cache and the backup covers it' {
        # ProductInformation.pit (ProgramData\Autodesk\Adlm) is a classic
        # non-genuine activation leftover, so the cleanup removes it - which is
        # only safe because the backup layer captures it first.
        $clean  = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1')  -Raw
        $backup = Get-Content -LiteralPath (Join-Path $script:Root 'Backup.ps1') -Raw
        $clean  | Should -Match 'Autodesk\\Adlm'
        $backup | Should -Match 'Autodesk\\Adlm'
    }

    It 'removes the Autodesk Network License Manager service (AdskNLM)' {
        # Clean-up used to match only "flexnet|flexlm" and the display name
        # "Network License Manager", so a leftover AdskNLM service pointing at
        # deleted binaries survived on a customer machine.
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'adsknlm'
    }

    It 'keeps a genuine Flexera service and removes only dead or suspicious FlexNet ones' {
        # the lab run deleted FNPLicensingService64.exe (Flexera-signed, under
        # Program Files\Common Files\Macrovision Shared) because the service
        # name matched "flexnet". Only a missing binary or a suspicious path is
        # crack tooling - a signed vendor binary in Program Files is genuine.
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'Test-CrackFlexService'
        $clean | Should -Match 'Macrovision'
    }

    It 'does not treat its own process as a suspicious Autodesk process' {
        # "UNLOCK-DIGITAL-AdskDoctor" matches the "adsk" pattern and the portable
        # build runs from a user profile, so the toolkit reported itself as FAIL.
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match "ProcessName -notmatch 'adskdoctor\|unlock-digital'"
    }

    It 'checks the WebView2 runtime that renders the sign-in window' {
        # A product that fails with a licensing error *before* it shows the
        # "Sign in with your Autodesk ID" page usually has no WebView2 runtime.
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match 'WebView2'
        $diag | Should -Match '\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5\}'
    }

    It 'installs the official WebView2 runtime when given the installer' {
        # the sign-in window cannot render without WebView2, and it is not part
        # of Windows, so Repair has to be able to install it
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match '\[string\]\$WebView2Installer'
        $repair | Should -Match "Invoke-Pkg -Label 'WebView2'"
        $repair | Should -Match '/silent /install'
    }

    It 'never downloads a component (official installers only)' {
        # a licensing tool that pulls binaries off the internet is a security
        # problem, and it is the opposite of what this toolkit promises
        foreach ($name in @('Repair.ps1', 'AdskDoctor.ps1', 'Clean.ps1', 'Purge.ps1', 'Backup.ps1')) {
            $text = Get-Content -LiteralPath (Join-Path $script:Root $name) -Raw
            $text | Should -Not -Match 'Invoke-WebRequest[^\r\n]*\.(exe|msi)' -Because "$name must not download installers"
            $text | Should -Not -Match 'Start-BitsTransfer|DownloadFile|DownloadString'
        }
    }

    It 'resets the sign-in window profile (EBWebView) during a repair' {
        # a stale WebView2 profile makes a product fail before the sign-in page
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'EBWebView'
        $repair | Should -Match 'AdskLicensingAgent'
    }

    It 'tells the operator where an official component comes from' {
        # Repair installs only what it is given and never downloads, so a missing
        # component has to come with directions
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'manage\.autodesk\.com/products/all'
        $repair | Should -Match 'Show-ComponentSources'
        $repair | Should -Match 'x64\\AdskLicensing'
    }

    It 'checks the other sign-in prerequisites (identity, .NET, TLS, file renames)' {
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match 'AdskIdentityManager'
        $diag | Should -Match 'NET Framework Setup'
        $diag | Should -Match 'SystemDefaultTlsVersions'
        $diag | Should -Match 'PendingFileRenameOperations'
        $diag | Should -Match 'TLS 1\.2 is disabled'
    }

    It 'shows the registered license mode of every product in the report' {
        # a customer support bundle (2026-10-17) never said WHY Civil 3D opened
        # on the standalone screen: the registered mode itself was not reported
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match 'License mode: '
        $diag | Should -Match 'LicenseMode\.ps1'
    }

    It 'a running product cannot spray raw Remove-Item errors through the repair log' {
        # the same bundle showed WebServices.log held open by AutoCAD turning
        # the token-cache step into eight red PowerShell error blocks
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'Clear token cache.*SilentlyContinue'
        $repair | Should -Match 'in use by a running Autodesk product'
    }

    It 'the cleanup says where a removed crack file lived, not only its name' {
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'Remove crack file.*\$h\.FullName'
    }

    It 'collects the licensing logs into a support bundle' {
        # the agent log names the exact licensing failure, and asking a customer
        # to find it by hand does not work
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match '\[switch\]\$Bundle'
        $diag | Should -Match 'Compress-Archive'
        $diag | Should -Match 'system-info\.txt'
    }

    It 'prints the failure lines of the newest log, with email addresses masked' {
        # "Licensing error - An error occurred" on screen says nothing, and the
        # log holds the reason; the report shows the lines itself. Logs can carry
        # the signed-in account, so addresses are masked.
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match '-Tail 300'
        $diag | Should -Match '\*\*\*@\*\*\*'
    }

    It 'offers the support bundle and the installer folder in the UI' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'x:Name="BtnBundle"'
        $gui | Should -Match "'-InstallerDir'"
        $gui | Should -Match 'FolderBrowserDialog'
    }

    It 'defines the same UI strings in Arabic and English' {
        # a key that exists in one table only renders as an empty button
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $ar = [regex]::Match($gui, "(?s)ar = @\{(.*?)\n  \}").Groups[1].Value
        $en = [regex]::Match($gui, "(?s)en = @\{(.*?)\n  \}").Groups[1].Value
        $ar | Should -Not -BeNullOrEmpty
        $en | Should -Not -BeNullOrEmpty
        $key = '(?m)^\s{4}([A-Za-z][A-Za-z0-9]*)\s*='
        $arKeys = @([regex]::Matches($ar, $key) | ForEach-Object { $_.Groups[1].Value })
        $enKeys = @([regex]::Matches($en, $key) | ForEach-Object { $_.Groups[1].Value })
        @(Compare-Object $arKeys $enKeys) | Should -BeNullOrEmpty -Because 'both languages need the same keys'
    }

    It 'does not ship a README that carries the hashes of its own archives' {
        # The README travels inside the project / portable / installer payloads,
        # so a hash block in it is one release old for whoever opens the zip and
        # checks. The staged copy points at SHA256SUMS.txt instead, and all three
        # archives must take that copy rather than the file in the repository.
        $build = Get-Content -LiteralPath (Join-Path $script:Root 'Build-Release.ps1') -Raw
        $build | Should -Match '\$readmeShipped'
        @([regex]::Matches($build, [regex]::Escape('Copy-Item $readmeShipped'))).Count |
            Should -Be 3 -Because 'project, portable and installer payload all need it'
        @([regex]::Matches($build, [regex]::Escape("Copy-Item (Join-Path `$root 'README.md')"))).Count |
            Should -Be 0 -Because 'the root README keeps the hash block for the repo only'
    }
}

Describe 'Field-gap guards' {
    # Gaps found by comparing a real non-genuine install with the toolkit: the
    # RunOnce keys, the blocked time servers and the Defender exclusions a
    # crack leaves behind, plus the backup/undo coverage for them.

    It 'watches RunOnce as well as Run under Startup entries' {
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match 'CurrentVersion\\RunOnce'
    }

    It 'reports the Defender exclusions that hide patched files' {
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match '\.ExclusionPath'
        $diag | Should -Match '\.ExclusionProcess'
        $diag | Should -Match 'crack-related path'
    }

    It 'removes crack startup entries (Run / RunOnce) during the clean-up' {
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'CurrentVersion\\RunOnce'
        $clean | Should -Match 'Remove-ItemProperty'
    }

    It 'removes crack-related Defender exclusions, and the backup can restore them' {
        $clean  = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1')  -Raw
        $backup = Get-Content -LiteralPath (Join-Path $script:Root 'Backup.ps1') -Raw
        $clean  | Should -Match 'Remove-MpPreference'
        $backup | Should -Match 'defender-exclusions'
        $backup | Should -Match 'Add-MpPreference'
        $backup | Should -Match 'CurrentVersion\\RunOnce'
    }

    It 'removes hosts lines that block the Windows time servers' {
        # the diagnostic saw these since 1.2.x; the clean-up used to keep them
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'time\\\.windows'
        $clean | Should -Match 'Test-BadHostsLine'
    }

    It 'covers the C:\FlexLM crack folder in diagnose, clean and backup' {
        # the fake FLEXlm server folder is the classic crack drop, but the
        # clean-up left it behind and no backup layer captured it
        $diag   = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $clean  = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1')  -Raw
        $backup = Get-Content -LiteralPath (Join-Path $script:Root 'Backup.ps1') -Raw
        $diag   | Should -Match 'C:\\FlexLM'
        $clean  | Should -Match 'C:\\FlexLM'
        $backup | Should -Match 'C:\\FlexLM'
    }

    It 'treats FlexLM-style paths as suspicious wherever they appear' {
        # a crack task / Run value / env var pointing at C:\FlexLM was listed
        # as plain INFO (the real-machine test caught this on 2026-10-16):
        # the path classifier only knew AppData/Temp/ProgramData
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match 'flexlm\|adskflex\|lmgrd'
        $diag | Should -Match 'envHits'
    }

    It 'scans for patched copies and licpath files, and clears a renamed profile' {
        $diag   = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $clean  = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1')  -Raw
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        foreach ($text in @($diag, $clean)) {
            $text | Should -Match '_orig'
            $text | Should -Match 'patched'
            $text | Should -Match 'licpath'
        }
        $repair | Should -Match 'EBWebView\*'
    }

    It 'never flags genuine shipped content as a crack name (the 2026-10-17 false positives)' {
        # the trial pattern used plain substrings: "Cracked_Plaster.sbsar" (a
        # substance texture) and "DEPRECATED_Origin.maxcompound" (a shipped
        # compound) both matched, and Clean.ps1 deleted them on the real
        # machine. The pattern now needs a token boundary on both sides and
        # backup extensions must terminate the name.
        $good = @('Cracked_Plaster.sbsar', 'DEPRECATED_Origin.maxcompound', 'materiallibrary4.log_2024')
        $bad  = @('crack.exe', 'adskflex.ini', 'licpath.ini', 'setup.exe_orig', 'tool.patched.dll', 'backup.bak')
        foreach ($file in @('AdskDoctor.ps1', 'Clean.ps1')) {
            $text = Get-Content -LiteralPath (Join-Path $script:Root $file) -Raw
            $m = [regex]::Match($text, "\`$suspName = '([^']+)'")
            $m.Success | Should -BeTrue -Because "$file must keep a discoverable suspName pattern"
            $pat = $m.Groups[1].Value
            foreach ($n in $good) { ($n -match $pat) | Should -BeFalse -Because "$n is genuine product content" }
            foreach ($n in $bad)  { ($n -match $pat) | Should -BeTrue  -Because "$n is crack-style tooling a clean-up should remove" }
        }
    }

    It 'keeps FlexNet service data and shipped ADLM resources (the folder-level false positives)' {
        # the same trial deleted the whole ProgramData\FLEXnet folder and the
        # whole ProgramData\Autodesk\Adlm tree (which ships ASR activation
        # resources with the products) as "leftovers".
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $diag  = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $clean | Should -Not -Match 'Remove leftover folder'
        $clean | Should -Match 'FLEXnet holds only service data'
        $clean | Should -Match 'ProductInformation\.pit'
        $diag  | Should -Match 'Test-OfficialFlexNetService'
        $diag  | Should -Match 'trusted-storage'
    }

    It 'accepts the official Flexera signature on the FlexNet service' {
        # the FlexNet Licensing Service ships from Flexera; the trial flagged
        # it as "signed but not by Autodesk" although that signature is the
        # genuine vendor's
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match 'Flexera-signed FlexNet component'
    }

    It 'keeps product-installed environment variables and removes only fake licence pointers' {
        # the trial removed ADSK_3DSMAX_x64_2025 (installed by the 3ds Max
        # setup) with a blanket ADSK/AUTODESK/FLEXLM/LICPATH rule.
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'kept genuine-looking env var'
        $clean | Should -Match 'SetEnvironmentVariable'
    }

    It 'reads IFEO Debugger values without terminating-error noise in transcripts' {
        # the trial transcripts collected "TerminatingError(Get-ItemProperty)
        # ... Property Debugger does not exist" for every IFEO key without a
        # Debugger value.
        foreach ($file in @('AdskDoctor.ps1', 'Clean.ps1')) {
            $text = Get-Content -LiteralPath (Join-Path $script:Root $file) -Raw
            $text | Should -Match "PSObject\.Properties\.Name -contains 'Debugger'"
        }
    }

    It 'resolves unquoted paths with spaces so the genuine Genuine-Service entry is kept' {
        # the real-machine run removed the genuine "Autodesk Genuine Service"
        # Run value: its unquoted path was not resolved to an exe, so it
        # looked like a dead leftover
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1')  -Raw
        $diag  = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $clean | Should -Match '\.\+\?\\\.exe'
        $diag  | Should -Match '\.\+\?\\\.exe'
    }

    It 'removes a scheduled task whose action is a crack path (the C:\FlexLM case)' {
        # the real-machine run left the crack task behind: the task check only
        # knew the user folders, so C:\FlexLM\adskflex.exe was not suspicious
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'Test-SuspiciousExecPath'
    }

    It 'verifies and retries the hosts write when an antivirus locks the file' {
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'stayed locked'
    }

    It 're-points the licensing Current junction at the newest genuine build (the real-machine case)' {
        # the real-machine run re-pointed Current at a fake 8.1.2.0 stub build:
        # Repair.ps1 only restarted the service, so the doctor kept reporting
        # the tampered junction after the repair. The repair now fixes it.
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'mklink /J'
        $repair | Should -Match 'Test-GenuineAdlsBuild'
        $repair | Should -Match 'Remove non-genuine licensing build folder'
    }

    It 'skips components that are already present and can never hang on an installer' {
        # the lab run passed a whole product image to -InstallerDir: the Edge
        # WebView2 bootstrapper then stayed alive forever in a background
        # session and held the whole repair. Components that are present are
        # skipped, and an installer that does not exit is killed at the timeout.
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'already present - install skipped'
        $repair | Should -Match 'WaitForExit\('
        $repair | Should -Match 'still running after'
    }

    It 'fetches missing official components only when asked, and only from the vendors' {
        # 2026-10-17 request: optionally fetch the latest official ADLS /
        # WebView2 when one is missing. Off by default, official domains only,
        # and every download must carry a valid vendor signature.
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'AllowDownload'
        $repair | Should -Match 'damassets\.autodesk\.net'
        $repair | Should -Match 'LinkId=2124703'
        $repair | Should -Match 'AuthenticodeSignature'
        $repair | Should -Match 'signature check failed'
        $repair | Should -Match '\$Apply -and \$AllowDownload'
    }

    It 'reports missing components without changes so the GUI stops asking for files on a healthy machine' {
        # the operator used to be asked to locate installer files even when
        # nothing was missing. -CheckOnly answers that question read-only and
        # the GUI uses it before deciding to prompt or to auto-fetch.
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $gui    = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $repair | Should -Match 'CheckOnly'
        $repair | Should -Match 'CHECKRESULT missing='
        $gui    | Should -Match 'CheckOnly'
        $gui    | Should -Match 'CHECKRESULT missing='
        # 2026-10-17: the auto-fetch checkbox was dropped - pressing Repair is
        # the confirmation, so the GUI passes -AllowDownload by itself for every
        # component that has an official vendor download (v1.5.2).
        $gui    | Should -Not -Match 'ChkFetch'
        $gui    | Should -Match '\$auto\s*=\s*@\(''ADLS'',''AdSSO'',''Identity'',''WebView2'',''ODIS''\)'
        $gui    | Should -Match '\$needManual'
        $gui    | Should -Match '\$needAuto\.Count -gt 0'
        $gui    | Should -Match "'-AllowDownload'"
    }

    It 'the backup restores environment variables (the 2026-10-17 UNDO gap)' {
        # the machine restore proved UNDO.ps1 never brought environment
        # variables back: the clean-up had removed ADSK_3DSMAX_x64_2025 and
        # nothing restored it. The generator now embeds an add-missing block.
        $backup = Get-Content -LiteralPath (Join-Path $script:Root 'Backup.ps1') -Raw
        $backup | Should -Match 'Restoring environment variables'
        $backup | Should -Match 'GetEnvironmentVariable'
        $backup | Should -Match 'SetEnvironmentVariable'
        $backup | Should -Match 'state\\environment\.txt'
    }

    It 'the backup captures the loose crack files the clean-up deletes' {
        # the lab clean-up deleted Common Files\Autodesk Shared\adskflex.exe and
        # the product-tree leftovers (_orig / .bak / licpath / patched); nothing
        # had captured them, so the toolkit UNDO could not bring them back
        $backup = Get-Content -LiteralPath (Join-Path $script:Root 'Backup.ps1') -Raw
        $backup | Should -Match 'loose crack files backed up'
        $backup | Should -Match 'adskflex'
    }

    It 'never follows the licensing Current junction while backing up or restoring' {
        # robocopy /E follows junctions: the lab backup stored the doctored
        # 8.1.2.0 build under a real "Current" folder, and UNDO then copied its
        # files through the junction into the genuine 17.0.0.16519 build
        $backup = Get-Content -LiteralPath (Join-Path $script:Root 'Backup.ps1') -Raw
        $backup | Should -Match '/XJ'
    }

    It 'does not walk through junctions while scanning licensing folders' {
        # Windows PowerShell 5.1 Get-ChildItem -Recurse follows junctions: the
        # dummy behind AdskLicensing\Current was counted once through the
        # junction and once in the real build ("2 unsigned" for one file)
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match 'Get-TreeFilesQuiet'
        $diag | Should -Match 'ReparsePoint'
    }

    It 'clears the ODIS cache quietly, noting files a running process locks' {
        # the lab clean-up sprayed raw Remove-Item errors while the cache
        # database was still locked during shutdown of an Autodesk process
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        $clean | Should -Match 'they clear after reboot'
    }

    It 'installs the licensing service with its official unattended parameters' {
        # from the package manifest itself (x86\Licensing\pkg.licensing.xml):
        # installParams="--mode unattended --unattendedmodeui none".
        # The '/S' style was silently ignored by this InstallBuilder package.
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match '--mode unattended --unattendedmodeui none'
    }
}

Describe 'v1.5.2 licensing repair (IBRAHIM case)' {
    # 3ds Max 2023 on the customer machine failed with "License Startup Error"
    # after a crack clean-up. These guards keep the fixes that make Repair
    # handle that class of damage without asking for an installer folder.
    BeforeAll {
        $script:RepairSrc = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $script:DiagSrc   = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $script:GuiSrc    = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
    }

    It 'detects AdSSO where its official MSI installs it, not only the old Common Files layout' {
        # The MSI's Directory table puts AdSSO.exe in
        # <Program Files>\Autodesk\Autodesk AdSSO. The old check looked only at
        # Common Files\Autodesk Shared\AdSSO and called a healthy machine broken.
        foreach ($text in @($script:DiagSrc, $script:RepairSrc)) {
            $text | Should -Match 'Autodesk\\Autodesk AdSSO'
            $text | Should -Match 'AdSSO\.exe'
        }
        $script:RepairSrc | Should -Match 'AdpClientService\.exe'
    }

    It 'no longer treats the agent SSOClient.config as proof that AdSSO is installed' {
        $script:DiagSrc | Should -Not -Match 'sign-in is handled by AdskLicensing'
        $script:DiagSrc | Should -Match 'not needed by the 2024\+ products installed here'
        $script:RepairSrc | Should -Match 'if \(-not \(Test-LegacyAdskProduct\)\) \{ return \$true \}'
    }

    It 'flags the activator pair that killed the IBRAHIM agent: a proxy DLL and ADSKLicenseAgent.exe' {
        $script:DiagSrc | Should -Match 'ProxyDllNames'
        $script:DiagSrc | Should -Match 'version\.dll'
        $script:DiagSrc | Should -Match 'DLL-hijack proxy'
        $script:DiagSrc | Should -Match 'Non-Autodesk licensing agent'
        $script:RepairSrc | Should -Match 'Quarantine the non-Autodesk licensing file'
        $script:RepairSrc | Should -Match 'UNLOCK DIGITAL\\quarantine'
    }

    It 'checks the licensing agent behind Current instead of any old build folder' {
        $script:DiagSrc | Should -Match 'Join-Path \$curTarget'
        $script:DiagSrc | Should -Match 'missing from Current'
        $script:DiagSrc | Should -Match 'NOT Autodesk-signed'
    }

    It 'separates a failed official update from a planted unsigned stub' {
        $script:DiagSrc | Should -Match 'Get-AdlsBuildInfo'
        $script:DiagSrc | Should -Match 'incomplete - a licensing update did not finish'
        $script:DiagSrc | Should -Match 'unsigned stub'
        $script:RepairSrc | Should -Match 'NewerIncomplete'
        $script:RepairSrc | Should -Match 'Genuine -and -not \$_.Complete'
    }

    It 'treats an Identity Manager folder without the exe as an unfinished install' {
        $script:DiagSrc | Should -Match 'installation is incomplete \(AdskIdentityManager\.exe is missing\)'
        $script:RepairSrc | Should -Match 'Get-IdentityManagerExe'
    }

    It 'stops the service, installs, then repairs Current (the order an ADLS update needs)' {
        $script:RepairSrc | Should -Match "(?s)Section 'Stop licensing services'.*Section 'Official components'.*Section 'Licensing build folder'"
        $script:RepairSrc | Should -Match 'AdskLicensingService before re-pointing Current'
    }

    It 'reports every auto-installable component to the GUI and never blocks on Genuine Service' {
        $m = [regex]::Match($script:RepairSrc, '(?s)if \(\$CheckOnly\) \{(.*?)CHECKRESULT missing=')
        $m.Success | Should -BeTrue
        foreach ($tok in @('ADLS','AdSSO','Identity','WebView2')) {
            $m.Groups[1].Value | Should -Match ("'" + $tok + "'")
        }
        # Genuine Service has no public download; missing it must not send the
        # operator to a folder-picking dialogue (the IBRAHIM machine had none).
        $m.Groups[1].Value | Should -Not -Match "'Genuine'"
    }

    It 'knows the official sources (ADLS 17, AdSSO 2025, Identity UCT, WebView2)' {
        $script:RepairSrc | Should -Match 'AdskLicensingInstaller-win-17\.3\.0\.17644\.zip'
        $script:RepairSrc | Should -Match 'adsso_2025_64-bit-update_installer\.zip'
        $script:RepairSrc | Should -Match 'AdskIdentityManager-UCT-Installer\.exe'
        $script:RepairSrc | Should -Match 'LinkId=2124703'
    }

    It 'still finds a dangling Current junction so mklink does not fail' {
        $script:RepairSrc | Should -Match 'A dangling junction is invisible to Test-Path'
        $block = [regex]::Match($script:RepairSrc, '(?s)function Get-AdlsCurrent \{(.*?)\r?\n\}').Groups[1].Value
        $block | Should -Match 'Get-Item -LiteralPath \$path -Force'
        $block | Should -Not -Match 'if \(-not \(Test-Path -LiteralPath \$path\)\) \{ return'
    }

    It 'asks for a folder only when the component check itself fails' {
        $script:GuiSrc | Should -Not -Match "missing -match 'ADLS\|WebView2'"
        $script:GuiSrc | Should -Match '\$auto\s*=\s*@\(''ADLS'',''AdSSO'',''Identity'',''WebView2'',''ODIS''\)'
        $script:GuiSrc | Should -Match '\$needManual\s*=\s*@\('
        $script:GuiSrc | Should -Match '\$needAuto\.Count -gt 0'
    }
}

Describe 'Full removal (Purge.ps1)' {
    # Phase 5 answers the customer case "I do not want a repair - take
    # everything Autodesk off this machine so I can install a clean copy".

    It 'without -Apply changes nothing and lists what would be removed' {
        $out = Invoke-ToolScript 'Purge.ps1'
        $out | Should -Match 'Phase 5'
        $out | Should -Match 'PREVIEW only - nothing was changed'
        $out | Should -Not -Match '\[ done \]'
        Get-HostsHash | Should -Be $script:HostsHash -Because 'a preview must not rewrite the hosts file'
    }

    It 'keeps the mandatory backup gate and never touches its own process' {
        $purge = Get-Content -LiteralPath (Join-Path $script:Root 'Purge.ps1') -Raw
        $purge | Should -Match 'mandatory backup \(Phase 2\)'
        $purge | Should -Match 'AdskDoctor\|UNLOCK'
        $purge | Should -Match 'Backup\.ps1'
    }

    It 'uninstalls officially first, then sweeps every known Autodesk area' {
        $purge = Get-Content -LiteralPath (Join-Path $script:Root 'Purge.ps1') -Raw
        $purge | Should -Match 'bundleManifest\.xml'
        $purge | Should -Match 'msiexec'
        $purge | Should -Match 'sc\.exe delete'
        $purge | Should -Match 'FLEXlm License Manager'
        $purge | Should -Match 'FlexLM'
        $purge | Should -Match 'Autodesk Shared'
        $purge | Should -Match 'Broken MSI registrations'
    }

    It 'verifies afterwards that nothing Autodesk survived' {
        $purge = Get-Content -LiteralPath (Join-Path $script:Root 'Purge.ps1') -Raw
        $purge | Should -Match 'VERIFIED: no Autodesk components remain'
        $purge | Should -Match 'locked files usually clear after a reboot'
    }

    It 'the header carries the update button and the kept full-removal button' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'x:Name="BtnPurge"'
        $gui | Should -Match "T 'purgeText'"
        $gui | Should -Match "T 'purgeWarn'"
        $gui | Should -Match 'x:Name="BtnUpdate"'
        $gui | Should -Match 'BtnPurge[\s\S]{0,600}BtnUpdate[\s\S]{0,600}BtnLang'
        # the "Download official products" header button was removed on request
        $gui | Should -Not -Match 'x:Name="BtnDownload"'
        $gui | Should -Not -Match "bDownload\s*="
    }
}

Describe 'Product mark' {
    It 'uses the approved AdskDoctor mark in the header and the title bar' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'adskdoctor-logo\.png'
        $gui | Should -Not -Match 'unlock-logo\.png'
        $gui | Should -Match 'CreateBitmapSourceFromHIcon'
        # The mark must not be mirrored when the whole window switches to RTL.
        $gui | Should -Match 'FlowDirection="LeftToRight"'
    }

    It 'ships a 512 px master and a multi-resolution Windows icon' {
        $png = Join-Path $script:Root 'adskdoctor-logo.png'
        $ico = Join-Path $script:Root 'AdskDoctor.ico'
        Test-Path -LiteralPath $png | Should -BeTrue
        Test-Path -LiteralPath $ico | Should -BeTrue

        Add-Type -AssemblyName System.Drawing
        $img = [System.Drawing.Image]::FromFile($png)
        try {
            $img.Width  | Should -Be 512
            $img.Height | Should -Be 512
        } finally { $img.Dispose() }

        $bytes = [IO.File]::ReadAllBytes($ico)
        $count = [BitConverter]::ToUInt16($bytes, 4)
        $count | Should -BeGreaterOrEqual 8
        $sizes = @(for ($i = 0; $i -lt $count; $i++) {
            $w = $bytes[6 + 16 * $i]
            if ($w -eq 0) { 256 } else { $w }
        })
        $sizes | Should -Contain 16
        $sizes | Should -Contain 32
        $sizes | Should -Contain 256
    }

    It 'uses the product mark for the site favicon and installable icons' {
        $assets = Join-Path $script:Root 'website\assets'
        foreach ($name in @('favicon.svg', 'favicon.ico', 'adskdoctor-icon-512.png', 'apple-touch-icon.png')) {
            Test-Path -LiteralPath (Join-Path $assets $name) | Should -BeTrue -Because "$name is part of the product identity"
        }
        $manifest = Get-Content -LiteralPath (Join-Path $script:Root 'website\site.webmanifest') -Raw | ConvertFrom-Json
        @($manifest.icons.src) | Should -Contain '/assets/adskdoctor-icon-512.png'
        $html = Get-Content -LiteralPath (Join-Path $script:Root 'website\index.html') -Raw
        $html | Should -Match 'assets/favicon\.svg'
        $html | Should -Match 'assets/apple-touch-icon\.png'
    }
}

Describe 'AutoCAD 2027 NLM installer blocker' {
    It 'detects the stale pointers and previews without changing anything' {
        $fake = Join-Path $script:Tmp ('nlm-' + [guid]::NewGuid().ToString('N'))
        $licDir = Join-Path $fake 'Autodesk\AdskLicensingService\sub'
        New-Item -ItemType Directory -Force -Path $licDir | Out-Null
        $info = Join-Path $fake 'Autodesk\AdskLicensingService\nlm-server-info.json'
        $lic  = Join-Path $licDir 'licpath.lic'
        Set-Content -LiteralPath $info -Value '{"server":"old"}' -Encoding ASCII
        Set-Content -LiteralPath $lic  -Value 'SERVER old 000000000000' -Encoding ASCII

        $out = Invoke-ToolScript -Name 'NlmFix.ps1' -Arguments @(
            '-CheckOnly', '-ProgramDataRoot', $fake,
            '-SkipRegistry', '-SkipEnvironment', '-SkipService')
        $out | Should -Match 'NLMCHECK blockers=2'
        $out | Should -Match 'NLMRESULT applied=0 remaining=2'
        Test-Path -LiteralPath $info | Should -BeTrue
        Test-Path -LiteralPath $lic  | Should -BeTrue
    }

    It 'backs up, clears and restores the stale pointers' {
        $fake = Join-Path $script:Tmp ('nlm-' + [guid]::NewGuid().ToString('N'))
        $licDir = Join-Path $fake 'Autodesk\AdskLicensingService\sub'
        New-Item -ItemType Directory -Force -Path $licDir | Out-Null
        $info = Join-Path $fake 'Autodesk\AdskLicensingService\nlm-server-info.json'
        $lic  = Join-Path $licDir 'licpath.lic'
        Set-Content -LiteralPath $info -Value '{"server":"old"}' -Encoding ASCII
        Set-Content -LiteralPath $lic  -Value 'SERVER old 000000000000' -Encoding ASCII
        $backup = Join-Path $fake 'backups'

        $out = Invoke-ToolScript -Name 'NlmFix.ps1' -Arguments @(
            '-Apply', '-ProgramDataRoot', $fake,
            '-SkipRegistry', '-SkipEnvironment', '-SkipService',
            '-BackupRoot', $backup)
        $out | Should -Match 'NLMRESULT applied=2 remaining=0'
        Test-Path -LiteralPath $info | Should -BeFalse
        Test-Path -LiteralPath $lic  | Should -BeFalse

        $undo = @(Get-ChildItem -LiteralPath $backup -Filter 'UNDO.ps1' -Recurse -File)
        $undo.Count | Should -Be 1
        & $script:PsExe -NoProfile -ExecutionPolicy Bypass -File $undo[0].FullName 2>&1 | Out-String | Should -Match 'restored'
        Test-Path -LiteralPath $info | Should -BeTrue
        Test-Path -LiteralPath $lic  | Should -BeTrue
    }

    It 'compares NLM versions against the AutoCAD 2027 minimum' {
        . (Join-Path $script:Root 'NlmCommon.ps1')
        (ConvertTo-NlmVersion '11.19.8.0')  -lt [version]'11.19.9.0' | Should -BeTrue
        (ConvertTo-NlmVersion '11.19.9')    -eq [version]'11.19.9.0' | Should -BeTrue
        (ConvertTo-NlmVersion '11.19.10.1') -gt [version]'11.19.9.0' | Should -BeTrue
        ConvertTo-NlmVersion 'not-a-version' | Should -BeNullOrEmpty
    }

    It 'runs the blocker cleanup from Repair and ships it in the release' {
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match '\[switch\]\$SkipNlmFix'
        $repair | Should -Match 'Invoke-NlmBlockerFix'
        $repair | Should -Match 'NlmCommon\.ps1'
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match 'Get-NlmInstallBlockers'
        $backup = Get-Content -LiteralPath (Join-Path $script:Root 'Backup.ps1') -Raw
        $backup | Should -Match 'Autodesk\\AdskLicensingService'
        $build = Get-Content -LiteralPath (Join-Path $script:Root 'Build-Release.ps1') -Raw
        $build | Should -Match 'NlmCommon\.ps1'
        $build | Should -Match 'NlmFix\.ps1'
    }
}

Describe 'Smart App Control launch fallback' {
    It 'ships a signed-host launcher for unsigned builds' {
        $vbs = Join-Path $script:Root 'Run-GUI.vbs'
        $cmd = Join-Path $script:Root 'Run-GUI.cmd'
        Test-Path -LiteralPath $vbs | Should -BeTrue
        Test-Path -LiteralPath $cmd | Should -BeTrue
        $body = Get-Content -LiteralPath $vbs -Raw
        $body | Should -Match 'Shell\.Application'
        $body | Should -Match 'ShellExecute'
        $body | Should -Match 'runas'
        $body | Should -Match 'AdskDoctor-GUI\.ps1'
        $body | Should -Match 'WindowsPowerShell'
        $cmdBody = Get-Content -LiteralPath $cmd -Raw
        $cmdBody | Should -Match 'WindowsPowerShell'
    }

    It 'does not resolve PowerShell through a possibly broken PATH' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'function Get-PowerShellExe'
        $gui | Should -Match '\$PSHOME'
        $gui | Should -Not -Match '\(Get-Command powershell\)\.Source'
        $gui | Should -Not -Match '& powershell\.exe'
        $gui | Should -Not -Match "Start-Process -FilePath 'powershell\.exe'"
        $defIdx = $gui.IndexOf('function Get-PowerShellExe')
        $callIdx = $gui.IndexOf('(Get-PowerShellExe)')
        ($defIdx -lt $callIdx) | Should -Be $true
    }

    It 'forces elevation for direct script and cmd launches' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'IsInRole'
        $gui | Should -Match 'Verb RunAs'
        $cmd = Get-Content -LiteralPath (Join-Path $script:Root 'Run-GUI.cmd') -Raw
        $cmd | Should -Match 'fltmc'
        $cmd | Should -Not -Match '(?m)^\s*net session\b'
        $cmd | Should -Match 'Verb RunAs'
    }

    It 'does not resolve PowerShell through PATH in Clean or Purge' {
        foreach ($name in 'Clean.ps1', 'Purge.ps1') {
            $src = Get-Content -LiteralPath (Join-Path $script:Root $name) -Raw
            $src | Should -Match 'function Get-PowerShellExe'
            $src | Should -Match '& \(Get-PowerShellExe\)'
            $src | Should -Not -Match '& powershell\s'
        }
    }

    It 'points the installer shortcuts at the script host, not the unsigned exe' {
        $iss = Get-Content -LiteralPath (Join-Path $script:Root 'installer\AdskDoctor.iss') -Raw
        $iss | Should -Match 'Run-GUI\.vbs'
        $iss | Should -Match 'wscript\.exe'
        $iss | Should -Match 'AdskDoctor-GUI\.ps1'
        $iss | Should -Not -Match 'Filename: "\{app\}\\#MyExe"'
        $build = Get-Content -LiteralPath (Join-Path $script:Root 'Build-Release.ps1') -Raw
        $build | Should -Match 'Run-GUI\.vbs'
        $build | Should -Match "'AdskDoctor-GUI\.ps1'"
    }
}

Describe 'Operation logs and smarter removal (v1.3.1 hardening)' {
    It 'writes an operation log a support request can carry' {
        $oldNoLog  = $env:ADSKDOCTOR_NOLOG
        $oldLogDir = $env:ADSKDOCTOR_LOGDIR
        try {
            Remove-Item Env:\ADSKDOCTOR_NOLOG -ErrorAction SilentlyContinue
            $env:ADSKDOCTOR_LOGDIR = Join-Path $script:Tmp 'oplogs'
            $null = Invoke-ToolScript 'Clean.ps1'
            $logs = @(Get-ChildItem -LiteralPath $env:ADSKDOCTOR_LOGDIR -Filter 'clean-*.log' -ErrorAction SilentlyContinue)
            $logs.Count | Should -Be 1
            $text = Get-Content -LiteralPath $logs[0].FullName -Raw
            $text | Should -Match 'Phase 3'
        } finally {
            if ($null -ne $oldNoLog)  { $env:ADSKDOCTOR_NOLOG = $oldNoLog }  else { Remove-Item Env:\ADSKDOCTOR_NOLOG  -ErrorAction SilentlyContinue }
            if ($null -ne $oldLogDir) { $env:ADSKDOCTOR_LOGDIR = $oldLogDir } else { Remove-Item Env:\ADSKDOCTOR_LOGDIR -ErrorAction SilentlyContinue }
        }
    }

    It 'removes a renamed shortcut whose target points into an Autodesk folder' {
        $desk = Join-Path $env:USERPROFILE 'Desktop'
        $madeDesk = $false
        if (-not (Test-Path -LiteralPath $desk)) { New-Item -ItemType Directory -Force -Path $desk | Out-Null; $madeDesk = $true }
        $renamed = Join-Path $desk 'renamed-office-tool.lnk'
        $neutral = Join-Path $desk 'neutral-tool.lnk'
        $ours    = Join-Path $desk 'AdskDoctor-should-stay.lnk'
        $ours2   = Join-Path $desk 'points-at-the-tool.lnk'
        $onedrv  = Join-Path $desk 'onedrive-like.lnk'
        try {
            $wsh = New-Object -ComObject WScript.Shell
            $s1 = $wsh.CreateShortcut($renamed)
            $s1.TargetPath = 'C:\Program Files\Autodesk\AdODIS\V1\Installer.exe'
            $s1.Save()
            $s2 = $wsh.CreateShortcut($neutral)
            $s2.TargetPath = (Join-Path $env:SystemRoot 'notepad.exe')
            $s2.Save()
            # the toolkit's own launcher survives even when a target looks
            # suspicious - by name and by its own folder
            $s3 = $wsh.CreateShortcut($ours)
            $s3.TargetPath = 'C:\Program Files\Autodesk\AdODIS\V1\Installer.exe'
            $s3.Save()
            $s4 = $wsh.CreateShortcut($ours2)
            $s4.TargetPath = (Join-Path $script:Root 'UNLOCK-DIGITAL-AdskDoctor.exe')
            $s4.Save()
            # a normal app shortcut inside the user's own profile must never be
            # treated as an Autodesk target (regression: "\adsk" matched "C:\Users\adsk")
            $s5 = $wsh.CreateShortcut($onedrv)
            $s5.TargetPath = (Join-Path $env:USERPROFILE 'AppData\Local\Microsoft\OneDrive\OneDrive.exe')
            $s5.Save()
            $out = Invoke-ToolScript 'Purge.ps1'
            $out | Should -Match 'renamed-office-tool\.lnk'
            $out | Should -Match 'points into'
            $out | Should -Not -Match 'neutral-tool\.lnk'
            $out | Should -Not -Match 'AdskDoctor-should-stay\.lnk'
            $out | Should -Not -Match 'points-at-the-tool\.lnk'
            $out | Should -Not -Match 'onedrive-like\.lnk'
        } finally {
            Remove-Item -LiteralPath $renamed, $neutral, $ours, $ours2, $onedrv -Force -ErrorAction SilentlyContinue
            if ($madeDesk) { Remove-Item -LiteralPath $desk -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'covers every user hive, loaded or offline, for the full removal and the backup' {
        foreach ($n in @('Purge.ps1','Backup.ps1')) {
            $src = Get-Content -LiteralPath (Join-Path $script:Root $n) -Raw
            $src | Should -Match 'HKEY_USERS'
            $src | Should -Match 'NTUSER\.DAT'
            $src | Should -Match 'reg\.exe load'
            $src | Should -Match 'ProfileList'
        }
    }

    It 'every action script writes its own log and honours the switches' {
        foreach ($n in @('Clean.ps1','Repair.ps1','Purge.ps1')) {
            $src = Get-Content -LiteralPath (Join-Path $script:Root $n) -Raw
            $src | Should -Match 'ADSKDOCTOR_NOLOG'
            $src | Should -Match 'ADSKDOCTOR_LOGDIR'
            $src | Should -Match 'Start-Transcript'
            $src | Should -Match 'Stop-Transcript'
        }
    }

    It 'the support bundle picks up the tool operation logs' {
        $doc = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $doc | Should -Match 'UNLOCK DIGITAL\\logs'
    }

    It 'keeps the action list scrollbar out of the UI' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'ScrollViewer VerticalScrollBarVisibility="Hidden"'
    }
}

Describe 'License mode (LicenseMode.ps1)' {
    BeforeAll {
        # A stand-in for AdskLicensingInstHelper.exe. It keeps the products in a
        # small state file, appends every call to calls.log and answers like the
        # real helper: 'list' prints a JSON array, 'change' updates the matching
        # product. A real Autodesk install is NOT required.
        $script:LicStubDir = Join-Path $script:Tmp 'licstub'
        New-Item -ItemType Directory -Force -Path $script:LicStubDir | Out-Null
        $script:LicStub = Join-Path $script:LicStubDir 'AdskLicensingInstHelper.ps1'
        $script:LicStateJson = '[{"feature_id":"ACD","sel_prod_key":"001Q1","sel_prod_ver":"2025.0.0.F","lic_method":4,"lic_server_type":0,"lic_servers":null},{"feature_id":"REVIT","sel_prod_key":"829P1","sel_prod_ver":"2024.0.0.F","lic_method":1,"lic_server_type":1,"lic_servers":["@10.0.0.5"]}]'
        @'
# Stub for AdskLicensingInstHelper - mimics "list" and "change".
# No param() block on purpose: every argument must arrive in $args verbatim
# (a ValueFromRemainingArguments parameter swallows -pv, which PowerShell
# binds to -PipelineVariable, and the call log would lie about the line).
$HelperArgs = @($args)
$stateFile = Join-Path $PSScriptRoot 'state.json'
$logFile   = Join-Path $PSScriptRoot 'calls.log'
Add-Content -Path $logFile -Value (($HelperArgs | ForEach-Object { "[$_]" }) -join ' ')
$state = Get-Content -Raw -Path $stateFile | ConvertFrom-Json
function Emit-State {
    $parts = foreach ($p in $state) { $p | ConvertTo-Json -Depth 5 -Compress }
    Write-Output ('[' + ($parts -join ',') + ']')
}
if ($HelperArgs.Count -gt 0 -and $HelperArgs[0] -eq 'change') {
    $pk = $HelperArgs[[array]::IndexOf($HelperArgs, '-pk') + 1]
    $lm = $HelperArgs[[array]::IndexOf($HelperArgs, '-lm') + 1]
    foreach ($p in $state) {
        if ($p.sel_prod_key -eq $pk) {
            switch ($lm) {
                'USER'       { $p.lic_method = 4 }
                'NETWORK'    { $p.lic_method = 1 }
                'STANDALONE' { $p.lic_method = 2 }
                ''           { $p.lic_method = 0 }
            }
            if ($lm -eq '') { $p.lic_servers = @(); $p.lic_server_type = 0 }
            if ($HelperArgs -contains '-ls') {
                $ls = $HelperArgs[[array]::IndexOf($HelperArgs, '-ls') + 1]
                # like the real helper: an empty -ls clears the stored server list
                if ($ls) { $p.lic_servers = @($ls -split ',') } else { $p.lic_servers = @(); $p.lic_server_type = 0 }
            }
            if ($HelperArgs -contains '-lt') {
                $lt = $HelperArgs[[array]::IndexOf($HelperArgs, '-lt') + 1]
                switch ($lt) {
                    'SINGLE'      { $p.lic_server_type = 1 }
                    'REDUNDANT'   { $p.lic_server_type = 2 }
                    'DISTRIBUTED' { $p.lic_server_type = 3 }
                    ''            { $p.lic_server_type = 0 }
                }
            }
        }
    }
    $parts = foreach ($p in $state) { $p | ConvertTo-Json -Depth 5 -Compress }
    ('[' + ($parts -join ',') + ']') | Set-Content -LiteralPath $stateFile
    Write-Output '{"status": 0, "message": "Success"}'
    exit 0
}
Emit-State
exit 0
'@ | Set-Content -LiteralPath $script:LicStub -Encoding ASCII

        function Reset-LicStub {
            Set-Content -LiteralPath (Join-Path $script:LicStubDir 'state.json') -Value $script:LicStateJson -Encoding ASCII
            Remove-Item -LiteralPath (Join-Path $script:LicStubDir 'calls.log') -Force -ErrorAction SilentlyContinue
        }
        function Get-LicCalls {
            @(Get-Content -LiteralPath (Join-Path $script:LicStubDir 'calls.log') -ErrorAction SilentlyContinue)
        }
        function Get-LicProductState {
            param([string]$Key)
            $st = (Get-Content -Raw -LiteralPath (Join-Path $script:LicStubDir 'state.json')) | ConvertFrom-Json
            $st | Where-Object { $_.sel_prod_key -eq $Key } | Select-Object -First 1
        }
    }

    BeforeEach { Reset-LicStub }

    It 'lists the registered products as JSON for the GUI' {
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-List', '-Json', '-HelperPath', $script:LicStub)
        $j = $out | ConvertFrom-Json
        $j.ok | Should -BeTrue
        $j.count | Should -Be 2
        $names = @($j.products | ForEach-Object { $_.name })
        $names | Should -Contain 'AutoCAD'
        $names | Should -Contain 'Revit'
        ($j.products | Where-Object { $_.productKey -eq '001Q1' }).year | Should -Be 2025
        ($j.products | Where-Object { $_.productKey -eq '829P1' }).method | Should -Be 'NETWORK'
        ($j.products | Where-Object { $_.productKey -eq '829P1' }).servers[0] | Should -Be '@10.0.0.5'
    }

    It 'prints a readable product list for a human' {
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-List', '-HelperPath', $script:LicStub)
        $out | Should -Match 'AutoCAD 2025'
        $out | Should -Match 'Revit 2024'
        $out | Should -Match 'single-user \(sign-in\)'
        $out | Should -Match 'network \(NLM\)'
    }

    It 'a preview never calls change' {
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-HelperPath', $script:LicStub, '-ProductKey', '829P1', '-ProductVersion', '2024.0.0.F', '-LicenseType', 'USER')
        $out | Should -Match 'PREVIEW'
        $out | Should -Match 'Revit 2024'
        @(Get-LicCalls | Where-Object { $_ -match '^\[change\]' }).Count | Should -Be 0
        (Get-LicProductState '829P1').lic_method | Should -Be 1
    }

    It 'applies a switch and verifies it (needs an elevated shell)' {
        if (-not $script:IsAdmin) { Set-ItResult -Skipped -Because 'changing the license type needs an elevated shell'; return }
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-HelperPath', $script:LicStub, '-ProductKey', '829P1', '-ProductVersion', '2024.0.0.F', '-LicenseType', 'USER', '-Apply', '-NoProcessStop')
        $out | Should -Match 'Verified'
        (Get-LicProductState '829P1').lic_method | Should -Be 4
        @(Get-LicCalls) | Should -Contain '[change] [-pk] [829P1] [-pv] [2024.0.0.F] [-lm] [USER] [-lt] [] [-ls] []'
        # switching to USER also clears what a previous network setup left behind
        (Get-LicProductState '829P1').lic_server_type | Should -Be 0
        @((Get-LicProductState '829P1').lic_servers) -join ',' | Should -Be ''
    }

    It 'passes one license server through (single address -> single server)' {
        if (-not $script:IsAdmin) { Set-ItResult -Skipped -Because 'changing the license type needs an elevated shell'; return }
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-HelperPath', $script:LicStub, '-ProductKey', '001Q1', '-ProductVersion', '2025.0.0.F', '-LicenseType', 'NETWORK', '-LicServers', ' 10.0.0.6 ', '-Apply', '-NoProcessStop')
        $out | Should -Match 'Verified'
        @(Get-LicCalls) | Should -Contain '[change] [-pk] [001Q1] [-pv] [2025.0.0.F] [-lm] [NETWORK] [-lt] [SINGLE] [-ls] [@10.0.0.6]'
        (@(Get-LicProductState '001Q1').lic_servers) -join ',' | Should -Be '@10.0.0.6'
    }

    It 'treats a two-address list as a redundant pool' {
        if (-not $script:IsAdmin) { Set-ItResult -Skipped -Because 'changing the license type needs an elevated shell'; return }
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-HelperPath', $script:LicStub, '-ProductKey', '001Q1', '-ProductVersion', '2025.0.0.F', '-LicenseType', 'NETWORK', '-LicServers', '10.0.0.6,10.0.0.7', '-Apply', '-NoProcessStop')
        $out | Should -Match 'Verified'
        @(Get-LicCalls) | Should -Contain '[change] [-pk] [001Q1] [-pv] [2025.0.0.F] [-lm] [NETWORK] [-lt] [REDUNDANT] [-ls] [@10.0.0.6,@10.0.0.7]'
    }

    It 'RESET really clears the stored method (empty values reach the helper)' {
        if (-not $script:IsAdmin) { Set-ItResult -Skipped -Because 'changing the license type needs an elevated shell'; return }
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-HelperPath', $script:LicStub, '-ProductKey', '829P1', '-ProductVersion', '2024.0.0.F', '-LicenseType', 'RESET', '-Apply', '-NoProcessStop')
        $out | Should -Match 'reset'
        @(Get-LicCalls) | Should -Contain '[change] [-pk] [829P1] [-pv] [2024.0.0.F] [-lm] [] [-lt] [] [-ls] []'
        (Get-LicProductState '829P1').lic_method | Should -Be 0
    }

    It 'STANDALONE switches cleanly too and clears leftover server info' {
        if (-not $script:IsAdmin) { Set-ItResult -Skipped -Because 'changing the license type needs an elevated shell'; return }
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-HelperPath', $script:LicStub, '-ProductKey', '829P1', '-ProductVersion', '2024.0.0.F', '-LicenseType', 'STANDALONE', '-Apply', '-NoProcessStop')
        $out | Should -Match 'Verified'
        @(Get-LicCalls) | Should -Contain '[change] [-pk] [829P1] [-pv] [2024.0.0.F] [-lm] [STANDALONE] [-lt] [] [-ls] []'
        (Get-LicProductState '829P1').lic_method | Should -Be 2
        @((Get-LicProductState '829P1').lic_servers) -join ',' | Should -Be ''
    }

    It 'refuses an unknown product key without calling change' {
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-HelperPath', $script:LicStub, '-ProductKey', '999Z1', '-LicenseType', 'USER')
        $out | Should -Match 'not registered'
        @(Get-LicCalls | Where-Object { $_ -match '^\[change\]' }).Count | Should -Be 0
    }

    It 'reports a missing licensing service as clean JSON' {
        $realRoot   = Join-Path ${env:ProgramFiles(x86)} 'Common Files\Autodesk Shared\AdskLicensing'
        $realHelper = Join-Path $realRoot 'Current\helper\AdskLicensingInstHelper.exe'
        $anyHelper  = @(Get-ChildItem -LiteralPath $realRoot -Recurse -Filter 'AdskLicensingInstHelper.exe' -ErrorAction SilentlyContinue)
        if ((Test-Path -LiteralPath $realHelper) -or $anyHelper.Count -gt 0) {
            Set-ItResult -Skipped -Because 'a real AdskLicensingInstHelper is installed here'
            return
        }
        $out = Invoke-ToolScript 'LicenseMode.ps1' @('-List', '-Json')
        $j = $out | ConvertFrom-Json
        $j.ok | Should -BeFalse
        $j.code | Should -Be 'no-helper'
    }

    It 'switch runs land in the operation log; a read-only list does not' {
        $oldNoLog  = $env:ADSKDOCTOR_NOLOG
        $oldLogDir = $env:ADSKDOCTOR_LOGDIR
        try {
            Remove-Item Env:\ADSKDOCTOR_NOLOG -ErrorAction SilentlyContinue
            $env:ADSKDOCTOR_LOGDIR = Join-Path $script:Tmp 'liclogs'
            $null = Invoke-ToolScript 'LicenseMode.ps1' @('-List', '-HelperPath', $script:LicStub)
            $null = Invoke-ToolScript 'LicenseMode.ps1' @('-HelperPath', $script:LicStub, '-ProductKey', '829P1', '-ProductVersion', '2024.0.0.F', '-LicenseType', 'USER')
            $logs = @(Get-ChildItem -LiteralPath $env:ADSKDOCTOR_LOGDIR -Filter 'licensemode-*.log' -ErrorAction SilentlyContinue)
            $logs.Count | Should -Be 1 -Because 'a preview/apply run is logged, a plain listing is not'
            $text = Get-Content -LiteralPath $logs[0].FullName -Raw
            $text | Should -Match 'PREVIEW'
            $text | Should -Match 'transcript end'
            $text | Should -Not -Match 'System error' -Because 'exit with an open transcript writes a fake error line (PowerShell issue 26625)'
        } finally {
            if ($null -ne $oldNoLog)  { $env:ADSKDOCTOR_NOLOG = $oldNoLog }  else { Remove-Item Env:\ADSKDOCTOR_NOLOG  -ErrorAction SilentlyContinue }
            if ($null -ne $oldLogDir) { $env:ADSKDOCTOR_LOGDIR = $oldLogDir } else { Remove-Item Env:\ADSKDOCTOR_LOGDIR -ErrorAction SilentlyContinue }
        }
    }

    It 'is wired into the GUI and the build' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'LicenseMode\.ps1'
        $gui | Should -Match 'LicProductCombo'
        @([regex]::Matches($gui, "licModeTitle\s*=")).Count | Should -BeGreaterOrEqual 2
        $build = Get-Content -LiteralPath (Join-Path $script:Root 'Build-Release.ps1') -Raw
        $build | Should -Match "'LicenseMode\.ps1'"
    }
}

Describe 'In-app GitHub updater' {
    It 'sits in the header next to the download / removal / language buttons' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'x:Name="BtnUpdate"'
        $gui | Should -Match 'BtnUpdate[\s\S]{0,700}BtnLang'
        $gui | Should -Match "bUpdate\s*=\s*'Update'"
        @([regex]::Matches($gui, 'bUpdate\s*=')).Count        | Should -BeGreaterOrEqual 2
        @([regex]::Matches($gui, 'updateAvailable\s*=')).Count | Should -BeGreaterOrEqual 2
    }

    It 'stays offline until asked: nothing downloads without -Download' {
        $upd = Get-Content -LiteralPath (Join-Path $script:Root 'Update.ps1') -Raw
        $upd | Should -Match 'api\.github\.com/repos/'
        $upd | Should -Match "'Es1amAshraf/autodesk-licensing-doctor'"
        $upd | Should -Match '/releases/latest'
        $upd | Should -Match 'if \(-not \$Download\)'
        $upd | Should -Match 'browser_download_url'
        $upd | Should -Not -Match 'http://'
    }

    It 'can use an update manifest when GitHub is unavailable' {
        $upd = Get-Content -LiteralPath (Join-Path $script:Root 'Update.ps1') -Raw
        $upd | Should -Match 'update-config\.json'
        $upd | Should -Match 'manifestUrl'
        $upd | Should -Match 'manifestPath'
        $upd | Should -Match 'sha256Url'
        $upd | Should -Match 'Resolve-Location'
        # A UTF-8 BOM must not make a live update.json unreadable.
        $upd | Should -Match 'RawContentStream'
        $upd | Should -Match 'TrimStart\(\[char\]0xFEFF\)'
        $build = Get-Content -LiteralPath (Join-Path $script:Root 'Build-Release.ps1') -Raw
        $build | Should -Match 'update\.json'
        $build | Should -Match 'portableUrl'
        $build | Should -Match 'sha256Url'
        # JSON is written without a BOM on purpose; .ps1 files still keep theirs.
        $build | Should -Match 'function Save-Json'
        $build | Should -Match 'Save-Json \(Join-Path \$releaseDir ''update\.json'''
        $build | Should -Match 'Save-Json \(Join-Path \$releaseDir ''manifest\.json'''
    }

    It 'uses a local manifest and treats 1.5.2.0 as the same release as 1.5.2' {
        $dir = Join-Path $script:Tmp ('upd-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $payload = Join-Path $dir 'payload'
        New-Item -ItemType Directory -Force -Path $payload | Out-Null
        Set-Content -LiteralPath (Join-Path $payload 'UNLOCK-DIGITAL-AdskDoctor.exe') -Value 'stub' -Encoding ASCII
        $zip = Join-Path $dir 'AdskDoctor-v9.9.9-Portable.zip'
        Compress-Archive -Path (Join-Path $payload '*') -DestinationPath $zip -Force
        $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
        $man = [ordered]@{
            version      = '9.9.9'
            portableUrl  = (Split-Path $zip -Leaf)
            sha256       = $hash
            downloadPage = '.'
        }
        $manPath = Join-Path $dir 'update.json'
        $man | ConvertTo-Json | Set-Content -LiteralPath $manPath -Encoding UTF8

        $out = Invoke-ToolScript -Name 'Update.ps1' -Arguments @('-Check', '-CurrentVersion', '9.9.9.0', '-ManifestPath', $manPath)
        $out | Should -Match 'UPDATERESULT .*available=0'
        $out | Should -Match 'source=manifest'

        $out2 = Invoke-ToolScript -Name 'Update.ps1' -Arguments @('-Check', '-CurrentVersion', '9.9.8', '-ManifestPath', $manPath)
        $out2 | Should -Match 'UPDATERESULT .*available=1'

        $old = $env:ADSKDOCTOR_UPDATEDIR
        try {
            $env:ADSKDOCTOR_UPDATEDIR = Join-Path $dir 'upd'
            $out3 = Invoke-ToolScript -Name 'Update.ps1' -Arguments @('-Download', '-CurrentVersion', '9.9.8', '-ManifestPath', $manPath)
            $out3 | Should -Match 'SHA256 ok'
            $out3 | Should -Match 'UPDATERESULT staged='
        } finally {
            if ($null -eq $old) { Remove-Item Env:\ADSKDOCTOR_UPDATEDIR -ErrorAction SilentlyContinue }
            else { $env:ADSKDOCTOR_UPDATEDIR = $old }
        }
    }

    It 'verifies the SHA256 of the archive against the release SHA256SUMS.txt' {
        $upd = Get-Content -LiteralPath (Join-Path $script:Root 'Update.ps1') -Raw
        $upd | Should -Match 'SHA256SUMS\.txt'
        $upd | Should -Match 'Get-FileHash'
        $upd | Should -Match 'SHA256 mismatch'
    }

    It 'parses staged paths with spaces and free-text errors from the updater' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $fn = [regex]::Match($gui, '(?ms)^function Get-UpdateResult \{.*?^}').Value
        $fn | Should -Not -BeNullOrEmpty
        . ([scriptblock]::Create($fn))

        $r = Get-UpdateResult -Out @(
            'UPDATERESULT staged=C:\ProgramData\UNLOCK DIGITAL\update\staging\v1.5.3 version=1.5.3 apply=C:\ProgramData\UNLOCK DIGITAL\update\apply-update.ps1 source=manifest'
        )
        $r['staged']  | Should -Be 'C:\ProgramData\UNLOCK DIGITAL\update\staging\v1.5.3'
        $r['apply']   | Should -Be 'C:\ProgramData\UNLOCK DIGITAL\update\apply-update.ps1'
        $r['version'] | Should -Be '1.5.3'

        $r = Get-UpdateResult -Out @('UPDATERESULT error=github: feed 404 with spaces')
        $r['error'] | Should -Be 'github: feed 404 with spaces'
    }

    It 'replaces the running copy through a generated apply script that waits for the app to exit' {
        $upd = Get-Content -LiteralPath (Join-Path $script:Root 'Update.ps1') -Raw
        $upd | Should -Match 'apply-update\.ps1'
        $upd | Should -Match 'Wait-Process'
        $upd | Should -Match 'UNLOCK-DIGITAL-AdskDoctor\.exe'
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'Get-UpdateCheck'
        $gui | Should -Match 'UPDATERESULT'
        $gui | Should -Match "'-WaitPid'"
        $gui | Should -Match 'Quote-Arg \(\[string\]\$_\)'
    }

    It 'ships the updater and the compiled launcher exe in every download' {
        $build = Get-Content -LiteralPath (Join-Path $script:Root 'Build-Release.ps1') -Raw
        @([regex]::Matches($build, "'Update\.ps1'")).Count | Should -BeGreaterOrEqual 2
        $build | Should -Match 'runtimePayload = @\(\$exe\)'
        $build | Should -Match 'Copy-Item \$runtimePayload \$sPort'
        $build | Should -Match 'Copy-Item \$runtimePayload \$sPayload'
        $build | Should -Match 'Copy-Item \$exe \$sProj -Force'
    }
}

Describe 'Component update inside Repair' {
    It 'targets the latest official ADLS and Identity Manager builds with versioned download paths' {
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match "TargetAdlsVersion\s*=\s*\[version\]'17\.3\.0\.17644'"
        $repair | Should -Match "TargetIdmVersion\s*=\s*\[version\]'1\.21\.2\.2'"
        $repair | Should -Match 'AdskLicensingInstaller-win-17\.3\.0\.17644\.zip'
        $repair | Should -Match '1\.21\.2\.2/AdskIdentityManager-UCT-Installer\.exe'
        $repair | Should -Match 'AdskIdentityManager-UCT-Installer-\$\(\$script:TargetIdmVersion\)\.exe'
    }

    It 'reports outdated components in -CheckOnly and passes update-aware Present flags to Invoke-Pkg' {
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'CHECKRESULT_OUTDATED outdated='
        $repair | Should -Match '-Present \(\$adlsOk -and -not \$adlsUpdateNeeded\)'
        $repair | Should -Match '-Present \(\$idmOk -and -not \$idmUpdateNeeded\)'
        $repair | Should -Match 'if \(-not \$adlsOk -and -not \$AdlsInstaller\)'
        $repair | Should -Match 'if \(-not \$idmOk -and -not \$IdentityInstaller\)'
    }

    It 'GUI Get-RepairCheck parses CHECKRESULT_OUTDATED so Repair auto-downloads updates' {
        $gui = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw
        $gui | Should -Match 'CHECKRESULT_OUTDATED outdated='
        $gui | Should -Match '\$check\.Outdated'
    }

    It 'website/update.json declares valid official component feed entries and Repair validates Autodesk hosts' {
        $mf = Get-Content -LiteralPath (Join-Path $script:Root 'website\update.json') -Raw | ConvertFrom-Json
        ([version]$mf.components.adls.version -ge [version]'17.3.0.17644') | Should -BeTrue
        $mf.components.adls.url | Should -Match '^https://([a-z0-9-]+\.)*autodesk\.(com|net)/'
        ([version]$mf.components.identityManager.version -ge [version]'1.21.2.2') | Should -BeTrue
        $mf.components.identityManager.url | Should -Match '^https://([a-z0-9-]+\.)*autodesk\.(com|net)/'

        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'function Resolve-ComponentTargets'
        $repair | Should -Match 'autodesk\\\.\(com\|net\)'
    }

    It 'uses native curl.exe with atomic .part staging for fast installer downloads' {
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'function Invoke-FastDownload'
        $repair | Should -Match 'System32\\curl\.exe'
        $repair | Should -Match '\$OutPath \+ ''\.part'''
    }

    It 'Invoke-Pkg does not shadow PowerShell automatic $args inside Step scriptblock' {
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $block = [regex]::Match($repair, '(?s)function Invoke-Pkg \{(.*?)\r?\n\}').Groups[1].Value
        $block | Should -Not -Match '\[string\]\$Args\b'
        $block | Should -Match '\[string\]\$InstallerArgs\b'
    }

    It 'detects and cleans ODIS/AdSSO/ADP IFEO Debugger=Blocked keys' {
        $diag  = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $clean = Get-Content -LiteralPath (Join-Path $script:Root 'Clean.ps1') -Raw
        foreach ($src in @($diag, $clean)) {
            $src | Should -Match 'ProcessManager'
            $src | Should -Match 'DownloadManager'
            $src | Should -Match 'install_manager'
            $src | Should -Match 'install_helper_tool'
            $src | Should -Match 'LogAnalyzer'
            $src | Should -Match 'adsso'
        }
    }

    It 'detects broken AdODIS or exit code 356 and repairs it cleanly' {
        $diag   = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $gui    = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor-GUI.ps1') -Raw

        $diag   | Should -Match 'Bootstrap exit code:\\s\*356'
        $repair | Should -Match 'AdODIS-installer\.exe'
        $repair | Should -Match 'RemoveODIS\.exe'
        $repair | Should -Match "\`$missingNames \+= 'ODIS'"
        $gui    | Should -Match "'ODIS'"
        $gui    | Should -Match 'UNLOCK-DIGITAL-AdskDoctor\.exe'
    }

    It 'verifies AdSSO Authenticode signature in Test-AdssO and falls back to Run-GUI.cmd in Update.ps1' {
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $block  = [regex]::Match($repair, '(?s)function Test-AdssO \{(.*?)\r?\n\}').Groups[1].Value
        $block  | Should -Match 'Test-AutodeskSignature'
        $repair | Should -Not -Match 'Test-AutodeskSigned'

        $upd = Get-Content -LiteralPath (Join-Path $script:Root 'Update.ps1') -Raw
        $upd | Should -Match 'Run-GUI\.cmd'
    }

    It 'Build-Release.ps1 publishes lightweight C# WPF artifact when dotnet SDK is present' {
        $build = Get-Content -LiteralPath (Join-Path $script:Root 'Build-Release.ps1') -Raw
        $build | Should -Match 'AdskDoctor\.Wpf\.csproj'
        $build | Should -Match 'AdskDoctor-v\$Version-Wpf\.zip'
    }

    It 'weekly component updater workflow validates Autodesk host before updating website/update.json' {
        $wf = Get-Content -LiteralPath (Join-Path $script:Root '.github\workflows\update-components.yml') -Raw
        $wf | Should -Match 'winget-pkgs'
        $wf | Should -Match 'autodesk\\\.\(com\|net\)'
        $wf | Should -Match 'website/update\.json'
    }

    It 'verifies Identity Manager signature, stops AdskIdentityManager, and clears Identity Services cache' {
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'Test-AutodeskSignature \$idmExe'
        $repair | Should -Match "'AdskIdentityManager'"
        $repair | Should -Match 'Autodesk\\Identity Services'
    }

    It 'removes broken AdskIdentityManager folder before reinstalling and falls back to inner installer if UCT skips' {
        $repair = Get-Content -LiteralPath (Join-Path $script:Root 'Repair.ps1') -Raw
        $repair | Should -Match 'Remove broken AdskIdentityManager folder before reinstalling'
        $repair | Should -Match 'AdskIdentityManager-UCT-Installer\\x64\\AdskIdentityManager\\AdskIdentityManager-Installer\.exe'
        $repair | Should -Match 'Identity Manager \(direct fallback\)'
    }

    It 'flags NAT64/IPv6 (64:ff9b::) resolution on Autodesk endpoints as a potential Error 3030 cause' {
        $diag = Get-Content -LiteralPath (Join-Path $script:Root 'AdskDoctor.ps1') -Raw
        $diag | Should -Match '64:ff9b::'
        $diag | Should -Match 'Error 3030'
        $diag | Should -Match 'ms_tcpip6'
    }

    It 'Protect-DirectoryAcl in Update.ps1 only uses (OI)(CI) on containers and not on files' {
        $upd = Get-Content -LiteralPath (Join-Path $script:Root 'Update.ps1') -Raw
        $upd | Should -Match 'PathType Container'
        $upd | Should -Match '\*S-1-5-32-544:F'
        $upd | Should -Match 'apply-update-\{0\}\.ps1'
    }

    It 'Purge.ps1 stops AdskAccessService/ADPClientService before folder sweep and warns cleanly on locked folders' {
        $purge = Get-Content -LiteralPath (Join-Path $script:Root 'Purge.ps1') -Raw
        $purge | Should -Match 'AdskAccessService'
        $purge | Should -Match 'ADPClientService'
        $purge | Should -Match 'Partial remove'
    }

    It 'website/run.ps1 one-line launcher parses cleanly, verifies SHA256 from update.json, and launches AdskDoctor-GUI.ps1' {
        $runPath = Join-Path $script:Root 'website\run.ps1'
        Test-Path -LiteralPath $runPath | Should -BeTrue
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($runPath, [ref]$null, [ref]$errs)
        $errs.Count | Should -Be 0
        $raw = Get-Content -LiteralPath $runPath -Raw
        $raw | Should -Match 'https://adskdoctor\.unlockdigital\.online/update\.json'
        $raw | Should -Match 'Get-FileHash'
        $raw | Should -Match 'AdskDoctor-GUI\.ps1'
    }
}
