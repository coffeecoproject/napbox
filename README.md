# napbox

[中文](README.zh-CN.md)

Local dev environments for coding agents on Apple silicon Macs, without Docker.

napbox reads a project's compose file and gives every git worktree its own isolated set of services (databases, object storage, backends). Host ports are assigned by napbox and stay fixed for that environment. Idle environments go to sleep and wake up on the next connection. Agents drive it through MCP tools; scripts use the `napbox` command.

It is built on Apple's open-source [Containerization](https://github.com/apple/containerization) framework: one lightweight Linux VM per environment, with all its services in it.

**Status: 0.1.15, early.** Used daily on one machine for several projects (PostgreSQL with PostGIS, Redis, MinIO, Go and Node backends, nginx front ends). Expect rough edges.

## Why

Run a few coding agents in parallel, each in its own worktree, with Docker compose, and you hit three things:

- **Port clashes.** compose files hardcode host ports, so the second worktree's `up` fails on 5432. If they share one database instead, one agent's migration breaks another's data.
- **Memory that never comes back.** While any container is running, the Docker Desktop VM keeps all the memory you gave it, and agents rarely stop what they started.
- **Agents fumbling with Docker.** They assemble `docker compose` commands, guess ports and leave containers behind.

With napbox, each worktree gets its own services from the same compose file, on ports that never clash and stay fixed until you `down` it. Idle environments sleep and give their memory back; the next connection wakes them, and a database is usually ready in about a second. A new worktree can start with a copy of main's data. Agents use MCP tools and get JSON back.

To see it in a couple of minutes, try the [demo project](examples/demo).

## Requirements

- macOS 26 or later, Apple silicon
- Node.js 22.22 or later
- Claude Code for the plugin, or Codex for the MCP tools (the `napbox` command works without either)

## Install

In Claude Code:

```
/plugin marketplace add coffeecoproject/napbox
/plugin install napbox@napbox
```

The first time an agent needs services, napbox reports that it is not set up and the agent calls the `setup` tool (Claude Code asks you first). Setup:

- downloads the Kata Containers kernel package from GitHub (about 700 MB, checked against a fixed checksum) and runc (about 10 MB), and pulls the vminit image from ghcr.io;
- asks macOS to install Rosetta if it is missing (for x86 programs inside the VM);
- copies `napboxd` to `~/Library/Application Support/napbox/` and registers it as a login item (`~/Library/LaunchAgents/io.github.coffeecoproject.napbox.plist`).

In Codex:

```
npx napbox setup codex
```

This runs the same setup and adds napbox's MCP tools to Codex (with `codex mcp add`). Codex gets the tools only: the skill and the hooks (telling the agent its ports when a session starts, stopping `docker compose up`) are part of the Claude Code plugin.

Without an agent: `npx napbox setup`.

## How it works

