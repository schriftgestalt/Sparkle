//
//  SPUXPCConnection.m
//  Sparkle
//
//  NSXPCConnection, NSXPCListener and NSXPCInterface for GNUstep, over
//  Distributed Objects: see SPUXPCConnection.h.
//
//  A listener vends an SPUXPCVendor under its service name with the message
//  port name server. A connection looks the name up (again and again for a
//  while, as the service may still be starting), hands the vendor an endpoint
//  for its exported object and gets one back. A message to a remote object
//  proxy goes to the other side's endpoint as its selector and its arguments,
//  archived; a reply block stays here, and the other side gets an
//  SPUXPCReplyHandler to call instead. Each side watches the other's process,
//  and invalidates the connection when it is gone.
//

#import "SPUXPCConnection.h"
#import "SPUGNUstepProcess.h"
#import <objc/runtime.h>
#include <signal.h>
#include <errno.h>
#include <unistd.h>
#include <ctype.h>
#include <string.h>

// libobjc2 and Apple's runtime both have it: a protocol method's types with
// those of its block parameters, such as @?<v@?@"NSData">.
extern const char *_protocol_getMethodTypeEncoding(Protocol *protocol, SEL selector, BOOL isRequiredMethod, BOOL isInstanceMethod);

// How long a connection keeps looking up a service that isn't registered yet,
// and how often it checks that the process on the other side still runs.
static const NSTimeInterval SPUXPCLookupTimeout = 15.0;
static const NSTimeInterval SPUXPCLookupInterval = 0.1;
static const NSTimeInterval SPUXPCPeerCheckInterval = 1.0;

// GNUstep's message ports are local sockets of the user. Cocoa's need a name
// before they can receive, so there (only for testing this file) Mach ports
// and the bootstrap server stand in for them.
#ifdef GNUSTEP
#define SPUXPCPort NSMessagePort
#define SPUXPCNameServer() [NSMessagePortNameServer sharedInstance]
#else
#define SPUXPCPort NSMachPort
#define SPUXPCNameServer() [NSMachBootstrapServer sharedInstance]
#endif

typedef NS_ENUM(NSInteger, SPUXPCReplyKind) {
    SPUXPCReplyKindNone,
    SPUXPCReplyKindObject,
    SPUXPCReplyKindBool,
    SPUXPCReplyKindInteger,
    SPUXPCReplyKindUnsupported,
};

#pragma mark - Protocols spoken over Distributed Objects

@protocol SPUXPCEndpoint
- (oneway void)invokeSelectorNamed:(bycopy NSString *)selectorName arguments:(bycopy NSData *)arguments replyHandler:(id)replyHandler;
- (oneway void)peerDidInvalidate;
@end

@protocol SPUXPCVendor
- (id)connectPeer:(id)peer processIdentifier:(int)processIdentifier;
- (int)processIdentifier;
@end

@protocol SPUXPCReplying
- (oneway void)replyWithArguments:(bycopy NSData *)arguments;
@end

#pragma mark - Types and archives

