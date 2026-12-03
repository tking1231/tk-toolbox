#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <ctype.h>
#include <dispatch/dispatch.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

typedef struct {
    AudioObjectID device_id;
    char name[512];
    char data_source[512];
    UInt32 transport_type;
    bool has_transport_type;
    bool jack_connected;
    bool has_jack_state;
} OutputState;

static const AudioObjectID system_object = kAudioObjectSystemObject;
static dispatch_queue_t monitor_queue;
static OutputState previous_state;
static bool has_previous_state = false;
static AudioObjectID observed_device = kAudioObjectUnknown;
static AudioObjectPropertyAddress observed_addresses[3];
static size_t observed_address_count = 0;
static uint64_t refresh_generation = 0;

static AudioObjectPropertyAddress make_address(
    AudioObjectPropertySelector selector,
    AudioObjectPropertyScope scope
) {
    return (AudioObjectPropertyAddress) {
        .mSelector = selector,
        .mScope = scope,
        .mElement = kAudioObjectPropertyElementMain
    };
}

static bool read_u32(
    AudioObjectID object_id,
    AudioObjectPropertySelector selector,
    AudioObjectPropertyScope scope,
    UInt32 *result
) {
    AudioObjectPropertyAddress address = make_address(selector, scope);
    if (!AudioObjectHasProperty(object_id, &address)) return false;

    UInt32 size = sizeof(*result);
    return AudioObjectGetPropertyData(
        object_id, &address, 0, NULL, &size, result
    ) == noErr;
}

static bool cfstring_to_utf8(CFStringRef value, char *result, size_t capacity) {
    if (value == NULL || capacity == 0) return false;
    return CFStringGetCString(value, result, (CFIndex)capacity, kCFStringEncodingUTF8);
}

static bool read_string(
    AudioObjectID object_id,
    AudioObjectPropertySelector selector,
    AudioObjectPropertyScope scope,
    char *result,
    size_t capacity
) {
    AudioObjectPropertyAddress address = make_address(selector, scope);
    if (!AudioObjectHasProperty(object_id, &address)) return false;

    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    OSStatus status = AudioObjectGetPropertyData(
        object_id, &address, 0, NULL, &size, &value
    );
    if (status != noErr || value == NULL) return false;

    bool converted = cfstring_to_utf8(value, result, capacity);
    CFRelease(value);
    return converted;
}

static bool read_data_source_name(
    AudioObjectID device_id,
    char *result,
    size_t capacity
) {
    UInt32 source_id = 0;
    if (!read_u32(
        device_id,
        kAudioDevicePropertyDataSource,
        kAudioDevicePropertyScopeOutput,
        &source_id
    )) return false;

    AudioObjectPropertyAddress address = make_address(
        kAudioDevicePropertyDataSourceNameForIDCFString,
        kAudioDevicePropertyScopeOutput
    );
    if (!AudioObjectHasProperty(device_id, &address)) return false;

    CFStringRef source_name = NULL;
    AudioValueTranslation translation = {
        .mInputData = &source_id,
        .mInputDataSize = sizeof(source_id),
        .mOutputData = &source_name,
        .mOutputDataSize = sizeof(source_name)
    };
    UInt32 size = sizeof(translation);
    OSStatus status = AudioObjectGetPropertyData(
        device_id, &address, 0, NULL, &size, &translation
    );
    if (status != noErr || source_name == NULL) return false;

    bool converted = cfstring_to_utf8(source_name, result, capacity);
    CFRelease(source_name);
    return converted;
}

static bool current_output_state(OutputState *state) {
    memset(state, 0, sizeof(*state));
    UInt32 device_id = kAudioObjectUnknown;
    if (!read_u32(
        system_object,
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        &device_id
    ) || device_id == kAudioObjectUnknown) return false;

    state->device_id = device_id;
    if (!read_string(
        device_id,
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        state->name,
        sizeof(state->name)
    )) snprintf(state->name, sizeof(state->name), "Unknown output");

    read_data_source_name(
        device_id, state->data_source, sizeof(state->data_source)
    );
    state->has_transport_type = read_u32(
        device_id,
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        &state->transport_type
    );

    UInt32 connected = 0;
    state->has_jack_state = read_u32(
        device_id,
        kAudioDevicePropertyJackIsConnected,
        kAudioDevicePropertyScopeOutput,
        &connected
    );
    state->jack_connected = connected != 0;
    return true;
}

static void lowercase_ascii(char *text) {
    for (; *text != '\0'; text++) {
        unsigned char c = (unsigned char)*text;
        if (c < 128) *text = (char)tolower(c);
    }
}

static bool looks_like_headphones(const OutputState *state) {
    if (state->has_jack_state && state->jack_connected) return true;

    char searchable[1024];
    snprintf(
        searchable,
        sizeof(searchable),
        "%s %s",
        state->name,
        state->data_source
    );
    lowercase_ascii(searchable);

    const char *keywords[] = {
        "headphone", "headset", "earphone", "earbud", "airpods", "airpod",
        "beats", "buds", "pods", "耳机", "耳麥", "耳麦", "耳塞"
    };
    for (size_t i = 0; i < sizeof(keywords) / sizeof(keywords[0]); i++) {
        if (strstr(searchable, keywords[i]) != NULL) return true;
    }

    return state->has_transport_type &&
           state->transport_type == kAudioDeviceTransportTypeBluetooth;
}

