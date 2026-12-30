package demo;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

public final class PackagedResult {
    public static final String RESOURCE_PATH = "/demo/nix_realized.txt";

    public static String read() throws IOException {
        try (InputStream in = PackagedResult.class.getResourceAsStream(RESOURCE_PATH)) {
            if (in == null) {
                throw new IOException("Missing classpath resource: " + RESOURCE_PATH);
            }
            return new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    private PackagedResult() {}
}
