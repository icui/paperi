// FRAGILE: everything in this file uses private, undocumented Apple
// interfaces that a macOS update may change or remove. Apple documents none
// of the functions, arguments or returned dictionary keys.
//
// SkyLight (SLS*): read-only Space queries. These go back to the older CGS*
// functions and are used by many window managers, but Apple has already
// restricted the calls that change state (SLSMoveWindowsToManagedSpace fails
// on macOS 26.7.2). SkyLightHealth.swift checks them at runtime and pauses
// Paperi with a visible reason instead of silently managing nothing.
// Verified on macOS 26.7.2 (arm64), 2026-11-10.
#include "PaperiBridge.h"
#include <dlfcn.h>
#include <pthread.h>
#include <string.h>
static pthread_once_t once = PTHREAD_ONCE_INIT;
static void *sky;
// Resolved once: these run per window on every refresh and in swipe paths.
static int (*sls_connection)(void);
static CFArrayRef (*sls_display_spaces)(int);
static CFArrayRef (*sls_window_spaces)(int, int, CFArrayRef);
static int (*sls_space_type)(int, uint64_t);
static uint64_t (*sls_active_space)(int);
static AXError (*ax_get_window)(AXUIElementRef, uint32_t *);
static void load(void) {
    sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL);
    if (sky) {
        sls_connection = dlsym(sky, "SLSMainConnectionID");
        sls_display_spaces = dlsym(sky, "SLSCopyManagedDisplaySpaces");
        sls_window_spaces = dlsym(sky, "SLSCopySpacesForWindows");
        sls_space_type = dlsym(sky, "SLSSpaceGetType");
        sls_active_space = dlsym(sky, "SLSGetActiveSpace");
    }
    ax_get_window = dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
}
static int connection(void) {
    pthread_once(&once, load);
    return sls_connection ? sls_connection() : 0;
}
uint32_t paperi_window_id(AXUIElementRef element) {
    pthread_once(&once, load);
    uint32_t wid = 0;
    return ax_get_window && ax_get_window(element, &wid) == kAXErrorSuccess ? wid : 0;
}
CFArrayRef paperi_copy_display_spaces(void) {
    int cid = connection();
    return cid && sls_display_spaces ? sls_display_spaces(cid) : NULL;
}
CFArrayRef paperi_copy_window_spaces(uint32_t window) {
    int cid = connection();
    if (!cid || !sls_window_spaces || !window) return NULL;
    int64_t value = window;
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt64Type, &value);
    const void *values[] = { number };
    CFArrayRef windows = CFArrayCreate(NULL, values, 1, &kCFTypeArrayCallBacks);
    CFArrayRef result = sls_window_spaces(cid, 7, windows);
    CFRelease(windows); CFRelease(number);
    return result;
}
int paperi_space_type(uint64_t space) {
    int cid = connection();
    return cid && sls_space_type && space ? sls_space_type(cid, space) : -1;
}
uint64_t paperi_active_space(void) {
    int cid = connection();
    return cid && sls_active_space ? sls_active_space(cid) : 0;
}
int paperi_skylight_connection(void) { return connection(); }
bool paperi_set_cursor_in_background(bool enabled) {
    int cid = connection();
    static int (*set_property)(int, int, CFStringRef, CFTypeRef);
    if (!set_property && sky) set_property = dlsym(sky, "SLSSetConnectionProperty");
    if (!cid || !set_property) return false;
    return set_property(cid, cid, CFSTR("SetsCursorInBackground"), enabled ? kCFBooleanTrue : kCFBooleanFalse) == 0;
}
// Brings `window` of `pid` to the front as if the user clicked it, switching
// to its Space when it is on another one. SkyLight's front-process call plus
// a synthetic make-key-window event record (the approach window switchers
// such as AltTab use); AXRaise and activation alone do not switch Spaces
// when the app also has windows on the current one. Returns false when the
// private functions are unavailable or the process cannot be found.
bool paperi_focus_window(pid_t pid, uint32_t window) {
    pthread_once(&once, load);
    static int (*set_front)(ProcessSerialNumber *, uint32_t, uint32_t);
    static int (*post_record)(ProcessSerialNumber *, uint8_t *);
    if (!set_front && sky) set_front = dlsym(sky, "_SLPSSetFrontProcessWithOptions");
    if (!post_record && sky) post_record = dlsym(sky, "SLPSPostEventRecordTo");
    if (!set_front || !post_record || !window) return false;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    ProcessSerialNumber psn = {0, 0};
    if (GetProcessForPID(pid, &psn) != noErr) return false;
#pragma clang diagnostic pop
    // 0x200: kCPSUserGenerated.
    if (set_front(&psn, window, 0x200) != 0) return false;
    uint8_t bytes[0xf8] = {0};
    bytes[0x04] = 0xf8;
    bytes[0x3a] = 0x10;
    memcpy(bytes + 0x3c, &window, sizeof window);
    memset(bytes + 0x20, 0xff, 0x10);
    bytes[0x08] = 0x01;
    post_record(&psn, bytes);
    bytes[0x08] = 0x02;
    post_record(&psn, bytes);
    return true;
}
CFArrayRef paperi_copy_missing_private_functions(void) {
    pthread_once(&once, load);
    static const char *sky_names[] = {
        "SLSMainConnectionID", "SLSCopyManagedDisplaySpaces", "SLSCopySpacesForWindows",
        "SLSSpaceGetType", "SLSGetActiveSpace"
    };
    CFMutableArrayRef missing = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    for (size_t i = 0; i < sizeof sky_names / sizeof *sky_names; i++) {
        if (!sky || !dlsym(sky, sky_names[i])) {
            CFStringRef name = CFStringCreateWithCString(NULL, sky_names[i], kCFStringEncodingUTF8);
            CFArrayAppendValue(missing, name);
            CFRelease(name);
        }
    }
    if (!ax_get_window) CFArrayAppendValue(missing, CFSTR("_AXUIElementGetWindow"));
    return missing;
}

