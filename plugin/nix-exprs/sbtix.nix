# This file originates from SBTix
{ runCommand, fetchurl, lib, stdenv, jdk, jre, sbt, writeText, makeWrapper, gawk, python3
}:
let
    inherit (lib)
      catAttrs
      concatLists
      concatMap
      concatStringsSep
      flatten
      foldr
      mapAttrsToList
      optionalString
      unique
      ;

    sbtTemplate = repoDefs: versioning:
    let
        buildSbt = writeText "build.sbt" ''
          scalaVersion := "${versioning.scalaVersion}"
        '';

        mainScala = writeText "Main.scala" ''
          object Main extends App {
            println("hello nix")
          }
        '';

        buildProperties = writeText "build.properties" ''
          sbt.version=${versioning.sbtVersion}
        '';

        # SBT Launcher Configuration
        # http://www.scala-sbt.org/0.13.5/docs/Launcher/Configuration.html
        sbtixRepos = writeText "sbt-setup-template-repos" ''
        [repositories]
        ${concatStringsSep "\n  " repoDefs}
        '';
    in stdenv.mkDerivation (rec {
            name = "sbt-setup-template";

            dontPatchELF      = true;
            dontStrip         = true;

            # set environment variable to affect all SBT commands
            SBT_OPTS = ''
             -Dsbt.ivy.home=./.ivy2/
             -Dsbt.boot.directory=./.sbt/boot/
             -Dsbt.global.base=./.sbt
             -Dsbt.global.staging=./.staging
             -Dsbt.override.build.repos=true
             -Dsbt.repository.config=${sbtixRepos}
            '';

            unpackPhase = ''
              runHook preUnpack

              ln -s ${buildSbt}  ./build.sbt
              ln -s ${mainScala} ./Main.scala

              mkdir -p ./project

              ln -s ${buildProperties} ./project/build.properties

              runHook postUnpack
            '';

            buildInputs = [ jdk sbt ];

            buildPhase = ''
              runHook preBuild

              ${sbtixShellHelpers}
              sbtix_setup_local_sbt_home
              sbtix_sbt update

              runHook postBuild
            '';

            installPhase =''
              runHook preInstall

              mkdir -p $out
              # Copy the hidden ivy lock files. Only keep ivy cache folder, not ivy local. local might be empty now but I want to be sure it is not polluted in the future.
              rm -rf ./.ivy2/local
              cp -r --remove-destination ./.ivy2 $out/ivy
              cp -r --remove-destination ./.sbt $out/sbt

              runHook postInstall
            '';
    });

  mergeSbtTemplates = templates: runCommand "merge-sbt-template" {}
        (let
            copyTemplate = template:
                [ "cp -rns ${template}/ivy $out"
                  "cp -rns ${template}/sbt $out"
                  "chmod -R u+rw $out"
                ];
        in
            concatStringsSep "\n" (["mkdir -p $out"] ++ concatLists (map copyTemplate templates))
        );

  copyFile = name: input:
    runCommand name { inherit input; } ''
      cp -a $input $out
    '';

  sbtixShellHelpers = ''
    sbtix_sbt() {
      sbt --server "$@"
    }

    sbtix_setup_local_sbt_home() {
      localHome="$(pwd)/.sbt-home"
      localCache="$localHome/.cache"
      mkdir -p "$localHome" "$localCache"
      export SBT_OPTS="''${SBT_OPTS:-} -Duser.home=$localHome"
      export HOME="$localHome"
      export XDG_CACHE_HOME="$localCache"
    }

    sbtix_seed_sbt_boot() {
      if [ -d ${sbt}/share/sbt/boot ]; then
        echo "[SBTIX_NIX_DEBUG] Seeding sbt boot from ${sbt}/share/sbt/boot"
        mkdir -p ./.sbt-boot
        cp -RL ${sbt}/share/sbt/boot/. ./.sbt-boot/
        chmod -R u+w ./.sbt-boot || true
      fi
    }

    sbtix_prepare_sbt() {
      sbtix_setup_local_sbt_home
      sbtix_seed_sbt_boot
    }

    sbtix_copy_stage_roots() {
      local output="$1"
      local stageDir
      local found=1

      while IFS= read -r stageDir; do
        echo "[SBTIX_NIX_DEBUG] Copying staged application from $stageDir"
        cp -r "$stageDir"/. "$output"/
        found=0
      done < <(
        find . -type d \
          \( -path '*/target/universal/stage' -o -path '*/target/out/*/universal/stage' \) \
          ! -path '*/streams/*' \
          | sort -u
      )

      return "$found"
    }

    sbtix_stage_program() {
      local output="$1"
      shift
      local stage_command
      local stage_succeeded=0

      for stage_command in "$@"; do
        echo "[SBTIX_NIX_DEBUG] Running stage command: $stage_command"
        if sbtix_sbt "$stage_command"; then
          stage_succeeded=1
          if sbtix_copy_stage_roots "$output"; then
            return 0
          fi
        else
          echo "[SBTIX_NIX_DEBUG] Stage command failed: $stage_command" 1>&2
        fi
      done

      if [ "$stage_succeeded" -eq 0 ]; then
        echo "error: buildSbtProgram could not run any configured stage command." 1>&2
      else
        echo "error: buildSbtProgram did not find staged application output." 1>&2
      fi
      echo "expected: a stage command creates target/universal/stage or target/out/.../universal/stage, usually via sbt-native-packager." 1>&2
      echo "if this project is a library, use sbtix.buildSbtLibrary instead." 1>&2
      echo "for custom layouts, use sbtix.buildSbtProject with an installPhase." 1>&2
      return 1
    }
  '';

