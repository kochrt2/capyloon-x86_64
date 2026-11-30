# Capyloon cloud build experiment

This fork adapts the build recipe from `luogen-vip/capyloon-x86_64` at commit `a73bf1ebef76b4751a8fa5f60b37fa51417bbb5b`. It builds x86_64 Linux Gecko and service archives on GitHub Actions. These are Linux binaries, not Apple Silicon macOS binaries, and are a step toward a usable development environment rather than a tested simulator.

The workflow only runs when manually dispatched. It does not create an ISO or publish a release. A build can run for several hours and consume GitHub Actions minutes and storage. Artifacts are retained for seven days. The upstream scripts fetch branch heads; each artifact includes the source revision(s) and SHA-256 checksums so a successful run can be reproduced with explicit pins later. The upstream service recipe uses `capyloon/iroh`, which differs from the `capyloon/beetle` source named in the original Nutria README; functionality and compatibility remain to be tested.

Run **Actions → Build Capyloon Linux components → Run workflow**, or `gh workflow run build.yml`, after enabling Actions if needed. After a successful run, download both artifacts, verify checksums and inspect provenance before use. Failures and duration are unknown until this fork runs. The build scripts run on ephemeral GitHub-hosted machines, and install packages and delete preinstalled software on those runners to free space.

The original recipe and code are from https://github.com/luogen-vip/capyloon-x86_64; source components are fetched from the Capyloon GitHub organization. See the upstream README for component licensing.
