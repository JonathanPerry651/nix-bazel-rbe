package demo;

@BuildStamp("bazel-java-plugin->nix-expr->bazel-resources->stdout")
public final class CodegenTool {
    public static void main(String[] args) {
        String greeting = "default-greeting";
        for (int i = 0; i + 1 < args.length; i++) {
            if ("--greeting".equals(args[i])) {
                greeting = args[i + 1];
            }
        }
        System.out.println("stamp.value=" + GeneratedStampMetadata.STAMP_VALUE);
        System.out.println("processor.jdk.feature=" + GeneratedStampMetadata.PROCESSOR_JDK_FEATURE);
        System.out.println("processor.jdk.version=" + GeneratedStampMetadata.PROCESSOR_JDK_VERSION);
        System.out.println("processor.latest.source=" + GeneratedStampMetadata.PROCESSOR_SOURCE_VERSION);
        System.out.println("codegen.runtime.feature=" + Runtime.version().feature());
        System.out.println("codegen.runtime.version=" + Runtime.version());
        System.out.println("codegen.java.home=" + System.getProperty("java.home"));
        System.out.println("codegen.greeting=" + greeting);
    }

    private CodegenTool() {}
}
