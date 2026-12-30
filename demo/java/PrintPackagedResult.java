package demo;

import java.io.IOException;

public final class PrintPackagedResult {
    public static void main(String[] args) throws IOException {
        System.out.println("=== Packaged Nix Resource Output ===");
        System.out.print(PackagedResult.read());
        System.out.println("final.runtime.feature=" + Runtime.version().feature());
        System.out.println("final.runtime.version=" + Runtime.version());
        System.out.println("final.java.home=" + System.getProperty("java.home"));
    }

    private PrintPackagedResult() {}
}