// MARK: MultitouchSupport
//
// FRAGILE: MultitouchSupport is private and undocumented. The record layout
// below comes from community reverse engineering (a header circulating since
// about 2010, used by MiddleClick and similar tools), not from Apple, and was
// verified to count fingers correctly on macOS 26.7.2 (arm64) on 2026-11-10;
// any macOS update may change it. Missing symbols make
// paperi_mt_start return 0 (no blocking). A changed layout gives wrong counts:
// app gestures leak during swipes, or two-finger scrolling is withheld.
// Re-verify after OS updates (README: "Trackpad swipe and blocking app gestures").

#include <stdatomic.h>

typedef void *MTDeviceRef;
typedef int (*MTContactCallback)(MTDeviceRef, void *, int, double, int);

// Per-contact record layout (stride 96); `state` is at offset 20.
// States 3 (make touch) and 4 (touching) are fingers on the surface.
enum { MT_STRIDE = 96, MT_STATE_OFFSET = 20, MT_MAX_DEVICES = 8 };

static pthread_mutex_t mt_mutex = PTHREAD_MUTEX_INITIALIZER;
static void *mt_lib;
static CFArrayRef mt_list;
static MTDeviceRef mt_devices[MT_MAX_DEVICES];
static _Atomic int mt_down[MT_MAX_DEVICES];
static _Atomic int mt_device_count;
// Per device: when it last went from no fingers to some (`mt_since`), and
// when its finger count last rose (`mt_rise`), in callback seconds.
static _Atomic double mt_since[MT_MAX_DEVICES];
static _Atomic double mt_rise[MT_MAX_DEVICES];
static _Atomic uint64_t mt_sequence;

