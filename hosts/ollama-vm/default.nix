{ ... }:

# The Ollama VM: a Proxmox guest on Starlord (VM 124) that serves Ollama on the
# Tesla P4. The card arrives by PCI passthrough, so this file is the guest half
# of the plan's Stage 4; nothing here runs until S106 creates the VM.
{
  imports = [ ../common ./configuration.nix ];
}
