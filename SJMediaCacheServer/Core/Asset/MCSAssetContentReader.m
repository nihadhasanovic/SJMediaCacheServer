//
//  MCSAssetContentReader.m
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2021/7/19.
//

#import "MCSAssetContentReader.h"
#import "MCSError.h"
#import "MCSLogger.h"
#import "NSFileHandle+MCS.h"
#import "MCSUtils.h"

@interface MCSAssetContentReader()<MCSAssetContentObserver> {
    MCSReaderStatus _mStatus;
    id<MCSAsset> _mAsset;
    id<MCSAssetContent> _Nullable _mContent;
    NSRange _mRange;
    UInt64 _mAvailableLength;
    UInt64 _mReadLength;
}
@end

@implementation MCSAssetContentReader
@synthesize delegate = _delegate;
- (instancetype)initWithAsset:(id<MCSAsset>)asset delegate:(id<MCSAssetContentReaderDelegate>)delegate {
    self = [super init];
    if ( self ) {
        _mAsset = asset;
        _delegate = delegate; 
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    [self _abortWithError:nil];
    MCSContentReaderDebugLog(@"%@: <%p>.dealloc;\n", NSStringFromClass(self.class), self);
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@:<%p> { range: %@\n };", NSStringFromClass(self.class), self, NSStringFromRange(_mRange)];
}

- (nullable __kindof id<MCSAssetContent>)content {
    @synchronized (self) {
        return _mContent;
    }
}

- (void)prepare {
    @synchronized (self) {
        switch ( _mStatus ) {
            case MCSReaderStatusReadyToRead:
            case MCSReaderStatusPreparing:
            case MCSReaderStatusFinished:
            case MCSReaderStatusAborted:
                /* return */
                return;
            case MCSReaderStatusUnknown: {
                _mStatus = MCSReaderStatusPreparing;
                [self prepareContent];
            }
                break;
        }
    }
}

- (nullable NSData *)readDataOfLength:(UInt64)lengthParam {
    NSError *error = nil;
    NSData *data = nil;
    @try {
        @synchronized (self) {
            switch ( _mStatus ) {
                case MCSReaderStatusUnknown:
                case MCSReaderStatusPreparing:
                case MCSReaderStatusFinished:
                case MCSReaderStatusAborted:
                    /* return */
                    return nil;
                case MCSReaderStatusReadyToRead: {
                    UInt64 capacity = MIN(lengthParam, _mAvailableLength - _mReadLength);
                    UInt64 position = _mRange.location + _mReadLength;
                    data = capacity != 0 ? [_mContent readDataAtPosition:position capacity:capacity error:&error] : nil;
                    if ( data == nil || error != nil ) return nil; // return if error & @finally abort
                    
                    UInt64 readLength = data.length;
                    if ( readLength == 0 ) return nil;
                    
                    _mReadLength += readLength;

                    MCSContentReaderDebugLog(@"%@: <%p>.read { range: %@, offset: %llu, length: %llu };\n", NSStringFromClass(self.class), self, NSStringFromRange(_mRange), position, readLength);
                    
                    BOOL isReachedEndPosition = (_mReadLength == _mRange.length);
                    if ( isReachedEndPosition ) {
                        [self _finish];
                    }
                }
                    break;
            }
        }
        return data;
    } @finally {
        if ( error != nil ) {
            [self abortWithError:error];
        }
    }
}

- (BOOL)seekToOffset:(UInt64)offset {
    @synchronized (self) {
        switch ( _mStatus ) {
            case MCSReaderStatusUnknown:
            case MCSReaderStatusPreparing:
            case MCSReaderStatusFinished:
            case MCSReaderStatusAborted:
                /* return */
                return NO;
            case MCSReaderStatusReadyToRead: {
                NSRange range = NSMakeRange(_mRange.location, _mAvailableLength);
                if ( !NSLocationInRange(offset - 1, range) ) return NO;
                
                // offset     = range.location + readLength;
                // readLength = offset - range.location
                UInt64 readLength = offset - _mRange.location;
                if ( readLength != _mReadLength ) {
                    _mReadLength = readLength;
                    BOOL isReachedEndPosition = (_mReadLength == _mRange.length);
                    if ( isReachedEndPosition ) {
                        [self _finish];
                    }
                }
                return YES;
            }
        }
    }
}

/// The delegate is called after the lock is released, here and in contentDidReady:range:. It takes its own lock, and calls
/// this reader while it holds it: a download that ended while its reader was closed made the two wait for each other.
- (void)abortWithError:(nullable NSError *)error {
    @synchronized (self) {
        if ( ![self _abortWithError:error] ) return;
    }
    [_delegate reader:self didAbortWithError:error];
}

#pragma mark -

- (NSRange)range {
    @synchronized (self) {
        return _mRange;
    }
}

- (UInt64)availableLength {
    @synchronized (self) {
        return _mAvailableLength;
    }
}

- (UInt64)offset {
    @synchronized (self) {
        return _mRange.location + _mReadLength;
    }
}

- (MCSReaderStatus)status {
    @synchronized (self) {
        return _mStatus;
    }
}

#pragma mark - subclass callback

- (void)contentDidReady:(id<MCSAssetContent>)content range:(NSRange)range {
    @synchronized (self) {
        switch ( _mStatus ) {
            case MCSReaderStatusFinished:
            case MCSReaderStatusAborted:
                [content readwriteRelease]; // was retained to be read
                return;
            case MCSReaderStatusReadyToRead:
                /* reutrn */
                return;
            case MCSReaderStatusUnknown:
            case MCSReaderStatusPreparing: {
                _mStatus = MCSReaderStatusReadyToRead;
                _mRange = range;
                _mContent = content;
                [_mContent registerObserver:self];
                NSRange contentRange = NSMakeRange(_mContent.position, (NSInteger)_mContent.length);
                _mAvailableLength = NSIntersectionRange(contentRange, _mRange).length;
            }
                break;
        }
    }
    [_delegate readerWasReadyToRead:self];

    UInt64 unreadLength = 0;
    @synchronized (self) {
        if ( _mReadLength < _mAvailableLength ) unreadLength = _mAvailableLength - _mReadLength;
    }
    if ( unreadLength != 0 ) [_delegate reader:self hasAvailableDataWithLength:(NSInteger)unreadLength];
}

#pragma mark - MCSAssetContentObserver

- (void)content:(id<MCSAssetContent>)content didWriteDataWithLength:(NSUInteger)length {
    @synchronized (self) {
        NSRange contentRange = NSMakeRange(_mContent.position, content.length);
        _mAvailableLength = NSIntersectionRange(contentRange, _mRange).length;
    }
    [_delegate reader:self hasAvailableDataWithLength:length];
}

#pragma mark - unlocked

/// Returns whether the reader was still open; the caller tells the delegate.
- (BOOL)_abortWithError:(nullable NSError *)error {
    switch ( _mStatus ) {
        case MCSReaderStatusFinished:
        case MCSReaderStatusAborted:
            /* return */
            return NO;
        case MCSReaderStatusUnknown:
        case MCSReaderStatusPreparing:
        case MCSReaderStatusReadyToRead: {
            _mStatus = MCSReaderStatusAborted;
            [self _clear];
            [self didAbortWithError:error];
            MCSContentReaderDebugLog(@"%@: <%p>.abort { error: %@ };\n", NSStringFromClass(self.class), self, error);
            return YES;
        }
    }
}

- (void)_finish {
    switch ( _mStatus ) {
        case MCSReaderStatusFinished:
        case MCSReaderStatusAborted:
            /* return */
            return;
        case MCSReaderStatusUnknown:
        case MCSReaderStatusPreparing:
        case MCSReaderStatusReadyToRead: {
            _mStatus = MCSReaderStatusFinished;
            [self _clear];
            MCSContentReaderDebugLog(@"%@: <%p>.finished { range: %@ , file: %@ };\n", NSStringFromClass(self.class), self, NSStringFromRange(_mRange), _mContent);
        }
            break;
    }
}

- (void)_clear {
    [self willClear];
    [_mContent removeObserver:self];
    [_mContent readwriteRelease];
    [_mContent close]; // its write handle as well, or every downloaded segment keeps a file open
    [self didClear];
}

- (void)didAbortWithError:(nullable NSError *)error { }
- (void)willClear { }
- (void)didClear { }
@end


@implementation MCSAssetFileContentReader {
    id<MCSAssetContent> mFileContent;
    NSRange mReadRange;
}

- (instancetype)initWithAsset:(id<MCSAsset>)asset fileContent:(id<MCSAssetContent>)content rangeInAsset:(NSRange)range delegate:(id<MCSAssetContentReaderDelegate>)delegate {
    self = [super initWithAsset:asset delegate:delegate];
    if ( self ) {
        mFileContent = content;
        mReadRange = range;
        [mFileContent readwriteRetain];
    }
    return self;
}

- (void)prepareContent {
    MCSContentReaderDebugLog(@"%@: <%p>.prepareContent { range: %@, file: %@ };\n", NSStringFromClass(self.class), self, NSStringFromRange(mReadRange), mFileContent);
    
    if ( mReadRange.location < mFileContent.position || NSMaxRange(mReadRange) > (mFileContent.position + mFileContent.length) ) {
        [self abortWithError:[NSError mcs_errorWithCode:MCSInvalidParameterError userInfo:@{
            MCSErrorUserInfoObjectKey : self,
            MCSErrorUserInfoReasonKey : @"请求范围错误, 请求范围未在内容范围中!"
        }]];
        return;
    }
    
    [mFileContent readwriteRetain];
    [self contentDidReady:mFileContent range:mReadRange];
}

- (void)willClear {
    [mFileContent readwriteRelease];
}
@end

#import "NSFileHandle+MCS.h"
#import "MCSError.h"
#import "MCSDownload.h"
#import "MCSLogger.h"
#import "MCSUtils.h"
 
@interface MCSAssetHTTPContentReader ()<MCSDownloadTaskDelegate> {
    id<MCSAsset> mAsset;
    NSURLRequest *mRequest;
    MCSDataType mDataType;
    NSRange mReadRange;
    id<MCSAssetContent>_Nullable mHTTPContent;
    id<MCSDownloadTask>_Nullable mTask;
    float mNetworkTaskPriority;
    NSUInteger mFirstLength; // of a file that is not known yet; 0: all of it
    BOOL mHasRest; // of a file bigger than the piece being downloaded
    UInt64 mPosition; // of the next data the running task brings
}
@end

/// What a CDN keeps of a file once a byte of it was asked for. A range that reaches into another piece has to come from the
/// origin, and so does the whole file if it is asked for as one.
static NSUInteger const MCSPieceLength = 1024 * 1024;
/// By then a player has begun, and the rest comes as one.
static NSUInteger const MCSPiecesEnd = 2 * MCSPieceLength;

@implementation MCSAssetHTTPContentReader
- (instancetype)initWithAsset:(id<MCSAsset>)asset request:(NSURLRequest *)request networkTaskPriority:(float)priority dataType:(MCSDataType)dataType delegate:(id<MCSAssetContentReaderDelegate>)delegate {
    return [self initWithAsset:asset request:request rangeInAsset:NSMakeRange(0, 0) contentReadwrite:nil networkTaskPriority:priority dataType:dataType delegate:delegate];
}

- (instancetype)initWithAsset:(id<MCSAsset>)asset request:(NSURLRequest *)request rangeInAsset:(NSRange)range contentReadwrite:(nullable id<MCSAssetContent>)content /* 如果content不存在将会通过asset进行创建 */ networkTaskPriority:(float)priority dataType:(MCSDataType)dataType delegate:(id<MCSAssetContentReaderDelegate>)delegate {
    self = [super initWithAsset:asset delegate:delegate];
    if ( self ) {
        mAsset = asset;
        mRequest = request;
        mDataType = dataType;
        mHTTPContent = content;
        mReadRange = range;
        mNetworkTaskPriority = priority;
        if ( mHTTPContent != nil ) [mHTTPContent readwriteRetain]; // retain to prevent deletion
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@: <%p> { request: %@ };\n", NSStringFromClass(self.class), self, mRequest.mcs_description];
}

- (void)prepareContent {
    MCSContentReaderDebugLog(@"%@: <%p>.prepareContent { request: %@ };\n", NSStringFromClass(self.class), self, mRequest);
    
    if ( mHTTPContent != nil ) {
        // broken point download
        if ( NSMaxRange(mReadRange) > mHTTPContent.position + mHTTPContent.length && (mRequest.mcs_firstLength == 0 || mRequest.mcs_firstLength > mHTTPContent.length) ) {
            [self _downloadMissing];
        }
        [mHTTPContent readwriteRetain]; // retain for read
        [self contentDidReady:mHTTPContent range:mReadRange];
    }
    // download ts all content
    else {
        NSURLRequest *request = [mRequest mcs_requestWithHTTPAdditionalHeaders:[mAsset.configuration HTTPAdditionalHeadersForDataRequestsOfType:mDataType]];
        mFirstLength = mRequest.mcs_firstLength ?: (_loadsInPieces ? MCSPieceLength : 0);
        mHasRest = mRequest.mcs_firstLength == 0 && _loadsInPieces;
        if ( mFirstLength != 0 ) request = [request mcs_requestWithRange:NSMakeRange(0, mFirstLength)];
        // Only the rest was asked for, but a content holds its file from the first byte.
        if ( mReadRange.location != 0 ) {
            NSMutableURLRequest *whole = [request mutableCopy];
            [whole setValue:nil forHTTPHeaderField:@"Range"];
            request = whole;
        }
        mTask = [MCSDownload.shared downloadWithRequest:request priority:mNetworkTaskPriority delegate:self];
    }
}

- (void)_downloadMissing {
    NSUInteger start = (NSUInteger)(mHTTPContent.position + mHTTPContent.length);
    NSUInteger end = NSMaxRange(mReadRange);
    if ( start >= end ) return;
    NSUInteger pieceEnd = (start / MCSPieceLength + 1) * MCSPieceLength;
    mHasRest = _loadsInPieces && start < MCSPiecesEnd && end > pieceEnd;
    if ( mHasRest ) end = pieceEnd;
    NSURLRequest *newRequest = [[mRequest mcs_requestWithRange:NSMakeRange(start, end - start)] mcs_requestWithHTTPAdditionalHeaders:[mAsset.configuration HTTPAdditionalHeadersForDataRequestsOfType:mDataType]];
    mTask = [MCSDownload.shared downloadWithRequest:newRequest priority:mNetworkTaskPriority delegate:self];
}

#pragma mark - MCSDownloadTaskDelegate

- (void)downloadTask:(id<MCSDownloadTask>)task willPerformHTTPRedirectionWithNewRequest:(NSURLRequest *)request { }

- (void)downloadTask:(id<MCSDownloadTask>)task didReceiveResponse:(id<MCSDownloadResponse>)response {
    mPosition = response.range.location;
    if ( mHTTPContent == nil ) {
        if ( mFirstLength != 0 ) {
            // The content is the whole file, whatever part of it was asked for.
            response = [MCSDownloadResponse.alloc initWithOriginalRequest:mRequest currentRequest:response.currentRequest statusCode:200 pathExtension:response.pathExtension totalLength:response.totalLength range:NSMakeRange(0, response.totalLength) contentType:response.contentType];
        }
        NSRange range = response.range;
        if ( mReadRange.location != 0 ) { // only the rest of it is read
            if ( mReadRange.location >= NSMaxRange(range) ) {
                [self abortWithError:[NSError mcs_errorWithCode:MCSInvalidParameterError userInfo:@{
                    MCSErrorUserInfoObjectKey : response,
                    MCSErrorUserInfoReasonKey : @"The range starts past the end of the segment."
                }]];
                return;
            }
            range = NSMakeRange(mReadRange.location, NSMaxRange(range) - mReadRange.location);
        }
        NSError *error = nil;
        id<MCSAssetContent> content = [mAsset createContentWithDataType:mDataType response:response error:&error]; // retain for write and prevent deletion
        @synchronized (self) {
            if ( self.status == MCSReaderStatusAborted ) { // meanwhile; it released nothing
                [content readwriteRelease];
                return;
            }
            mHTTPContent = content;
        }
        
        if ( mHTTPContent == nil ) {
            NSMutableDictionary *userInfo = NSMutableDictionary.dictionary;
            userInfo[MCSErrorUserInfoObjectKey] = response;
            userInfo[MCSErrorUserInfoReasonKey] = @"Create content failed!";
            if ( error != nil ) userInfo[MCSErrorUserInfoErrorKey] = error;
            [self abortWithError:[NSError mcs_errorWithCode:MCSInvalidResponseError userInfo:userInfo]];
            return;
        }
        
        [mHTTPContent readwriteRetain]; // retain for read
        mReadRange = range;
        [self contentDidReady:mHTTPContent range:range];
    }
}

- (void)downloadTask:(id<MCSDownloadTask>)task didReceiveData:(NSData *)data {
    NSError *error = nil;
    if ( ![mHTTPContent writeData:data atPosition:mPosition error:&error] ) { // write data
        [self abortWithError:error];
    }
    mPosition += data.length;
}

- (void)downloadTask:(id<MCSDownloadTask>)task didCompleteWithError:(NSError *)error {
    @synchronized (self) { // or an abort right now would miss the next task
        mTask = nil;
        if ( error == nil && mHasRest && self.status == MCSReaderStatusReadyToRead ) [self _downloadMissing];
    }
    if ( error != nil ) {
        [self abortWithError:error];
    }
}

- (void)didAbortWithError:(nullable NSError *)error {
    [mTask cancel];
}

- (void)willClear {
    [mHTTPContent readwriteRelease]; // release
}
@end
