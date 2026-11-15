{
  description = "Declaratively pinned LLM models for NixOS: GGUF weights and vision projectors pinned by revision and sha256, and served through llama.cpp's router (more providers to follow).";

  # Pinning, download, verification and placement of the model files.
  inputs.model-pins.url = "github:fortesoft-co/nixos-model-pins";

  outputs =
    { self, model-pins }:
    {
      nixosModules = {
        llm = {
          imports = [
            ./modules/default.nix
            model-pins.nixosModules.model-pins
          ];
          _module.args.modelPinsLib = model-pins.lib;
        };
        default = self.nixosModules.llm;
      };
    };
}
