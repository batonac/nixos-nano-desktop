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
  # ── Networking ──────────────────────────────────────────────
  # iwd + systemd-networkd, no NetworkManager. iwd is the supplicant
  # (~2.7 MB resident against NetworkManager's ~17 MB, measured with
  # both running) and networkd owns IP configuration for every
  # interface, so one DHCP client covers wired and wireless alike.
  #
  # This is a resident-memory win, not a disk win: the measured
  # closure delta is only about -8 MB. NetworkManager itself would
  # stay in the store no matter what is set here, because blueman
  # lists it as a build input for the GObject typelib its Bluetooth
  # PAN/DUN plugin loads. The overlay below is what takes it out.
  # The daemon does not run either way, which is the part that counts.
  #
  # networking.useDHCP — on by default, left alone here — is what
  # makes this work with no per-interface configuration: under
  # useNetworkd it expands to the generic 99-ethernet-default-dhcp and
  # 99-wireless-client-dhcp units, which match on interface *type*
  # rather than name (so nothing here needs to know this laptop calls
  # its port enp0s25) and give wifi a higher route metric, so a
  # plugged-in cable wins automatically.
  #
  # The trade, stated plainly. networkd pulls systemd-resolved in with
  # it — NixOS defaults resolved on whenever networkd is enabled, and
  # networkd has no other way to publish DHCP-supplied nameservers —
  # so the resident saving is smaller than the 17 MB above buys you; a
  # caching stub resolver is what you get for the difference. And iwd
  # is 802.11 only: this stack has no VPN plugins, no ModemManager /
  # WWAN, no captive-portal detection and no connection sharing. VPNs
  # become declarative (networking.wireguard and friends) instead of a
  # GUI. A machine that needs any of those — or a card whose driver
  # only ever behaved under wpa_supplicant, older Intel parts with
  # fragile firmware being the usual suspects — should set
  # networking.networkmanager.enable = true alongside
  # networking.useNetworkd = false and wireless.iwd.enable = false.
  #
  # Saved networks live in iwd's own store (/var/lib/iwd) rather than
  # NM's connection store, so a machine migrating off the
  # NetworkManager stack re-enters wifi passphrases once.
  # ── blueman without NetworkManager ──────────────────────────
  # blueman is the one thing on this system that still names
  # NetworkManager, and it does so for exactly one plugin: PAN/DUN
  # connection sharing, which hands a tethered phone or a Bluetooth
  # network to NetworkManager to configure. With no NetworkManager
  # running there is nothing to hand it to, so the plugin was already
  # dead here. Without the typelib, blueman/main/NetworkManager.py
  # raises ImportError on load, PluginManager catches that per plugin
  # (one "Unable to load plugin module" line in the applet's log for
  # each of NMPANSupport and NMDUNSupport) and the rest of the applet
  # starts as before; DBusService imports the module only under
  # TYPE_CHECKING. dnsmasq and dhcpcd serve that same plugin (the "network
  # access point" half) and go with it. obex_data_server stays — that
  # is OBEX file transfer, the thing people actually open blueman for.
  #
  # Measured, not estimated, and the numbers are smaller than the
  # closure size suggests: NetworkManager's 302 MB closure is mostly
  # glib, systemd and python already here for other reasons. What
  # actually leaves is ~65 MB unique to it — NetworkManager itself
  # (21 MB), ModemManager (13), libqmi (7), rdma-core, libmbim,
  # nftables and about twenty smaller paths — for a rebuild of
  # blueman alone: nothing in nixpkgs depends on it, so the drv diff
  # is +16 / -16 and every one of the sixteen but blueman is a
  # trivial NixOS unit derivation. blueman's own output is 6 MB.
  #
  # Why these three can be null. networkmanager is a buildInputs
  # entry, and stdenv filters nulls out of that list; dnsmasq and
  # dhcpcd reach the wrapper through lib.makeBinPath, which drops
  # nulls too — the resulting wrapper carries iproute2 on PATH and
  # simply nothing for the other two, checked by evaluating
  # makeWrapperArgs. configure is passed --disable-runtime-deps-check
  # upstream, so it does not go looking for `ip` either.
  #
  # Unconditional rather than under features.bluetooth: overlays are
  # lazy, blueman is only realised when services.blueman is on, and one
  # overlay means one cached blueman for both settings of the flag.
  # The cost, honestly: a machine that follows the advice further down
  # and switches TO NetworkManager for a fragile wifi card keeps
  # working networking but loses blueman's tethering UI. That machine
  # can drop this overlay in its local.nix.
  nixpkgs.overlays = [
    (final: prev: {
      blueman = prev.blueman.override {
        networkmanager = null;
        dnsmasq = null;
        dhcpcd = null;
      };
    })
  ];

  networking = {
    hostName = cfg.hostName;
    networkmanager.enable = mkDefault false;
    wireless.iwd = {
      enable = mkDefault true;
      settings = {
        # Both are iwd's own defaults; spelled out because the split
        # of responsibilities is the whole point of this stack.
        # networkd does addressing, iwd stays a pure supplicant.
        General.EnableNetworkConfiguration = false;
        Settings.AutoConnect = true;
      };
    };
    useNetworkd = mkDefault true;
    firewall = {
      enable = mkDefault false;
      allowedTCPPorts = [
        7236
        7250
      ];
      allowedUDPPorts = [
        7236
        5353
      ];
    };
  };

  # Release network-online.target as soon as *one* interface is up.
  # The upgrade timer below waits on that target, and the default
  # (every managed link must be online) means an unplugged ethernet
  # port on a laptop running fine over wifi holds it until
  # systemd-networkd-wait-online gives up on its timeout.
  systemd.network.wait-online.anyInterface = mkDefault true;

  # mDNS/DNS-SD. features.networkDiscovery defaults OFF — see the
  # option for why a resident daemon that multicasts on a timer to
  # solve a problem that occurs twice in a machine's life did not earn
  # its place here. What follows applies when it is switched back on.
  services.avahi = {
    enable = mkDefault cfg.features.networkDiscovery;
    nssmdns4 = mkDefault true;
    nssmdns6 = mkDefault true;
    # Resolve, don't advertise. Everything this desktop actually
    # wants from mDNS is on the query side: .local name resolution
    # (nssmdns above) and the printer/scanner browsing that
    # system-config-printer and sane-airscan do at add time.
    # Publishing is the other direction — announcing this host and
    # its addresses to the segment — which nothing here consumes,
    # and which costs periodic multicast on an otherwise idle wifi
    # link (radio wakeups on battery) plus a standing description of
    # the machine to anyone on the network. Flip publish.enable back
    # on for a workstation that other hosts need to find by name.
    settings.publish.disable-publishing = mkDefault true;
  };

  # No SSH server, and no options to turn one on. This is a
  # single-user micro desktop sitting in front of a person, not a
  # host anyone logs into remotely — a listening sshd would be a
  # standing inbound surface bought with nothing this target uses.
  # A machine that genuinely needs remote access should set
  # services.openssh itself.
}