- **One environment per worktree.** Environments are named `<project>/<worktree>` (the main checkout is `<project>/main`). Two worktrees of the same project run side by side without port clashes.
- **Ports.** In compose, write only the container port (`- "5432"`). napbox assigns a host port on `127.0.0.1` and keeps it for the environment across sleep, wake, `up` again, napboxd restarts and profile changes. It is released only on `down`. Other worktrees and temporary environments get other ports, so read them from `napbox env` instead of hard-coding them. When a service needs its own address on the host (for example to build links a browser opens), write `${NAPBOX_API_3100}` in `environment` or `env_file`; napbox replaces it with the address this environment was given (`127.0.0.1:41217`) when the service starts.
- **A hostname for the browser.** Each environment also gets a hostname such as `feat-x--crocwork.localhost`, which resolves to the Mac with no setup. Browsers keep cookies per hostname, not per port, so use it for page addresses: with several worktrees open in one browser, signing in to one does not sign you out of another. Every port has `NAPBOX_API_3100_SITE=feat-x--crocwork.localhost:41217`, and the hostname alone is `NAPBOX_HOSTNAME`; compose can reference them too (`PUBLIC_ORIGIN: http://${NAPBOX_API_3100_SITE}`). Programs still connect to services on `127.0.0.1`. napbox holds each port on both `127.0.0.1` and `[::1]`.
- **Ports for processes on the Mac.** When the project's own programs that run on the Mac (a dev backend, the backend and web pages that end-to-end tests start) also need their own ports per worktree, add `x-napbox: {host_ports: [server, web]}` at the top level of compose. Each name gets one port, exposed as `NAPBOX_HOST_SERVER=41230` (just the port number), and it stays fixed until `down` like service ports. napbox does not hold these ports; the project's programs listen on them. napbox checks a port is free when it assigns it; if another program takes it later, the project's program fails to start with "address in use". Names use lowercase letters, digits and underscores, start with a letter, and must not end in `_<digits>` or `_<digits>_site`.
- **Data from the main checkout.** Add `x-napbox: {seed: [pgdata, s3data]}` at the top level of compose to give a new worktree the main checkout's data (accounts, uploaded files) instead of empty volumes. Each time a worktree's environment stops cleanly (idle sleep, `napbox sleep`, napboxd quitting), napbox keeps an APFS clone of those volumes as its snapshot; the first `up` in a new worktree copies the main checkout's latest snapshot, without stopping or pausing it. It takes milliseconds and no extra disk space until either side writes. If the main checkout has no snapshot yet, `up` fails with `snapshot_not_found` rather than starting with empty volumes. A stop only counts as clean when every service exits within its `stop_grace_period` (10 seconds unless set) and the disk sync succeeds; otherwise no snapshot is taken, and `status` shows why under `snapshotError` (the `snapshot_not_found` message repeats it). For a service that is slow to stop, first check its log for what it waits on (some waits can be turned off); give it a longer `stop_grace_period` only for the time it really needs. One-off services such as migrations run again on the copied data.
- **Sleep.** After 30 minutes without connections an environment sleeps and its memory goes back to macOS. The next connection to one of its ports wakes it; that connection waits only until the service it connects to (and the services that one depends on) is ready, usually about a second for a database, while the rest of the environment keeps starting. Services start one by one in dependency order, so a service later in that order also waits for the ones before it to start. If any of those services has a `develop.watch` sync rule, the connection waits for the whole environment, so files changed while it slept are already synced.
- **Changes to compose.** An environment runs on the definition read at the last `napbox up`; waking does not re-read compose. After changing compose, or a file it reads (`.env`, an `env_file`, `.napbox.yaml`), run `napbox up` again for it to take effect. Until then, `composeChanged` in `napbox status` lists the files that changed; `napbox reset` fails with `compose_changed`, and a `develop.watch` rebuild is put off until the next `up`, so that one-shot services such as migrations are not re-run with new code against the old definition. Only files are compared, not the shell's environment variables; in `.env` only the variables compose uses count, so editing app settings kept there does not.
- **Temporary environments.** `napbox up --temp <name>` starts a throwaway environment next to the dev one (an empty test database, for example), and `napbox down --temp <name>` deletes it. Since its data is deleted right away, `down` powers off its VM without waiting for services to shut down. `napbox run <service>` starts a one-off environment, runs one service in the foreground and returns its exit code. Repeat `--temp` to start a group (one per parallel test worker, say): when the memory limits of all running VMs add up to more than 70% of the Mac's memory, temporary environments wait in line, a whole group at a time, until others stop.
- **Builds.** `build:` is built inside a dedicated VM with BuildKit; the build cache is shared by all environments. The images an environment builds are its own: other environments, temporary ones included, don't use them. `down` deletes them, and the next `up` builds again, reusing the cache for unchanged steps. Images the Dockerfile uses (`FROM`, `COPY --from`, the `# syntax=` frontend) are pulled into napbox's image store like service images and not looked up again once they are there, so builds work offline; as with Docker without `--pull`, a tag updated upstream is not picked up unless the service sets `build.pull: true`, which pulls them again on every build.
- **Images for x86 servers.** With `platform: linux/amd64` on a service, its image is pulled or built for x86 and runs on the Mac under Rosetta, so what you test locally is what you ship. `napbox save -o images.tar` builds the images in compose (or pulls the ones without `build`) and writes a tar that `docker image load` reads. In the tar an image is named by the service's `image`, or `<project>-<service>:latest` without one, where the project name follows compose (`COMPOSE_PROJECT_NAME`, then the top-level `name`, then the name of the compose file's directory); the JSON output lists each image's digest, which is the image ID after loading when the server's Docker uses the containerd image store. `save` starts no environment and leaves the dev environment alone; the images it builds are deleted once exported, and the build cache is kept. Uploading and deploying stay with the project.
- **Network.** Environments cannot reach the host or the local network. `napbox egress none` also cuts off the internet, leaving only the services in the same environment.
- **Programs on the Mac a service needs.** When a service must call a program that listens on the Mac's `127.0.0.1` (a local model proxy, for example), list its port at the top level of compose: `x-napbox: {host_services: [8317]}`. Services reach it at `host.docker.internal:8317`, the same name as in Docker Desktop. napboxd connects to `127.0.0.1:8317` on the Mac for them through the VM's own channel, not the network, so other ports on the Mac and the local network stay unreachable and the program can keep listening on `127.0.0.1` only. Any code in that environment can use the listed program, temporary environments included; in `egress none` connections to it are refused. Environments created with `confine: true` cannot list host services.
- **Dev accounts.** Every environment has its own hostname and ports, so passwords saved in the browser or keychain don't fill in on another branch. Every project keeps a fixed set of dev accounts, lists them in a file in the repository, and registers that file at the top level of compose: `x-napbox: {dev_accounts: docs/dev-accounts.md}` (relative to the compose file's directory). The results of `up`, `env` and `status` carry its absolute path as `devAccounts`, `napbox env` ends with a `#` comment naming it, and the plugin tells the agent at session start, so the agent takes accounts from there instead of asking. napbox doesn't read the file; if none is registered or the file is missing, the environment still starts and `devAccountsError` says what's wrong and how to fix it (the agent sees it at session start too). Temporary environments (page tests) carry it too; `napbox run` doesn't.
- **Environments owned by another program.** A program that runs coding agents on copies of a project (CodeOS, for example) can create environments itself with the TypeScript client: `new NapboxClient().create({ name: "codeos/goal-12", owner: "codeos", directory: "/path/to/copy" })`. Pass `confine: true` when the agent can edit that copy's compose and must not see anything else on the Mac: every host path napbox would read or mount (compose files, `.env`, `.napbox.yaml`, `env_file`, bind mounts, `secrets` files, the build `context` and Dockerfile, `.dockerignore`, `develop.watch` paths) must resolve, following symlinks, to a path inside `directory`, or `create` fails with `path_outside_directory` and nothing starts. napbox records the copy's real path and checks again before every build and start (wake, `reset`, restarts, `develop.watch` rebuilds), so replacing a folder, or the copy directory itself, with a symlink afterwards stops the environment from starting. The VM only gets the copy itself, so a symlink swapped in after the check resolves inside the VM, not on the Mac. The program owning the environment must keep the agent from deleting or recreating the copy directory itself, since a swap timed between the last check and the VM opening the directory cannot be caught. Results carry `confined: true`. The client checks that napboxd is 0.1.7 or newer before sending `confine`, because older versions ignore it and start the environment unrestricted.

