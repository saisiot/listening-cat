#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const MRRecorderAudioBridgeErrorDomain;

/// Invoked by AVFAudio on its audio service queue, never tied to the caller's actor.
typedef void (^MRRecorderAudioTapBlock)(AVAudioPCMBuffer *buffer, AVAudioTime *when) NS_SWIFT_SENDABLE;

/// NSError-convention methods provide stable throwing imports in Swift.
/// Objective-C exceptions are converted before control returns to Swift.
@interface MRRecorderAudioBridge : NSObject
/// Accepts an input node or a synthetic software mixer without starting the engine.
+ (BOOL)installInputTapOnNode:(AVAudioNode *)node
                  bufferSize:(AVAudioFrameCount)bufferSize
                      format:(AVAudioFormat *)format
                       block:(MRRecorderAudioTapBlock)block
                       error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(installInputTap(on:bufferSize:format:block:));
+ (BOOL)startEngine:(AVAudioEngine *)engine
              error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(startEngine(_:));
/// Attempts tap removal even when stopping the engine throws an exception.
+ (BOOL)stopEngine:(AVAudioEngine *)engine
              node:(AVAudioNode *)node
      tapInstalled:(BOOL)tapInstalled
             error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(stopEngine(_:node:tapInstalled:));
@end

NS_ASSUME_NONNULL_END
