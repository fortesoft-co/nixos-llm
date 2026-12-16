# modelPinsLib: nixos-model-pins' constructors (its flake's lib),
# passed in by flake.nix.
{ modelPinsLib }:
{
  imports = [
    ./options.nix
    (import ./pins.nix modelPinsLib)
    ./providers/llama-cpp.nix
    ./providers/basalt.nix
    ./router.nix
  ];
}