## Commands

All commands print JSON (`napbox status --text` prints a table).

| Command | What it does |
|---|---|
| `napbox up [-f compose] [--build] [--profile P]` | Create or wake the environment, wait until healthy, print ports and variables |
| `napbox env` | Print `export NAPBOX_<SERVICE>_<PORT>=127.0.0.1:<port>` lines (plus `_SITE` and `NAPBOX_HOSTNAME` for the browser), ready for `eval "$(napbox env)"` |
| `napbox status [--text]` | State and ports of napboxd and the environments |
| `napbox logs <service> [--tail N] [-f]` | Service logs, without waking the environment |
| `napbox exec <service> -- <command>` | Run a command in a service (not interactive) |
| `napbox run <service> [-- <command>]` | Run one service once in a throwaway environment |
| `napbox save -o <file> [service...]` | Build and export images as a tar that `docker image load` reads, without starting an environment |
| `napbox reset <volume...> [--from <dir> \| --recycled <keptDataAt\|latest>]` | Empty named volumes, or with `--from` replace them with the latest snapshot of another worktree's environment of the same project, or with `--recycled` bring back data removed within the last 7 days (the old data is kept for 7 days) |
| `napbox sleep` / `napbox down [--main]` | Sleep now / remove the environment (data kept for 7 days; the main checkout's dev environment needs `--main`) |
| `napbox egress <open\|none>` | Switch network access |

`--temp <name>` works with `up`, `env`, `logs`, `exec`, `egress` and `down`.

## Compose support

napbox supports what local dev compose files commonly use, and rejects everything else with an error that says what and why, instead of ignoring it.

Supported: `image`, `build` (`context`, `dockerfile`, `target`, `args`, `pull`), `command`, `entrypoint`, `environment`, `env_file`, `working_dir`, `init`, `shm_size`, `tmpfs`, `pull_policy`, `platform` (`linux/arm64`, `linux/amd64`), `stop_grace_period`, `ports` (container port only), `expose`, `volumes` (named volumes, directories and single files), `depends_on` with conditions, `healthcheck`, `restart`, `profiles`, `develop.watch`, `secrets` (file form), memory limits (`mem_limit`, `deploy.resources.limits.memory`; as in Docker, a service without one is not capped on its own and shares the whole environment's memory), the default network, variable substitution, multiple compose files and YAML merge keys.

Not supported, among others: `read_only`, `cpus`, `pids_limit`, `security_opt`, `privileged`, `cap_add: NET_ADMIN`, `network_mode`, `configs`, the `!reset` and `!override` YAML tags, and `build` options beyond the four above.

## Differences from Docker

- A single service cannot be restarted on its own. When a service restarts under its `restart` policy, the whole environment restarts. Put setup work (create databases, run migrations) in one-shot services that the backend waits for with `condition: service_completed_successfully`.
- Environments cannot reach each other. Services inside one environment can, by service name.
- Several networks are merged into one: all services of an environment can reach each other, and `internal: true` on a network has no effect. To cut off the internet, use `napbox egress none` for the whole environment.
- `napbox run` gives the service its host ports, unlike `docker compose run`.
- Variable substitution reads `.env` only from the directory of the first compose file. When you run from another directory and point at the file with `-f`, the `.env` in the directory you run from is not used for substitution (Docker reads it first); napbox only looks at `COMPOSE_FILE` in it.
- `pull_policy: always` pulls only on a `napbox up` while the environment is not running. A second `up` on a running environment with unchanged compose does not pull, and neither do waking, restarting or `napbox reset`; they use the local image. To move to a new image, run `napbox sleep`, then `napbox up`.
- All environments on the machine share one image store, where a tag points to one image. By default a local image is not pulled again, so tags stay put. But once an environment with `pull_policy: always` (or a build with `build.pull: true`) pulls a newer version of a tag, other environments that use that tag also switch to the new image the next time they wake, and anything their containers wrote outside volumes is lost. Use tags with a specific version to avoid this.
- `exec` has no interactive terminal.
- Builds cannot use your Docker login or local Docker images: `FROM` must be pullable from a public registry.
- Memory is returned to macOS only when an environment sleeps.
- VMs use the system's shared NAT network on `192.168.64.0/24`. If another program's VM network holds that subnet, starting an environment fails with `address_unavailable` (gateway unreachable). Two usual causes: Apple's `container` without a fixed subnet (set `[network]` `subnet = "192.168.65.0/24"` in `~/.config/container/config.toml` and restart it), or a program that crashed while using a VM network and left its subnet stranded (run `sudo killall InternetSharing`, or restart the Mac).
- There is no swap in the virtual machine. When a service stalls on memory (at its own limit, or with the whole environment's memory used up), napbox ends the process using the most memory and says why in the service's log, instead of letting it hang.

## Contributing

Bug reports and ideas are welcome as [issues](https://github.com/coffeecoproject/napbox/issues).

Code contributions will require signing a Contributor License Agreement (CLA). You keep the copyright to your contribution; the CLA lets coffeecoproject license it under the project's current license and under other terms in the future, including commercial ones. The CLA is not in place yet, so pull requests are not accepted for now. Please open an issue instead.

## License

[Functional Source License 1.1, ALv2 Future License](LICENSE) (FSL-1.1-ALv2). You can use, modify and redistribute napbox for any purpose, including using it at work on commercial projects, except making it available to others in a commercial product or service that substitutes for napbox or offers substantially similar functionality. Each version also becomes available under the Apache License 2.0 two years after it is released.

Versions 0.1.7 and earlier were released under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0) and remain under it.

The npm package bundles third-party code; see [NOTICE](NOTICE).
