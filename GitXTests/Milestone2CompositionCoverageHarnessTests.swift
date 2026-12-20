import XCTest

// The app intentionally includes these product harnesses only in Debug.
#if DEBUG
    @testable import class GitX.Milestone2CompositionCoverageHarness
    @testable import class GitX.Milestone2ProductCoverageHarness

    @MainActor
    final class Milestone2CompositionCoverageHarnessTests: XCTestCase {
        func testRepositoryFactsSurviveCapabilityFailureWithoutRetainingWriteAccess() async throws {
            let result = try await Milestone2ProductCoverageHarness.repositoryFactsProof()
            XCTAssertTrue(result.loaded, "Successful facts and capability reads enable creation")
            XCTAssertTrue(result.cancelled, "A cancelled refresh preserves the published controls without an alert")
            XCTAssertTrue(result.degraded, "A permissions failure publishes the new fork parent and keeps reads available while disabling creation")
        }

        func testCreateEditAndSyncUseTheSharedCredentialCooldown() async {
            let proof = await withCheckedContinuation { continuation in
                PBMilestone2ProductCoverageHarness.sharedMutationCooldownProof { proof in
                    continuation.resume(returning: proof)
                }
            }

            XCTAssertTrue(proof)
        }

        func testCloneCatalogDiscardsRowsAfterCredentialRemoval() async {
            let proof = await withCheckedContinuation { continuation in
                PBMilestone2CompositionCoverageHarness.removedCloneCredentialProof { proof in
                    continuation.resume(returning: proof)
                }
            }

            XCTAssertTrue(proof)
        }

        func testFailedEmptyCloneCatalogRevalidatesTheExactCredential() async {
            let proof = await Milestone2CompositionCoverageHarness.failedCloneCredentialProof()

            XCTAssertEqual(proof & 0b001, 0b001, "Removal before the first page must suppress the retired source")
            XCTAssertEqual(proof & 0b010, 0b010, "Replacement before the first page must suppress the old source")
            XCTAssertEqual(proof & 0b100, 0b100, "A current credential must keep its access error or cooldown")
        }

        func testShippedAsyncCompositionCoverageProof() async {
            let proof = await withCheckedContinuation { continuation in
                PBMilestone2CompositionCoverageHarness.asynchronousProof { proof in
                    continuation.resume(returning: proof)
                }
            }

            XCTAssertEqual(proof & 0b0001, 0b0001, "Mutation-state composition proof failed")
            XCTAssertEqual(proof & 0b0010, 0b0010, "Pull Request provider composition proof failed")
            XCTAssertEqual(proof & 0b0100, 0b0100, "Clone-loader composition proof failed")
            XCTAssertEqual(proof & 0b1000, 0b1000, "Clone-service composition proof failed")
            XCTAssertEqual(proof & 0b10000, 0b10000, "Classic-credential composition proof failed")
            XCTAssertEqual(proof & 0b100000, 0b100000, "Classic-credential scope retry proof failed")
            XCTAssertEqual(proof & 0b1000000, 0b1000000, "A cancelled clone response must still pause the Credential")
            XCTAssertEqual(proof & 0b1000_0000, 0b1000_0000, "A Keychain read failure must retain rows for read-only display")
            XCTAssertEqual(proof & 0b1_0000_0000, 0b1_0000_0000, "Clone page failures must retain their cause and any retry deadline")
            XCTAssertEqual(proof & 0b10_0000_0000, 0b10_0000_0000, "Overlay refresh must preserve an offline pause and recover on explicit retry")
        }

        func testShippedReviewReadCompositionCoverageProof() async {
            let proof = await withCheckedContinuation { continuation in
                PBMilestone2CompositionCoverageHarness.reviewReadProof { proof in
                    continuation.resume(returning: proof)
                }
            }

            XCTAssertEqual(proof, 1)
        }

        func testShippedReviewMutationCompositionCoverageProof() async {
            let proof = await withCheckedContinuation { continuation in
                PBMilestone2CompositionCoverageHarness.reviewMutationProof { proof in
                    continuation.resume(returning: proof)
                }
            }

            XCTAssertEqual(proof, 1)
        }
    }
#endif
