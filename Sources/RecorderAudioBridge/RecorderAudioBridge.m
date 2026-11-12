#import "RecorderAudioBridge.h"

NSErrorDomain const MRRecorderAudioBridgeErrorDomain = @"local.my-recorder.audio-bridge";

static NSError *MRFixedError(NSInteger code, NSString *message) {
    // Never expose exception reasons, device details, or underlying framework errors.
    return [NSError errorWithDomain:MRRecorderAudioBridgeErrorDomain
                              code:code
                          userInfo:@{NSLocalizedDescriptionKey: message}];
}

static BOOL MRInstallInputTap(AVAudioNode *node, AVAudioFrameCount bufferSize,
                      AVAudioFormat *format, AVAudioNodeTapBlock block,
                      NSError **error) {
    if (error) { *error = nil; }
    @try {
        [node installTapOnBus:0 bufferSize:bufferSize format:format block:block];
        return YES;
    } @catch (NSException *exception) {
        if (error) { *error = MRFixedError(1, @"audio_tap_install_exception"); }
        return NO;
    }
}

static BOOL MRStartEngine(AVAudioEngine *engine, NSError **error) {
    if (error) { *error = nil; }
    @try {
        [engine prepare];
    } @catch (NSException *exception) {
        if (error) { *error = MRFixedError(2, @"audio_engine_prepare_exception"); }
        return NO;
    }
    @try {
        NSError *underlying = nil;
        if ([engine startAndReturnError:&underlying]) { return YES; }
        if (error) { *error = MRFixedError(4, @"audio_engine_start_failed"); }
        return NO;
    } @catch (NSException *exception) {
        if (error) { *error = MRFixedError(3, @"audio_engine_start_exception"); }
        return NO;
    }
}

static BOOL MRStopEngine(AVAudioEngine *engine, AVAudioNode *node, BOOL tapInstalled,
                  NSError **error) {
    if (error) { *error = nil; }
    NSError *failure = nil;
    @try {
        [engine stop];
    } @catch (NSException *exception) {
        failure = MRFixedError(5, @"audio_engine_stop_exception");
    }
    if (tapInstalled) {
        @try {
            [node removeTapOnBus:0];
        } @catch (NSException *exception) {
            if (!failure) { failure = MRFixedError(6, @"audio_tap_remove_exception"); }
        }
    }
    if (error) { *error = failure; }
    return failure == nil;
}

@implementation MRRecorderAudioBridge
+ (BOOL)installInputTapOnNode:(AVAudioNode *)node
                  bufferSize:(AVAudioFrameCount)bufferSize
                      format:(AVAudioFormat *)format
                       block:(MRRecorderAudioTapBlock)block
                       error:(NSError **)error {
    return MRInstallInputTap(node, bufferSize, format, block, error);
}
+ (BOOL)startEngine:(AVAudioEngine *)engine error:(NSError **)error {
    return MRStartEngine(engine, error);
}
+ (BOOL)stopEngine:(AVAudioEngine *)engine node:(AVAudioNode *)node
      tapInstalled:(BOOL)tapInstalled error:(NSError **)error {
    return MRStopEngine(engine, node, tapInstalled, error);
}
@end
