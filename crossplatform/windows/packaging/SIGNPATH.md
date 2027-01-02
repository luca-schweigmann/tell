# Windows signing and distribution

The **Microsoft Store (MSIX)** is the primary distribution channel for signed Windows builds.
[`package-msix.ps1`](package-msix.ps1) builds an unsigned upload package with the Partner Center identity.
Microsoft signs the package after acceptance. The GitHub Setup and portable ZIP remain unsigned previews.

## Optional Authenticode signing for GitHub previews (inactive)

SignPath Foundation declined the initial free OSS application due to early public repository visibility.
Store signing does not require SignPath.

For builds that include Setup and the portable ZIP, `.github/workflows/windows-release.yml` requests
[SignPath](https://signpath.org) signing when the repository variable `SIGNPATH_ORGANIZATION_ID` is set.
Store-only builds skip these steps.

### 1. SignPath portal

| Setting | Value |
| --- | --- |
| Project slug | `tell` |
| Repository URL | `https://github.com/luca-schweigmann/tell` |
| Trusted build system | predefined **GitHub.com**, linked to the project (GitHub Actions connector) |
| Artifact configuration slug | `tell-windows` |
| Artifact configuration content | upload [`signpath-artifact-config.xml`](signpath-artifact-config.xml) |
| Signing policy slug | `release-signing`, with manual approval by an approver |
| API token | of a user with **submitter** permission on this project and policy |

The artifact configuration enforces `ProductName = Tell` and `ProductVersion = ${productVersion}` on both signed
files. The workflow passes `productVersion` from `Cargo.toml`. Upload the XML again whenever it changes.

All team members need MFA enabled, and the
[code signing policy](../../../README.md#code-signing-policy) must stay on the project home page.

### 2. Activate (once)

Set the secret first, because the organization variable switches signing on. Both commands prompt for the value,
so it does not end up in the shell history.

```sh
gh secret set SIGNPATH_API_TOKEN -R luca-schweigmann/tell
gh variable set SIGNPATH_ORGANIZATION_ID -R luca-schweigmann/tell
```

Only if the portal uses different slugs than the defaults:

```sh
gh variable set SIGNPATH_PROJECT_SLUG -R luca-schweigmann/tell --body "tell"
gh variable set SIGNPATH_POLICY_SLUG -R luca-schweigmann/tell --body "release-signing"
gh variable set SIGNPATH_ARTIFACT_CONFIG_SLUG -R luca-schweigmann/tell --body "tell-windows"
```

To switch signing off again: `gh variable delete SIGNPATH_ORGANIZATION_ID -R luca-schweigmann/tell`.

### 3. Run and verify

```sh
gh workflow run windows-release.yml -R luca-schweigmann/tell
gh run watch -R luca-schweigmann/tell
```

1. Approve the signing request in SignPath. The workflow waits up to 60 minutes.
2. The run fails unless `Tell-win-x64-Setup.exe` and `current/tell.exe` from the portable zip both have a `Valid`,
   timestamped signature and the expected product metadata.
3. The run summary shows the signing request, signer subject, thumbprint, timestamp authority and `SHA256SUMS.txt`.
4. Download the artifact `tell-win-x64-signed` (packages, `SHA256SUMS.txt` and WinGet manifests with the signed
   hashes). Publish these, not the unsigned `tell-win-x64` artifact.

To check a downloaded file on Windows:

```powershell
Get-AuthenticodeSignature .\Tell-win-x64-Setup.exe | Format-List Status, SignerCertificate, TimeStamperCertificate
```

### Scope

One approval signs `Tell-win-x64-Setup.exe` and `current/tell.exe` inside `Tell-win-x64-portable.zip`.
Not signed:

- the files inside the Velopack `.nupkg`, so the `tell.exe` that `Setup.exe` installs and that updates deliver
- the launcher `Tell.exe` and `Update.exe` in the root of the portable zip
- `Tell-win-x64.msix` and the update feed

Signing inside the Velopack package is an optional follow-up. It has to happen while `vpk` builds the package and
therefore needs additional signing requests, which is only practical if automated approval is enabled.
