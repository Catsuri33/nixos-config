{ ... }:
{
  # Baseline AC/BAT tuning so the normal "just unplugged"/"plugged in" case
  # is already battery-friendly without touching the manual toggle below.
  # On laptop-gaming this layers on top of thermal.nix's platform_profile
  # settings (different TLP keys, so both merge into the same services.tlp).
  services.tlp = {
    enable = true;
    settings = {
      # "powersave" on AC too: with intel_pstate (HWP) it is the dynamic
      # governor, not a frequency cap. "performance" forces EPP to
      # "performance" and silently overrides CPU_ENERGY_PERF_POLICY_ON_AC,
      # pinning every core at full turbo -> sustained thermal throttling
      # under games on laptop-gaming.
      CPU_SCALING_GOVERNOR_ON_AC = "powersave";
      CPU_SCALING_GOVERNOR_ON_BAT = "powersave";
      CPU_ENERGY_PERF_POLICY_ON_AC = "balance_performance";
      CPU_ENERGY_PERF_POLICY_ON_BAT = "power";
      # Device power saving on AC too (battery-only by default). A device
      # misbehaving? Use RUNTIME_PM_DENYLIST / USB_DENYLIST.
      RUNTIME_PM_ON_AC = "auto";
      PCIE_ASPM_ON_AC = "powersupersave";
    };
  };

  # Lets the SUPER+SHIFT+B battery-saver toggle (modules/home/laptop.nix)
  # write the governor as a normal user, same tmpfiles trick thermal.nix
  # uses for platform_profile. Globs match every core present at boot;
  # cpufreq/intel_pstate expose the node well before tmpfiles-setup.service
  # runs. EPP gets the same rule in base.nix.
  systemd.tmpfiles.rules = [
    "z /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 0664 root wheel - -"
  ];
}