static int mt_contacts(MTDeviceRef device, void *contacts, int count, double timestamp, int frame) {
    (void)frame;
    int down = 0;
    for (int i = 0; i < count; i++) {
        int state = *(int *)((char *)contacts + (size_t)i * MT_STRIDE + MT_STATE_OFFSET);
        if (state == 3 || state == 4) down++;
    }
    int n = atomic_load(&mt_device_count);
    for (int i = 0; i < n; i++) {
        if (mt_devices[i] != device) continue;
        int previous = atomic_load(&mt_down[i]);
        if (down > 0 && previous == 0) {
            atomic_store(&mt_since[i], timestamp);
            atomic_fetch_add(&mt_sequence, 1);
        }
        if (down > previous) atomic_store(&mt_rise[i], timestamp);
        atomic_store(&mt_down[i], down);
        break;
    }
    return 0;
}

int paperi_mt_start(void) {
    pthread_mutex_lock(&mt_mutex);
    int n = atomic_load(&mt_device_count);
    if (n > 0) { pthread_mutex_unlock(&mt_mutex); return n; }
    if (!mt_lib) mt_lib = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY | RTLD_LOCAL);
    CFMutableArrayRef (*create_list)(void) = mt_lib ? dlsym(mt_lib, "MTDeviceCreateList") : NULL;
    void (*reg)(MTDeviceRef, MTContactCallback) = mt_lib ? dlsym(mt_lib, "MTRegisterContactFrameCallback") : NULL;
    int (*start)(MTDeviceRef, int) = mt_lib ? dlsym(mt_lib, "MTDeviceStart") : NULL;
    if (!create_list || !reg || !start) { pthread_mutex_unlock(&mt_mutex); return 0; }
    CFArrayRef list = create_list();
    if (!list) { pthread_mutex_unlock(&mt_mutex); return 0; }
    CFIndex total = CFArrayGetCount(list);
    n = 0;
    for (CFIndex i = 0; i < total && n < MT_MAX_DEVICES; i++) {
        mt_devices[n] = (MTDeviceRef)CFArrayGetValueAtIndex(list, i);
        atomic_store(&mt_down[n], 0);
        n++;
    }
    atomic_store(&mt_device_count, n);
    for (int i = 0; i < n; i++) {
        reg(mt_devices[i], mt_contacts);
        start(mt_devices[i], 0);
    }
    mt_list = list;
    pthread_mutex_unlock(&mt_mutex);
    return n;
}

void paperi_mt_stop(void) {
    pthread_mutex_lock(&mt_mutex);
    int n = atomic_load(&mt_device_count);
    void (*unreg)(MTDeviceRef, MTContactCallback) = mt_lib ? dlsym(mt_lib, "MTUnregisterContactFrameCallback") : NULL;
    void (*stop)(MTDeviceRef) = mt_lib ? dlsym(mt_lib, "MTDeviceStop") : NULL;
    for (int i = 0; i < n; i++) {
        if (unreg) unreg(mt_devices[i], mt_contacts);
        if (stop) stop(mt_devices[i]);
    }
    atomic_store(&mt_device_count, 0);
    for (int i = 0; i < MT_MAX_DEVICES; i++) { mt_devices[i] = NULL; atomic_store(&mt_down[i], 0); }
    if (mt_list) { CFRelease(mt_list); mt_list = NULL; }
    pthread_mutex_unlock(&mt_mutex);
}

double paperi_mt_landing_spread(void) {
    int n = atomic_load(&mt_device_count);
    double spread = 0;
    for (int i = 0; i < n; i++) {
        if (atomic_load(&mt_down[i]) == 0) continue;
        double d = atomic_load(&mt_rise[i]) - atomic_load(&mt_since[i]);
        if (d > spread) spread = d;
    }
    return spread;
}

int paperi_mt_fingers_down(void) {
    int n = atomic_load(&mt_device_count), sum = 0;
    for (int i = 0; i < n; i++) sum += atomic_load(&mt_down[i]);
    return sum;
}

uint64_t paperi_mt_sequence(void) {
    return atomic_load(&mt_sequence);
}
