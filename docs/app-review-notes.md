# Notes for App Review

Text for the "Notes" field in App Store Connect when a build goes to review.

Kelpie connects to Herdr running on the reviewer's own computer over SSH, so most of the app needs
a machine set up first. Two ways in:

- **Try the demo** (on the first screen) runs the whole app on made-up agents and made-up machines.
  Nothing connects and no account is needed. It covers every screen a reviewer needs to see:
  the agent list, a terminal, answering a prompt, and the machines menu.
- **Add a machine** pairs the phone with a computer by scanning a code that the `kelpie-pair`
  command shows on that computer. It needs a Mac running Herdr and `kelpie-pair`, which a reviewer
  won't have, so the demo stands in for it. "Enter by hand" is the same without the camera.

The camera is used only to read that pairing code; images never leave the phone (see PRIVACY.md).
