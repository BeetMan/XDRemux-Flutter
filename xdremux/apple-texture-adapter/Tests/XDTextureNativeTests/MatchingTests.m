@import Foundation;
@import XCTest;
#import "matching.h"

@interface MatchingTests : XCTestCase
@end

@implementation MatchingTests

- (void)testGlobalAssignmentPrefersNonGreedyMatchWhenFacesAndInstancesAreSwapped {
    // Face 0 prefers inst_0 (0.90) over inst_1 (0.10), while Face 1 only meets the
    // >= 0.02 threshold on inst_0 (0.85) and is below threshold on inst_1 (0.019).
    // Global matching must swap Face 0 -> inst_1 and assign Face 1 -> inst_0 (total 0.95).
    NSArray<NSDictionary *> *edges = @[
        @{@"face_index": @0, @"instance_role": @"inst_0", @"face_probability_overlap": @0.90},
        @{@"face_index": @0, @"instance_role": @"inst_1", @"face_probability_overlap": @0.10},
        @{@"face_index": @1, @"instance_role": @"inst_0", @"face_probability_overlap": @0.85},
        @{@"face_index": @1, @"instance_role": @"inst_1", @"face_probability_overlap": @0.019},
    ];
    NSDictionary *matched = SelectFaceInstances(edges, @[@"inst_0", @"inst_1"], 2);
    XCTAssertEqual(matched.count, (NSUInteger)2);
    XCTAssertEqualObjects(matched[@0][@"instance_role"], @"inst_1");
    XCTAssertEqualObjects(matched[@1][@"instance_role"], @"inst_0");

    // Reversing role order or edge order must still produce the same assignment.
    NSArray<NSDictionary *> *reversedEdges = [[edges reverseObjectEnumerator] allObjects];
    NSDictionary *matchedReversed = SelectFaceInstances(reversedEdges, @[@"inst_1", @"inst_0"], 2);
    XCTAssertEqual(matchedReversed.count, (NSUInteger)2);
    XCTAssertEqualObjects(matchedReversed[@0][@"instance_role"], @"inst_1");
    XCTAssertEqualObjects(matchedReversed[@1][@"instance_role"], @"inst_0");
}

- (void)testOverlapBelowThresholdIsRejectedAndExactBoundaryPasses {
    NSArray<NSDictionary *> *edges = @[
        @{@"face_index": @0, @"instance_role": @"inst_below", @"face_probability_overlap": @0.0199},
        @{@"face_index": @1, @"instance_role": @"inst_exact", @"face_probability_overlap": @0.02},
    ];
    NSDictionary *matched = SelectFaceInstances(edges, @[@"inst_below", @"inst_exact"], 2);
    XCTAssertNil(matched[@0]);
    XCTAssertNotNil(matched[@1]);
    XCTAssertEqualObjects(matched[@1][@"instance_role"], @"inst_exact");
    XCTAssertEqual(matched.count, (NSUInteger)1);
}

- (void)testSwappedTwoPersonEqualCompetitionBreaksDeterministicallyWithoutDuplicateRoles {
    NSArray<NSDictionary *> *edges = @[
        @{@"face_index": @0, @"instance_role": @"inst_a", @"face_probability_overlap": @0.30},
        @{@"face_index": @0, @"instance_role": @"inst_b", @"face_probability_overlap": @0.80},
        @{@"face_index": @1, @"instance_role": @"inst_a", @"face_probability_overlap": @0.75},
        @{@"face_index": @1, @"instance_role": @"inst_b", @"face_probability_overlap": @0.25},
    ];
    NSDictionary *matched = SelectFaceInstances(edges, @[@"inst_a", @"inst_b"], 2);
    XCTAssertEqual(matched.count, (NSUInteger)2);
    XCTAssertEqualObjects(matched[@0][@"instance_role"], @"inst_b");
    XCTAssertEqualObjects(matched[@1][@"instance_role"], @"inst_a");
}

@end