static void SPUXPCOnMainQueue(dispatch_block_t block)
{
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

// A type of an encoding without its qualifiers (const, in, out, oneway…) and offset.
static const char *SPUXPCSkipQualifiers(const char *type)
{
    while (*type != '\0' && strchr("rnNoORVA", *type) != NULL) {
        type++;
    }
    return type;
}

static NSMethodSignature *SPUXPCMethodSignature(Protocol *protocol, SEL selector)
{
    if (protocol == nil) {
        return nil;
    }
    struct objc_method_description description = protocol_getMethodDescription(protocol, selector, YES, YES);
    if (description.types == NULL) {
        description = protocol_getMethodDescription(protocol, selector, NO, YES);
    }
    if (description.types == NULL) {
        return nil;
    }
    return [NSMethodSignature signatureWithObjCTypes:description.types];
}

// Skips brackets from an opening one to its closing one, quoted names included.
static const char *SPUXPCSkipBrackets(const char *type, char open, char close)
{
    int depth = 0;
    do {
        if (*type == '\0') {
            return NULL;
        }
        if (*type == '"') {
            type = strchr(type + 1, '"');
            if (type == NULL) {
                return NULL;
            }
        } else if (*type == open) {
            depth++;
        } else if (*type == close) {
            depth--;
        }
        type++;
    } while (depth > 0);
    return type;
}

// Skips one type of an extended encoding, without its offset.
static const char *SPUXPCSkipType(const char *type)
{
    type = SPUXPCSkipQualifiers(type);
    switch (*type) {
        case '\0':
            return NULL;
        case '^':
            return SPUXPCSkipType(type + 1);
        case '@':
            type++;
            if (*type == '?') {
                type++;
                if (*type == '<') {
                    type = SPUXPCSkipBrackets(type, '<', '>');
                }
            } else if (*type == '"') {
                type = strchr(type + 1, '"');
                type = (type != NULL) ? type + 1 : NULL;
            }
            return type;
        case '{':
            return SPUXPCSkipBrackets(type, '{', '}');
        case '(':
            return SPUXPCSkipBrackets(type, '(', ')');
        case '[':
            return SPUXPCSkipBrackets(type, '[', ']');
        case 'b':
            type++;
            while (isdigit((unsigned char)*type)) {
                type++;
            }
            return type;
        default:
            return type + 1;
    }
}

static const char *SPUXPCSkipOffset(const char *type)
{
    while (type != NULL && (isdigit((unsigned char)*type) || *type == '-')) {
        type++;
    }
    return type;
}

// What the block that is argument `index` (self and _cmd are 0 and 1) of the
// selector takes, from the protocol's extended types.
static SPUXPCReplyKind SPUXPCReplyKindForArgument(Protocol *protocol, SEL selector, NSUInteger index)
{
    const char *types = _protocol_getMethodTypeEncoding(protocol, selector, YES, YES);
    if (types == NULL) {
        types = _protocol_getMethodTypeEncoding(protocol, selector, NO, YES);
    }
    // The return type, then the arguments, each followed by its offset.
    const char *cursor = types;
    for (NSUInteger position = 0; cursor != NULL && position <= index; position++) {
        cursor = SPUXPCSkipOffset(SPUXPCSkipType(cursor));
    }
    if (cursor == NULL) {
        return SPUXPCReplyKindUnsupported;
    }
    // The block: @?<v@?…>, its return type void and its first parameter itself.
    cursor = SPUXPCSkipQualifiers(cursor);
    if (strncmp(cursor, "@?<", 3) != 0) {
        return SPUXPCReplyKindUnsupported;
    }
    cursor = SPUXPCSkipQualifiers(cursor + 3);
    if (*cursor != 'v') {
        return SPUXPCReplyKindUnsupported;
    }
    cursor = SPUXPCSkipOffset(cursor + 1);
    if (cursor == NULL || strncmp(cursor, "@?", 2) != 0) {
        return SPUXPCReplyKindUnsupported;
    }
    cursor = SPUXPCSkipQualifiers(SPUXPCSkipOffset(cursor + 2));
    switch (*cursor) {
        case '>':
            return SPUXPCReplyKindNone;
        case '@':
            return SPUXPCReplyKindObject;
        case 'B':
        case 'c':
        case 'C':
            return SPUXPCReplyKindBool;
        case 'i':
        case 'I':
        case 's':
        case 'S':
        case 'l':
        case 'L':
        case 'q':
        case 'Q':
            return SPUXPCReplyKindInteger;
        default:
            return SPUXPCReplyKindUnsupported;
    }
}

static NSData *SPUXPCArchive(NSArray *objects)
{
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return [NSKeyedArchiver archivedDataWithRootObject:objects];
#pragma clang diagnostic pop
    } @catch (NSException *exception) {
        NSLog(@"Sparkle: can't archive the arguments of a message: %@", exception);
        return nil;
    }
}

static NSArray *SPUXPCUnarchive(NSData *data)
{
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        id objects = [NSKeyedUnarchiver unarchiveObjectWithData:data];
#pragma clang diagnostic pop
        return [objects isKindOfClass:[NSArray class]] ? objects : nil;
    } @catch (NSException *exception) {
        NSLog(@"Sparkle: can't unarchive the arguments of a message: %@", exception);
        return nil;
    }
}

static id SPUXPCObject(id object)
{
    return (object == [NSNull null]) ? nil : object;
}

#pragma mark - Reply handler

// A reply to the other side; lost if that side is gone.
static void SPUXPCSendReply(id<SPUXPCReplying> handler, NSArray *values)
{
    NSData *archive = SPUXPCArchive(values);
    if (archive == nil) {
        return;
    }
    @try {
        [handler replyWithArguments:archive];
    } @catch (NSException *exception) {
        NSLog(@"Sparkle: can't send a reply: %@", exception);
    }
}

