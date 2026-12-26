{
  description = "Ghostty terminal - build with nix, package as .deb for Debian/Ubuntu";

  inputs = {
    # Pinned to a March 2026 revision on purpose: its glibc (2.42) produces a
    # GLIBC_2.39 floor for the bundled libs, keeping the .deb installable on
    # Debian trixie (glibc 2.41) and Ubuntu 24.04 (2.39). Current
    # nixpkgs-unstable ships glibc 2.44, whose re-versioned math functions
    # (acosf, atan2f, sinh, cosh, ...) raise the floor to 2.43/2.44 and break
    # those distros. The two packages ghostty 1.4.0 needs from newer nixpkgs
    # (zig_0_17, blueprint-compiler >= 0.20) are injected from nixpkgs-new
    # below; everything else builds against the pinned glibc headers.
    nixpkgs.url = "github:nixos/nixpkgs/9cf7092bdd603554bd8b63c216e8943cf9b12512";

    # Current nixpkgs-unstable, used only as a package source for the two
    # build-time tools above. Pinned for reproducibility.
    nixpkgs-new.url = "github:nixos/nixpkgs/c6886d43ba48ee635b6fdd0959ce725b4d72efd2";

    ghostty.url = "github:ghostty-org/ghostty/v1.4.0";
    nix-to-deb = {
      url = "github:barstoolbluz/nix2deb";
      flake = true;
    };
  };

  outputs = { self, nixpkgs, nixpkgs-new, ghostty, nix-to-deb, ... }:
    let
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
      nixToDeb = nix-to-deb.lib.nixToDeb;

      mkPackages = system:
        let
          # Current-unstable package set, used ONLY as a source for the two
          # build tools ghostty 1.4.0 requires but the pinned (old) nixpkgs
          # lacks: zig_0_17 and blueprint-compiler (>= 0.20). Everything
          # runtime-visible (gtk4, glib, glibc headers, ...) still comes from
          # the pinned nixpkgs so bundled libs bind against glibc 2.42 and the
          # .deb keeps its GLIBC_2.39 floor (Debian trixie / Ubuntu 24.04).
          pkgsNew = import nixpkgs-new {
            inherit system;
            config.allowUnfree = true;
          };

          # NOTE: the outer parens around the first .extend are required —
          # Nix parses `a.extend f.extend g` as `a.extend (f.extend g)`
          # (method calls bind tighter than application), which would try to
          # select .extend on the overlay lambda itself.
          pkgs = ((import nixpkgs {
            inherit system;
            config.allowUnfree = true;
          }).extend (final: prev: {
            zig_0_17 = pkgsNew.zig_0_17;
            blueprint-compiler = pkgsNew.blueprint-compiler;
          })).extend ghostty.overlays.default;

          ghosttyDeb = nixToDeb {
            inherit pkgs;
            package = pkgs.ghostty;
            pname = "ghostty";
            version = builtins.replaceStrings [ "-dev" ] [ "" ] pkgs.ghostty.version;
            binName = "ghostty";
            realBinary = "${pkgs.ghostty}/bin/.ghostty-wrapped";

            # GTK4 app — bundle the full GTK runtime
            gtkSupport = true;
            gtkPackage = pkgs.gtk4;
            typelibPackages = [
              pkgs.cairo
              pkgs.gdk-pixbuf
              pkgs.glib
              pkgs.gobject-introspection
              pkgs.graphene
              pkgs.gtk4
              pkgs.gtk4-layer-shell
              pkgs.harfbuzz
              pkgs.libadwaita
              pkgs.pango
              pkgs.librsvg
            ];

            # Bundle libgtk4-layer-shell (may not be in distro repos)
            extraLibPackages = [ pkgs.gtk4-layer-shell ];

            # Extra env var specific to ghostty
            extraWrapperEnv = [
              { name = "GHOSTTY_RESOURCES_DIR"; value = "/usr/share/ghostty"; append = false; }
              # Seed the user's config from the bundled defaults on first run.
              #
              # Ghostty reads config ONLY from $XDG_CONFIG_HOME/ghostty/ (it
              # ignores XDG_CONFIG_DIRS entirely — verified against 1.3.1 and
              # 1.4.0 source), so a system-wide fallback file can never be
              # loaded directly. nix2deb's wrapper only emits `export
              # NAME="value"` lines, so we smuggle the seeding logic through
              # a command substitution in the value: the generated wrapper
              # runs it on every launch; it is a no-op once the user has
              # ~/.config/ghostty/config.ghostty (or the legacy `config`).
              # GHOSTTY_DEFAULT_CONFIG itself is not read by ghostty — it
              # just carries the logic.
              {
                name = "GHOSTTY_DEFAULT_CONFIG";
                value = ''$(d="''${XDG_CONFIG_HOME:-$HOME/.config}/ghostty"; if [ ! -e "$d/config.ghostty" ] && [ ! -e "$d/config" ]; then mkdir -p "$d" 2>/dev/null && cp /usr/share/ghostty/default-config/ghostty/config.ghostty "$d/config.ghostty" 2>/dev/null || :; fi)'';
                append = false;
              }
            ];

            # Data files to copy from the nix package's share/
            shareFiles = [
              "ghostty"
              "applications"
              "icons"
              "bash-completion"
              "zsh"
              "fish"
              "man"
              "dbus-1"
              "systemd"
              "metainfo"
              "locale"
              "bat"
              "kio"
              "nautilus-python"
              "nvim"
              "vim"
            ];

            # Terminfo: the main package's share/terminfo is empty; the xterm-ghostty
            # entry lives in a separate nix output. We bundle only xterm-ghostty
            # (under terminfo/x/) to avoid conflicting with ncurses-term's ghostty entry
            # (under terminfo/g/).
            extraShareCopies = [
              { src = "${pkgs.ghostty.terminfo}/share/terminfo/x"; dst = "terminfo/x"; }
              # Bundle JetBrains Mono (ghostty's default font) as a system font
              { src = "${pkgs.jetbrains-mono}/share/fonts/truetype"; dst = "fonts/truetype/jetbrains-mono"; }
              # Bundle default ghostty config (seeded into ~/.config/ghostty/
              # on first run by the wrapper — see GHOSTTY_DEFAULT_CONFIG above)
              # NOTE: nix2deb's extraShareCopies does `cp -rL "$src/."` which requires
              # src to be a directory, so wrap the file in one (workaround).
              { src = pkgs.runCommand "ghostty-default-config" { } ''
                  mkdir -p $out/ghostty
                  install -Dm644 ${./config.ghostty} $out/ghostty/config.ghostty
                ''; dst = "ghostty/default-config"; }
            ];

            # Note: "terminfo" omitted from shareFiles to avoid conflict with ncurses-term

            section = "x11";
            homepage = "https://ghostty.org";
            description = "Ghostty terminal emulator";
            longDescription = "A fast, feature-rich, and cross-platform terminal emulator that uses platform-native UI and GPU acceleration.\n .\n Built from source using Nix with bundled GTK4 and library dependencies.\n Uses the system glibc and GPU drivers for hardware compatibility.";
            depends = [ "libc6 (>= 2.39)" "dbus" "fontconfig" "xdg-utils" ];
            recommends = [ "fonts-noto-color-emoji" ];

            postinst = ''
              #!/bin/sh
              set -e
              if command -v update-desktop-database >/dev/null 2>&1; then
                update-desktop-database -q /usr/share/applications 2>/dev/null || true
              fi
              if command -v gtk-update-icon-cache >/dev/null 2>&1; then
                gtk-update-icon-cache -q /usr/share/icons/hicolor 2>/dev/null || true
              fi
              if command -v fc-cache >/dev/null 2>&1; then
                fc-cache -f /usr/share/fonts/truetype/jetbrains-mono 2>/dev/null || true
              fi
            '';
          };

        in {
          default = ghosttyDeb;
          deb = ghosttyDeb;
          unwrapped = pkgs.ghostty;
        };

    in {
      packages = forAllSystems mkPackages;
    };
}
