#pragma once
#include <stdint.h>
#include <stdio.h>

/// zContainer records the iOS 27.1 SDK, or iPhone Duo would letterbox it and
/// every app it runs. A guest app that doesn't spoof its SDK version would then
/// be taken for a 27.1 app too, and iOS 27 stops apps of its SDK that don't
/// adopt UIScene. This gives the SDK version to report for such an app: 26.2,
/// which zContainer recorded before, for one built with less than 27.1, and 0,
/// meaning nothing needs changing, for one built with 27.1 or later.
/// `builtWith` is the app's DTPlatformVersion, or NULL when it has none.
static inline uint32_t LCGuestSDKToReport(const char *builtWith) {
    unsigned major = 0, minor = 0;
    if (builtWith) {
        sscanf(builtWith, "%u.%u", &major, &minor);
    }
    return (major > 27 || (major == 27 && minor >= 1)) ? 0 : 0x1a0200;
}