// Stays with the reply block on the side that sent the message; the other side
// gets a proxy for it.
@interface SPUXPCReplyHandler : NSObject <SPUXPCReplying>
- (instancetype)initWithBlock:(id)block kind:(SPUXPCReplyKind)kind;
@end

@implementation SPUXPCReplyHandler
{
    id _block;
    SPUXPCReplyKind _kind;
}

- (instancetype)initWithBlock:(id)block kind:(SPUXPCReplyKind)kind
{
    self = [super init];
    if (self != nil) {
        _block = [block copy];
        _kind = kind;
    }
    return self;
}

- (id)replacementObjectForPortCoder:(NSPortCoder *)coder
{
    return [NSDistantObject proxyWithLocal:self connection:[coder connection]];
}

- (oneway void)replyWithArguments:(bycopy NSData *)arguments
{
    NSArray *values = SPUXPCUnarchive(arguments);
    id block = _block;
    if (block == nil || values == nil) {
        return;
    }
    // A reply is called once.
    _block = nil;
    id value = (values.count > 0) ? values[0] : nil;
    switch (_kind) {
        case SPUXPCReplyKindNone:
            ((void (^)(void))block)();
            break;
        case SPUXPCReplyKindObject:
            ((void (^)(id))block)(SPUXPCObject(value));
            break;
        case SPUXPCReplyKindBool:
            ((void (^)(BOOL))block)([value boolValue]);
            break;
        case SPUXPCReplyKindInteger:
            ((void (^)(long))block)([value longValue]);
            break;
        case SPUXPCReplyKindUnsupported:
            break;
    }
}

@end

#pragma mark - Endpoint

@interface SPUXPCConnection ()
- (void)deliverSelectorNamed:(NSString *)selectorName arguments:(NSData *)arguments replyHandler:(id)replyHandler;
- (void)peerInvalidated;
- (void)sendInvocation:(NSInvocation *)invocation;
@end

// What the other side talks to: forwards to its connection's exported object.
@interface SPUXPCEndpoint : NSObject <SPUXPCEndpoint>
- (instancetype)initWithConnection:(SPUXPCConnection *)connection;
@end

@implementation SPUXPCEndpoint
{
    __weak SPUXPCConnection *_connection;
}

- (instancetype)initWithConnection:(SPUXPCConnection *)connection
{
    self = [super init];
    if (self != nil) {
        _connection = connection;
    }
    return self;
}

- (id)replacementObjectForPortCoder:(NSPortCoder *)coder
{
    return [NSDistantObject proxyWithLocal:self connection:[coder connection]];
}

- (oneway void)invokeSelectorNamed:(bycopy NSString *)selectorName arguments:(bycopy NSData *)arguments replyHandler:(id)replyHandler
{
    [_connection deliverSelectorNamed:selectorName arguments:arguments replyHandler:replyHandler];
}

- (oneway void)peerDidInvalidate
{
    [_connection peerInvalidated];
}

@end

#pragma mark - Remote object proxy

@interface SPUXPCRemoteObjectProxy : NSProxy
- (instancetype)initWithConnection:(SPUXPCConnection *)connection;
@end

@implementation SPUXPCRemoteObjectProxy
{
    __weak SPUXPCConnection *_connection;
}