in rec {
    # Leaves sbt build output (`target` directories) out of a source tree.
    #
    # Build output is not source. With sbt 2 it also holds symlinks into the sbt
    # cache, which do not exist inside the Nix sandbox. Use this for a `src`
    # that is a working directory, for example:
    #   src = sbtix.withoutSbtOutput (lib.cleanSource ./.);
    withoutSbtOutput = src: lib.cleanSourceWith {
      inherit src;
      filter = path: type: !(type == "directory" && baseNameOf path == "target");
    };

    mkRepo = name: artifacts: localBuildsRepo:
      let
        manifestEntry = path: attrs:
          let built = attrs.type or null == "built";
          in {
            inherit path;
            source = if built then
              if localBuildsRepo == "" then
                abort "'sbtixBuildInputs' parameter missing from 'buildSbtProgram'/'buildSbtLibrary', but local dependencies found."
              else
                # Link directly to a store file so the final package can reference
                # a local artifact without retaining the entire local repository.
                copyFile (baseNameOf attrs.path) (localBuildsRepo + "/" + attrs.path)
            else fetchurl { inherit (attrs) url sha256; };
            sha256 = if built then null else attrs.sha256;
          };
      in runCommand name {
        nativeBuildInputs = [ python3 ];
        manifest = builtins.toJSON (mapAttrsToList manifestEntry artifacts);
        passAsFile = [ "manifest" ];
      } ''
        mkdir -p "$out/cas"
        cd "$out"
        python3 - "$manifestPath" <<'PY'
        import hashlib
        import json
        import os
        import sys
        import xml.etree.ElementTree as ET
        from collections import defaultdict
        from fnmatch import fnmatchcase
        from pathlib import Path

        with open(sys.argv[1]) as manifest:
            entries = json.load(manifest)

        cas = {}
        for entry in entries:
            path = Path(entry["path"].lstrip("/"))
            source = entry["source"]
            path.parent.mkdir(parents=True, exist_ok=True)
            # Distinct lock keys can resolve to the same mirror path.
            if path.is_symlink():
                path.unlink()
            path.symlink_to(source)

            if entry["sha256"] is None:
                sha256 = hashlib.sha256()
                with open(source, "rb") as artifact:
                    while chunk := artifact.read(1024 * 1024):
                        sha256.update(chunk)
                digest = sha256.hexdigest()
            else:
                digest = entry["sha256"].lower().replace("/", "_")
            # The last artifact in lock-path order supplies the link for a shared hash.
            cas[digest] = source

        for digest, source in cas.items():
            (Path("cas") / digest).symlink_to(source)

        # Walk the finished mirror once so aliases use the names and directories
        # present on this filesystem. Each physical module gets one version set.
        versions = defaultdict(set)
        for directory, subdirs, files in os.walk("."):
            if directory == ".":
                subdirs[:] = [name for name in subdirs if name != "cas" and not name.startswith(".")]
                continue
            for name in files:
                # Classifier artifacts can live below the version directory.
                for version_dir in (Path(directory) / name).parents:
                    module_dir = version_dir.parent
                    if not module_dir.parts:
                        break
                    if version_dir.name.startswith("."):
                        continue
                    prefix = f"{module_dir.name}-{version_dir.name}"
                    if fnmatchcase(name, prefix + ".*") or fnmatchcase(name, prefix + "-*.*"):
                        versions[module_dir].add(version_dir.name)

        for module_dir, revisions in versions.items():
            metadata = ET.Element("metadata")
            group = ".".join(module_dir.parts[1:-1])
            if group:
                ET.SubElement(metadata, "groupId").text = group
            ET.SubElement(metadata, "artifactId").text = module_dir.name
            version_list = ET.SubElement(ET.SubElement(metadata, "versioning"), "versions")
            for revision in sorted(revisions):
                ET.SubElement(version_list, "version").text = revision
            ET.indent(metadata)
            (module_dir / "maven-metadata.xml").write_bytes(ET.tostring(metadata, encoding="utf-8") + b"\n")
        PY
      '';

    repoConfig = {repos, nixrepo, name}:
        let
            repoPatternOptional = repoPattern:
                optionalString (repoPattern != "") ", ${repoPattern}";
            
            # Add explicit pattern for Maven repos to handle POM files correctly
            mavenPattern = "[organization]/[module]/[revision]/[artifact]-[revision](-[classifier]).[ext]";
            
            repoPath = repoName: repoPattern:
                let 
                  # Use Maven pattern for public repos
                  pattern = if repoName == "public" 
                           then mavenPattern
                           else repoPattern;
                in
                [ "${name}-${repoName}: file://${nixrepo}/${repoName}/${repoPatternOptional pattern}" ];
        in
            concatLists (mapAttrsToList repoPath repos);

    ivyRepoPattern = "[organization]/[module]/(scala_[scalaVersion]/)(sbt_[sbtVersion]/)[revision]/[type]s/[artifact](-[classifier]).[ext]";

    mergeAttr = attr: repo:
        foldr (a: b: a // b) {} (catAttrs attr repo);

    buildSbtProject = args@{repo, name, buildInputs ? [], sbtixBuildInputs ? "", sbtOptions ? "", pluginBootstrap ? "", ...}:
      let
          localBuildsRepo =
            if builtins.typeOf sbtixBuildInputs == "list" then
              abort "Update notice: see the sbtix README to learn how to use 'sbtixBuildInputs'"
            else
              sbtixBuildInputs;
          versionings = unique (flatten (catAttrs "versioning" repo));
          scalaVersion = (builtins.head versionings).scalaVersion;
          artifacts = mergeAttr "artifacts" repo;
          repos = mergeAttr "repos" repo;
          nixrepo = mkRepo "${name}-repo" artifacts localBuildsRepo;

          localRepoEntry = "local";
          remoteDefaults = [
            "maven-central"
            "typesafe-ivy-releases: https://repo.typesafe.com/typesafe/ivy-releases/, ${ivyRepoPattern}"
          ];
          repoDefs = (repoConfig { inherit repos nixrepo name; }) ++ (
            if (localBuildsRepo == "") then [] else [
              "sbtix-local-maven-dependencies: file://${localBuildsRepo}, ${mavenPattern}"
              "sbtix-local-ivy-dependencies: file://${localBuildsRepo}, ${ivyRepoPattern}"
            ]) ++ [ localRepoEntry ] ++ remoteDefaults;

          # SBT Launcher Configuration
          # http://www.scala-sbt.org/0.13.5/docs/Launcher/Configuration.html
          sbtixRepos = writeText "${name}-repos" ''
            [repositories]
              ${concatStringsSep "\n  " repoDefs}
            '';
            
          # Define Maven pattern for consistency
          mavenPattern = "[organization]/[module]/[revision]/[artifact]-[revision](-[classifier]).[ext]";

      in stdenv.mkDerivation (rec {
            dontPatchELF      = true;
            dontStrip         = true;
            doDist            = true;

            # COURSIER_CACHE env variable is needed if one wants to use non-sbtix repositories in the below repo list, which is sometimes useful.
            COURSIER_CACHE = "./.cache/coursier/v1";

            # Marker for sbt builds running under the Nix sandbox.
            #
            # Some projects use this to disable tasks that would otherwise try to
            # download tools at build time (e.g. scalafmt downloads its core jars).
            SBTIX_NIX_BUILD = "1";

            # set environment variable to affect all SBT commands
            SBT_OPTS = ''
              -Dsbt.ivy.home=./.ivy2/
              -Dsbt.boot.directory=./.sbt-boot
              -Dsbt.global.base=./.sbt
              -Dsbt.global.staging=./.staging
              -Dsbt.override.build.repos=true
              -Dsbt.repository.config=${sbtixRepos}
              -Dsbt.offline=true
              -Dsbtix.nixBuild=true
              ${sbtOptions}
            '';

            buildPhase = ''
              runHook preBuild

              ${sbtixShellHelpers}
              export COURSIER_CACHE=$(pwd)/.coursier-cache
              baseSbtOpts="''${SBT_OPTS:-}"
              export SBT_OPTS="$baseSbtOpts ${sbtOptions} -Dsbt.ivy.home=./.ivy2-home -Dsbt.boot.directory=./.sbt-boot -Dcoursier.cache=./.coursier-cache"
              sbtix_prepare_sbt

              # Setup local directory for plugin
              ${pluginBootstrap}

              echo "[SBTIX_NIX_DEBUG] localBuildsRepo='${localBuildsRepo}'"
              if [ -n "${localBuildsRepo}" ]; then
                mkdir -p ./.ivy2-home/local
                cp -RL ${localBuildsRepo}/. ./.ivy2-home/local/
                chmod -R u+w ./.ivy2-home/local
                echo "[SBTIX_NIX_DEBUG] Contents of ./.ivy2-home/local (depth 3):"
                find ./.ivy2-home/local -maxdepth 3 -mindepth 1 -print
              else
                echo "[SBTIX_NIX_DEBUG] No localBuildsRepo provided"
              fi

              echo "[SBTIX_NIX_DEBUG] sbtixRepos configuration:"
              cat ${sbtixRepos}

              sbtix_sbt compile
              runHook postBuild
            '';

            distPhase = ''
              runHook preDist

              echo 1>&2 "replacing copies by references..."
              saved=0
              while read file; do
                hash="$(sha256sum "$file" | cut -c -64 | tr / _)"
                entry="${nixrepo}/cas/$hash"
                if [[ -e $entry ]]; then
                  size="$(stat -c%s $file)"
                  echo 1>&2 "replacing $file ($size bytes)"
                  saved=$[saved+size]
                  rm $file
                  ln -s "$(readlink "$entry")" "$file"
                fi
              done < <(find $out -type f)
              echo 1>&2 "saved $[saved/1000] kB"

              runHook postDist
            '';

            # These inputs are only meant for the build process. If they stick
            # around in the outputs, they'd just bloat the user package for no
            # good reason.
            disallowedReferences = [
              sbtixRepos
              nixrepo
            ]
            ++ lib.optional (localBuildsRepo != "") [
              localBuildsRepo
            ];
        } // args // {
            repo = null;
            buildInputs = [ makeWrapper jdk sbt ] ++ buildInputs;
        });

    buildSbtLibrary = args@{repo, ...}:
      let
        mainRepo = builtins.head repo;
        scalaVersion = (builtins.head mainRepo.versioning).scalaVersion;
      in buildSbtProject ({
        installPhase = ''
          runHook preInstall

          ${sbtixShellHelpers}
          sbtix_prepare_sbt
          sbtix_sbt ++${scalaVersion} publishLocal
          mkdir -p $out/
          localIvyDir="./.ivy2-home/local"
          if [ -d "$localIvyDir" ]; then
            cp -r "$localIvyDir/." $out/
          else
            echo "warning: expected Ivy cache at $localIvyDir but it was not created" 1>&2
          fi

          runHook postInstall
        '';
    } // args);

    buildSbtProgram = args:
      let
        stageCommandsArg =
          if args ? stageCommands then args.stageCommands
          else if args ? stageCommand then args.stageCommand
          else [ "Universal / stage" "stage" ];
        stageCommands =
          if builtins.typeOf stageCommandsArg == "list"
          then stageCommandsArg
          else [ stageCommandsArg ];
        stageCommandsArray = concatStringsSep "\n" (map (cmd: "            ${lib.escapeShellArg cmd}") stageCommands);
        programArgs = builtins.removeAttrs args [ "stageCommand" "stageCommands" ];
      in buildSbtProject ({
        installPhase = ''
          runHook preInstall

          ${sbtixShellHelpers}
          sbtix_prepare_sbt
          mkdir -p $out/

          stage_commands=(
${stageCommandsArray}
          )

          if ! sbtix_stage_program "$out" "''${stage_commands[@]}"; then
            exit 1
          fi
          if [ -d "$out/bin" ]; then
            while IFS= read -r p; do
              wrapProgram "$p" --prefix PATH : ${jre}/bin --prefix PATH : ${gawk}/bin
            done < <(find "$out/bin" -type f -executable)
          fi

          runHook postInstall
        '';
    } // programArgs);
}
