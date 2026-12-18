# upd-tools

Installer, updater and uninstaller for the developer CLI tools used on this
machine.

Every tool gets its own prefix, so a vendor installer can never write outside
of it, and the launcher directory only contains symlinks into those prefixes.

| Mode                   | Prefix                  | Launcher                  |
| ---------------------- | ----------------------- | ------------------------- |
| production (default)   | `/opt/<tool>`           | `/usr/local/bin/<tool>`   |
| development (`--dev`)  | `$PWD/.local/opt/<tool>`| `$PWD/.local/bin/<tool>`   |

## Tools

| Tool          | Upstream                                                  |
| ------------- | --------------------------------------------------------- |
| bun           | <https://bun.sh>                                          |
| deno          | <https://deno.com>                                        |
| lazygit       | <https://github.com/jesseduffield/lazygit>                 |
| lazydocker    | <https://github.com/jesseduffield/lazydocker>              |
| mouseless     | <https://github.com/jbensmann/mouseless>                   |
| starship      | <https://starship.rs>                                     |
| zellij        | <https://zellij.dev>                                      |
| opencode      | <https://opencode.ai>                                     |
| pi            | <https://pi.dev>                                          |
| omp           | <https://omp.sh>                                          |
| nvim          | <https://neovim.io>                                       |
| telegram      | <https://desktop.telegram.org>                             |
| zen           | <https://zen-browser.app>                                 |
| git-assembler | <https://www.thregr.org/wavexx/software/git-assembler/>    |

## Requirements

- Linux. Most tools publish x86_64 builds; some also have aarch64.
- `bash`, `curl`, `tar`, `xz` and `python3` (git-assembler is a Python script).
- root for production mode, which writes to `/opt` and `/usr/local/bin`.
- docker, optional: only for `--docker` and the container tests.

The same prerequisites are checked in every mode, and all missing ones are
reported at once.

## Usage

Install or update everything under `/opt` (the default action):

```sh
sudo ./update-tools.sh
```

Remove everything from `/opt` and its links:

```sh
sudo ./update-tools.sh uninstall
```

Options:

```sh
./update-tools.sh --dev            # install under $PWD/.local/opt instead
./update-tools.sh --only bun,pi    # only handle the named tools
./update-tools.sh --force          # reinstall even when up to date
./update-tools.sh --dry-run        # print what would be done, change nothing
./update-tools.sh --list           # list the known tools
./update-tools.sh --docker         # validate production mode in a container
```

`--docker` is an add-on to production mode: it cannot be combined with
`--dev` or with `uninstall`. When docker is missing or unusable it warns and
exits successfully.

`uninstall` removes everything an installation created: the prefix, the
launcher links (including `vi`/`vim` for nvim) and, in development mode, the
empty `.local` skeleton.

## How updates are decided

Before installing, the version already present in the prefix is compared with
the latest upstream release; when nothing is newer the tool is skipped. Only
the prefix is inspected for the installed version, never the launcher links.

- Installed versions come from the tool's own `--version` output when it has
  one, and otherwise from a `.installed-version` receipt written at install
  time (mouseless and Telegram Desktop cannot report their version).
- Latest versions come from GitHub releases, the opencode and pi release
  endpoints, the GitLab releases API (git-assembler) and Telegram's download
  redirect.

`--force` bypasses the comparison. Tree-based installs (nvim, Telegram, Zen)
assemble the new release beside the prefix and swap it in with renames, so a
failed copy never leaves a half-installed tool.

## Testing

```sh
./test-update-tools.sh          # quick run, small tool subset
./test-update-tools.sh --full   # install every tool
./test-update-tools.sh --keep   # keep the logs
```

Every scenario runs in an isolated environment and the harness prints a
pass/fail table:

- dev mode on the host in a throwaway directory: install, skip, uninstall
- production dry-runs on the host (never touches `/opt`)
- production in a docker container: install, skip, uninstall, leftover check
- docker-in-docker simulations: docker absent, docker present but unusable
  for a user, docker usable

The container scenarios are skipped when docker is not available.

## Repository layout

```text
update-tools.sh        installer, updater and uninstaller
test-update-tools.sh   test harness
test/Dockerfile.*      images for the docker-in-docker simulations
```

## License

Distributed under the MIT License (SPDX: `MIT`). See [LICENSE](LICENSE).
