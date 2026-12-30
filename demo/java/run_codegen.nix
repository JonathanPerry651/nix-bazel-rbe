{ bash, coreutils, jdk, codegenTool }:
derivation {
  name = "java-nix-realized-resource";
  system = "x86_64-linux";
  builder = "${bash}/bin/bash";
  PATH = "${coreutils}/bin:${jdk}/bin";
  args = [
    "-ec"
    ''
      mkdir -p "$out/resources/demo"
      "${codegenTool}/bin/codegen-tool" --greeting "hello-from-nix-derivation" \
        > "$out/resources/demo/nix_realized.txt"
      echo "nix.derivation.out=$out" >> "$out/resources/demo/nix_realized.txt"
      echo "nix.jdk.store_path=${jdk}" >> "$out/resources/demo/nix_realized.txt"
    ''
  ];
}
