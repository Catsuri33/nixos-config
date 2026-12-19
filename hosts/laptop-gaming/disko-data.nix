# Secondary NVMe (Intel 512G) as an encrypted /data volume.
#
# Kept in its own file so it can be formatted on its own, without ever
# touching the root disk in ./disko.nix:
#   sudo sh -c 'umask 077; head -c 4096 /dev/urandom > /root/data.key'
#   sudo nix run github:nix-community/disko -- --mode destroy,format,mount \
#     --root-mountpoint / ./hosts/laptop-gaming/disko-data.nix
#
# Unlocking happens in stage 2 (crypttab), after the encrypted root is up,
# using /root/data.key — so no second passphrase at boot.
{
  disko.devices.disk.data = {
    # by-id: nvme0n1/nvme1n1 numbering is not guaranteed to be stable.
    device = "/dev/disk/by-id/nvme-INTEL_SSDPEKNU512GZ_BTKA23741F27512A";
    type = "disk";
    content = {
      type = "gpt";
      partitions.luks = {
        size = "100%";
        content = {
          type = "luks";
          name = "cryptdata";
          initrdUnlock = false;
          settings = {
            keyFile = "/root/data.key";
            allowDiscards = true;
          };
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/data";
            # Never block boot if the volume can't be unlocked.
            mountOptions = [ "nofail" "x-systemd.device-timeout=10s" ];
          };
        };
      };
    };
  };

  environment.etc.crypttab.text = ''
    cryptdata /dev/disk/by-partlabel/disk-data-luks /root/data.key luks,discard,nofail
  '';

  systemd.tmpfiles.rules = [ "d /data 0750 lmichault users -" ];
}
