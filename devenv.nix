{ pkgs, bikeshed, ... }@args:
let
  lib' = bikeshed.lib;
in
{
  imports = [
    bikeshed.devenvModules.recommended
  ];

  profiles = lib'.importRec1 ./devenv args;

  enterTest = ''
    PATH="${pkgs.git}/bin:$PATH" bash ./pkgs/git-project/tests/submodules.sh
  '';

  git-hooks.hooks.nixfmt = {
    excludes = [ "pkgs/npm/_.*\\.nix" ];
  };

  git-hooks.hooks.markdownlint = {
    excludes = [
      "hosts/shared/skills/.*"
      "lib/agents/memory/.*"
      "pkgs/agentskills/local/skills/.*"
    ];
    settings.configuration = {
      # instructions in certain folders will be merged into a single file
      MD041 = false;
    };
  };
}
