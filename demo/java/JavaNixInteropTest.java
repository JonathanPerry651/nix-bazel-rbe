package demo;

import java.io.IOException;
import java.util.List;

public final class JavaNixInteropTest {
    public static void main(String[] args) throws IOException {
        int feature = Runtime.version().feature();
        if (feature != 27) {
            throw new AssertionError("Expected JDK 27 runtime, got " + feature + " (" + Runtime.version() + ")");
        }

        String expectedNixOut = requireEnv("EXPECTED_NIX_OUT");
        String expectedNixJdk = requireEnv("EXPECTED_NIX_JDK");

        String content = PackagedResult.read();
        List<String> required = List.of(
                "stamp.value=bazel-java-plugin->nix-expr->bazel-resources->stdout",
                "processor.jdk.feature=27",
                "processor.latest.source=RELEASE_27",
                "codegen.runtime.feature=27",
                "codegen.java.home=/nix/store/",
                "codegen.greeting=hello-from-nix-derivation",
                "nix.derivation.out=" + expectedNixOut,
                "nix.jdk.store_path=" + expectedNixJdk
        );
        for (String expected : required) {
            if (!content.contains(expected)) {
                throw new AssertionError("Missing expected line: " + expected + "\nActual:\n" + content);
            }
        }

        PrintPackagedResult.main(new String[0]);
        System.out.println("PASS: java_plugin -> java_binary -> nix_expr -> java_library(resources) -> java_binary(stdout) verified on JDK 27!");
    }

    private static String requireEnv(String name) {
        String val = System.getenv(name);
        if (val == null || val.isEmpty()) {
            throw new AssertionError("Required environment variable not set: " + name);
        }
        return val;
    }

    private JavaNixInteropTest() {}
}
