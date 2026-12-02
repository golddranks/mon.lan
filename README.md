# mon.lan

OpenWrt images for a two-AP home network, with every setting baked in at build
time.

| Device | Hardware                 | Target / profile                       | Role       |
| ------ | ------------------------ | -------------------------------------- | ---------- |
| `mon`  | GL.iNet MT6000 (Flint 2) | `mediatek/filogic`, `glinet_gl-mt6000` | router, AP |
| `ban`  | TP-Link Archer C7 v2     | `ath79/generic`, `tplink_archer-c7-v2` | dumb AP    |

## mon

- **WAN** DHCPv4 + DHCPv6-PD (/56) with a fixed DUID. **LAN** is IPv6-only: the
  GUA is the first /64, plus ULA `fd42:6d6f:6e00::/48`; NAT64 + DNS64 (unbound,
  Jool) reach IPv4 destinations.
- **VPN**: `SkeletoriLanVPN` is a second ULA /64 forwarded to the LAN with no
  NAT, so a client away reaches LAN hosts as it would at home;
  `SkeletoriJailVPN` is IPv4-only, NATted to the WAN and cannot reach the LAN.
  Peers: `/etc/wireguard/<interface>.tsv`, applied at first boot.
- **DDNS** (Gandi): A + AAAA for `bitwarden`, `syncthing`, `share`, `cafe`;
  AAAA only for `bead` and `llm`. The AAAA is the host's LAN address; `vpn`
  publishes both WAN addresses instead, so the WireGuard profiles find the
  router. Inbound TCP 80/443 goes to LAN hosts; input stays closed.
- `mon.lan`, `ban.lan`, `cafe.lan`, `bead.lan`: static ULA entries in the LAN
  resolver.
- **Jail**: `SkeletorJail` on radio0 (2.4 GHz) over `br-jail`, `10.10.1.1/24`,
  DHCPv4, masquerade to the WAN, no IPv6, WPA2/WPA3 mixed, client isolation -
  for devices that cannot use the IPv6-only LAN or WPA3.
- **Wireless**: one SSID on both bands (ch 1 / 36, `JP`, WPA3-SAE, PMF
  required), 802.11r/k/v; `usteer` steers over IPv6.
- **LuCI**: self-signed on the LAN, and `mon.drasa.eu` with a Let's Encrypt
  certificate issued over DNS-01, so no inbound port is needed. IPv4 :80
  redirects to HTTPS; :443 is routed by name to cafe's certificates.
- **Diagnostics**: `checkup` checks the invariants and exits non-zero on
  failure; `mon-watch` runs it every 10 min and mails when the failing set or a
  watched value (delegation, LAN GUA, newest releases) changes, so a clean
  renumbering is still reported; `mon-weekly` mails the full report; failed
  sends go to `/root/mon-notify.log`, and every message sent is kept in
  `/root/mon-mail.log`.

## ban

A dumb AP: it bridges, nothing else.

- All five ethernet ports are one bridge, so the uplink can use any port.
- Static ULA `fd42:6d6f:6e00::2/64`, the only address SSH and LuCI answer on
  (plus link-local); it takes mon's default route but forms no GUA. No DHCP, RA
  or DNS: mon is the only one.
- Stock LuCI with a Let's Encrypt certificate staged by mon; SSH key-only
  (root and `ghost`); offset channels (2.4 GHz: 6, 5 GHz: 52, DFS).

## Layout and building

```
build/nix-run.sh        enter the pinned environment, then ./lima-run.sh
build/lima-run.sh       start the VM, run build.sh in it
build/build.sh          build one device
build/secrets-decrypt.sh  decrypt params/ into the build's SECRETS_DIR
build/packages/         packages to bake in
build/manifests/        resolved package sets; a build fails if one changes
build/flake.nix         pinned lima (qemu x86_64)
.sops.yaml              age recipients for params/
params/vars.sed         non-secret substitutions (@ULA@, @FT_MDID@)
params/files/           file tree: *.enc encrypted, the rest public
params/secrets.json     sops-encrypted tokens
image/mon/  image/ban/  rootfs overlays, with @TOKEN@ placeholders
LEARNINGS.md            assumptions that turned out wrong
```

```sh
cd build
./nix-run.sh mon                           # -> build/.work/<device>/
```

`build.sh` refuses a dirty tree and bakes the commit into `/etc/mon-commit`,
downloads a pinned ImageBuilder, renders the overlay (`params/vars.sed`, then
the decrypted `secrets.sed`), fetches `authorized_keys` from the `pubkeys` repo
and builds. Package feeds are not pinned; the resolved set is recorded under
`build/manifests/` and a change stops the build until it is reviewed.

## Secrets

The tokens live encrypted in `params/secrets.json`;
`params/files/` is the file tree, with `*.enc` encrypted and the rest plaintext.
The build decrypts both with `build/.age-key`, gitignored, and bakes them in.
Let's Encrypt certs come from `build/.acme/`, a local cache; if lost, each router issues its own.
Edit with `sops params/secrets.json` or `sops params/files/<path>.enc`.

## Flashing

- `sysupgrade` with `*-squashfs-sysupgrade.bin` from `build/.work/<device>/targets/`;
  `-n` bakes the config; host keys from `params/files/` keep `known_hosts`.
  Run `/usr/libexec/mon-preflash` first; the boot mail carries the after state.
- `-n` discards `/etc/ssl` and `/etc/uhttpd.*`; the build seeds a real
  certificate, so the box serves it from first boot.
- mon's first install needs the factory image or u-boot recovery.

## Recipes

`jail-pairing on|off` opens the jail so a WPS device can pair; cron closes it
at 04:35 either way.

`wg-add-peer` asks for an interface and a name, generates the client keypair,
adds the peer, prints the client config, and mails the TSV row (the private key
stays on the terminal). Paste that row into `image/mon/etc/wireguard/` to keep
the peer across a reflash.
