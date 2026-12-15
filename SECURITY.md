# Security Policy

## Supported Versions

Only the latest released version of **AdskDoctor (Licensing Doctor for Autodesk® software)** receives security updates and fixes.

| Version | Supported |
| ------- | --------- |
| 1.5.x   | :white_check_mark: |
| < 1.5   | :x: |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities, credential leaks, or unsafe privilege-escalation bugs.

Instead, please report them privately via:
- **GitHub Private Vulnerability Reporting** (`Security` → `Advisories` → `Report a vulnerability` on this repository), or
- Email: `eslamashrafethical@gmail.com`

Please include:
1. A clear description of the issue and potential impact.
2. Steps to reproduce or a proof-of-concept.
3. Affected file(s) and version.

We aim to acknowledge reports within **48 hours** and provide a fix or mitigation plan as quickly as possible.

## Security Design Principles

- **Zero bundled third-party binaries:** Official Autodesk installers are downloaded at runtime strictly from verified `autodesk.com` / `autodesk.net` HTTPS endpoints.
- **Authenticode verification:** Downloaded components and local executables are verified via `Get-AuthenticodeSignature` where applicable.
- **Reversible state:** Registry/service/file cleanups capture a snapshot first so changes can be rolled back via `Restore.ps1`.
- **SHA256 verification:** Every release ships with `SHA256SUMS.txt` and GitHub Actions build provenance.