static bool should_mute(const OutputState *previous, const OutputState *current) {
    if (previous->has_jack_state && previous->jack_connected &&
        current->has_jack_state && !current->jack_connected) return true;
    return looks_like_headphones(previous) && !looks_like_headphones(current);
}

static bool mute_output(AudioObjectID device_id) {
    AudioObjectPropertyAddress address = make_address(
        kAudioDevicePropertyMute,
        kAudioDevicePropertyScopeOutput
    );
    if (AudioObjectHasProperty(device_id, &address)) {
        Boolean settable = false;
        if (AudioObjectIsPropertySettable(device_id, &address, &settable) == noErr && settable) {
            UInt32 muted = 1;
            if (AudioObjectSetPropertyData(
                device_id, &address, 0, NULL, sizeof(muted), &muted
            ) == noErr) return true;
        }
    }

    // Some HDMI and USB drivers do not expose Core Audio's mute property.
    // Use macOS's own system-volume command as a fallback.
    const char *path = "/usr/bin/osascript";
    char *const arguments[] = {
        "osascript", "-e", "set volume with output muted", NULL
    };
    pid_t pid = 0;
    if (posix_spawn(&pid, path, NULL, NULL, arguments, environ) != 0) return false;

    int status = 0;
    if (waitpid(pid, &status, 0) < 0) return false;
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static void refresh(void);

static OSStatus property_changed(
    AudioObjectID object_id,
    UInt32 number_addresses,
    const AudioObjectPropertyAddress addresses[],
    void *client_data
) {
    (void)object_id;
    (void)number_addresses;
    (void)addresses;
    (void)client_data;

    dispatch_async(monitor_queue, ^{
        uint64_t generation = ++refresh_generation;
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
            monitor_queue,
            ^{
                if (generation == refresh_generation) refresh();
            }
        );
    });
    return noErr;
}

static void observe_device(AudioObjectID device_id) {
    if (observed_device != kAudioObjectUnknown) {
        for (size_t i = 0; i < observed_address_count; i++) {
            AudioObjectRemovePropertyListener(
                observed_device,
                &observed_addresses[i],
                property_changed,
                NULL
            );
        }
    }

    observed_device = device_id;
    observed_address_count = 0;
    AudioObjectPropertyAddress candidates[] = {
        make_address(kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput),
        make_address(kAudioDevicePropertyJackIsConnected, kAudioDevicePropertyScopeOutput),
        make_address(kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal)
    };
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        if (AudioObjectHasProperty(device_id, &candidates[i])) {
            observed_addresses[observed_address_count++] = candidates[i];
        }
    }
    for (size_t i = 0; i < observed_address_count; i++) {
        AudioObjectAddPropertyListener(
            device_id,
            &observed_addresses[i],
            property_changed,
            NULL
        );
    }
}

static void refresh(void) {
    OutputState current;
    if (!current_output_state(&current)) {
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
            monitor_queue,
            ^{ refresh(); }
        );
        return;
    }

    if (observed_device != current.device_id) observe_device(current.device_id);

    if (has_previous_state && should_mute(&previous_state, &current)) {
        if (mute_output(current.device_id)) {
            fprintf(stderr, "Headphones removed; muted output: %s\n", current.name);
        } else {
            fprintf(stderr, "Headphones removed, but output could not be muted: %s\n", current.name);
        }
        fflush(stderr);
    }
    previous_state = current;
    has_previous_state = true;
}

static void run_self_test(void) {
    OutputState speakers = {
        .device_id = 1,
        .name = "MacBook Pro Speakers",
        .data_source = "Internal Speakers",
        .transport_type = kAudioDeviceTransportTypeBuiltIn,
        .has_transport_type = true,
        .jack_connected = false,
        .has_jack_state = true
    };
    OutputState wired = {
        .device_id = 1,
        .name = "Built-in Output",
        .data_source = "Headphones",
        .transport_type = kAudioDeviceTransportTypeBuiltIn,
        .has_transport_type = true,
        .jack_connected = true,
        .has_jack_state = true
    };
    OutputState airpods = {
        .device_id = 2,
        .name = "Kai's AirPods Pro",
        .transport_type = kAudioDeviceTransportTypeBluetooth,
        .has_transport_type = true,
        .has_jack_state = false
    };

    if (!should_mute(&wired, &speakers) ||
        !should_mute(&airpods, &speakers) ||
        should_mute(&speakers, &speakers) ||
        should_mute(&speakers, &wired)) {
        fputs("Self-test failed\n", stderr);
        exit(1);
    }
    puts("Self-test passed");
}

int main(int argc, char *argv[]) {
    if (argc > 1 && strcmp(argv[1], "--self-test") == 0) {
        run_self_test();
        return 0;
    }

    monitor_queue = dispatch_queue_create(
        "com.local.MuteOnUnplug.monitor",
        DISPATCH_QUEUE_SERIAL
    );
    AudioObjectPropertyAddress default_output = make_address(
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal
    );
    OSStatus status = AudioObjectAddPropertyListener(
        system_object,
        &default_output,
        property_changed,
        NULL
    );
    if (status != noErr) {
        fprintf(
            stderr,
            "MuteOnUnplug: cannot observe the default audio output (error %d).\n",
            (int)status
        );
        return 1;
    }

    dispatch_sync(monitor_queue, ^{ refresh(); });
    fprintf(stderr, "MuteOnUnplug is running.\n");
    fflush(stderr);
    dispatch_main();
}
