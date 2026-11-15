{
  description = "Declaratively pinned LLM models for NixOS: GGUF weights and vision projectors pinned by revision and sha256, and served through llama.cpp's router (more providers to follow).";

  # Pinning, download, verification and placement of the model files.
  # Its constructors are passed to the modules directly (not through
  # _module.args), so other consumers of nixos-model-pins in the same
  # system never collide with this one.
  inputs.model-pins.url = "github:fortesoft-co/nixos-model-pins";

  outputs =
    { self, model-pins }:
    {
      nixosModules = {
        llm = {
          imports = [
            (import ./modules/default.nix { modelPinsLib = model-pins.lib; })
            model-pins.nixosModules.model-pins
          ];
        };
        default = self.nixosModules.llm;
      };
    };
}
