{ config, lib, pkgs, inputs, ... }:

{
  imports = [
    ./hyprland.nix
    ./waybar.nix
    ./hyprlock.nix
    ./dunst.nix
    ./theme.nix
    ./osd.nix
  ];

  # Lets host-specific modules (e.g. modules/home/nvidia.nix) swap in a
  # wrapped build without duplicating/colliding with the plain package below.
  options.custom.librewolfPackage = lib.mkOption {
    type = lib.types.package;
    default = pkgs.librewolf;
    description = "LibreWolf package to install.";
  };

  # Flathub app IDs installed per user by the flatpak-apps service below:
  # proprietary/Electron apps run sandboxed instead of with full access to
  # $HOME (see services.flatpak in modules/nixos/base.nix). Host modules
  # append to it.
  options.custom.flatpakApps = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = "Flathub app IDs to install for the user.";
  };

  # Per-app Flatpak permission overrides, app ID -> INI sections, written
  # to ~/.local/share/flatpak/overrides/<id> (same file as `flatpak
  # override --user`, which can't edit them any more since they're
  # read-only store links). Flathub's own manifests grant more than these
  # apps need: home = $HOME (so ~/.config/autostart, i.e. code execution
  # outside the sandbox at next login), devices=all = every /dev node the
  # user can open, x11 = XWayland, where any X client can read the
  # others' input and windows.
  options.custom.flatpakOverrides = lib.mkOption {
    type = lib.types.attrsOf (lib.types.attrsOf (lib.types.attrsOf lib.types.str));
    default = { };
    description = "Flatpak override files, app ID -> INI sections.";
  };

  config = let

    # Wraps bin/<binName> of `inner` so it runs with /etc/ld-nix.so.preload
    # (the file NixOS's patched glibc reads to decide what to preload)
    # shadowed by an empty file in a private mount namespace, i.e. without
    # the GrapheneOS hardened_malloc that modules/nixos/base.nix preloads
    # system-wide. Only for apps whose .desktop entries call the binary by
    # name, so they go through the wrapper too. D-Bus service files call it
    # by absolute store path instead, so those are rewritten to the wrapper.
    unhardenBin = inner: binName: pkgs.symlinkJoin {
      name = "${inner.name}-unhardened";
      paths = [ inner ];
      postBuild = ''
        rm $out/bin/${binName}
        cat > $out/bin/${binName} <<'EOF'
        #!${pkgs.runtimeShell}
        preload=$(readlink -f /etc/ld-nix.so.preload 2>/dev/null)
        if [ -n "$preload" ] && [ -e "$preload" ]; then
          # bwrap's user namespace maps root to nobody, so ssh rejects the
          # root-owned files /etc/ssh/ssh_config includes ("Bad owner or
          # permissions"), breaking git push from VS Code's terminal. Make
          # git's ssh read only the user config.
          exec ${pkgs.bubblewrap}/bin/bwrap --dev-bind / / \
            --ro-bind /dev/null "$preload" \
            --setenv GIT_SSH_COMMAND "''${GIT_SSH_COMMAND:-ssh -F $HOME/.ssh/config}" \
            -- ${inner}/bin/${binName} "$@"
        else
          exec ${inner}/bin/${binName} "$@"
        fi
        EOF
        chmod +x $out/bin/${binName}
        for f in $out/share/dbus-1/services/*.service; do
          [ -e "$f" ] || continue
          src=$(readlink -f "$f")
          rm "$f"
          sed "s|${inner}/bin/${binName}|$out/bin/${binName}|g" "$src" > "$f"
        done
      '';
    };

    # LibreWolf: since the 2026-10-06 nixpkgs bump it aborts at startup with
    # "fatal allocator error: invalid uninitialized allocator usage"
    # (hardened_malloc's own check) — Firefox ships its own allocator
    # (mozjemalloc) and the two now clash. Confirmed live: the same binary
    # starts normally with the preload shadowed. Little is lost here, since
    # mozjemalloc already serves the browser's allocations. Kept out of
    # Flatpak on purpose: Firefox's own content-process sandbox (seccomp +
    # namespaces) is stronger than what it can set up nested inside
    # Flatpak's. Wraps whatever host modules picked as
    # custom.librewolfPackage.
    librewolfUnhardened = unhardenBin config.custom.librewolfPackage "librewolf";

    # And for VS Code: same abort since the same bump (Electron ships
    # Chromium's PartitionAlloc) — even `code --version`, which runs
    # Electron as plain Node. Confirmed live the same way. Not sandboxed in
    # Flatpak: an editor whose job is running compilers, shells and
    # extensions on your code would need its sandbox opened up entirely.
    vscodeUnhardened = unhardenBin pkgs.vscode "code";

    # Loupe: its image decoders (glycin loaders) run in a bwrap sandbox
    # that sets an address-space limit, and hardened_malloc's up-front
    # virtual reservation fails under it ("fatal allocator error: failed
    # to reserve allocator state"), so every image fails with "Loader
    # process exited early". Confirmed live: opens fine with the preload
    # shadowed. The decoders stay sandboxed (bwrap + seccomp).
    loupeUnhardened = unhardenBin pkgs.loupe "loupe";

    # Signal: same "invalid uninitialized allocator usage" abort as VS Code
    # (also Electron, so PartitionAlloc). Confirmed live: starts normally
    # with the preload shadowed.
    signalUnhardened = unhardenBin pkgs.signal-desktop "signal-desktop";

    # ProtonVPN (plain GTK4, no libadwaita) draws a fully transparent window
    # under WhiteSur, the GTK theme set by theme.nix: its own dark CSS stops
    # painting the background, so whatever is behind shows through the
    # text. Even WhiteSur's "solid" variants do it. Confirmed live: the same
    # build is opaque with GTK_THEME=Adwaita:dark. The app forces its dark
    # scheme anyway, so Adwaita dark matches its intended look. The
    # .desktop entry calls protonvpn-app by name, so the launcher goes
    # through the wrapper too.
    protonVpn = pkgs.symlinkJoin {
      name = "${pkgs.proton-vpn.name}-adwaita";
      paths = [ pkgs.proton-vpn ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/protonvpn-app --set GTK_THEME Adwaita:dark
      '';
    };

    # Ad-hoc version for programs outside this config, e.g.
    # `nix shell nixpkgs#chromium -c unhardened chromium` (Chromium's
    # PartitionAlloc hits the same abort). Runs any command with the
    # preload shadowed.
    unhardenedCmd = pkgs.writeShellScriptBin "unhardened" ''
      preload=$(readlink -f /etc/ld-nix.so.preload 2>/dev/null)
      if [ -n "$preload" ] && [ -e "$preload" ]; then
        exec ${pkgs.bubblewrap}/bin/bwrap --dev-bind / / \
          --ro-bind /dev/null "$preload" -- "$@"
      else
        exec "$@"
      fi
    '';

    # hypridle's lock_cmd (every lock goes through `loginctl lock-session`):
    # EPP to "power" + keyboard backlight off while locked, restored on
    # unlock. Best-effort: no-op where EPP/backlight are missing.
    lockScreen = pkgs.writeShellScript "lock-screen" ''
      state="''${XDG_RUNTIME_DIR:-/tmp}/lock-screen-epp"
      : > "$state"
      for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/energy_performance_preference; do
        [ -w "$f" ] || continue
        read -r v < "$f"
        echo "$f $v" >> "$state"
        echo power > "$f" 2>/dev/null || true
      done
      ${pkgs.brightnessctl}/bin/brightnessctl -q -d '*::kbd_backlight' -s set 0 2>/dev/null || true

      ${config.programs.hyprlock.package}/bin/hyprlock

      while read -r f v; do echo "$v" > "$f" 2>/dev/null || true; done < "$state"
      rm -f "$state"
      ${pkgs.brightnessctl}/bin/brightnessctl -q -d '*::kbd_backlight' -r 2>/dev/null || true
    '';

  in {

    home.username = "lmichault";
    home.homeDirectory = "/home/lmichault";
    home.stateVersion = "24.11";

    home.packages = with pkgs; [
      # Wallpaper
      awww

      # Terminal
      kitty

      # Notifications (dunst itself is installed by services.dunst, see dunst.nix)
      libnotify

      # Wayland utilities
      grim
      slurp
      wl-clipboard
      wf-recorder
      hyprpicker

      # Media / volume
      brightnessctl
      playerctl
      pavucontrol

      # Network
      networkmanagerapplet

      # Files
      xdg-utils
      nautilus

      # Browser
      librewolfUnhardened

      # Communication (Discord comes from Flathub, see custom.flatpakApps)
      signalUnhardened

      # Graphics
      loupeUnhardened
      gimp

      # Proton suite
      protonmail-desktop
      protonVpn
      proton-authenticator

      # Application launcher
      # From nixpkgs, not the upstream flake: that one pins its own nixpkgs,
      # so its libEGL/libgbm drift from the Mesa in /run/opengl-driver after
      # a flake update and Qt aborts on "Failed to create GL context".
      vicinae

      # GPG
      gnupg
      pinentry-curses

      # Post-quantum file encryption: `age-keygen -pq` makes hybrid
      # ML-KEM-768 + X25519 keys. GnuPG only gets PQC from 2.5, which
      # nixpkgs doesn't package yet (2.4 only).
      age

      # Monitoring
      btop

      # Editor
      vscodeUnhardened
      claude-code
      unhardenedCmd

      # Typst
      typst
      tinymist

      # AppImage support. appimage-run's default FHS wrapper only bundles a
      # minimal library set; Tauri-based AppImages need webkit2gtk at
      # runtime (libwebkit2gtk-4.1.so.0), which isn't included by default.
      (appimage-run.override {
        extraPkgs = pkgs: [ pkgs.webkitgtk_4_1 ];
      })
    ];

    # Wayland environment variables
    home.sessionVariables = {
      NIXOS_OZONE_WL = "1";
      MOZ_ENABLE_WAYLAND = "1";
      QT_QPA_PLATFORM = "wayland";
      QT_WAYLAND_DISABLE_WINDOWDECORATION = "1";
      GDK_BACKEND = "wayland,x11";
      CLUTTER_BACKEND = "wayland";
    };

    # Auto-sleep via hypridle (timeouts in seconds, adjust to taste)
    services.hypridle = {
      enable = true;
      settings = {
        general = {
          lock_cmd        = "pidof hyprlock || ${lockScreen}";
          before_sleep_cmd = "loginctl lock-session";
          after_sleep_cmd  = "hyprctl dispatch dpms on";
        };
        listener = [
          {
            # 30 s — displays off, only if already locked
            timeout  = 30;
            on-timeout = "pidof hyprlock && hyprctl dispatch dpms off";
            on-resume  = "hyprctl dispatch dpms on";
          }
          {
            timeout  = 600;   # 10 min — lock screen
            on-timeout = "loginctl lock-session";
          }
          {
            # 10 min 30 — displays off after idle lock (the 30 s one won't refire)
            timeout  = 630;
            on-timeout = "hyprctl dispatch dpms off";
            on-resume  = "hyprctl dispatch dpms on";
          }
          {
            timeout  = 1800;  # 30 min — suspend
            on-timeout = "systemctl suspend";
          }
        ];
      };
    };

    # Sandboxed via Flatpak (custom.flatpakApps option above).
    custom.flatpakApps = [
      "com.discordapp.Discord"
      "com.spotify.Client"
    ];

    # Discord keeps devices=all: Flatpak has no camera-only permission and
    # video calls need /dev/video*. X11 is dropped, so Electron is pointed
    # at Wayland. Spotify's manifest is already narrow (dri, fallback-x11).
    custom.flatpakOverrides."com.discordapp.Discord" = {
      Context.sockets = "!x11;fallback-x11;";
      Environment.ELECTRON_OZONE_PLATFORM_HINT = "wayland";
    };

    # Loupe opens images (GIMP claims the same types and could win
    # otherwise). force replaces the mimeapps.list apps wrote at runtime;
    # the URL handlers they registered there are kept below, since the
    # file is now read-only and they can't re-register themselves.
    xdg.mimeApps = {
      enable = true;
      defaultApplications = lib.genAttrs [
        "image/png" "image/jpeg" "image/gif" "image/webp" "image/avif"
        "image/heic" "image/jxl" "image/tiff" "image/bmp" "image/svg+xml"
        "image/x-icon"
      ] (_: "org.gnome.Loupe.desktop") // {
        "x-scheme-handler/claude-cli" = "claude-code-url-handler.desktop";
        "x-scheme-handler/proton-inbox" = "proton-mail.desktop";
      };
    };

    xdg.dataFile = lib.mapAttrs' (id: sections:
      lib.nameValuePair "flatpak/overrides/${id}" {
        text = lib.generators.toINI { } sections;
      }) config.custom.flatpakOverrides;

    # Polkit authentication agent: without one, actions needing admin
    # rights through polkit (virt-manager on qemu:///system, pkexec, …)
    # just fail instead of prompting for the password.
    services.hyprpolkitagent.enable = true;

    programs.home-manager.enable = true;

    programs.kitty = {
      enable = true;
      settings = {
        confirm_os_window_close = 0;
        # kitty saves the last closed window's size *and* maximized state and
        # reapplies them to new windows; under Hyprland that maximizes every
        # new terminal over the others instead of tiling it.
        remember_window_size = "no";
        # Needed for starship's prompt icons (folder, git branch, etc).
        font_family = "JetBrainsMono Nerd Font";
        font_size = 11;

        # macOS Terminal-like: translucent glass (blurred by Hyprland),
        # roomy padding, no title bar. Colours: see the auto themes below.
        background_opacity = "0.82";
        window_padding_width = 12;
        hide_window_decorations = "yes";
        cursor_shape = "beam";
        cursor_blink_interval = 0;
      };
    };

    # kitty follows the system appearance (`appearance`, home/theme.nix)
    # live through these auto theme files: Apple's system colours, light
    # and dark variants. no-preference = light, the default.
    xdg.configFile = let
      mkKittyTheme = c: lib.concatStrings (lib.mapAttrsToList (k: v: "${k} ${v}\n") c);
      light = {
        foreground = "#1d1d1f";
        background = "#ffffff";
        selection_background = "#b3d7ff";
        selection_foreground = "#1d1d1f";
        cursor = "#1d1d1f";
        color0 = "#1d1d1f";
        color8 = "#8e8e93";
        color1 = "#d70015";
        color9 = "#ff3b30";
        color2 = "#248a3d";
        color10 = "#34c759";
        color3 = "#b25000";
        color11 = "#ff9500";
        color4 = "#0040dd";
        color12 = "#007aff";
        color5 = "#8944ab";
        color13 = "#af52de";
        color6 = "#0071a4";
        color14 = "#32ade6";
        color7 = "#6e6e73";
        color15 = "#aeaeb2";
      };
      dark = {
        foreground = "#ffffff";
        background = "#1e1e1e";
        selection_background = "#3f638b";
        selection_foreground = "#ffffff";
        cursor = "#ffffff";
        color0 = "#1e1e1e";
        color8 = "#8e8e93";
        color1 = "#ff453a";
        color9 = "#ff6961";
        color2 = "#30d158";
        color10 = "#4ae070";
        color3 = "#ffd60a";
        color11 = "#ffe04d";
        color4 = "#0a84ff";
        color12 = "#409cff";
        color5 = "#bf5af2";
        color13 = "#da8fff";
        color6 = "#64d2ff";
        color14 = "#8fdcff";
        color7 = "#d1d1d6";
        color15 = "#ffffff";
      };
    in {
      "kitty/light-theme.auto.conf".text = mkKittyTheme light;
      "kitty/no-preference-theme.auto.conf".text = mkKittyTheme light;
      "kitty/dark-theme.auto.conf".text = mkKittyTheme dark;
      # See xdg.mimeApps above.
      "mimeapps.list".force = true;
    };

    # zsh-autosuggestions (fish-like greyed-out completion from history) +
    # syntax highlighting + Tab completion.
    programs.zsh = {
      enable = true;
      autosuggestion.enable = true;
      syntaxHighlighting.enable = true;
      enableCompletion = true;
      initContent = ''
        export GPG_TTY=$(tty)

        # kitty sets TERM=xterm-kitty, which most remote hosts don't have a
        # terminfo entry for (breaks clear/tput/vim etc over SSH). kitty's
        # ssh kitten auto-installs its terminfo on the remote on first
        # connect, so alias plain ssh to it.
        if command -v kitty >/dev/null 2>&1 && [ "$TERM" = "xterm-kitty" ]; then
          alias ssh="kitty +kitten ssh"
        fi

        # Transient prompt: once a command is submitted, redraw its two-line
        # starship prompt as a bare "❯" so scrollback stays readable; the
        # full prompt comes back for the next command. starship only does
        # this natively for fish/pwsh/cmd, hence the hand-rolled ZLE hook.
        # PROMPT is saved lazily (not at init) since starship's own init may
        # run after this block.
        autoload -Uz add-zle-hook-widget add-zsh-hook
        _transient_prompt_line_finish() {
          [[ $CONTEXT == start ]] || return 0  # skip PS2/select continuations
          _transient_saved_prompt=$PROMPT
          _transient_saved_rprompt=$RPROMPT
          PROMPT='%B%F{green}❯%f%b '
          RPROMPT=""
          zle .reset-prompt
        }
        _transient_prompt_restore() {
          [[ -v _transient_saved_prompt ]] || return 0
          PROMPT=$_transient_saved_prompt
          RPROMPT=$_transient_saved_rprompt
          unset _transient_saved_prompt _transient_saved_rprompt
        }
        add-zle-hook-widget line-finish _transient_prompt_line_finish
        add-zsh-hook precmd _transient_prompt_restore
      '';
    };

    # Two-line, git-aware prompt (replaces the old "[user@host:path]$").
    programs.starship = {
      enable = true;
      settings = {
        add_newline = true;

        format = ''
          [┌─](bold green)$username$hostname$directory$git_branch$git_status$fill$time
          [└─❯](bold green) '';

        fill.symbol = " ";

        username = {
          show_always = true;
          style_user = "bold blue";
          style_root = "bold red";
          format = "[$user]($style)";
        };

        hostname = {
          ssh_only = false;
          style = "bold blue";
          format = "[@$hostname]($style) ";
        };

        directory = {
          style = "bold cyan";
          truncation_length = 3;
          truncate_to_repo = true;
          format = "[󰉋 $path]($style)[$read_only]($read_only_style) ";
        };

        git_branch = {
          symbol = " ";
          style = "bold purple";
          # Long MR branch names (feat/166-discord-bot-to-…) otherwise push
          # the first line past the terminal width, so it wraps and splits
          # the prompt.
          truncation_length = 32;
          truncation_symbol = "…";
          format = "[on](white) [$symbol$branch]($style) ";
        };

        git_status = {
          style = "bold red";
          format = "([$all_status$ahead_behind]($style) )";
        };

        time = {
          disabled = false;
          style = "bold yellow";
          time_format = "%H:%M";
          format = "[$time]($style)";
        };

        character = {
          success_symbol = "[❯](bold green)";
          error_symbol = "[❯](bold red)";
        };
      };
    };

    services.gpg-agent = {
      enable = true;
      pinentry.package = pkgs.pinentry-curses;
    };

    home.file.".config/wallpapers".source = ../wallpapers;

    home.file.".local/bin/wallpaper-rotate" = {
      executable = true;
      source = pkgs.writeShellScript "wallpaper-rotate" ''
        dir="$HOME/.config/wallpapers"

        # Wait for awww-daemon to be ready (avoids a race on login/boot)
        for i in $(seq 1 20); do
          ${pkgs.awww}/bin/awww query >/dev/null 2>&1 && break
          sleep 0.3
        done

        wall=$(${pkgs.findutils}/bin/find -L "$dir" -maxdepth 1 -type f \
          \( -name "*.jpg" -o -name "*.jpeg" -o -name "*.png" \) \
          2>/dev/null | ${pkgs.coreutils}/bin/shuf -n1)
        if [ -n "$wall" ]; then
          ${pkgs.awww}/bin/awww img "$wall" \
            --transition-type random \
            --transition-fps 60 \
            --transition-duration 2
        else
          ${pkgs.awww}/bin/awww clear 1c1c1e
        fi
      '';
    };

    # Reapplies the current wallpaper to any monitor that shows up after
    # login (e.g. a USB-C dock plugged in later) — awww-daemon otherwise
    # just leaves newly-added outputs black until the next 10-minute
    # wallpaper-rotate tick. Listens on Hyprland's event socket instead of
    # polling; see https://wiki.hyprland.org/IPC/.
    home.file.".local/bin/wallpaper-monitor-watch" = {
      executable = true;
      source = pkgs.writeShellScript "wallpaper-monitor-watch" ''
        ${pkgs.socat}/bin/socat -U - UNIX-CONNECT:"$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock" |
        while IFS= read -r line; do
          case "$line" in
            monitoraddedv2*)
              data="''${line#*>>}"
              name="''${data#*,}"
              name="''${name%%,*}"

              # Give awww-daemon a moment to register the new output before targeting it.
              sleep 1

              img=$(${pkgs.awww}/bin/awww query 2>/dev/null | ${pkgs.gnused}/bin/sed -n 's/.*image: //p' | head -n1)
              if [ -n "$img" ] && [ -n "$name" ]; then
                ${pkgs.awww}/bin/awww img "$img" -o "$name"
              fi
              ;;
          esac
        done
      '';
    };

    systemd.user = {
      services.wallpaper-rotate = {
        Unit = {
          Description = "Rotate desktop wallpaper";
          After = [ "graphical-session.target" ];
        };
        Service = {
          Type = "oneshot";
          ExecStart = "%h/.local/bin/wallpaper-rotate";
        };
      };

      timers.wallpaper-rotate = {
        Unit.Description = "Wallpaper rotation timer";
        Timer = {
          OnBootSec = "10min";
          OnUnitActiveSec = "10min";
        };
        Install.WantedBy = [ "timers.target" ];
      };

      # Installs custom.flatpakApps from Flathub at login and keeps every
      # installed Flatpak updated (daily timer below) — Flatpak apps don't
      # follow the system's nixpkgs upgrades. Only installs: an ID dropped
      # from the list stays until `flatpak uninstall --user <id>`.
      services.flatpak-apps = {
        Unit = {
          Description = "Install and update Flathub apps";
          After = [ "graphical-session.target" ];
        };
        Service = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "flatpak-apps" ''
            set -eu
            flatpak=${pkgs.flatpak}/bin/flatpak
            $flatpak --user remote-add --if-not-exists flathub \
              https://dl.flathub.org/repo/flathub.flatpakrepo
            ${lib.optionalString (config.custom.flatpakApps != [ ]) ''
              $flatpak --user install --noninteractive --or-update flathub \
                ${lib.escapeShellArgs config.custom.flatpakApps}
            ''}
            $flatpak --user update --noninteractive
            $flatpak --user uninstall --noninteractive --unused
          '';
          # Network is often not up yet right at login.
          Restart = "on-failure";
          RestartSec = "60";
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };

      timers.flatpak-apps = {
        Unit.Description = "Daily Flatpak update";
        Timer = {
          OnCalendar = "daily";
          Persistent = true;
        };
        Install.WantedBy = [ "timers.target" ];
      };

      services.protonvpn = {
        Unit = {
          Description = "ProtonVPN";
          After = [ "graphical-session.target" "network.target" ];
          PartOf = [ "graphical-session.target" ];
        };
        Service = {
          ExecStart = "${protonVpn}/bin/protonvpn-app";
          Restart = "on-failure";
          RestartSec = "5";
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };

      # Run as a unit rather than from hyprland.start: it starts once uwsm has
      # exported the Wayland env, and gets restarted if the server dies.
      services.vicinae = {
        Unit = {
          Description = "Vicinae launcher server";
          After = [ "graphical-session.target" ];
          PartOf = [ "graphical-session.target" ];
        };
        Service = {
          # Its bundled input server gets /dev/input + /dev/uinput access
          # from the input/uinput groups (modules/nixos/base.nix).
          # On a fresh install, flatpak-apps creates the Flatpak exports dir
          # only after Vicinae is up, so it never watched it and Flatpak apps
          # (Discord, Spotify) stayed missing until a restart.
          ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p %h/.local/share/flatpak/exports/share/applications";
          ExecStart = "${pkgs.vicinae}/bin/vicinae server --replace";
          Restart = "always";
          RestartSec = "2";
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };
    };

  };
}
