{
  description = "Declaratively pinned LLM models for NixOS: weights, vision projectors and draft heads pinned by revision and sha256, and served through llama.cpp's router or Basalt.";

  # Pinning, download, verification and placement of the model files.
  # Its constructors are passed to the modules directly (not through
  # _module.args), so other consumers of nixos-model-pins in the same
  # system never collide with this one.
  inputs.model-pins.url = "github:fortesoft-co/nixos-model-pins";

  # The basalt provider's service (services.basalt). Its module builds
  # the package from the host's nixpkgs; this flake never evaluates
  # its nixpkgs input.
  inputs.nixos-basalt.url = "github:fortesoft-co/nixos-basalt";

  outputs =
    {
      self,
      model-pins,
      nixos-basalt,
    }:
    {
      nixosModules = {
        llm = {
          imports = [
            (import ./modules/default.nix { modelPinsLib = model-pins.lib; })
            model-pins.nixosModules.model-pins
            nixos-basalt.nixosModules.basalt
          ];
        };
        default = self.nixosModules.llm;
      };
    };
}
