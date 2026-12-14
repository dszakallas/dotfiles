{
  lib,
  symlinkJoin,
  writeShellApplication,
  installShellFiles,
  git,
  coreutils,
  bd,
}:

let
  # Fragments are concatenated in file name order; 90-main.sh calls main last.
  sources = lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".sh" name) (
    builtins.readDir ./src
  );
  script = lib.concatMapStringsSep "\n" (name: builtins.readFile (./src + "/${name}")) (
    lib.attrNames sources
  );

  bin = writeShellApplication {
    name = "git-project";
    runtimeInputs = [
      git
      coreutils
      bd
    ];
    text = script;
  };
in
symlinkJoin {
  name = "git-project";
  paths = [ bin ];
  nativeBuildInputs = [ installShellFiles ];
  postBuild = ''
    installManPage ${./git-project.1}
    installShellCompletion --bash --name git-project ${./completions/git-project.bash}
    installShellCompletion --zsh --name _git-project ${./completions/_git-project}
    installShellCompletion --fish --name git-project.fish ${./completions/git-project.fish}
  '';
  meta = with lib; {
    description = "Git project utility for managing bare repositories, agent worktrees, and beads";
    mainProgram = "git-project";
  };
}
