# Briglia for Mac

Briglia for Mac installs and runs [Briglia](https://briglia.dev) on a Mac, without Terminal. It keeps Briglia running in the background and up to date, and lets you talk to it from your iPhone or Telegram.

**For Macs with Apple silicon (M1 or later), macOS 14 or later.** Download it from [briglia.dev/mac](https://briglia.dev/mac).

> **Briglia will have full access to your Mac.** It acts on its own and does not ask before each action. Read what that means on [briglia.dev/mac](https://briglia.dev/mac) and in the [terms](https://briglia.dev/terms) before you install it.

## The source

This repository holds the source of Briglia for Mac, **available to inspect** under the [Business Source License 1.1](LICENSE). It is not open-source software. A plain-language summary of the licence is on [briglia.dev/license](https://briglia.dev/license).

The copyright holder and licensor is Perma Evidence SA.

## Releases

- **Where:** releases are published here, under Releases. The download page links to the current one.
- **Signing:** each release is built and signed in this repository's own release workflow:
  - Apple Developer ID signing and Apple notarization;
  - a signed release manifest with each file's SHA-256 and code identities;
  - a check of the published files against what was signed.
- **Two approvals:** a release needs two separate approvals from the owner, one before signing and one before publishing.
- **Updates:** the app installs an update only when you click Update, and only when our update service has confirmed that release, four hours after it was published. A release we withdraw is never offered or installed.
- **Checking a download:** briglia.dev/mac shows how to check a download on a Mac without developer tools.

## Security

To report a security problem, use GitHub's private advisory form on this repository, or see [briglia.dev/security](https://briglia.dev/security).