- (instancetype)initWithConnection:(SPUXPCConnection *)connection
{
    _connection = connection;
    return self;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector
{
    NSMethodSignature *signature = SPUXPCMethodSignature(_connection.remoteObjectInterface.protocol, selector);
    // Unknown messages are dropped, as XPC does.
    return signature ?: [NSMethodSignature signatureWithObjCTypes:"v@:"];
}

- (void)forwardInvocation:(NSInvocation *)invocation
{
    [_connection sendInvocation:invocation];
}

- (BOOL)respondsToSelector:(SEL)selector
{
    return SPUXPCMethodSignature(_connection.remoteObjectInterface.protocol, selector) != nil;
}

@end

#pragma mark - Interface

@implementation SPUXPCInterface

@synthesize protocol = _protocol;

+ (SPUXPCInterface *)interfaceWithProtocol:(Protocol *)protocol
{
    SPUXPCInterface *interface = [[self alloc] init];
    interface->_protocol = protocol;
    return interface;
}

- (void)setClasses:(NSSet<Class> *)__unused classes forSelector:(SEL)__unused selector argumentIndex:(NSUInteger)__unused argumentIndex ofReply:(BOOL)__unused ofReply
{
}

@end

#pragma mark - Connection

@implementation SPUXPCConnection
{
    NSConnection *_connection;
    id _peerEndpoint;
    SPUXPCEndpoint *_endpoint;
    SPUXPCRemoteObjectProxy *_remoteObjectProxy;
    NSMutableArray<NSArray *> *_pendingMessages;
    dispatch_source_t _peerTimer;
    NSDate *_lookupDeadline;
    pid_t _peerProcessIdentifier;
    BOOL _resumed;
    BOOL _invalidated;
    BOOL _accepted; // made by a listener for a connection from another process
}

@synthesize serviceName = _serviceName;
@synthesize exportedInterface = _exportedInterface;
@synthesize exportedObject = _exportedObject;
@synthesize remoteObjectInterface = _remoteObjectInterface;
@synthesize interruptionHandler = _interruptionHandler;
@synthesize invalidationHandler = _invalidationHandler;

- (instancetype)initWithMachServiceName:(NSString *)name options:(NSUInteger)__unused options
{
    self = [super init];
    if (self != nil) {
        _serviceName = [name copy];
        _endpoint = [[SPUXPCEndpoint alloc] initWithConnection:self];
        _remoteObjectProxy = [[SPUXPCRemoteObjectProxy alloc] initWithConnection:self];
        _pendingMessages = [NSMutableArray array];
    }
    return self;
}

- (instancetype)initWithServiceName:(NSString *)serviceName
{
    // There are no XPC services: such a connection is never made.
    self = [self initWithMachServiceName:serviceName options:0];
    if (self != nil) {
        _serviceName = nil;
    }
    return self;
}

- (instancetype)initAcceptedConnectionWithEndpoint:(id)peerEndpoint processIdentifier:(pid_t)processIdentifier
{
    self = [self initWithMachServiceName:@"" options:0];
    if (self != nil) {
        _accepted = YES;
        _serviceName = nil;
        _peerEndpoint = peerEndpoint;
        _peerProcessIdentifier = processIdentifier;
        _connection = [(NSDistantObject *)peerEndpoint connectionForProxy];
    }
    return self;
}

- (SPUXPCEndpoint *)endpoint
{
    return _endpoint;
}

- (pid_t)processIdentifier
{
    return _peerProcessIdentifier;
}

- (id)remoteObjectProxy
{
    return _remoteObjectProxy;
}

- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *))__unused handler
{
    return _remoteObjectProxy;
}

- (void)resume
{
    SPUXPCOnMainQueue(^{
        if (self->_resumed || self->_invalidated) {
            return;
        }
        self->_resumed = YES;
        if (self->_accepted) {
            [self watchPeer];
            [self flushPendingMessages];
        } else if (self->_serviceName.length == 0) {
            [self invalidate];
        } else {
            self->_lookupDeadline = [NSDate dateWithTimeIntervalSinceNow:SPUXPCLookupTimeout];
            [self lookUpService];
        }
    });
}

- (void)suspend
{
}

// Looks up the service until it is registered or the time is up.
- (void)lookUpService
{
    if (_invalidated) {
        return;
    }
    NSPort *servicePort = [SPUXPCNameServer() portForName:_serviceName];
    if (servicePort != nil && [self connectToPort:servicePort]) {
        [self watchPeer];
        [self flushPendingMessages];
        return;
    }
    if ([_lookupDeadline timeIntervalSinceNow] <= 0) {
        NSLog(@"Sparkle: no service %@", _serviceName);
        [self invalidate];
        return;
    }
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SPUXPCLookupInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf lookUpService];
    });
}

- (BOOL)connectToPort:(NSPort *)servicePort
{
    // A receive port of its own, so that each connection is a new NSConnection.
    NSConnection *connection = [[NSConnection alloc] initWithReceivePort:[SPUXPCPort port] sendPort:servicePort];
    @try {
        NSDistantObject *vendor = [connection rootProxy];
        [vendor setProtocolForProxy:@protocol(SPUXPCVendor)];
        id peerEndpoint = [(id<SPUXPCVendor>)vendor connectPeer:_endpoint processIdentifier:getpid()];
        if (peerEndpoint == nil) {
            // Not accepted by the listener's delegate.
            [connection invalidate];
            [self invalidate];
            return YES;
        }
        [(NSDistantObject *)peerEndpoint setProtocolForProxy:@protocol(SPUXPCEndpoint)];
        _connection = connection;
        _peerEndpoint = peerEndpoint;
        _peerProcessIdentifier = (pid_t)[(id<SPUXPCVendor>)vendor processIdentifier];
        return YES;
    } @catch (NSException *exception) {
        // The service is registered but not there (any more): try again.
        [[connection receivePort] invalidate];
        [connection invalidate];
        return NO;
    }
}

