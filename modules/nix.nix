{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.nanoDesktop;

in
{
  # ── The nixpkgs source is not worth 201 MB here ─────────────
  # Building a system from a flake makes NixOS pin that flake's nixpkgs
  # into the machine, both in /etc/nix/registry.json (so `nixpkgs#foo`
  # resolves) and on NIX_PATH (so `<nixpkgs>` does). The pin is a store
  # path, so the whole nixpkgs *source tree* lands in the system
  # closure: 201 MB, the fourth largest thing on the machine, and
  # measurably larger than Firefox's own binaries.
  #
  # What it buys is offline *evaluation* of an ad-hoc `nix run
  # nixpkgs#gimp` or `nix-shell -p`. Which is the wrong half of the
  # problem: evaluating gimp offline does not build it, and the
  # download that follows needs the network the pin was meant to make
  # unnecessary. So the pin is only useful on a machine that already
  # has what it needs — where it is not needed.
  #
  # Both still work with this off; they resolve `nixpkgs` through the
  # global registry over the network instead, which is the same network
  # the packages come from. Nothing this desktop does for itself uses
  # either path: the upgrade script and the first-boot reconcile both
  # go through /etc/nixos/flake.nix, which names its own nixpkgs.
  #
  # Costs nothing to change — no package moves, only two strings in
  # /etc — which is exactly why it is worth doing.
  nixosCommon.nix = {
    enable = true;
    pinNixpkgs = "none";
    # This project's own cache instead; see "Binary cache" below.
    caches.nixCommunity = false;
    # See "Resource guards" below. 40% is ~1.5 GB on the 4 GB machine this was
    # measured on, comfortably above the 944 MB a large fetch peaked at.
    memoryHigh = "40%";
    trustedUsers = [
      cfg.username
      "@wheel"
    ];
  };

  # ── Nix Configuration ───────────────────────────────────────
  nix = {
    settings = {
      # Bound the local build fan-out. Both of these default to
      # "however many cores there are", which on the 2-core-plus-HT
      # parts this targets means nix may run 4 derivations at once,
      # each told it may use 4 cores. That is 4 concurrent compilers on
      # a machine with 4 GB, and the MemoryHigh ceiling below does not
      # prevent it — it throttles the cgroup once the damage is done,
      # which turns the fan-out into swap rather than into failure.
      #
      # Not hypothetical on this system in particular: it forces a
      # handful of local builds by construction (the trimmed
      # linux-firmware copy in hardware.nix and the two Firefox
      # wrapper rebuilds), and any cache miss on a nixpkgs bump adds
      # more. One derivation at a time, using every core, finishes a
      # queue of small builds at about the same wall clock and never
      # has four peak memory footprints resident at once.
      #
      # The project's own binary cache (below) turns most of that queue
      # into downloads on a machine whose nixpkgs rev CI has built. This
      # stays at 1 regardless: the cache is an optimisation that can
      # miss, and the queue it was bounding is exactly what runs on a
      # miss.
      max-jobs = mkDefault 1;
      # cores stays at 0 ("use every core"), which is already nix's own
      # default and is stated because it is what makes max-jobs = 1 a
      # reordering rather than a throttle: the parallelism moves inside
      # one derivation instead of across four.
      cores = mkDefault 0;
      # Nix substitutes up to 16 paths at once by default: sixteen
      # concurrent downloads, each feeding a zstd decompression and a
      # write into the store. On four cores and 4 GB that is not
      # throughput, it is a stampede — it is what pinned this laptop
      # for forty minutes fetching one large package (see "Resource
      # guards"). Four keeps a home link saturated without it.
      max-substitution-jobs = mkDefault 4;
      # ── Binary cache ─────────────────────────────────────────
      # cache.nixos.org first, this project's cache second, and the
      # order is the point: a lower priority number wins, so 40 against
      # 41 means nix asks the CDN that has essentially every path before
      # it asks a 5 GB cache that has about twenty of them.
      #
      # Those twenty are what this configuration builds locally rather
      # than fetches, and there is more of it than the design intends:
      # the trimmed linux-firmware copy in hardware.nix (the largest, and
      # only when linux-firmware itself moves), the patched sfwbar in
      # desktop.nix, the two Firefox
      # wrapper rebuilds, the settings app, the dozen nano-* helper
      # derivations, and the NixOS system derivations themselves, which
      # are on no cache anywhere. CI builds the `install` system on
      # every pull request and publishes exactly that set
      # (.github/workflows/ci.yml, "Determine what cache.nixos.org
      # cannot serve"). On a 2-core machine with 4 GB and max-jobs = 1
      # that list is the difference between a download and the
      # thrashing measured under "Resource guards" below.
      #
      # When it hits, and when it does not. /etc/nixos on an installed
      # machine is the small flake nixos-install-helper synthesizes: it
      # tracks this repository AND has its own nixpkgs input pinned to
      # nixos-unstable, so `system-upgrade`'s `nix flake update` resolves
      # nixpkgs to whatever HEAD is at that moment, independently of the
      # lock in this repository. The cache holds what CI built from THIS
      # lock. The two coincide when nothing has landed on nixos-unstable
      # between Dependabot's last bump here and the machine's update —
      # which is why Dependabot checks hourly (.github/dependabot.yml):
      # the lock trails the branch by at most an hour plus one CI run,
      # the branch advances a few times a day, and a machine updating
      # at a random moment finds its rev already built most of the
      # time. When it does not, the machine builds the list above
      # itself, once, which is exactly what it did before the cache
      # existed. Flipping the synthesized flake's `follows` so nixpkgs
      # came from this repository's lock would make every upgrade a hit
      # at the cost of pinning users to whatever this lock says; that
      # is the helper's decision to make, and it has not been made.
      #
      # It is NOT a general-purpose cache and must not become one. The
      # free tier is 5 GB, Cachix collects least-recently-used first,
      # and this flake tracks nixos-unstable, so every bump adds a new
      # set and the old ones age out. What is pushed — and, more to the
      # point, what is deliberately never pushed (the ISOs, anything
      # build-time only) — is decided in ci.yml, not here.
      #
      # Adding a substituter is a trust decision, so it is stated
      # plainly: this key lets whoever holds the cache's signing key put
      # any store path on any machine running this configuration. That
      # is the power cache.nixos.org already has, granted to a second
      # party. The mitigation is that it is genuinely optional:
      # features.binaryCache = false removes both lines and nothing else
      # changes, because everything here is reproducible from source.
      # It just gets built locally, which is what it did before.
      #
      # The public key comes from the cache's page on app.cachix.org.
      # The keypair is generated and held server-side, so CI pushes
      # with an auth token alone and there is no private key anywhere
      # in this repository. Until the marker below is replaced, ci.yml
      # refuses to build: the string evaluates fine here, and it is the
      # nix daemon on an installed machine that would reject it, after
      # the fact, on every command.
      substituters = [
        "https://cache.nixos.org?priority=40"
      ]
      ++ optional cfg.features.binaryCache "https://nixos-nano-desktop.cachix.org?priority=41";
      trusted-public-keys = [
        "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      ]
      ++ optional cfg.features.binaryCache "nixos-nano-desktop.cachix.org-1:ZvNNRuQDTmjMUUdgjexTmgLrdsMP69DRTyPUkPgnKeY=";
      use-xdg-base-directories = true;
    };
  };

  # ── Resource guards ─────────────────────────────────────────
  # Why this section exists, concretely: a single `nix build` that
  # substituted LibreOffice (1.5 GB unpacked) locked this 4 GB laptop
  # up for forty minutes. Input events arrived 20 seconds late,
  # journald could not write, and nothing was ever OOM-killed.
  #
  # Nothing was killed because nothing looked out of memory. Swap
  # stayed 98% free throughout — the pressure was not anonymous
  # pages. nix-daemon peaked at 944 MB while the kernel evicted
  # file-backed pages to make room, which on this machine means
  # everybody's executables and the store itself, and then had to
  # fault them straight back in. Its cgroup scanned ten million pages
  # doing it. The kernel counts that memory as reclaimable, so the
  # OOM killer never has grounds to fire and the machine just
  # thrashes. PSI for that boot: 20 minutes of memory stall, 13 of
  # them with nothing runnable at all, plus 36 minutes of I/O stall.
  #
  # That is also why there is no earlyoom here. A free-memory
  # watchdog cannot see this: memory and swap both read healthy right
  # through it. The guards are pressure- and cgroup-based instead,
  # and they are aimed at the offender rather than the victim.
  #
  # The victim's side of the same argument is in modules/session.nix,
  # where MemoryLow keeps reclaim off the compositor's pages — the
  # thing that was actually being evicted in the measurement above.

  # Build scratch off the tmpfs. /tmp is tmpfs at 50% of RAM
  # (boot.tmp in boot.nix) and nix unpacks sources into TMPDIR, so
  # every large build spends real memory on files it is about to
  # compile and throw away — on the machine least able to lend it.
  #
  # The cgroup makes this worse rather than better, which is the part
  # worth spelling out: tmpfs pages are charged to whoever allocated
  # them, so a build's scratch counts against nix-daemon's MemoryHigh
  # below, and reclaiming it pushes the scratch into zram. The result
  # is source trees being lz4-compressed into RAM by one part of the
  # system while another part is standing by to zstd-compress them onto
  # a disk that has room. /var/tmp is on the btrfs root, where the
  # compression is already paid for and the space is not RAM.
  systemd.services.nix-daemon.environment.TMPDIR = mkDefault "/var/tmp";

  systemd.services.nix-daemon.serviceConfig = {
    # The ceiling itself is nixosCommon.nix.memoryHigh, above.
    #
    # Interactive work wins the CPU when nix is busy.
    CPUWeight = mkDefault 50;
    # And the disk. This used to be pointless and is not any more: the
    # note in storage.nix explaining that io.weight is a no-op under
    # mq-deadline was correct for every machine except the ones with a
    # platter, because only BFQ implements it — and until the rule
    # added there, only the platter got BFQ. Now that every non-NVMe
    # device does, the guard this section wanted from the beginning is
    # available, and MemoryHigh no longer has to carry the whole
    # argument alone. 50 against the default 100 everything else runs
    # at halves nix's share of the disk, matching what CPUWeight does
    # to its share of the CPU.
    IOWeight = mkDefault 50;
  };

  # ── nixpkgs ─────────────────────────────────────────────────
  nixpkgs.config = {
    allowBroken = true;
    allowUnfree = true;
    allowUnfreePredicate = _: true;
  };
  # Allow unfree by default
  environment.etc."nix/nixpkgs-config.nix".text = lib.mkDefault ''
    { allowUnfree = true; }
  '';

  # gitMinimal, not git. What git is here for is `nixos-rebuild --flake
  # /etc/nixos` and the flake update behind system-upgrade — plumbing,
  # not a development tool. Full git brings its Perl scripts (send-email,
  # svn, cvsimport), Tcl/Tk for gitk and git-gui, a Python interpreter and
  # 16 MB of HTML documentation, none of which a rebuild ever calls. The
  # porcelain and everything a flake touches is identical.
  programs.git = {
    enable = true;
    package = mkDefault pkgs.gitMinimal;
    config.safe.directory = [ "/etc/nixos" ];
  };

  # ── Upgrades ────────────────────────────────────────────────
  # The `system-upgrade` command, always, and a daily run of it under
  # features.autoUpgrade. There is no metered-connection check, because
  # neither iwd nor networkd has the concept, so there is nothing to read.
  #
  # The switch restarts the desktop shell (panel, notifications, background,
  # clipboard watcher), so an unattended upgrade is visible as a panel that
  # blinks and comes back current. It does not touch the compositor or
  # anything the user has open. See modules/session.nix.
  nixosCommon.upgrade = {
    enable = true;
    automatic = cfg.features.autoUpgrade;
    # Asks in the desktop session.
    elevate = "pkexec";
  };
}
