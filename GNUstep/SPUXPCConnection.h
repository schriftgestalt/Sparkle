//
//  SPUXPCConnection.h
//  Sparkle
//
//  NSXPCConnection, NSXPCListener and NSXPCInterface for GNUstep, whose own
//  are stubs. Sparkle's processes (the application and Autoupdate) talk over
//  a Mach service name on macOS; here the name is registered with GNUstep's
//  message port name server (a local socket of the user), and messages travel
//  as Distributed Objects.
//
//  Only what Sparkle uses is here: a connection to a named service, a listener
//  for one, exported objects and remote object proxies for one protocol each.
//  Messages are one-way. Their arguments may be objects that conform to
//  NSSecureCoding (or nil), numbers and BOOLs, and reply blocks that take no
//  argument, an object or a BOOL. A reply is called on the main queue.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class SPUXPCConnection, SPUXPCListener;

@interface SPUXPCInterface : NSObject

+ (SPUXPCInterface *)interfaceWithProtocol:(Protocol *)protocol;

@property (nonatomic, readonly) Protocol *protocol;

// Arguments are decoded with NSKeyedUnarchiver, which needs no class list.
- (void)setClasses:(NSSet<Class> *)classes forSelector:(SEL)selector argumentIndex:(NSUInteger)argumentIndex ofReply:(BOOL)ofReply;

@end

@protocol SPUXPCListenerDelegate <NSObject>
@optional
- (BOOL)listener:(SPUXPCListener *)listener shouldAcceptNewConnection:(SPUXPCConnection *)newConnection;
@end

@interface SPUXPCConnection : NSObject

// The options (NSXPCConnectionPrivileged) don't apply: everything runs as the user.
- (instancetype)initWithMachServiceName:(NSString *)name options:(NSUInteger)options;
// XPC services don't exist here; a connection to one is invalidated when it resumes.
- (instancetype)initWithServiceName:(NSString *)serviceName;

@property (nonatomic, nullable, copy, readonly) NSString *serviceName;
@property (nonatomic, nullable, strong) SPUXPCInterface *exportedInterface;
@property (nonatomic, nullable, strong) id exportedObject;
@property (nonatomic, nullable, strong) SPUXPCInterface *remoteObjectInterface;
@property (nonatomic, readonly, strong) id remoteObjectProxy;
@property (nonatomic, nullable, copy) void (^interruptionHandler)(void);
@property (nonatomic, nullable, copy) void (^invalidationHandler)(void);
@property (nonatomic, readonly) pid_t processIdentifier;

- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *error))handler;

- (void)resume;
- (void)suspend;
- (void)invalidate;

@end

@interface SPUXPCListener : NSObject

+ (SPUXPCListener *)serviceListener;
- (instancetype)initWithMachServiceName:(NSString *)name;

@property (nonatomic, nullable, weak) id<SPUXPCListenerDelegate> delegate;

- (void)resume;
- (void)suspend;
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
