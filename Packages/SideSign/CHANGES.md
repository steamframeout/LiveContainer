# SideSign in iRAM+

A copy of https://github.com/SideStore/SideSign at commit 752d1ef, licensed GPL-3.0 (see README.md).
The command-line tool and tests are left out.

Changes, 26 December 2026:

- `SideSignHeaders.GrandSlam` has `clientName` and `clientBundleID`.
- `sendAuthenticationRequest` sends them with the `init` and `complete` steps.
