{
  description = "bree-core development shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { nixpkgs, ... }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in {
      devShells = forAll (pkgs:
        let beam = pkgs.beam.packages.erlang_28;
        in {
          default = pkgs.mkShell {
            packages = [ beam.erlang beam.elixir_1_19 pkgs.protobuf pkgs.protoc-gen-elixir pkgs.postgresql_17 pkgs.inotify-tools ];
            shellHook = ''
              export MIX_HOME="$PWD/.nix-mix" HEX_HOME="$PWD/.nix-hex" ERL_AFLAGS="-kernel shell_history enabled"
              export PATH="$MIX_HOME/bin:$MIX_HOME/escripts:$HEX_HOME/bin:$PATH"
            '';
          };
        });
    };
}
