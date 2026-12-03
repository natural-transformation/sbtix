{ pkgs ? import <nixpkgs> {} }:
let
  # Stand in for downloaded files so this exercises the mirror builder offline.
  sbtix = pkgs.callPackage ../plugin/nix-exprs/sbtix.nix {
    fetchurl = { url, sha256 }: url;
  };
  contents = "shared artifact";
  digest = builtins.hashString "sha256" contents;
  first = pkgs.writeText "first-artifact" contents;
  last = pkgs.writeText "last-artifact" contents;
  alternateContents = "overwritten artifact";
  alternate = pkgs.writeText "overwritten-artifact" alternateContents;
  alternateDigest = builtins.hashString "sha256" alternateContents;
  fetched = file: { url = file; sha256 = pkgs.lib.toUpper digest; };
  localRepo = pkgs.runCommand "local-ivy-repo" {} ''
    mkdir -p "$out/org.example/tool/1.0/jars"
    printf %s 'built artifact' > "$out/org.example/tool/1.0/jars/tool.jar"
  '';
  ivyPath = "org.example/tool/1.0/jars/tool.jar";
  nestedPath = "maven/org/example/widget/1.10/classifiers/widget-1.10-sources.jar";
  pomPath = "maven/org/example/widget/1.2/widget-1.2.pom";
  repo = sbtix.mkRepo "test-mirror" {
    "/${nestedPath}" = fetched first;
    "/${pomPath}" = { url = alternate; sha256 = alternateDigest; };
    "${pomPath}" = fetched last;
    "ivy/${ivyPath}" = { type = "built"; path = ivyPath; };
  } localRepo;
  empty = sbtix.mkRepo "test-empty-mirror" {} "";
in
pkgs.runCommand "check-sbtix-mirror" {} ''
  test -d "${empty}/cas"
  test -z "$(find "${empty}" -mindepth 1 ! -path "${empty}/cas")"

  test "$(readlink "${repo}/${nestedPath}")" = "${first}"
  test "$(readlink "${repo}/${pomPath}")" = "${last}"
  # A leading slash aliases the same mirror path, but its artifact is still in the CAS.
  test "$(readlink "${repo}/cas/${alternateDigest}")" = "${alternate}"
  # When two artifacts share a digest, the final sorted path wins.
  test "$(readlink "${repo}/cas/${digest}")" = "${last}"

  localArtifact="$(readlink "${repo}/ivy/${ivyPath}")"
  cmp "$localArtifact" "${localRepo}/${ivyPath}"
  test "$(readlink "${repo}/cas/${builtins.hashString "sha256" "built artifact"}")" = "$localArtifact"

  metadata="${repo}/maven/org/example/widget/maven-metadata.xml"
  test "$(find "${repo}" -name maven-metadata.xml)" = "$metadata"
  diff -u "$metadata" - <<'XML'
  <metadata>
    <groupId>org.example</groupId>
    <artifactId>widget</artifactId>
    <versioning>
      <versions>
        <version>1.10</version>
        <version>1.2</version>
      </versions>
    </versioning>
  </metadata>
  XML
  touch "$out"
''
