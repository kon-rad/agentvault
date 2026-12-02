# Reading the passage similarity map

Open **Embedding Space** and select a passage. The colored dot represents one indexed chunk of text. The lines from your selection lead to its closest matches. Read the excerpts and cosine scores in order, then select a match to explore its own neighborhood. Use **Other sessions** to find places where you returned to a subject in a different conversation.

To compare two passages of your choice, open the first, choose **Compare with another passage…**, then click or briefly pinch the second dot. The panel shows both identities and their full-vector cosine score, and an amber line identifies the pair. This works even when they fall outside each other’s top 15. Select **End comparison** to return to the neighborhood. A pair needs compatible vectors from the same model and dimension group.

## What does “similar” mean?

AgentVault compares the vectors its embedding model produced for the passages. It scales each vector to length one and takes their dot product, called **cosine similarity**. A larger score means the vectors point in more nearly the same direction. The possible range is −1 to 1. A score of 0.8 has no interpretation as an 80 percent chance of a match. Rankings are most useful when comparing candidates for the same passage and model.

For example, “The camera stays busy after the window closes” and “Release the capture session when dismissing the preview” could be neighbors despite sharing few words. That relationship would be a reason to read the two passages together. They could describe different applications, or one could recommend a fix the other disproves. A similarity score alone cannot establish agreement, correctness, authorship or a causal link.

The input includes the cleaned passage and a prefix with project, harness, session title and role. Repeated boilerplate, shared context and overlapping chunks can all produce close matches. Colors identify harnesses. Two dots of different colors connected by a high-scoring edge are often a good starting point for finding an idea that recurred across tools.

## How to read the graph and the 3D layout

1. Within each compatible model and dimension group, AgentVault compares every valid passage with the others in the original vector space. It keeps the **15 highest cosine scores** per passage, or all the others in a smaller group. Ties are ordered by passage ID. Each passage has its own outgoing list. A can appear in B’s top 15 even when B falls outside A’s.
2. **UMAP** converts those neighbor distances into locally weighted connections. A relationship carries more weight when it is close relative to the other neighbors of that passage. UMAP combines evidence from both directions and optimizes three coordinates for each passage, drawing connected points together and using sampled repulsion to spread the layout. This happens locally on the Mac using the existing vectors.
3. **Use the overview to discover and the ranked list to compare.** Nearby dots suggest a neighborhood worth inspecting. The list and selected lines use full-dimensional cosine scores. A match can rank highly even if its dot looks distant from your selection. The axes have no named meaning, and the gap between islands has no fixed conversion to cosine distance. Separate model groups occupy distinct regions with independent coordinate systems.

UMAP always produces a layout, even if a passage has few good matches. A passage can have 15 neighbors simply because they are the best available in that archive. Read the scores and excerpts before interpreting a group as a subject. [UMAP paper](https://arxiv.org/abs/1802.03426) and [algorithm walkthrough](https://umap-learn.readthedocs.io/en/latest/how_umap_works.html).

## What changes after sync?

Suppose A’s closest passages have scores of 0.84 and 0.79. A newly indexed passage scoring 0.88 moves to the top. Both old scores stay the same. Enough new matches can displace an old edge from the top 15. Deleting a passage can bring the next eligible match into the list. These numbers are illustrative.

AgentVault caches each group’s graph and 3D coordinates. Changes to the indexed vectors invalidate the affected group and a background fit publishes the replacement. Existing dots can move when new relationships change the layout, even if their underlying text and pairwise scores stay identical. Opening the map again reuses the saved result for an unchanged group. With **Other sessions** enabled or tool passages hidden, the list ranks all eligible passages before taking the best 15. The visible links then represent the filtered comparison. It does not train a new embedding model or change the saved cosine scores.

A fresh exact graph requires a number of comparisons proportional to the square of the group size. The implementation computes scores in blocks and retains only each passage’s strongest connections. A first fit or a large sync can therefore take longer than reopening an existing map. Run the optimized app with `swift run -c release AgentVaultApp --tab embedding-space`.

### Layout settings

The native fitter uses a seeded initialization, three output dimensions, a UMAP minimum distance of 0.1 and a spread of 1. It runs 300 optimization epochs for groups of up to 10,000 valid passages and 200 epochs for larger groups. Each sampled positive connection has five negative samples. Finally the fitter centers the group and scales all three axes by the same factor for display. This last step preserves the ordering of distances within the group. The saved neighbor scores come directly from the original vectors and are independent of these layout settings.
