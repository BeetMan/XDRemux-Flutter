@import XCTest;
#import "statistics_snapshot.h"

// Reproduce a mutation at the first enumeration, without scheduling threads.
@interface UnstableStats : NSDictionary
@property(nonatomic) NSUInteger failuresLeft;
@property(nonatomic, strong) NSException *failure;
@end

@implementation UnstableStats
- (NSUInteger)count { return 1; }
- (id)objectForKey:(id)key { return @42; }
- (NSEnumerator *)keyEnumerator { return [@[@"mean"] objectEnumerator]; }
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                 objects:(id __unsafe_unretained [])buffer
                                   count:(NSUInteger)count {
    if (self.failuresLeft > 0) {
        self.failuresLeft--;
        @throw self.failure;
    }
    return [@[@"mean"] countByEnumeratingWithState:state objects:buffer count:count];
}
@end

@interface StatisticsTests : XCTestCase
@end

@implementation StatisticsTests
- (void)testSnapshotOwnsNestedContainers {
    NSMutableDictionary *leaf = [@{@"value":@3} mutableCopy];
    NSMutableArray *levels = [@[leaf] mutableCopy];
    NSUInteger retries = 0;
    NSDictionary *copy = XDTextureSnapshotStats(@{@"levels":levels}, &retries);
    leaf[@"value"] = @9;
    [levels removeAllObjects];
    XCTAssertEqualObjects(copy[@"levels"][0][@"value"], @3);
    XCTAssertEqual(retries, 0u);
}

- (void)testOnlyTransientEnumerationMutationIsRetried {
    UnstableStats *stats = [UnstableStats new];
    stats.failure = [NSException exceptionWithName:NSGenericException reason:@"Collection was mutated while being enumerated." userInfo:nil];
    stats.failuresLeft = 2;
    NSUInteger retries = 0;
    XCTAssertEqualObjects(XDTextureSnapshotStats(stats, &retries)[@"mean"], @42);
    XCTAssertEqual(retries, 2u);

    stats.failuresLeft = 40;
    retries = 0;
    XCTAssertThrowsSpecificNamed(XDTextureSnapshotStats(stats, &retries), NSException, NSGenericException);
    XCTAssertEqual(retries, 31u);

    stats.failure = [NSException exceptionWithName:NSGenericException reason:@"Invalid statistics" userInfo:nil];
    retries = 0;
    XCTAssertThrowsSpecificNamed(XDTextureSnapshotStats(stats, &retries), NSException, NSGenericException);
    XCTAssertEqual(retries, 0u);
}
@end
