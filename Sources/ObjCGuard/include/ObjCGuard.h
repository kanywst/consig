#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs the block and returns the reason of an Objective-C exception it threw,
/// or nil. AVAudioEngine reports some failures (a tap on a format that changed
/// under it, starting a graph with no input) by throwing NSException, which
/// Swift cannot catch and which would otherwise abort the process.
NSString *_Nullable ConsigCatchException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
