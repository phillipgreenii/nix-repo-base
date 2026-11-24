# alert-contract-check: the alert contract checks C1-C8, X1-X5 and the shared log-rule harness
# (convention page docs/alert-runbooks.md). One wrapped Python script; the tools it drives
# (promtool, lokitool, logcli) are put on its PATH.
{ pkgs }:
let
  python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
in
pkgs.runCommand "alert-contract-check"
  {
    nativeBuildInputs = [ pkgs.makeWrapper ];
    meta.mainProgram = "alert-contract-check";
  }
  ''
    install -Dm644 ${./alert-contract-check.py} $out/libexec/alert-contract-check/alert-contract-check.py
    makeWrapper ${python}/bin/python3 $out/bin/alert-contract-check \
      --add-flags $out/libexec/alert-contract-check/alert-contract-check.py \
      --prefix PATH : ${
        pkgs.lib.makeBinPath [
          pkgs.prometheus.cli
          pkgs.grafana-loki
        ]
      }
  ''
