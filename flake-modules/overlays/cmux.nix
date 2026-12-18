# cmux overlay module. Surfaces nixpkgs' cmux (unmodified, from the consumer's
# nixpkgs-unstable) as pkgs.cmux, and the CLI inside its app bundle as
# pkgs.cmux-cli. darwin only (cmux is a macOS app).
#
# MUST be applied AFTER self.overlays.unstable (it reads final.unstable) and
# AFTER any overlay that also defines cmux, so this definition wins.
#
# 2026-12-02: cmux comes from unstable because stable's cmux lags. Retry
# stable (pkgs.cmux straight from nixpkgs) after the next channel upgrade
# (2027.05.*; rechecked 2026-12-17: 26.11 has 0.64.22, unstable 0.65.2.2), then drop this overlay.
_: {
  flake.overlays.cmux =
    final: prev:
    if prev.stdenv.hostPlatform.system == "aarch64-darwin" then
      {
        cmux =
          final.unstable.cmux
            or (throw "overlays.cmux needs overlays.unstable applied before it (final.unstable is missing)");
        cmux-cli = final.callPackage ./cmux-cli.nix { };
      }
    else
      { };
}
