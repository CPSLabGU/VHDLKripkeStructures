import VHDLKripkeStructures
import VHDLKripkeStructureStorage

extension EdgePage {

    /// The outgoing edges converted to value-based `Edge`s.
    var legacyEdges: [Edge] {
        self.edges.map { Edge(target: $0.target.node, cost: $0.cost) }
    }
}
