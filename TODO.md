# TODO

- [ ] Clean upgrades for vendor-installed tools
- [ ] DID-related simplification

## 1. Clean upgrades for vendor-installed tools

The vendor installers are *install* scripts, not *update* scripts: when a
newer version is found we simply re-run them over the existing prefix, and
files from the previous release can survive (old libs, helpers, bundled
modules).

State of the tools:

- Single-binary installs (bun, deno, lazydocker, starship, plus the custom
  lazygit/mouseless/zellij/git-assembler installs): the installer overwrites
  one file, so stale-file risk is near zero.
- Tree installs we control (nvim, Telegram, Zen): already solved - the new
  tree is assembled beside the prefix and swapped in with renames
  (`install_tree`).
- Tree installs by vendor scripts (opencode, pi, omp): the actual risk.

Complications to resolve before choosing an approach:

- `HOME` is conflated with the install directory: vendor installers run with
  `HOME="$dir"`, so any config/cache they write lands in the prefix and a
  blind wipe would destroy it. Runtime uses the user's real `HOME`, so this
  is mostly installer junk - but it must be verified per tool, especially pi
  (binary lives under `.pi/agent/`).
- Vendor update commands (`bun upgrade`, `deno upgrade`, `opencode upgrade`,
  `pi update`, `omp update`, ...) are not a uniform substitute: they can be
  interactive, absent in older versions, use a different version channel than
  our checks, and do not necessarily clean stale files either. Several tools
  (zellij, lazygit, starship, ...) have no updater at all.

Candidate approaches (not decided):

- [ ] Clean-slate: wipe the prefix (keeping the receipt) before running the
      vendor installer.
- [ ] Staging + atomic swap for vendor trees, like `install_tree`.
- [ ] Prefer vendor update commands where they exist.
- [ ] Leave as is and accept stale files.

Next step: read-only investigation per vendor tool - inventory what a fresh
install puts in the prefix, then plant a marker file and re-run the installer
to see whether it cleans or overwrites. Only then decide per tool.

## 2. DID-related simplification

The current setup can be simplified, but there is no clear strategy yet.
Details will be added when the direction is decided.
