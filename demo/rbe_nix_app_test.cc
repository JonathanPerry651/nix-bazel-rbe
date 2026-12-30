#include "nixgreeting.h"
#include <zlib.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>

int main() {
    const char *stamp = nixgreeting_stamp();
    std::printf("stamp=%s\n", stamp);
    if (std::strstr(stamp, "bazel->nix->bb-rbe") == nullptr) {
        std::fprintf(stderr, "FAIL: unexpected Bazel->Nix stamp: %s\n", stamp);
        return 1;
    }

    std::printf("zlibVersion=%s\n", zlibVersion());
    int rc = nixgreeting_zlib_roundtrip("hello native nix <-> bazel on buildbarn rbe!");
    if (rc != 0) {
        std::fprintf(stderr, "FAIL: nixgreeting_zlib_roundtrip returned %d\n", rc);
        return 2;
    }

    // Verify dynamic linker and all shared libraries loaded from /nix/store/...
    std::ifstream maps("/proc/self/maps");
    std::string line;
    bool saw_ld = false;
    bool saw_libc = false;
    bool saw_libz = false;
    bool saw_libnixgreeting = false;
    bool saw_host_lib = false;

    while (std::getline(maps, line)) {
        if (line.find(".so") == std::string::npos) {
            continue;
        }
        auto pos = line.find('/');
        if (pos == std::string::npos) {
            continue;
        }
        std::string path = line.substr(pos);
        if (path.find("/nix/store/") != std::string::npos) {
            if (path.find("ld-linux") != std::string::npos) saw_ld = true;
            if (path.find("libc.so.6") != std::string::npos) saw_libc = true;
            if (path.find("libz.so.1") != std::string::npos) saw_libz = true;
            if (path.find("libnixgreeting.so") != std::string::npos) saw_libnixgreeting = true;
        } else if (path.rfind("/lib/", 0) == 0 || path.rfind("/usr/lib/", 0) == 0 || path.rfind("/lib64/", 0) == 0) {
            std::fprintf(stderr, "HOST LIB LEAK: %s\n", path.c_str());
            saw_host_lib = true;
        }
    }

    std::printf("maps: ld=%d libc=%d libz=%d libnixgreeting=%d host_leak=%d\n",
                saw_ld, saw_libc, saw_libz, saw_libnixgreeting, saw_host_lib);

    if (!saw_ld || !saw_libc || !saw_libz || !saw_libnixgreeting || saw_host_lib) {
        std::fprintf(stderr, "FAIL: /proc/self/maps check failed\n");
        return 3;
    }
    std::printf("PASS: entire runtime closure resolved from /nix/store on Buildbarn RBE!\n");
    return 0;
}
