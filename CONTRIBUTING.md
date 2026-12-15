# Contributing to AdskDoctor

Thank you for helping improve **AdskDoctor (Independent Licensing Doctor for Autodesk® software)**!

## Guidelines

1. **Official Components Only:** Never bundle third-party or proprietary binaries, cracks, patches, or bypasses in pull requests. Component downloads must target official `autodesk.com` / `autodesk.net` HTTPS hosts only.
2. **Safe & Reversible Changes:** Any script that modifies system state (`Clean.ps1`, `Repair.ps1`, `Set-LicenseMode.ps1`) must respect `-WhatIf` / dry-run modes and preserve rollback compatibility with `Backup.ps1` / `Restore.ps1`.
3. **PowerShell 5.1 Compatibility:** All `.ps1` scripts must parse and run cleanly on Windows PowerShell 5.1+ (no PowerShell 7-only syntax in core scripts).
4. **Tests Required:** Add or update Pester tests in `tests/AdskDoctor.Tests.ps1` for every bug fix or new diagnostic/repair rule.

## Running Checks Locally

```powershell
# Run the full Pester test suite
Invoke-Pester -Path .\tests\AdskDoctor.Tests.ps1 -Output Detailed

# Optional: build the .NET 8 WPF wrapper
dotnet build .\src\AdskDoctor.Wpf\AdskDoctor.Wpf.csproj -c Release
```

## Pull Request Process

1. Fork the repository and create a feature branch from `main`.
2. Make focused, well-tested changes.
3. Ensure `ci.yml` (Pester + PSScriptAnalyzer + WPF build) passes.
4. Open a Pull Request describing the real-world issue or improvement.
