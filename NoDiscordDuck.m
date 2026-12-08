#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#include <string.h>
#include "fishhook.h"

// Set to 1 if you use AirPods/Bluetooth headphones and want full stereo A2DP
// output (stops Bluetooth HFP muffled/low volume by using the iPhone's built-in mic).
#define FORCE_BLUETOOTH_A2DP 0

// ============================================================================
// Layer 1: AVAudioSession Swizzling (Prevents VoiceChat mode & DuckOthers)
// ============================================================================

static AVAudioSessionCategoryOptions sanitizeOptions(AVAudioSessionCategoryOptions options) {
    options &= ~AVAudioSessionCategoryOptionDuckOthers;
    options &= ~AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers;
    options |= AVAudioSessionCategoryOptionMixWithOthers;
    options |= AVAudioSessionCategoryOptionDefaultToSpeaker;

#if FORCE_BLUETOOTH_A2DP
    options &= ~AVAudioSessionCategoryOptionAllowBluetooth;
    options |= AVAudioSessionCategoryOptionAllowBluetoothA2DP;
#endif
    return options;
}

static AVAudioSessionMode sanitizeMode(AVAudioSessionMode mode) {
    if ([mode isEqualToString:AVAudioSessionModeVoiceChat] ||
        [mode isEqualToString:AVAudioSessionModeVideoChat]) {
        return AVAudioSessionModeDefault;
    }
    return mode;
}

@implementation AVAudioSession (NoDiscordDuck)

- (BOOL)ndd_setCategory:(AVAudioSessionCategory)category
                  error:(NSError **)outError {
    return [self ndd_setCategory:category
                     withOptions:sanitizeOptions(0)
                           error:outError];
}

- (BOOL)ndd_setCategory:(AVAudioSessionCategory)category
            withOptions:(AVAudioSessionCategoryOptions)options
                  error:(NSError **)outError {
    return [self ndd_setCategory:category
                     withOptions:sanitizeOptions(options)
                           error:outError];
}

- (BOOL)ndd_setCategory:(AVAudioSessionCategory)category
                   mode:(AVAudioSessionMode)mode
                options:(AVAudioSessionCategoryOptions)options
                  error:(NSError **)outError {
    return [self ndd_setCategory:category
                            mode:sanitizeMode(mode)
                         options:sanitizeOptions(options)
                           error:outError];
}

- (BOOL)ndd_setCategory:(AVAudioSessionCategory)category
                   mode:(AVAudioSessionMode)mode
     routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy
                options:(AVAudioSessionCategoryOptions)options
                  error:(NSError **)outError {
    return [self ndd_setCategory:category
                            mode:sanitizeMode(mode)
              routeSharingPolicy:policy
                         options:sanitizeOptions(options)
                           error:outError];
}

- (BOOL)ndd_setMode:(AVAudioSessionMode)mode
              error:(NSError **)outError {
    return [self ndd_setMode:sanitizeMode(mode) error:outError];
}

@end

static void swizzleMethod(Class cls, SEL originalSel, SEL swizzledSel) {
    Method orig = class_getInstanceMethod(cls, originalSel);
    Method swiz = class_getInstanceMethod(cls, swizzledSel);
    if (orig && swiz) {
        method_exchangeImplementations(orig, swiz);
    }
}

// ============================================================================
// Layer 2: AudioToolbox Hook (Swaps VoiceProcessingIO -> RemoteIO)
// ============================================================================

static AudioComponent (*orig_AudioComponentFindNext)(AudioComponent, const AudioComponentDescription *);
static OSStatus (*orig_AudioUnitSetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
static OSStatus (*orig_AudioUnitGetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);

static AudioComponent hooked_AudioComponentFindNext(AudioComponent inComponent,
                                                    const AudioComponentDescription *inDesc) {
    if (inDesc != NULL &&
        inDesc->componentType == kAudioUnitType_Output &&
        inDesc->componentSubType == kAudioUnitSubType_VoiceProcessingIO) {
        AudioComponentDescription remoteDesc = *inDesc;
        remoteDesc.componentSubType = kAudioUnitSubType_RemoteIO;
        return orig_AudioComponentFindNext(inComponent, &remoteDesc);
    }
    return orig_AudioComponentFindNext(inComponent, inDesc);
}

// RemoteIO does not implement kAUVoiceIOProperty_* (IDs 2100-2120).
// Return noErr so WebRTC finishes initializing the audio unit cleanly.
static OSStatus hooked_AudioUnitSetProperty(AudioUnit inUnit,
                                            AudioUnitPropertyID inID,
                                            AudioUnitScope inScope,
                                            AudioUnitElement inElement,
                                            const void *inData,
                                            UInt32 inDataSize) {
    if (inID >= 2100 && inID <= 2120) {
        return noErr;
    }
    return orig_AudioUnitSetProperty(inUnit, inID, inScope, inElement, inData, inDataSize);
}

static OSStatus hooked_AudioUnitGetProperty(AudioUnit inUnit,
                                            AudioUnitPropertyID inID,
                                            AudioUnitScope inScope,
                                            AudioUnitElement inElement,
                                            void *outData,
                                            UInt32 *ioDataSize) {
    if (inID >= 2100 && inID <= 2120) {
        if (outData && ioDataSize && *ioDataSize > 0) {
            memset(outData, 0, *ioDataSize);
        }
        return noErr;
    }
    return orig_AudioUnitGetProperty(inUnit, inID, inScope, inElement, outData, ioDataSize);
}

// ============================================================================
// Entry Point (Runs automatically when TrollFools injects the dylib)
// ============================================================================

__attribute__((constructor))
static void NoDiscordDuckInit(void) {
    Class sessionCls = [AVAudioSession class];
    swizzleMethod(sessionCls, @selector(setCategory:error:), @selector(ndd_setCategory:error:));
    swizzleMethod(sessionCls, @selector(setCategory:withOptions:error:), @selector(ndd_setCategory:withOptions:error:));
    swizzleMethod(sessionCls, @selector(setCategory:mode:options:error:), @selector(ndd_setCategory:mode:options:error:));
    swizzleMethod(sessionCls, @selector(setCategory:mode:routeSharingPolicy:options:error:), @selector(ndd_setCategory:mode:routeSharingPolicy:options:error:));
    swizzleMethod(sessionCls, @selector(setMode:error:), @selector(ndd_setMode:error:));

    struct rebinding rebindings[] = {
        {"AudioComponentFindNext", (void *)hooked_AudioComponentFindNext, (void **)&orig_AudioComponentFindNext},
        {"AudioUnitSetProperty",   (void *)hooked_AudioUnitSetProperty,   (void **)&orig_AudioUnitSetProperty},
        {"AudioUnitGetProperty",   (void *)hooked_AudioUnitGetProperty,   (void **)&orig_AudioUnitGetProperty},
    };
    rebind_symbols(rebindings, 3);
}