// Invalidates the connection when the process on the other side is gone.
- (void)watchPeer
{
    if (_peerProcessIdentifier <= 0 || _peerTimer != NULL) {
        return;
    }
    _peerTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    uint64_t interval = (uint64_t)(SPUXPCPeerCheckInterval * NSEC_PER_SEC);
    dispatch_source_set_timer(_peerTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval, interval / 10);
    __weak __typeof__(self) weakSelf = self;
    dispatch_source_set_event_handler(_peerTimer, ^{
        __typeof__(self) strongSelf = weakSelf;
        if (strongSelf != nil && !SPUProcessIsRunning(strongSelf->_peerProcessIdentifier)) {
            [strongSelf peerInvalidated];
        }
    });
    dispatch_resume(_peerTimer);
}

- (void)sendInvocation:(NSInvocation *)invocation
{
    Protocol *protocol = _remoteObjectInterface.protocol;
    NSMethodSignature *signature = invocation.methodSignature;
    SEL selector = invocation.selector;
    NSMutableArray *arguments = [NSMutableArray array];
    SPUXPCReplyHandler *replyHandler = nil;
    for (NSUInteger index = 2; index < signature.numberOfArguments; index++) {
        const char *type = SPUXPCSkipQualifiers([signature getArgumentTypeAtIndex:index]);
        if (type[0] == '@' && type[1] == '?') {
            __unsafe_unretained id block = nil;
            [invocation getArgument:&block atIndex:(NSInteger)index];
            SPUXPCReplyKind kind = SPUXPCReplyKindForArgument(protocol, selector, index);
            if (kind == SPUXPCReplyKindUnsupported || replyHandler != nil) {
                NSLog(@"Sparkle: can't send the reply block of %@", NSStringFromSelector(selector));
                return;
            }
            if (block != nil) {
                replyHandler = [[SPUXPCReplyHandler alloc] initWithBlock:block kind:kind];
            }
            [arguments addObject:[NSNull null]];
        } else if (type[0] == '@') {
            __unsafe_unretained id object = nil;
            [invocation getArgument:&object atIndex:(NSInteger)index];
            [arguments addObject:object ?: [NSNull null]];
        } else {
            NSNumber *number;
            switch (type[0]) {
                case 'B': { bool value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'c': { char value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'C': { unsigned char value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 's': { short value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'S': { unsigned short value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'i': { int value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'I': { unsigned int value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'l': { long value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'L': { unsigned long value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'q': { long long value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'Q': { unsigned long long value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'f': { float value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                case 'd': { double value; [invocation getArgument:&value atIndex:(NSInteger)index]; number = @(value); break; }
                default:
                    NSLog(@"Sparkle: can't send an argument of type %s of %@", type, NSStringFromSelector(selector));
                    return;
            }
            [arguments addObject:number];
        }
    }
    NSData *archive = SPUXPCArchive(arguments);
    if (archive == nil) {
        return;
    }
    NSArray *message = @[NSStringFromSelector(selector), archive, replyHandler ?: [NSNull null]];
    SPUXPCOnMainQueue(^{
        if (self->_invalidated) {
            return;
        }
        [self->_pendingMessages addObject:message];
        if (self->_peerEndpoint != nil && self->_resumed) {
            [self flushPendingMessages];
        }
    });
}

- (void)flushPendingMessages
{
    NSArray<NSArray *> *messages = [_pendingMessages copy];
    [_pendingMessages removeAllObjects];
    for (NSArray *message in messages) {
        if (_invalidated) {
            return;
        }
        @try {
            [(id<SPUXPCEndpoint>)_peerEndpoint invokeSelectorNamed:message[0] arguments:message[1] replyHandler:SPUXPCObject(message[2])];
        } @catch (NSException *exception) {
            NSLog(@"Sparkle: lost connection: %@", exception);
            [self peerInvalidated];
            return;
        }
    }
}

- (void)deliverSelectorNamed:(NSString *)selectorName arguments:(NSData *)archive replyHandler:(id)replyHandler
{
    if (_invalidated) {
        return;
    }
    id exportedObject = _exportedObject;
    Protocol *protocol = _exportedInterface.protocol;
    SEL selector = NSSelectorFromString(selectorName);
    NSMethodSignature *signature = SPUXPCMethodSignature(protocol, selector);
    NSArray *arguments = SPUXPCUnarchive(archive);
    if (exportedObject == nil || signature == nil || arguments == nil || arguments.count != signature.numberOfArguments - 2 || ![exportedObject respondsToSelector:selector]) {
        NSLog(@"Sparkle: dropped message %@", selectorName);
        return;
    }
    if (replyHandler != nil) {
        [(NSDistantObject *)replyHandler setProtocolForProxy:@protocol(SPUXPCReplying)];
    }
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.selector = selector;
    // From here on the invocation keeps the objects and blocks it is given.
    [invocation retainArguments];
    for (NSUInteger index = 2; index < signature.numberOfArguments; index++) {
        id value = arguments[index - 2];
        const char *type = SPUXPCSkipQualifiers([signature getArgumentTypeAtIndex:index]);
        if (type[0] == '@' && type[1] == '?') {
            id block = nil;
            if (replyHandler != nil) {
                id<SPUXPCReplying> handler = replyHandler;
                switch (SPUXPCReplyKindForArgument(protocol, selector, index)) {
                    case SPUXPCReplyKindNone: {
                        block = ^{
                            SPUXPCSendReply(handler, @[]);
                        };
                        break;
                    }
                    case SPUXPCReplyKindObject: {
                        block = ^(id object) {
                            SPUXPCSendReply(handler, @[object ?: [NSNull null]]);
                        };
                        break;
                    }
                    case SPUXPCReplyKindBool: {
                        block = ^(BOOL flag) {
                            SPUXPCSendReply(handler, @[@(flag)]);
                        };
                        break;
                    }
                    case SPUXPCReplyKindInteger: {
                        block = ^(long number) {
                            SPUXPCSendReply(handler, @[@(number)]);
                        };
                        break;
                    }
                    case SPUXPCReplyKindUnsupported:
                        NSLog(@"Sparkle: can't receive the reply block of %@", selectorName);
                        return;
                }
                block = [block copy];
            }
            __unsafe_unretained id argument = block;
            [invocation setArgument:&argument atIndex:(NSInteger)index];
        } else if (type[0] == '@') {
            __unsafe_unretained id argument = SPUXPCObject(value);
            [invocation setArgument:&argument atIndex:(NSInteger)index];
        } else {
            switch (type[0]) {
                case 'B': { bool v = [value boolValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'c': { char v = [value charValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'C': { unsigned char v = [value unsignedCharValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 's': { short v = [value shortValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'S': { unsigned short v = [value unsignedShortValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'i': { int v = [value intValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'I': { unsigned int v = [value unsignedIntValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'l': { long v = [value longValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'L': { unsigned long v = [value unsignedLongValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'q': { long long v = [value longLongValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'Q': { unsigned long long v = [value unsignedLongLongValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'f': { float v = [value floatValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                case 'd': { double v = [value doubleValue]; [invocation setArgument:&v atIndex:(NSInteger)index]; break; }
                default:
                    NSLog(@"Sparkle: can't receive an argument of type %s of %@", type, selectorName);
                    return;
            }
        }
    }
    [invocation invokeWithTarget:exportedObject];
}

- (void)peerInvalidated
{
    if (_invalidated) {
        return;
    }
    void (^interruptionHandler)(void) = _interruptionHandler;
    if (interruptionHandler != nil) {
        interruptionHandler();
    }
    [self invalidateTellingPeer:NO];
}

- (void)invalidate
{
    [self invalidateTellingPeer:YES];
}

- (void)invalidateTellingPeer:(BOOL)tellPeer
{
    SPUXPCOnMainQueue(^{
        if (self->_invalidated) {
            return;
        }
        // Messages that weren't sent yet go before the connection closes, as with XPC.
        if (tellPeer && self->_peerEndpoint != nil && self->_resumed) {
            [self flushPendingMessages];
        }
        self->_invalidated = YES;
        if (self->_peerTimer != NULL) {
            dispatch_source_cancel(self->_peerTimer);
            self->_peerTimer = NULL;
        }
        if (tellPeer && self->_peerEndpoint != nil) {
            @try {
                [(id<SPUXPCEndpoint>)self->_peerEndpoint peerDidInvalidate];
            } @catch (NSException *__unused exception) {
            }
        }
        self->_peerEndpoint = nil;
        [self->_pendingMessages removeAllObjects];
        // A connection made by a listener shares the listener's receive port:
        // only one of its own is closed here.
        if (!self->_accepted && self->_connection != nil) {
            NSPort *receivePort = [self->_connection receivePort];
            [self->_connection invalidate];
            [receivePort invalidate];
        }
        self->_connection = nil;
        void (^invalidationHandler)(void) = self->_invalidationHandler;
        self->_interruptionHandler = nil;
        self->_invalidationHandler = nil;
        self->_exportedObject = nil;
        if (invalidationHandler != nil) {
            invalidationHandler();
        }
    });
}

@end

#pragma mark - Listener

@interface SPUXPCVendorObject : NSObject <SPUXPCVendor>
- (instancetype)initWithListener:(SPUXPCListener *)listener;
@end

@interface SPUXPCListener ()
- (id)acceptPeer:(id)peer processIdentifier:(pid_t)processIdentifier;
@end

@implementation SPUXPCVendorObject
{
    __weak SPUXPCListener *_listener;
}

- (instancetype)initWithListener:(SPUXPCListener *)listener
{
    self = [super init];
    if (self != nil) {
        _listener = listener;
    }
    return self;
}

- (id)connectPeer:(id)peer processIdentifier:(int)processIdentifier
{
    return [_listener acceptPeer:peer processIdentifier:(pid_t)processIdentifier];
}

- (int)processIdentifier
{
    return (int)getpid();
}

@end

@implementation SPUXPCListener
{
    NSString *_serviceName;
    NSConnection *_connection;
    SPUXPCVendorObject *_vendor;
    BOOL _invalidated;
}

@synthesize delegate = _delegate;

+ (SPUXPCListener *)serviceListener
{
    // There are no XPC services.
    return [[self alloc] initWithMachServiceName:@""];
}

- (instancetype)initWithMachServiceName:(NSString *)name
{
    self = [super init];
    if (self != nil) {
        _serviceName = [name copy];
        _vendor = [[SPUXPCVendorObject alloc] initWithListener:self];
    }
    return self;
}

- (void)resume
{
    SPUXPCOnMainQueue(^{
        if (self->_connection != nil || self->_invalidated || self->_serviceName.length == 0) {
            return;
        }
        NSPortNameServer *nameServer = SPUXPCNameServer();
        NSConnection *connection = [[NSConnection alloc] initWithReceivePort:[SPUXPCPort port] sendPort:nil];
        [connection setRootObject:self->_vendor];
        if (![connection registerName:self->_serviceName withNameServer:nameServer]) {
            // A stale registration of a process that is gone: take the name over.
            [nameServer removePortForName:self->_serviceName];
            if (![connection registerName:self->_serviceName withNameServer:nameServer]) {
                NSLog(@"Sparkle: can't register service %@", self->_serviceName);
                [connection invalidate];
                return;
            }
        }
        self->_connection = connection;
    });
}

- (void)suspend
{
}

- (void)invalidate
{
    SPUXPCOnMainQueue(^{
        self->_invalidated = YES;
        if (self->_connection != nil) {
            NSPort *receivePort = [self->_connection receivePort];
            [self->_connection registerName:nil withNameServer:SPUXPCNameServer()];
            [self->_connection invalidate];
            [receivePort invalidate];
            self->_connection = nil;
        }
    });
}

- (id)acceptPeer:(id)peer processIdentifier:(pid_t)processIdentifier
{
    if (_invalidated || peer == nil) {
        return nil;
    }
    [(NSDistantObject *)peer setProtocolForProxy:@protocol(SPUXPCEndpoint)];
    SPUXPCConnection *connection = [[SPUXPCConnection alloc] initAcceptedConnectionWithEndpoint:peer processIdentifier:processIdentifier];
    id<SPUXPCListenerDelegate> delegate = _delegate;
    if (delegate == nil || ![delegate respondsToSelector:@selector(listener:shouldAcceptNewConnection:)] || ![delegate listener:self shouldAcceptNewConnection:connection]) {
        return nil;
    }
    return [connection endpoint];
}

@end
