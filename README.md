# ThinkNet FiberOps releases

The list of FiberOps versions and what each one brings. FiberOps servers read it to offer
updates on their **Updates** screen.

- `releases.json`: the versions, their release notes, and the image for each, pinned by digest.
- `releases.json.sig`: an Ed25519 signature of `releases.json` (base64). Servers refuse the list
  if the signature does not match ThinkNet's public key, which ships with FiberOps.

This repository is written by the release workflow. Do not edit it by hand: an edited list
would fail the signature check on every server.
