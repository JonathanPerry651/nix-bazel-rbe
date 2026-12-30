package demo;

import java.io.IOException;
import java.io.Writer;
import java.util.Set;
import javax.annotation.processing.AbstractProcessor;
import javax.annotation.processing.RoundEnvironment;
import javax.annotation.processing.SupportedAnnotationTypes;
import javax.lang.model.SourceVersion;
import javax.lang.model.element.Element;
import javax.lang.model.element.TypeElement;
import javax.tools.Diagnostic;
import javax.tools.JavaFileObject;

@SupportedAnnotationTypes("demo.BuildStamp")
public final class BuildStampProcessor extends AbstractProcessor {
    private boolean generated;

    @Override
    public SourceVersion getSupportedSourceVersion() {
        return SourceVersion.latest();
    }

    @Override
    public boolean process(Set<? extends TypeElement> annotations, RoundEnvironment roundEnv) {
        if (generated) {
            return false;
        }
        for (Element elem : roundEnv.getElementsAnnotatedWith(BuildStamp.class)) {
            BuildStamp ann = elem.getAnnotation(BuildStamp.class);
            if (ann == null) {
                continue;
            }
            try {
                JavaFileObject src = processingEnv.getFiler()
                        .createSourceFile("demo.GeneratedStampMetadata", elem);
                try (Writer w = src.openWriter()) {
                    w.write("package demo;\n\n");
                    w.write("public final class GeneratedStampMetadata {\n");
                    w.write("    public static final String STAMP_VALUE = \"" + escape(ann.value()) + "\";\n");
                    w.write("    public static final int PROCESSOR_JDK_FEATURE = " + Runtime.version().feature() + ";\n");
                    w.write("    public static final String PROCESSOR_JDK_VERSION = \"" + escape(Runtime.version().toString()) + "\";\n");
                    w.write("    public static final String PROCESSOR_SOURCE_VERSION = \"" + SourceVersion.latest().name() + "\";\n");
                    w.write("    private GeneratedStampMetadata() {}\n");
                    w.write("}\n");
                }
                generated = true;
                return true;
            } catch (IOException e) {
                processingEnv.getMessager().printMessage(
                        Diagnostic.Kind.ERROR,
                        "Failed to generate demo.GeneratedStampMetadata: " + e.getMessage(),
                        elem);
            }
        }
        return false;
    }

    private static String escape(String s) {
        return s.replace("\\", "\\\\").replace("\"", "\\\"");
    }
}
