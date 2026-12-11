{
  lib,
  runCommand,
  python3,
  claude-code,
  makeWrapper,
}:
let
  python = python3.withPackages (ps: [ ps.aiohttp ]);
in
runCommand "claude-gateway"
  {
    nativeBuildInputs = [ makeWrapper ];
    meta.mainProgram = "claude-gateway";
  }
  ''
    install -Dm644 ${./gateway.py} $out/share/claude-gateway/gateway.py
    makeWrapper ${python.interpreter} $out/bin/claude-gateway \
      --add-flags "-I -B $out/share/claude-gateway/gateway.py" \
      --set CLAUDE_BIN ${lib.getExe claude-code}
  ''
